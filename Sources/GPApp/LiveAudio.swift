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

/// Device enumeration and selection.
///
/// macOS: CoreAudio HAL enumeration; input/output devices are set on
/// the engine's I/O audio units (kAudioOutputUnitProperty_CurrentDevice).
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

    static func setDevice(_ deviceID: UInt32?, on node: AVAudioIONode) {
        guard let deviceID, let unit = node.audioUnit else { return }
        var id = AudioDeviceID(deviceID)
        AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0,
            &id, UInt32(MemoryLayout<AudioDeviceID>.size))
    }

    /// Ask the device for a small I/O buffer while monitoring, so
    /// note-feedback latency stays low (256 frames at 48 kHz is
    /// 5.3 ms). Devices may refuse; the status is ignored and the
    /// previous size simply stays in effect.
    static func setBufferFrameSize(_ deviceID: UInt32?, frames: UInt32,
                                   input: Bool) {
        guard let deviceID else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: input ? kAudioDevicePropertyScopeInput
                : kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var value = frames
        AudioObjectSetPropertyData(
            AudioDeviceID(deviceID), &address, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &value)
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
    @Published private(set) var detectedFrequency: Double? = nil
    @Published private(set) var permissionDenied = false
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
    @Published var preset: MonitorPreset = .clean {
        didSet {
            UserDefaults.standard.set(preset.rawValue,
                                      forKey: "livePreset")
        }
    }
    @Published var inputGain: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(inputGain, forKey: "liveInputGain")
        }
    }
    @Published var gateThreshold: Double = 0.01 {
        didSet {
            UserDefaults.standard.set(gateThreshold, forKey: "liveGate")
        }
    }
    @Published var guitarVolume: Double = 0.9 {
        didSet {
            UserDefaults.standard.set(guitarVolume,
                                      forKey: "liveGuitarVolume")
        }
    }
    @Published var reverbMix: Double = 0.18 {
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

    func setMonitorPluginUnits(_ units: [AVAudioUnit]) {
        guard units != monitorPluginUnits else { return }
        if let engine {
            for unit in monitorPluginUnits where unit.engine === engine {
                engine.detach(unit)
            }
        }
        monitorPluginUnits = units
        restartIfMonitoring()
    }

    private var engine: AVAudioEngine?
    private var inputMixer: AVAudioMixerNode?
    private var gateMixer: AVAudioMixerNode?
    private var gateOpen: Double = 0
    private var lastPublish = Date.distantPast
    private var sampleRate: Double = 48000
    private nonisolated let analysisQueue = DispatchQueue(
        label: "guitarproreader.pitch-analysis", qos: .userInitiated)

    init() {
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
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                self.permissionDenied = !granted
                if granted {
                    self.buildAndStart()
                }
                self.isStarting = false
            }
        }
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        if let engine {
            for unit in monitorPluginUnits where unit.engine === engine {
                engine.detach(unit)
            }
        }
        engine = nil
        inputMixer = nil
        gateMixer = nil
        isMonitoring = false
        inputLevel = 0
        detectedFrequency = nil
        pitchTracker.reset()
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

    func applyMix() {
        inputMixer?.volume = Float(inputGain)
        gateMixer?.volume = Float(guitarVolume * gateOpen)
    }

    private func buildAndStart() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default,
                                 options: [.defaultToSpeaker,
                                           .allowBluetoothA2DP])
        // Small I/O buffer: ~5 ms at 48 kHz for note feedback.
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setPreferredSampleRate(48000)
        if let port = session.availableInputs?.first(where: {
            $0.uid == selectedInputID
        }) {
            try? session.setPreferredInput(port)
            if let channels = port.channels?.count, channels > 1 {
                try? session.setPreferredInputNumberOfChannels(channels)
            }
        }
        try? session.setActive(true)
        #endif

        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        #if os(macOS)
        if let device = inputDevices.first(where: { $0.id == selectedInputID }) {
            AudioDeviceManager.setDevice(device.coreAudioID, on: input)
            AudioDeviceManager.setBufferFrameSize(
                device.coreAudioID, frames: 256, input: true)
        }
        if let device = outputDevices.first(where: { $0.id == selectedOutputID }) {
            AudioDeviceManager.setDevice(device.coreAudioID,
                                         on: engine.outputNode)
            AudioDeviceManager.setBufferFrameSize(
                device.coreAudioID, frames: 256, input: false)
        }
        #endif

        // Real channel selection: route only the chosen device
        // channel into the graph. 0 (mono mix) clears the map.
        let hardwareChannels = Int(input.inputFormat(forBus: 0).channelCount)
        if inputChannel >= 1, inputChannel <= hardwareChannels {
            input.auAudioUnit.channelMap = [
                NSNumber(value: inputChannel - 1),
            ]
        } else {
            input.auAudioUnit.channelMap = nil
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0
        else {
            isMonitoring = false
            return
        }
        sampleRate = inputFormat.sampleRate
        guard let monoFormat = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate, channels: 1)
        else { return }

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
        if !monitorPluginUnits.isEmpty,
           let stereoFormat = AVAudioFormat(
               standardFormatWithSampleRate: sampleRate, channels: 2) {
            for unit in monitorPluginUnits {
                engine.attach(unit)
                engine.connect(chainTail, to: unit, format: stereoFormat)
                chainTail = unit
            }
            engine.connect(chainTail, to: output, format: stereoFormat)
        } else {
            engine.connect(chainTail, to: output, format: chainFormat)
        }
        engine.connect(output, to: engine.mainMixerNode, format: nil)

        applyMix()
        gateOpen = 1
        gate.volume = Float(guitarVolume)

        // Analysis tap on the raw input: small buffer so pitch frames
        // arrive every few milliseconds. The tap only copies samples;
        // analysis runs on a dedicated queue.
        pitchTracker.reset()
        let selectedChannel = inputChannel
        input.installTap(onBus: 0, bufferSize: 512,
                         format: inputFormat) { [weak self] buffer, _ in
            self?.processTap(buffer, selectedChannel: selectedChannel)
        }

        engine.prepare()
        do {
            try engine.start()
            isMonitoring = true
        } catch {
            isMonitoring = false
        }
    }

    nonisolated private func processTap(_ buffer: AVAudioPCMBuffer,
                                        selectedChannel: Int) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let channelCount = Int(buffer.format.channelCount)
        var mono = [Float](repeating: 0, count: frames)
        if selectedChannel >= 1, selectedChannel <= channelCount {
            // Channel map normally makes the buffer mono already; if
            // it still arrives multichannel, extract the chosen one.
            let source = channels[selectedChannel - 1]
            for frame in 0..<frames {
                mono[frame] = source[frame]
            }
        } else {
            for channel in 0..<channelCount {
                for frame in 0..<frames {
                    mono[frame] += channels[channel][frame]
                        / Float(channelCount)
                }
            }
        }
        let rate = buffer.format.sampleRate
        analysisQueue.async { [weak self] in
            guard let self else { return }
            let pitchFrames = self.pitchTracker.process(
                samples: mono, sampleRate: rate)
            guard !pitchFrames.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoring else { return }
                for frame in pitchFrames {
                    // Noise gate with smoothing, per hop so it no
                    // longer lags a whole tap buffer behind.
                    let target = frame.rms > self.gateThreshold
                        ? 1.0 : 0.0
                    self.gateOpen += (target - self.gateOpen) * 0.35
                    self.gateMixer?.volume = Float(
                        self.guitarVolume * self.gateOpen)
                    self.onPitchFrame?(frame)
                }
                let now = Date()
                if now.timeIntervalSince(self.lastPublish) > 0.08,
                   let frame = pitchFrames.last {
                    self.lastPublish = now
                    self.inputLevel = min(1, frame.rms * 4)
                    self.detectedFrequency = frame.primary?.frequency
                }
            }
        }
    }
}
