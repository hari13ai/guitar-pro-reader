import Foundation
import SwiftUI
import Combine
import AVFoundation  // plugin wiring types from PluginHost

/// Playback cursor rendering mode.
enum CursorMode: String, CaseIterable, Sendable {
    case beatLine
    case measureHighlight
    case scrollOnly
}

struct Selection: Equatable, Sendable {
    var measureIndex: Int = 0
    var beatIndex: Int = 0
    var voiceIndex: Int = 0
    var noteIndex: Int? = nil
    var string: Int = 1
}

/// Central document + playback state. All edits go through `mutate`,
/// which pushes undo and refreshes derived data (chord timeline,
/// sections) so nothing goes stale (audit B13).
@MainActor
final class DocumentStore: ObservableObject {
    @Published var score: Score = .demo()
    @Published var fileName: String = "Demo Riff"
    @Published var selectedTrackIndex: Int = 0
    @Published var selection = Selection()
    @Published var errorMessage: String? = nil
    @Published var toastMessage: String? = nil
    @Published var isDirty: Bool = false

    @Published var tones: [Int: ToneSettings] = [:]
    @Published var mutedTracks: Set<Int> = []
    @Published var soloTracks: Set<Int> = []
    @Published var focusTrack: Bool = false
    /// Global preferences (settings page) persist across launches
    /// as the defaults for new songs; per-song state (hash-keyed)
    /// still wins when a known song is reopened, and applying it
    /// must not overwrite the global defaults — see
    /// `applyingSongState`. Saved values are loaded in init and
    /// never replaced by the built-in defaults.
    private var applyingSongState = false
    private func persistPreference(_ value: Any, forKey key: String) {
        guard !applyingSongState else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    @Published var speed: Double = 1.0 {
        didSet { persistPreference(speed, forKey: "pref.speed") }
    }
    @Published var fixedTempo: Bool = false
    @Published var metronome: Bool = false {
        didSet { persistPreference(metronome, forKey: "pref.metronome") }
    }
    @Published var loopEnabled: Bool = false
    @Published var loopStartMeasure: Int = 0
    @Published var loopEndMeasure: Int = 3
    @Published var followPlayback: Bool = true {
        didSet {
            persistPreference(followPlayback, forKey: "pref.followPlayback")
        }
    }
    @Published var zoom: Double = 1.0 {
        didSet { persistPreference(zoom, forKey: "pref.zoom") }
    }
    @Published var horizontalScroll: Bool = false {
        didSet {
            persistPreference(horizontalScroll,
                              forKey: "pref.horizontalScroll")
        }
    }
    @Published var showChords: Bool = true {
        didSet { persistPreference(showChords, forKey: "pref.showChords") }
    }
    @Published var showStaff: Bool = false {
        didSet { persistPreference(showStaff, forKey: "pref.showStaff") }
    }
    @Published var countIn: Bool = false {
        didSet { persistPreference(countIn, forKey: "pref.countIn") }
    }
    /// Measures per system (row): 0 = automatic (4 in 4/4, fewer
    /// for wide meters / very dense measures), otherwise fixed.
    @Published var measuresPerRow: Int = 0 {
        didSet {
            persistPreference(measuresPerRow, forKey: "pref.measuresPerRow")
        }
    }
    /// Technique marks on the score (P.M., bends, slides, …).
    @Published var showTechniques: Bool = true {
        didSet {
            persistPreference(showTechniques, forKey: "pref.showTechniques")
        }
    }
    /// Interface font scale (0.85 / 1.0 / 1.15 / 1.3), applied as
    /// a Dynamic Type size at the app root. Dark appearance stays
    /// fixed (dim, easy on the eyes).
    @Published var uiFontScale: Double = 1.0 {
        didSet { persistPreference(uiFontScale, forKey: "pref.uiFontScale") }
    }
    var uiDynamicTypeSize: DynamicTypeSize {
        switch uiFontScale {
        case ..<0.95: return .small
        case ..<1.08: return .large
        case ..<1.22: return .xLarge
        default: return .xxLarge
        }
    }
    @Published var repeatExpand: Bool = false
    @Published var transpose: Int = 0
    @Published var capoSimulation: Int = 0
    @Published var trainerEnabled: Bool = false
    @Published var trainerStep: Double = 5
    @Published var trainerTarget: Double = 100
    @Published var scaleRoot: Int = -1
    @Published var scaleMode: ScaleMode = .major
    /// Fingering area (fretboard/keyboard) is open by default; a manual
    /// collapse is remembered across launches.
    @Published var fretboardCollapsed: Bool = false {
        didSet {
            UserDefaults.standard.set(fretboardCollapsed,
                                      forKey: "fretboardCollapsed")
        }
    }
    /// Master fader. Deliberately NOT @Published: a drag fires
    /// dozens of ticks per second and publishing each one
    /// invalidated every view observing the store (score canvas,
    /// track list, panels) — the whole app flickered while the
    /// sound stuttered. The fader views keep a local mirror for
    /// their own redraw; here the value only retargets the
    /// playback gain ramp (see GainRamp).
    var accompanimentVolume: Double = 0.85 {
        didSet { playback.accompanimentVolume = Float(accompanimentVolume) }
    }
    /// Track volumes being dragged, by track index. Kept out of
    /// `score` until the drag commits: mutating the @Published
    /// score per tick invalidated the whole view tree, and the
    /// old code also scheduled a playback restart (full
    /// re-render from the playhead) 120 ms after every tick, so
    /// a slow drag restarted playback repeatedly. During a drag
    /// nothing publishes and nothing restarts; on commit the
    /// value lands in the score once and at most one coalesced
    /// restart re-renders with the new balance (track gain is
    /// baked into the premix render, there is no per-track gain
    /// node to ramp for non-plugin tracks).
    private var pendingTrackVolumes: [Int: Double] = [:]
    private var pendingTrackPans: [Int: Double] = [:]

    /// Volume a fader should show: the in-flight drag value if
    /// any, else the score's.
    func effectiveTrackVolume(trackIndex: Int) -> Double {
        if let pending = pendingTrackVolumes[trackIndex] {
            return pending
        }
        guard score.tracks.indices.contains(trackIndex) else {
            return 0.8
        }
        return score.tracks[trackIndex].volume
    }
    // Top-5 additions: library/state, backing track, playback modes,
    // keyboard editing.
    @Published var cursorMode: CursorMode = .beatLine {
        didSet {
            persistPreference(cursorMode.rawValue, forKey: "pref.cursorMode")
        }
    }
    @Published var focusMode: Bool = false {
        didSet { updateWakeLock() }
    }
    @Published var keepAwake: Bool = true {
        didSet {
            persistPreference(keepAwake, forKey: "pref.keepAwake")
            updateWakeLock()
        }
    }
    @Published var synthMuted: Bool = false
    @Published var writeFromFretboard: Bool = false
    /// Measure-range selection (drag on score / Shift+arrows).
    @Published var rangeStartMeasure: Int? = nil
    @Published var rangeEndMeasure: Int? = nil
    @Published private(set) var currentHash: String? = nil
    @Published private(set) var measureIssues: [MeasureIssue] = []

    let library = LibraryStore()
    let backing = BackingTrackController()
    let wakeLock = WakeLockController()
    private var clipboardMeasures: [Measure] = []
    private var clipboardBeat: Beat? = nil
    private var stateSaveTask: Task<Void, Never>?

    @Published private(set) var chordTimeline: [ChordEvent] = []
    /// Cached measure start quarters, refreshed with the score.
    /// `Score.measureStartQuarters()` allocates and scans on every
    /// call; it was being called per mixer strip per redraw.
    private(set) var measureStarts: [Double] = []
    /// Bumped whenever the score content changes (load / edit / undo).
    /// Lets the score canvas compare a cheap revision number instead
    /// of deep-comparing the whole score to decide on a redraw.
    private(set) var scoreRevision = 0
    /// Flat/sharp spelling verdict for the whole score, computed
    /// once per score revision in `refreshDerived`. Views used to
    /// call `PitchName.preferFlats(score:)` inside `body` -- a full
    /// scan of every non-percussion note (Shine On: 9,201 notes /
    /// ~35k nested-loop visits per call), repeated by the tab
    /// canvas, fingerboard (x2), chord panel, inspector tuning
    /// row (once per string) and scale grid (once per pitch
    /// class) on every 15 Hz playback publish and every 60 pt of
    /// scroll. The verdict only depends on score content, so it
    /// belongs with the other derived caches.
    private(set) var preferFlats = false
    /// Per-track note counts, cached per score revision: the
    /// track list rendered `track.noteCount` (a full-track scan)
    /// for every row on every store publish -- 10,889 note visits
    /// per body pass on a 16-track score.
    private(set) var trackNoteCounts: [Int] = []
    private(set) var totalNoteCount = 0
    private(set) var trackActiveFractions: [Double] = []
    /// Duration-issue measure indexes grouped by track, cached
    /// per score revision (was a filter+Set rebuild per tab-canvas
    /// body evaluation).
    private var issueIndexesByTrack: [Int: Set<Int>] = [:]

    /// Total score length in quarters, O(1) from the cached
    /// measure starts (`score.totalQuarters` rescans the first
    /// track's measures; the LCD and tab rows read this inside
    /// view bodies during playback).
    var cachedTotalQuarters: Double {
        guard let lastStart = measureStarts.last,
              let lastMeasure = score.tracks.first?.measures.last
        else { return score.totalQuarters }
        return lastStart + lastMeasure.quarterNotes
    }

    /// Binary-search measure lookup over the cached starts.
    func measureIndex(atQuarter quarter: Double) -> Int {
        var low = 0
        var high = measureStarts.count - 1
        var result = 0
        while low <= high {
            let mid = (low + high) / 2
            if measureStarts[mid] <= quarter {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var undoCount = 0
    @Published private(set) var redoCount = 0

    private var undoStack: [Score] = []
    private var redoStack: [Score] = []
    private var lastTrainerIteration = -1
    private var restartTask: Task<Void, Never>?
    /// Bumped on every score edit; part of the resume fingerprint.
    private var editGeneration = 0
    private var lastPlayFingerprint: String?
    /// Logic-style play start point: where the current/last playback
    /// run began (the loop head in loop mode). Space pauses back to
    /// here and restarts from here; Shift+Space pauses/resumes in
    /// place instead. Seeking while paused (tap, arrow-key measure
    /// jump, section jump) moves the start point to the seek target,
    /// matching Logic's playhead-is-the-start-point behaviour.
    private(set) var lastPlayStartQuarter: Double = 0
    private var previewGeneration = 0
    /// Latest open() wins: parsing runs off the main actor, and a
    /// slow parse of a previous file must not replace a newer
    /// score the user opened meanwhile.
    private var openGeneration = 0
    @Published private(set) var isOpeningScore = false

    let playback = PlaybackController()
    let samples = SampleLibrary()
    /// Audio Unit plugin host (master/monitor effects, per-track
    /// AU instrument + serial effect chains). See PluginHost.swift.
    let plugins = PluginHost()
    let language = LanguageStore()
    /// Live input (monitor/tuner/pitch tracking) and note feedback.
    let live = LiveAudioController()
    let feedback = FeedbackController()

    private var cancellables: Set<AnyCancellable> = []

    init() {
        // Fingering area open unless the user collapsed it before.
        if UserDefaults.standard.object(forKey: "fretboardCollapsed") != nil {
            fretboardCollapsed = UserDefaults.standard
                .bool(forKey: "fretboardCollapsed")
        }
        // Global preferences: a saved value always wins over the
        // built-in default; assigning in init does not fire didSet,
        // so loading never writes anything back.
        let prefs = UserDefaults.standard
        if prefs.object(forKey: "pref.speed") != nil {
            speed = min(1.5, max(0.3, prefs.double(forKey: "pref.speed")))
        }
        if prefs.object(forKey: "pref.metronome") != nil {
            metronome = prefs.bool(forKey: "pref.metronome")
        }
        if prefs.object(forKey: "pref.followPlayback") != nil {
            followPlayback = prefs.bool(forKey: "pref.followPlayback")
        }
        if prefs.object(forKey: "pref.zoom") != nil {
            zoom = min(2.5, max(0.5, prefs.double(forKey: "pref.zoom")))
        }
        if prefs.object(forKey: "pref.horizontalScroll") != nil {
            horizontalScroll = prefs.bool(forKey: "pref.horizontalScroll")
        }
        if prefs.object(forKey: "pref.showChords") != nil {
            showChords = prefs.bool(forKey: "pref.showChords")
        }
        if prefs.object(forKey: "pref.showStaff") != nil {
            showStaff = prefs.bool(forKey: "pref.showStaff")
        }
        if prefs.object(forKey: "pref.countIn") != nil {
            countIn = prefs.bool(forKey: "pref.countIn")
        }
        if [0, 2, 3, 4, 6].contains(prefs.integer(forKey: "pref.measuresPerRow")),
           prefs.object(forKey: "pref.measuresPerRow") != nil {
            measuresPerRow = prefs.integer(forKey: "pref.measuresPerRow")
        }
        if prefs.object(forKey: "pref.showTechniques") != nil {
            showTechniques = prefs.bool(forKey: "pref.showTechniques")
        }
        if prefs.object(forKey: "pref.uiFontScale") != nil {
            uiFontScale = min(1.3, max(0.85,
                prefs.double(forKey: "pref.uiFontScale")))
        }
        if let raw = prefs.string(forKey: "pref.cursorMode"),
           let saved = CursorMode(rawValue: raw) {
            cursorMode = saved
        }
        if prefs.object(forKey: "pref.keepAwake") != nil {
            keepAwake = prefs.bool(forKey: "pref.keepAwake")
        }
        // NOTE: playback changes are deliberately NOT forwarded to
        // the store. Forwarding made every 30 Hz cursor tick
        // invalidate the entire view tree (full-score Canvas, track
        // list, panels) — the main cause of playback stutter. Views
        // that need the playhead observe `playback` directly (LCD,
        // transport, fretboard, mixer meters, cursor overlay), and
        // it now publishes coarsely at ~15 Hz; the score cursor
        // interpolates at 60 fps on its own layer without publishing.
        // Language changes still forward so all text redraws.
        language.objectWillChange
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
        playback.accompanimentVolume = Float(accompanimentVolume)
        playback.onLoopIteration = { [weak self] iteration in
            self?.handleLoopIteration(iteration)
        }
        playback.onPlayheadTick = { [weak self] quarter in
            self?.feedback.handlePlayhead(quarter)
        }
        playback.onFinished = { [weak self] in
            self?.plugins.stopInstrumentSchedule()
            self?.backing.pause()
            self?.updateWakeLock()
            self?.feedback.playbackFinished()
        }
        // Audio/persistence failures surface as UI errors instead
        // of silent "playing" / silently lost library state.
        playback.onEngineFailure = { [weak self] message in
            self?.errorMessage = message
        }
        live.onError = { [weak self] message in
            self?.errorMessage = message
        }
        library.$persistenceError
            .compactMap { $0 }
            .sink { [weak self] message in
                MainActor.assumeIsolated {
                    self?.errorMessage = message
                }
            }
            .store(in: &cancellables)
        feedback.objectWillChange
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
        feedback.bind(store: self, live: live)
        plugins.onPlaybackUnitsChanged = { [weak self] wiring in
            self?.playbackUnitsChanged(wiring: wiring)
        }
        plugins.onMonitorUnitsChanged = { [weak self] units, comp in
            self?.live.setMonitorPluginUnits(
                units, compensationSeconds: comp)
        }
        backing.objectWillChange
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
        library.objectWillChange
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
        // Debounced per-song state saving: any store change schedules
        // a save 1.5 s later; the playback cursor keeps deferring it
        // until pause/stop, and load/terminate save explicitly.
        objectWillChange
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleStateSave()
                }
            }
            .store(in: &cancellables)
        refreshDerived()
        // Restore a remembered GP soundbank folder in the background.
        if let folder = samples.restoreBookmarkedFolder() {
            let library = samples
            DispatchQueue.global(qos: .utility).async { [weak self] in
                _ = library.loadLibrary(folder: folder)
                Task { @MainActor [weak self] in
                    self?.autoAssignBankInstruments()
                    self?.objectWillChange.send()
                }
            }
        }
    }

    // MARK: Derived state

    var selectedTrack: Track? {
        score.tracks.indices.contains(selectedTrackIndex)
            ? score.tracks[selectedTrackIndex] : nil
    }

    var selectedBeat: Beat? {
        guard let track = selectedTrack,
              track.measures.indices.contains(selection.measureIndex)
        else { return nil }
        let measure = track.measures[selection.measureIndex]
        let voice = measure.voices[safe: selection.voiceIndex]
            ?? measure.beats
        return voice[safe: selection.beatIndex]
    }

    var selectedNote: Note? {
        guard let beat = selectedBeat, let index = selection.noteIndex,
              beat.notes.indices.contains(index) else { return nil }
        return beat.notes[index]
    }

    var canPlayOrExport: Bool {
        // Cached total, not `score.noteCount`: that is a full
        // 16-track scan and this getter runs inside view bodies
        // (transport button x2 per 15 Hz playback publish, menu
        // validation, export buttons) -- a top main-thread frame
        // in the 2026-12-31 playback sample. `totalNoteCount` is
        // refreshed with the score in `refreshDerived`.
        !score.isPartiallyDecoded && totalNoteCount > 0
    }

    var sections: [(name: String, measureIndex: Int, quarter: Double)] {
        let starts = score.measureStartQuarters()
        var result: [(String, Int, Double)] = []
        guard let first = score.tracks.first else { return result }
        for (index, measure) in first.measures.enumerated() {
            if let section = measure.sectionName, !section.isEmpty {
                result.append((section, index, starts[safe: index] ?? 0))
            }
        }
        return result
    }

    var currentLyric: String {
        let quarter = playback.currentQuarter
        guard playback.isPlaying || quarter > 0,
              let track = selectedTrack else { return "" }
        let starts = measureStarts
        var lyric = ""
        // Only the current measure can contain the latest lyric at
        // or before the playhead in the common case; scan backwards
        // from there instead of from measure 1 on every redraw.
        guard !track.measures.isEmpty else { return "" }
        let current = min(measureIndex(atQuarter: quarter),
                          track.measures.count - 1)
        for measureIndex in stride(from: current, through: 0, by: -1) {
            let measure = track.measures[measureIndex]
            var cursor = starts[safe: measureIndex] ?? 0
            for beat in measure.beats {
                if cursor <= quarter, let text = beat.text, !text.isEmpty {
                    lyric = text
                }
                cursor += beat.quarterNotes
                if cursor > quarter { break }
            }
            if !lyric.isEmpty { return lyric }
        }
        return lyric
    }

    func tone(for trackIndex: Int) -> ToneSettings {
        if let tone = tones[trackIndex] { return tone }
        guard score.tracks.indices.contains(trackIndex) else {
            return ToneSettings.presets[1]
        }
        return ToneSettings.default(for: score.tracks[trackIndex])
    }

    func setTone(_ tone: ToneSettings, for trackIndex: Int) {
        tones[trackIndex] = tone
        samples.preload(score: score, tones: resolvedTones(),
                        transpose: transpose,
                        capoSimulation: capoSimulation)
        scheduleRestartIfPlaying()
    }

    func effectivePan(trackIndex: Int) -> Double {
        if let pending = pendingTrackPans[trackIndex] { return pending }
        guard score.tracks.indices.contains(trackIndex) else { return 0 }
        return Mixer.role(track: score.tracks[trackIndex],
                          tone: tone(for: trackIndex),
                          allTracks: score.tracks,
                          trackIndex: trackIndex).pan
    }

    /// Per-track meter target, from notes sounding now. The meter
    /// samples this at 60 fps with the interpolated playhead
    /// (`atQuarter`), so attacks land on the note instead of on the
    /// next coarse (~15 Hz) publish; MeterBallistics smooths the
    /// on/off target into a falling needle. Zero while stopped or
    /// in count-in, so the meter decays instead of snapping off.
    func level(trackIndex: Int, atQuarter: Double? = nil) -> Double {
        // Signal-driven meter: the render session's per-track
        // peak envelope at the playhead (track gain/pan/master
        // included), scaled by the accompaniment fader. The
        // old meter showed note velocity/127 -- no volume, pan
        // or decay, and anything over velocity 108 read red.
        guard playback.isPlaying, !playback.isInCountIn,
              score.tracks.indices.contains(trackIndex),
              !mutedTracks.contains(trackIndex) else { return 0 }
        return playback.trackLevel(trackIndex: trackIndex)
            * accompanimentVolume
    }

    private func refreshDerived() {
        scoreRevision += 1
        measureStarts = score.measureStartQuarters()
        preferFlats = PitchName.preferFlats(score: score)
        trackNoteCounts = score.tracks.map(\.noteCount)
        totalNoteCount = trackNoteCounts.reduce(0, +)
        trackActiveFractions = score.tracks.map(\.activeMeasureFraction)
        chordTimeline = ChordTimeline.build(score: score,
                                            preferFlats: preferFlats)
        measureIssues = MeasureValidator.issues(in: score)
        issueIndexesByTrack = Dictionary(
            grouping: measureIssues, by: \.trackIndex)
            .mapValues { Set($0.map(\.measureIndex)) }
    }

    var issueMeasureIndexes: Set<Int> {
        issueIndexesByTrack[selectedTrackIndex] ?? []
    }

    // MARK: Per-song state (hash-keyed)

    func captureState() -> SongState {
        flushPendingTrackVolumes()
        var state = SongState()
        state.speed = speed
        state.loopEnabled = loopEnabled
        state.loopStartMeasure = loopStartMeasure
        state.loopEndMeasure = loopEndMeasure
        state.selectedTrackIndex = selectedTrackIndex
        state.mutedTracks = mutedTracks.sorted()
        state.soloTracks = soloTracks.sorted()
        state.volumes = score.tracks.map(\.volume)
        state.pans = score.tracks.map(\.pan)
        state.tones = Dictionary(uniqueKeysWithValues:
            tones.map { (String($0.key), $0.value) })
        state.transpose = transpose
        state.capoSimulation = capoSimulation
        state.zoom = zoom
        state.cursorMode = cursorMode.rawValue
        state.backingFileName = backing.fileName
        state.backingOffsetMs = backing.offsetMs
        state.backingVolume = backing.volume
        state.backingMuted = backing.muted
        state.synthMuted = synthMuted
        return state
    }

    func saveCurrentState() {
        guard let currentHash else { return }
        library.saveState(captureState(), forHash: currentHash)
    }

    private func scheduleStateSave() {
        guard currentHash != nil else { return }
        stateSaveTask?.cancel()
        stateSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.saveCurrentState()
        }
    }

    private func applyState(_ state: SongState) {
        // Per-song values override the global defaults for this
        // song only; they must not be written back as preferences.
        applyingSongState = true
        defer { applyingSongState = false }
        speed = min(1.5, max(0.3, state.speed))
        loopEnabled = state.loopEnabled
        loopStartMeasure = min(max(0, state.loopStartMeasure),
                               max(0, score.measureCount - 1))
        loopEndMeasure = min(max(loopStartMeasure, state.loopEndMeasure),
                             max(0, score.measureCount - 1))
        if score.tracks.indices.contains(state.selectedTrackIndex) {
            selectedTrackIndex = state.selectedTrackIndex
        }
        mutedTracks = Set(state.mutedTracks
            .filter { score.tracks.indices.contains($0) })
        soloTracks = Set(state.soloTracks
            .filter { score.tracks.indices.contains($0) })
        for (index, volume) in state.volumes.enumerated()
        where score.tracks.indices.contains(index) {
            score.tracks[index].volume = min(1.2, max(0, volume))
        }
        for (index, pan) in state.pans.enumerated()
        where score.tracks.indices.contains(index) {
            score.tracks[index].pan = min(1, max(-1, pan))
        }
        tones = Dictionary(uniqueKeysWithValues:
            state.tones.compactMap { key, value in
                Int(key).map { ($0, value) }
            }.filter { score.tracks.indices.contains($0.0) })
        transpose = state.transpose
        capoSimulation = state.capoSimulation
        zoom = min(2.5, max(0.5, state.zoom))
        cursorMode = CursorMode(rawValue: state.cursorMode) ?? .beatLine
        synthMuted = state.synthMuted
        backing.offsetMs = state.backingOffsetMs
        backing.volume = state.backingVolume
        backing.muted = state.backingMuted
        if let backingName = state.backingFileName,
           let hash = currentHash,
           let url = library.backingURL(forHash: hash,
                                        fileName: backingName) {
            _ = backing.load(url: url, fileName: backingName)
        }
    }

    func updateWakeLock() {
        wakeLock.setEnabled(keepAwake
                            && (playback.isPlaying
                                || playback.isRendering || focusMode))
    }

    // MARK: File handling

    /// Parses off the main actor (a large/hostile file must not
    /// freeze the UI; ZIP/GPIF caps bound the work), then loads
    /// on the main actor. Only the latest open wins.
    func open(data: Data, filename: String) {
        guard data.count <= ZipArchive.maxTotalUncompressedBytes else {
            errorMessage = language.errorMessage(
                for: ScoreError.corrupted("file-too-large"))
            return
        }
        openGeneration += 1
        let generation = openGeneration
        isOpeningScore = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<Score, ScoreError>
            do {
                let parsed = try ScoreIO.parse(data: data,
                                               filename: filename)
                // Empty scores are corrupt in every format, not
                // blank documents.
                guard !parsed.tracks.isEmpty,
                      parsed.measureCount > 0 else {
                    throw ScoreError.corrupted("empty-score")
                }
                result = .success(parsed)
            } catch let error as ScoreError {
                result = .failure(error)
            } catch {
                result = .failure(.corrupted(
                    error.localizedDescription))
            }
            await MainActor.run { [weak self] in
                guard let self,
                      generation == self.openGeneration else {
                    return
                }
                self.isOpeningScore = false
                switch result {
                case .success(let parsed):
                    self.saveCurrentState()
                    let hash = self.library.register(
                        data: data, filename: filename,
                        score: parsed)
                    self.load(score: parsed, filename: filename,
                              hash: hash)
                    self.toastMessage =
                        "\(self.language.t(.openedScore)) \(filename)"
                case .failure(let error):
                    self.errorMessage =
                        self.language.errorMessage(for: error)
                }
            }
        }
    }

