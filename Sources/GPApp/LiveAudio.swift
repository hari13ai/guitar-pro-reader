import Foundation
import AVFoundation
#if os(macOS)
import CoreAudio
import AudioToolbox
#endif

struct AudioDeviceInfo: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var inputChannels: Int
    var outputChannels: Int
    var coreAudioID: UInt32? = nil
}

/// I/O buffer sizes offered for the external interface, in frames
/// (Logic / Guitar Pro style). 256 is the balanced default for a
/// fresh install; a saved choice always wins over the default.
enum AudioBufferSize: Int, CaseIterable, Sendable {
    case frames64 = 64
    case frames128 = 128
    case frames256 = 256
    case frames512 = 512
    case frames1024 = 1024

    /// Small buffers are the low-latency mode (64 / 128 frames).
    var isLowLatency: Bool { rawValue <= 128 }

    /// One step up, for CPU-overload protection; nil at the top.
    var next: AudioBufferSize? {
        Self.allCases.first { $0.rawValue > rawValue }
    }
}

/// Sample-rate preference. Default follows the device (whatever the
/// interface / system route is already running at); an explicit rate
/// is requested from the device and the actual rate is read back,
/// because interfaces may refuse or round the request.
enum AudioSampleRatePreference: Int, CaseIterable, Sendable {
    case followDevice = 0
    case hz44100 = 44100
    case hz48000 = 48000
    case hz96000 = 96000

    var hertz: Double? {
        self == .followDevice ? nil : Double(rawValue)
    }
}

/// Notice shown after overload protection raised the buffer (or
/// wanted to, at the 1024-frame ceiling).
struct AudioOverloadNotice: Equatable, Sendable {
    var bufferSize: AudioBufferSize
    var atMaximum: Bool
}

/// Device enumeration and selection.
///
/// macOS: CoreAudio HAL enumeration. Live monitoring follows
/// REAPER's device model (see CoreAudioDuplexMonitor): one
/// duplex HAL device — the selected device itself, or a private
/// aggregate when input and output differ — driven by a single
/// IOProc. AVAudioEngine is not used for live input at all: its
/// input node cannot be retargeted to a non-default device (the
/// set returns noErr and reads back, yet the engine keeps
/// reading its internal CADefaultDeviceAggregate, delivering no
/// level and no monitor sound). Playback output selection still
/// binds the playback engine's output node with read-back
/// verification; failures are reported, never silent.
/// iOS: AVAudioSession inputs/routes; output follows the system route
/// (Apple does not allow forcing an output device).
enum AudioDeviceManager {
    static func inputDevices() -> [AudioDeviceInfo] {
        #if os(macOS)
        return coreAudioDevices().filter { $0.inputChannels > 0 }
        #else
        let session = AVAudioSession.sharedInstance()
        return (session.availableInputs ?? []).map { port in
            AudioDeviceInfo(id: port.uid, name: port.portName,
                            inputChannels: port.channels?.count ?? 1,
                            outputChannels: 0)
        }
        #endif
    }

    static func outputDevices() -> [AudioDeviceInfo] {
        #if os(macOS)
        return coreAudioDevices().filter { $0.outputChannels > 0 }
        #else
        let session = AVAudioSession.sharedInstance()
        return session.currentRoute.outputs.map { port in
            AudioDeviceInfo(id: port.uid, name: port.portName,
                            inputChannels: 0,
                            outputChannels: port.channels?.count ?? 2)
        }
        #endif
    }

    #if os(macOS)
    /// System default output device id, so first refresh selects
    /// what the user already hears instead of an arbitrary first
    /// CoreAudio device (HDMI/aggregate can be silent).
    static func defaultOutputDeviceID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0,
            nil, &size, &id) == noErr, id != 0 else { return nil }
        return String(id)
    }

    /// Point an I/O node's audio unit at a device. Returns the
    /// OSStatus instead of discarding it: AVAudioEngine can
    /// accept the call yet keep the node on the default-device
    /// aggregate, so callers must also verify with
    /// `currentDevice(on:)` and report a mismatch.
    @discardableResult
    static func setDevice(_ deviceID: UInt32?,
                          on node: AVAudioIONode) -> OSStatus {
        guard let deviceID, let unit = node.audioUnit else {
            return OSStatus(paramErr)
        }
        var id = AudioDeviceID(deviceID)
        return AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0,
            &id, UInt32(MemoryLayout<AudioDeviceID>.size))
    }

    /// The device an I/O node's audio unit is actually bound to,
    /// read back from the unit (nil when unreadable / unbound).
    static func currentDevice(on node: AVAudioIONode) -> UInt32? {
        guard let unit = node.audioUnit else { return nil }
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0,
            &id, &size) == noErr, id != 0 else { return nil }
        return id
    }

    /// Persistent device UID (kAudioDevicePropertyDeviceUID),
    /// required to reference sub-devices of an aggregate.
    static func deviceUID(_ deviceID: UInt32?) -> String? {
        guard let deviceID else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(
                AudioDeviceID(deviceID), &address, 0, nil,
                &size, pointer)
        }
        guard status == noErr, let uid else { return nil }
        return uid as String
    }

    /// Create a private aggregate device wrapping a separate
    /// input and output device (REAPER's one-device model;
    /// Ardour/JACK CoreAudio backends do the same internally).
    /// The input device is the main sub-device / clock source
    /// and is listed first, so the aggregate's input channels
    /// start with the input device's channels; the output
    /// device follows, so its output channels are offset by
    /// however many output channels the input device has.
    /// Drift compensation is on for the output device only:
    /// the clock source must not drift-compensate against
    /// itself, and captured audio is never resampled. Private,
    /// so it never
    /// appears in Audio MIDI Setup or other apps. Returns the
    /// aggregate device id, or nil with the OSStatus.
    /// The caller owns it and must destroyAggregate it.
    static func createPrivateAggregate(inputID: UInt32,
                                       outputID: UInt32)
        -> (deviceID: UInt32?, status: OSStatus) {
        guard let inputUID = deviceUID(inputID),
              let outputUID = deviceUID(outputID) else {
            return (nil, OSStatus(paramErr))
        }
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "InstPro Monitor",
            kAudioAggregateDeviceUIDKey:
                "com.instpro.monitor.aggregate."
                + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: inputUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: inputUID,
                    kAudioSubDeviceDriftCompensationKey: false,
                ],
                [
                    kAudioSubDeviceUIDKey: outputUID,
                    kAudioSubDeviceDriftCompensationKey: true,
                ],
            ],
        ]
        var aggregateID = AudioDeviceID(0)
        let status = AudioHardwareCreateAggregateDevice(
            description as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != 0 else {
            return (nil, status)
        }
        return (aggregateID, status)
    }

    /// Destroy a private aggregate created above. Best-effort:
    /// called from teardown, where there is nothing useful to
    /// do with a failure beyond not leaking the next one.
    static func destroyAggregate(_ deviceID: UInt32) {
        AudioHardwareDestroyAggregateDevice(
            AudioDeviceID(deviceID))
    }

    /// Ask the device for an I/O buffer size while monitoring
    /// (256 frames at 48 kHz is 5.3 ms one way). This is a
    /// device-global CoreAudio property, so it is best-effort:
    /// devices may refuse or clamp it, therefore the actual size
    /// is read back and returned for display.
    @discardableResult
    static func setBufferFrameSize(_ deviceID: UInt32?, frames: UInt32,
                                   input: Bool) -> Int? {
        guard let deviceID else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: input ? kAudioDevicePropertyScopeInput
                : kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var value = frames
        AudioObjectSetPropertyData(
            AudioDeviceID(deviceID), &address, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &value)
        return bufferFrameSize(deviceID, input: input)
    }

    /// Actual I/O buffer size the device is running at, if readable.
    static func bufferFrameSize(_ deviceID: UInt32?,
                                input: Bool) -> Int? {
        guard let deviceID else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: input ? kAudioDevicePropertyScopeInput
                : kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(
            AudioDeviceID(deviceID), &address, 0, nil,
            &size, &value) == noErr, value > 0 else { return nil }
        return Int(value)
    }

    /// Driver-reported latency in frames for one direction:
    /// device latency (converter + safety offset) plus the
    /// first stream's latency, the same sum DAWs show in their
    /// audio preferences. Nil when the driver reports nothing;
    /// some drivers under-report, so callers treat this as an
    /// estimate to seed manual calibration, not ground truth.
    static func latencyFrames(_ deviceID: UInt32?,
                              input: Bool) -> Int? {
        guard let deviceID else { return nil }
        let scope = input ? kAudioDevicePropertyScopeInput
            : kAudioDevicePropertyScopeOutput
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var deviceLatency: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(
            AudioDeviceID(deviceID), &address, 0, nil,
            &size, &deviceLatency) == noErr else { return nil }
        var total = Int(deviceLatency)
        // Stream latency of the first stream in this direction.
        var streamsAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(
            AudioDeviceID(deviceID), &streamsAddress, 0, nil,
            &streamsSize) == noErr, streamsSize > 0 {
            let streamCount = Int(streamsSize)
                / MemoryLayout<AudioStreamID>.size
            var streams = [AudioStreamID](
                repeating: 0, count: streamCount)
            if AudioObjectGetPropertyData(
                AudioDeviceID(deviceID), &streamsAddress, 0, nil,
                &streamsSize, &streams) == noErr,
               let stream = streams.first {
                var streamAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyLatency,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
                var streamLatency: UInt32 = 0
                var streamSize = UInt32(
                    MemoryLayout<UInt32>.size)
                if AudioObjectGetPropertyData(
                    stream, &streamAddress, 0, nil,
                    &streamSize, &streamLatency) == noErr {
                    total += Int(streamLatency)
                }
            }
        }
        return total
    }

    /// The device's current nominal sample rate, if readable.
    static func nominalSampleRate(_ deviceID: UInt32?) -> Double? {
        guard let deviceID else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(
            AudioDeviceID(deviceID), &address, 0, nil,
            &size, &value) == noErr, value > 0 else { return nil }
        return value
    }

    /// Whether the device advertises the given nominal rate.
    /// Unreadable capability lists count as "try it" (best effort);
    /// the read-back after setting is the ground truth.
    static func supportsSampleRate(_ deviceID: UInt32?,
                                   hertz: Double) -> Bool {
        guard let deviceID else { return true }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioDeviceID(deviceID), &address, 0, nil,
            &size) == noErr, size > 0 else { return true }
        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        guard count > 0 else { return true }
        var ranges = [AudioValueRange](
            repeating: AudioValueRange(mMinimum: 0, mMaximum: 0),
            count: count)
        guard AudioObjectGetPropertyData(
            AudioDeviceID(deviceID), &address, 0, nil,
            &size, &ranges) == noErr else { return true }
        return ranges.contains {
            hertz >= $0.mMinimum - 1 && hertz <= $0.mMaximum + 1
        }
    }

    /// Request a nominal sample rate (device-global; affects other
    /// apps using the interface too). Only attempted when the
    /// property is settable and the rate is advertised; the actual
    /// rate is read back and returned either way.
    @discardableResult
    static func setNominalSampleRate(_ deviceID: UInt32?,
                                     hertz: Double) -> Double? {
        guard let deviceID,
              supportsSampleRate(deviceID, hertz: hertz)
        else { return nominalSampleRate(deviceID) }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(
            AudioDeviceID(deviceID), &address, &settable) == noErr,
            settable.boolValue
        else { return nominalSampleRate(deviceID) }
        var value = Float64(hertz)
        AudioObjectSetPropertyData(
            AudioDeviceID(deviceID), &address, 0, nil,
            UInt32(MemoryLayout<Float64>.size), &value)
        return nominalSampleRate(deviceID)
    }

    /// Bring input and output devices to one nominal sample
    /// rate before they are wrapped in an aggregate (mismatched
    /// rates make the aggregate resample or fail to start).
    /// An explicit preference is requested from both. Following
    /// the device, the input device's actual rate wins and the
    /// output is moved to it; if the output cannot run at that
    /// rate, the input is moved to the output's rate instead;
    /// if neither can follow the other, the first rate both
    /// advertise is requested from both. Returns the input
    /// device's actual rate afterwards (read back, not assumed).
    @discardableResult
    static func alignSampleRates(inputID: UInt32?,
                                 outputID: UInt32?,
                                 preferredHertz: Double?) -> Double? {
        guard let inputID, let outputID, inputID != outputID else {
            if let preferredHertz {
                return setNominalSampleRate(
                    inputID ?? outputID, hertz: preferredHertz)
            }
            return nominalSampleRate(inputID ?? outputID)
        }
        if let preferredHertz {
            setNominalSampleRate(inputID, hertz: preferredHertz)
            setNominalSampleRate(outputID, hertz: preferredHertz)
            return nominalSampleRate(inputID)
        }
        let inputRate = nominalSampleRate(inputID)
        let outputRate = nominalSampleRate(outputID)
        if let inputRate, let outputRate,
           abs(inputRate - outputRate) < 1 {
            return inputRate
        }
        if let inputRate,
           supportsSampleRate(outputID, hertz: inputRate) {
            setNominalSampleRate(outputID, hertz: inputRate)
            if let moved = nominalSampleRate(outputID),
               abs(moved - inputRate) < 1 {
                return inputRate
            }
        }
        if let outputRate,
           supportsSampleRate(inputID, hertz: outputRate) {
            setNominalSampleRate(inputID, hertz: outputRate)
            if let moved = nominalSampleRate(inputID),
               abs(moved - outputRate) < 1 {
                return moved
            }
        }
        for hertz in [48000.0, 44100, 96000, 88200, 192000, 32000]
        where supportsSampleRate(inputID, hertz: hertz)
            && supportsSampleRate(outputID, hertz: hertz) {
            setNominalSampleRate(inputID, hertz: hertz)
            setNominalSampleRate(outputID, hertz: hertz)
            break
        }
        return nominalSampleRate(inputID)
    }

    private static func coreAudioDevices() -> [AudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            &size, &ids) == noErr else { return [] }
        return ids.compactMap { deviceID in
            guard let name = deviceName(deviceID) else { return nil }
            return AudioDeviceInfo(
                id: String(deviceID), name: name,
                inputChannels: channelCount(deviceID, input: true),
                outputChannels: channelCount(deviceID, input: false),
                coreAudioID: deviceID)
        }
    }

    private static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil,
                                       &size, pointer)
        }
        guard status == noErr, let name else { return nil }
        return name as String
    }

    static func channelCount(_ deviceID: AudioDeviceID,
                                     input: Bool) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: input ? kAudioDevicePropertyScopeInput
                : kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil,
                                             &size) == noErr,
              size > 0 else { return 0 }
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: 8)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil,
                                         &size, buffer) == noErr
        else { return 0 }
        let list = buffer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    #endif
}

