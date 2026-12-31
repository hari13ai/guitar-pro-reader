import Foundation
import Combine

/// Best result remembered per song (keyed by content hash + track).
struct FeedbackBestScore: Codable, Equatable, Sendable {
    var accuracy: Double
    var points: Int
    var judged: Int
    var maxStreak: Int
    var date: Date
}

/// End-of-practice summary shown in the settlement sheet.
struct FeedbackSettlement: Equatable {
    var songTitle: String
    var trackName: String
    var stats: JudgeStats
    var totalEvents: Int
    var best: FeedbackBestScore?
    var isNewBest: Bool
}

/// Transient HUD flash for the most recent judgement.
struct FeedbackFlash: Equatable {
    enum Kind: Equatable {
        case correct(JudgeTiming)
        case partial
        case wrong(Int)
        case missed
    }
    var kind: Kind
    var date: Date
}

/// Judging tolerance preset (Yousician-style difficulty):
/// pitch tolerance in cents plus the timing window as a fraction
/// of the beat. Standard matches the long-standing defaults
/// (±50 cents, ±40% window), so existing users see no change
/// unless they pick another preset.
enum JudgeTolerance: String, CaseIterable, Sendable {
    case strict, standard, relaxed

    var toleranceCents: Double {
        switch self {
        case .strict: return 35
        case .standard: return 50
        case .relaxed: return 75
        }
    }
    var windowFraction: Double {
        switch self {
        case .strict: return 0.30
        case .standard: return 0.40
        case .relaxed: return 0.45
        }
    }
    var onTimeFraction: Double {
        switch self {
        case .strict: return 0.10
        case .standard: return 0.15
        case .relaxed: return 0.20
        }
    }
}

/// Live detected-pitch readout, published in its own scope.
/// Pitch frames arrive at ~5 ms hops and this readout was
/// republished at ~20 Hz from FeedbackController, whose
/// objectWillChange DocumentStore forwards to the whole view
/// tree (plus a debounced state save per publish) — so a
/// sustained note or silence invalidated every store observer
/// 20x/s although only the detected-note row displays it.
/// Held as a plain (non-@Published) child, its publishes
/// reach only views observing it directly. Confidence is not
/// published at all: no view reads it, and it changes on
/// essentially every frame.
@MainActor
final class DetectedPitchState: ObservableObject {
    @Published private(set) var midi: Int? = nil
    private(set) var confidence: Double = 0

    func update(midi: Int?, confidence: Double) {
        if midi != self.midi { self.midi = midi }
        self.confidence = confidence
    }

    func clearMidi() {
        if midi != nil { midi = nil }
    }
}

