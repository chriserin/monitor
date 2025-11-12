import AVFoundation
import CoreAudio
import Foundation

// Global state for audio monitor
private var gAudioMonitor: AudioInputMonitor?
private var gLevelCallback: (@convention(c) (UnsafePointer<Float>?, Int32) -> Void)?

// Audio render callback function
private func audioInputCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let monitor = Unmanaged<AudioInputMonitor>.fromOpaque(inRefCon).takeUnretainedValue()

    guard let outputBufferList = ioData else {
        print("ERROR: No output buffer list")
        return noErr
    }

    // Allocate buffer list for input (may have different channel count than output)
    let channelCount = monitor.channelCount
    guard channelCount > 0 && channelCount <= 32 else {
        print("ERROR: Invalid channel count: \(channelCount)")
        return noErr
    }

    // Allocate AudioBufferList with enough space for all buffers
    // AudioBufferList has 1 AudioBuffer inline, so we need space for (channelCount - 1) extra
    let bufferListSize =
        MemoryLayout<AudioBufferList>.size + (max(0, channelCount - 1))
        * MemoryLayout<AudioBuffer>.size
    let inputBufferList = UnsafeMutableRawPointer.allocate(
        byteCount: bufferListSize,
        alignment: MemoryLayout<AudioBufferList>.alignment
    ).assumingMemoryBound(to: AudioBufferList.self)

    inputBufferList.pointee.mNumberBuffers = UInt32(channelCount)

    // Allocate buffers for each channel
    let bytesPerBuffer = Int(inNumberFrames) * MemoryLayout<Float>.size
    let bufferPtr = UnsafeMutableAudioBufferListPointer(inputBufferList)
    for i in 0..<channelCount {
        bufferPtr[i].mNumberChannels = 1  // Non-interleaved
        bufferPtr[i].mDataByteSize = UInt32(bytesPerBuffer)
        bufferPtr[i].mData = UnsafeMutableRawPointer.allocate(
            byteCount: bytesPerBuffer,
            alignment: MemoryLayout<Float>.alignment
        )
    }

    defer {
        // Clean up allocated buffers
        let bufferPtr = UnsafeMutableAudioBufferListPointer(inputBufferList)
        for i in 0..<channelCount {
            bufferPtr[i].mData?.deallocate()
        }
        UnsafeMutableRawPointer(inputBufferList).deallocate()
    }

    // Render from input (bus 1) into our allocated buffers
    let status = AudioUnitRender(
        monitor.audioUnit!,
        ioActionFlags,
        inTimeStamp,
        1,  // Input element
        inNumberFrames,
        inputBufferList
    )

    if status == noErr {
        // Process the audio data
        monitor.processAudioBuffer(inputBufferList, frameCount: Int(inNumberFrames))
    } else {
        // NOTE: There are often transient errors here when no input is available
    }

    // Return silence to output (we're not outputting to speakers)
    let outputBuffers = UnsafeMutableAudioBufferListPointer(outputBufferList)
    for buffer in outputBuffers {
        if let data = buffer.mData {
            memset(data, 0, Int(buffer.mDataByteSize))
        }
    }

    return noErr
}

// Audio Input Monitor class
class AudioInputMonitor {
    fileprivate var audioUnit: AudioComponentInstance?
    private var deviceID: AudioDeviceID?
    private var isRunning = false
    fileprivate var channelCount: Int = 0
    fileprivate var isNonInterleaved: Bool = false

    // Store per-channel level history for time window
    // [channel][sample_index]
    private var channelBuffers: [[Float]] = []
    private let sampleRateHz: Double = 48000.0

    // Time window in milliseconds
    private let windowMs: Double = 100.0  // 100ms window

    // Callback throttling
    private var lastCallbackTime: TimeInterval = 0
    private let callbackIntervalMs: Double = 100.0  // Send updates every 100ms

    init() {
    }

    // Helper function to find audio device by name
    private static func findDeviceByName(_ name: String) -> AudioDeviceID? {
        var propertySize: UInt32 = 0
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize
        )

        guard status == noErr else { return nil }

