package audio

/*
#cgo darwin,arm64 LDFLAGS: ${SRCDIR}/AudioBridge.o -framework AVFoundation -framework CoreAudio -framework Foundation
#cgo darwin,amd64 LDFLAGS: ${SRCDIR}/AudioBridge.o -framework AVFoundation -framework CoreAudio -framework Foundation
#include <stdlib.h>

// Forward declare the Go callback
extern void goLevelCallback(int channel, float db);

// C wrapper function that will be passed to Swift
static void cLevelCallback(int channel, float db) {
    goLevelCallback(channel, db);
}

// Helper function to get the function pointer
static void* getCLevelCallback() {
    return (void*)cLevelCallback;
}

// Declare Swift functions
extern int SwiftAudio_init(void);
extern int SwiftAudio_start(const char* deviceName);
extern int SwiftAudio_stop(void);
extern void SwiftAudio_setLevelCallback(void (*callback)(int, float));
extern char* SwiftAudio_getInputDevices(void);
*/
import "C"
import (
	"fmt"
	"strings"
	"unsafe"
)

// ChannelLevels represents audio levels for a single channel
type ChannelLevels struct {
	Channel int
	Level   float32 // dB level
}

// Global channel for level notifications
var levelChan chan ChannelLevels

//export goLevelCallback
func goLevelCallback(channel C.int, db C.float) {
	if levelChan != nil {
		levelChan <- ChannelLevels{
			Channel: int(channel),
			Level:   float32(db),
		}
	}
}

// SetLevelChannel sets the channel for audio level notifications
func SetLevelChannel(ch chan ChannelLevels) {
	levelChan = ch
	// Register the callback with Swift using the C wrapper
	callbackPtr := C.getCLevelCallback()
	C.SwiftAudio_setLevelCallback((*[0]byte)(callbackPtr))
}

// AudioDevice represents an audio input device
type AudioDevice struct {
	ID   string
	Name string
}

// Monitor defines the interface for audio monitoring operations
type Monitor interface {
	Init() error
	Start(deviceName string) error
	Stop() error
	GetInputDevices() ([]AudioDevice, error)
}

// SwiftMonitor is a Swift bridge implementation of the Monitor interface
type SwiftMonitor struct {
	Started bool
}

// NewSwiftMonitor creates a new Swift audio monitor implementation
func NewSwiftMonitor() *SwiftMonitor {
	return &SwiftMonitor{}
}

// Init initializes the Swift audio monitor
func (m *SwiftMonitor) Init() error {
	result := C.SwiftAudio_init()
	if result != 0 {
		return fmt.Errorf("failed to initialize audio monitor")
	}
	return nil
}

// Start starts monitoring the specified audio input device
func (m *SwiftMonitor) Start(deviceName string) error {
	if m.Started {
		return nil // Already started
	}

	cDeviceName := C.CString(deviceName)
	defer C.free(unsafe.Pointer(cDeviceName))

	result := C.SwiftAudio_start(cDeviceName)
	if result != 0 {
		return fmt.Errorf("failed to start audio monitor")
	}
	m.Started = true
	return nil
}

// Stop stops the audio monitor
func (m *SwiftMonitor) Stop() error {
	if !m.Started {
		return nil
	}

	result := C.SwiftAudio_stop()
	if result != 0 {
		return fmt.Errorf("failed to stop audio monitor")
	}
	m.Started = false
	return nil
}

// GetInputDevices returns a list of available audio input devices
func (m *SwiftMonitor) GetInputDevices() ([]AudioDevice, error) {
	cDevices := C.SwiftAudio_getInputDevices()
	if cDevices == nil {
		return nil, fmt.Errorf("failed to get input devices")
	}
	defer C.free(unsafe.Pointer(cDevices))

	devicesStr := C.GoString(cDevices)
	if devicesStr == "" {
		return []AudioDevice{}, nil
	}

	var devices []AudioDevice
	lines := strings.Split(strings.TrimSpace(devicesStr), "\n")
	for _, line := range lines {
		if line == "" {
			continue
		}
		parts := strings.SplitN(line, "|", 2)
		if len(parts) == 2 {
			devices = append(devices, AudioDevice{
				ID:   parts[0],
				Name: parts[1],
			})
		}
	}

	return devices, nil
}
