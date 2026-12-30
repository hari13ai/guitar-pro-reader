import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
// CoreAudioKit supplies AUAudioUnit.requestViewController and
// AUGenericViewController; without it the former does not exist
// for the compiler (which once led to the macOS plugin-UI route
// being deleted instead of fixed).
import CoreAudioKit
#if os(macOS)
import AppKit
import ObjectiveC  // associated-object retention of UI factories
#else
import UIKit
#endif

#if os(macOS)
/// AUCocoaUIView.h is not exposed to Swift; declare the factory
/// protocol locally (selector uiViewForAudioUnit:withSize:).
@objc protocol AUCocoaUIBase {
    func uiView(for audioUnit: AudioUnit, withSize size: NSSize) -> NSView?
}
#endif

// MARK: - Audio Unit plugin host
//
// Hosts system Audio Units (the only plugin format supported; VST3
// would need Steinberg's SDK and a separate hosting stack):
// - scan: AudioComponentFindNext registry enumeration merged
//   with AVAudioUnitComponentManager, for instruments (aumu)
//   and effects (aufx + music effects aumf), unfiltered
// - master effect chain in the playback engine, monitor effect
//   chain in the live-input engine, and a plugin channel per
//   track: an optional AU instrument (MIDI scheduler synced to
//   the transport clock; replaces the track's sample render)
//   and/or a serial AU effect chain. A track with effects but
//   no active instrument renders as a sample stem through its
//   effects; a track with neither stays in the premix. Every
//   track can carry its own chain, independent of the others
//   and of the master chain.
// - plugin UI in its own window on macOS: first
//   AUAudioUnit.requestViewController, which on macOS returns an
//   NSViewController (AUViewController) and is the route for
//   out-of-process AUv3 (remote view) and in-process AUv3; then the
//   AUv2 Cocoa UI (kAudioUnitProperty_CocoaUI) for in-process AUv2
//   units that return no view controller. Generic parameters in
//   the panel remain the fallback for units with neither.
// - plugin latency (AUAudioUnit.latency) per slot/channel and
//   automatic delay compensation (PDC): every channel (render
//   mix through the master chain, each per-track plugin
//   channel, the monitor chain) is delayed by AVAudioUnitDelay
//   lines in the
//   engines so all align to the highest-latency channel. Toggle
//   persisted, default on; latency changes are polled and the
//   delay lines retimed live without rebuilding the graph.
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
    case master      // playback engine effect chain
    case monitor     // live-input engine effect chain
    case track       // per-track AU instrument (one per track)
    case trackEffect // per-track AU effect (serial chain)
}

/// One track's plugin channel as wired into the playback
/// engine: source is the AU instrument when present, else a
/// sample-stem player node (needsStem); effects run serially
/// after the source; compensation is this channel's PDC delay.
struct TrackPluginChannel {
    var trackIndex: Int
    var instrument: AVAudioUnit?
    var effects: [AVAudioUnit]
    var compensation: Double
    var needsStem: Bool { instrument == nil }

    /// Identity comparison ignoring compensation, so a
    /// bypass/latency retime does not rebuild the graph.
    func hasSameUnits(as other: TrackPluginChannel) -> Bool {
        trackIndex == other.trackIndex
            && instrument === other.instrument
            && effects == other.effects
    }
}

/// Everything PluginHost wires into the playback engine.
struct PlaybackPluginWiring {
    var masterEffects: [AVAudioUnit]
    var channels: [TrackPluginChannel]
    var renderCompensation: Double

    func hasSameUnits(as other: PlaybackPluginWiring) -> Bool {
        masterEffects == other.masterEffects
            && channels.count == other.channels.count
            && zip(channels, other.channels).allSatisfy {
                $0.hasSameUnits(as: $1)
            }
    }
}

/// One hosted plugin slot in a chain.
struct PluginSlot: Identifiable, Equatable {
    var id: UUID
    var descriptor: PluginDescriptor
    var bypassed: Bool = false
    var isLoaded: Bool = false
    var errorMessage: String? = nil
    /// Track index for `.track` / `.trackEffect` slots, nil for
    /// the master/monitor chains.
    var trackIndex: Int? = nil
    /// Stable per-slot key, persisted with the assignment, so
    /// two instances of the same plugin (same track or not)
    /// keep separate fullState files instead of overwriting
    /// each other's preset.
    var slotKey: String = UUID().uuidString
}

/// Plugin/channel latency in seconds plus the sample rate used to
/// express it in samples (the unit's output-bus rate).
struct PluginLatencyInfo: Equatable {
    var seconds: Double
    var sampleRate: Double
    var samples: Int { Int((seconds * sampleRate).rounded()) }
    var milliseconds: Double { seconds * 1000 }
}

@MainActor
final class PluginHost: ObservableObject {
    @Published private(set) var availableEffects: [PluginDescriptor] = []
    @Published private(set) var availableInstruments: [PluginDescriptor] = []
    @Published private(set) var hasScanned = false
    private var scanInFlight = false
    private var lastScanDate: Date?
    @Published private(set) var masterSlots: [PluginSlot] = []
    @Published private(set) var monitorSlots: [PluginSlot] = []
    @Published private(set) var trackSlots: [PluginSlot] = []
    @Published private(set) var trackEffectSlots: [PluginSlot] = []

    /// Automatic plugin delay compensation (PDC), default on.
    @Published var pdcEnabled: Bool {
        didSet {
            UserDefaults.standard.set(pdcEnabled,
                                      forKey: "pluginPDCEnabled")
            rewirePlayback()
            rewireMonitor()
        }
    }

    /// Wiring callbacks (set by DocumentStore). Setting them
    /// rewires immediately with whatever units are already
    /// loaded. The wiring carries the PDC delay-line times:
    /// render path (through the master chain) plus one per
    /// track channel; for the monitor chain, its single
    /// compensation delay.
    var onPlaybackUnitsChanged: ((PlaybackPluginWiring) -> Void)? {
        didSet { rewirePlayback() }
    }
    var onMonitorUnitsChanged: (([AVAudioUnit], Double) -> Void)? {
        didSet { rewireMonitor() }
    }

    private var units: [UUID: AVAudioUnit] = [:]
    /// Whether each loaded unit runs out-of-process (AUv3 / system
    /// hosting service) vs in-process (most AUv2). Drives the
    /// in-process reload offer when no UI can be shown.
    private var loadedOutOfProcess: [UUID: Bool] = [:]
    /// Slots whose UI should open as soon as (re)instantiation lands.
    private var pendingUIOpen: Set<UUID> = []
    /// Per-slot instantiation generation: every instantiate /
    /// remove / song switch bumps it, and async AU callbacks
    /// only land when their generation is still current. Two
    /// rapid replacements of the same slot (or remove + re-add
    /// of a persisted slot id) can no longer install the stale
    /// unit over the new one.
    private var instantiationGenerations: [UUID: Int] = [:]
    // nonisolated(unsafe): deinit must invalidate them; Timer
    // invalidation is thread-safe and these are only assigned
    // on the main actor.
    private nonisolated(unsafe) var latencyTimer: Timer?
    private var lastLatencySnapshot: [UUID: Double] = [:]
    private var currentSongHash: String?
    #if os(macOS)
    private var pluginWindows: [UUID: NSWindow] = [:]
    private var windowDelegates: [UUID: PluginWindowDelegate] = [:]
    #endif