    func openLibraryEntry(_ entry: LibraryEntry) {
        guard let data = library.data(for: entry) else {
            errorMessage = language.t(.readFailed)
            return
        }
        open(data: data, filename: entry.fileName)
    }

    /// Batch import (files/folders) off the main actor's critical
    /// path; metadata parsing of a large folder can take a while.
    func importToLibrary(urls: [URL]) {
        toastMessage = language.t(.importingLibrary)
        Task.detached(priority: .userInitiated) { [weak self] in
            // Parsing/copying thousands of files stays off the main
            // actor; only the index merge hops back.
            let result = LibraryStore.importFiles(urls: urls)
            await MainActor.run { [weak self] in
                guard let self else { return }
                let dropped = library.mergeImported(result.entries)
                var message = "\(language.t(.libraryImported)) "
                    + "\(result.imported - dropped)"
                if result.skipped + dropped > 0 {
                    message += " · \(result.skipped + dropped) "
                        + language.t(.librarySkipped)
                }
                toastMessage = message
            }
        }
    }

    func loadBacking(data: Data, filename: String) {
        // Demo/unsaved scores still get a backing track, stored
        // under a fixed key (no per-song state to restore it from).
        let hash = currentHash ?? "unsaved"
        guard let url = library.storeBacking(data: data,
                                             filename: filename,
                                             forHash: hash),
              backing.load(url: url, fileName: filename) else {
            errorMessage = language.t(.backingFailed)
            return
        }
        toastMessage = language.t(.backingLoaded) + " " + filename
        saveCurrentState()
        if playback.isPlaying {
            syncBackingToPlayback()
        }
    }

