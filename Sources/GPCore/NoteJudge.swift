import Foundation

// MARK: - Note judging (expected notes vs detected pitches)
//
// Pure logic, no audio/UI: the app layer feeds the playhead position
// (score quarters) and pitch frames; the engine finalizes a verdict
// per expected event: correct (early / on time / late), partial
// chord, wrong pitch, or missed. Timing windows are in score
// quarters so tempo, speed multiplier and loops need no special
// cases: the window half-width is 40% of the beat duration (capped),
// pitch tolerance is ±50 cents.
//
// Matching rules that matter in practice:
// - Chord tones accumulate across frames inside the window (a strum
//   arpeggiates over 50-100 ms and no single frame sees every string).
// - A pitch only counts when it is newly attacked: an onset, or the
//   pitch was not present in the previous frame. A sustained note
//   therefore cannot satisfy a repeated note of the same pitch, while
//   hammer-ons (pitch change without a strong onset) still count.
// - An exact octave (±12) counts as a match: YIN octave errors are
//   far more common than playing the right pitch class an octave off
//   in position. Documented limitation.
// - A wrong onset inside the window is flashed immediately but only
//   finalized at window close, so recovering and playing the right
//   note inside the same beat still earns the hit.

public struct ExpectedNote: Equatable, Sendable {
    public var string: Int
    public var fret: Int
    /// Sounding MIDI pitch (tuning + capo + fret + transpose/capo-sim).
    public var pitch: Int
    /// Also-accepted pitches (bend target, harmonic octave).
    public var alternatePitches: [Int]
    public init(string: Int, fret: Int, pitch: Int,
                alternatePitches: [Int] = []) {
        self.string = string
        self.fret = fret
        self.pitch = pitch
        self.alternatePitches = alternatePitches
    }
}

public struct BeatPlacement: Equatable, Hashable, Sendable {
    public var measureIndex: Int
    public var voiceIndex: Int
    public var beatIndex: Int
    public init(measureIndex: Int, voiceIndex: Int, beatIndex: Int) {
        self.measureIndex = measureIndex
        self.voiceIndex = voiceIndex
        self.beatIndex = beatIndex
    }
}

public struct ExpectedEvent: Equatable, Sendable, Identifiable {
    public var id: String
    public var quarter: Double
    public var durationQuarters: Double
    public var measureIndex: Int
    public var notes: [ExpectedNote]
    /// Score positions that display this event (merged voices).
    public var placements: [BeatPlacement]
    /// Judging window half-width in quarters.
    public var windowHalfQuarters: Double

    public var windowStart: Double { quarter - windowHalfQuarters }
    public var windowEnd: Double { quarter + windowHalfQuarters }
    public var expectedPitches: Set<Int> { Set(notes.map(\.pitch)) }
}

public enum JudgeTiming: Equatable, Sendable {
    case early, onTime, late
}

public enum JudgeVerdict: Equatable, Sendable {
    case pending
    case correct(timing: JudgeTiming, matchedStrings: Set<Int>,
                 partial: Bool)
    case wrong(detectedMidi: Int)
    case missed

    public var isJudged: Bool { self != .pending }
    public var isCorrect: Bool {
        if case .correct = self { return true }
        return false
    }
    public var points: Int {
        switch self {
        case .pending, .wrong, .missed:
            return 0
        case .correct(let timing, _, let partial):
            if partial { return 50 }
            return timing == .onTime ? 100 : 85
        }
    }
}

public struct JudgeConfig: Sendable {
    /// ±50 cents.
    public var toleranceSemitones = 0.5
    /// Window half-width as a fraction of the beat duration.
    public var windowFraction = 0.4
    /// |offset| within this fraction of the beat counts as on time.
    public var onTimeFraction = 0.15
    /// Fraction of chord tones needed for partial credit.
    public var partialThreshold = 0.5
    public var minPrimaryConfidence = 0.6
    public var minChordConfidence = 0.22
    public init() {}