/// CPU-overload / glitch monitor for the monitor chain.
///
/// There is no AVAudioEngine render-load API, so load is estimated
/// from what is observable on the input path: (1) analysis
/// processing time as a fraction of the audio chunk's real-time
/// duration (EWMA), and (2) input callbacks arriving far later
/// than the chunk duration predicts (dropout / scheduling
/// trouble). Sustained load above 85%, or three late callbacks
/// inside two seconds, asks the controller to step the I/O buffer
/// up one size. A grace period after (re)start and a cooldown
/// after each step keep startup transients and the restart itself
/// from retriggering. Thread-safe; fed from the analysis queue.
final class AudioOverloadMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var loadEWMA = 0.0
    private var sustainedOverload = 0
    private var lastArrivalNs: UInt64 = 0
    private var lastChunkSeconds = 0.0
    private var lateArrivalsNs: [UInt64] = []
    private var armedAfterNs: UInt64 = 0
    private var cooldownUntilNs: UInt64 = 0

    /// Forget history and stay quiet for `graceSeconds` (engine
    /// start / buffer-change restart transients are not overload).
    func reset(graceSeconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        loadEWMA = 0
        sustainedOverload = 0
        lastArrivalNs = 0
        lastChunkSeconds = 0
        lateArrivalsNs = []
        armedAfterNs = DispatchTime.now().uptimeNanoseconds
            + UInt64(max(0, graceSeconds) * 1_000_000_000)
    }

    /// Record one input chunk. Returns the smoothed load
    /// (0...1+, fraction of real time) and whether the buffer
    /// should step up now.
    func record(arrivalNs: UInt64, processingNs: UInt64,
                frames: Int, sampleRate: Double)
        -> (load: Double, shouldStepUp: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let chunkSeconds = sampleRate > 0
            ? Double(frames) / sampleRate : 0
        guard chunkSeconds > 0 else { return (loadEWMA, false) }
        let instantLoad = Double(processingNs) / 1_000_000_000
            / chunkSeconds
        loadEWMA += (min(instantLoad, 2) - loadEWMA) * 0.08

        var late = false
        if lastArrivalNs > 0, lastChunkSeconds > 0,
           arrivalNs > lastArrivalNs {
            let interval = Double(arrivalNs - lastArrivalNs)
                / 1_000_000_000
            // Generous threshold: a callback is only "late" when
            // it misses its slot by a wide margin, so ordinary
            // scheduler jitter never counts as a glitch.
            late = interval > max(lastChunkSeconds * 2,
                                  lastChunkSeconds + 0.008)
        }
        lastArrivalNs = arrivalNs
        lastChunkSeconds = chunkSeconds

        guard arrivalNs >= armedAfterNs,
              arrivalNs >= cooldownUntilNs else {
            return (loadEWMA, false)
        }
        if loadEWMA > 0.85 {
            sustainedOverload += 1
        } else {
            sustainedOverload = 0
        }
        if late {
            lateArrivalsNs.append(arrivalNs)
        }
        lateArrivalsNs.removeAll {
            arrivalNs > $0 + 2_000_000_000
        }
        // ~40 chunks of sustained overload (≈0.2–0.4 s of audio)
        // or three dropouts in two seconds.
        let shouldStepUp = sustainedOverload >= 40
            || lateArrivalsNs.count >= 3
        if shouldStepUp {
            sustainedOverload = 0
            lateArrivalsNs = []
            cooldownUntilNs = arrivalNs + 6_000_000_000
        }
        return (loadEWMA, shouldStepUp)
    }
}

/// Preallocated ring buffer between the input tap and the
/// analysis queue. The tap callback (real-time thread) writes
/// mono samples straight into fixed storage: no allocation, no
/// array growth. When analysis falls behind, the oldest frames
/// are dropped (counted in `droppedFrames`) instead of the
/// queue accumulating unbounded stale audio — pitch feedback
/// cares about *now*, not about every sample.
final class AnalysisRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var sampleRate: Double = 0
    private var drainScheduled = false
    private(set) var generation = 0
    private(set) var droppedFrames: Int64 = 0

    init(capacity: Int = 32_768) {
        storage = [Float](repeating: 0, count: capacity)
    }

    /// Tap-side write. Returns true when the caller must schedule
    /// a drain on the analysis queue (exactly one drain loop runs
    /// at a time; it keeps going until the ring is empty).
    func write(channels: UnsafePointer<UnsafeMutablePointer<Float>>,
               frames: Int, channelCount: Int,
               selectedChannel: Int, rate: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if rate != sampleRate {
            readIndex = 0
            writeIndex = 0
            count = 0
            sampleRate = rate
        }
        let capacity = storage.count
        let extract = selectedChannel >= 1
            && selectedChannel <= channelCount
        for frame in 0..<frames {
            let mono: Float
            if extract {
                mono = channels[selectedChannel - 1][frame]
            } else if channelCount == 1 {
                mono = channels[0][frame]
            } else {
                var sum: Float = 0
                for channel in 0..<channelCount {
                    sum += channels[channel][frame]
                }
                mono = sum / Float(channelCount)
            }
            if count == capacity {
                // Drop the oldest frame (backpressure).
                readIndex = (readIndex + 1) % capacity
                count -= 1
                droppedFrames += 1
            }
            storage[writeIndex] = mono
            writeIndex = (writeIndex + 1) % capacity
            count += 1
        }
        if !drainScheduled, count > 0 {
            drainScheduled = true
            return true
        }
        return false
    }

    /// Tap-side write of already-extracted mono (HAL duplex
    /// path). Same backpressure contract as `write`.
    func writeMono(_ samples: UnsafePointer<Float>, frames: Int,
                   rate: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if rate != sampleRate {
            readIndex = 0
            writeIndex = 0
            count = 0
            sampleRate = rate
        }
        let capacity = storage.count
        for frame in 0..<frames {
            if count == capacity {
                readIndex = (readIndex + 1) % capacity
                count -= 1
                droppedFrames += 1
            }
            storage[writeIndex] = samples[frame]
            writeIndex = (writeIndex + 1) % capacity
            count += 1
        }
        if !drainScheduled, count > 0 {
            drainScheduled = true
            return true
        }
        return false
    }

    /// Analysis-side drain of up to `maxFrames` into `scratch`
    /// (resized by the caller once; no per-drain allocation in
    /// the ring itself). Returns frames copied (0 = empty, drain
    /// loop ends), the stream rate and the ring generation.
    func drain(into scratch: inout [Float], maxFrames: Int)
        -> (frames: Int, rate: Double, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        let frames = min(count, maxFrames, scratch.count)
        guard frames > 0 else {
            drainScheduled = false
            return (0, sampleRate, generation)
        }
        let capacity = storage.count
        for index in 0..<frames {
            scratch[index] = storage[(readIndex + index) % capacity]
        }
        readIndex = (readIndex + frames) % capacity
        count -= frames
        if count == 0 { drainScheduled = false }
        return (frames, sampleRate, generation)
    }

    /// Clears pending audio and invalidates any drain already
    /// queued (stop / restart / device change).
    func clear() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        count = 0
        drainScheduled = false
        generation += 1
        lock.unlock()
    }

    var currentGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    var dropped: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return droppedFrames
    }
}

/// Reusable analysis scratch (analysis-queue confined).
final class AnalysisScratch: @unchecked Sendable {
    var samples = [Float](repeating: 0, count: 8192)
}

// MARK: - Recording take (DI + wet, punch-in/out)
//
// DAW take model (Logic/REAPER, GP8 audio track): one take is a
// pair of WAV files on a continuous timeline -- DI (the raw input
// mono, pre-gain/pre-preset, so it can be re-amped later) and wet
// (the monitor chain output the player actually heard, post
// preset/plugins/PDC/gate/volume). Punch-in/out does not stop the
// timeline: outside the punch region silence is written, so the
// files stay aligned with the transport position they were
// recorded against and loop passes simply append as further
// punch segments. Comping is deliberately out of scope (basic
// version); segments are reported so a later comp UI can use them.

/// Finished take, as reported to the UI after the writer drains.
struct TakeInfo: Equatable, Sendable {
    var directory: URL
    var diURL: URL
    var wetURL: URL
    var sampleRate: Double
    var frameCount: Int64
    /// Frames lost to ring overflow (writer fell behind). The
    /// timeline is short by this much; surfaced, never hidden.
    var droppedFrames: Int64
    /// Frame ranges that contain recorded audio (the rest of the
    /// timeline is punch-out silence), one per punch pass.
    var punchSegments: [ClosedRange<Int64>]
    /// DI max-abs peak per `TakeRecorder.peakBucketFrames`,
    /// for the waveform strip.
    var diPeaks: [Float]
    var punchInQuarter: Double?
    var punchOutQuarter: Double?
    var durationSeconds: Double {
        sampleRate > 0 ? Double(frameCount) / sampleRate : 0
    }
}

/// Lock-protected hand-off of the active recorder to the IO
/// thread / tap, mirroring AnalysisRingBuffer's lock idiom.
/// The controller (main actor) installs/clears it; the audio
/// thread only reads the current reference once per chunk.
final class TakeRecorderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: TakeRecorder?

    func set(_ recorder: TakeRecorder?) {
        lock.lock()
        self.recorder = recorder
        lock.unlock()
    }

    func current() -> TakeRecorder? {
        lock.lock()
        defer { lock.unlock() }
        return recorder
    }
}

/// Interleaved 3-channel (DI, wet L, wet R) ring drained by a
/// writer queue into two float32 WAV files. The audio thread
/// only copies into preallocated storage under a short lock --
/// no allocation, no file IO -- exactly like the analysis ring.
final class TakeRecorder: @unchecked Sendable {
    static let peakBucketFrames = 1024

    private let lock = NSLock()
    private var storage: [Float]
    private let capacityFrames: Int
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var punchActive = false
    private var accepting = true
    private var totalFrames: Int64 = 0
    private var droppedFrames: Int64 = 0
    private var segmentStart: Int64?
    private var punchSegments: [ClosedRange<Int64>] = []

    private let directory: URL
    private let diURL: URL
    private let wetURL: URL
    private let sampleRate: Double
    private let punchInQuarter: Double?
    private let punchOutQuarter: Double?
    private var diFile: AVAudioFile?
    private var wetFile: AVAudioFile?
    private let writerQueue = DispatchQueue(
        label: "guitarproreader.take-writer", qos: .utility)
    private let writerSemaphore = DispatchSemaphore(value: 0)
    private var finishCompletion: (@Sendable (TakeInfo) -> Void)?
    // Writer-queue confined:
    private var diPeaks: [Float] = []
    private var peakBucketMax: Float = 0
    private var peakBucketCount = 0
    private var writtenFrames: Int64 = 0