    func removeBacking() {
        library.removeBacking(forHash: currentHash ?? "unsaved",
                              fileName: backing.fileName)
        backing.unload()
        saveCurrentState()
    }

    /// Re-cue the backing track to the current playback position.
    func syncBackingToPlayback() {
        guard backing.isLoaded else { return }
        backing.start(
            scoreSeconds: score.seconds(
                atQuarter: playback.currentQuarter),
            speed: speed)
    }

    func load(score newScore: Score, filename: String,
              hash: String? = nil) {
        // An export still rendering the previous score is
        // cancelled; it must not pop a save panel over this one.
        ExportService.invalidateInFlightExports()
        saveCurrentState()
        stateSaveTask?.cancel()
        pendingTrackVolumes.removeAll()
        pendingTrackPans.removeAll()
        // Rebuild the whole audio graph on score change (audit B3).
        playback.resetForNewScore()
        backing.unload()
        plugins.stopInstrumentSchedule()
        plugins.setSong(hash: hash)
        // Release the previous song's decoded-sample working set
        // (keep a 64 MiB warm core; the new song preloads its own).
        samples.trimCaches(toTotalBytes: 64 * 1024 * 1024)
        feedback.resetForNewScore()
        currentHash = hash
        rangeStartMeasure = nil
        rangeEndMeasure = nil
        score = newScore
        fileName = filename
        let firstGuitar = newScore.tracks.firstIndex {
            !$0.isPercussion && $0.noteCount > 0
        }
        selectedTrackIndex = firstGuitar ?? 0
        selection = Selection()
        if let track = selectedTrack,
           let measure = track.measures.first {
            selection.voiceIndex = measure.primaryVoiceIndex
            if let beat = measure.voices[safe: selection.voiceIndex]?.first,
               let note = beat.notes.first {
                selection.string = note.string
                selection.noteIndex = 0
            }
        }
        tones = [:]
        mutedTracks = []
        soloTracks = []
        focusTrack = false
        transpose = 0
        capoSimulation = 0
        loopStartMeasure = 0
        loopEndMeasure = max(0, min(3, newScore.measureCount - 1))
        undoStack = []
        redoStack = []
        updateUndoFlags()
        isDirty = false
        errorMessage = nil
        if let hash {
            library.markOpened(hash: hash)
            if let state = library.state(forHash: hash) {
                applyState(state)
            }
        }
        autoAssignBankInstruments()
        refreshDerived()
        editGeneration += 1
        lastPlayFingerprint = nil
        lastPlayStartQuarter = 0
        // Decode this score's samples and start the audio engine in
        // the background so the first play press is instant.
        playback.warmUp()
        samples.preload(score: score, tones: resolvedTones(),
                        transpose: transpose,
                        capoSimulation: capoSimulation)
    }

