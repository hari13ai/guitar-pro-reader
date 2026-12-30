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
/// macOS: CoreAudio HAL enumeration. A single device (or the same
/// device for input and output) is set directly on the engine's
/// I/O audio units (kAudioOutputUnitProperty_CurrentDevice) and
/// read back, because AVAudioEngine silently ignores a non-default
/// input device: its input node stays bound to the internal
/// CADefaultDeviceAggregate and delivers no level. When input and
/// output are different devices, a private aggregate device
/// wrapping both (Ardour's CoreAudio backend does the same) is
/// created and both I/O nodes point at it, so one clock domain
/// drives capture and playback. Every set is verified by reading
/// the current device back; failures are reported, never silent.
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
    /// input and output device (Ardour CoreAudio backend logic).
    /// The output device is the main sub-device / clock source
    /// and is listed first, so the aggregate's output channels
    /// start with the output device's channels (the main mixer
    /// feeds aggregate channels 1-2); the input device follows,
    /// so its input channels are offset by however many input
    /// channels the output device has. Drift compensation is on
    /// for the input device only: the clock source must not
    /// drift-compensate against itself. Private, so it never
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
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputUID,
                    kAudioSubDeviceDriftCompensationKey: false,
                ],
                [
                    kAudioSubDeviceUIDKey: inputUID,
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

    private static func channelCount(_ deviceID: AudioDeviceID,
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
    @Published private(set) var detectedFrequency: Double? = nil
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
            bufferSize = (restore != nil && !restore!.isLowLatency)
                ? restore! : .frames256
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
    /// Private aggregate wrapping separate input/output devices
    /// for the current engine; destroyed in teardownEngine.
    private var aggregateDeviceID: UInt32?
    /// Aggregate input channels belonging to the output device
    /// sit before the input device's channels (sub-device list
    /// order); channel selection is offset by this many.
    private var inputChannelOffset = 0
    #endif
    private var inputMixer: AVAudioMixerNode?
    private var gateMixer: AVAudioMixerNode?
    private var gateOpen: Double = 0
    private var lastPublish = Date.distantPast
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
        // The engine is stopped above; only then is it safe to
        // destroy the private aggregate it was bound to.
        if let aggregateDeviceID {
            AudioDeviceManager.destroyAggregate(aggregateDeviceID)
            self.aggregateDeviceID = nil
        }
        inputChannelOffset = 0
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
        detectedFrequency = nil
        lastError = message
        onError?(message)
    }

    func stop() {
        startGeneration += 1
        isStarting = false
        teardownEngine()
        analysisRing.clear()
        isMonitoring = false
        inputLevel = 0
        rawInputLevel = 0
        renderLoad = 0
        detectedFrequency = nil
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
    }

    private func buildAndStart() {
        // Never stack a second graph on a leftover engine.
        if engine != nil { teardownEngine() }
        lastError = nil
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
        #if os(macOS)
        let inputDevice = inputDevices.first {
            $0.id == selectedInputID
        }
        let outputDevice = outputDevices.first {
            $0.id == selectedOutputID
        }
        // Sample rates aligned first (changing a rate can reset
        // the buffer; an aggregate needs one rate), then the
        // device binding, then the I/O buffer size. Every
        // binding is read back: AVAudioEngine silently keeps a
        // non-default input on its default-device aggregate, so
        // an unverified set is exactly the "device selectable,
        // no level / no sound" bug. A mismatch fails the start
        // with a reported error instead of running silently.
        AudioDeviceManager.alignSampleRates(
            inputID: inputDevice?.coreAudioID,
            outputID: outputDevice?.coreAudioID,
            preferredHertz: sampleRatePreference.hertz)
        if let inputID = inputDevice?.coreAudioID,
           let outputID = outputDevice?.coreAudioID,
           inputID != outputID {
            // Separate input/output devices: wrap both in a
            // private aggregate and point both I/O nodes at it
            // (one clock domain; Ardour CoreAudio logic).
            let aggregate = AudioDeviceManager
                .createPrivateAggregate(inputID: inputID,
                                        outputID: outputID)
            guard let aggregateID = aggregate.deviceID else {
                failStart("audio-aggregate-device-create-failed: "
                    + "status \(aggregate.status)")
                return
            }
            aggregateDeviceID = aggregateID
            // Output sub-device is listed first, so its input
            // channels precede the input device's channels.
            inputChannelOffset = outputDevice?.inputChannels ?? 0
            let inputStatus = AudioDeviceManager.setDevice(
                aggregateID, on: input)
            let outputStatus = AudioDeviceManager.setDevice(
                aggregateID, on: engine.outputNode)
            let boundInput = AudioDeviceManager
                .currentDevice(on: input)
            let boundOutput = AudioDeviceManager
                .currentDevice(on: engine.outputNode)
            guard inputStatus == noErr, outputStatus == noErr,
                  boundInput == aggregateID,
                  boundOutput == aggregateID else {
                failStart("audio-aggregate-device-bind-failed: "
                    + "input status \(inputStatus) bound "
                    + "\(boundInput.map { String($0) } ?? "none"), "
                    + "output status \(outputStatus) bound "
                    + "\(boundOutput.map { String($0) } ?? "none"), "
                    + "expected aggregate \(aggregateID)")
                return
            }
            actualInputBufferFrames = AudioDeviceManager
                .setBufferFrameSize(
                    aggregateID,
                    frames: UInt32(bufferSize.rawValue), input: true)
            actualOutputBufferFrames = AudioDeviceManager
                .setBufferFrameSize(
                    aggregateID,
                    frames: UInt32(bufferSize.rawValue),
                    input: false)
        } else {
            // One device for both directions (or only one side
            // selected): bind it directly, still verified.
            inputChannelOffset = 0
            if let inputDevice {
                let status = AudioDeviceManager.setDevice(
                    inputDevice.coreAudioID, on: input)
                let bound = AudioDeviceManager
                    .currentDevice(on: input)
                guard status == noErr,
                      bound == inputDevice.coreAudioID else {
                    failStart("audio-input-device-bind-failed: "
                        + "status \(status) bound "
                        + "\(bound.map { String($0) } ?? "none") "
                        + "expected "
                        + "\(inputDevice.coreAudioID.map { String($0) } ?? "none")")
                    return
                }
                actualInputBufferFrames = AudioDeviceManager
                    .setBufferFrameSize(
                        inputDevice.coreAudioID,
                        frames: UInt32(bufferSize.rawValue),
                        input: true)
            }
            if let outputDevice {
                let status = AudioDeviceManager.setDevice(
                    outputDevice.coreAudioID,
                    on: engine.outputNode)
                let bound = AudioDeviceManager
                    .currentDevice(on: engine.outputNode)
                guard status == noErr,
                      bound == outputDevice.coreAudioID else {
                    failStart("audio-output-device-bind-failed: "
                        + "status \(status) bound "
                        + "\(bound.map { String($0) } ?? "none") "
                        + "expected "
                        + "\(outputDevice.coreAudioID.map { String($0) } ?? "none")")
                    return
                }
                actualOutputBufferFrames = AudioDeviceManager
                    .setBufferFrameSize(
                        outputDevice.coreAudioID,
                        frames: UInt32(bufferSize.rawValue),
                        input: false)
            }
        }
        #endif

        // Real channel selection, after the device binding and
        // before any connect: route only the chosen device
        // channel into the graph. On an aggregate the input
        // device's channels start after the output device's
        // input channels, and mono mix maps exactly the input
        // device's channels (a nil map would also mix in the
        // output device's inputs). Direct binding keeps the
        // old behavior: 0 (mono mix) clears the map.
        let hardwareChannels = Int(input.inputFormat(forBus: 0).channelCount)
        #if os(macOS)
        let channelOffset = inputChannelOffset
        let deviceInputChannels = inputDevices.first {
            $0.id == selectedInputID
        }?.inputChannels ?? hardwareChannels
        #else
        let channelOffset = 0
        let deviceInputChannels = hardwareChannels
        #endif
        if inputChannel >= 1,
           inputChannel <= deviceInputChannels,
           channelOffset + inputChannel <= hardwareChannels {
            input.auAudioUnit.channelMap = [
                NSNumber(value: channelOffset + inputChannel - 1),
            ]
        } else if channelOffset > 0, deviceInputChannels > 0,
                  channelOffset + deviceInputChannels
                    <= hardwareChannels {
            input.auAudioUnit.channelMap = (0..<deviceInputChannels)
                .map { NSNumber(value: channelOffset + $0) }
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
        // Tap-side extraction index includes the aggregate
        // offset: if the channel map took effect the buffer is
        // already single-channel and the ring falls back to a
        // mono mix; if it did not, this picks the right
        // aggregate channel instead of the output device's.
        let selectedChannel = inputChannel >= 1
            ? channelOffset + inputChannel : 0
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
    }

    nonisolated private func processTap(_ buffer: AVAudioPCMBuffer,
                                        selectedChannel: Int) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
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
                }
                self.rawInputLevel = min(1, (pitchFrames
                    .map(\.rms).max() ?? 0) * 4)
                self.rawInputPeak = pitchFrames.map(\.peak)
                    .max() ?? 0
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
                    self.detectedFrequency = frame.primary?.frequency
                }
            }
        }
    }
}
