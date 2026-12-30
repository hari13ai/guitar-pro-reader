import Foundation
import AVFoundation
import AudioToolbox
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Audio Unit plugin host
//
// Hosts system Audio Units (the only plugin format supported; VST3
// would need Steinberg's SDK and a separate hosting stack):
// - scan: AVAudioUnitComponentManager for instruments (aumu) and
//   effects (aufx + music effects aumf)
// - master effect chain in the playback engine, monitor effect
//   chain in the live-input engine, and per-track AU instruments
//   driven by a MIDI scheduler synced to the transport clock
//   (the track's built-in render is muted while an AU instrument
//   is assigned, so the plugin is the track's sound source)
// - plugin UI via AUAudioUnit.requestViewController (own window on
//   macOS, presented sheet on iOS), with a generic parameter view
//   fallback in the panel for units without a custom view
// - bypass via AUAudioUnit.shouldBypassEffect
// - preset/state save+restore via AUAudioUnit.fullState, archived
//   to Application Support (state blobs can be megabytes, so not
//   UserDefaults); slot assignments persist in UserDefaults, track
//   instruments per song (keyed by content hash)
//
// Sandbox: third-party AUs are instantiated out-of-process first
// (the sandboxed route), falling back to in-process. The macOS
// entitlements carry com.apple.security.temporary-exception.
// audio-unit-host so in-process hosting also works in the
// sandboxed build; see GuitarProReader.entitlements for the
// signing / App Store implications. Real plugin loading still
// needs verification on a Mac with third-party AUs installed.

/// Serializable identity of an Audio Unit component.
struct PluginDescriptor: Codable, Equatable, Identifiable, Sendable {
    var type: UInt32
    var subtype: UInt32
    var manufacturer: UInt32
    var name: String
    var manufacturerName: String
    var isInstrument: Bool

    var id: String { "\(type)-\(subtype)-\(manufacturer)" }

    var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: type, componentSubType: subtype,
            componentManufacturer: manufacturer,
            componentFlags: 0, componentFlagsMask: 0)
    }
}

enum PluginChainKind: String, Codable, Sendable {
    case master   // playback engine effect chain
    case monitor  // live-input engine effect chain
    case track    // per-track AU instrument
}

/// One hosted plugin slot in a chain.
struct PluginSlot: Identifiable, Equatable {
    var id: UUID
    var descriptor: PluginDescriptor
    var bypassed: Bool = false
    var isLoaded: Bool = false
    var errorMessage: String? = nil
    /// Track index for `.track` slots, nil for effect chains.
    var trackIndex: Int? = nil
}

@MainActor
final class PluginHost: ObservableObject {
    @Published private(set) var availableEffects: [PluginDescriptor] = []
    @Published private(set) var availableInstruments: [PluginDescriptor] = []
    @Published private(set) var hasScanned = false
    @Published private(set) var masterSlots: [PluginSlot] = []
    @Published private(set) var monitorSlots: [PluginSlot] = []
    @Published private(set) var trackSlots: [PluginSlot] = []

    /// Wiring callbacks (set by DocumentStore). Setting them rewires
    /// immediately with whatever units are already loaded.
    var onPlaybackUnitsChanged: (([AVAudioUnit], [AVAudioUnit]) -> Void)? {
        didSet { rewirePlayback() }
    }
    var onMonitorUnitsChanged: (([AVAudioUnit]) -> Void)? {
        didSet { rewireMonitor() }
    }

    private var units: [UUID: AVAudioUnit] = [:]
    private var currentSongHash: String?
    #if os(macOS)
    private var pluginWindows: [UUID: NSWindow] = [:]
    private var windowDelegates: [UUID: PluginWindowDelegate] = [:]
    #endif

    init() {
        masterSlots = Self.loadPersistedSlots(kind: .master)
        monitorSlots = Self.loadPersistedSlots(kind: .monitor)
        for slot in masterSlots + monitorSlots {
            instantiate(slot: slot,
                        kind: masterSlots.contains(slot)
                            ? .master : .monitor)
        }
    }