    public static var strict: JudgeConfig {
        var config = JudgeConfig()
        config.toleranceSemitones = 0.35
        config.windowFraction = 0.30
        config.onTimeFraction = 0.10
        return config
    }
    public static var relaxed: JudgeConfig {
        var config = JudgeConfig()
        config.toleranceSemitones = 0.75
        config.windowFraction = 0.45
        config.onTimeFraction = 0.20
        return config
    }
}

public struct JudgeStats: Equatable, Sendable {
    public var judged = 0
    public var correct = 0
    public var partial = 0
    public var wrong = 0
    public var missed = 0
    public var points = 0
    public var currentStreak = 0
    public var maxStreak = 0
    /// Average points (0...100) per measure with judged events.
    public var measureScores: [Int: Double] = [:]

    public var accuracy: Double {
        judged > 0
            ? (Double(correct) + 0.5 * Double(partial)) / Double(judged)
            : 0
    }
    public init() {}
}

public enum JudgeIngestResult: Equatable, Sendable {
    case none
    /// A pitch matched (chord may still be incomplete).
    case matched(eventID: String)
    /// Event completed and finalized correct.
    case completed(eventID: String)
    /// Confident wrong pitch attacked inside a window.
    case wrongPitch(midi: Int, eventID: String)
}

/// Extracts judgeable events from one track. `pitchOffset` is the
/// sounding offset the renderer applies (transpose + capo simulation
/// for fretted tracks); percussion tracks yield no events.
public enum ExpectedEventExtractor: Sendable {
    public static func events(score: Score, trackIndex: Int,
                              pitchOffset: Int,
                              config: JudgeConfig = JudgeConfig())
        -> [ExpectedEvent] {
        guard score.tracks.indices.contains(trackIndex) else { return [] }
        let track = score.tracks[trackIndex]
        guard !track.isPercussion else { return [] }
        let starts = score.measureStartQuarters()
        // Group beats across voices by quarter position.
        var grouped: [Int: (quarter: Double, duration: Double,
                            measure: Int, notes: [ExpectedNote],
                            placements: [BeatPlacement])] = [:]
        var order: [Int] = []
        for (measureIndex, measure) in track.measures.enumerated() {
            for (voiceIndex, voice) in measure.voices.enumerated() {
                var cursor = starts[safe: measureIndex] ?? 0
                for (beatIndex, beat) in voice.enumerated() {
                    let duration = beat.quarterNotes
                    defer { cursor += duration }
                    guard !beat.isRest, !beat.notes.isEmpty else { continue }
                    var notes: [ExpectedNote] = []
                    for note in beat.notes {
                        // Tie destinations sustain, dead notes have no
                        // pitch: neither is a fresh attack to judge.
                        if note.techniques.contains(.tie)
                            || note.techniques.contains(.deadNote) {
                            continue
                        }
                        // Expected pitch is the sounding pitch:
                        // a 7th-fret harmonic is judged at +19,
                        // not at the written pitch with a +12
                        // alternate that matched neither.
                        guard let base = track.soundingPitch(
                            for: note) else {
                            continue
                        }
                        var alternates: [Int] = []
                        if note.techniques.contains(.bend),
                           note.bendSemitones >= 0.5 {
                            alternates.append(
                                base + pitchOffset
                                    + Int(note.bendSemitones.rounded()))
                        }
                        notes.append(ExpectedNote(
                            string: note.string, fret: note.fret,
                            pitch: base + pitchOffset,
                            alternatePitches: alternates))
                    }
                    guard !notes.isEmpty else { continue }
                    let key = Int((cursor * 10000).rounded())
                    if var existing = grouped[key] {
                        existing.notes.append(contentsOf: notes)
                        existing.placements.append(BeatPlacement(
                            measureIndex: measureIndex,
                            voiceIndex: voiceIndex, beatIndex: beatIndex))
                        existing.duration = min(existing.duration, duration)
                        grouped[key] = existing
                    } else {
                        grouped[key] = (
                            quarter: cursor, duration: duration,
                            measure: measureIndex, notes: notes,
                            placements: [BeatPlacement(
                                measureIndex: measureIndex,
                                voiceIndex: voiceIndex,
                                beatIndex: beatIndex)])
                        order.append(key)
                    }
                }
            }
        }
        let sorted = order.sorted().compactMap { grouped[$0] }
        var events: [ExpectedEvent] = []
        for (index, group) in sorted.enumerated() {
            var half = config.windowFraction
                * min(group.duration, 1.0)
            half = min(0.45, max(0.12, half))
            // Never let neighbouring windows overlap.
            if index > 0 {
                half = min(half, 0.45 * (group.quarter
                                         - sorted[index - 1].quarter))
            }
            if index + 1 < sorted.count {
                half = min(half, 0.45 * (sorted[index + 1].quarter
                                         - group.quarter))
            }
            half = max(0.08, half)
            let first = group.placements.first
            let id = "m\(first?.measureIndex ?? group.measure)"
                + "v\(first?.voiceIndex ?? 0)b\(first?.beatIndex ?? 0)"
            events.append(ExpectedEvent(
                id: id, quarter: group.quarter,
                durationQuarters: group.duration,
                measureIndex: group.measure, notes: group.notes,
                placements: group.placements, windowHalfQuarters: half))
        }
        return events
    }
}