    init(directory: URL, sampleRate: Double,
         punchInQuarter: Double?,
         punchOutQuarter: Double?) throws {
        self.directory = directory
        self.sampleRate = sampleRate
        self.punchInQuarter = punchInQuarter
        self.punchOutQuarter = punchOutQuarter
        diURL = directory.appendingPathComponent("DI.wav")
        wetURL = directory.appendingPathComponent("Wet.wav")
        // ~2.7 s at 48 kHz: the writer drains every 200 ms, so
        // this only overflows if the disk stalls for seconds.
        capacityFrames = 131_072
        storage = [Float](repeating: 0, count: capacityFrames * 3)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        diFile = try Self.makeFile(url: diURL, channels: 1,
                                   sampleRate: sampleRate)
        wetFile = try Self.makeFile(url: wetURL, channels: 2,
                                    sampleRate: sampleRate)
        writerQueue.async { [weak self] in self?.writerLoop() }
    }

    private static func makeFile(url: URL, channels: Int,
                                 sampleRate: Double)
        throws -> AVAudioFile {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        return try AVAudioFile(
            forWriting: url, settings: settings,
            commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// Audio-thread write. `wetL`/`wetR` are nil on paths with
    /// no monitor-chain tap (iOS input tap): the wet file then
    /// gets silence rather than a DI copy passed off as wet.
    /// While punched out, silence is written on all channels so
    /// the take timeline never shifts.
    func write(di: UnsafePointer<Float>,
               wetL: UnsafePointer<Float>?,
               wetR: UnsafePointer<Float>?, frames: Int) {
        guard frames > 0 else { return }
        lock.lock()
        guard accepting else {
            lock.unlock()
            return
        }
        let active = punchActive
        for frame in 0..<frames {
            if count == capacityFrames {
                readIndex = (readIndex + 1) % capacityFrames
                count -= 1
                droppedFrames += 1
            }
            let base = writeIndex * 3
            if active {
                storage[base] = di[frame]
                storage[base + 1] = wetL?[frame] ?? 0
                storage[base + 2] = wetR?[frame] ?? 0
            } else {
                storage[base] = 0
                storage[base + 1] = 0
                storage[base + 2] = 0
            }
            writeIndex = (writeIndex + 1) % capacityFrames
            count += 1
            totalFrames += 1
        }
        lock.unlock()
        writerSemaphore.signal()
    }

    /// Punch gate, driven from the transport (main actor).
    /// Segment boundaries are stamped in take frames, accurate
    /// to the chunk in flight when the gate flips.
    func setPunchActive(_ active: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, active != punchActive else { return }
        punchActive = active
        if active {
            segmentStart = totalFrames
        } else if let start = segmentStart {
            if totalFrames > start {
                punchSegments.append(start...(totalFrames - 1))
            }
            segmentStart = nil
        }
    }

    /// Stop accepting audio, drain the ring to disk, close the
    /// files and report. Completion runs on the writer queue.
    func finish(completion: @escaping @Sendable (TakeInfo) -> Void) {
        lock.lock()
        accepting = false
        if punchActive, let start = segmentStart,
           totalFrames > start {
            punchSegments.append(start...(totalFrames - 1))
        }
        punchActive = false
        segmentStart = nil
        finishCompletion = completion
        lock.unlock()
        writerSemaphore.signal()
    }

    private func writerLoop() {
        var scratch = [Float](repeating: 0, count: 16_384 * 3)
        while true {
            _ = writerSemaphore.wait(timeout: .now() + 0.2)
            while drainOnce(into: &scratch) {}
            lock.lock()
            let done = !accepting && count == 0
            let completion = done ? finishCompletion : nil
            if done { finishCompletion = nil }
            lock.unlock()
            if done {
                if peakBucketCount > 0 {
                    diPeaks.append(peakBucketMax)
                    peakBucketMax = 0
                    peakBucketCount = 0
                }
                // Closing the files flushes the WAV headers.
                diFile = nil
                wetFile = nil
                lock.lock()
                let info = TakeInfo(
                    directory: directory, diURL: diURL,
                    wetURL: wetURL, sampleRate: sampleRate,
                    frameCount: writtenFrames,
                    droppedFrames: droppedFrames,
                    punchSegments: punchSegments,
                    diPeaks: diPeaks,
                    punchInQuarter: punchInQuarter,
                    punchOutQuarter: punchOutQuarter)
                lock.unlock()
                completion?(info)
                return
            }
        }
    }

    /// Copy up to one scratch buffer out of the ring and write
    /// it. Returns false when the ring is empty.
    private func drainOnce(into scratch: inout [Float]) -> Bool {
        lock.lock()
        let frames = min(count, scratch.count / 3)
        guard frames > 0 else {
            lock.unlock()
            return false
        }
        for frame in 0..<frames {
            let source = ((readIndex + frame) % capacityFrames) * 3
            scratch[frame * 3] = storage[source]
            scratch[frame * 3 + 1] = storage[source + 1]
            scratch[frame * 3 + 2] = storage[source + 2]
        }
        readIndex = (readIndex + frames) % capacityFrames
        count -= frames
        lock.unlock()

        guard let diFormat = AVAudioFormat(
                standardFormatWithSampleRate: sampleRate,
                channels: 1),
              let wetFormat = AVAudioFormat(
                standardFormatWithSampleRate: sampleRate,
                channels: 2),
              let diBuffer = AVAudioPCMBuffer(
                pcmFormat: diFormat,
                frameCapacity: AVAudioFrameCount(frames)),
              let wetBuffer = AVAudioPCMBuffer(
                pcmFormat: wetFormat,
                frameCapacity: AVAudioFrameCount(frames)),
              let diChannels = diBuffer.floatChannelData,
              let wetChannels = wetBuffer.floatChannelData
        else { return true }
        diBuffer.frameLength = AVAudioFrameCount(frames)
        wetBuffer.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames {
            let di = scratch[frame * 3]
            diChannels[0][frame] = di
            wetChannels[0][frame] = scratch[frame * 3 + 1]
            wetChannels[1][frame] = scratch[frame * 3 + 2]
            peakBucketMax = max(peakBucketMax, abs(di))
            peakBucketCount += 1
            if peakBucketCount == Self.peakBucketFrames {
                diPeaks.append(peakBucketMax)
                peakBucketMax = 0
                peakBucketCount = 0
            }
        }
        // A failed write (disk full) must not kill the writer
        // loop or the monitor; the short file + dropped count
        // are what the UI reports.
        try? diFile?.write(from: diBuffer)
        try? wetFile?.write(from: wetBuffer)
        writtenFrames += Int64(frames)
        return true
    }
}

/// Device-reported latency breakdown for the calibration
/// wizard. Drivers do not always report truthfully (the report
/// this implements flags exactly that), so this is an estimate
/// to seed the manual compensation slider, never a lock.
struct LatencyEstimate: Equatable, Sendable {
    var inputMs: Double
    var outputMs: Double
    /// One I/O buffer period; round trip crosses two.
    var bufferMs: Double
    /// True when the device/session actually reported latency
    /// values (vs. buffer-only fallback).
    var deviceReported: Bool

    var roundTripMs: Double { inputMs + outputMs + 2 * bufferMs }
    /// Suggested judge compensation: the detection path is
    /// input latency + one buffer + pitch-detection allowance
    /// (~one slow YIN hop), not the full round trip.
    var suggestedCompensationMs: Double {
        min(120, max(0, inputMs + bufferMs + 10))
    }
}

#if os(macOS)
/// Live monitor parameters read by the HAL IO thread once per
/// block. Gains/gate/PDC change while monitoring (fader drags);
/// everything structural (device, channel, preset, delay/reverb
/// amounts) restarts the chain, exactly like REAPER applying
/// device settings.
final class MonitorLiveParams: @unchecked Sendable {
    private let lock = NSLock()
    private var inputGain: Float = 1
    private var guitarVolume: Float = 1
    private var gateThreshold: Double = 0
    private var pdcSeconds: Double = 0

    func update(inputGain: Float, guitarVolume: Float,
                gateThreshold: Double, pdcSeconds: Double) {
        lock.lock()
        self.inputGain = inputGain
        self.guitarVolume = guitarVolume
        self.gateThreshold = gateThreshold
        self.pdcSeconds = pdcSeconds
        lock.unlock()
    }

    func snapshot() -> (inputGain: Float, guitarVolume: Float,
                        gateThreshold: Double, pdcSeconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (inputGain, guitarVolume, gateThreshold, pdcSeconds)
    }
}

/// One RBJ biquad section, state confined to the IO thread.
struct MonitorBiquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0
    var a1: Float = 0, a2: Float = 0
    private var x1: Float = 0, x2: Float = 0
    private var y1: Float = 0, y2: Float = 0

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x
        y2 = y1; y1 = y
        return y
    }

    static func highPass(frequency: Double, q: Double,
                         sampleRate: Double) -> MonitorBiquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q)
        let c = cos(w)
        let a0 = 1 + alpha
        return MonitorBiquad(
            b0: Float((1 + c) / 2 / a0), b1: Float(-(1 + c) / a0),
            b2: Float((1 + c) / 2 / a0),
            a1: Float(-2 * c / a0), a2: Float((1 - alpha) / a0))
    }

    static func lowPass(frequency: Double, q: Double,
                        sampleRate: Double) -> MonitorBiquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q)
        let c = cos(w)
        let a0 = 1 + alpha
        return MonitorBiquad(
            b0: Float((1 - c) / 2 / a0), b1: Float((1 - c) / a0),
            b2: Float((1 - c) / 2 / a0),
            a1: Float(-2 * c / a0), a2: Float((1 - alpha) / a0))
    }

    static func highShelf(frequency: Double, gainDb: Double,
                          sampleRate: Double) -> MonitorBiquad {
        let a = pow(10, gainDb / 40)
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / 2 * sqrt(2)
        let c = cos(w)
        let root = 2 * sqrt(a) * alpha
        let a0 = (a + 1) - (a - 1) * c + root
        return MonitorBiquad(
            b0: Float(a * ((a + 1) + (a - 1) * c + root) / a0),
            b1: Float(-2 * a * ((a - 1) + (a + 1) * c) / a0),
            b2: Float(a * ((a + 1) + (a - 1) * c - root) / a0),
            a1: Float(2 * ((a - 1) - (a + 1) * c) / a0),
            a2: Float(((a + 1) - (a - 1) * c - root) / a0))
    }

    static func peaking(frequency: Double, gainDb: Double,
                        q: Double,
                        sampleRate: Double) -> MonitorBiquad {
        let a = pow(10, gainDb / 40)
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q)
        let c = cos(w)
        let a0 = 1 + alpha / a
        return MonitorBiquad(
            b0: Float((1 + alpha * a) / a0),
            b1: Float(-2 * c / a0),
            b2: Float((1 - alpha * a) / a0),
            a1: Float(-2 * c / a0),
            a2: Float((1 - alpha / a) / a0))
    }
}

/// REAPER-model CoreAudio duplex monitor (macOS).
///
/// REAPER's CoreAudio backend opens ONE device for input and
/// output (an aggregate device when they differ, created in
/// Audio MIDI Setup or by the app) and runs a single HAL IOProc:
/// the callback receives the device's input buffers and fills
/// its output buffers in the same cycle. It never routes live
/// input through AVAudioEngine, whose input node cannot be
/// retargeted to a non-default device: setting
/// kAudioOutputUnitProperty_CurrentDevice returns noErr and even
/// reads back the requested device, yet the engine keeps reading
/// its internal CADefaultDeviceAggregate — selectable device, no
/// input level, no monitor output, no error. That is the bug
/// this replaces; Ardour/JACK CoreAudio backends likewise drive
/// the HAL device directly with an aggregate for split devices.
///
/// Chain per block: extract chosen input channel (or mono mix of
/// the input device's channels only) -> raw tap for analysis ->
/// input gain -> preset EQ/drive -> delay -> reverb -> hosted AU
/// effects (renderBlock) -> PDC delay -> monitor volume/gate ->
/// output channels 1-2 of the output device (offset inside an
/// aggregate). Bypass preset with no delay/reverb is flat
/// passthrough. All buffers are preallocated; the IO thread
/// allocates nothing.
final class CoreAudioDuplexMonitor: @unchecked Sendable {
    private let deviceID: AudioDeviceID
    private let inputChannelOffset: Int
    private let inputDeviceChannels: Int
    private let selectedChannel: Int
    private let outputChannelOffset: Int
    private let sampleRate: Double
    private let preset: LiveAudioController.MonitorPreset
    private let delayMix: Double
    private let delayTime: Double
    private let reverbMix: Double
    private let params: MonitorLiveParams
    private let pluginUnits: [AVAudioUnit]
    private let onInput: (UnsafePointer<Float>, Int, Double) -> Void
    /// Active take recorder, if any (shared box: recording can
    /// start/stop while the IOProc runs).
    private let takeRecorderBox: TakeRecorderBox
    var onDeviceChange: (() -> Void)?