/// Yousician-style note feedback: compares the live pitch input
/// against the selected track's expected notes at the playhead,
/// colours the score, optionally waits for the correct note before
/// advancing (wait mode), and keeps score / streak / per-measure
/// results with a per-song best.
///
/// Judging runs in score-quarter space (see NoteJudge), driven by
/// two clocks: pitch frames from LiveAudio (~5 ms hops) and the
/// playback tick (30 Hz, non-publishing). Detection latency is compensated by
/// shifting the playhead back by a user-adjustable amount.
@MainActor
final class FeedbackController: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "feedbackEnabled")
            applyTrackerConfiguration()
            if isEnabled, let store, store.playback.isPlaying {
                startSession(fromQuarter: store.playback.currentQuarter,
                             endQuarter: store.score.totalQuarters,
                             loop: store.loopEnabled)
            }
            if !isEnabled {
                cancelWaiting(resume: true)
                sessionActive = false
                publishStats()
            }
        }
    }
    @Published var waitMode: Bool {
        didSet {
            UserDefaults.standard.set(waitMode, forKey: "feedbackWaitMode")
            if !waitMode {
                cancelWaiting(resume: true)
            }
        }
    }
    /// Mute the selected track's synth while judging, so the player
    /// hears only their own instrument for that part.
    @Published var muteMyTrack: Bool {
        didSet {
            UserDefaults.standard.set(muteMyTrack,
                                      forKey: "feedbackMuteMyTrack")
        }
    }
    /// Detection-latency compensation in milliseconds.
    /// Not @Published: only the two slider bindings read it
    /// (LabeledSlider mirrors the value locally while
    /// dragging), and publishing per drag tick forwarded a
    /// whole-tree invalidation per tick. didSet still
    /// persists immediately; the other panel re-reads the
    /// value when it next appears.
    var latencyCompensationMs: Double {
        didSet {
            UserDefaults.standard.set(latencyCompensationMs,
                                      forKey: "feedbackLatencyMs")
        }
    }
    /// Pitch / timing tolerance preset; applied to the judge
    /// engine immediately and remembered across launches.
    @Published var tolerance: JudgeTolerance {
        didSet {
            UserDefaults.standard.set(tolerance.rawValue,
                                      forKey: "feedbackTolerance")
            applyTolerance()
        }
    }
    /// 0...1; maps to the pitch tracker's RMS gate.
    /// Not @Published, same drag-tick reason as
    /// latencyCompensationMs; didSet still applies the gate
    /// and persists immediately.
    var sensitivity: Double {
        didSet {
            UserDefaults.standard.set(sensitivity,
                                      forKey: "feedbackSensitivity")
            applyTrackerConfiguration()
        }
    }

    @Published private(set) var isWaiting = false
    @Published private(set) var stats = JudgeStats()
    @Published private(set) var totalEvents = 0
    /// Scoped ~20 Hz readout; see DetectedPitchState. Plain
    /// `let`, deliberately not @Published — a @Published child
    /// would forward its objectWillChange into this controller
    /// and back into the whole tree.
    let detected = DetectedPitchState()
    var detectedMidi: Int? { detected.midi }
    var detectedConfidence: Double { detected.confidence }
    @Published private(set) var flash: FeedbackFlash? = nil
    @Published private(set) var best: FeedbackBestScore? = nil
    @Published var showSettlement = false
    @Published private(set) var settlement: FeedbackSettlement? = nil
    /// Bumped whenever verdicts change so the score canvas redraws
    /// even when headline stats happen to stay equal.
    @Published private(set) var verdictVersion = 0
    /// Dirty-row marking (alphaTab's firstChangedMasterBar
    /// model): verdict changes also bump only the measures they
    /// touched, so a score row's Equatable inputs change only
    /// when its own measures' verdicts (or the next-event
    /// highlight entering/leaving it) changed. Session-wide
    /// resets bump the global generation instead, dirtying
    /// every row exactly once.
    private var verdictMeasureVersions: [Int: Int] = [:]
    private var verdictGlobalGeneration = 0
    private var eventMeasures: [String: Set<Int>] = [:]
    private var lastNextMeasure: Int?

    /// Row-scoped verdict version for the score canvas. Only
    /// ever increases for a given range (per-measure counters
    /// and the global generation only grow), so equality means
    /// "nothing in these measures changed".
    func rowVerdictVersion(measures: ClosedRange<Int>) -> Int {
        var version = verdictGlobalGeneration &* 1_000_003
        for measure in measures {
            version &+= verdictMeasureVersions[measure] ?? 0
        }
        return version
    }

    /// Record a verdict change. `measures` nil = session-wide
    /// (start/finish/reset/loop wrap): every row is dirty.
    /// Otherwise only those measures, plus the previous and
    /// new next-event measures (the highlight moves even when
    /// the verdict that moved it was in another row).
    private func markVerdictsDirty(measures: Set<Int>?) {
        verdictVersion += 1
        let nextMeasure = nextEvent?.placements.first?
            .measureIndex
        if var dirty = measures {
            if let lastNextMeasure { dirty.insert(lastNextMeasure) }
            if let nextMeasure { dirty.insert(nextMeasure) }
            for measure in dirty {
                verdictMeasureVersions[measure, default: 0] += 1
            }
        } else {
            verdictGlobalGeneration += 1
        }
        lastNextMeasure = nextMeasure
    }

    /// Last calibration-wizard result, persisted so the panel
    /// can show when/what was calibrated (per device name).
    @Published private(set) var lastCalibration:
        CalibrationRecord?

    struct CalibrationRecord: Codable, Equatable {
        var date: Date
        var latencyMs: Double
        var peakDbFS: Double?
        var deviceName: String
    }

    /// Apply the wizard's latency result to the judge
    /// compensation (the manual slider stays as the override)
    /// and remember the calibration.
    func applyCalibration(latencyMs: Double,
                          peakDbFS: Double?,
                          deviceName: String) {
        let clamped = min(120, max(0, latencyMs))
        latencyCompensationMs = clamped
        let record = CalibrationRecord(
            date: Date(), latencyMs: clamped,
            peakDbFS: peakDbFS, deviceName: deviceName)
        lastCalibration = record
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(
                data, forKey: "feedbackCalibration")
        }
    }

    private weak var store: DocumentStore?
    private weak var live: LiveAudioController?
    private let engine = JudgeEngine()
    private var cancellables: Set<AnyCancellable> = []
    private var sessionActive = false
    private var sessionTrackIndex = -1
    private var sessionTranspose = 0
    private var sessionCapoSimulation = 0
    private var sessionStartQuarter = 0.0
    private var sessionEndQuarter = 0.0
    private var sessionIsLoop = false
    private var waitingEventID: String?
    private var lastQuarter = 0.0
    private var lastDetectedPublish = Date.distantPast
    private var placementIndex: [BeatPlacement: String] = [:]
    private var bestScores: [String: FeedbackBestScore] = [:]

    init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: "feedbackEnabled")
        waitMode = defaults.bool(forKey: "feedbackWaitMode")
        muteMyTrack = defaults.object(forKey: "feedbackMuteMyTrack")
            == nil ? true : defaults.bool(forKey: "feedbackMuteMyTrack")
        latencyCompensationMs = defaults.object(
            forKey: "feedbackLatencyMs") == nil
            ? 35 : defaults.double(forKey: "feedbackLatencyMs")
        sensitivity = defaults.object(forKey: "feedbackSensitivity")
            == nil ? 0.5 : defaults.double(forKey: "feedbackSensitivity")
        tolerance = JudgeTolerance(
            rawValue: defaults.string(forKey: "feedbackTolerance")
                ?? "") ?? .standard
        applyTolerance()
        if let data = defaults.data(forKey: "feedbackBestScores"),
           let decoded = try? JSONDecoder().decode(
               [String: FeedbackBestScore].self, from: data) {
            bestScores = decoded
        }
        if let data = defaults.data(forKey: "feedbackCalibration"),
           let decoded = try? JSONDecoder().decode(
               CalibrationRecord.self, from: data) {
            lastCalibration = decoded
        }
    }

    private func applyTolerance() {
        engine.config.toleranceSemitones = tolerance.toleranceCents / 100
        engine.config.windowFraction = tolerance.windowFraction
        engine.config.onTimeFraction = tolerance.onTimeFraction
    }

    func bind(store: DocumentStore, live: LiveAudioController) {
        self.store = store
        self.live = live
        live.onPitchFrame = { [weak self] frame in
            self?.handlePitchFrame(frame)
        }
        // Playhead ticks arrive via PlaybackController.onPlayheadTick
        // (wired in DocumentStore) at the internal 30 Hz rate without
        // publishing, so judging keeps its timing granularity while
        // SwiftUI only sees the coarse ~15 Hz position.
        applyTrackerConfiguration()
        refreshBest()
    }

    var isJudging: Bool { isEnabled && sessionActive }

    /// Selected track cannot be judged (percussion / no notes).
    var selectedTrackJudgeable: Bool {
        guard let store, let track = store.selectedTrack else {
            return false
        }
        return !track.isPercussion && track.noteCount > 0
    }

    // MARK: Session lifecycle (called by DocumentStore)

    /// Playback is starting (fresh play, loop, or re-render restart).
    func sessionWillStart(fromQuarter start: Double,
                          endQuarter end: Double, loop: Bool) {
        guard isEnabled else { return }
        startSession(fromQuarter: start, endQuarter: end, loop: loop)
    }

    func playbackFinished() {
        // Punch gate closes when the transport stops, whether
        // judging is on or not.
        live?.updateTakeTransport(
            quarter: store?.playback.currentQuarter ?? 0,
            isPlaying: false)
        guard sessionActive else { return }
        engine.finalizeAll(upToQuarter: sessionEndQuarter)
        finishSession()
    }

    func playbackStopped() {
        live?.updateTakeTransport(
            quarter: store?.playback.currentQuarter ?? 0,
            isPlaying: false)
        guard sessionActive else { return }
        cancelWaiting(resume: false)
        engine.finalizeAll(
            upToQuarter: store?.playback.currentQuarter ?? 0)
        finishSession()
    }

    func resetForNewScore() {
        cancelWaiting(resume: false)
        sessionActive = false
        engine.reset(events: [])
        placementIndex = [:]
        if stats != JudgeStats() { stats = JudgeStats() }
        if totalEvents != 0 { totalEvents = 0 }
        if flash != nil { flash = nil }
        detected.clearMidi()
        refreshBest()
        eventMeasures = [:]
        markVerdictsDirty(measures: nil)
    }

    private func startSession(fromQuarter start: Double,
                              endQuarter end: Double, loop: Bool) {
        guard let store else { return }
        cancelWaiting(resume: false)
        sessionTrackIndex = store.selectedTrackIndex
        sessionTranspose = store.transpose
        sessionCapoSimulation = store.capoSimulation
        sessionStartQuarter = start
        sessionEndQuarter = max(end, start)
        sessionIsLoop = loop
        lastQuarter = start
        let track = store.selectedTrack
        let pitchOffset = store.transpose
            + ((track?.fretted ?? false)
               ? store.capoSimulation : 0)
        // Only the practiced range is judged: events before the
        // start point must not finalize as missed when feedback is
        // enabled mid-song, and loop sessions ignore the rest.
        // The tolerance preset must reach the extractor: its
        // windowFraction sizes the judging windows. (It used to
        // be set on the engine only, so strict/relaxed changed
        // pitch tolerance but never the timing window.)
        let events = ExpectedEventExtractor.events(
            score: store.score, trackIndex: store.selectedTrackIndex,
            pitchOffset: pitchOffset,
            config: engine.config).filter {
                $0.quarter >= start - 0.5
                    && $0.quarter <= sessionEndQuarter + 0.5
            }
        engine.reset(events: events)
        placementIndex = [:]
        eventMeasures = [:]
        for event in events {
            for placement in event.placements {
                placementIndex[placement] = event.id
            }
            // Tied events can span a barline: dirty every
            // measure they touch.
            eventMeasures[event.id] = Set(
                event.placements.map(\.measureIndex))
        }
        if totalEvents != events.count {
            totalEvents = events.count
        }
        sessionActive = !events.isEmpty
        refreshBest()
        if flash != nil { flash = nil }
        publishStats()
        markVerdictsDirty(measures: nil)
        updateExpectedHint(atQuarter: start)
    }

    private func finishSession() {
        sessionActive = false
        cancelWaiting(resume: false)
        publishStats()
        markVerdictsDirty(measures: nil)
        let finalStats = engine.stats
        guard finalStats.judged >= 4, let store else { return }
        var isNewBest = false
        if finalStats.judged >= 8 {
            let key = bestKey()
            let candidate = FeedbackBestScore(
                accuracy: finalStats.accuracy,
                points: finalStats.points,
                judged: finalStats.judged,
                maxStreak: finalStats.maxStreak, date: Date())
            if let existing = bestScores[key] {
                if candidate.accuracy > existing.accuracy + 1e-9 {
                    bestScores[key] = candidate
                    isNewBest = true
                }
            } else {
                bestScores[key] = candidate
                isNewBest = true
            }
            if isNewBest {
                saveBestScores()
                best = candidate
            }
        }
        settlement = FeedbackSettlement(
            songTitle: store.score.title.isEmpty
                ? store.fileName : store.score.title,
            trackName: store.selectedTrack?.name ?? "",
            stats: finalStats, totalEvents: totalEvents,
            best: bestScores[bestKey()], isNewBest: isNewBest)
        showSettlement = true
    }

    /// Clear verdicts and score without stopping playback.
    func resetSession() {
        guard let store else { return }
        startSession(fromQuarter: store.playback.currentQuarter,
                     endQuarter: sessionEndQuarter, loop: sessionIsLoop)
    }

    // MARK: Best-score persistence

    private func bestKey() -> String {
        guard let store else { return "unknown" }
        let identity = store.currentHash
            ?? "\(store.score.title)|\(store.score.artist)"
        return "\(identity)|t\(store.selectedTrackIndex)"
    }

    func refreshBest() {
        // Called on panel appear and session start; publishing
        // an unchanged best still invalidates the whole tree.
        let newBest = bestScores[bestKey()]
        if newBest != best { best = newBest }
    }

    private func saveBestScores() {
        if let data = try? JSONEncoder().encode(bestScores) {
            UserDefaults.standard.set(data, forKey: "feedbackBestScores")
        }
    }

    // MARK: Playhead handling (30 Hz)

    func handlePlayhead(_ quarter: Double) {
        // Take punch-in/out follows the transport even when
        // judging is disabled.
        live?.updateTakeTransport(
            quarter: quarter,
            isPlaying: store?.playback.isPlaying ?? false)
        guard isEnabled, sessionActive, let store else {
            lastQuarter = quarter
            return
        }
        // Track / transpose / capo changed mid-session: the expected
        // pitches changed, so restart judging from here.
        if store.selectedTrackIndex != sessionTrackIndex
            || store.transpose != sessionTranspose
            || store.capoSimulation != sessionCapoSimulation {
            startSession(fromQuarter: quarter,
                         endQuarter: sessionEndQuarter,
                         loop: sessionIsLoop)
            lastQuarter = quarter
            return
        }
        // Loop wrap or repeat jump: judge the next pass fresh.
        if store.playback.isPlaying, quarter < lastQuarter - 1 {
            engine.resetRange(from: quarter, to: sessionEndQuarter)
            publishStats()
            markVerdictsDirty(measures: nil)
        }
        lastQuarter = quarter
        guard store.playback.isPlaying, !store.playback.isInCountIn
        else { return }

        // Wait mode blocks before the window can expire.
        if waitMode, !isWaiting,
           let blocking = engine.blockingEvent(atQuarter: quarter),
           blocking.quarter >= sessionStartQuarter - 0.01 {
            waitingEventID = blocking.id
            isWaiting = true
            store.pauseForFeedbackWait()
            updateExpectedHint(atQuarter: quarter)
            markVerdictsDirty(
                measures: eventMeasures[blocking.id] ?? [])
            return
        }
        let changed = engine.advance(
            toQuarter: quarter,
            protecting: isWaiting ? waitingEventID : nil)
        if !changed.isEmpty {
            for eventID in changed {
                if case .missed = engine.verdict(for: eventID) {
                    flash = FeedbackFlash(kind: .missed, date: Date())
                }
            }
            publishStats()
            markVerdictsDirty(measures: Set(
                changed.flatMap { eventMeasures[$0] ?? [] }))
        }
        updateExpectedHint(atQuarter: quarter)
    }

    // MARK: Pitch-frame handling (~5 ms hops)

    private func handlePitchFrame(_ frame: PitchFrame) {
        // Detected-note readout, throttled to ~20 Hz and only
        // while feedback is on. Publishes in the scoped
        // `detected` object: only its observers redraw, and
        // only when the note actually changes.
        let now = Date()
        if isEnabled,
           now.timeIntervalSince(lastDetectedPublish) > 0.05 {
            lastDetectedPublish = now
            detected.update(
                midi: frame.primary.map { Int($0.midi.rounded()) },
                confidence: frame.primary?.confidence ?? 0)
        }
        guard isEnabled, sessionActive, let store,
              store.playback.isPlaying || isWaiting,
              !store.playback.isInCountIn else { return }

        // Compensate detection latency: the note was played a little
        // before the frame that recognized it. Use the interpolated
        // (audio-clock) position, not the coarse 15 Hz publish, so
        // early/late verdicts keep sub-10 ms timing resolution.
        let quarter = store.playback.interpolatedQuarter(at: Date())
        let bpm = store.score.tempo(atQuarter: quarter)
        let latencyQuarters = latencyCompensationMs / 1000
            * bpm / 60 * store.speed
        let judgedQuarter = isWaiting ? quarter
            : quarter - latencyQuarters

        let result = engine.ingest(
            primary: frame.primary, chordPitches: frame.chordPitches,
            isOnset: frame.isOnset, atQuarter: judgedQuarter,
            waitingEventID: isWaiting ? waitingEventID : nil)
        switch result {
        case .none:
            break
        case .matched(let eventID):
            // Per-string colouring while a chord accumulates.
            markVerdictsDirty(
                measures: eventMeasures[eventID] ?? [])
        case .completed(let eventID):
            if case .correct(let timing, _, let partial)
                = engine.verdict(for: eventID) {
                flash = FeedbackFlash(
                    kind: partial ? .partial : .correct(timing),
                    date: Date())
            }
            publishStats()
            markVerdictsDirty(
                measures: eventMeasures[eventID] ?? [])
            if isWaiting, eventID == waitingEventID {
                cancelWaiting(resume: true)
            }
            updateExpectedHint(atQuarter: quarter)
        case .wrongPitch(let midi, let eventID):
            flash = FeedbackFlash(kind: .wrong(midi), date: Date())
            markVerdictsDirty(
                measures: eventMeasures[eventID] ?? [])
        }
    }

    // MARK: Wait mode

    /// Skip the note being waited on (counts as missed) and continue.
    func skipWaiting() {
        guard isWaiting, let waitingEventID else { return }
        engine.skip(eventID: waitingEventID)
        flash = FeedbackFlash(kind: .missed, date: Date())
        publishStats()
        markVerdictsDirty(
            measures: eventMeasures[waitingEventID] ?? [])
        cancelWaiting(resume: true)
    }

    private func cancelWaiting(resume: Bool) {
        guard isWaiting else { return }
        isWaiting = false
        waitingEventID = nil
        if resume {
            store?.resumeFromFeedbackWait()
        }
    }

    // MARK: Views' queries

    func verdict(measureIndex: Int, voiceIndex: Int, beatIndex: Int)
        -> JudgeVerdict? {
        guard isEnabled, sessionActive || stats.judged > 0 else {
            return nil
        }
        let placement = BeatPlacement(measureIndex: measureIndex,
                                      voiceIndex: voiceIndex,
                                      beatIndex: beatIndex)
        guard let eventID = placementIndex[placement] else { return nil }
        return engine.verdict(for: eventID)
    }

    /// Strings already matched in a pending event (live colouring).
    func matchedStrings(measureIndex: Int, voiceIndex: Int,
                        beatIndex: Int) -> Set<Int> {
        let placement = BeatPlacement(measureIndex: measureIndex,
                                      voiceIndex: voiceIndex,
                                      beatIndex: beatIndex)
        guard let eventID = placementIndex[placement] else { return [] }
        return engine.matchedStrings(for: eventID)
    }

    /// Placements of the event the player should hit next (score
    /// highlight + fretboard ring).
    var nextEvent: ExpectedEvent? {
        guard isEnabled, let store else { return nil }
        if isWaiting, let waitingEventID {
            return engine.events.first { $0.id == waitingEventID }
        }
        guard sessionActive else { return nil }
        return engine.currentOrNextEvent(
            atQuarter: store.playback.currentQuarter)
    }

    var expectedNotes: [ExpectedNote] {
        nextEvent?.notes ?? []
    }

    func isNextEvent(measureIndex: Int, voiceIndex: Int,
                     beatIndex: Int) -> Bool {
        guard let nextEvent else { return false }
        return nextEvent.placements.contains(BeatPlacement(
            measureIndex: measureIndex, voiceIndex: voiceIndex,
            beatIndex: beatIndex))
    }

    // MARK: Internals

    private func publishStats() {
        // Guarded: callers publish on session start/finish and
        // loop wraps where stats often did not change, and
        // every publish forwards a whole-tree invalidation.
        let newStats = engine.stats
        if newStats != stats { stats = newStats }
    }

    private func applyTrackerConfiguration() {
        guard let live else { return }
        live.pitchTracker.wantsChordAnalysis = isEnabled
        // Sensitivity 0...1 -> RMS gate 0.02...0.0015 (log scale).
        live.pitchTracker.rmsGate = 0.02 * pow(0.075, sensitivity)
    }

    /// Tell the tracker which pitches to expect, so low notes get
    /// the slow YIN window every hop with a narrowed lag range.
    private func updateExpectedHint(atQuarter quarter: Double) {
        guard let live else { return }
        guard isEnabled, sessionActive,
              let event = engine.currentOrNextEvent(atQuarter: quarter)
        else {
            live.pitchTracker.expectedMidiRange = nil
            return
        }
        let pitches = event.notes.map(\.pitch)
        if let low = pitches.min(), let high = pitches.max() {
            live.pitchTracker.expectedMidiRange = low...high
        }
    }
}
