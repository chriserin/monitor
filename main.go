package main

import (
	"flag"
	"fmt"
	"math"
	"os"
	"strings"
	"time"

	"github.com/chriserin/monitor/audio"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
)

const (
	maxChannels = 32
	minDb       = -60.0
	maxDb       = 0.0
)

type levelUpdateMsg audio.ChannelLevels

type model struct {
	monitor        audio.Monitor
	deviceName     string
	channels       [maxChannels]channelState
	lastUpdate     time.Time
	err            error
	width          int
	height         int
	channelCount   int
	maxChannelSeen int
}

type channelState struct {
	level float32
}

func initialModel(deviceName string) model {
	return model{
		monitor:    audio.NewSwiftMonitor(),
		deviceName: deviceName,
		lastUpdate: time.Now(),
		width:      80,
		height:     24,
	}
}

func (m model) Init() tea.Cmd {
	return tea.Batch(
		startMonitoring(m.monitor, m.deviceName),
		waitForLevels(),
	)
}

func startMonitoring(monitor audio.Monitor, deviceName string) tea.Cmd {
	return func() tea.Msg {
		if err := monitor.Init(); err != nil {
			return errMsg{err}
		}

		audio.SetLevelChannel(globalLevelChan)

		if err := monitor.Start(deviceName); err != nil {
			return errMsg{err}
		}

		return nil
	}
}

func waitForLevels() tea.Cmd {
	return func() tea.Msg {
		// This will be replaced by actual level updates
		time.Sleep(100 * time.Millisecond)
		return tickMsg{}
	}
}

type tickMsg struct{}
type errMsg struct{ err error }

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width = msg.Width
		m.height = msg.Height
		return m, nil

	case tea.KeyMsg:
		switch msg.String() {
		case "q", "ctrl+c":
			if m.monitor != nil {
				m.monitor.Stop()
			}
			return m, tea.Quit
		}

	case levelUpdateMsg:
		levels := audio.ChannelLevels(msg)
		// Update all channels at once
		for i, level := range levels.Levels {
			if i < maxChannels {
				m.channels[i] = channelState{
					level: level,
				}
				if i >= m.maxChannelSeen {
					m.maxChannelSeen = i
					m.channelCount = m.maxChannelSeen + 1
				}
			}
		}
		m.lastUpdate = time.Now()
		return m, waitForLevels()

	case tickMsg:
		// Check for level updates
		levelChan := getLevelChannel()
		if levelChan != nil {
			select {
			case levels := <-levelChan:
				return m.Update(levelUpdateMsg(levels))
			default:
				return m, waitForLevels()
			}
		}
		return m, waitForLevels()

	case errMsg:
		m.err = msg.err
		return m, tea.Quit
	}

	return m, nil
}

var globalLevelChan chan audio.ChannelLevels

func getLevelChannel() chan audio.ChannelLevels {
	return globalLevelChan
}

func (m model) View() string {
	if m.err != nil {
		return fmt.Sprintf("Error: %v\nPress q to quit.\n", m.err)
	}

	var b strings.Builder

	titleStyle := lipgloss.NewStyle().
		Bold(true).
		Foreground(lipgloss.Color("12")).
		Padding(0, 1)

	headerStyle := lipgloss.NewStyle().
		Foreground(lipgloss.Color("8"))

	b.WriteString(titleStyle.Render(fmt.Sprintf("Audio Monitor - %s", m.deviceName)))
	b.WriteString("\n\n")

	if m.channelCount == 0 {
		b.WriteString("Waiting for audio input...\n")
	} else {
		b.WriteString(headerStyle.Render(fmt.Sprintf("Monitoring %d channels:", m.channelCount)))
		b.WriteString("\n\n")

		// Display each channel
		for i := 0; i < m.channelCount; i++ {
			b.WriteString(renderChannel(i, m.channels[i]))
		}
	}

	b.WriteString("\n")
	b.WriteString(lipgloss.NewStyle().Foreground(lipgloss.Color("8")).Render("Press q to quit"))

	return b.String()
}

func renderChannel(channelNum int, state channelState) string {
	labelStyle := lipgloss.NewStyle().
		Width(10).
		Foreground(lipgloss.Color("11"))

	label := labelStyle.Render(fmt.Sprintf("Ch %d:", channelNum))
	meter := renderMeter(state.level, 40)
	dbValue := fmt.Sprintf("%6.1f dB", state.level)

	return fmt.Sprintf("%s %s %s\n", label, meter, dbValue)
}

func renderMeter(db float32, width int) string {
	// Clamp db value
	dbClamped := float64(db)
	if dbClamped < minDb {
		dbClamped = minDb
	}
	if dbClamped > maxDb {
		dbClamped = maxDb
	}

	// Calculate percentage (0 = -60dB, 1 = 0dB)
	percent := (dbClamped - minDb) / (maxDb - minDb)
	filledWidth := int(math.Round(percent * float64(width)))

	// Color based on level
	var barStyle lipgloss.Style
	if dbClamped > -6 {
		barStyle = lipgloss.NewStyle().Foreground(lipgloss.Color("9")) // Red
	} else if dbClamped > -18 {
		barStyle = lipgloss.NewStyle().Foreground(lipgloss.Color("11")) // Yellow
	} else {
		barStyle = lipgloss.NewStyle().Foreground(lipgloss.Color("10")) // Green
	}

	emptyStyle := lipgloss.NewStyle().Foreground(lipgloss.Color("8"))

	filled := barStyle.Render(strings.Repeat("█", filledWidth))
	empty := emptyStyle.Render(strings.Repeat("░", width-filledWidth))

	return filled + empty
}

func main() {
	deviceName := flag.String("device", "BlackHole 16ch", "Audio input device name")
	listDevices := flag.Bool("list", false, "List available input devices")
	flag.Parse()

	if *listDevices {
		monitor := audio.NewSwiftMonitor()
		if err := monitor.Init(); err != nil {
			fmt.Fprintf(os.Stderr, "Error initializing audio: %v\n", err)
			os.Exit(1)
		}

		devices, err := monitor.GetInputDevices()
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error getting devices: %v\n", err)
			os.Exit(1)
		}

		fmt.Println("Available input devices:")
		for _, dev := range devices {
			fmt.Printf("  %s: %s\n", dev.ID, dev.Name)
		}
		return
	}

	// Create level channel (small buffer since Swift throttles to 10 updates/sec)
	globalLevelChan = make(chan audio.ChannelLevels, 10)

	p := tea.NewProgram(initialModel(*deviceName), tea.WithAltScreen())
	if _, err := p.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
}