    private var ioProcID: AudioDeviceIOProcID?
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var aliveAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private var rateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private let maxFrames = 8192
    private let mono: UnsafeMutablePointer<Float>
    private let inL: UnsafeMutablePointer<Float>
    private let inR: UnsafeMutablePointer<Float>
    private let outL: UnsafeMutablePointer<Float>
    private let outR: UnsafeMutablePointer<Float>
    private let pluginOutputList:
        UnsafeMutableAudioBufferListPointer
    private var sampleTime: Float64 = 0
    private var gateOpen: Float = 1

    private var biquads: [MonitorBiquad] = []
    private var delayBuffer: [Float]
    private var delayIndex = 0
    private var pdcBuffer: [Float]
    private var pdcIndex = 0
    // Schroeder reverb: 4 parallel damped combs + 2 allpass.
    private var combBuffers: [[Float]] = []
    private var combIndices: [Int] = [0, 0, 0, 0]
    private var combDamp: [Float] = [0, 0, 0, 0]
    private var allpassBuffers: [[Float]] = []
    private var allpassIndices: [Int] = [0, 0]

    init(deviceID: UInt32, inputChannelOffset: Int,
         inputDeviceChannels: Int, selectedChannel: Int,
         outputChannelOffset: Int, sampleRate: Double,
         preset: LiveAudioController.MonitorPreset,
         delayMix: Double, delayTime: Double, reverbMix: Double,
         params: MonitorLiveParams, pluginUnits: [AVAudioUnit],
         takeRecorderBox: TakeRecorderBox,
         onInput: @escaping (UnsafePointer<Float>, Int,
                             Double) -> Void) {
        self.deviceID = AudioDeviceID(deviceID)
        self.inputChannelOffset = inputChannelOffset
        self.inputDeviceChannels = inputDeviceChannels
        self.selectedChannel = selectedChannel
        self.outputChannelOffset = outputChannelOffset
        self.sampleRate = sampleRate
        self.preset = preset
        self.delayMix = delayMix
        self.delayTime = delayTime
        self.reverbMix = reverbMix
        self.params = params
        self.pluginUnits = pluginUnits
        self.takeRecorderBox = takeRecorderBox
        self.onInput = onInput
        mono = .allocate(capacity: maxFrames)
        inL = .allocate(capacity: maxFrames)
        inR = .allocate(capacity: maxFrames)
        outL = .allocate(capacity: maxFrames)
        outR = .allocate(capacity: maxFrames)
        // AudioBufferList carries one inline AudioBuffer;
        // allocate raw space for the second stereo buffer.
        let listBytes = MemoryLayout<AudioBufferList>.size
            + MemoryLayout<AudioBuffer>.size
        let listRaw = UnsafeMutableRawPointer.allocate(
            byteCount: listBytes,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        listRaw.initializeMemory(
            as: UInt8.self, repeating: 0, count: listBytes)
        pluginOutputList = UnsafeMutableAudioBufferListPointer(
            listRaw.assumingMemoryBound(to: AudioBufferList.self))
        delayBuffer = [Float](
            repeating: 0, count: max(1, Int(sampleRate * 2)))
        pdcBuffer = [Float](
            repeating: 0, count: max(1, Int(sampleRate * 2)))
        switch preset {
        case .bypass:
            break
        case .clean, .acoustic:
            biquads = [
                .highPass(frequency: 70, q: 0.707,
                          sampleRate: sampleRate),
                .highShelf(frequency: 5000,
                           gainDb: preset == .acoustic ? 3 : 1.5,
                           sampleRate: sampleRate),
            ]
        case .crunch, .lead:
            biquads = [
                .peaking(frequency: 900, gainDb: 2, q: 0.9,
                         sampleRate: sampleRate),
                .lowPass(frequency: 6500, q: 0.707,
                         sampleRate: sampleRate),
            ]
        }
        if reverbMix > 0.01 {
            let scale = sampleRate / 44100
            combBuffers = [1116, 1188, 1277, 1356].map {
                [Float](repeating: 0,
                        count: max(1, Int(Double($0) * scale)))
            }
            allpassBuffers = [556, 441].map {
                [Float](repeating: 0,
                        count: max(1, Int(Double($0) * scale)))
            }
        }
    }

    deinit {
        mono.deallocate()
        inL.deallocate()
        inR.deallocate()
        outL.deallocate()
        outR.deallocate()
        UnsafeMutableRawPointer(
            pluginOutputList.unsafeMutablePointer).deallocate()
    }

    /// Prepare hosted AU effects for renderBlock use, create
    /// the IOProc on the duplex device and start it. Any
    /// failure is returned as an OSStatus for the caller to
    /// report; nothing runs half-started.
    func start() -> OSStatus {
        if !pluginUnits.isEmpty {
            guard let stereo = AVAudioFormat(
                standardFormatWithSampleRate: sampleRate,
                channels: 2) else { return OSStatus(paramErr) }
            for unit in pluginUnits {
                let au = unit.auAudioUnit
                do {
                    if au.inputBusses.count > 0 {
                        try au.inputBusses[0].setFormat(stereo)
                    }
                    if au.outputBusses.count > 0 {
                        try au.outputBusses[0].setFormat(stereo)
                    }
                } catch {
                    return OSStatus(paramErr)
                }
                au.maximumFramesToRender = AVAudioFrameCount(maxFrames)
                do {
                    try au.allocateRenderResources()
                } catch {
                    return OSStatus(paramErr)
                }
            }
        }
        var procID: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(
            &procID, deviceID, nil) { [weak self] _,
                inInputData, _, outOutputData, _ in
            self?.render(input: inInputData, output: outOutputData)
        }
        guard status == noErr, let procID else { return status }
        ioProcID = procID
        status = AudioDeviceStart(deviceID, procID)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, procID)
            ioProcID = nil
            return status
        }
        // REAPER-style device-change handling: if the device
        // dies or its rate changes under us, ask the controller
        // to rebuild instead of running silent. Added after
        // start so our own rate/buffer requests do not fire it.
        let block: AudioObjectPropertyListenerBlock = {
            [weak self] _, _ in
            self?.onDeviceChange?()
        }
        listenerBlock = block
        AudioObjectAddPropertyListenerBlock(
            deviceID, &aliveAddress, DispatchQueue.main, block)
        AudioObjectAddPropertyListenerBlock(
            deviceID, &rateAddress, DispatchQueue.main, block)
        return noErr
    }

    func stop() {
        if let listenerBlock {
            AudioObjectRemovePropertyListenerBlock(
                deviceID, &aliveAddress, DispatchQueue.main,
                listenerBlock)
            AudioObjectRemovePropertyListenerBlock(
                deviceID, &rateAddress, DispatchQueue.main,
                listenerBlock)
            self.listenerBlock = nil
        }
        if let ioProcID {
            AudioDeviceStop(deviceID, ioProcID)
            AudioDeviceDestroyIOProcID(deviceID, ioProcID)
            self.ioProcID = nil
        }
        for unit in pluginUnits {
            unit.auAudioUnit.deallocateRenderResources()
        }
    }

    /// HAL IO thread. No allocation, no publishing: extract,
    /// tap raw mono for analysis, process, write outputs.
    private func render(input: UnsafePointer<AudioBufferList>,
                        output: UnsafeMutablePointer<AudioBufferList>) {
        let outBuffers = UnsafeMutableAudioBufferListPointer(output)
        // Silence every output channel first; we then write the
        // monitor pair. Other clients of the device are mixed
        // by the HAL, so this never silences score playback.
        for buffer in outBuffers {
            if let data = buffer.mData {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
        }
        let inBuffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: input))
        guard let first = inBuffers.first, first.mData != nil,
              first.mNumberChannels > 0 else { return }
        let frames = Int(first.mDataByteSize)
            / (MemoryLayout<Float>.size
               * Int(first.mNumberChannels))
        guard frames > 0 else { return }

        // Flatten (buffer, channel) addressing: HAL streams may
        // be interleaved in one buffer or one buffer per channel.
        func channelPointer(_ channel: Int)
            -> (UnsafeMutablePointer<Float>, Int)? {
            var remaining = channel
            for buffer in inBuffers {
                let channels = Int(buffer.mNumberChannels)
                if remaining < channels {
                    guard let data = buffer.mData else { return nil }
                    return (data.assumingMemoryBound(to: Float.self)
                                .advanced(by: remaining),
                            channels)
                }
                remaining -= channels
            }
            return nil
        }
        let totalInputChannels = inBuffers.reduce(0) {
            $0 + Int($1.mNumberChannels)
        }

        var offset = 0
        while offset < frames {
            let chunk = min(maxFrames, frames - offset)
            // Extract mono: chosen channel, or mix of exactly
            // the input device's channels (never the output
            // device's inputs inside an aggregate).
            if selectedChannel >= 1,
               let (pointer, stride) = channelPointer(
                   inputChannelOffset + selectedChannel - 1) {
                for frame in 0..<chunk {
                    mono[frame] = pointer[(offset + frame) * stride]
                }
            } else {
                let start = min(inputChannelOffset,
                                max(0, totalInputChannels - 1))
                let count = max(1, min(inputDeviceChannels,
                                       totalInputChannels - start))
                for frame in 0..<chunk { mono[frame] = 0 }
                for channel in start..<(start + count) {
                    guard let (pointer, stride) =
                        channelPointer(channel) else { continue }
                    for frame in 0..<chunk {
                        mono[frame] += pointer[
                            (offset + frame) * stride]
                    }
                }
                let scale = Float(1) / Float(count)
                for frame in 0..<chunk { mono[frame] *= scale }
            }
            onInput(mono, chunk, sampleRate)
            processChunk(frames: chunk)
            // Take tap: DI is the raw mono (processChunk does
            // not mutate it), wet is the processed monitor pair
            // exactly as heard. Punch gating lives in the
            // recorder; outside the region it writes silence.
            takeRecorderBox.current()?.write(
                di: mono, wetL: inL, wetR: inR, frames: chunk)
            writeOutput(buffers: outBuffers, frames: chunk,
                        offset: offset)
            offset += chunk
        }
    }

    private func processChunk(frames: Int) {
        let live = params.snapshot()
        var sumSquares: Float = 0
        for frame in 0..<frames {
            sumSquares += mono[frame] * mono[frame]
        }
        let rms = sqrt(sumSquares / Float(max(1, frames)))
        let gateTarget: Float = live.gateThreshold <= 0
            || Double(rms) > live.gateThreshold ? 1 : 0
        let gateCoeff = Float(1 - exp(
            -Double(frames) / (sampleRate * 0.01)))
        gateOpen += (gateTarget - gateOpen) * gateCoeff

        let drive: Float = preset == .lead ? 6
            : preset == .crunch ? 3.5 : 1
        let driveWet: Float = preset == .lead ? 0.72
            : preset == .crunch ? 0.55 : 0
        let delaySamples = min(
            delayBuffer.count - 1,
            max(1, Int(delayTime * sampleRate)))
        let pdcSamples = min(
            pdcBuffer.count - 1,
            max(0, Int(live.pdcSeconds * sampleRate)))
        for frame in 0..<frames {
            var x = mono[frame] * live.inputGain
            for index in biquads.indices {
                x = biquads[index].process(x)
            }
            if driveWet > 0 {
                x = x * (1 - driveWet)
                    + tanh(x * drive) * 0.7 * driveWet
            }
            if delayMix > 0.01 {
                let read = (delayIndex - delaySamples
                    + delayBuffer.count) % delayBuffer.count
                let wet = delayBuffer[read]
                delayBuffer[delayIndex] = x + wet * 0.35
                delayIndex = (delayIndex + 1) % delayBuffer.count
                x += wet * Float(delayMix)
            }
            if reverbMix > 0.01, !combBuffers.isEmpty {
                var wet: Float = 0
                for comb in combBuffers.indices {
                    let index = combIndices[comb]
                    let value = combBuffers[comb][index]
                    combDamp[comb] = value * 0.7
                        + combDamp[comb] * 0.3
                    combBuffers[comb][index] =
                        x * 0.25 + combDamp[comb] * 0.84
                    combIndices[comb] =
                        (index + 1) % combBuffers[comb].count
                    wet += value
                }
                wet *= 0.25
                for stage in allpassBuffers.indices {
                    let index = allpassIndices[stage]
                    let buffered = allpassBuffers[stage][index]
                    let value = -wet + buffered
                    allpassBuffers[stage][index] =
                        wet + buffered * 0.5
                    allpassIndices[stage] =
                        (index + 1) % allpassBuffers[stage].count
                    wet = value
                }
                x += wet * Float(reverbMix)
            }
            if pdcSamples > 0 {
                let read = (pdcIndex - pdcSamples
                    + pdcBuffer.count) % pdcBuffer.count
                let delayed = pdcBuffer[read]
                pdcBuffer[pdcIndex] = x
                pdcIndex = (pdcIndex + 1) % pdcBuffer.count
                x = delayed
            }
            let y = x * live.guitarVolume * gateOpen
            inL[frame] = y
            inR[frame] = y
        }
        renderPlugins(frames: frames)
    }

    /// Hosted AU effects via renderBlock (the realtime-safe
    /// AUAudioUnit entry point), stereo in/out, in place through
    /// the preallocated buffers.
    private func renderPlugins(frames: Int) {
        guard !pluginUnits.isEmpty else { return }
        for unit in pluginUnits {
            pluginOutputList.count = 2
            pluginOutputList[0].mNumberChannels = 1
            pluginOutputList[0].mDataByteSize =
                UInt32(frames * MemoryLayout<Float>.size)
            pluginOutputList[0].mData =
                UnsafeMutableRawPointer(outL)
            pluginOutputList[1].mNumberChannels = 1
            pluginOutputList[1].mDataByteSize =
                UInt32(frames * MemoryLayout<Float>.size)
            pluginOutputList[1].mData =
                UnsafeMutableRawPointer(outR)
            var flags = AudioUnitRenderActionFlags()
            var timestamp = AudioTimeStamp()
            timestamp.mSampleTime = sampleTime
            timestamp.mFlags = .sampleTimeValid
            let sourceL = inL
            let sourceR = inR
            let status = unit.auAudioUnit.renderBlock(
                &flags, &timestamp, AVAudioFrameCount(frames), 0,
                pluginOutputList.unsafeMutablePointer) {
                    _, _, pullFrames, _, inputData in
                let buffers = UnsafeMutableAudioBufferListPointer(
                    inputData)
                guard buffers.count >= 2 else {
                    return OSStatus(paramErr)
                }
                buffers[0].mNumberChannels = 1
                buffers[0].mDataByteSize = UInt32(
                    Int(pullFrames) * MemoryLayout<Float>.size)
                buffers[0].mData = UnsafeMutableRawPointer(sourceL)
                buffers[1].mNumberChannels = 1
                buffers[1].mDataByteSize = UInt32(
                    Int(pullFrames) * MemoryLayout<Float>.size)
                buffers[1].mData = UnsafeMutableRawPointer(sourceR)
                return noErr
            }
            if status == noErr {
                memcpy(inL, outL,
                       frames * MemoryLayout<Float>.size)
                memcpy(inR, outR,
                       frames * MemoryLayout<Float>.size)
            }
        }
        sampleTime += Float64(frames)
    }

    private func writeOutput(
        buffers: UnsafeMutableAudioBufferListPointer,
        frames: Int, offset: Int) {
        func write(channel: Int,
                   source: UnsafeMutablePointer<Float>) {
            var remaining = channel
            for buffer in buffers {
                let channels = Int(buffer.mNumberChannels)
                if remaining < channels {
                    guard let data = buffer.mData else { return }
                    let pointer = data
                        .assumingMemoryBound(to: Float.self)
                        .advanced(by: remaining)
                    for frame in 0..<frames {
                        pointer[(offset + frame) * channels] =
                            source[frame]
                    }
                    return
                }
                remaining -= channels
            }
        }
        write(channel: outputChannelOffset, source: inL)
        write(channel: outputChannelOffset + 1, source: inR)
    }
}
#endif