    // MARK: Scanning

    /// Scans the system for Audio Units. First scan can take a
    /// while (the system validates components), so it runs off the
    /// main actor and only when the plugin UI is first shown.
    func scanIfNeeded() {
        guard !hasScanned else { return }
        hasScanned = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let manager = AVAudioUnitComponentManager.shared()
            func descriptors(type: OSType, instrument: Bool)
                -> [PluginDescriptor] {
                let description = AudioComponentDescription(
                    componentType: type, componentSubType: 0,
                    componentManufacturer: 0,
                    componentFlags: 0, componentFlagsMask: 0)
                return manager.components(matching: description).map {
                    PluginDescriptor(
                        type: $0.audioComponentDescription.componentType,
                        subtype: $0.audioComponentDescription.componentSubType,
                        manufacturer: $0.audioComponentDescription
                            .componentManufacturer,
                        name: $0.name,
                        manufacturerName: $0.manufacturerName,
                        isInstrument: instrument)
                }
            }
            let instruments = descriptors(
                type: kAudioUnitType_MusicDevice, instrument: true)
            let effects = descriptors(
                type: kAudioUnitType_Effect, instrument: false)
                + descriptors(type: kAudioUnitType_MusicEffect,
                              instrument: false)
            let sort: (PluginDescriptor, PluginDescriptor) -> Bool = {
                ($0.manufacturerName + $0.name)
                    < ($1.manufacturerName + $1.name)
            }
            Task { @MainActor [weak self] in
                self?.availableInstruments = instruments.sorted(by: sort)
                self?.availableEffects = effects.sorted(by: sort)
            }
        }
    }

    // MARK: Slot management

    func slots(kind: PluginChainKind) -> [PluginSlot] {
        switch kind {
        case .master: return masterSlots
        case .monitor: return monitorSlots
        case .track: return trackSlots
        }
    }

    func unit(for slot: PluginSlot) -> AVAudioUnit? {
        units[slot.id]
    }

    /// Track indexes currently sounded by an AU instrument (their
    /// built-in render is muted in DocumentStore.play).
    var instrumentTrackIndexes: Set<Int> {
        Set(trackSlots.filter { $0.isLoaded }
            .compactMap(\.trackIndex))
    }

    func addEffect(_ descriptor: PluginDescriptor,
                   kind: PluginChainKind) {
        guard kind != .track else { return }
        let slot = PluginSlot(id: UUID(), descriptor: descriptor)
        if kind == .master {
            masterSlots.append(slot)
        } else {
            monitorSlots.append(slot)
        }
        persistSlots(kind: kind)
        instantiate(slot: slot, kind: kind)
    }

    /// Assigns (or replaces) the AU instrument for a track.
    func setTrackInstrument(_ descriptor: PluginDescriptor?,
                            trackIndex: Int) {
        if let existing = trackSlots.first(where: {
            $0.trackIndex == trackIndex
        }) {
            removeSlot(existing, kind: .track)
        }
        guard let descriptor else { return }
        let slot = PluginSlot(id: UUID(), descriptor: descriptor,
                              trackIndex: trackIndex)
        trackSlots.append(slot)
        persistSlots(kind: .track)
        instantiate(slot: slot, kind: .track)
    }

    func trackSlot(trackIndex: Int) -> PluginSlot? {
        trackSlots.first { $0.trackIndex == trackIndex }
    }

    func removeSlot(_ slot: PluginSlot, kind: PluginChainKind) {
        saveState(slot: slot, kind: kind)
        allNotesOff(slotID: slot.id)
        units[slot.id] = nil
        switch kind {
        case .master: masterSlots.removeAll { $0.id == slot.id }
        case .monitor: monitorSlots.removeAll { $0.id == slot.id }
        case .track: trackSlots.removeAll { $0.id == slot.id }
        }
        persistSlots(kind: kind)
        rewire(kind: kind)
    }

    func setBypassed(_ bypassed: Bool, slot: PluginSlot,
                     kind: PluginChainKind) {
        updateSlot(slot.id, kind: kind) { $0.bypassed = bypassed }
        units[slot.id]?.auAudioUnit.shouldBypassEffect = bypassed
        if kind == .track, bypassed {
            allNotesOff(slotID: slot.id)
        }
        persistSlots(kind: kind)
    }

    /// Called by DocumentStore when a song loads: swaps the track
    /// instrument assignments to that song's saved set.
    func setSong(hash: String?) {
        guard hash != currentSongHash else { return }
        for slot in trackSlots {
            saveState(slot: slot, kind: .track)
            allNotesOff(slotID: slot.id)
            units[slot.id] = nil
        }
        trackSlots = []
        currentSongHash = hash
        guard hash != nil else {
            rewirePlayback()
            return
        }
        trackSlots = Self.loadPersistedSlots(kind: .track, hash: hash)
        for slot in trackSlots {
            instantiate(slot: slot, kind: .track)
        }
        rewirePlayback()
    }

    // MARK: Instantiation + state

    private func instantiate(slot: PluginSlot, kind: PluginChainKind) {
        let description = slot.descriptor.componentDescription
        // Out-of-process first (sandbox-safe for third-party AUs);
        // some units refuse it, so fall back to in-process once.
        AVAudioUnit.instantiate(
            with: description, options: [.loadOutOfProcess]
        ) { [weak self] unit, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let unit {
                    self.finishInstantiate(unit, slot: slot, kind: kind)
                } else {
                    AVAudioUnit.instantiate(
                        with: description, options: [.loadInProcess]
                    ) { [weak self] unit, error in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if let unit {
                                self.finishInstantiate(
                                    unit, slot: slot, kind: kind)
                            } else {
                                self.updateSlot(slot.id, kind: kind) {
                                    $0.isLoaded = false
                                    $0.errorMessage = error?
                                        .localizedDescription
                                        ?? "Audio Unit failed to load"
                                }
                            }
                        }
                    }
                }
                _ = error
            }
        }
    }

    private func finishInstantiate(_ unit: AVAudioUnit,
                                   slot: PluginSlot,
                                   kind: PluginChainKind) {
        // Slot may have been removed while loading.
        guard slots(kind: kind).contains(where: { $0.id == slot.id })
        else { return }
        units[slot.id] = unit
        restoreState(slot: slot, kind: kind)
        let bypassed = slots(kind: kind)
            .first { $0.id == slot.id }?.bypassed ?? false
        unit.auAudioUnit.shouldBypassEffect = bypassed
        updateSlot(slot.id, kind: kind) {
            $0.isLoaded = true
            $0.errorMessage = nil
        }
        rewire(kind: kind)
    }

    private func updateSlot(_ id: UUID, kind: PluginChainKind,
                            _ change: (inout PluginSlot) -> Void) {
        switch kind {
        case .master:
            if let i = masterSlots.firstIndex(where: { $0.id == id }) {
                change(&masterSlots[i])
            }
        case .monitor:
            if let i = monitorSlots.firstIndex(where: { $0.id == id }) {
                change(&monitorSlots[i])
            }
        case .track:
            if let i = trackSlots.firstIndex(where: { $0.id == id }) {
                change(&trackSlots[i])
            }
        }
    }

    private func rewire(kind: PluginChainKind) {
        switch kind {
        case .master, .track: rewirePlayback()
        case .monitor: rewireMonitor()
        }
    }

    private func rewirePlayback() {
        let effects = masterSlots.compactMap { units[$0.id] }
        let instruments = trackSlots.compactMap { units[$0.id] }
        onPlaybackUnitsChanged?(effects, instruments)
    }

    private func rewireMonitor() {
        onMonitorUnitsChanged?(monitorSlots.compactMap { units[$0.id] })
    }

    // MARK: fullState (preset) persistence

    private func stateFileURL(slot: PluginSlot,
                              kind: PluginChainKind) -> URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first else { return nil }
        let folder = support.appendingPathComponent(
            "GuitarProReader/PluginStates", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let trackPart = slot.trackIndex.map { "-\($0)" } ?? ""
        return folder.appendingPathComponent(
            "\(kind.rawValue)-\(slot.descriptor.id)\(trackPart).plist")
    }

    /// Saves the unit's fullState (its current preset/settings).
    func saveState(slot: PluginSlot, kind: PluginChainKind) {
        guard let unit = units[slot.id],
              let state = unit.auAudioUnit.fullState,
              let url = stateFileURL(slot: slot, kind: kind)
        else { return }
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: state, format: .binary, options: 0) {
            try? data.write(to: url, options: .atomic)
        } else if let data = try? NSKeyedArchiver.archivedData(
            withRootObject: state, requiringSecureCoding: false) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func restoreState(slot: PluginSlot, kind: PluginChainKind) {
        guard let unit = units[slot.id],
              let url = stateFileURL(slot: slot, kind: kind),
              let data = try? Data(contentsOf: url) else { return }
        if let object = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
           let state = object as? [String: Any] {
            unit.auAudioUnit.fullState = state
        } else if let object = try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSDictionary.self, NSString.self,
                            NSNumber.self, NSData.self, NSArray.self],
                from: data),
                  let state = object as? [String: Any] {
            unit.auAudioUnit.fullState = state
        }
    }

    // MARK: Slot assignment persistence

    private struct PersistedSlot: Codable {
        var descriptor: PluginDescriptor
        var bypassed: Bool
        var trackIndex: Int?
    }

    private static func defaultsKey(kind: PluginChainKind,
                                    hash: String?) -> String {
        kind == .track
            ? "auTrackSlots.\(hash ?? "none")"
            : "auSlots.\(kind.rawValue)"
    }

    private func persistSlots(kind: PluginChainKind) {
        let persisted = slots(kind: kind).map {
            PersistedSlot(descriptor: $0.descriptor,
                          bypassed: $0.bypassed,
                          trackIndex: $0.trackIndex)
        }
        if let data = try? JSONEncoder().encode(persisted) {
            UserDefaults.standard.set(
                data, forKey: Self.defaultsKey(
                    kind: kind, hash: currentSongHash))
        }
    }

    private static func loadPersistedSlots(kind: PluginChainKind,
                                           hash: String? = nil)
        -> [PluginSlot] {
        guard let data = UserDefaults.standard.data(
            forKey: defaultsKey(kind: kind, hash: hash)),
              let persisted = try? JSONDecoder().decode(
                [PersistedSlot].self, from: data)
        else { return [] }
        return persisted.map {
            PluginSlot(id: UUID(), descriptor: $0.descriptor,
                       bypassed: $0.bypassed,
                       trackIndex: $0.trackIndex)
        }
    }

    // MARK: Plugin UI

    /// Opens the plugin's own view (requestViewController). Falls
    /// back to nothing when the unit has no custom view — the panel
    /// shows generic parameters in that case.
    func openPluginUI(slot: PluginSlot, kind: PluginChainKind) {
        guard let unit = units[slot.id] else { return }
        #if os(macOS)
        // AUAudioUnit.requestViewController is iOS-only; on macOS
        // the panel's generic parameter UI is used instead.
        _ = unit
        return
        #else
        unit.auAudioUnit.requestViewController { [weak self] controller in
            Task { @MainActor [weak self] in
                guard let self, let controller else { return }
                #if os(macOS)
                if let existing = self.pluginWindows[slot.id] {
                    existing.makeKeyAndOrderFront(nil)
                    return
                }
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 640,
                                        height: 480),
                    styleMask: [.titled, .closable, .resizable],
                    backing: .buffered, defer: false)
                window.title = slot.descriptor.name
                window.contentViewController = controller
                window.center()
                let delegate = PluginWindowDelegate { [weak self] in
                    self?.saveState(slot: slot, kind: kind)
                    self?.pluginWindows[slot.id] = nil
                    self?.windowDelegates[slot.id] = nil
                }
                window.delegate = delegate
                self.windowDelegates[slot.id] = delegate
                self.pluginWindows[slot.id] = window
                window.makeKeyAndOrderFront(nil)
                #else
                let scenes = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                let root = scenes.flatMap(\.windows)
                    .first { $0.isKeyWindow }?.rootViewController
                var presenter = root
                while let presented = presenter?.presentedViewController {
                    presenter = presented
                }
                presenter?.present(controller, animated: true)
                #endif
            }
        }
        #endif
    }

    // MARK: AU instrument MIDI scheduling
    //
    // The score render is offline-window based, so AU instruments
    // cannot be part of that render. Instead their notes are
    // scheduled live against the transport clock (elapsed seconds
    // from PlaybackController, count-in included) with a 20 ms
    // lookahead timer; note on/off go through
    // AVAudioUnitMIDIInstrument. Timing jitter is bounded by the
    // timer interval (~20 ms worst case, typically far less), which
    // is the honest limit of this design without sample-accurate
    // AUEvent scheduling against the engine render clock.

    private struct ScheduledNote {
        var start: Double  // seconds from music start (no count-in)
        var end: Double
        var pitch: UInt8
        var velocity: UInt8
        var channel: UInt8
        var slotID: UUID
    }

    private var schedule: [ScheduledNote] = []
    private var scheduleLoopPeriod: Double? = nil
    private var scheduleCountIn: Double = 0
    private var elapsedProvider: (() -> Double)? = nil
    private var isPlayingProvider: (() -> Bool)? = nil
    private var schedulerTimer: Timer? = nil
    private var firedIndex = 0
    private var lastLoopIteration = 0
    private var activeNotes: [String: ScheduledNote] = [:]
    private var retriggerOnNextTick = false

    /// Builds the note schedule for all assigned AU instruments and
    /// starts the scheduler. Called by DocumentStore.play.
    func startInstrumentSchedule(
        score: Score, startQuarter: Double, endQuarter: Double,
        loop: Bool, countInSeconds: Double, speed: Double,
        transpose: Int, capoSimulation: Int,
        mutedTracks: Set<Int>, soloTracks: Set<Int>,
        focusTrack: Int?, elapsed: @escaping () -> Double,
        isPlaying: @escaping () -> Bool) {
        stopInstrumentSchedule()
        let assignments = trackSlots.filter {
            $0.isLoaded && !$0.bypassed
        }
        guard !assignments.isEmpty else { return }
        let startSeconds = score.seconds(atQuarter: startQuarter,
                                         speed: speed)
        var notes: [ScheduledNote] = []
        for slot in assignments {
            guard let trackIndex = slot.trackIndex,
                  score.tracks.indices.contains(trackIndex),
                  !mutedTracks.contains(trackIndex),
                  soloTracks.isEmpty || soloTracks.contains(trackIndex),
                  focusTrack == nil || focusTrack == trackIndex
            else { continue }
            let track = score.tracks[trackIndex]
            let offset = track.isPercussion ? 0
                : transpose
                    + (track.tuning.count >= 4 ? capoSimulation : 0)
            let channel: UInt8 = track.isPercussion
                ? 9 : UInt8(trackIndex % 15 == 9
                            ? 15 : trackIndex % 15)
            var cursor = 0.0
            for measure in track.measures {
                let measureStart = cursor
                cursor += measure.quarterNotes
                if cursor <= startQuarter
                    || measureStart >= endQuarter { continue }
                for voice in measure.voices {
                    var beatQuarter = measureStart
                    for beat in voice {
                        let beatEnd = beatQuarter + beat.quarterNotes
                        defer { beatQuarter = beatEnd }
                        guard beatQuarter >= startQuarter - 0.001,
                              beatQuarter < endQuarter,
                              !beat.isRest else { continue }
                        for note in beat.notes
                        where !note.techniques.contains(.tie)
                            && !note.techniques.contains(.deadNote) {
                            guard let base = track.pitch(for: note)
                            else { continue }
                            let pitch = base + offset
                            guard (0...127).contains(pitch) else {
                                continue
                            }
                            notes.append(ScheduledNote(
                                start: score.seconds(
                                    atQuarter: beatQuarter, speed: speed)
                                    - startSeconds,
                                end: score.seconds(
                                    atQuarter: min(beatEnd, endQuarter),
                                    speed: speed) - startSeconds,
                                pitch: UInt8(pitch),
                                velocity: UInt8(
                                    max(1, min(127, note.velocity))),
                                channel: channel, slotID: slot.id))
                        }
                    }
                }
            }
        }
        schedule = notes.sorted { $0.start < $1.start }
        scheduleCountIn = countInSeconds
        scheduleLoopPeriod = loop
            ? max(0.01, score.seconds(atQuarter: endQuarter,
                                      speed: speed) - startSeconds)
            : nil
        elapsedProvider = elapsed
        isPlayingProvider = isPlaying
        firedIndex = 0
        lastLoopIteration = 0
        let timer = Timer(timeInterval: 0.02, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.schedulerTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        schedulerTimer = timer
    }

    private func schedulerTick() {
        guard let elapsedProvider,
              isPlayingProvider?() ?? false else { return }
        var local = elapsedProvider() - scheduleCountIn
        if let period = scheduleLoopPeriod, local >= 0 {
            let iteration = Int(local / period)
            if iteration != lastLoopIteration {
                lastLoopIteration = iteration
                allNotesOff()
                firedIndex = 0
            }
            local = local.truncatingRemainder(dividingBy: period)
        }
        guard local >= -0.05 else { return }
        // Note-offs first, then ons due within the lookahead.
        for (key, note) in activeNotes where note.end <= local {
            midiInstrument(slotID: note.slotID)?
                .stopNote(note.pitch, onChannel: note.channel)
            activeNotes[key] = nil
        }
        if retriggerOnNextTick {
            retriggerOnNextTick = false
            for note in schedule
            where note.start <= local && note.end > local {
                startNote(note)
            }
        }
        while firedIndex < schedule.count,
              schedule[firedIndex].start <= local + 0.01 {
            let note = schedule[firedIndex]
            firedIndex += 1
            if note.end > local {
                startNote(note)
            }
        }
    }

    private func startNote(_ note: ScheduledNote) {
        let key = "\(note.slotID)|\(note.channel)|\(note.pitch)"
        if activeNotes[key] != nil {
            midiInstrument(slotID: note.slotID)?
                .stopNote(note.pitch, onChannel: note.channel)
        }
        midiInstrument(slotID: note.slotID)?.startNote(
            note.pitch, withVelocity: note.velocity,
            onChannel: note.channel)
        activeNotes[key] = note
    }

    private func midiInstrument(slotID: UUID)
        -> AVAudioUnitMIDIInstrument? {
        units[slotID] as? AVAudioUnitMIDIInstrument
    }

    func pauseInstruments() {
        allNotesOff()
        retriggerOnNextTick = true
    }

    func stopInstrumentSchedule() {
        schedulerTimer?.invalidate()
        schedulerTimer = nil
        allNotesOff()
        schedule = []
        elapsedProvider = nil
        isPlayingProvider = nil
        firedIndex = 0
    }

    private func allNotesOff(slotID: UUID? = nil) {
        for (key, note) in activeNotes
        where slotID == nil || note.slotID == slotID {
            midiInstrument(slotID: note.slotID)?
                .stopNote(note.pitch, onChannel: note.channel)
            activeNotes[key] = nil
        }
        // Belt and braces: all-notes-off controller per instrument.
        let slotIDs = slotID.map { [$0] }
            ?? trackSlots.map(\.id)
        for id in slotIDs {
            for channel: UInt8 in [0, 9] {
                midiInstrument(slotID: id)?.sendController(
                    123, withValue: 0, onChannel: channel)
            }
        }
    }
}

#if os(macOS)
/// Retains the close handler for a plugin window (NSWindow's
/// delegate is weak) and saves plugin state on close.
private final class PluginWindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    init(onClose: @escaping () -> Void) { self.onClose = onClose }
    func windowWillClose(_ notification: Notification) { onClose() }
}
#endif