/// Stateful judging engine. Used from the main actor only.
public final class JudgeEngine {
    public private(set) var events: [ExpectedEvent] = []
    public private(set) var verdicts: [String: JudgeVerdict] = [:]
    private var matchedPitches: [String: Set<Int>] = [:]
    private var matchedStrings: [String: Set<Int>] = [:]
    private var wrongPitches: [String: Int] = [:]
    private var firstMatchOffset: [String: Double] = [:]
    /// Detected pitch sets of the last few frames. A pitch counts as
    /// freshly attacked only if it was absent from all of them (or
    /// an onset fired), so brief detection dropouts in a sustained
    /// note cannot re-trigger the next event.
    private var detectedHistory: [Set<Int>] = []
    public var config = JudgeConfig()

    public init() {}

    public func reset(events newEvents: [ExpectedEvent]) {
        events = newEvents
        verdicts = [:]
        matchedPitches = [:]
        matchedStrings = [:]
        wrongPitches = [:]
        firstMatchOffset = [:]
        detectedHistory = []
    }

    /// Loop wrap / repeat jump: clear verdicts inside a quarter range
    /// so the next pass is judged fresh.
    public func resetRange(from start: Double, to end: Double) {
        for event in events
        where event.quarter >= start - 1e-9 && event.quarter <= end + 1e-9 {
            verdicts[event.id] = nil
            matchedPitches[event.id] = nil
            matchedStrings[event.id] = nil
            wrongPitches[event.id] = nil
            firstMatchOffset[event.id] = nil
        }
        detectedHistory = []
    }

    public func verdict(for eventID: String) -> JudgeVerdict {
        verdicts[eventID] ?? .pending
    }

    /// Strings already matched inside a still-pending event, for
    /// live per-string colouring while a chord accumulates.
    public func matchedStrings(for eventID: String) -> Set<Int> {
        matchedStrings[eventID] ?? []
    }

    /// Earliest pending event whose window contains `quarter`, or the
    /// next pending event after it.
    public func currentOrNextEvent(atQuarter quarter: Double)
        -> ExpectedEvent? {
        for event in events where verdict(for: event.id) == .pending {
            if quarter <= event.windowEnd {
                return event
            }
        }
        return nil
    }

    /// Earliest pending event at or before the playhead (wait mode
    /// blocks on this one).
    public func blockingEvent(atQuarter quarter: Double)
        -> ExpectedEvent? {
        for event in events where verdict(for: event.id) == .pending {
            if event.quarter <= quarter + 0.005 {
                return event
            }
            return nil
        }
        return nil
    }

    /// Finalize every pending event whose window has fully passed.
    /// Returns the ids whose verdict changed.
    @discardableResult
    public func advance(toQuarter quarter: Double,
                        protecting protectedEventID: String? = nil)
        -> [String] {
        var changed: [String] = []
        for event in events
        where verdict(for: event.id) == .pending
            && event.id != protectedEventID
            && event.windowEnd < quarter {
            finalize(event, timingOffset: firstMatchOffset[event.id])
            changed.append(event.id)
        }
        return changed
    }