/// Guitar monitoring + tuner + pitch tracking for note feedback.
/// Owns a dedicated AVAudioEngine so the playback graph is never
/// disturbed. Starting is guarded against double-taps and the chain
/// is rebuilt cleanly on every change (audit B14: leaked nodes /
/// double start in the web version).
///
/// Input channel selection is real: the input unit's channel map
/// routes exactly the chosen device channel into the graph, and the
/// analysis tap additionally extracts that channel if the buffer
/// still arrives multichannel (defense in depth). Device, channel,
/// preset and levels are remembered across launches.
@MainActor
final class LiveAudioController: ObservableObject {
    @Published private(set) var isMonitoring = false
    @Published private(set) var isStarting = false
    @Published private(set) var inputLevel: Double = 0
    /// Unthrottled input level for the 60 fps meter: updated on
    /// every analysis batch (~5 ms hops) but deliberately NOT
    /// @Published, so sampling it from the meter's TimelineView
    /// does not invalidate the whole panel 60x/s. `inputLevel`
    /// above stays the coarse published value.
    private(set) var rawInputLevel: Double = 0
    /// True input peak (0...1+, unscaled) and a clip latch
    /// (peak >= 0.99 within the last 2 s) for the input meter.
    private(set) var rawInputPeak: Double = 0
    private(set) var inputClipped: Bool = false
    private var lastClipAt = Date.distantPast
    /// Tuner calibration A4 (Hz), persisted; drives the pitch
    /// tracker's reference and the tuner readout.
    @Published var a4Reference: Double =
        UserDefaults.standard.object(forKey: "tunerA4Reference")
            as? Double ?? 440 {
        didSet {
            let clamped = min(466, max(415, a4Reference))
            if clamped != a4Reference { a4Reference = clamped }
            UserDefaults.standard.set(clamped,
                                      forKey: "tunerA4Reference")
            pitchTracker.referenceFrequency = clamped
        }
    }
    /// Stabilized tuner readout (median/EMA smoothing, note
    /// hysteresis, hold-and-fade on weak signal). Published at
    /// most ~20x/s and only on a material change, so the tuner
    /// popover does not redraw on every analysis hop. Raw
    /// per-hop frames still go to note feedback untouched.
    @Published private(set) var tunerReading: TunerReading? = nil
    private var tunerStabilizer = TunerReadingStabilizer()
    @Published private(set) var permissionDenied = false
    /// Last start/engine failure, for UI state; failures also go
    /// through `onError` so DocumentStore can toast them. A
    /// failed start never leaves a half-built engine behind.
    @Published private(set) var lastError: String? = nil
    var onError: (@MainActor (String) -> Void)?
    /// Frames dropped by analysis backpressure (ring overflow).
    @Published private(set) var droppedAnalysisFrames: Int64 = 0
    @Published var inputDevices: [AudioDeviceInfo] = []
    @Published var outputDevices: [AudioDeviceInfo] = []
    @Published var selectedInputID: String = "" {
        didSet { persistSelection() }
    }
    @Published var selectedOutputID: String = "" {
        didSet { persistSelection() }
    }
    /// 0 = mono mix of all channels, 1...N = that device channel.
    @Published var inputChannel: Int = 0 {
        didSet {
            UserDefaults.standard.set(inputChannel,
                                      forKey: "liveInputChannel")
        }
    }
    /// Flat by default: direct passthrough, no amp/EQ coloration.
    /// Amp presets and effects only apply when the user picks them;
    /// a saved preference (loaded in init) is never overwritten.
    @Published var preset: MonitorPreset = .bypass {
        didSet {
            UserDefaults.standard.set(preset.rawValue,
                                      forKey: "livePreset")
        }
    }
    /// Not @Published (same for guitarVolume below): publishing
    /// every drag tick invalidated every panel observing the
    /// live controller and wrote UserDefaults per tick. The
    /// slider keeps a local mirror; here a tick only retargets
    /// the gain ramp, and persistence is coalesced.
    var inputGain: Double = 1.0 {
        didSet {
            applyMix()
            schedulePersistMix()
        }
    }
    /// 0 = noise gate off (true passthrough, no chopped attacks).
    @Published var gateThreshold: Double = 0 {
        didSet {
            UserDefaults.standard.set(gateThreshold, forKey: "liveGate")
            syncMonitorParams()
        }
    }
    var guitarVolume: Double = 1.0 {
        didSet {
            applyMix()
            schedulePersistMix()
        }
    }
    /// Effects default off; raising the slider enables them.
    @Published var reverbMix: Double = 0 {
        didSet {
            UserDefaults.standard.set(reverbMix, forKey: "liveReverbMix")
        }
    }
    @Published var delayMix: Double = 0.0 {
        didSet {
            UserDefaults.standard.set(delayMix, forKey: "liveDelayMix")
        }
    }
    @Published var delayTime: Double = 0.375 {
        didSet {
            UserDefaults.standard.set(delayTime, forKey: "liveDelayTime")
        }
    }
    /// I/O buffer size for the interface. Balanced 256 by default;
    /// a saved choice (loaded in init) is never overwritten by the
    /// default, by low-latency toggling, or at launch. Only an
    /// explicit picker change, the low-latency switch, or overload
    /// protection (with an on-screen notice) changes it.
    @Published var bufferSize: AudioBufferSize = .frames256 {
        didSet {
            UserDefaults.standard.set(bufferSize.rawValue,
                                      forKey: "liveBufferSize")
        }
    }
    /// Sample-rate preference; follows the device by default.
    @Published var sampleRatePreference: AudioSampleRatePreference
        = .followDevice {
        didSet {
            UserDefaults.standard.set(sampleRatePreference.rawValue,
                                      forKey: "liveSampleRate")
        }
    }
    /// Step the buffer up automatically on CPU overload / glitches.
    @Published var overloadProtectionEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(overloadProtectionEnabled,
                                      forKey: "liveOverloadProtection")
        }
    }
    /// Actual values read back from the device / session (the
    /// request is best-effort; these are what is really running).
    @Published private(set) var actualInputBufferFrames: Int? = nil
    @Published private(set) var actualOutputBufferFrames: Int? = nil
    @Published private(set) var currentSampleRate: Double? = nil
    /// Explicit rates the selected device(s) advertise; empty
    /// means unknown (offer all, read back the result).
    @Published private(set) var supportedSampleRates: [Int] = []
    /// Smoothed render/analysis load, 0...1+ of real time.
    @Published private(set) var renderLoad: Double = 0
    /// Set when overload protection raised the buffer; the panel
    /// shows it until dismissed or the buffer is changed manually.
    @Published private(set) var overloadNotice: AudioOverloadNotice?
        = nil
    /// Buffer to return to when low-latency mode is switched off,
    /// so toggling never loses the user's previous choice.
    private var bufferBeforeLowLatency: AudioBufferSize? = nil

    var lowLatencyMode: Bool { bufferSize.isLowLatency }

    /// Estimated one-way buffer latency in milliseconds (buffer
    /// only; converter and driver safety offsets are not included).
    var estimatedBufferLatencyMs: Double? {
        guard let rate = currentSampleRate, rate > 0 else {
            return nil
        }
        let frames = actualInputBufferFrames ?? bufferSize.rawValue
        return Double(frames) / rate * 1000
    }

    /// Low-latency switch: on = 128 frames (64 stays 64 if already
    /// chosen), off = back to the buffer in use before, or the
    /// balanced 256 when there is none.
    func setLowLatencyMode(_ enabled: Bool) {
        if enabled {
            guard !bufferSize.isLowLatency else { return }
            bufferBeforeLowLatency = bufferSize
            UserDefaults.standard.set(bufferSize.rawValue,
                                      forKey: "liveBufferBeforeLowLatency")
            bufferSize = .frames128
        } else {
            guard bufferSize.isLowLatency else { return }
            let restore = bufferBeforeLowLatency
            bufferSize = restore.flatMap { $0.isLowLatency ? nil : $0 } ?? .frames256
        }
        overloadNotice = nil
        applyAudioSettings()
    }

    func dismissOverloadNotice() {
        overloadNotice = nil
    }

    /// Explicit picker changes (as opposed to overload step-ups,
    /// which set `bufferSize` directly and must keep their notice
    /// on screen instead of being dismissed by the picker's
    /// change handler).
    func userSetBufferSize(_ size: AudioBufferSize) {
        guard size != bufferSize else { return }
        bufferSize = size
        overloadNotice = nil
        applyAudioSettings()
    }

    func userSetSampleRatePreference(
        _ preference: AudioSampleRatePreference) {
        guard preference != sampleRatePreference else { return }
        sampleRatePreference = preference
        applyAudioSettings()
    }

    enum MonitorPreset: String, CaseIterable {
        case clean, crunch, lead, acoustic, bypass
    }

    /// Pitch tracker fed by the input tap; the feedback controller
    /// configures it (chord analysis, expected range, gate).
    nonisolated let pitchTracker = PitchTracker()
    /// Called on the main actor for every analysis hop (~5.3 ms).
    var onPitchFrame: (@MainActor (PitchFrame) -> Void)?

    // MARK: Recording take (DI + wet, punch-in/out)

    @Published private(set) var isRecordingTake = false
    /// True while the punch gate is open (audio, not silence,
    /// is being written). Without a punch region the gate is
    /// open for the whole take.
    @Published private(set) var takePunchActive = false
    @Published private(set) var lastTake: TakeInfo?
    @Published private(set) var takeError: String?
    /// Which take file is playing back (true = wet, false = DI,
    /// nil = stopped).
    @Published private(set) var playingTakeWet: Bool?
    private nonisolated let takeRecorderBox = TakeRecorderBox()
    private var takePunchInQuarter: Double?
    private var takePunchOutQuarter: Double?
    private var takePlayer: AVAudioPlayer?
    private var takePlaybackReset: DispatchWorkItem?

    /// Start a take into ~/Music/InstPro Takes/<timestamp>/.
    /// Requires monitoring (the take taps the monitor chain).
    /// With a punch region, audio is only written while the
    /// transport is inside it (see updateTakeTransport);
    /// without one, the whole take records. Changing device /
    /// preset / channel rebuilds the chain and ends the take
    /// (stop() finalizes it) -- basic-version boundary.
    func startTake(punchInQuarter: Double?,
                   punchOutQuarter: Double?) {
        guard isMonitoring, !isRecordingTake else { return }
        stopTakePlayback()
        takeError = nil
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = FileManager.default.urls(
            for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base
            .appendingPathComponent("InstPro Takes")
            .appendingPathComponent(
                formatter.string(from: Date()))
        do {
            let recorder = try TakeRecorder(
                directory: directory, sampleRate: sampleRate,
                punchInQuarter: punchInQuarter,
                punchOutQuarter: punchOutQuarter)
            takePunchInQuarter = punchInQuarter
            takePunchOutQuarter = punchOutQuarter
            takeRecorderBox.set(recorder)
            isRecordingTake = true
            // No punch region: gate open immediately. With one,
            // the next transport tick decides.
            let open = punchInQuarter == nil
            recorder.setPunchActive(open)
            takePunchActive = open
        } catch {
            takeError = error.localizedDescription
            onError?("take-record-failed: "
                + error.localizedDescription)
        }
    }

    /// Transport position feed (30 Hz playhead tick, forwarded
    /// by FeedbackController whether judging is on or not).
    /// Punch gate follows the region; loop wraps re-enter it
    /// naturally and append another segment.
    func updateTakeTransport(quarter: Double, isPlaying: Bool) {
        guard isRecordingTake,
              let recorder = takeRecorderBox.current() else {
            return
        }
        let open: Bool
        if let punchIn = takePunchInQuarter,
           let punchOut = takePunchOutQuarter {
            open = isPlaying && quarter >= punchIn
                && quarter < punchOut
        } else {
            open = true
        }
        if open != takePunchActive {
            recorder.setPunchActive(open)
            takePunchActive = open
        }
    }

    func stopTake() {
        guard isRecordingTake,
              let recorder = takeRecorderBox.current() else {
            return
        }
        takeRecorderBox.set(nil)
        isRecordingTake = false
        takePunchActive = false
        takePunchInQuarter = nil
        takePunchOutQuarter = nil
        recorder.finish { [weak self] info in
            Task { @MainActor [weak self] in
                self?.lastTake = info
            }
        }
    }

    /// Play back the last take (wet = as heard, DI = dry).
    func playTake(wet: Bool) {
        guard let take = lastTake else { return }
        if playingTakeWet == wet {
            stopTakePlayback()
            return
        }
        stopTakePlayback()
        do {
            let player = try AVAudioPlayer(
                contentsOf: wet ? take.wetURL : take.diURL)
            player.prepareToPlay()
            player.play()
            takePlayer = player
            playingTakeWet = wet
            let reset = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.playingTakeWet = nil
                    self?.takePlayer = nil
                }
            }
            takePlaybackReset = reset
            DispatchQueue.main.asyncAfter(
                deadline: .now() + player.duration + 0.1,
                execute: reset)
        } catch {
            takeError = error.localizedDescription
        }
    }

    func stopTakePlayback() {
        takePlaybackReset?.cancel()
        takePlaybackReset = nil
        takePlayer?.stop()
        takePlayer = nil
        playingTakeWet = nil
    }

    // MARK: Calibration (level + latency)

    /// Peak captured by the calibration wizard's level step,
    /// dBFS; nil while not capturing / nothing heard yet.
    @Published private(set) var capturedPeakDbFS: Double?
    private var levelCaptureActive = false

    func beginLevelCapture() {
        capturedPeakDbFS = nil
        levelCaptureActive = true
    }

    func endLevelCapture() {
        levelCaptureActive = false
    }

    /// Input gain that would put the captured peak at the
    /// -18 dBFS target, clamped to the fader's 0...2 range.
    /// Nil when no peak was captured. Software gain tops out
    /// at +6 dB, so a very quiet capture still needs the
    /// interface's own gain raised -- the wizard says so.
    var suggestedInputGain: Double? {
        guard let peak = capturedPeakDbFS else { return nil }
        let multiplier = pow(10, (-18 - peak) / 20)
        return min(2, max(0, inputGain * multiplier))
    }

    /// Latency breakdown from the driver/session plus the
    /// running buffer, for the calibration wizard. Nil when
    /// no rate is known yet (monitor never started).
    func latencyEstimate() -> LatencyEstimate? {
        guard let rate = currentSampleRate, rate > 0 else {
            return nil
        }
        let bufferFrames = actualInputBufferFrames
            ?? bufferSize.rawValue
        let bufferMs = Double(bufferFrames) / rate * 1000
        #if os(macOS)
        let inputID = inputDevices.first {
            $0.id == selectedInputID
        }?.coreAudioID
        let outputID = outputDevices.first {
            $0.id == selectedOutputID
        }?.coreAudioID
        let inputFrames = AudioDeviceManager.latencyFrames(
            inputID, input: true)
        let outputFrames = AudioDeviceManager.latencyFrames(
            outputID, input: false)
        return LatencyEstimate(
            inputMs: Double(inputFrames ?? 0) / rate * 1000,
            outputMs: Double(outputFrames ?? 0) / rate * 1000,
            bufferMs: bufferMs,
            deviceReported: inputFrames != nil
                || outputFrames != nil)
        #else
        let session = AVAudioSession.sharedInstance()
        return LatencyEstimate(
            inputMs: session.inputLatency * 1000,
            outputMs: session.outputLatency * 1000,
            bufferMs: bufferMs,
            deviceReported: session.inputLatency > 0
                || session.outputLatency > 0)
        #endif
    }

    /// Hosted AU effects inserted after the built-in preset chain
    /// (PluginHost monitor chain). The engine is recreated on every
    /// start, so units are detached on stop and re-attached here.
    private var monitorPluginUnits: [AVAudioUnit] = []
    /// PDC delay for the monitor chain (PluginHost): aligns the
    /// monitor channel with the highest-latency playback channel.
    /// Always inserted in the graph so changes retime live.
    private var monitorCompensationSeconds: Double = 0
    private var monitorPDCNode: AVAudioUnitDelay?

    func setMonitorPluginUnits(_ units: [AVAudioUnit],
                               compensationSeconds: Double = 0) {
        if units == monitorPluginUnits {
            monitorCompensationSeconds = compensationSeconds
            syncMonitorParams()
            // Live retime; if the graph has no delay node yet the
            // next start picks the value up.
            monitorPDCNode?.delayTime =
                min(max(0, compensationSeconds), 2)
            return
        }
        if let engine {
            for unit in monitorPluginUnits where unit.engine === engine {
                engine.detach(unit)
            }
        }
        monitorPluginUnits = units
        monitorCompensationSeconds = compensationSeconds
        restartIfMonitoring()
    }

    private var engine: AVAudioEngine?
    #if os(macOS)
    /// Raw HAL duplex monitor (REAPER model); macOS never
    /// routes live input through AVAudioEngine.
    private var duplexMonitor: CoreAudioDuplexMonitor?
    private let monitorParams = MonitorLiveParams()
    /// Device-change rebuilds are debounced by generation so
    /// a rate change we requested cannot loop restarts.
    private var deviceChangeGeneration = 0
    /// Private aggregate wrapping separate input/output devices
    /// for the current duplex monitor; destroyed in
    /// teardownEngine after the IOProc stops.
    private var aggregateDeviceID: UInt32?
    #endif
    private var inputMixer: AVAudioMixerNode?
    private var gateMixer: AVAudioMixerNode?
    private var gateOpen: Double = 0
    private var lastPublish = Date.distantPast
    private var pendingTunerReading: TunerReading? = nil
    private var lastTunerPublish = Date.distantPast

    /// ~20 Hz, material changes only: a steady string must not
    /// invalidate the tuner view 12-190x/s with sub-cent noise.
    /// Note changes and signal loss publish immediately.
    private func publishTunerReadingIfNeeded() {
        let next = pendingTunerReading
        let current = tunerReading
        let urgent = (next == nil) != (current == nil)
            || next?.noteMidi != current?.noteMidi
            || next?.isInTune != current?.isInTune
        guard urgent
            || Date().timeIntervalSince(lastTunerPublish) > 0.05
        else { return }
        let material: Bool
        if let next, let current {
            material = urgent
                || abs(next.cents - current.cents) >= 0.75
                || abs(next.strength - current.strength) >= 0.04
                || next.isHeld != current.isHeld
        } else {
            material = urgent
        }
        guard material else { return }
        lastTunerPublish = Date()
        tunerReading = next
    }
    private var sampleRate: Double = 48000
    private nonisolated let analysisQueue = DispatchQueue(
        label: "guitarproreader.pitch-analysis", qos: .userInitiated)
    private nonisolated let overloadMonitor = AudioOverloadMonitor()
    private nonisolated let analysisRing = AnalysisRingBuffer()
    private nonisolated let analysisScratch = AnalysisScratch()
    /// Bumped by stop(): a permission callback landing after the
    /// user already stopped must not start the engine.
    private var startGeneration = 0

    init() {
        pitchTracker.referenceFrequency = a4Reference
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "liveInputChannel") != nil {
            inputChannel = defaults.integer(forKey: "liveInputChannel")
        }
        if let raw = defaults.string(forKey: "livePreset"),
           let saved = MonitorPreset(rawValue: raw) {
            preset = saved
        }
        if defaults.object(forKey: "liveInputGain") != nil {
            inputGain = defaults.double(forKey: "liveInputGain")
        }
        if defaults.object(forKey: "liveGate") != nil {
            gateThreshold = defaults.double(forKey: "liveGate")
        }
        if defaults.object(forKey: "liveGuitarVolume") != nil {
            guitarVolume = defaults.double(forKey: "liveGuitarVolume")
        }
        if defaults.object(forKey: "liveReverbMix") != nil {
            reverbMix = defaults.double(forKey: "liveReverbMix")
        }
        if defaults.object(forKey: "liveDelayMix") != nil {
            delayMix = defaults.double(forKey: "liveDelayMix")
        }
        if defaults.object(forKey: "liveDelayTime") != nil {
            delayTime = defaults.double(forKey: "liveDelayTime")
        }
        // Audio settings: only a previously saved value replaces
        // the balanced defaults (256 frames, follow device rate,
        // overload protection on). Assigning in init does not fire
        // didSet, so nothing is written back over saved prefs.
        if let saved = AudioBufferSize(
            rawValue: defaults.integer(forKey: "liveBufferSize")) {
            bufferSize = saved
        }
        if let saved = AudioSampleRatePreference(
            rawValue: defaults.integer(forKey: "liveSampleRate")) {
            sampleRatePreference = saved
        }
        if defaults.object(forKey: "liveOverloadProtection") != nil {
            overloadProtectionEnabled = defaults.bool(
                forKey: "liveOverloadProtection")
        }
        bufferBeforeLowLatency = AudioBufferSize(
            rawValue: defaults.integer(
                forKey: "liveBufferBeforeLowLatency"))
    }

    /// Channels offered for the selected input device (1...8).
    var selectableInputChannels: Int {
        let device = inputDevices.first { $0.id == selectedInputID }
        return min(8, max(1, device?.inputChannels ?? 2))
    }

    private func persistSelection() {
        let defaults = UserDefaults.standard
        if let device = inputDevices.first(where: {
            $0.id == selectedInputID
        }) {
            defaults.set(device.name, forKey: "liveInputDeviceName")
        }
        if let device = outputDevices.first(where: {
            $0.id == selectedOutputID
        }) {
            defaults.set(device.name, forKey: "liveOutputDeviceName")
        }
    }

    func refreshDevices() {
        inputDevices = AudioDeviceManager.inputDevices()
        outputDevices = AudioDeviceManager.outputDevices()
        let defaults = UserDefaults.standard
        // Restore the remembered devices by name (CoreAudio ids are
        // not stable across reboots); fall back to the first device.
        if !inputDevices.contains(where: { $0.id == selectedInputID }) {
            let remembered = defaults.string(
                forKey: "liveInputDeviceName")
            selectedInputID = inputDevices.first {
                $0.name == remembered
            }?.id ?? inputDevices.first?.id ?? ""
        }
        if !outputDevices.contains(where: { $0.id == selectedOutputID }) {
            let remembered = defaults.string(
                forKey: "liveOutputDeviceName")
            selectedOutputID = outputDevices.first {
                $0.name == remembered
            }?.id ?? AudioDeviceManager.defaultOutputDeviceID()
                ?? outputDevices.first?.id ?? ""
        }
        if inputChannel > selectableInputChannels {
            inputChannel = 0
        }
        refreshDeviceAudioInfo()
    }

    /// Read the selected device's actual buffer size / sample rate
    /// (and which explicit rates it advertises) for display. While
    /// monitoring, the engine format is the ground truth and this
    /// only refreshes the capability list.
    func refreshDeviceAudioInfo() {
        #if os(macOS)
        let input = inputDevices.first { $0.id == selectedInputID }
        let output = outputDevices.first { $0.id == selectedOutputID }
        let candidates = [44100, 48000, 96000]
        if input == nil, output == nil {
            supportedSampleRates = []
        } else {
            supportedSampleRates = candidates.filter { rate in
                let hertz = Double(rate)
                if let input, !AudioDeviceManager.supportsSampleRate(
                    input.coreAudioID, hertz: hertz) {
                    return false
                }
                if let output, output.id != input?.id,
                   !AudioDeviceManager.supportsSampleRate(
                       output.coreAudioID, hertz: hertz) {
                    return false
                }
                return true
            }
        }
        actualInputBufferFrames = AudioDeviceManager.bufferFrameSize(
            input?.coreAudioID, input: true)
            ?? actualInputBufferFrames
        actualOutputBufferFrames = AudioDeviceManager.bufferFrameSize(
            output?.coreAudioID, input: false)
            ?? actualOutputBufferFrames
        guard !isMonitoring else { return }
        currentSampleRate = AudioDeviceManager.nominalSampleRate(
            input?.coreAudioID)
            ?? AudioDeviceManager.nominalSampleRate(
                output?.coreAudioID)
        #else
        let session = AVAudioSession.sharedInstance()
        supportedSampleRates = []
        guard !isMonitoring else { return }
        currentSampleRate = session.sampleRate > 0
            ? session.sampleRate : nil
        if let rate = currentSampleRate,
           session.ioBufferDuration > 0 {
            let frames = Int((session.ioBufferDuration * rate)
                .rounded())
            actualInputBufferFrames = frames
            actualOutputBufferFrames = frames
        }
        #endif
    }

    /// Apply buffer / sample-rate settings. While monitoring the
    /// chain is rebuilt so the new values take effect; while idle
    /// the request is sent to the device immediately (macOS) or
    /// stored as the session preference (iOS) and the actual
    /// values are read back for display.
    func applyAudioSettings() {
        if isMonitoring {
            restartIfMonitoring()
            return
        }
        #if os(macOS)
        let input = inputDevices.first { $0.id == selectedInputID }
        let output = outputDevices.first { $0.id == selectedOutputID }
        AudioDeviceManager.alignSampleRates(
            inputID: input?.coreAudioID,
            outputID: output?.coreAudioID,
            preferredHertz: sampleRatePreference.hertz)
        actualInputBufferFrames = AudioDeviceManager.setBufferFrameSize(
            input?.coreAudioID,
            frames: UInt32(bufferSize.rawValue), input: true)
        actualOutputBufferFrames = AudioDeviceManager.setBufferFrameSize(
            output?.coreAudioID,
            frames: UInt32(bufferSize.rawValue), input: false)
        #else
        let session = AVAudioSession.sharedInstance()
        if let hertz = sampleRatePreference.hertz {
            try? session.setPreferredSampleRate(hertz)
        }
        let rate = sampleRatePreference.hertz
            ?? (session.sampleRate > 0 ? session.sampleRate : 48000)
        try? session.setPreferredIOBufferDuration(
            Double(bufferSize.rawValue) / rate)
        #endif
        refreshDeviceAudioInfo()
    }

    /// Overload protection fired: step the buffer up one size,
    /// remember it (so the next launch does not glitch again),
    /// rebuild the chain, and tell the user via the panel notice.
    /// The user can lower the buffer manually at any time.
    private func handleOverloadStepUp() {
        guard overloadProtectionEnabled, isMonitoring else { return }
        guard let next = bufferSize.next else {
            overloadNotice = AudioOverloadNotice(
                bufferSize: bufferSize, atMaximum: true)
            return
        }
        bufferSize = next
        overloadNotice = AudioOverloadNotice(
            bufferSize: next, atMaximum: false)
        restartIfMonitoring()
    }

    func toggleMonitoring() {
        if isMonitoring {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isMonitoring, !isStarting else { return }
        isStarting = true
        lastError = nil
        startGeneration += 1
        let generation = startGeneration
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self,
                      generation == self.startGeneration else {
                    return
                }
                self.permissionDenied = !granted
                if granted {
                    self.buildAndStart()
                } else {
                    self.lastError = "microphone-permission-denied"
                }
                self.isStarting = false
            }
        }
    }

    /// Removes the tap, stops the engine and detaches every
    /// hosted unit. Used by stop() and by every failure path, so
    /// a failed start leaves no half-built graph behind.
    private func teardownEngine() {
        #if os(macOS)
        duplexMonitor?.stop()
        duplexMonitor = nil
        #endif
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        if let engine {
            for unit in monitorPluginUnits
            where unit.engine === engine {
                engine.detach(unit)
            }
            if let monitorPDCNode,
               monitorPDCNode.engine === engine {
                engine.detach(monitorPDCNode)
            }
        }
        monitorPDCNode = nil
        engine = nil
        #if os(macOS)
        // The IOProc is stopped above; only then is it safe to
        // destroy the private aggregate it was running on.
        if let aggregateDeviceID {
            AudioDeviceManager.destroyAggregate(aggregateDeviceID)
            self.aggregateDeviceID = nil
        }
        #endif
        inputMixer = nil
        gateMixer = nil
    }

    private func failStart(_ message: String) {
        teardownEngine()
        analysisRing.clear()
        isMonitoring = false
        inputLevel = 0
        rawInputLevel = 0
        renderLoad = 0
        tunerReading = nil
        tunerStabilizer.reset()
        lastError = message
        onError?(message)
    }

    func stop() {
        startGeneration += 1
        isStarting = false
        // A take taps the monitor chain; tearing the chain
        // down (stop, device/preset rebuild) finalizes it.
        if isRecordingTake { stopTake() }
        endLevelCapture()
        teardownEngine()
        analysisRing.clear()
        isMonitoring = false
        inputLevel = 0
        rawInputLevel = 0
        renderLoad = 0
        tunerReading = nil
        tunerStabilizer.reset()
        // Reset is enqueued on the tracker's own state queue,
        // ordered after any analysis already submitted; pending
        // ring drains are invalidated by the generation bump.
        pitchTracker.reset()
        overloadMonitor.reset(graceSeconds: 2.5)
        refreshDeviceAudioInfo()
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        #endif
    }

    /// Rebuild when preset/channel/device changes while monitoring.
    func restartIfMonitoring() {
        guard isMonitoring else { return }
        stop()
        buildAndStart()
    }

    /// Monitor gain ramps (see GainRamp): a fader drag only
    /// retargets these, never rebuilds the graph or publishes.
    private lazy var inputGainRamp = GainRamp(initial: 1) {
        [weak self] value in self?.inputMixer?.volume = value
    }
    private lazy var gateGainRamp = GainRamp(initial: 0) {
        [weak self] value in self?.gateMixer?.volume = value
    }
    private var persistMixTask: Task<Void, Never>?

    /// Coalesced preference write: one UserDefaults update
    /// 400 ms after the last drag tick, not one per tick.
    private func schedulePersistMix() {
        persistMixTask?.cancel()
        persistMixTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            UserDefaults.standard.set(inputGain,
                                      forKey: "liveInputGain")
            UserDefaults.standard.set(guitarVolume,
                                      forKey: "liveGuitarVolume")
        }
    }

    func applyMix() {
        inputGainRamp.setTarget(Float(inputGain))
        gateGainRamp.setTarget(Float(guitarVolume * gateOpen))
        syncMonitorParams()
    }

    /// Push live gain/gate/PDC values to the HAL IO thread.
    func syncMonitorParams() {
        #if os(macOS)
        monitorParams.update(
            inputGain: Float(inputGain),
            guitarVolume: Float(guitarVolume),
            gateThreshold: gateThreshold,
            pdcSeconds: monitorCompensationSeconds)
        #endif
    }

    #if os(macOS)
    /// REAPER-model start: one duplex HAL device (the selected
    /// device itself, or a private aggregate of the separate
    /// input/output devices), requested sample rate and block
    /// size applied to that device and read back, then a single
    /// IOProc drives capture, processing and monitor output.
    /// No AVAudioEngine input/output node is involved, so the
    /// selected sound card is the device that actually runs.
    private func buildAndStartMac() {
        if selectedInputID.isEmpty || selectedOutputID.isEmpty {
            refreshDevices()
        }
        let inputDevice = inputDevices.first {
            $0.id == selectedInputID
        }
        let outputDevice = outputDevices.first {
            $0.id == selectedOutputID
        }
        guard let inputDevice, let inputID = inputDevice.coreAudioID,
              inputDevice.inputChannels > 0 else {
            failStart("audio-input-device-not-selected")
            return
        }
        guard let outputDevice,
              let outputID = outputDevice.coreAudioID,
              outputDevice.outputChannels > 0 else {
            failStart("audio-output-device-not-selected")
            return
        }
        // Requested sample rate first (REAPER: request rate +
        // block size, device may refuse; actuals read back).
        AudioDeviceManager.alignSampleRates(
            inputID: inputID, outputID: outputID,
            preferredHertz: sampleRatePreference.hertz)
        let deviceID: UInt32
        let inputChannelOffset = 0
        var outputChannelOffset = 0
        if inputID != outputID {
            let aggregate = AudioDeviceManager
                .createPrivateAggregate(inputID: inputID,
                                        outputID: outputID)
            guard let aggregateID = aggregate.deviceID else {
                failStart("audio-aggregate-device-create-failed: "
                    + "status \(aggregate.status)")
                return
            }
            aggregateDeviceID = aggregateID
            deviceID = aggregateID
            // Input sub-device first: its inputs start at
            // aggregate channel 1; the output device's outputs
            // follow the input device's output channels.
            outputChannelOffset = inputDevice.outputChannels
        } else {
            deviceID = inputID
        }
        actualInputBufferFrames = AudioDeviceManager
            .setBufferFrameSize(
                deviceID, frames: UInt32(bufferSize.rawValue),
                input: true)
        actualOutputBufferFrames = AudioDeviceManager
            .setBufferFrameSize(
                deviceID, frames: UInt32(bufferSize.rawValue),
                input: false)
        guard let rate = AudioDeviceManager.nominalSampleRate(
            deviceID), rate > 0 else {
            failStart("audio-device-sample-rate-unavailable")
            return
        }
        sampleRate = rate
        currentSampleRate = rate
        analysisRing.clear()
        pitchTracker.reset()
        syncMonitorParams()
        let monitor = CoreAudioDuplexMonitor(
            deviceID: deviceID,
            inputChannelOffset: inputChannelOffset,
            inputDeviceChannels: inputDevice.inputChannels,
            selectedChannel: inputChannel,
            outputChannelOffset: outputChannelOffset,
            sampleRate: rate, preset: preset,
            delayMix: delayMix, delayTime: delayTime,
            reverbMix: reverbMix, params: monitorParams,
            pluginUnits: monitorPluginUnits,
            takeRecorderBox: takeRecorderBox) { [weak self]
                samples, frames, rate in
            self?.processMonoInput(samples, frames: frames,
                                   rate: rate)
        }
        monitor.onDeviceChange = { [weak self] in
            guard let self, self.isMonitoring else { return }
            self.deviceChangeGeneration += 1
            let generation = self.deviceChangeGeneration
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.5) { [weak self] in
                guard let self, self.isMonitoring,
                      generation == self.deviceChangeGeneration
                else { return }
                self.restartIfMonitoring()
            }
        }
        duplexMonitor = monitor
        let status = monitor.start()
        guard status == noErr else {
            failStart("audio-device-start-failed: status \(status)")
            return
        }
        isMonitoring = true
        overloadMonitor.reset(graceSeconds: 2.5)
        refreshDeviceAudioInfo()
    }
    #endif

    /// HAL IO thread entry: raw mono into the analysis ring,
    /// drain scheduled exactly like the iOS tap path.
    nonisolated private func processMonoInput(
        _ samples: UnsafePointer<Float>, frames: Int,
        rate: Double) {
        guard frames > 0 else { return }
        let shouldDrain = analysisRing.writeMono(
            samples, frames: frames, rate: rate)
        guard shouldDrain else { return }
        let generation = analysisRing.currentGeneration
        analysisQueue.async { [weak self] in
            self?.drainAnalysis(generation: generation)
        }
    }

    private func buildAndStart() {
        // Never stack a second graph on a leftover engine.
        #if os(macOS)
        if engine != nil || duplexMonitor != nil {
            teardownEngine()
        }
        #else
        if engine != nil { teardownEngine() }
        #endif
        lastError = nil
        #if os(macOS)
        buildAndStartMac()
        #else
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker,
                                              .allowBluetoothA2DP])
        } catch {
            failStart("audio-session: "
                + error.localizedDescription)
            return
        }
        // Requested sample rate (follow-device leaves the route's
        // rate alone) and I/O buffer duration = frames / rate.
        // Both are preferences; the actual values are read back
        // from the session after activation below.
        if let hertz = sampleRatePreference.hertz {
            try? session.setPreferredSampleRate(hertz)
        }
        let preferredRate = sampleRatePreference.hertz
            ?? (session.sampleRate > 0 ? session.sampleRate : 48000)
        try? session.setPreferredIOBufferDuration(
            Double(bufferSize.rawValue) / preferredRate)
        if let port = session.availableInputs?.first(where: {
            $0.uid == selectedInputID
        }) {
            try? session.setPreferredInput(port)
            if let channels = port.channels?.count, channels > 1 {
                try? session.setPreferredInputNumberOfChannels(channels)
            }
        }
        do {
            try session.setActive(true)
        } catch {
            failStart("audio-session: "
                + error.localizedDescription)
            return
        }
        #endif

        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode

        // Real channel selection (iOS; macOS extracts the
        // chosen channel in the HAL IOProc): route only the
        // chosen device channel into the graph.
        let hardwareChannels = Int(
            input.inputFormat(forBus: 0).channelCount)
        if inputChannel >= 1,
           inputChannel <= hardwareChannels {
            input.auAudioUnit.channelMap = [
                NSNumber(value: inputChannel - 1),
            ]
        } else {
            input.auAudioUnit.channelMap = nil
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0,
              inputFormat.sampleRate > 0 else {
            failStart("audio-input-format-unavailable")
            return
        }
        sampleRate = inputFormat.sampleRate
        currentSampleRate = sampleRate
        #if os(iOS)
        // Actual session values (the preferences above may have
        // been rounded by the route / interface).
        let activeSession = AVAudioSession.sharedInstance()
        if activeSession.sampleRate > 0 {
            currentSampleRate = activeSession.sampleRate
        }
        if activeSession.ioBufferDuration > 0,
           let rate = currentSampleRate {
            let frames = Int((activeSession.ioBufferDuration * rate)
                .rounded())
            actualInputBufferFrames = frames
            actualOutputBufferFrames = frames
        }
        #endif
        guard let monoFormat = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate, channels: 1)
        else {
            failStart("audio-format-unavailable")
            return
        }

        let channelMixer = AVAudioMixerNode()
        let gate = AVAudioMixerNode()
        let output = AVAudioMixerNode()
        engine.attach(channelMixer)
        engine.attach(gate)
        engine.attach(output)
        inputMixer = channelMixer
        gateMixer = gate

        engine.connect(input, to: channelMixer, format: inputFormat)
        engine.connect(channelMixer, to: gate, format: monoFormat)

        // Effects chain by preset.
        var chainTail: AVAudioNode = gate
        let chainFormat = monoFormat
        switch preset {
        case .bypass:
            break
        case .clean, .acoustic:
            let eq = AVAudioUnitEQ(numberOfBands: 2)
            eq.bands[0].filterType = .highPass
            eq.bands[0].frequency = 70
            eq.bands[1].filterType = .highShelf
            eq.bands[1].frequency = 5000
            eq.bands[1].gain = preset == .acoustic ? 3 : 1.5
            engine.attach(eq)
            engine.connect(chainTail, to: eq, format: chainFormat)
            chainTail = eq
        case .crunch, .lead:
            let distortion = AVAudioUnitDistortion()
            distortion.loadFactoryPreset(
                preset == .lead ? .multiDistortedSquared : .multiEcho1)
            distortion.wetDryMix = preset == .lead ? 72 : 55
            distortion.preGain = preset == .lead ? 8 : 4
            let eq = AVAudioUnitEQ(numberOfBands: 2)
            eq.bands[0].filterType = .lowPass
            eq.bands[0].frequency = 6500
            eq.bands[1].filterType = .parametric
            eq.bands[1].frequency = 900
            eq.bands[1].gain = 2
            engine.attach(distortion)
            engine.attach(eq)
            engine.connect(chainTail, to: distortion, format: chainFormat)
            engine.connect(distortion, to: eq, format: chainFormat)
            chainTail = eq
        }

        if delayMix > 0.01 {
            let delay = AVAudioUnitDelay()
            delay.delayTime = delayTime
            delay.feedback = 35
            delay.wetDryMix = Float(delayMix * 100)
            engine.attach(delay)
            engine.connect(chainTail, to: delay, format: chainFormat)
            chainTail = delay
        }
        if reverbMix > 0.01 {
            let reverb = AVAudioUnitReverb()
            reverb.loadFactoryPreset(.mediumHall)
            reverb.wetDryMix = Float(reverbMix * 100)
            engine.attach(reverb)
            engine.connect(chainTail, to: reverb, format: chainFormat)
            chainTail = reverb
        }

        // Hosted AU effects after the built-in chain. The built-in
        // chain is mono; AU effects are fed a stereo format (the
        // engine upmixes) since most third-party effects are stereo.
        var tailFormat = chainFormat
        if !monitorPluginUnits.isEmpty,
           let stereoFormat = AVAudioFormat(
               standardFormatWithSampleRate: sampleRate, channels: 2) {
            for unit in monitorPluginUnits {
                engine.attach(unit)
                engine.connect(chainTail, to: unit, format: stereoFormat)
                chainTail = unit
            }
            tailFormat = stereoFormat
        }
        // PDC delay line after the monitor plugin chain.
        let pdcDelay = AVAudioUnitDelay()
        pdcDelay.delayTime = min(
            max(0, monitorCompensationSeconds), 2)
        pdcDelay.feedback = 0
        pdcDelay.wetDryMix = 100
        pdcDelay.lowPassCutoff = 20000
        engine.attach(pdcDelay)
        engine.connect(chainTail, to: pdcDelay, format: tailFormat)
        engine.connect(pdcDelay, to: output, format: tailFormat)
        monitorPDCNode = pdcDelay
        engine.connect(output, to: engine.mainMixerNode, format: nil)

        gateOpen = 1
        inputGainRamp.setImmediate(Float(inputGain))
        gateGainRamp.setImmediate(Float(guitarVolume))

        // Analysis tap on the raw input: small buffer so pitch
        // frames arrive every few milliseconds. The tap writes
        // into the preallocated ring (no allocation on the
        // real-time thread); analysis drains it on its queue.
        analysisRing.clear()
        pitchTracker.reset()
        // Tap-side extraction: if the channel map took effect
        // the buffer is single-channel and the ring mixes it;
        // otherwise this picks the chosen channel.
        let selectedChannel = inputChannel
        input.installTap(onBus: 0, bufferSize: 512,
                         format: inputFormat) { [weak self] buffer, _ in
            self?.processTap(buffer, selectedChannel: selectedChannel)
        }

        engine.prepare()
        do {
            try engine.start()
            guard engine.isRunning else {
                failStart("audio-engine-not-running")
                return
            }
            isMonitoring = true
            // Startup transients are not overload: arm the
            // monitor after a grace period.
            overloadMonitor.reset(graceSeconds: 2.5)
            refreshDeviceAudioInfo()
        } catch {
            failStart("audio-engine-start: "
                + error.localizedDescription)
        }
        #endif
    }

    nonisolated private func processTap(_ buffer: AVAudioPCMBuffer,
                                        selectedChannel: Int) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        // Take DI tap (iOS): selected/first channel, no wet
        // tap on this path, so the wet file stays silent.
        if let recorder = takeRecorderBox.current() {
            let channelCount = Int(buffer.format.channelCount)
            let channel = selectedChannel >= 1
                && selectedChannel <= channelCount
                ? selectedChannel - 1 : 0
            recorder.write(di: channels[channel],
                           wetL: nil, wetR: nil, frames: frames)
        }
        let shouldDrain = analysisRing.write(
            channels: channels, frames: frames,
            channelCount: Int(buffer.format.channelCount),
            selectedChannel: selectedChannel,
            rate: buffer.format.sampleRate)
        guard shouldDrain else { return }
        let generation = analysisRing.currentGeneration
        analysisQueue.async { [weak self] in
            self?.drainAnalysis(generation: generation)
        }
    }

    /// Analysis-queue drain loop: processes ring contents in
    /// bounded chunks until empty. If stop/restart bumped the
    /// ring generation, remaining audio is stale and dropped.
    nonisolated private func drainAnalysis(generation: Int) {
        while true {
            let arrivalNs = DispatchTime.now().uptimeNanoseconds
            let drained = analysisRing.drain(
                into: &analysisScratch.samples, maxFrames: 8192)
            guard drained.frames > 0 else { return }
            guard drained.generation == generation,
                  analysisRing.currentGeneration == generation
            else { return }
            let mono = Array(
                analysisScratch.samples[..<drained.frames])
            let processStartNs =
                DispatchTime.now().uptimeNanoseconds
            let pitchFrames = pitchTracker.process(
                samples: mono, sampleRate: drained.rate)
            let processingNs = DispatchTime.now().uptimeNanoseconds
                - processStartNs
            let overload = overloadMonitor.record(
                arrivalNs: arrivalNs, processingNs: processingNs,
                frames: drained.frames, sampleRate: drained.rate)
            if overload.shouldStepUp {
                Task { @MainActor [weak self] in
                    self?.handleOverloadStepUp()
                }
            }
            guard !pitchFrames.isEmpty else { continue }
            let dropped = analysisRing.dropped
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoring else { return }
                if self.droppedAnalysisFrames != dropped {
                    self.droppedAnalysisFrames = dropped
                }
                for frame in pitchFrames {
                    // Noise gate with smoothing, per hop so it no
                    // longer lags a whole tap buffer behind.
                    // Threshold 0 disables the gate entirely.
                    let target = self.gateThreshold <= 0
                        || frame.rms > self.gateThreshold
                        ? 1.0 : 0.0
                    self.gateOpen += (target - self.gateOpen) * 0.35
                    // While the gate is transitioning it owns the
                    // gain; once settled open, the fader ramp
                    // owns it (writing here per frame would step
                    // a volume drag and fight the ramp).
                    if target < 1 || self.gateOpen < 0.998 {
                        self.gateMixer?.volume = Float(
                            self.guitarVolume * self.gateOpen)
                    }
                    self.onPitchFrame?(frame)
                    // Every hop feeds the stabilizer (cheap);
                    // publishing is throttled below.
                    let reading = self.tunerStabilizer.ingest(
                        primary: frame.primary,
                        isOnset: frame.isOnset,
                        streamTime: frame.streamTime,
                        referenceFrequency: self.a4Reference)
                    self.pendingTunerReading = reading
                }
                self.publishTunerReadingIfNeeded()
                self.rawInputLevel = min(1, (pitchFrames
                    .map(\.rms).max() ?? 0) * 4)
                self.rawInputPeak = pitchFrames.map(\.peak)
                    .max() ?? 0
                // Calibration level capture: peak-hold in dBFS,
                // published only on a material rise so the
                // wizard does not redraw per analysis batch.
                if self.levelCaptureActive,
                   self.rawInputPeak > 0.0001 {
                    let db = 20 * log10(self.rawInputPeak)
                    if db > (self.capturedPeakDbFS ?? -120) + 0.5 {
                        self.capturedPeakDbFS = db
                    }
                }
                if self.rawInputPeak >= 0.99 {
                    self.lastClipAt = Date()
                }
                self.inputClipped = Date()
                    .timeIntervalSince(self.lastClipAt) < 2
                let now = Date()
                if now.timeIntervalSince(self.lastPublish) > 0.08,
                   let frame = pitchFrames.last {
                    self.lastPublish = now
                    self.inputLevel = min(1, frame.rms * 4)
                    self.renderLoad = overload.load
                }
            }
        }
    }
}