    /// Tones for every track (defaults filled in), for preload.
    func resolvedTones() -> [Int: ToneSettings] {
        var result: [Int: ToneSettings] = [:]
        for index in score.tracks.indices {
            result[index] = tone(for: index)
        }
        return result
    }

    func newDemo() {
        load(score: .demo(), filename: "Demo Riff")
    }

    func autoAssignBankInstruments() {
        guard samples.isBankLoaded else { return }
        for (index, track) in score.tracks.enumerated() {
            var tone = tone(for: index)
            if case .gpBank = tone.source { continue }
            if let setId = samples.autoAssignSetId(kind: tone.kind,
                                                   trackName: track.name) {
                tone.source = .gpBank(setId: setId)
                tones[index] = tone
            }
        }
    }

    // MARK: Playback

    /// Logic-style transport toggle (Space and the play button):
    /// playing -> pause and return the playhead to the start point
    /// (`lastPlayStartQuarter`); paused -> play again from that
    /// start point. With `resumeFromPause` (Shift+Space) the pause
    /// instead stays where it is and the next press resumes from
    /// the paused position, instantly when nothing changed since
    /// the pause (queued windows are still scheduled).
    func togglePlay(resumeFromPause: Bool = false) {
        if feedback.isWaiting {
            // Pressing play while wait mode holds the score skips
            // the note being waited on (Space and Shift+Space alike).
            feedback.skipWaiting()
            updateWakeLock()
        } else if playback.isPlaying {
            playback.pause()
            plugins.pauseInstruments()
            backing.pause()
            if !resumeFromPause {
                // Return the playhead to the start point. The
                // queued audio is discarded on the next play()
                // (fresh render from the start point), so the
                // instant-resume fingerprint must not be reused.
                playback.seek(toQuarter: lastPlayStartQuarter)
                lastPlayFingerprint = nil
                if backing.isLoaded {
                    backing.start(scoreSeconds: score.seconds(
                        atQuarter: lastPlayStartQuarter), speed: speed)
                    backing.pause()
                }
            }
            updateWakeLock()
            saveCurrentState()
        } else if resumeFromPause {
            if playback.isPaused,
               lastPlayFingerprint == playFingerprint() {
                // Nothing changed since pause: resume is instant
                // (no re-render).
                playback.resume()
                backing.resume(speed: speed)
                updateWakeLock()
            } else if playback.currentQuarter > 0.001, !loopEnabled {
                play(fromQuarter: playback.currentQuarter)
            } else {
                play(fromQuarter: selectionQuarter)
            }
        } else {
            play(fromQuarter: lastPlayStartQuarter)
        }
    }

    func stopPlayback() {
        feedback.playbackStopped()
        plugins.stopInstrumentSchedule()
        playback.stop()
        backing.stop()
        updateWakeLock()
        saveCurrentState()
    }