    /// Session end: finalize pending events up to a quarter (partial /
    /// wrong / missed), leave later events unjudged.
    @discardableResult
    public func finalizeAll(upToQuarter quarter: Double) -> [String] {
        var changed: [String] = []
        for event in events
        where verdict(for: event.id) == .pending
            && event.quarter <= quarter + 1e-9 {
            finalize(event, timingOffset: firstMatchOffset[event.id])
            changed.append(event.id)
        }
        return changed
    }

    /// Wait-mode skip: mark the event missed so playback can continue.
    public func skip(eventID: String) {
        guard verdict(for: eventID) == .pending else { return }
        verdicts[eventID] = .missed
    }

    private func finalize(_ event: ExpectedEvent,
                          timingOffset: Double?) {
        let expected = event.expectedPitches
        let matched = matchedPitches[event.id] ?? []
        let fraction = expected.isEmpty
            ? 0 : Double(matched.count) / Double(expected.count)
        if fraction >= 1 {
            verdicts[event.id] = .correct(
                timing: timing(for: event, offset: timingOffset ?? 0),
                matchedStrings: matchedStrings[event.id] ?? [],
                partial: false)
        } else if fraction >= config.partialThreshold, !matched.isEmpty {
            verdicts[event.id] = .correct(
                timing: timing(for: event, offset: timingOffset ?? 0),
                matchedStrings: matchedStrings[event.id] ?? [],
                partial: true)
        } else if let wrong = wrongPitches[event.id] {
            verdicts[event.id] = .wrong(detectedMidi: wrong)
        } else {
            verdicts[event.id] = .missed
        }
    }

    private func timing(for event: ExpectedEvent,
                        offset: Double) -> JudgeTiming {
        let band = max(0.06, config.onTimeFraction
                       * min(event.durationQuarters, 1.0))
        if offset < -band { return .early }
        if offset > band { return .late }
        return .onTime
    }