    init() {
        pdcEnabled = UserDefaults.standard.object(
            forKey: "pluginPDCEnabled") as? Bool ?? true
        masterSlots = Self.loadPersistedSlots(kind: .master)
        monitorSlots = Self.loadPersistedSlots(kind: .monitor)
        for slot in masterSlots + monitorSlots {
            instantiate(slot: slot,
                        kind: masterSlots.contains(slot)
                            ? .master : .monitor)
        }
        // Plugin latency changes with preset/oversampling switches
        // inside the plugin UI and there is no change notification,
        // so poll once a second; a change republishes (mixer latency
        // readouts) and retimes the PDC delay lines live.
        let timer = Timer(timeInterval: 1.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkLatencyChanges()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        latencyTimer = timer
    }

    deinit {
        latencyTimer?.invalidate()
        schedulerTimer?.invalidate()
    }

    private func nextInstantiationGeneration(slotID: UUID) -> Int {
        let generation = (instantiationGenerations[slotID] ?? 0) + 1
        instantiationGenerations[slotID] = generation
        return generation
    }

    private func isCurrentInstantiation(slotID: UUID,
                                        generation: Int) -> Bool {
        instantiationGenerations[slotID] == generation
    }

    /// Invalidates any in-flight instantiation for a slot being
    /// removed or swapped out by a song change.
    private func invalidateInstantiation(slotID: UUID) {
        _ = nextInstantiationGeneration(slotID: slotID)
    }

    private func checkLatencyChanges() {
        guard !units.isEmpty else {
            if !lastLatencySnapshot.isEmpty {
                lastLatencySnapshot = [:]
            }
            return
        }
        var snapshot: [UUID: Double] = [:]
        for (id, unit) in units {
            snapshot[id] = unit.auAudioUnit.latency
        }
        guard snapshot != lastLatencySnapshot else { return }
        lastLatencySnapshot = snapshot
        objectWillChange.send()
        rewirePlayback()
        rewireMonitor()
    }

    // MARK: Scanning

    /// Scans the system for Audio Units: every instrument (aumu),
    /// effect (aufx) and music effect (aumf), system units
    /// included, with subtype/manufacturer as wildcards and no
    /// componentFlags filtering (a flagsMask would hide every
    /// non-sandbox-safe AUv2). Two sources are merged and deduped
    /// by component identity:
    /// - AudioComponentFindNext, the low-level registry every
    ///   host (Logic, JUCE, Element) enumerates; it lists AUv2
    ///   .component bundles that AVAudioUnitComponentManager can
    ///   omit for a sandboxed process.
    /// - AVAudioUnitComponentManager, which additionally surfaces
    ///   AUv3 app extensions and carries cleaner display names.
    /// Rescans are allowed (throttled): latching "scanned" before
    /// the first, possibly partial, result landed — e.g. while
    /// the system was still validating components — used to pin
    /// a short list for the whole session.
    func scanIfNeeded() {
        guard !scanInFlight else { return }
        if hasScanned, let last = lastScanDate,
           Date().timeIntervalSince(last) < 30,
           !availableEffects.isEmpty
            || !availableInstruments.isEmpty {
            return
        }
        scanInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scanned = Self.scanComponents()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scanInFlight = false
                self.hasScanned = true
                self.lastScanDate = Date()
                if scanned.instruments != self.availableInstruments {
                    self.availableInstruments = scanned.instruments
                }
                if scanned.effects != self.availableEffects {
                    self.availableEffects = scanned.effects
                }
            }
        }
    }

    private nonisolated static func scanComponents()
        -> (instruments: [PluginDescriptor],
            effects: [PluginDescriptor]) {
        let types: [(OSType, Bool)] = [
            (kAudioUnitType_MusicDevice, true),   // aumu
            (kAudioUnitType_Effect, false),       // aufx
            (kAudioUnitType_MusicEffect, false),  // aumf
        ]
        var byID: [String: PluginDescriptor] = [:]
        // Registry first, component manager second so its names
        // win on duplicates; a duplicate only replaces an entry
        // when it carries at least as much display information.
        for (type, instrument) in types {
            for descriptor in registryDescriptors(
                type: type, instrument: instrument) {
                byID[descriptor.id] = descriptor
            }
        }
        let manager = AVAudioUnitComponentManager.shared()
        for (type, instrument) in types {
            let description = AudioComponentDescription(
                componentType: type, componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0, componentFlagsMask: 0)
            for component in manager.components(matching: description) {
                let desc = component.audioComponentDescription
                var descriptor = PluginDescriptor(
                    type: desc.componentType,
                    subtype: desc.componentSubType,
                    manufacturer: desc.componentManufacturer,
                    name: component.name,
                    manufacturerName: component.manufacturerName,
                    isInstrument: instrument)
                descriptor = normalized(descriptor)
                if let existing = byID[descriptor.id],
                   descriptor.manufacturerName.isEmpty,
                   !existing.manufacturerName.isEmpty {
                    continue
                }
                byID[descriptor.id] = descriptor
            }
        }
        let sort: (PluginDescriptor, PluginDescriptor) -> Bool = {
            ($0.manufacturerName + "\u{1}" + $0.name)
                .localizedCaseInsensitiveCompare(
                    $1.manufacturerName + "\u{1}" + $1.name)
                == .orderedAscending
        }
        let all = byID.values.map(normalized)
        return (all.filter(\.isInstrument).sorted(by: sort),
                all.filter { !$0.isInstrument }.sorted(by: sort))
    }

    /// AudioComponentFindNext enumeration for one type, subtype
    /// and manufacturer wildcarded (0), flags unfiltered.
    private nonisolated static func registryDescriptors(
        type: OSType, instrument: Bool) -> [PluginDescriptor] {
        var query = AudioComponentDescription(
            componentType: type, componentSubType: 0,
            componentManufacturer: 0,
            componentFlags: 0, componentFlagsMask: 0)
        var result: [PluginDescriptor] = []
        var component: AudioComponent? = nil
        // Cap is a runaway guard only; real systems list hundreds.
        for _ in 0..<10000 {
            guard let next = AudioComponentFindNext(component, &query)
            else { break }
            component = next
            var desc = AudioComponentDescription()
            guard AudioComponentGetDescription(next, &desc) == noErr,
                  desc.componentType == type else { continue }
            var nameRef: Unmanaged<CFString>? = nil
            var fullName = ""
            if AudioComponentCopyName(next, &nameRef) == noErr,
               let nameRef {
                fullName = nameRef.takeRetainedValue() as String
            }
            // Registry names are "Manufacturer: Name".
            var manufacturerName = ""
            var name = fullName
            if let colon = fullName.firstIndex(of: ":") {
                manufacturerName = String(fullName[..<colon])
                    .trimmingCharacters(in: .whitespaces)
                name = String(fullName[fullName.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
            }
            result.append(normalized(PluginDescriptor(
                type: desc.componentType,
                subtype: desc.componentSubType,
                manufacturer: desc.componentManufacturer,
                name: name, manufacturerName: manufacturerName,
                isInstrument: instrument)))
        }
        return result
    }

    /// Guarantees a non-empty name and manufacturer: the picker
    /// groups by manufacturer, so an empty one would bury the
    /// plugin in an untitled submenu that looks like it is gone.
    private nonisolated static func normalized(
        _ descriptor: PluginDescriptor) -> PluginDescriptor {
        var descriptor = descriptor
        descriptor.name = descriptor.name
            .trimmingCharacters(in: .whitespaces)
        descriptor.manufacturerName = descriptor.manufacturerName
            .trimmingCharacters(in: .whitespaces)
        if descriptor.manufacturerName.isEmpty {
            descriptor.manufacturerName =
                fourCCString(descriptor.manufacturer)
        }
        if descriptor.name.isEmpty {
            descriptor.name = fourCCString(descriptor.subtype)
        }
        return descriptor
    }

    private nonisolated static func fourCCString(
        _ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff), UInt8(value & 0xff),
        ]
        let text = String(bytes: bytes, encoding: .macOSRoman)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return text.isEmpty ? "Audio Unit" : text
    }

    // MARK: Slot management

    func slots(kind: PluginChainKind) -> [PluginSlot] {
        switch kind {
        case .master: return masterSlots
        case .monitor: return monitorSlots
        case .track: return trackSlots
        case .trackEffect: return trackEffectSlots
        }
    }

    func unit(for slot: PluginSlot) -> AVAudioUnit? {
        units[slot.id]
    }

    /// Track indexes currently sounded by an AU instrument
    /// (loaded and not bypassed; a bypassed instrument hands
    /// the track back to its sample render/stem instead of
    /// silencing it).
    var instrumentTrackIndexes: Set<Int> {
        Set(trackSlots.filter { $0.isLoaded && !$0.bypassed }
            .compactMap(\.trackIndex))
    }

    /// Tracks with at least one loaded AU effect. The effect
    /// stays in the channel even while bypassed (dry stem), so
    /// bypass is a retime, not a graph rebuild.
    var effectTrackIndexes: Set<Int> {
        Set(trackEffectSlots.filter { $0.isLoaded }
            .compactMap(\.trackIndex))
    }

    /// Tracks sounding through their own plugin channel rather
    /// than the premix: active AU instrument and/or loaded
    /// effects. DocumentStore excludes these from the premix.
    var channelTrackIndexes: Set<Int> {
        instrumentTrackIndexes.union(effectTrackIndexes)
    }

    /// Channel tracks whose source is the sample render (no
    /// active AU instrument): playback renders these as stems
    /// through their effect chain. A track whose instrument is
    /// still loading or failed also stems, so it never goes
    /// silent waiting for the plugin.
    var stemTrackIndexes: Set<Int> {
        effectTrackIndexes.subtracting(instrumentTrackIndexes)
    }

    /// Stable signature of every track chain (descriptor +
    /// bypass + loaded), for DocumentStore's play fingerprint:
    /// a chain change while paused must not instant-resume the
    /// old render.
    var chainFingerprint: String {
        (trackSlots + trackEffectSlots)
            .sorted {
                ($0.trackIndex ?? -1, $0.slotKey)
                    < ($1.trackIndex ?? -1, $1.slotKey)
            }
            .map {
                "\($0.trackIndex ?? -1):\($0.descriptor.id)"
                    + ":\($0.bypassed):\($0.isLoaded)"
            }
            .joined(separator: ",")
    }

    func addEffect(_ descriptor: PluginDescriptor,
                   kind: PluginChainKind) {
        guard kind == .master || kind == .monitor else { return }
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

    /// Appends an AU effect to one track's serial chain. Any
    /// track can carry effects, with or without an AU
    /// instrument, independent of every other track.
    func addTrackEffect(_ descriptor: PluginDescriptor,
                        trackIndex: Int) {
        let slot = PluginSlot(id: UUID(), descriptor: descriptor,
                              trackIndex: trackIndex)
        trackEffectSlots.append(slot)
        persistSlots(kind: .trackEffect)
        instantiate(slot: slot, kind: .trackEffect)
    }

    /// One track's effect slots in chain (insertion) order.
    func effectSlots(trackIndex: Int) -> [PluginSlot] {
        trackEffectSlots.filter { $0.trackIndex == trackIndex }
    }

    func removeSlot(_ slot: PluginSlot, kind: PluginChainKind) {
        invalidateInstantiation(slotID: slot.id)
        saveState(slot: slot, kind: kind)
        allNotesOff(slotID: slot.id)
        closePluginWindow(slotID: slot.id)
        units[slot.id] = nil
        loadedOutOfProcess[slot.id] = nil
        pendingUIOpen.remove(slot.id)
        switch kind {
        case .master: masterSlots.removeAll { $0.id == slot.id }
        case .monitor: monitorSlots.removeAll { $0.id == slot.id }
        case .track: trackSlots.removeAll { $0.id == slot.id }
        case .trackEffect:
            trackEffectSlots.removeAll { $0.id == slot.id }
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
        // Bypassed units drop out of the PDC target; retime delays.
        rewire(kind: kind)
    }

    /// Called by DocumentStore when a song loads: swaps the track
    /// instrument assignments to that song's saved set.
    func setSong(hash: String?) {
        guard hash != currentSongHash else { return }
        for slot in trackSlots {
            invalidateInstantiation(slotID: slot.id)
            saveState(slot: slot, kind: .track)
            allNotesOff(slotID: slot.id)
            closePluginWindow(slotID: slot.id)
            units[slot.id] = nil
            loadedOutOfProcess[slot.id] = nil
            pendingUIOpen.remove(slot.id)
        }
        for slot in trackEffectSlots {
            invalidateInstantiation(slotID: slot.id)
            saveState(slot: slot, kind: .trackEffect)
            closePluginWindow(slotID: slot.id)
            units[slot.id] = nil
            loadedOutOfProcess[slot.id] = nil
            pendingUIOpen.remove(slot.id)
        }
        trackSlots = []
        trackEffectSlots = []
        currentSongHash = hash
        guard hash != nil else {
            rewirePlayback()
            return
        }
        trackSlots = Self.loadPersistedSlots(kind: .track, hash: hash)
        for slot in trackSlots {
            instantiate(slot: slot, kind: .track)
        }
        trackEffectSlots = Self.loadPersistedSlots(
            kind: .trackEffect, hash: hash)
        for slot in trackEffectSlots {
            instantiate(slot: slot, kind: .trackEffect)
        }
        rewirePlayback()
    }

    // MARK: Instantiation + state

    private func instantiate(slot: PluginSlot, kind: PluginChainKind,
                             forceInProcess: Bool = false) {
        let description = slot.descriptor.componentDescription
        let generation = nextInstantiationGeneration(slotID: slot.id)
        if forceInProcess {
            instantiateInProcess(slot: slot, kind: kind,
                                 description: description,
                                 generation: generation)
            return
        }
        // Out-of-process first (sandbox-safe for third-party AUs;
        // the AUv3 route, and AUv2 via the system hosting service);
        // some units refuse it, so fall back to in-process once,
        // which the audio-unit-host entitlement permits.
        AVAudioUnit.instantiate(
            with: description, options: [.loadOutOfProcess]
        ) { [weak self] unit, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isCurrentInstantiation(
                        slotID: slot.id, generation: generation)
                else { return }
                if let unit {
                    self.loadedOutOfProcess[slot.id] = true
                    self.finishInstantiate(unit, slot: slot, kind: kind)
                } else {
                    self.instantiateInProcess(
                        slot: slot, kind: kind,
                        description: description,
                        generation: generation)
                }
            }
        }
    }

    private func instantiateInProcess(
        slot: PluginSlot, kind: PluginChainKind,
        description: AudioComponentDescription,
        generation: Int) {
        AVAudioUnit.instantiate(
            with: description, options: [.loadInProcess]
        ) { [weak self] unit, error in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isCurrentInstantiation(
                        slotID: slot.id, generation: generation)
                else { return }
                if let unit {
                    self.loadedOutOfProcess[slot.id] = false
                    self.finishInstantiate(unit, slot: slot, kind: kind)
                } else {
                    self.pendingUIOpen.remove(slot.id)
                    let base = error?.localizedDescription
                        ?? "Audio Unit failed to load"
                    let hint = LanguageStore()
                        .t(.pluginLoadFailedHint)
                    self.updateSlot(slot.id, kind: kind) {
                        $0.isLoaded = false
                        $0.errorMessage = base + "\n" + hint
                    }
                }
            }
        }
    }

    private func finishInstantiate(_ unit: AVAudioUnit,
                                   slot: PluginSlot,
                                   kind: PluginChainKind) {
        // Slot may have been removed/replaced while loading;
        // generation checks in the callbacks are the primary
        // guard, this keeps finishInstantiate safe on its own.
        guard let current = slots(kind: kind)
            .first(where: { $0.id == slot.id }),
              current.descriptor.id == slot.descriptor.id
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
        if pendingUIOpen.remove(slot.id) != nil,
           let current = slots(kind: kind)
               .first(where: { $0.id == slot.id }) {
            openPluginUI(slot: current, kind: kind)
        }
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
        case .trackEffect:
            if let i = trackEffectSlots.firstIndex(
                where: { $0.id == id }) {
                change(&trackEffectSlots[i])
            }
        }
    }

    private func rewire(kind: PluginChainKind) {
        switch kind {
        case .master, .track, .trackEffect: rewirePlayback()
        case .monitor: rewireMonitor()
        }
    }

    private func rewirePlayback() {
        let plan = pdcPlan
        // One channel per track that has an active instrument
        // and/or loaded effects, in track order. A bypassed or
        // still-loading instrument is not wired as the source:
        // the channel stems the sample render through the
        // effects (or, with no effects, the track is simply
        // back in the premix and has no channel).
        let channels = channelTrackIndexes.sorted().map { index in
            TrackPluginChannel(
                trackIndex: index,
                instrument: trackSlot(trackIndex: index).flatMap {
                    slot in
                    slot.isLoaded && !slot.bypassed
                        ? units[slot.id] : nil
                },
                effects: effectSlots(trackIndex: index)
                    .compactMap { units[$0.id] },
                compensation: plan.trackCompensation[index] ?? 0)
        }
        onPlaybackUnitsChanged?(PlaybackPluginWiring(
            masterEffects: masterSlots.compactMap { units[$0.id] },
            channels: channels,
            renderCompensation: plan.masterCompensation))
    }

    private func rewireMonitor() {
        onMonitorUnitsChanged?(
            monitorSlots.compactMap { units[$0.id] },
            pdcPlan.monitorCompensation)
    }

    // MARK: Latency + PDC (plugin delay compensation)
    //
    // Channels: the render mix (through the master effect
    // chain) and each per-track plugin channel (AU instrument
    // and/or serial track effects, straight to the mixer,
    // bypassing the master chain). A channel's latency is the
    // sum of its loaded, non-bypassed units' AUAudioUnit.latency
    // (seconds) — for a track, its instrument (when active)
    // plus every effect in its chain. PDC delays every
    // playback channel by (max channel latency - own latency)
    // with AVAudioUnitDelay lines in the playback engine, so
    // all playback channels sound aligned at the maximum.
    // Tracks with no plugin channel are part of the render mix
    // and inherit its compensation.
    //
    // The live monitor chain is deliberately NOT a PDC
    // channel: delaying the player's own guitar to match the
    // slowest playback plugin (or dragging the accompaniment
    // to the monitor chain's latency) is exactly what DAWs
    // avoid -- input monitoring stays at minimum latency and
    // only playback channels align among themselves.

    /// Pure alignment math, mirrored by
    /// Tools/check_plugin_latency.py: compensation per channel so
    /// latency + compensation is identical (= the maximum) for all.
    static func pdcCompensations(channelLatencies: [Double],
                                 enabled: Bool) -> [Double] {
        guard enabled, let target = channelLatencies.max()
        else { return channelLatencies.map { _ in 0 } }
        return channelLatencies.map { max(0, target - $0) }
    }

    private struct PDCPlan {
        var target: Double
        var masterLatency: Double
        var monitorLatency: Double
        var masterCompensation: Double
        var monitorCompensation: Double
        var trackLatency: [Int: Double]
        var trackCompensation: [Int: Double]
    }

    private func effectiveLatency(_ slot: PluginSlot) -> Double {
        guard !slot.bypassed, let unit = units[slot.id] else { return 0 }
        return max(0, unit.auAudioUnit.latency)
    }

    private var pdcPlan: PDCPlan {
        let master = masterSlots.reduce(0) { $0 + effectiveLatency($1) }
        let monitor = monitorSlots.reduce(0) {
            $0 + effectiveLatency($1)
        }
        // Per-track channel latency: active instrument plus
        // serial effects. Only real channels enter the PDC
        // target; a bypassed instrument with no effects is
        // back in the premix and must not raise the target.
        var trackLatency: [Int: Double] = [:]
        for index in channelTrackIndexes {
            var latency = 0.0
            if let slot = trackSlot(trackIndex: index),
               instrumentTrackIndexes.contains(index) {
                latency += effectiveLatency(slot)
            }
            for slot in effectSlots(trackIndex: index) {
                latency += effectiveLatency(slot)
            }
            trackLatency[index] = latency
        }
        let trackIndexes = trackLatency.keys.sorted()
        let channels = [master]
            + trackIndexes.map { trackLatency[$0] ?? 0 }
        let comps = Self.pdcCompensations(channelLatencies: channels,
                                          enabled: pdcEnabled)
        var trackCompensation: [Int: Double] = [:]
        for (offset, index) in trackIndexes.enumerated() {
            trackCompensation[index] = comps[1 + offset]
        }
        return PDCPlan(
            target: channels.max() ?? 0,
            masterLatency: master, monitorLatency: monitor,
            masterCompensation: comps[0],
            // Monitor compensation is always zero (see above).
            monitorCompensation: 0,
            trackLatency: trackLatency,
            trackCompensation: trackCompensation)
    }

    private func sampleRate(for slot: PluginSlot?) -> Double {
        if let slot, let unit = units[slot.id] {
            let rate = (unit.auAudioUnit.outputBusses.count > 0 ? unit.auAudioUnit.outputBusses[0].format.sampleRate : 0)
            if rate > 0 { return rate }
            let inputRate = (unit.auAudioUnit.inputBusses.count > 0 ? unit.auAudioUnit.inputBusses[0].format.sampleRate : 0)
            if inputRate > 0 { return inputRate }
        }
        return 44100
    }

    /// One plugin's reported latency (nil until loaded).
    func pluginLatency(for slot: PluginSlot) -> PluginLatencyInfo? {
        guard let unit = units[slot.id] else { return nil }
        return PluginLatencyInfo(
            seconds: max(0, unit.auAudioUnit.latency),
            sampleRate: sampleRate(for: slot))
    }

    /// First loaded slot on a track (instrument, then effects),
    /// for sample-rate conversion of its latency readout.
    private func firstLoadedSlot(trackIndex: Int) -> PluginSlot? {
        if let slot = trackSlot(trackIndex: trackIndex),
           units[slot.id] != nil {
            return slot
        }
        return effectSlots(trackIndex: trackIndex)
            .first { units[$0.id] != nil }
    }

    /// Channel latency for the mixer strips / inspector: nil
    /// trackIndex is the master/render channel; a track with a
    /// plugin channel reports its own chain latency, a track
    /// without one rides the render mix.
    func channelLatency(trackIndex: Int?) -> PluginLatencyInfo {
        let plan = pdcPlan
        if let trackIndex, let latency = plan.trackLatency[trackIndex] {
            return PluginLatencyInfo(
                seconds: latency,
                sampleRate: sampleRate(for: firstLoadedSlot(
                    trackIndex: trackIndex)))
        }
        return PluginLatencyInfo(
            seconds: plan.masterLatency,
            sampleRate: sampleRate(for: masterSlots.first {
                units[$0.id] != nil
            }))
    }

    /// PDC delay applied to that channel (0 when PDC is off).
    func channelCompensation(trackIndex: Int?)
        -> PluginLatencyInfo {
        let plan = pdcPlan
        let latency = channelLatency(trackIndex: trackIndex)
        let seconds: Double
        if let trackIndex,
           let comp = plan.trackCompensation[trackIndex] {
            seconds = comp
        } else {
            seconds = plan.masterCompensation
        }
        return PluginLatencyInfo(seconds: seconds,
                                 sampleRate: latency.sampleRate)
    }

    var monitorLatency: PluginLatencyInfo {
        PluginLatencyInfo(
            seconds: pdcPlan.monitorLatency,
            sampleRate: sampleRate(for: monitorSlots.first {
                units[$0.id] != nil
            }))
    }

    var monitorCompensation: PluginLatencyInfo {
        PluginLatencyInfo(seconds: pdcPlan.monitorCompensation,
                          sampleRate: monitorLatency.sampleRate)
    }

    /// Latency every channel is aligned to when PDC is on.
    var pdcTargetLatency: PluginLatencyInfo {
        PluginLatencyInfo(seconds: pdcPlan.target,
                          sampleRate: channelLatency(
                              trackIndex: nil).sampleRate)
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
            "\(kind.rawValue)-\(slot.descriptor.id)\(trackPart)"
                + "-\(slot.slotKey).plist")
    }

    /// Pre-slotKey state filename, read as a migration fallback
    /// so presets saved before per-slot files still restore.
    private func legacyStateFileURL(slot: PluginSlot,
                                    kind: PluginChainKind) -> URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first else { return nil }
        let folder = support.appendingPathComponent(
            "GuitarProReader/PluginStates", isDirectory: true)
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
        guard let unit = units[slot.id] else { return }
        let urls = [stateFileURL(slot: slot, kind: kind),
                    legacyStateFileURL(slot: slot, kind: kind)]
            .compactMap { $0 }
        guard let data = urls.lazy.compactMap({
            try? Data(contentsOf: $0)
        }).first else { return }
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
        /// Optional so assignments saved before per-slot state
        /// files still decode (they get a fresh key).
        var slotKey: String?
    }

    private static func defaultsKey(kind: PluginChainKind,
                                    hash: String?) -> String {
        switch kind {
        case .track:
            return "auTrackSlots.\(hash ?? "none")"
        case .trackEffect:
            return "auTrackEffectSlots.\(hash ?? "none")"
        case .master, .monitor:
            return "auSlots.\(kind.rawValue)"
        }
    }

    private func persistSlots(kind: PluginChainKind) {
        let persisted = slots(kind: kind).map {
            PersistedSlot(descriptor: $0.descriptor,
                          bypassed: $0.bypassed,
                          trackIndex: $0.trackIndex,
                          slotKey: $0.slotKey)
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
                       trackIndex: $0.trackIndex,
                       slotKey: $0.slotKey ?? UUID().uuidString)
        }
    }

    // MARK: Plugin UI
    //
    // macOS routes, in order:
    // 1. AUAudioUnit.requestViewController — on macOS this returns
    //    an NSViewController (AUViewController). It is the only
    //    route for out-of-process AUv3 (the controller is a remote
    //    view bridged from the plugin process) and also serves
    //    in-process AUv3. The controller is embedded as the content
    //    view controller of a dedicated NSWindow.
    // 2. AUv2 Cocoa UI (kAudioUnitProperty_CocoaUI) for in-process
    //    AUv2 units that vend no view controller: load the view
    //    bundle named by AudioUnitCocoaViewInfo, instantiate its
    //    AUCocoaUIBase factory, and embed the NSView it returns.
    // 3. Neither: AUGenericViewController (system generic
    //    parameter UI) in the plugin window, reason in the
    //    subtitle; the Privacy & Security / reload-in-process
    //    alert remains for units with no parameter tree either.

    func openPluginUI(slot: PluginSlot, kind: PluginChainKind) {
        guard let unit = units[slot.id] else { return }
        #if os(macOS)
        if let existing = pluginWindows[slot.id] {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        // Route 1: requestViewController (CoreAudioKit). On
        // macOS the completion vends an NSViewController
        // (AUViewController, already associated with the unit by
        // the system; for out-of-process AUv3 it is a remote
        // view). The handler may fire off the main thread.
        unit.auAudioUnit.requestViewController { [weak self] controller in
            Task { @MainActor [weak self] in
                guard let self, self.units[slot.id] === unit
                else { return }
                if let controller {
                    // Force loadView now so the window can size
                    // to the plugin's real frame/preferred size.
                    _ = controller.view
                    self.showPluginWindow(
                        contentViewController: controller,
                        slot: slot, kind: kind)
                } else if let view = self.cocoaUIView(for: unit) {
                    // Route 2: in-process AUv2 Cocoa UI.
                    view.autoresizingMask = [.width, .height]
                    let wrapper = NSViewController()
                    wrapper.view = view
                    wrapper.preferredContentSize = view.frame.size
                    self.showPluginWindow(
                        contentViewController: wrapper,
                        slot: slot, kind: kind)
                } else {
                    self.showGenericPluginUI(
                        unit: unit, slot: slot, kind: kind)
                }
            }
        }
        #else
        unit.auAudioUnit.requestViewController { controller in
            Task { @MainActor in
                guard let controller else { return }
                let scenes = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                let root = scenes.flatMap(\.windows)
                    .first { $0.isKeyWindow }?.rootViewController
                var presenter = root
                while let presented = presenter?.presentedViewController {
                    presenter = presented
                }
                presenter?.present(controller, animated: true)
            }
        }
        #endif
    }

    #if os(macOS)
    private func showPluginWindow(
        contentViewController controller: NSViewController,
        slot: PluginSlot, kind: PluginChainKind,
        subtitle: String? = nil) {
        if let existing = pluginWindows[slot.id] {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = slot.descriptor.name
        window.subtitle = subtitle ?? ""
        window.isReleasedWhenClosed = false
        // Retains the (possibly remote) view controller for the
        // window's lifetime; dropping it would blank an
        // out-of-process AUv3 view.
        window.contentViewController = controller
        // Size to the plugin's preferred size when it reports one
        // (remote AUv3 views do), else its view's frame, capped to
        // the visible screen.
        var size = controller.preferredContentSize
        if size.width <= 0 || size.height <= 0 {
            size = controller.view.frame.size
        }
        // Some units vend a zero-frame view and only lay out
        // once given a size; seed one before measuring again.
        if size.width <= 0 || size.height <= 0 {
            controller.view.frame = NSRect(
                x: 0, y: 0, width: 640, height: 480)
            controller.view.layoutSubtreeIfNeeded()
            size = controller.view.frame.size
        }
        if size.width <= 0 || size.height <= 0 {
            size = NSSize(width: 640, height: 480)
        }
        if let visible = NSScreen.main?.visibleFrame.size {
            size.width = min(size.width, visible.width)
            size.height = min(size.height, visible.height)
        }
        window.setContentSize(size)
        window.center()
        let delegate = PluginWindowDelegate { [weak self] in
            self?.saveState(slot: slot, kind: kind)
            self?.pluginWindows[slot.id] = nil
            self?.windowDelegates[slot.id] = nil
        }
        window.delegate = delegate
        windowDelegates[slot.id] = delegate
        pluginWindows[slot.id] = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func closePluginWindow(slotID: UUID) {
        pluginWindows[slotID]?.close()
        pluginWindows[slotID] = nil
        windowDelegates[slotID] = nil
    }

    /// AUv2 Cocoa UI: AudioUnitCocoaViewInfo is a CFURL (view
    /// bundle) followed by one or more CFString class names; a
    /// class conforming to AUCocoaUIBase vends the view. The CF
    /// objects are caller-owned (takeRetainedValue balances the
    /// property copy). Only meaningful in-process — for an
    /// out-of-process unit the property simply fails.
    private func cocoaUIView(for unit: AVAudioUnit) -> NSView? {
        let audioUnit = unit.audioUnit
        var size: UInt32 = 0
        let pointerSize = MemoryLayout<UnsafeRawPointer>.size
        guard AudioUnitGetPropertyInfo(
                audioUnit, kAudioUnitProperty_CocoaUI,
                kAudioUnitScope_Global, 0, &size, nil) == noErr,
              size >= UInt32(pointerSize * 2)
        else { return nil }
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: 8)
        defer { buffer.deallocate() }
        var ioSize = size
        guard AudioUnitGetProperty(
                audioUnit, kAudioUnitProperty_CocoaUI,
                kAudioUnitScope_Global, 0, buffer, &ioSize) == noErr,
              ioSize >= UInt32(pointerSize * 2)
        else { return nil }
        let classCount = (Int(ioSize) - pointerSize) / pointerSize
        let bundleURL = Unmanaged<CFURL>.fromOpaque(
            buffer.load(as: UnsafeRawPointer.self))
            .takeRetainedValue() as URL
        var classNames: [String] = []
        for index in 0..<classCount {
            let pointer = buffer.load(
                fromByteOffset: pointerSize * (index + 1),
                as: UnsafeRawPointer.self)
            classNames.append(
                Unmanaged<CFString>.fromOpaque(pointer)
                    .takeRetainedValue() as String)
        }
        guard let bundle = Bundle(url: bundleURL),
              bundle.load() || bundle.isLoaded else { return nil }
        for className in classNames {
            guard let factoryClass = bundle.classNamed(className)
                    as? NSObject.Type,
                  let factory = factoryClass.init()
                    as? AUCocoaUIBase
            else { continue }
            // Typed protocol call: withSize is an NSSize struct.
            // The previous perform(_:with:with:) passed an
            // NSValue object pointer where the plugin read two
            // doubles, so AUv2 views got a garbage size and
            // typically never appeared.
            // AUCocoaUIView.h has no nullability annotations, so
            // route through an explicit Optional: a factory that
            // returns nil must not trap as an implicitly
            // unwrapped optional.
            let rawView: NSView? = factory.uiView(
                for: audioUnit,
                withSize: NSSize(width: 640, height: 480))
            guard let view = rawView else { continue }
            // The view does not guarantee retaining its factory;
            // keep it alive for the view's lifetime.
            objc_setAssociatedObject(
                view, &Self.cocoaFactoryKey, factory,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return view
        }
        return nil
    }

    private static var cocoaFactoryKey: UInt8 = 0

    /// Route 3: no custom UI from either route. Open the system
    /// generic parameter UI (AUGenericViewController) in the
    /// plugin window instead of dead-ending, with the reason in
    /// the window subtitle; only when even that is unavailable
    /// (no parameter tree) fall back to the explanatory alert,
    /// which also offers the in-process reload for units running
    /// out-of-process.
    private func showGenericPluginUI(unit: AVAudioUnit,
                                     slot: PluginSlot,
                                     kind: PluginChainKind) {
        let hasParameters = !(unit.auAudioUnit.parameterTree?
            .allParameters.isEmpty ?? true)
        guard hasParameters else {
            showPluginUIFailure(slot: slot, kind: kind)
            return
        }
        let controller = AUGenericViewController()
        controller.auAudioUnit = unit.auAudioUnit
        let language = LanguageStore()
        var reason = language.t(.pluginUINoViewTitle)
        if loadedOutOfProcess[slot.id] == true {
            reason += " (out-of-process unit vended no view; "
                + "generic parameters shown)"
        } else {
            reason += " (no custom view; generic parameters shown)"
        }
        showPluginWindow(contentViewController: controller,
                         slot: slot, kind: kind, subtitle: reason)
    }

    private func showPluginUIFailure(slot: PluginSlot,
                                     kind: PluginChainKind) {
        let language = LanguageStore()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = language.t(.pluginUINoViewTitle)
            + " \u{2014} " + slot.descriptor.name
        alert.informativeText = language.t(.pluginUINoViewBody)
        alert.addButton(withTitle: language.t(.ok))
        alert.addButton(withTitle: language.t(.pluginUIOpenSettings))
        let canReloadInProcess = loadedOutOfProcess[slot.id] == true
        if canReloadInProcess {
            alert.addButton(
                withTitle: language.t(.pluginUIReloadInProcess))
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertSecondButtonReturn {
            // Privacy & Security pane (macOS 13+ Settings URL,
            // legacy preference-pane URL as fallback).
            let modern = URL(string: "x-apple.systempreferences:"
                + "com.apple.settings.PrivacySecurity.extension")
            let legacy = URL(string: "x-apple.systempreferences:"
                + "com.apple.preference.security?Privacy")
            if let modern, NSWorkspace.shared.open(modern) {
                return
            }
            if let legacy { NSWorkspace.shared.open(legacy) }
        } else if canReloadInProcess,
                  response == .alertThirdButtonReturn {
            reloadInProcess(slot: slot, kind: kind)
        }
    }

    /// Re-instantiates an out-of-process unit in-process (where its
    /// AUv2 Cocoa UI can load) and opens its UI when it lands. The
    /// preset state is saved first and restored by the normal
    /// finishInstantiate path.
    private func reloadInProcess(slot: PluginSlot,
                                 kind: PluginChainKind) {
        saveState(slot: slot, kind: kind)
        allNotesOff(slotID: slot.id)
        closePluginWindow(slotID: slot.id)
        units[slot.id] = nil
        loadedOutOfProcess[slot.id] = nil
        updateSlot(slot.id, kind: kind) {
            $0.isLoaded = false
            $0.errorMessage = nil
        }
        rewire(kind: kind)
        pendingUIOpen.insert(slot.id)
        instantiate(slot: slot, kind: kind, forceInProcess: true)
    }
    #else
    private func closePluginWindow(slotID: UUID) {}
    #endif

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

    private struct ScheduledControl {
        var time: Double
        var bendSemitones: Double?
        var expression: UInt8?
        var channel: UInt8
        var slotID: UUID
    }

    private var schedule: [ScheduledNote] = []
    private var controlSchedule: [ScheduledControl] = []
    private var controlFiredIndex = 0
    private var scheduleLoopPeriod: Double? = nil
    private var scheduleCountIn: Double = 0
    private var elapsedProvider: (() -> Double)? = nil
    private var isPlayingProvider: (() -> Bool)? = nil
    private nonisolated(unsafe) var schedulerTimer: Timer? = nil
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
        var controls: [ScheduledControl] = []
        let measureStarts = score.measureStartQuarters()
        var melodicChannel = 0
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
                    + (track.fretted ? capoSimulation : 0)
            let channel: UInt8
            if track.isPercussion {
                channel = 9
            } else {
                channel = UInt8(melodicChannel == 9
                                ? 15 : melodicChannel)
                melodicChannel += 1
                if melodicChannel == 9 { melodicChannel = 10 }
                if melodicChannel > 15 { melodicChannel = 0 }
            }
            // Bend range +-12 semitones on this channel.
            if !track.isPercussion,
               let instrument = midiInstrument(slotID: slot.id) {
                instrument.sendController(101, withValue: 0,
                                          onChannel: channel)
                instrument.sendController(100, withValue: 0,
                                          onChannel: channel)
                instrument.sendController(6, withValue: 12,
                                          onChannel: channel)
                instrument.sendController(38, withValue: 0,
                                          onChannel: channel)
                instrument.sendController(101, withValue: 127,
                                          onChannel: channel)
                instrument.sendController(100, withValue: 127,
                                          onChannel: channel)
            }
            func seconds(_ quarter: Double) -> Double {
                score.seconds(atQuarter: quarter, speed: speed)
                    - startSeconds
            }
            let voiceCount = track.measures.map(\.voices.count)
                .max() ?? 0
            for voiceIndex in 0..<voiceCount {
                var flatBeats: [(beat: Beat, start: Double)] = []
                for (measureIndex, measure)
                    in track.measures.enumerated()
                where voiceIndex < measure.voices.count {
                    var cursor = measureStarts[safe: measureIndex] ?? 0
                    for beat in measure.voices[voiceIndex] {
                        flatBeats.append((beat, cursor))
                        cursor += beat.quarterNotes
                    }
                }
                var hairpinGain: [UUID: Double] = [:]
                var runStart = 0
                let beatsOnly = flatBeats.map(\.beat)
                while runStart < beatsOnly.count {
                    guard let kind = beatsOnly[runStart].hairpin
                    else {
                        runStart += 1
                        continue
                    }
                    var runEnd = runStart
                    while runEnd + 1 < beatsOnly.count,
                          beatsOnly[runEnd + 1].hairpin == kind {
                        runEnd += 1
                    }
                    let span = max(1, runEnd - runStart)
                    for index in runStart...runEnd {
                        let phase = Double(index - runStart)
                            / Double(span)
                        hairpinGain[beatsOnly[index].id] =
                            kind == .crescendo
                            ? 0.6 + 0.52 * phase
                            : 1.12 - 0.52 * phase
                    }
                    runStart = runEnd + 1
                }
                // Tie merging: pitch -> index in `notes` of the
                // sounding origin, extended by each destination
                // across barlines (the old schedule truncated
                // every AU note at its first beat's end).
                var tieOrigin: [Int: Int] = [:]
                for (beatIndex, entry) in flatBeats.enumerated() {
                    let beat = entry.beat
                    let beatQuarter = entry.start
                    let beatEnd = beatQuarter + beat.quarterNotes
                    if beat.isRest || beat.notes.isEmpty { continue }
                    if beatEnd <= startQuarter
                        || beatQuarter >= endQuarter { continue }
                    let ordered = beat.notes.sorted {
                        $0.string > $1.string
                    }
                    for (noteIndex, note) in ordered.enumerated()
                    where !note.techniques.contains(.deadNote) {
                        guard let base = track.soundingPitch(for: note)
                        else { continue }
                        let pitch = base + offset
                        guard (0...127).contains(pitch) else {
                            continue
                        }
                        let end = seconds(min(beatEnd, endQuarter))
                        if note.techniques.contains(.tie),
                           let originIndex = tieOrigin[pitch],
                           notes.indices.contains(originIndex) {
                            notes[originIndex].end = max(
                                notes[originIndex].end, end)
                            continue
                        }
                        let strumIndex = beat.strumDirection == -1
                            ? ordered.count - 1 - noteIndex
                            : noteIndex
                        let strum = ordered.count > 1 && track.fretted
                            ? Double(strumIndex) * 0.011 : 0
                        let start = max(0, seconds(beatQuarter))
                            + strum
                        let gain = hairpinGain[beat.id] ?? 1
                        let velocity = UInt8(min(127, max(1, Int(
                            (Double(note.velocity) * gain)
                                .rounded()))))
                        func appendNote(pitch: Int, start: Double,
                                        end: Double,
                                        velocity: UInt8) {
                            guard (0...127).contains(pitch),
                                  end > start else { return }
                            notes.append(ScheduledNote(
                                start: start, end: end,
                                pitch: UInt8(pitch),
                                velocity: velocity,
                                channel: channel, slotID: slot.id))
                        }
                        if let graceFret = note.graceFret,
                           track.fretted,
                           let open = track.tuning[safe:
                               note.string - 1] {
                            let graceSeconds = min(
                                0.12, max(0.05,
                                          (end - start) * 0.3))
                            appendNote(
                                pitch: open + track.capo + graceFret
                                    + offset,
                                start: start - graceSeconds,
                                end: start,
                                velocity: UInt8(min(127, max(1,
                                    note.graceVelocity
                                        ?? Int(velocity) - 12))))
                        }
                        if note.techniques.contains(.tremoloPicking),
                           !track.isPercussion {
                            let period = note.tremoloPeriodQuarters
                                ?? 0.25
                            let repeats = max(1, min(32, Int(
                                (beat.quarterNotes
                                    / max(0.03, period)).rounded())))
                            let step = (end - start)
                                / Double(repeats)
                            for repeatIndex in 0..<repeats {
                                appendNote(
                                    pitch: pitch,
                                    start: start
                                        + Double(repeatIndex) * step,
                                    end: start
                                        + Double(repeatIndex + 1)
                                            * step,
                                    velocity: velocity)
                            }
                            continue
                        }
                        if note.techniques.contains(.trill),
                           !track.isPercussion,
                           let trillFret = note.trillFret {
                            let period = note.trillPeriodQuarters
                                ?? 0.125
                            let segments = max(2, min(64, Int(
                                (beat.quarterNotes
                                    / max(0.03, period)).rounded())))
                            let step = (end - start)
                                / Double(segments)
                            for segment in 0..<segments {
                                appendNote(
                                    pitch: segment % 2 == 0
                                        ? pitch
                                        : pitch
                                            + (trillFret - note.fret),
                                    start: start
                                        + Double(segment) * step,
                                    end: start
                                        + Double(segment + 1) * step,
                                    velocity: velocity)
                            }
                            continue
                        }
                        appendNote(pitch: pitch, start: start,
                                   end: end, velocity: velocity)
                        tieOrigin[pitch] = notes.count - 1
                        if note.techniques.contains(.bend)
                            || note.techniques.contains(.slide) {
                            var slideDelta: Double?
                            if let written = track.pitch(for: note) {
                                for next in flatBeats[
                                    (beatIndex + 1)...] {
                                    if let target = next.beat.notes
                                        .first(where: {
                                            $0.string == note.string
                                                && !$0.techniques
                                                    .contains(
                                                        .deadNote)
                                        }),
                                       let targetPitch = track.pitch(
                                           for: target) {
                                        slideDelta = Double(
                                            targetPitch - written)
                                        break
                                    }
                                    if !next.beat.notes.isEmpty {
                                        break
                                    }
                                }
                            }
                            for progress in [0.0, 0.3, 0.6, 1.0] {
                                var semitones = 0.0
                                if note.techniques.contains(.bend) {
                                    semitones += note.bendSemitones(
                                        atProgress: progress)
                                }
                                if note.techniques.contains(.slide) {
                                    semitones += note.slideSemitones(
                                        atProgress: progress,
                                        targetDelta: slideDelta)
                                }
                                controls.append(ScheduledControl(
                                    time: start
                                        + (end - start) * progress,
                                    bendSemitones: semitones,
                                    expression: nil,
                                    channel: channel,
                                    slotID: slot.id))
                            }
                            controls.append(ScheduledControl(
                                time: end, bendSemitones: 0,
                                expression: nil, channel: channel,
                                slotID: slot.id))
                        }
                        if note.techniques.contains(.fadeIn) {
                            for step in 0...4 {
                                let phase = Double(step) / 4
                                controls.append(ScheduledControl(
                                    time: start
                                        + (end - start) * phase,
                                    bendSemitones: nil,
                                    expression: UInt8(min(127, max(
                                        0, Int(15 + 112
                                            * pow(phase, 1.2))))),
                                    channel: channel,
                                    slotID: slot.id))
                            }
                            controls.append(ScheduledControl(
                                time: end, bendSemitones: nil,
                                expression: 127, channel: channel,
                                slotID: slot.id))
                        } else if let gainValue = hairpinGain[beat.id] {
                            controls.append(ScheduledControl(
                                time: start, bendSemitones: nil,
                                expression: UInt8(min(127, max(0,
                                    Int(gainValue / 1.12 * 127)))),
                                channel: channel, slotID: slot.id))
                        }
                    }
                }
            }
        }
        schedule = notes.sorted { $0.start < $1.start }
        controlSchedule = controls.sorted { $0.time < $1.time }
        controlFiredIndex = 0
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
                controlFiredIndex = 0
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
        while controlFiredIndex < controlSchedule.count,
              controlSchedule[controlFiredIndex].time <= local + 0.01 {
            let control = controlSchedule[controlFiredIndex]
            controlFiredIndex += 1
            guard let instrument = midiInstrument(
                slotID: control.slotID) else { continue }
            if let semitones = control.bendSemitones {
                let value = min(16383, max(0, Int(
                    8192 + semitones / 12 * 8192)))
                instrument.sendPitchBend(UInt16(value),
                                         onChannel: control.channel)
            }
            if let expression = control.expression {
                instrument.sendController(11, withValue: expression,
                                          onChannel: control.channel)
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
        // Non-looping schedule exhausted: stop the 20 ms timer
        // instead of firing it for the rest of the session.
        if scheduleLoopPeriod == nil,
           firedIndex >= schedule.count,
           controlFiredIndex >= controlSchedule.count,
           activeNotes.isEmpty {
            stopInstrumentSchedule()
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
        controlSchedule = []
        controlFiredIndex = 0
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