    /// Everything that affects the rendered audio. When it matches
    /// the fingerprint at pause time, resume needs no re-render.
    private func playFingerprint() -> String {
        let tonePart = resolvedTones()
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value.kind.rawValue)"
                + ":\($0.value.gain):\($0.value.brightness)"
                + ":\($0.value.drive):\($0.value.reverb)"
                + ":\($0.value.delayMix):\($0.value.source)" }
            .joined(separator: ",")
        return [fileName, "\(editGeneration)", "\(speed)",
                "\(metronome)", "\(mutedTracks.sorted())",
                "\(soloTracks.sorted())", "\(focusTrack)",
                "\(selectedTrackIndex)", "\(transpose)",
                "\(capoSimulation)", "\(loopEnabled)",
                "\(loopStartMeasure)", "\(loopEndMeasure)",
                "\(countIn)", "\(repeatExpand)", "\(fixedTempo)",
                "\(synthMuted)", "\(backing.offsetMs)",
                "\(feedback.isEnabled && feedback.muteMyTrack)",
                "\(plugins.chainFingerprint)",
                tonePart].joined(separator: "|")
    }

    var selectionQuarter: Double {
        let starts = score.measureStartQuarters()
        var quarter = starts[safe: selection.measureIndex] ?? 0
        if let track = selectedTrack,
           let measure = track.measures[safe: selection.measureIndex] {
            let voice = measure.voices[safe: selection.voiceIndex]
                ?? measure.beats
            for index in 0..<min(selection.beatIndex, voice.count) {
                quarter += voice[index].quarterNotes
            }
        }
        return quarter
    }

    /// Render mute set (user/feedback state only; plugin
    /// routing is separate below so focus/solo semantics stay
    /// distinguishable from plugin exclusion).
    private func renderMutedTracks() -> Set<Int> {
        var muted = synthMuted
            ? Set(score.tracks.indices) : mutedTracks
        if feedback.isEnabled, feedback.muteMyTrack {
            muted.insert(selectedTrackIndex)
        }
        return muted
    }

    /// Tracks the user can hear right now (focus wins over
    /// mute, solo wins over mute, mirroring Synth.audibleTracks;
    /// synthMuted and feedback-mute silence their tracks).
    private func userAudibleTrackIndexes() -> Set<Int> {
        if synthMuted { return [] }
        var audible: Set<Int>
        if focusTrack {
            audible = [selectedTrackIndex]
        } else if !soloTracks.isEmpty {
            audible = soloTracks
        } else {
            audible = Set(score.tracks.indices)
                .subtracting(mutedTracks)
        }
        if feedback.isEnabled, feedback.muteMyTrack {
            audible.remove(selectedTrackIndex)
        }
        return audible.intersection(Set(score.tracks.indices))
    }

    /// Plugin-channel tracks excluded from the premix (they
    /// sound through their own channel: AU instrument and/or
    /// stem through track effects).
    private func excludedTrackIndexes() -> Set<Int> {
        plugins.channelTrackIndexes
            .intersection(userAudibleTrackIndexes())
    }

    /// Tracks rendered as stems through their effect chain
    /// (plugin channel without an active AU instrument).
    private func stemTrackIndexes() -> Set<Int> {
        plugins.stemTrackIndexes
            .intersection(userAudibleTrackIndexes())
    }

    /// Plugin units changed (load/remove/replace/reload, or a
    /// compensation-only retime for bypass/latency/PDC). A graph
    /// rebuild snapshot-restores the transport inside
    /// PlaybackController; here the companions that live outside
    /// it — AU-instrument MIDI schedule and backing track — are
    /// re-synced to the same snapshot so nothing restarts from
    /// the top or drifts by the rebuild gap. Selection and
    /// lastPlayStartQuarter are deliberately untouched.
    private func playbackUnitsChanged(
        wiring: PlaybackPluginWiring) {
        let wasPaused = playback.isPaused
        let wasPlaying = !wasPaused && (playback.isPlaying
            || playback.isRendering)
        let quarter = playback.interpolatedQuarter(at: Date())
        let elapsed = playback.performanceElapsed
        let countInRemaining = playback.countInRemainingSeconds
        let rebuilt = playback.setPluginUnits(
            wiring: wiring,
            updatedMutedTracks: renderMutedTracks(),
            updatedExcludedTracks: excludedTrackIndexes(),
            updatedStemTracks: stemTrackIndexes())
        // Compensation-only retime (bypass etc.) never interrupts
        // playback; an idle rebuild has nothing to re-sync. The
        // isPlaying/isPaused re-check covers a snapshot that
        // landed in the final tail and finished instead.
        guard rebuilt, wasPlaying || wasPaused,
              playback.isPlaying || playback.isPaused else { return }
        // The resumed performance already reflects the new units,
        // so a later Shift+Space resume needs no re-render.
        lastPlayFingerprint = playFingerprint()
        restartInstrumentScheduleAfterGraphRebuild(
            quarter: quarter, elapsed: elapsed,
            countInRemaining: countInRemaining)
        if backing.isLoaded {
            startBacking(fromQuarter: quarter,
                         countInSeconds: countInRemaining)
            if wasPaused { backing.pause() }
        }
    }

    /// Rebuilds the AU-instrument note schedule for a performance
    /// already in progress at `quarter` / `elapsed` seconds, so a
    /// newly added instrument joins at the current position (and
    /// a removed one drops out) instead of the schedule built at
    /// play-press time. The scheduler computes
    /// local = performanceElapsed - countInSeconds, so the offset
    /// passed here anchors local time to the snapshot: 0 at the
    /// snapshot quarter non-loop (plus any count-in still to
    /// run), music-seconds-into-the-loop in loop mode (schedule
    /// built from the loop head, so wraps stay on the loop).
    /// Notes already sounding at the snapshot retrigger via the
    /// scheduler's fired-index scan.
    private func restartInstrumentScheduleAfterGraphRebuild(
        quarter: Double, elapsed: Double,
        countInRemaining: Double) {
        var renderScore = score
        if fixedTempo {
            renderScore.tempoMap = [TempoPoint(quarter: 0,
                                               bpm: score.tempo)]
        }
        let startQuarter: Double
        let endQuarter: Double
        let offset: Double
        if loopEnabled {
            let starts = score.measureStartQuarters()
            let loopStart = starts[safe: loopStartMeasure] ?? 0
            let endMeasure = min(loopEndMeasure,
                                 max(0, score.measureCount - 1))
            if let track = score.tracks.first,
               let measure = track.measures[safe: endMeasure],
               let measureStart = starts[safe: endMeasure] {
                endQuarter = measureStart + measure.quarterNotes
            } else {
                endQuarter = score.totalQuarters
            }
            startQuarter = loopStart
            let intoLoop = max(0,
                renderScore.seconds(atQuarter: quarter, speed: speed)
                - renderScore.seconds(atQuarter: loopStart,
                                      speed: speed))
            offset = elapsed - intoLoop
        } else {
            startQuarter = quarter
            endQuarter = score.totalQuarters
            offset = elapsed + countInRemaining
        }
        plugins.startInstrumentSchedule(
            score: renderScore, startQuarter: startQuarter,
            endQuarter: endQuarter, loop: loopEnabled,
            countInSeconds: offset, speed: speed,
            transpose: transpose, capoSimulation: capoSimulation,
            mutedTracks: mutedTracks, soloTracks: soloTracks,
            focusTrack: focusTrack ? selectedTrackIndex : nil,
            elapsed: { [weak self] in
                self?.playback.performanceElapsed ?? 0
            },
            isPlaying: { [weak self] in
                self?.playback.isPlaying ?? false
            })
    }

    /// - Parameter recordStart: false for internal restarts that
    ///   must not move the Logic-style start point (e.g. re-rendering
    ///   at the current position after a speed change mid-play).
    func play(fromQuarter quarter: Double, recordStart: Bool = true) {
        guard canPlayOrExport else { return }
        flushPendingTrackVolumes()
        lastPlayFingerprint = playFingerprint()
        var options = RenderOptions()
        options.speed = speed
        options.metronome = metronome
        options.mutedTracks = renderMutedTracks()
        options.excludedTracks = excludedTrackIndexes()
        options.stemTrackIndexes = stemTrackIndexes()
        options.soloTracks = soloTracks
        options.focusTrack = focusTrack ? selectedTrackIndex : nil
        options.tones = tones
        options.transpose = transpose
        options.capoSimulation = capoSimulation
        options.a4Reference = live.a4Reference
        options.sampleProvider = samples
        options.accompanimentGain = 1.0 // player volume handles the rest

        var renderScore = score
        if fixedTempo {
            renderScore.tempoMap = [TempoPoint(quarter: 0,
                                               bpm: score.tempo)]
        }
        if loopEnabled {
            let starts = score.measureStartQuarters()
            let start = starts[safe: loopStartMeasure] ?? 0
            let endMeasure = min(loopEndMeasure,
                                 max(0, score.measureCount - 1))
            let end: Double
            if let track = score.tracks.first,
               let measure = track.measures[safe: endMeasure],
               let measureStart = starts[safe: endMeasure] {
                end = measureStart + measure.quarterNotes
            } else {
                end = score.totalQuarters
            }
            options.startQuarter = start
            options.endQuarter = end
            options.tailSeconds = 0.25
            // Loop mode: the start point is the loop head, whatever
            // quarter the caller asked for.
            if recordStart { lastPlayStartQuarter = start }
            lastTrainerIteration = -1
            feedback.sessionWillStart(fromQuarter: start,
                                      endQuarter: end, loop: true)
            playback.play(score: renderScore, options: options, loop: true)
            plugins.startInstrumentSchedule(
                score: renderScore, startQuarter: start,
                endQuarter: end, loop: true, countInSeconds: 0,
                speed: speed, transpose: transpose,
                capoSimulation: capoSimulation,
                mutedTracks: mutedTracks, soloTracks: soloTracks,
                focusTrack: focusTrack ? selectedTrackIndex : nil,
                elapsed: { [weak self] in
                    self?.playback.performanceElapsed ?? 0
                },
                isPlaying: { [weak self] in
                    self?.playback.isPlaying ?? false
                })
            startBacking(fromQuarter: start, countInSeconds: 0)
        } else {
            options.startQuarter = min(max(0, quarter),
                                       max(0, score.totalQuarters - 0.01))
            if recordStart {
                lastPlayStartQuarter = options.startQuarter
            }
            options.repeatExpand = repeatExpand
            if countIn {
                let measure = score.tracks.first?
                    .measures[safe: score.measureIndex(atQuarter: quarter)]
                options.countInBeats = measure?.timeSignatureNumerator ?? 4
                options.countInBeatQuarters = 4.0
                    / Double(max(1, measure?.timeSignatureDenominator ?? 4))
            }
            feedback.sessionWillStart(
                fromQuarter: options.startQuarter,
                endQuarter: score.totalQuarters, loop: false)
            playback.play(score: renderScore, options: options, loop: false)
            let countInSeconds = options.countInBeats > 0
                ? Double(options.countInBeats) * options.countInBeatQuarters
                    * 60 / max(20, score.tempo(
                        atQuarter: options.startQuarter)) / max(0.05, speed)
                : 0
            plugins.startInstrumentSchedule(
                score: renderScore,
                startQuarter: options.startQuarter,
                endQuarter: score.totalQuarters, loop: false,
                countInSeconds: countInSeconds,
                speed: speed, transpose: transpose,
                capoSimulation: capoSimulation,
                mutedTracks: mutedTracks, soloTracks: soloTracks,
                focusTrack: focusTrack ? selectedTrackIndex : nil,
                elapsed: { [weak self] in
                    self?.playback.performanceElapsed ?? 0
                },
                isPlaying: { [weak self] in
                    self?.playback.isPlaying ?? false
                })
            startBacking(fromQuarter: options.startQuarter,
                         countInSeconds: countInSeconds)
        }
        updateWakeLock()
    }

    private func startBacking(fromQuarter quarter: Double,
                              countInSeconds: Double) {
        guard backing.isLoaded else { return }
        backing.start(scoreSeconds: score.seconds(atQuarter: quarter),
                      speed: speed, countInSeconds: countInSeconds)
    }

    func playFromSelection() {
        play(fromQuarter: selectionQuarter)
    }

    /// Wait mode holds playback (and the backing track) until the
    /// expected note is played correctly.
    func pauseForFeedbackWait() {
        playback.pause()
        plugins.pauseInstruments()
        backing.pause()
        updateWakeLock()
    }

    func resumeFromFeedbackWait() {
        playback.resume()
        backing.resume(speed: speed)
        updateWakeLock()
    }

    /// Re-render from the current position after a setting change,
    /// debounced so dragging a slider doesn't thrash (web behavior:
    /// restart playback at the current quarter).
    func scheduleRestartIfPlaying() {
        guard playback.isPlaying else { return }
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self,
                  self.playback.isPlaying else { return }
            if self.loopEnabled {
                self.play(fromQuarter: 0, recordStart: false)
            } else {
                self.play(fromQuarter: self.playback.currentQuarter,
                          recordStart: false)
            }
        }
    }

    private func handleLoopIteration(_ iteration: Int) {
        // Keep the recording locked to the loop start on every wrap
        // (the trainer path below re-cues through play() instead).
        if loopEnabled, backing.isLoaded,
           !(trainerEnabled && lastTrainerIteration >= 0
             && iteration > lastTrainerIteration
             && min(trainerTarget / 100, speed + trainerStep / 100)
                 > speed + 1e-6) {
            let starts = score.measureStartQuarters()
            startBacking(fromQuarter: starts[safe: loopStartMeasure] ?? 0,
                         countInSeconds: 0)
        }
        guard trainerEnabled, loopEnabled else { return }
        if lastTrainerIteration >= 0, iteration > lastTrainerIteration {
            let next = min(trainerTarget / 100, speed + trainerStep / 100)
            if next > speed + 1e-6 {
                // Trainer-driven speed is not a user preference.
                applyingSongState = true
                speed = next
                applyingSongState = false
                toastMessage = "\(language.t(.trainerSpeed)) "
                    + "\(Int((next * 100).rounded()))%"
                play(fromQuarter: 0)
                return
            }
        }
        lastTrainerIteration = iteration
    }

    func previewPitch(_ pitch: Int, string: Int, fret: Int) {
        guard let track = selectedTrack else { return }
        let note = Note(string: string, fret: fret, velocity: 100)
        let trackIndex = selectedTrackIndex
        let tone = tone(for: trackIndex)
        let library = samples
        let transposeValue = transpose
        previewGeneration += 1
        let generation = previewGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            let audio = Synth.preview(
                track: track, trackIndex: trackIndex,
                tone: tone, pitch: pitch, note: note,
                sampleProvider: library, transpose: transposeValue)
            await MainActor.run { [weak self] in
                guard let self, self.previewGeneration == generation
                else { return }
                self.playback.preview(audio: audio)
            }
        }
    }

    func previewChordShape(frets: [Int]) {
        guard let track = selectedTrack else { return }
        // Shape frets are highest-string-first for a 6-string; map onto
        // the current track's strings from the low side.
        let stringCount = track.stringCount
        for (index, fret) in frets.enumerated() where fret >= 0 {
            let string = frets.count - index
            guard string >= 1, string <= stringCount,
                  string <= track.tuning.count else { continue }
            let pitch = track.tuning[string - 1] + track.capo + fret
            previewPitch(pitch, string: string, fret: fret)
        }
    }

    // MARK: Selection movement (single keyboard dispatch target)

    /// Seek while paused; the seek target becomes the new Logic
    /// start point, so the next Space plays from here.
    private func seekWhilePaused(toQuarter quarter: Double) {
        playback.seek(toQuarter: quarter)
        lastPlayStartQuarter = quarter
    }

    func moveSelection(beats delta: Int) {
        guard let track = selectedTrack else { return }
        var measureIndex = selection.measureIndex
        var beatIndex = selection.beatIndex + delta
        func beatCount(_ measure: Int) -> Int {
            guard let m = track.measures[safe: measure] else { return 0 }
            return (m.voices[safe: selection.voiceIndex] ?? m.beats).count
        }
        while beatIndex >= beatCount(measureIndex),
              measureIndex < track.measures.count - 1 {
            beatIndex -= beatCount(measureIndex)
            measureIndex += 1
        }
        while beatIndex < 0, measureIndex > 0 {
            measureIndex -= 1
            beatIndex += beatCount(measureIndex)
        }
        selection.measureIndex = max(0, min(track.measures.count - 1,
                                            measureIndex))
        selection.beatIndex = max(0, min(max(0, beatCount(selection.measureIndex) - 1),
                                         beatIndex))
        syncSelectionNote()
        if !playback.isPlaying {
            seekWhilePaused(toQuarter: selectionQuarter)
        }
    }

    func moveSelectionString(_ delta: Int) {
        guard let track = selectedTrack else { return }
        selection.string = max(1, min(track.stringCount,
                                      selection.string + delta))
        syncSelectionNote()
    }

    private func syncSelectionNote() {
        if let beat = selectedBeat {
            selection.noteIndex = beat.notes.firstIndex {
                $0.string == selection.string
            }
        } else {
            selection.noteIndex = nil
        }
    }

    func select(measureIndex: Int, beatIndex: Int, voiceIndex: Int,
                string: Int) {
        selection.measureIndex = measureIndex
        selection.beatIndex = beatIndex
        selection.voiceIndex = voiceIndex
        selection.string = string
        syncSelectionNote()
        if !playback.isPlaying {
            seekWhilePaused(toQuarter: selectionQuarter)
        }
    }

    func jumpToSection(quarter: Double) {
        let measureIndex = score.measureIndex(atQuarter: quarter)
        selection.measureIndex = measureIndex
        selection.beatIndex = 0
        syncSelectionNote()
        if playback.isPlaying {
            playback.seek(toQuarter: quarter)
            play(fromQuarter: quarter)
        } else {
            seekWhilePaused(toQuarter: quarter)
        }
    }

    // MARK: Editing

    private func pushUndo() {
        undoStack.append(score)
        // 30 undo steps: each entry is a full Score value (COW-shared
        // until edited, but a large score still pins megabytes per
        // divergent edit); 100 was an unbounded-feeling memory sink.
        if undoStack.count > 30 { undoStack.removeFirst() }
        redoStack = []
        isDirty = true
        updateUndoFlags()
    }

    /// Every mutation refreshes derived data (audit B13).
    private func mutate(_ change: (inout Score) -> Void) {
        editGeneration += 1
        pushUndo()
        change(&score)
        clampSelection()
        refreshDerived()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        editGeneration += 1
        redoStack.append(score)
        score = previous
        clampSelection()
        refreshDerived()
        updateUndoFlags()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        editGeneration += 1
        undoStack.append(score)
        score = next
        clampSelection()
        refreshDerived()
        updateUndoFlags()
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        undoCount = undoStack.count
        redoCount = redoStack.count
    }

    private func clampSelection() {
        selectedTrackIndex = min(selectedTrackIndex,
                                 max(0, score.tracks.count - 1))
        guard let track = selectedTrack else { return }
        selection.measureIndex = min(selection.measureIndex,
                                     max(0, track.measures.count - 1))
        if let measure = track.measures[safe: selection.measureIndex] {
            selection.voiceIndex = min(selection.voiceIndex,
                                       max(0, measure.voices.count - 1))
            let voice = measure.voices[safe: selection.voiceIndex]
                ?? measure.beats
            selection.beatIndex = min(selection.beatIndex,
                                      max(0, voice.count - 1))
            syncSelectionNote()
        }
        loopStartMeasure = min(loopStartMeasure,
                               max(0, score.measureCount - 1))
        loopEndMeasure = min(loopEndMeasure,
                             max(0, score.measureCount - 1))
    }

    private func mutateSelectedBeat(_ change: @escaping (inout Beat) -> Void) {
        let trackIndex = selectedTrackIndex
        let measureIndex = selection.measureIndex
        let voiceIndex = selection.voiceIndex
        let beatIndex = selection.beatIndex
        guard score.tracks.indices.contains(trackIndex),
              score.tracks[trackIndex].measures.indices.contains(measureIndex),
              score.tracks[trackIndex].measures[measureIndex]
                .voices.indices.contains(voiceIndex),
              score.tracks[trackIndex].measures[measureIndex]
                .voices[voiceIndex].indices.contains(beatIndex)
        else { return }
        mutate { score in
            change(&score.tracks[trackIndex].measures[measureIndex]
                .voices[voiceIndex][beatIndex])
        }
        syncSelectionNote()
    }

    func setSelectedNoteFret(_ fret: Int) {
        guard let noteIndex = selection.noteIndex else {
            // Typing a fret with no note creates one (web behavior).
            addNote(string: selection.string, fret: fret)
            return
        }
        mutateSelectedBeat { beat in
            if beat.notes.indices.contains(noteIndex) {
                beat.notes[noteIndex].fret = max(0, min(36, fret))
            }
        }
    }

    func setSelectedNoteString(_ string: Int) {
        guard let noteIndex = selection.noteIndex,
              let track = selectedTrack else { return }
        let clamped = max(1, min(track.stringCount, string))
        mutateSelectedBeat { beat in
            if beat.notes.indices.contains(noteIndex) {
                beat.notes[noteIndex].string = clamped
            }
        }
        selection.string = clamped
        syncSelectionNote()
    }

    func setSelectedBeatDuration(_ duration: NoteDuration) {
        mutateSelectedBeat { $0.duration = duration }
    }

    func setSelectedBeatDots(_ dots: Int) {
        mutateSelectedBeat { $0.dots = max(0, min(2, dots)) }
    }

    func toggleSelectedBeatRest() {
        mutateSelectedBeat { beat in
            beat.isRest.toggle()
            if beat.isRest { beat.notes = [] }
        }
        selection.noteIndex = nil
    }

    func toggleTechnique(_ technique: Technique) {
        guard let noteIndex = selection.noteIndex else { return }
        mutateSelectedBeat { beat in
            guard beat.notes.indices.contains(noteIndex) else { return }
            if beat.notes[noteIndex].techniques.contains(technique) {
                beat.notes[noteIndex].techniques.remove(technique)
            } else {
                beat.notes[noteIndex].techniques.insert(technique)
                if technique == .bend,
                   beat.notes[noteIndex].bendSemitones == 0 {
                    beat.notes[noteIndex].bendSemitones = 2
                }
            }
        }
    }

    func setBendSemitones(_ semitones: Double) {
        guard let noteIndex = selection.noteIndex else { return }
        mutateSelectedBeat { beat in
            if beat.notes.indices.contains(noteIndex) {
                beat.notes[noteIndex].bendSemitones = semitones
                if semitones > 0 {
                    beat.notes[noteIndex].techniques.insert(.bend)
                }
            }
        }
    }

    func addNote(string: Int, fret: Int) {
        mutateSelectedBeat { beat in
            beat.isRest = false
            beat.notes.removeAll { $0.string == string }
            beat.notes.append(Note(string: string, fret: fret))
            beat.notes.sort { $0.string < $1.string }
        }
        selection.string = string
        syncSelectionNote()
    }

    func deleteSelectedNote() {
        guard let noteIndex = selection.noteIndex else { return }
        mutateSelectedBeat { beat in
            if beat.notes.indices.contains(noteIndex) {
                beat.notes.remove(at: noteIndex)
            }
            if beat.notes.isEmpty { beat.isRest = true }
        }
        selection.noteIndex = nil
    }

    func insertBeatAfterSelection() {
        let trackIndex = selectedTrackIndex
        let measureIndex = selection.measureIndex
        let voiceIndex = selection.voiceIndex
        guard score.tracks.indices.contains(trackIndex),
              score.tracks[trackIndex].measures.indices.contains(measureIndex),
              score.tracks[trackIndex].measures[measureIndex]
                .voices.indices.contains(voiceIndex) else { return }
        let duration = selectedBeat?.duration ?? .quarter
        let insertAt = min(selection.beatIndex + 1,
                           score.tracks[trackIndex].measures[measureIndex]
                               .voices[voiceIndex].count)
        mutate { score in
            score.tracks[trackIndex].measures[measureIndex]
                .voices[voiceIndex]
                .insert(Beat(duration: duration, isRest: true), at: insertAt)
        }
        selection.beatIndex = insertAt
        selection.noteIndex = nil
    }

    func deleteSelectedBeat() {
        let trackIndex = selectedTrackIndex
        let measureIndex = selection.measureIndex
        let voiceIndex = selection.voiceIndex
        guard score.tracks.indices.contains(trackIndex),
              score.tracks[trackIndex].measures.indices.contains(measureIndex),
              score.tracks[trackIndex].measures[measureIndex]
                .voices.indices.contains(voiceIndex),
              score.tracks[trackIndex].measures[measureIndex]
                .voices[voiceIndex].count > 1 else { return }
        let beatIndex = selection.beatIndex
        mutate { score in
            score.tracks[trackIndex].measures[measureIndex]
                .voices[voiceIndex].remove(at: beatIndex)
        }
        selection.beatIndex = max(0, selection.beatIndex - 1)
        selection.noteIndex = nil
    }

    func addMeasureAfterSelection() {
        let insertAt = selection.measureIndex + 1
        let referenceIndex = selection.measureIndex
        mutate { score in
            for index in score.tracks.indices {
                let reference = score.tracks[index]
                    .measures[safe: referenceIndex]
                // Rest beat sized to the time signature (audit B13:
                // a whole rest is wrong in 7/4).
                let numerator = reference?.timeSignatureNumerator ?? 4
                let denominator = reference?.timeSignatureDenominator ?? 4
                let duration: NoteDuration = {
                    switch denominator {
                    case 2: return .half
                    case 8: return .eighth
                    case 16: return .sixteenth
                    default: return .quarter
                    }
                }()
                let beats = (0..<numerator).map { _ in
                    Beat(duration: duration, isRest: true)
                }
                let measure = Measure(numerator: numerator,
                                      denominator: denominator,
                                      voices: [beats],
                                      keySignature: reference?.keySignature ?? 0)
                score.tracks[index].measures.insert(
                    measure,
                    at: min(insertAt, score.tracks[index].measures.count))
            }
        }
        selection.measureIndex = insertAt
        selection.beatIndex = 0
        selection.noteIndex = nil
    }

    func deleteSelectedMeasure() {
        guard score.measureCount > 1 else { return }
        let measureIndex = selection.measureIndex
        mutate { score in
            for index in score.tracks.indices
            where score.tracks[index].measures.indices.contains(measureIndex) {
                score.tracks[index].measures.remove(at: measureIndex)
            }
        }
        selection.measureIndex = max(0, selection.measureIndex - 1)
        selection.beatIndex = 0
        selection.noteIndex = nil
    }

    func setSelectedNoteVelocity(_ velocity: Int) {
        guard let noteIndex = selection.noteIndex else { return }
        mutateSelectedBeat { beat in
            if beat.notes.indices.contains(noteIndex) {
                beat.notes[noteIndex].velocity =
                    max(1, min(127, velocity))
            }
        }
    }

    func transposeSelectedNote(by semitones: Int) {
        guard let noteIndex = selection.noteIndex else { return }
        mutateSelectedBeat { beat in
            if beat.notes.indices.contains(noteIndex) {
                beat.notes[noteIndex].fret = max(
                    0, min(36, beat.notes[noteIndex].fret + semitones))
            }
        }
    }

    /// Tuplet for the selected beat (0/0 clears; 3/2 = triplet…).
    func setSelectedBeatTuplet(notes: Int, inTimeOf: Int) {
        mutateSelectedBeat { beat in
            beat.tupletNotes = notes
            beat.tupletInTimeOf = inTimeOf
        }
    }

    func cycleSelectedBeatTuplet() {
        let cycle = [(0, 0), (3, 2), (5, 4), (6, 4), (7, 4), (9, 8)]
        let current = selectedBeat?.tupletNotes ?? 0
        let index = cycle.firstIndex { $0.0 == current } ?? 0
        let next = cycle[(index + 1) % cycle.count]
        setSelectedBeatTuplet(notes: next.0, inTimeOf: next.1)
    }

    func stepSelectedBeatDuration(by steps: Int) {
        guard let beat = selectedBeat else { return }
        let all = NoteDuration.allCases
        guard let index = all.firstIndex(of: beat.duration) else { return }
        let next = all[max(0, min(all.count - 1, index + steps))]
        setSelectedBeatDuration(next)
    }

    /// Duplicate the selected measure (all tracks) after itself.
    func duplicateSelectedMeasure() {
        let measureIndex = selection.measureIndex
        mutate { score in
            for index in score.tracks.indices
            where score.tracks[index].measures.indices
                .contains(measureIndex) {
                var copy = score.tracks[index].measures[measureIndex]
                copy.id = UUID()
                copy.voices = copy.voices.map { voice in
                    voice.map { beat in
                        var beat = beat
                        beat.id = UUID()
                        beat.notes = beat.notes.map { note in
                            var note = note
                            note.id = UUID()
                            return note
                        }
                        return beat
                    }
                }
                score.tracks[index].measures.insert(
                    copy, at: measureIndex + 1)
            }
        }
        selection.measureIndex = measureIndex + 1
        selection.beatIndex = 0
        selection.noteIndex = nil
        syncSelectionNote()
    }

    /// Quantize: snap note starts in the selected range (or the
    /// current measure) to the grid, rebuilding beat durations
    /// from the gaps (Logic-style, notation-safe).
    func quantizeSelection(grid: NoteDuration) {
        let trackIndex = selectedTrackIndex
        let range = selectedMeasureRange
            ?? selection.measureIndex...selection.measureIndex
        let gridQ = grid.quarterNotes
        mutate { score in
            guard score.tracks.indices.contains(trackIndex) else { return }
            for measureIndex in range
            where score.tracks[trackIndex].measures.indices
                .contains(measureIndex) {
                var measure = score.tracks[trackIndex]
                    .measures[measureIndex]
                let voiceIndex = min(selection.voiceIndex,
                                     max(0, measure.voices.count - 1))
                guard measure.voices.indices.contains(voiceIndex)
                else { continue }
                measure.voices[voiceIndex] = Self.quantizedVoice(
                    measure.voices[voiceIndex],
                    totalQ: measure.quarterNotes, gridQ: gridQ)
                score.tracks[trackIndex].measures[measureIndex] = measure
            }
        }
        selection.beatIndex = 0
        syncSelectionNote()
    }

    static func quantizedVoice(_ voice: [Beat], totalQ: Double,
                               gridQ: Double) -> [Beat] {
        var events: [(pos: Double, notes: [Note])] = []
        var cursor = 0.0
        for beat in voice {
            if !beat.isRest, !beat.notes.isEmpty {
                events.append((cursor, beat.notes))
            }
            cursor += beat.quarterNotes
        }
        var snapped: [Double: [Note]] = [:]
        for event in events {
            let pos = min(max(0, (event.pos / gridQ).rounded() * gridQ),
                          max(0, totalQ - gridQ))
            for note in event.notes
            where !(snapped[pos] ?? []).contains(
                where: { $0.string == note.string }) {
                snapped[pos, default: []].append(note)
            }
        }
        func decompose(_ quarters: Double) -> [(NoteDuration, Int)] {
            var rest = (quarters * 64).rounded() / 64
            var out: [(NoteDuration, Int)] = []
            let table: [(NoteDuration, Int, Double)] = [
                (.whole, 0, 4), (.half, 1, 3), (.half, 0, 2),
                (.quarter, 1, 1.5), (.quarter, 0, 1),
                (.eighth, 1, 0.75), (.eighth, 0, 0.5),
                (.sixteenth, 1, 0.375), (.sixteenth, 0, 0.25),
                (.thirtySecond, 0, 0.125), (.sixtyFourth, 0, 0.0625),
            ]
            for (duration, dots, value) in table {
                while rest >= value - 1e-9 {
                    out.append((duration, dots))
                    rest -= value
                }
            }
            return out
        }
        var out: [Beat] = []
        var current = 0.0
        func fillRest(until: Double) {
            for (duration, dots) in decompose(until - current) {
                let beat = Beat(duration: duration, dots: dots,
                                isRest: true)
                out.append(beat)
                current += beat.quarterNotes
            }
        }
        let positions = snapped.keys.sorted()
        for (index, pos) in positions.enumerated() {
            if pos > current + 1e-9 { fillRest(until: pos) }
            let next = index + 1 < positions.count
                ? positions[index + 1] : totalQ
            let span = max(gridQ, next - pos)
            for (partIndex, part) in decompose(span).enumerated() {
                let beat = Beat(
                    duration: part.0, dots: part.1,
                    isRest: partIndex != 0,
                    notes: partIndex == 0 ? (snapped[pos] ?? []) : [])
                out.append(beat)
                current += beat.quarterNotes
            }
        }
        if current < totalQ - 1e-9 { fillRest(until: totalQ) }
        return out.isEmpty
            ? [Beat(duration: .quarter, isRest: true)] : out
    }

    /// New blank score for step entry: one track with the chosen
    /// instrument/tuning, rest-filled measures in the chosen meter.
    func createBlankScore(title: String, trackName: String,
                          midiProgram: Int, tuning: [Int],
                          numerator: Int, denominator: Int,
                          tempo: Double, bars: Int) {
        let duration: NoteDuration = {
            switch denominator {
            case 2: return .half
            case 8: return .eighth
            case 16: return .sixteenth
            default: return .quarter
            }
        }()
        let measures = (0..<max(1, min(256, bars))).map { _ in
            Measure(numerator: numerator, denominator: denominator,
                    voices: [(0..<max(1, numerator)).map { _ in
                        Beat(duration: duration, isRest: true)
                    }])
        }
        let track = Track(name: trackName, midiProgram: midiProgram,
                          tuning: tuning, measures: measures)
        let blank = Score(title: title.isEmpty ? "Untitled" : title,
                          tempo: max(20, min(400, tempo)),
                          tracks: [track], sourceFormat: "new")
        load(score: blank, filename: blank.title + ".gp")
        isDirty = true // not saved yet
        selection.string = max(1, tuning.count)
        writeFromFretboard = true
    }

    func setTempo(_ tempo: Double) {
        mutate { $0.setTempo(tempo) }
    }

    func setTitle(_ title: String) {
        // Title typing shouldn't flood the undo stack; still one entry
        // per committed change from the text field.
        mutate { $0.title = title }
    }

    /// Drag tick: record only. No @Published mutation, no
    /// restart — see `pendingTrackVolumes`.
    func setTrackVolume(_ volume: Double, trackIndex: Int) {
        guard score.tracks.indices.contains(trackIndex) else { return }
        pendingTrackVolumes[trackIndex] = min(1.2, max(0, volume))
    }

    /// Drag ended: land the value in the score once (one
    /// publish) and, if it changed while playing, one coalesced
    /// restart so the premix re-renders at the new balance.
    func commitTrackVolume(trackIndex: Int) {
        guard let volume = pendingTrackVolumes
            .removeValue(forKey: trackIndex),
              score.tracks.indices.contains(trackIndex),
              abs(score.tracks[trackIndex].volume - volume) > 0.0005
        else { return }
        score.tracks[trackIndex].volume = volume
        isDirty = true
        scheduleRestartIfPlaying()
    }

    /// Land any in-flight drag values without restarting (play
    /// press / state capture render or persist from `score`, so
    /// they must see the dragged value even if a commit was
    /// somehow missed).
    private func flushPendingTrackVolumes() {
        guard !pendingTrackVolumes.isEmpty
            || !pendingTrackPans.isEmpty else { return }
        for (index, volume) in pendingTrackVolumes
        where score.tracks.indices.contains(index) {
            score.tracks[index].volume = volume
        }
        for (index, pan) in pendingTrackPans
        where score.tracks.indices.contains(index) {
            score.tracks[index].pan = pan
        }
        pendingTrackVolumes.removeAll()
        pendingTrackPans.removeAll()
        isDirty = true
    }

    /// Pan drag isolation, same contract as volume: ticks only
    /// update the pending value (no publish/restart/flicker);
    /// commit lands once with one coalesced restart.
    func setTrackPan(_ pan: Double, trackIndex: Int) {
        guard score.tracks.indices.contains(trackIndex) else { return }
        pendingTrackPans[trackIndex] = min(1, max(-1, pan))
    }

    func commitTrackPan(trackIndex: Int) {
        guard let pan = pendingTrackPans.removeValue(forKey: trackIndex),
              score.tracks.indices.contains(trackIndex),
              abs(score.tracks[trackIndex].pan - pan) > 0.0005
        else { return }
        score.tracks[trackIndex].pan = pan
        isDirty = true
        scheduleRestartIfPlaying()
    }

    func toggleMute(trackIndex: Int) {
        if mutedTracks.contains(trackIndex) {
            mutedTracks.remove(trackIndex)
        } else {
            mutedTracks.insert(trackIndex)
        }
        scheduleRestartIfPlaying()
    }

    func toggleSolo(trackIndex: Int) {
        if soloTracks.contains(trackIndex) {
            soloTracks.remove(trackIndex)
        } else {
            soloTracks.insert(trackIndex)
        }
        scheduleRestartIfPlaying()
    }

    // MARK: Range selection, loop-from-selection, navigation

    var selectedMeasureRange: ClosedRange<Int>? {
        guard let start = rangeStartMeasure,
              let end = rangeEndMeasure else { return nil }
        return min(start, end)...max(start, end)
    }

    /// Drag-select on the score: sets the range and loops it.
    func selectMeasureRange(from start: Int, to end: Int,
                            enableLoop: Bool = true) {
        let last = max(0, score.measureCount - 1)
        rangeStartMeasure = min(max(0, start), last)
        rangeEndMeasure = min(max(0, end), last)
        if enableLoop, let range = selectedMeasureRange {
            loopStartMeasure = range.lowerBound
            loopEndMeasure = range.upperBound
            loopEnabled = true
            toastMessage = language.t(.loopSet) + " "
                + "\(range.lowerBound + 1)–\(range.upperBound + 1)"
        }
    }

    func extendRange(byMeasures delta: Int) {
        let anchor = rangeStartMeasure ?? selection.measureIndex
        let current = rangeEndMeasure ?? selection.measureIndex
        let last = max(0, score.measureCount - 1)
        rangeStartMeasure = anchor
        rangeEndMeasure = min(max(0, current + delta), last)
        selection.measureIndex = rangeEndMeasure ?? selection.measureIndex
        selection.beatIndex = 0
        syncSelectionNote()
    }

    /// Home key: back to the loop start, else the current section
    /// start, else measure 1. Restarts playback there if playing.
    func goToSectionStart() {
        let target: Int
        if loopEnabled {
            target = loopStartMeasure
        } else {
            target = sections.last {
                $0.measureIndex <= selection.measureIndex
            }?.measureIndex ?? 0
        }
        jumpToMeasure(target)
    }

    /// Shift+S: skip blank/intro measures to the first measure with
    /// notes on any track (or the first section marker).
    func skipIntro() {
        var target = 0
        for index in 0..<score.measureCount {
            let hasNotes = score.tracks.contains { track in
                track.measures[safe: index]?.voices.contains {
                    $0.contains { !$0.notes.isEmpty }
                } ?? false
            }
            if hasNotes { target = index; break }
        }
        if let section = sections.first, section.measureIndex > 0,
           section.measureIndex < target + 8 {
            target = max(target, section.measureIndex)
        }
        jumpToMeasure(target)
    }

    func jumpToMeasure(_ measureIndex: Int) {
        let clamped = min(max(0, measureIndex),
                          max(0, score.measureCount - 1))
        selection.measureIndex = clamped
        selection.beatIndex = 0
        syncSelectionNote()
        let starts = score.measureStartQuarters()
        let quarter = starts[safe: clamped] ?? 0
        if playback.isPlaying {
            play(fromQuarter: quarter)
        } else {
            seekWhilePaused(toQuarter: quarter)
            if backing.isLoaded {
                backing.start(scoreSeconds: score.seconds(
                    atQuarter: quarter), speed: speed)
                backing.pause()
            }
        }
    }

    /// Left/Right arrow: jump to the first beat of the previous /
    /// next measure. The base measure is the playhead's while
    /// playing (or parked away from the start), else the selection.
    /// Playing: playback continues from the target measure (via
    /// `jumpToMeasure`, like a section jump); paused: seek only,
    /// and the target becomes the Space start point.
    func jumpMeasure(by delta: Int) {
        let base = (playback.isPlaying
                    || playback.currentQuarter > 0.001)
            ? playback.currentMeasure : selection.measureIndex
        jumpToMeasure(base + delta)
    }

    /// Double-click on the score: play from that measure's first
    /// beat (starts playback when paused, jumps when playing).
    /// In loop mode `play` still starts at the loop head, as with
    /// every other jump.
    func playFromMeasure(_ measureIndex: Int) {
        let clamped = min(max(0, measureIndex),
                          max(0, score.measureCount - 1))
        selection.measureIndex = clamped
        selection.beatIndex = 0
        syncSelectionNote()
        play(fromQuarter: measureStarts[safe: clamped] ?? 0)
    }

    func clearLoop() {
        loopEnabled = false
        rangeStartMeasure = nil
        rangeEndMeasure = nil
        scheduleRestartIfPlaying()
    }

    func setLoopStartToSelection() {
        loopStartMeasure = selection.measureIndex
        if loopEndMeasure < loopStartMeasure {
            loopEndMeasure = loopStartMeasure
        }
        loopEnabled = true
        toastMessage = language.t(.loopSet) + " "
            + "\(loopStartMeasure + 1)–\(loopEndMeasure + 1)"
    }

    func setLoopEndToSelection() {
        loopEndMeasure = selection.measureIndex
        if loopStartMeasure > loopEndMeasure {
            loopStartMeasure = loopEndMeasure
        }
        loopEnabled = true
        toastMessage = language.t(.loopSet) + " "
            + "\(loopStartMeasure + 1)–\(loopEndMeasure + 1)"
    }

    // MARK: Keyboard-first editing

    /// Single-letter technique keys: B bend, H hammer-on, S slide,
    /// V vibrato, X dead note, P palm mute. Creates the note first
    /// when the beat is empty on the selected string.
    func applyTechniqueKey(_ key: String) {
        let technique: Technique?
        switch key.lowercased() {
        case "b": technique = .bend
        case "h": technique = .hammerOn
        case "s": technique = .slide
        case "v": technique = .vibrato
        case "x": technique = .deadNote
        case "p": technique = .palmMute
        case "g": technique = .harmonic
        case "l": technique = .letRing
        case "t": technique = .tie
        default: technique = nil
        }
        guard let technique else { return }
        if selection.noteIndex == nil {
            addNote(string: selection.string, fret: 0)
        }
        toggleTechnique(technique)
    }

    /// Fretboard/piano tap in write mode: write the note into the
    /// current beat, preview it, and advance one beat (adding a
    /// measure when writing past the end of the score).
    func writeNoteFromFretboard(string: Int, fret: Int, pitch: Int) {
        addNote(string: string, fret: fret)
        previewPitch(pitch, string: string, fret: fret)
        if let track = selectedTrack,
           selection.measureIndex == track.measures.count - 1,
           let measure = track.measures[safe: selection.measureIndex] {
            let voice = measure.voices[safe: selection.voiceIndex]
                ?? measure.beats
            if selection.beatIndex >= voice.count - 1 {
                addMeasureAfterSelection()
                return
            }
        }
        moveSelection(beats: 1)
    }

    // MARK: Selection clipboard

    var hasClipboard: Bool {
        !clipboardMeasures.isEmpty || clipboardBeat != nil
    }

    func copySelection() {
        guard let track = selectedTrack else { return }
        if let range = selectedMeasureRange {
            clipboardMeasures = range.compactMap {
                track.measures[safe: $0]
            }
            clipboardBeat = nil
        } else if let beat = selectedBeat {
            clipboardBeat = beat
            clipboardMeasures = []
        } else {
            return
        }
        toastMessage = language.t(.selectionCopied)
    }

    func cutSelection() {
        copySelection()
        guard hasClipboard else { return }
        let trackIndex = selectedTrackIndex
        if let range = selectedMeasureRange {
            mutate { score in
                for measureIndex in range
                where score.tracks[trackIndex].measures.indices
                    .contains(measureIndex) {
                    for voiceIndex in score.tracks[trackIndex]
                        .measures[measureIndex].voices.indices {
                        for beatIndex in score.tracks[trackIndex]
                            .measures[measureIndex]
                            .voices[voiceIndex].indices {
                            score.tracks[trackIndex]
                                .measures[measureIndex]
                                .voices[voiceIndex][beatIndex].notes = []
                            score.tracks[trackIndex]
                                .measures[measureIndex]
                                .voices[voiceIndex][beatIndex]
                                .isRest = true
                        }
                    }
                }
            }
        } else {
            deleteSelectedNote()
        }
    }

    func pasteSelection() {
        let trackIndex = selectedTrackIndex
        guard score.tracks.indices.contains(trackIndex) else {
            toastMessage = language.t(.clipboardEmpty)
            return
        }
        if !clipboardMeasures.isEmpty {
            let start = selection.measureIndex
            let pasted = clipboardMeasures
            mutate { score in
                // Grow every track so measure counts stay aligned.
                let needed = start + pasted.count
                for index in score.tracks.indices {
                    while score.tracks[index].measures.count < needed {
                        let reference = score.tracks[index]
                            .measures.last
                        score.tracks[index].measures.append(Measure(
                            numerator: reference?
                                .timeSignatureNumerator ?? 4,
                            denominator: reference?
                                .timeSignatureDenominator ?? 4,
                            voices: [[Beat(duration: .whole,
                                           isRest: true)]],
                            keySignature: reference?.keySignature ?? 0))
                    }
                }
                for (offset, measure) in pasted.enumerated() {
                    var copy = measure
                    copy.id = UUID()
                    score.tracks[trackIndex]
                        .measures[start + offset] = copy
                }
            }
            rangeStartMeasure = start
            rangeEndMeasure = start + pasted.count - 1
            toastMessage = language.t(.selectionPasted)
        } else if let beat = clipboardBeat {
            var copy = beat
            copy.id = UUID()
            let measureIndex = selection.measureIndex
            let voiceIndex = selection.voiceIndex
            let beatIndex = selection.beatIndex
            mutate { score in
                guard score.tracks[trackIndex].measures.indices
                    .contains(measureIndex),
                      score.tracks[trackIndex]
                        .measures[measureIndex].voices.indices
                        .contains(voiceIndex),
                      score.tracks[trackIndex]
                        .measures[measureIndex]
                        .voices[voiceIndex].indices
                        .contains(beatIndex) else { return }
                score.tracks[trackIndex].measures[measureIndex]
                    .voices[voiceIndex][beatIndex] = copy
            }
            syncSelectionNote()
            toastMessage = language.t(.selectionPasted)
        } else {
            toastMessage = language.t(.clipboardEmpty)
        }
    }

    func jumpToFirstIssue() {
        guard let issue = measureIssues.first(where: {
            $0.trackIndex == selectedTrackIndex
        }) ?? measureIssues.first else { return }
        if issue.trackIndex != selectedTrackIndex {
            selectedTrackIndex = issue.trackIndex
        }
        jumpToMeasure(issue.measureIndex)
    }
}