    /// Feed one pitch frame at a (latency-compensated) playhead
    /// position. In wait mode the blocking event accepts matches
    /// regardless of the frozen playhead position.
    public func ingest(primary: DetectedPitch?,
                       chordPitches: [ChordPitch],
                       isOnset: Bool,
                       atQuarter quarter: Double,
                       waitingEventID: String?) -> JudgeIngestResult {
        // Detected pitch set for this frame (integer MIDI).
        var detected: Set<Int> = []
        var primaryMidi: Double?
        if let primary, primary.confidence >= config.minPrimaryConfidence {
            primaryMidi = primary.midi
            detected.insert(Int(primary.midi.rounded()))
        }
        for pitch in chordPitches
        where pitch.confidence >= config.minChordConfidence {
            detected.insert(pitch.midi)
        }
        let recentlyDetected = detectedHistory.reduce(
            into: Set<Int>()) { $0.formUnion($1) }
        defer {
            detectedHistory.append(detected)
            if detectedHistory.count > 3 {
                detectedHistory.removeFirst(
                    detectedHistory.count - 3)
            }
        }
        guard !detected.isEmpty || primaryMidi != nil else { return .none }

        // Candidate events: pending, window contains the playhead
        // (or the wait-mode blocking event).
        let candidates = events.filter { event in
            verdict(for: event.id) == .pending
                && ((quarter >= event.windowStart
                     && quarter <= event.windowEnd)
                    || event.id == waitingEventID)
        }
        guard let event = candidates.first else { return .none }

        // Newly attacked pitches only (see header rules).
        let fresh = isOnset ? detected
            : detected.subtracting(recentlyDetected)
        var result = JudgeIngestResult.none
        if !fresh.isEmpty {
            var matched = matchedPitches[event.id] ?? []
            var strings = matchedStrings[event.id] ?? []
            var matchedAny = false
            // Each freshly detected pitch is consumed by at
            // most one expected note: an octave chord (E2+E3)
            // must not be satisfied by a single detected E.
            // Exact pitches claim first, then octave matches,
            // then the primary pitch within tolerance.
            var available = fresh
            var primaryUsed = false
            func claim(_ note: ExpectedNote,
                       test: (Int) -> Int?) -> Bool {
                let targets = [note.pitch] + note.alternatePitches
                for target in targets {
                    if let detected = test(target),
                       available.contains(detected) {
                        available.remove(detected)
                        return true
                    }
                }
                return false
            }
            var pending = event.notes.filter {
                !matched.contains($0.pitch)
            }
            for pass in 0..<3 {
                var stillPending: [ExpectedNote] = []
                for note in pending {
                    let hit: Bool
                    switch pass {
                    case 0:
                        hit = claim(note) { $0 }
                    case 1:
                        hit = claim(note) { $0 + 12 }
                            || claim(note) { $0 - 12 }
                    default:
                        if !primaryUsed, let primaryMidi {
                            let targets = [note.pitch]
                                + note.alternatePitches
                            hit = targets.contains { target in
                                [0, 12, -12].contains { shift in
                                    abs(primaryMidi
                                        - Double(target + shift))
                                        <= config.toleranceSemitones
                                }
                            }
                            if hit { primaryUsed = true }
                        } else {
                            hit = false
                        }
                    }
                    if hit {
                        matched.insert(note.pitch)
                        strings.insert(note.string)
                        matchedAny = true
                    } else {
                        stillPending.append(note)
                    }
                }
                pending = stillPending
            }
            if matchedAny {
                if firstMatchOffset[event.id] == nil {
                    firstMatchOffset[event.id] = waitingEventID == event.id
                        ? 0 : quarter - event.quarter
                }
                matchedPitches[event.id] = matched
                matchedStrings[event.id] = strings
                result = .matched(eventID: event.id)
                if matched.count >= event.expectedPitches.count {
                    finalize(event,
                             timingOffset: firstMatchOffset[event.id])
                    return .completed(eventID: event.id)
                }
            }
        }

        // Wrong-note flash: confident primary attack that matches no
        // expected pitch (harmonics of expected pitches excluded, so
        // a bright tone's overtones never read as a wrong note).
        if isOnset, let primaryMidi {
            let rounded = Int(primaryMidi.rounded())
            let isFresh = !recentlyDetected.contains(rounded)
            let matchesExpected = event.notes.contains { note in
                ([note.pitch] + note.alternatePitches).contains { target in
                    [0, 12, -12, 19, 24].contains { shift in
                        abs(primaryMidi - Double(target + shift))
                            <= config.toleranceSemitones
                    }
                }
            }
            if isFresh, !matchesExpected {
                if wrongPitches[event.id] == nil {
                    wrongPitches[event.id] = rounded
                }
                return .wrongPitch(midi: rounded, eventID: event.id)
            }
        }
        return result
    }

    public var stats: JudgeStats {
        var stats = JudgeStats()
        var measurePoints: [Int: (total: Int, count: Int)] = [:]
        for event in events {
            let verdict = verdict(for: event.id)
            guard verdict.isJudged else { continue }
            stats.judged += 1
            stats.points += verdict.points
            switch verdict {
            case .correct(_, _, let partial):
                if partial {
                    stats.partial += 1
                } else {
                    stats.correct += 1
                }
                stats.currentStreak += 1
                stats.maxStreak = max(stats.maxStreak,
                                      stats.currentStreak)
            case .wrong:
                stats.wrong += 1
                stats.currentStreak = 0
            case .missed:
                stats.missed += 1
                stats.currentStreak = 0
            case .pending:
                break
            }
            var entry = measurePoints[event.measureIndex]
                ?? (total: 0, count: 0)
            entry.total += verdict.points
            entry.count += 1
            measurePoints[event.measureIndex] = entry
        }
        stats.measureScores = measurePoints.mapValues {
            Double($0.total) / Double(max(1, $0.count))
        }
        return stats
    }

    /// Total judgeable events (for coverage / progress display).
    public var totalEvents: Int { events.count }
}