        let deviceCount = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &deviceIDs
        )

        guard status == noErr else { return nil }

        // Search for device with matching name
        for deviceID in deviceIDs {
            var namePropertyAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )

            var namePropertySize: UInt32 = UInt32(MemoryLayout<CFString?>.size)
            var deviceName: Unmanaged<CFString>?

            status = AudioObjectGetPropertyData(
                deviceID,
                &namePropertyAddress,
                0,
                nil,
                &namePropertySize,
                &deviceName
            )

            if status == noErr, let devName = deviceName?.takeUnretainedValue() as String? {
                if devName == name {
                    return deviceID
                }
            }
        }

        return nil
    }

    func start(deviceName: String) throws {
        // Find the HAL Output audio component
        var componentDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &componentDesc) else {
            throw NSError(
                domain: "AudioInputMonitor", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Could not find HAL output component"]
            )
        }

        // Create audio unit instance
        var audioUnit: AudioComponentInstance?
        var status = AudioComponentInstanceNew(component, &audioUnit)
        guard status == noErr, let au = audioUnit else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create audio unit"]
            )
        }
        self.audioUnit = au

        // Enable input on the audio unit
        var enableIO: UInt32 = 1
        status = AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,  // Input element
            &enableIO,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard status == noErr else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to enable input"]
            )
        }

        // Keep output enabled (we need it for the render callback to work)
        // We just won't connect it to speakers

        // Look up and set the input device
        if !deviceName.isEmpty {
            guard let deviceID = AudioInputMonitor.findDeviceByName(deviceName) else {
                throw NSError(
                    domain: "AudioInputMonitor", code: -1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Could not find audio device: \(deviceName)"
                    ]
                )
            }
            self.deviceID = deviceID

            var deviceIDCopy = deviceID
            status = AudioUnitSetProperty(
                au,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                1,  // Input element
                &deviceIDCopy,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else {
                throw NSError(
                    domain: "AudioInputMonitor", code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to set audio input device"]
                )
            }

            // Query the device's actual channel count
            var propertyAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )

            var propertySize: UInt32 = 0
            status = AudioObjectGetPropertyDataSize(
                deviceID,
                &propertyAddress,
                0,
                nil,
                &propertySize
            )

            if status == noErr {
                let bufferListPointer = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
                defer { bufferListPointer.deallocate() }

                status = AudioObjectGetPropertyData(
                    deviceID,
                    &propertyAddress,
                    0,
                    nil,
                    &propertySize,
                    bufferListPointer
                )

                if status == noErr {
                    let bufferList = bufferListPointer.pointee
                    channelCount = Int(bufferList.mBuffers.mNumberChannels)
                }
            }
        }

        // Get the current stream format to learn sample rate
        var asbd = AudioStreamBasicDescription()
        var propertySize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioUnitGetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,  // Input element
            &asbd,
            &propertySize
        )
        guard status == noErr else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to get stream format"]
            )
        }

        // Create a new format with the device's full channel count
        var desiredFormat = AudioStreamBasicDescription(
            mSampleRate: asbd.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        // Set the format on the input element
        status = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,  // Input element
            &desiredFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Failed to set stream format with \(channelCount) channels"
                ]
            )
        }

        // Verify what format was actually set
        status = AudioUnitGetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &asbd,
            &propertySize
        )
        guard status == noErr else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to verify stream format"]
            )
        }

        channelCount = Int(asbd.mChannelsPerFrame)
        isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        // Initialize channel buffers
        let maxSamples = Int(sampleRateHz * windowMs / 1000.0)
        channelBuffers = Array(
            repeating: Array(repeating: 0.0, count: maxSamples), count: channelCount
        )

        // Set up render callback on the output
        var callbackStruct = AURenderCallbackStruct(
            inputProc: audioInputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Output,
            0,  // Output element
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to set render callback"]
            )
        }

        // Initialize the audio unit
        status = AudioUnitInitialize(au)
        guard status == noErr else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize audio unit"]
            )
        }

        // Start the audio unit
        status = AudioOutputUnitStart(au)
        guard status == noErr else {
            throw NSError(
                domain: "AudioInputMonitor", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to start audio unit"]
            )
        }

        isRunning = true
    }

    func stop() {
        guard isRunning, let au = audioUnit else { return }

        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)

        audioUnit = nil
        isRunning = false
    }

    fileprivate func processAudioBuffer(
        _ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int
    ) {
        let bufferListPointer = UnsafeMutableAudioBufferListPointer(bufferList)

        if isNonInterleaved {
            // Non-interleaved: one buffer per channel
            for (channelIndex, buffer) in bufferListPointer.enumerated() {
                guard channelIndex < channelCount else { break }
                guard let data = buffer.mData else { continue }

                let floatData = data.assumingMemoryBound(to: Float.self)
                let samples = UnsafeBufferPointer(start: floatData, count: frameCount)

                updateChannelBuffer(channelIndex: channelIndex, samples: Array(samples))
            }
        } else {
            // Interleaved: all channels in one buffer
            guard let firstBuffer = bufferListPointer.first else { return }
            guard let data = firstBuffer.mData else { return }

            let floatData = data.assumingMemoryBound(to: Float.self)

            // De-interleave the samples
            for channelIndex in 0..<channelCount {
                var channelSamples: [Float] = []
                for frame in 0..<frameCount {
                    let sampleIndex = frame * channelCount + channelIndex
                    channelSamples.append(floatData[sampleIndex])
                }
                updateChannelBuffer(channelIndex: channelIndex, samples: channelSamples)
            }
        }

        // Send levels to callback after processing buffer (throttled)
        let currentTime = Date().timeIntervalSinceReferenceDate
        let elapsedMs = (currentTime - lastCallbackTime) * 1000.0
        if elapsedMs >= callbackIntervalMs {
            sendLevelsToCallback()
            lastCallbackTime = currentTime
        }
    }

    private func updateChannelBuffer(channelIndex: Int, samples: [Float]) {
        guard channelIndex < channelBuffers.count else { return }

        let maxSamples = channelBuffers[channelIndex].count
        let frameCount = samples.count

        if frameCount >= maxSamples {
            // If new data is larger than buffer, just take the most recent samples
            channelBuffers[channelIndex] = Array(samples.suffix(maxSamples))
        } else {
            // Shift and append
            let keepCount = maxSamples - frameCount
            channelBuffers[channelIndex] =
                Array(channelBuffers[channelIndex].suffix(keepCount)) + samples
        }
    }

    private func calculateRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0.0 }

        var sum: Float = 0.0
        for sample in samples {
            sum += sample * sample
        }

        return sqrt(sum / Float(samples.count))
    }

    private func rmsToDecibels(_ rms: Float) -> Float {
        // Convert RMS to dB (reference: 1.0 = 0 dB)
        let db = 20.0 * log10(max(rms, 0.00001))
        return db
    }

    private func sendLevelsToCallback() {
        guard let callback = gLevelCallback else { return }
        guard !channelBuffers.isEmpty else { return }

        // Calculate dB for all channels
        var levels: [Float] = []
        for buffer in channelBuffers {
            let rms = calculateRMS(buffer)
            let db = rmsToDecibels(rms)
            levels.append(db)
        }

        // Ensure we have data
        guard !levels.isEmpty else { return }

        // Send all levels in one callback (callback must complete synchronously)
        levels.withUnsafeBufferPointer { bufferPtr in
            guard let ptr = bufferPtr.baseAddress else { return }
            callback(ptr, Int32(levels.count))
        }
    }
}

// MARK: - C-callable functions

@_cdecl("SwiftAudio_init")
public func SwiftAudio_init() -> Int32 {
    let monitor = AudioInputMonitor()
    gAudioMonitor = monitor
    return 0
}

@_cdecl("SwiftAudio_start")
public func SwiftAudio_start(_ deviceName: UnsafePointer<CChar>?) -> Int32 {
    guard let monitor = gAudioMonitor else {
        print("Error: Audio monitor not initialized. Call Init() first.")
        return 1
    }

    let deviceNameStr: String
    if let deviceName = deviceName {
        deviceNameStr = String(cString: deviceName)
    } else {
        deviceNameStr = ""
    }

    do {
        try monitor.start(deviceName: deviceNameStr)
        return 0
    } catch {
        print("Error starting audio monitor: \(error)")
        return 1
    }
}

@_cdecl("SwiftAudio_stop")
public func SwiftAudio_stop() -> Int32 {
    guard let monitor = gAudioMonitor else {
        return 1
    }

    monitor.stop()
    return 0
}

@_cdecl("SwiftAudio_setLevelCallback")
public func SwiftAudio_setLevelCallback(
    _ callback: @escaping @convention(c) (UnsafePointer<Float>?, Int32) -> Void
) {
    gLevelCallback = callback
}

@_cdecl("SwiftAudio_getInputDevices")
public func SwiftAudio_getInputDevices() -> UnsafeMutablePointer<CChar>? {
    var result = ""

    #if os(macOS)
        // Get all audio devices
        var propertySize: UInt32 = 0
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize
        )

        guard status == noErr else {
            return strdup("")
        }

        let deviceCount = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &deviceIDs
        )

        guard status == noErr else {
            return strdup("")
        }

        // Filter for input devices and get their names
        for deviceID in deviceIDs {
            // Check if device has input streams
            var streamPropertyAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )

            var streamPropertySize: UInt32 = 0
            status = AudioObjectGetPropertyDataSize(
                deviceID,
                &streamPropertyAddress,
                0,
                nil,
                &streamPropertySize
            )

            // Skip if no input streams
            guard status == noErr && streamPropertySize > 0 else {
                continue
            }

            // Get device name
            var namePropertyAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )

            var namePropertySize: UInt32 = UInt32(MemoryLayout<CFString?>.size)
            var deviceName: Unmanaged<CFString>?

            status = AudioObjectGetPropertyData(
                deviceID,
                &namePropertyAddress,
                0,
                nil,
                &namePropertySize,
                &deviceName
            )

            if status == noErr, let name = deviceName?.takeUnretainedValue() as String? {
                result += "\(deviceID)|\(name)\n"
            }
        }
    #endif

    return strdup(result)
}
