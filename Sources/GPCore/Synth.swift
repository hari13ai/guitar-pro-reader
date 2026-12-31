import Foundation

// MARK: - Sample provider (bundled samples / GP soundbank)
//
// The app layer decodes FLAC (bundled) and Ogg Vorbis (GP bank) into mono
// PCM and vends it through this protocol; the renderer pitch-shifts by
// resampling. Returning nil falls back to synthesis for that note.

public struct SampleBuffer: Sendable {
    public var samples: [Float]
    public var sampleRate: Double
    /// Pitch the sample was recorded at (repitch already applied).
    public var rootPitch: Double
    public var gainDb: Double
    /// Peak absolute sample value, for the renderer's peak ceiling.
    /// Bundled layers are RMS-normalized, so top velocity layers can
    /// carry a far higher crest factor (jazz 74 layer 2 peaks at
    /// 0.80 within 1 ms vs 0.45 for layer 1 at the same RMS) — that
    /// transient is what made accented mf guitar notes tick like a
    /// metronome (Shine On m33).
    public var peak: Double
    public init(samples: [Float], sampleRate: Double, rootPitch: Double,
                gainDb: Double = 0, peak: Double? = nil) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.rootPitch = rootPitch
        self.gainDb = gainDb
        self.peak = peak ?? samples.reduce(0) {
            max($0, Double(abs($1)))
        }
    }
}

public protocol NoteSampleProvider: AnyObject, Sendable {
    func sample(trackIndex: Int, tone: ToneSettings, pitch: Int,
                note: Note, isPercussion: Bool) -> SampleBuffer?
}

// MARK: - Render options / result

public struct RenderOptions: Sendable {
    public var sampleRate: Double = 44100
    public var speed: Double = 1.0
    public var startQuarter: Double = 0
    public var endQuarter: Double? = nil
    public var metronome: Bool = false
    public var mutedTracks: Set<Int> = []
    /// Tracks removed from the premix because they sound through
    /// their own plugin channel instead (AU instrument, or sample
    /// stem through per-track AU effects). Unlike mutedTracks this
    /// also wins over focus/solo: a focused AU-instrument track
    /// must not double-sound in the premix.
    public var excludedTracks: Set<Int> = []
    /// Tracks rendered separately as stems (renderStemWindow) so
    /// playback can route each through its own AU effect chain.
    /// Intersected with the user-audible set in RenderSession, so
    /// a muted/solo-excluded stem stays silent.
    public var stemTrackIndexes: Set<Int> = []
    public var soloTracks: Set<Int> = []
    /// Focus track: only this track sounds (GP8 Focus), overrides solo.
    public var focusTrack: Int? = nil
    public var tones: [Int: ToneSettings] = [:]
    public var transpose: Int = 0
    public var capoSimulation: Int = 0
    public var repeatExpand: Bool = false
    /// Count-in clicks before the music (0 = off).
    public var countInBeats: Int = 0
    public var countInBeatQuarters: Double = 1
    public var tailSeconds: Double = 1.5
    /// Accompaniment volume multiplier (master = compensation * this).
    public var accompanimentGain: Double = 1.0
    /// Tuning reference (Hz for A4); 440 = concert pitch. Sample
    /// playback rate and synth frequencies scale by a4/440.
    public var a4Reference: Double = 440
    /// Track set the master gain is computed for, when it must
    /// differ from the sounding set: a stem export renders one
    /// track but at the level it has in the full mix, so stems
    /// sum back to the mix balance instead of each being
    /// normalized as a solo render.
    public var gainReferenceTracks: [Int]? = nil
    /// Per-piece drum mix overrides by track index (Top10 #6).
    /// Wins over Track.drumMix so the mixer UI can audition
    /// piece levels without mutating the score; absent = the
    /// track's own drumMix (nil there = unity/center).
    public var drumMixOverrides: [Int: DrumMixSettings] = [:]
    public var sampleProvider: NoteSampleProvider?

    public init() {}
}

public struct RenderedAudio: Sendable {
    public var samples: [Float] // interleaved stereo
    public var sampleRate: Double
    public var musicalSeconds: Double
    public var countInSeconds: Double
    public var startQuarter: Double
    /// (expandedStart, scoreStart, lengthQuarters, secondsStart, secondsLength)
    public var segments: [(Double, Double, Double, Double, Double)]
    public var score: Score
    public var speed: Double

    public var durationSeconds: Double {
        Double(samples.count / 2) / sampleRate
    }

    /// Score quarter at a playback position (seconds from buffer start).
    public func quarter(atSeconds seconds: Double) -> Double {
        let musical = seconds - countInSeconds
        if musical <= 0 { return startQuarter }
        for segment in segments {
            let (_, scoreStart, _, secondsStart, secondsLength) = segment
            if musical <= secondsStart + secondsLength {
                let within = max(0, musical - secondsStart)
                // Convert within-segment seconds back through the tempo map.
                let baseSeconds = score.seconds(atQuarter: scoreStart)
                return score.quarter(atSeconds: baseSeconds + within * speed)
            }
        }
        if let last = segments.last {
            return last.1 + last.2
        }
        return startQuarter
    }
}

// MARK: - Render plan (timing without audio)

/// Timing layout of a performance: segments, count-in and total length.
/// Computed instantly on play; audio is rendered in streaming windows
/// behind the playhead instead of rendering the whole song first
/// (a 16-track 12-minute score used to take ~1e9 frame-passes before
/// the first sound).
public struct RenderPlan: Sendable {
    public var sampleRate: Double
    public var musicalSeconds: Double
    public var countInSeconds: Double
    public var countInBeatSeconds: Double
    public var tailSeconds: Double
    public var startQuarter: Double
    /// (expandedStart, scoreStart, lengthQuarters, secondsStart, secondsLength)
    public var segments: [(Double, Double, Double, Double, Double)]
    public var score: Score
    public var speed: Double

    public var totalSeconds: Double {
        countInSeconds + musicalSeconds + tailSeconds
    }

    /// Score quarter at a playback position (seconds from buffer start).
    public func quarter(atSeconds seconds: Double) -> Double {
        let musical = seconds - countInSeconds
        if musical <= 0 { return startQuarter }
        for segment in segments {
            let (_, scoreStart, _, secondsStart, secondsLength) = segment
            if musical <= secondsStart + secondsLength {
                let within = max(0, musical - secondsStart)
                let baseSeconds = score.seconds(atQuarter: scoreStart)
                return score.quarter(atSeconds: baseSeconds + within * speed)
            }
        }
        if let last = segments.last {
            return last.1 + last.2
        }
        return startQuarter
    }
}

// MARK: - Streaming render session

/// Renders a score in time windows (chunks) so playback starts after
/// the first ~1 s window instead of the whole song. Effect state
/// (delay/reverb lines) is carried across sequential windows like a
/// DAW's streaming render, so a sequential window only re-renders a
/// 50 ms dry preroll for note-tail/lowpass continuity instead of
/// the old fixed 1.25 s preroll (31% extra render on every 4 s
/// chunk). A non-sequential window (seek, loop wrap, stem after
/// premix) falls back to a preroll sized to the track's actual
/// effect memory. Tracks render in parallel across cores. The voice
/// cache persists across windows of one performance.
public final class RenderSession: @unchecked Sendable {
    public let score: Score
    public let options: RenderOptions
    public let plan: RenderPlan

    private let audible: [Int]
    /// Stem tracks actually rendered separately (user-audible
    /// subset of options.stemTrackIndexes), sorted.
    public let stemTracks: [Int]
    /// Master gain for the whole sounding set (premix + stems),
    /// computed once; stems use the same value so a track keeps
    /// its premix level when it moves to its own plugin channel.
    private let masterGain: Float
    private let measureStarts: [Double]
    /// Tempo map resolved once per session. Per-beat conversion
    /// used to rebuild it (`score.seconds(atQuarter:)` x4 per
    /// beat, for every beat of every track, per 4 s chunk --
    /// renderTrack scanned the whole track and only then
    /// window-filtered; a top render-thread frame in the
    /// 2026-12-31 Shine On sample).
    private let tempoMap: [TempoPoint]
    /// `score.seconds(atQuarter: segment score start)` per plan
    /// segment, hoisted out of the per-beat loop.
    private let segmentStartSeconds: [Double]
    /// Longest beat (quarters) among renderable tracks; bounds
    /// how far before a window a beat can start and still sound
    /// into it, for measure-range culling in renderTrack.
    private let maxBeatQuarters: Double
    private let trackGain: [Int: Float]
    private let trackPan: [Int: (Float, Float)]
    private let trackTone: [Int: ToneSettings]
    /// Program-change tone switches per track, by score quarter.
    /// Only for tracks without a user-chosen tone: a manual tone
    /// choice overrides the file's instrument changes.
    private let trackToneChanges: [Int: [(quarter: Double,
                                          tone: ToneSettings)]]
    private let trackPitchOffset: [Int: Int]
    /// Tie extension in quarters per origin note id, per track.
    private let tieExtraQuarters: [Int: [UUID: Double]]
    /// Hairpin gain per beat id (crescendo/decrescendo ramps).
    private let hairpinGain: [UUID: Double]
    /// Slide target delta (semitones) per origin note id.
    private let slideTargetDelta: [UUID: Double]
    /// Signal-driven per-track peak envelope for the mixer
    /// meters: track -> 50 ms bucket (plan seconds) -> peak.
    /// Filled as windows render; the meter reads the bucket at
    /// the playhead instead of guessing from note velocity.
    private var peakBuckets: [Int: [Int: Float]] = [:]
    private let peakLock = NSLock()

    /// Peak level of a track's rendered signal around a plan
    /// time (seconds, count-in included), 0 when not rendered.
    public func trackPeakLevel(trackIndex: Int,
                               atSeconds seconds: Double) -> Double {
        let bucket = Int(seconds / 0.05)
        peakLock.lock()
        defer { peakLock.unlock() }
        let buckets = peakBuckets[trackIndex] ?? [:]
        return Double(max(buckets[bucket] ?? 0,
                          buckets[bucket - 1] ?? 0,
                          buckets[bucket + 1] ?? 0))
    }

    /// Effective per-piece drum mix for a track (override wins
    /// over the track's stored mix); nil = unity/center.
    func drumMix(trackIndex: Int) -> DrumMixSettings? {
        if let override = options.drumMixOverrides[trackIndex] {
            return override
        }
        guard score.tracks.indices.contains(trackIndex) else {
            return nil
        }
        return score.tracks[trackIndex].drumMix
    }

    /// A percussion track with any audible piece panned off
    /// center renders as two mono sides (left/right) instead of
    /// one mono buffer, so piece pan is real stereo placement,
    /// not a fold-down gain trick.
    func hasDrumPan(trackIndex: Int) -> Bool {
        guard score.tracks.indices.contains(trackIndex),
              score.tracks[trackIndex].isPercussion,
              let mix = drumMix(trackIndex: trackIndex) else {
            return false
        }
        return mix.hasPan
    }

    private func recordPeaks(trackIndex: Int, wet: [Float],
                             offsetFrames: Int, windowStart: Double,
                             gain: Float) {
        let sampleRate = plan.sampleRate
        let bucketFrames = max(1, Int(0.05 * sampleRate))
        var updates: [Int: Float] = [:]
        var frame = offsetFrames
        while frame < wet.count {
            var peak: Float = 0
            let end = min(wet.count, frame + bucketFrames)
            for index in frame..<end {
                peak = max(peak, abs(wet[index]))
            }
            if peak > 0 {
                let seconds = windowStart
                    + Double(frame - offsetFrames) / sampleRate
                let bucket = Int(seconds / 0.05)
                updates[bucket] = max(updates[bucket] ?? 0,
                                      peak * gain)
            }
            frame = end
        }
        guard !updates.isEmpty else { return }
        peakLock.lock()
        var buckets = peakBuckets[trackIndex] ?? [:]
        for (bucket, value) in updates {
            buckets[bucket] = max(buckets[bucket] ?? 0, value)
        }
        peakBuckets[trackIndex] = buckets
        peakLock.unlock()
    }
    private var voiceCache: [String: [Float]] = [:]
    private var voiceCacheOrder: [String] = []
    private var voiceCacheBytes = 0
    /// Byte-capped LRU (alphaTab-style: release what is far from use
    /// instead of clearing everything at a count threshold, which
    /// caused re-render thrash on dense scores). 24 MiB tier (was
    /// 64): a synth voice is ~0.35 MiB at 2 s, so this holds roughly
    /// 70 voices -- the distinct pitch/technique combinations of
    /// the producer's ~12 s lookahead -- and only synth-source
    /// tracks use it at all. Part of the 184 MiB total cache
    /// ceiling (see SampleLibrary).
    private static let voiceCacheByteCap = 24 * 1024 * 1024
    private let cacheLock = NSLock()
    /// Per-track effect state at the end of the last rendered
    /// window, for sequential-window state carry. Claimed (removed)
    /// before a track renders and stored back after, so concurrent
    /// renders of one track can never share or double-advance it;
    /// a state is only reused when its end frame is exactly the
    /// next window's start frame.
    private var effectStates: [Int: Synth.EffectState] = [:]
    private let effectStateLock = NSLock()

    public init(score: Score, options: RenderOptions) {
        self.score = score
        self.options = options
        self.plan = Synth.makePlan(score: score, options: options)
        let audibleTracks = Synth.audibleTracks(score: score, options: options)
        self.audible = audibleTracks
        // Stems: requested tracks that the user can actually hear
        // (focus/solo/mute applied, plugin exclusion ignored —
        // exclusion is exactly why they render separately).
        var userOptions = options
        userOptions.excludedTracks = []
        let userAudible = Set(Synth.audibleTracks(
            score: score, options: userOptions))
        let stemTracks = options.stemTrackIndexes
            .intersection(userAudible).sorted()
        self.stemTracks = stemTracks
        self.masterGain = Float(Mixer.masterGain(
            score: score,
            audible: options.gainReferenceTracks
                ?? audibleTracks + stemTracks)
            * options.accompanimentGain * 0.9)
        self.measureStarts = score.measureStartQuarters()
        let tempoMap = score.effectiveTempoMap
        self.tempoMap = tempoMap
        self.segmentStartSeconds = plan.segments.map {
            score.seconds(atQuarter: $0.1, tempoMap: tempoMap)
        }
        let volumes = score.tracks.map(\.volume).sorted()
        let medianVolume = volumes.isEmpty ? 0.8 : volumes[volumes.count / 2]
        var gains: [Int: Float] = [:]
        var pans: [Int: (Float, Float)] = [:]
        var tones: [Int: ToneSettings] = [:]
        var offsets: [Int: Int] = [:]
        // Gain/pan/tone are needed for stem tracks too, even
        // though they are excluded from the premix.
        let renderable = audibleTracks + stemTracks.filter {
            !audibleTracks.contains($0)
        }
        var maxBeatQuarters = 0.0
        for trackIndex in renderable {
            for measure in score.tracks[trackIndex].measures {
                for voice in measure.voices {
                    for beat in voice {
                        maxBeatQuarters = max(maxBeatQuarters,
                                              beat.quarterNotes)
                    }
                }
            }
        }
        self.maxBeatQuarters = maxBeatQuarters
        for trackIndex in renderable {
            let track = score.tracks[trackIndex]
            let tone = options.tones[trackIndex]
                ?? ToneSettings.default(for: track)
            let role = Mixer.role(track: track, tone: tone,
                                  allTracks: score.tracks,
                                  trackIndex: trackIndex)
            let normalized = Mixer.normalizedVolume(track.volume,
                                                    median: medianVolume)
            gains[trackIndex] = Float(normalized * tone.gain * role.gain)
            pans[trackIndex] = (Float(cos((role.pan + 1) * Double.pi / 4)),
                                Float(sin((role.pan + 1) * Double.pi / 4)))
            tones[trackIndex] = tone
            // Capo simulation transposes fretted tracks only; a
            // piano/vocal track carrying the default tuning must
            // keep its written pitch.
            offsets[trackIndex] = track.isPercussion ? 0
                : options.transpose
                    + (track.fretted ? options.capoSimulation : 0)
        }
        self.trackGain = gains
        self.trackPan = pans
        self.trackTone = tones
        var toneChanges: [Int: [(quarter: Double, tone: ToneSettings)]] = [:]
        let starts = score.measureStartQuarters()
        for trackIndex in renderable where options.tones[trackIndex] == nil {
            let track = score.tracks[trackIndex]
            guard !track.isPercussion,
                  !track.programChanges.isEmpty else { continue }
            toneChanges[trackIndex] = track.programChanges.map { change in
                let quarter = (starts[safe: change.measure]
                    ?? Double(change.measure * 4)) + change.quarterOffset
                return (quarter: quarter,
                        tone: ToneSettings.preset(
                            kind: ToneSettings.kind(
                                for: track, program: change.program)))
            }
        }
        self.trackToneChanges = toneChanges
        self.trackPitchOffset = offsets
        // Tie chains: flatten each voice in measure order; an origin
        // note absorbs the durations of following tie destinations on
        // the same string/pitch. Without this sustained tracks
        // retriggered every beat (Shine On Drawbar: 1088 ties).
        var tieMap: [Int: [UUID: Double]] = [:]
        for trackIndex in renderable {
            let track = score.tracks[trackIndex]
            let voiceCount = track.measures.map(\.voices.count).max() ?? 0
            var perNote: [UUID: Double] = [:]
            for voiceIndex in 0..<voiceCount {
                var beats: [Beat] = []
                for measure in track.measures
                where voiceIndex < measure.voices.count {
                    beats.append(contentsOf: measure.voices[voiceIndex])
                }
                for (beatIndex, beat) in beats.enumerated() {
                    for note in beat.notes
                    where !note.techniques.contains(.tie) {
                        var extra = 0.0
                        var next = beatIndex + 1
                        while next < beats.count {
                            let candidate = beats[next].notes.first {
                                $0.techniques.contains(.tie)
                                    && $0.string == note.string
                                    && $0.explicitPitch
                                        == note.explicitPitch
                            }
                            guard candidate != nil else { break }
                            extra += beats[next].quarterNotes
                            next += 1
                        }
                        if extra > 0 { perNote[note.id] = extra }
                    }
                }
            }
            tieMap[trackIndex] = perNote
        }
        self.tieExtraQuarters = tieMap
        // Hairpin ramps: a run of same-kind hairpin beats gains
        // from 0.6 to 1.12 (crescendo) or the reverse, so the
        // wedge is played, not just drawn.
        var hairpins: [UUID: Double] = [:]
        var slideDeltas: [UUID: Double] = [:]
        for trackIndex in renderable {
            let track = score.tracks[trackIndex]
            let voiceCount = track.measures.map(\.voices.count).max() ?? 0
            for voiceIndex in 0..<voiceCount {
                var beats: [Beat] = []
                for measure in track.measures
                where voiceIndex < measure.voices.count {
                    beats.append(contentsOf: measure.voices[voiceIndex])
                }
                var runStart = 0
                while runStart < beats.count {
                    guard let kind = beats[runStart].hairpin else {
                        runStart += 1
                        continue
                    }
                    var runEnd = runStart
                    while runEnd + 1 < beats.count,
                          beats[runEnd + 1].hairpin == kind {
                        runEnd += 1
                    }
                    let span = max(1, runEnd - runStart)
                    for index in runStart...runEnd {
                        let phase = Double(index - runStart)
                            / Double(span)
                        hairpins[beats[index].id] = kind == .crescendo
                            ? 0.6 + 0.52 * phase
                            : 1.12 - 0.52 * phase
                    }
                    runStart = runEnd + 1
                }
                // Slide targets: next note on the same string.
                for (beatIndex, beat) in beats.enumerated() {
                    for note in beat.notes
                    where note.techniques.contains(.slide) {
                        guard let written = track.pitch(for: note)
                        else { continue }
                        for next in beats[(beatIndex + 1)...] {
                            if let target = next.notes.first(where: {
                                $0.string == note.string
                                    && !$0.techniques.contains(.deadNote)
                            }), let targetPitch = track.pitch(
                                for: target) {
                                slideDeltas[note.id] =
                                    Double(targetPitch - written)
                                break
                            }
                            if !next.notes.isEmpty { break }
                        }
                    }
                }
            }
        }
        self.hairpinGain = hairpins
        self.slideTargetDelta = slideDeltas
    }

    func cachedVoice(key: String, make: () -> [Float]) -> [Float] {
        cacheLock.lock()
        if let cached = voiceCache[key] {
            if let index = voiceCacheOrder.firstIndex(of: key) {
                voiceCacheOrder.remove(at: index)
                voiceCacheOrder.append(key)
            }
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let rendered = make()
        cacheLock.lock()
        if voiceCache[key] == nil {
            voiceCache[key] = rendered
            voiceCacheOrder.append(key)
            voiceCacheBytes += rendered.count
                * MemoryLayout<Float>.stride
            while voiceCacheBytes > Self.voiceCacheByteCap,
                  voiceCacheOrder.count > 1 {
                let victim = voiceCacheOrder.removeFirst()
                if let evicted = voiceCache.removeValue(
                    forKey: victim) {
                    voiceCacheBytes -= evicted.count
                        * MemoryLayout<Float>.stride
                }
            }
        }
        cacheLock.unlock()
        return rendered
    }

    /// Interleaved stereo samples for [start, start+duration) of the
    /// performance timeline (count-in included). Exact frame count,
    /// except a short final window at the end of the song.
    /// renderTrack returns exactly the kept window; any preroll it
    /// renders internally is discarded there.
    public func renderWindow(start: Double, duration: Double) -> [Float] {
        let sampleRate = plan.sampleRate
        let speed = plan.speed
        let windowStart = max(0, start)
        let windowEnd = min(plan.totalSeconds, start + duration)
        guard windowEnd > windowStart else { return [] }
        let frameCount = max(1, Int(((windowEnd - windowStart)
            * sampleRate).rounded()))
        var mix = [Float](repeating: 0, count: frameCount * 2)

        // Count-in clicks (a click starting just before the window
        // still contributes its tail; renderClick skips into it).
        for beat in 0..<options.countInBeats {
            Synth.renderClick(
                into: &mix, frameCount: frameCount,
                startSeconds: Double(beat) * plan.countInBeatSeconds
                    - windowStart,
                accent: beat == 0, sampleRate: sampleRate)
        }

        // Render each track's wet buffer in parallel. Results go
        // through a lock-protected box so no captured var is mutated
        // in concurrently-executing code.
        final class WetBox: @unchecked Sendable {
            private let lock = NSLock()
            private var dict: [Int: [Float]] = [:]
            private var stereo: [Int: ([Float], [Float])] = [:]
            func set(_ value: [Float], for key: Int) {
                lock.lock(); dict[key] = value; lock.unlock()
            }
            func get(_ key: Int) -> [Float]? {
                lock.lock(); defer { lock.unlock() }; return dict[key]
            }
            func setStereo(_ value: ([Float], [Float]),
                           for key: Int) {
                lock.lock(); stereo[key] = value; lock.unlock()
            }
            func getStereo(_ key: Int) -> ([Float], [Float])? {
                lock.lock(); defer { lock.unlock() }
                return stereo[key]
            }
        }
        let wets = WetBox()
        DispatchQueue.concurrentPerform(iterations: audible.count) { slot in
            let trackIndex = audible[slot]
            if hasDrumPan(trackIndex: trackIndex) {
                // Panned drum pieces: one mono render per side,
                // each with its own effect state (see renderTrack).
                let leftWet = renderTrack(
                    trackIndex: trackIndex,
                    windowStart: windowStart,
                    windowEnd: windowEnd, speed: speed,
                    drumSide: -1)
                let rightWet = renderTrack(
                    trackIndex: trackIndex,
                    windowStart: windowStart,
                    windowEnd: windowEnd, speed: speed,
                    drumSide: 1)
                wets.setStereo((leftWet, rightWet), for: trackIndex)
            } else {
                let wet = renderTrack(trackIndex: trackIndex,
                                      windowStart: windowStart,
                                      windowEnd: windowEnd,
                                      speed: speed)
                wets.set(wet, for: trackIndex)
            }
        }
        for trackIndex in audible {
            guard let gain = trackGain[trackIndex],
                  let pan = trackPan[trackIndex] else { continue }
            let left = gain * pan.0
            let right = gain * pan.1
            if left == 0 && right == 0 { continue }
            if let (leftWet, rightWet) = wets.getStereo(trackIndex) {
                recordPeaks(trackIndex: trackIndex, wet: leftWet,
                            offsetFrames: 0,
                            windowStart: windowStart,
                            gain: gain * max(pan.0, pan.1)
                                * masterGain)
                recordPeaks(trackIndex: trackIndex, wet: rightWet,
                            offsetFrames: 0,
                            windowStart: windowStart,
                            gain: gain * max(pan.0, pan.1)
                                * masterGain)
                let frames = min(frameCount, leftWet.count,
                                 rightWet.count)
                for frame in 0..<frames {
                    if leftWet[frame] != 0 {
                        mix[frame * 2] += leftWet[frame] * left
                    }
                    if rightWet[frame] != 0 {
                        mix[frame * 2 + 1] += rightWet[frame] * right
                    }
                }
                continue
            }
            guard let wet = wets.get(trackIndex) else { continue }
            recordPeaks(trackIndex: trackIndex, wet: wet,
                        offsetFrames: 0,
                        windowStart: windowStart,
                        gain: gain * max(pan.0, pan.1) * masterGain)
            for frame in 0..<min(frameCount, wet.count) {
                let sample = wet[frame]
                if sample != 0 {
                    mix[frame * 2] += sample * left
                    mix[frame * 2 + 1] += sample * right
                }
            }
        }

        if options.metronome {
            Synth.renderMetronome(
                score: score, segments: plan.segments,
                countInSeconds: plan.countInSeconds - windowStart,
                speed: speed, into: &mix, frameCount: frameCount,
                sampleRate: sampleRate)
        }

        let master = masterGain
        var output = [Float](repeating: 0, count: frameCount * 2)
        for frame in 0..<frameCount {
            output[frame * 2] = Synth.softCeiling(
                mix[frame * 2] * master)
            output[frame * 2 + 1] = Synth.softCeiling(
                mix[frame * 2 + 1] * master)
        }
        return output
    }

    /// One stem track's interleaved stereo for the same window
    /// geometry as renderWindow, so stem player nodes stay
    /// sample-aligned with the premix player. The track's own
    /// gain/pan and the shared master gain are applied linearly
    /// (no premix tanh: the AU effect chain should see the
    /// track's real level, e.g. an amp sim wants the DI), and
    /// count-in/metronome stay on the premix only. A track that
    /// is not an active stem renders silence of the exact window
    /// length, never a short buffer that would drift the channel.
    public func renderStemWindow(trackIndex: Int, start: Double,
                                 duration: Double) -> [Float] {
        let sampleRate = plan.sampleRate
        let windowStart = max(0, start)
        let windowEnd = min(plan.totalSeconds, start + duration)
        guard windowEnd > windowStart else { return [] }
        let keptFrames = max(1, Int(((windowEnd - windowStart)
            * sampleRate).rounded()))
        var output = [Float](repeating: 0, count: keptFrames * 2)
        guard stemTracks.contains(trackIndex),
              let gain = trackGain[trackIndex],
              let pan = trackPan[trackIndex] else { return output }
        let left = gain * pan.0 * masterGain
        let right = gain * pan.1 * masterGain
        if hasDrumPan(trackIndex: trackIndex) {
            let leftWet = renderTrack(trackIndex: trackIndex,
                                      windowStart: windowStart,
                                      windowEnd: windowEnd,
                                      speed: plan.speed,
                                      drumSide: -1)
            let rightWet = renderTrack(trackIndex: trackIndex,
                                       windowStart: windowStart,
                                       windowEnd: windowEnd,
                                       speed: plan.speed,
                                       drumSide: 1)
            recordPeaks(trackIndex: trackIndex, wet: leftWet,
                        offsetFrames: 0,
                        windowStart: windowStart,
                        gain: gain * max(pan.0, pan.1) * masterGain)
            recordPeaks(trackIndex: trackIndex, wet: rightWet,
                        offsetFrames: 0,
                        windowStart: windowStart,
                        gain: gain * max(pan.0, pan.1) * masterGain)
            let frames = min(keptFrames, leftWet.count,
                             rightWet.count)
            for frame in 0..<frames {
                if leftWet[frame] != 0 {
                    output[frame * 2] = Synth.softCeiling(
                        leftWet[frame] * left)
                }
                if rightWet[frame] != 0 {
                    output[frame * 2 + 1] = Synth.softCeiling(
                        rightWet[frame] * right)
                }
            }
            return output
        }
        let wet = renderTrack(trackIndex: trackIndex,
                              windowStart: windowStart,
                              windowEnd: windowEnd,
                              speed: plan.speed)
        recordPeaks(trackIndex: trackIndex, wet: wet,
                    offsetFrames: 0,
                    windowStart: windowStart,
                    gain: gain * max(pan.0, pan.1) * masterGain)
        for frame in 0..<min(keptFrames, wet.count) {
            let sample = wet[frame]
            if sample != 0 {
                output[frame * 2] = Synth.softCeiling(sample * left)
                output[frame * 2 + 1] = Synth.softCeiling(
                    sample * right)
            }
        }
        return output
    }

    /// Preroll a non-sequential window needs to warm this tone's
    /// effect state, sized to the effect memory instead of a fixed
    /// 1.25 s: Schroeder comb feedback (<=0.78 per ~30-44 ms comb
    /// period) decays the pre-preroll residual below -55 dB within
    /// 0.6 s; the feedback delay needs its accepted tail bound
    /// (delayTime * 4 + 0.1, as in applyEffects); chorus reads at
    /// most 16 ms back. The 50 ms floor keeps dry note tails and
    /// the sampled-voice lowpass continuous across the boundary
    /// (notes crossing it are re-rendered into the preroll and
    /// their kept tail starts from a settled filter state).
    private static func neededPreroll(tone: ToneSettings) -> Double {
        var needed = 0.05
        if tone.reverb > 0.01 { needed = max(needed, 0.6) }
        if tone.delayMix > 0.01 {
            needed = max(needed, tone.delayTime * 4 + 0.1)
        }
        if tone.chorus > 0.01 { needed = max(needed, 0.02) }
        return min(1.25, needed)
    }

    /// Wet mono for exactly [windowStart, windowEnd). Sequential
    /// windows carry effect state over and only re-render the 50 ms
    /// dry-continuity preroll; other windows render the tone's
    /// needed preroll and discard it after warming the state.
    /// `drumSide`: nil = mono (all pieces, gain only); -1 / 1 =
    /// left / right side of a panned drum track, where each
    /// note also takes its piece's equal-power pan coefficient
    /// for that side (normalized so a center piece matches the
    /// mono level). Effect state is keyed per side so the two
    /// sides never advance each other's reverb/delay.
    private func renderTrack(trackIndex: Int, windowStart: Double,
                             windowEnd: Double,
                             speed: Double,
                             drumSide: Int? = nil) -> [Float] {
        let sampleRate = plan.sampleRate
        let track = score.tracks[trackIndex]
        let tone = trackTone[trackIndex]
            ?? ToneSettings.default(for: track)
        let pitchOffset = trackPitchOffset[trackIndex] ?? 0
        let trackDrumMix = track.isPercussion
            ? drumMix(trackIndex: trackIndex) : nil
        let keptFrames = max(1, Int(((windowEnd - windowStart)
            * sampleRate).rounded()))
        let windowStartFrame = Int((windowStart * sampleRate).rounded())
        let effectKey = trackIndex * 4 + ((drumSide ?? 0) + 1)
        effectStateLock.lock()
        let claimed = effectStates.removeValue(forKey: effectKey)
        effectStateLock.unlock()
        let sequential = windowStart > 0
            && claimed?.endFrame == windowStartFrame
        let prerollSeconds = windowStart <= 0 ? 0
            : sequential ? 0.05
            : Self.neededPreroll(tone: tone)
        let prerollFrames = min(
            windowStartFrame,
            Int((prerollSeconds * sampleRate).rounded()))
        let renderStart = windowStart
            - Double(prerollFrames) / sampleRate
        let frameCount = prerollFrames + keptFrames
        var dry = [Float](repeating: 0, count: frameCount)
        // A beat can only pass the window filter below if it
        // starts at or before windowEnd and no earlier than
        // renderStart - max(7, beatSeconds + 3). beatSeconds is
        // bounded by the longest beat at the slowest tempo, so
        // measures outside that quarter span cannot sound in
        // this window and are not scanned at all. (This used to
        // scan every measure/beat of the track per 4 s chunk --
        // 348 measures x 16 tracks -- converting each beat
        // through a rebuilt tempo map before filtering.)
        let minBpm = tempoMap.map(\.bpm).min() ?? 120
        let tailBound = max(7, maxBeatQuarters * 60
                            / max(1, minBpm) / max(0.05, speed) + 3)

        for (segmentIndex, segment) in plan.segments.enumerated() {
            let segmentStart = segment.1
            let segmentEnd = segment.1 + segment.2
            let segmentSecondsStart = segment.3
            let segmentScoreStartSeconds =
                segmentStartSeconds[safe: segmentIndex]
                ?? score.seconds(atQuarter: segmentStart,
                                 tempoMap: tempoMap)
            // Segment time span on the performance timeline.
            let segmentAbsStart = plan.countInSeconds + segmentSecondsStart
            let segmentAbsEnd = segmentAbsStart + segment.4
            if segmentAbsEnd < renderStart - 7
                || segmentAbsStart > windowEnd {
                continue
            }
            // Quarter span that can sound in this window (the
            // +/-1 quarter margin absorbs float rounding at the
            // edges; the exact per-beat filter still applies).
            let perfLow = max(segmentAbsStart, renderStart - tailBound)
            let perfHigh = min(segmentAbsEnd, windowEnd)
            if perfHigh < perfLow { continue }
            let quarterLow = score.quarter(
                atSeconds: segmentScoreStartSeconds
                    + (perfLow - segmentAbsStart) * speed,
                tempoMap: tempoMap) - 1
            let quarterHigh = score.quarter(
                atSeconds: segmentScoreStartSeconds
                    + (perfHigh - segmentAbsStart) * speed,
                tempoMap: tempoMap) + 1
            // Measure range intersecting that span, by binary
            // search over the cached measure starts.
            var firstMeasure = 0
            var lastMeasure = track.measures.count - 1
            if !measureStarts.isEmpty, !track.measures.isEmpty {
                var low = 0
                var high = measureStarts.count - 1
                var first = 0
                while low <= high {
                    let mid = (low + high) / 2
                    if measureStarts[mid] <= quarterLow {
                        first = mid
                        low = mid + 1
                    } else {
                        high = mid - 1
                    }
                }
                firstMeasure = min(first, lastMeasure)
                if quarterHigh < (measureStarts.last ?? 0) {
                    low = 0
                    high = measureStarts.count - 1
                    var last = 0
                    while low <= high {
                        let mid = (low + high) / 2
                        if measureStarts[mid] <= quarterHigh {
                            last = mid
                            low = mid + 1
                        } else {
                            high = mid - 1
                        }
                    }
                    lastMeasure = min(last, lastMeasure)
                }
            }
            guard lastMeasure >= firstMeasure,
                  !track.measures.isEmpty else { continue }
            for measureIndex in firstMeasure...lastMeasure {
                let measure = track.measures[measureIndex]
                let measureStart = measureStarts[safe: measureIndex]
                    ?? Double(measureIndex * 4)
                if measureStart + measure.quarterNotes <= segmentStart
                    || measureStart >= segmentEnd {
                    continue
                }
                for voice in measure.voices {
                    var cursor = measureStart
                    for beat in voice {
                        let beatStart = cursor
                        cursor += beat.quarterNotes
                        if beat.isRest || beat.notes.isEmpty { continue }
                        if beatStart < segmentStart
                            || beatStart >= segmentEnd { continue }
                        let beatStartScoreSeconds = score.seconds(
                            atQuarter: beatStart, tempoMap: tempoMap)
                        let startSeconds = plan.countInSeconds
                            + segmentSecondsStart
                            + (beatStartScoreSeconds
                                - segmentScoreStartSeconds)
                                / speed
                        // Window filter: skip notes that cannot sound
                        // in [renderStart, windowEnd]. The 7 s tail
                        // bound covers let-ring samples; long beats
                        // extend it. This also avoids decoding samples
                        // for notes outside the window.
                        let beatSeconds = (score.seconds(
                            atQuarter: beatStart + beat.quarterNotes,
                            tempoMap: tempoMap)
                            - beatStartScoreSeconds) / speed
                        if startSeconds > windowEnd { continue }
                        if startSeconds + max(7, beatSeconds + 3)
                            < renderStart { continue }
                        // Follow program changes by position: the
                        // note tone switches, while the track effect
                        // chain (reverb/delay/chorus below) stays on
                        // the starting tone.
                        var beatTone = tone
                        if let changes = trackToneChanges[trackIndex] {
                            for change in changes
                            where beatStart >= change.quarter - 1e-9 {
                                beatTone = change.tone
                            }
                        }
                        // Strum order: down = low string first
                        // (string number descending), up = the
                        // reverse. Only fretted chords strum; a
                        // piano chord sounds together.
                        let ordered = beat.notes.sorted {
                            $0.string > $1.string
                        }
                        let dynamicsGain = hairpinGain[beat.id] ?? 1
                        for (noteIndex, note) in ordered.enumerated() {
                            // Tie destinations do not retrigger; the
                            // origin note's duration is extended below.
                            if note.techniques.contains(.tie) { continue }
                            guard let basePitch = track.soundingPitch(
                                for: note) else { continue }
                            let pitch = min(127, max(0,
                                basePitch + pitchOffset))
                            if track.isPercussion,
                               !(35...81).contains(pitch) { continue }
                            // Per-piece drum mix (Top10 #6):
                            // volume/mute/solo always; pan only
                            // in a side render, normalized by
                            // the center coefficient (0.7071) so
                            // center pieces keep mono level.
                            var drumGain = 1.0
                            if let mix = trackDrumMix {
                                drumGain = mix.gain(forPitch: pitch)
                                if drumGain <= 0 { continue }
                                if let drumSide {
                                    let coefficients = mix
                                        .panCoefficients(
                                            forPitch: pitch)
                                    let coefficient = drumSide < 0
                                        ? coefficients.left
                                        : coefficients.right
                                    drumGain *= coefficient
                                        / 0.7071067811865476
                                    if drumGain <= 0 { continue }
                                }
                            }
                            let strumIndex = beat.strumDirection == -1
                                ? ordered.count - 1 - noteIndex
                                : noteIndex
                            let strum = ordered.count > 1 && track.fretted
                                ? Double(strumIndex) * 0.011 : 0
                            let extraQuarters = tieExtraQuarters[
                                trackIndex]?[note.id] ?? 0
                            let totalBeatSeconds = extraQuarters > 0
                                ? (score.seconds(
                                    atQuarter: beatStart
                                        + beat.quarterNotes
                                        + extraQuarters,
                                    tempoMap: tempoMap)
                                    - beatStartScoreSeconds) / speed
                                : beatSeconds
                            // Chord gain compensation: full-amp
                            // stacking made 5-note chord tracks
                            // (The Wall rhythm) far hotter than
                            // single-note tracks.
                            let chordGain = track.isPercussion ? 1.0
                                : pow(Double(ordered.count),
                                      beatTone.kind.isSustained
                                          ? -0.35 : -0.75)
                            let noteGain = chordGain * dynamicsGain
                                * drumGain
                            let noteStart = startSeconds + strum
                                - renderStart
                            let fadeInSeconds = note.techniques
                                .contains(.fadeIn)
                                ? totalBeatSeconds : 0
                            func renderOne(pitch: Int,
                                           start: Double,
                                           seconds: Double,
                                           gain: Double,
                                           note override: Note? = nil) {
                                Synth.renderNote(
                                    track: track,
                                    trackIndex: trackIndex,
                                    tone: beatTone, pitch: pitch,
                                    note: override ?? note,
                                    gainScale: gain,
                                    startSeconds: start,
                                    beatSeconds: seconds,
                                    into: &dry,
                                    sampleRate: sampleRate,
                                    options: options, session: self,
                                    slideDelta: slideTargetDelta[
                                        note.id],
                                    fadeInSeconds: fadeInSeconds)
                            }
                            // Grace note: short attack just before
                            // the beat on the same string.
                            if let graceFret = note.graceFret,
                               track.fretted,
                               let open = track.tuning[safe:
                                   note.string - 1] {
                                var grace = note
                                grace.fret = graceFret
                                grace.techniques.subtract(
                                    [.harmonic, .bend, .slide, .tie,
                                     .fadeIn])
                                grace.graceFret = nil
                                grace.velocity = note.graceVelocity
                                    ?? max(1, note.velocity - 12)
                                let graceSeconds = min(
                                    0.12, max(0.05,
                                              beatSeconds * 0.3))
                                renderOne(
                                    pitch: min(127, max(0,
                                        open + track.capo + graceFret
                                            + pitchOffset)),
                                    start: noteStart - graceSeconds,
                                    seconds: graceSeconds,
                                    gain: noteGain * 0.85,
                                    note: grace)
                            }
                            if note.techniques.contains(.tremoloPicking),
                               !track.isPercussion {
                                // Repeated picks across the beat.
                                let periodQuarters = note
                                    .tremoloPeriodQuarters ?? 0.25
                                let repeats = max(1, min(32, Int(
                                    (beat.quarterNotes
                                        / max(0.03, periodQuarters))
                                        .rounded())))
                                let periodSeconds = totalBeatSeconds
                                    / Double(repeats)
                                for repeatIndex in 0..<repeats {
                                    renderOne(
                                        pitch: pitch,
                                        start: noteStart
                                            + Double(repeatIndex)
                                                * periodSeconds,
                                        seconds: periodSeconds * 1.4,
                                        gain: noteGain
                                            * pow(0.94,
                                                  Double(repeatIndex)))
                                }
                            } else if note.techniques.contains(.trill),
                                      !track.isPercussion,
                                      let trillFret = note.trillFret {
                                // Alternate written / trill pitch.
                                let periodQuarters = note
                                    .trillPeriodQuarters ?? 0.125
                                let segments = max(2, min(64, Int(
                                    (beat.quarterNotes
                                        / max(0.03, periodQuarters))
                                        .rounded())))
                                let segmentSeconds = totalBeatSeconds
                                    / Double(segments)
                                let trillPitch = min(127, max(0,
                                    pitch + (trillFret - note.fret)))
                                for segment in 0..<segments {
                                    renderOne(
                                        pitch: segment % 2 == 0
                                            ? pitch : trillPitch,
                                        start: noteStart
                                            + Double(segment)
                                                * segmentSeconds,
                                        seconds: segmentSeconds * 1.3,
                                        gain: noteGain
                                            * (segment == 0 ? 1 : 0.8))
                                }
                            } else {
                                renderOne(pitch: pitch,
                                          start: noteStart,
                                          seconds: totalBeatSeconds,
                                          gain: noteGain)
                            }
                        }
                    }
                }
            }
        }
        // Effects run even when this window has no notes of its
        // own: a carried state must decay audibly into the window
        // (reverb/delay tail) and advance to the window end, or
        // the next sequential window would resurrect it. A silent
        // first window still records a zero state so the next
        // window counts as sequential.
        let (wet, newState) = Synth.applyEffects(
            dry, tone: tone, sampleRate: sampleRate,
            startFrame: sequential || windowStart <= 0
                ? prerollFrames : 0,
            absoluteStartFrame: windowStartFrame - prerollFrames,
            state: sequential ? claimed : nil,
            processToEnd: true)
        if let newState {
            effectStateLock.lock()
            effectStates[effectKey] = newState
            effectStateLock.unlock()
        }
        return Array(wet.dropFirst(prerollFrames))
    }
}

// MARK: - Renderer

public enum Synth: Sendable {
    /// Master soft ceiling with small-signal compensation:
    /// 0.98 * tanh(x / 0.98) is unity-gain for quiet signal
    /// (the old bare tanh(x) compressed everything, all the
    /// time) and only rounds peaks approaching 0 dBFS.
    public static func softCeiling(_ value: Float) -> Float {
        0.98 * tanhf(value / 0.98)
    }

    public static func makePlan(score: Score,
                                options: RenderOptions) -> RenderPlan {
        let speed = max(0.1, options.speed)
        let totalQuarters = score.totalQuarters
        let startQuarter = max(0, options.startQuarter)
        let endQuarter = min(totalQuarters, options.endQuarter ?? totalQuarters)

        var rawSegments: [(Double, Double)] = [(startQuarter, endQuarter)]
        if options.repeatExpand, options.endQuarter == nil,
           let expanded = RepeatExpander.segments(score: score) {
            var clipped: [(Double, Double)] = []
            var started = startQuarter <= 0.001
            for segment in expanded {
                if !started {
                    if startQuarter >= segment.scoreStart,
                       startQuarter < segment.scoreEnd {
                        clipped.append((startQuarter, segment.scoreEnd))
                        started = true
                    }
                    continue
                }
                clipped.append((segment.scoreStart, segment.scoreEnd))
            }
            if !clipped.isEmpty { rawSegments = clipped }
        }

        var segments: [(Double, Double, Double, Double, Double)] = []
        var expandedCursor = 0.0
        var secondsCursor = 0.0
        for (segmentStart, segmentEnd) in rawSegments {
            let length = max(0, segmentEnd - segmentStart)
            let seconds = (score.seconds(atQuarter: segmentEnd)
                - score.seconds(atQuarter: segmentStart)) / speed
            segments.append((expandedCursor, segmentStart, length,
                             secondsCursor, seconds))
            expandedCursor += length
            secondsCursor += seconds
        }

        let countInBeatSeconds = options.countInBeats > 0
            ? (60.0 / score.tempo(atQuarter: startQuarter)
                * options.countInBeatQuarters) / speed
            : 0
        return RenderPlan(
            sampleRate: options.sampleRate,
            musicalSeconds: secondsCursor,
            countInSeconds: countInBeatSeconds
                * Double(options.countInBeats),
            countInBeatSeconds: countInBeatSeconds,
            tailSeconds: options.tailSeconds,
            startQuarter: startQuarter,
            segments: segments, score: score, speed: speed)
    }

    /// Whole-song render (export / tests). Playback uses RenderSession
    /// windows instead; this is one window over the full timeline.
    public static func render(score: Score,
                              options: RenderOptions) -> RenderedAudio {
        let session = RenderSession(score: score, options: options)
        let plan = session.plan
        let samples = session.renderWindow(start: 0,
                                           duration: plan.totalSeconds)
        return RenderedAudio(samples: samples,
                             sampleRate: plan.sampleRate,
                             musicalSeconds: plan.musicalSeconds,
                             countInSeconds: plan.countInSeconds,
                             startQuarter: plan.startQuarter,
                             segments: plan.segments, score: score,
                             speed: plan.speed)
    }

    public static func audibleTracks(score: Score,
                                     options: RenderOptions) -> [Int] {
        if let focus = options.focusTrack,
           score.tracks.indices.contains(focus) {
            // Focus wins over user mute, but a plugin-channel
            // track is excluded from the premix regardless (it
            // sounds through its own channel).
            return options.excludedTracks.contains(focus)
                ? [] : [focus]
        }
        return score.tracks.indices.filter { index in
            if options.excludedTracks.contains(index) {
                return false
            }
            if !options.soloTracks.isEmpty {
                return options.soloTracks.contains(index)
            }
            return !options.mutedTracks.contains(index)
        }
    }

    /// One-note preview (fretboard / piano / chord library taps).
    public static func preview(track: Track, trackIndex: Int,
                               tone: ToneSettings, pitch: Int, note: Note,
                               sampleProvider: NoteSampleProvider?,
                               transpose: Int = 0) -> RenderedAudio {
        var options = RenderOptions()
        options.sampleProvider = sampleProvider
        let sampleRate = 44100.0
        let frameCount = Int(1.6 * sampleRate)
        var dry = [Float](repeating: 0, count: frameCount)
        renderNote(track: track, trackIndex: trackIndex, tone: tone,
                   pitch: pitch + transpose, note: note, startSeconds: 0.01,
                   beatSeconds: 0.9, into: &dry, sampleRate: sampleRate,
                   options: options, session: nil)
        let wet = applyEffects(dry, tone: tone,
                               sampleRate: sampleRate).output
        var mix = [Float](repeating: 0, count: frameCount * 2)
        for frame in 0..<frameCount {
            let sample = softCeiling(
                wet[frame] * Float(tone.gain) * 0.9)
            mix[frame * 2] = sample
            mix[frame * 2 + 1] = sample
        }
        var score = Score(tempo: 120)
        score.tracks = [track]
        return RenderedAudio(samples: mix, sampleRate: sampleRate,
                             musicalSeconds: 1.6, countInSeconds: 0,
                             startQuarter: 0, segments: [(0, 0, 4, 0, 1.6)],
                             score: score, speed: 1)
    }

    // MARK: Note rendering

    fileprivate static func renderNote(
        track: Track, trackIndex: Int,
        tone: ToneSettings, pitch: Int, note: Note,
        gainScale: Double = 1,
        startSeconds: Double, beatSeconds: Double,
        into buffer: inout [Float],
        sampleRate: Double,
        options: RenderOptions,
        session: RenderSession?,
        slideDelta: Double? = nil,
        fadeInSeconds: Double = 0) {
        // Negative startFrame is allowed: a note that began before the
        // render window still contributes its tail (mixVoice/mixSample
        // offset into the voice).
        let startFrame = Int(startSeconds * sampleRate)
        guard startFrame < buffer.count else { return }

        if track.isPercussion {
            // Real drum samples first (bundled MuldjordKit, GM pitch,
            // velocity layers); synth kit as fallback / synth mode.
            if tone.source != .synth,
               let provider = options.sampleProvider,
               let sample = provider.sample(
                    trackIndex: trackIndex, tone: tone, pitch: pitch,
                    note: note, isPercussion: true),
               !sample.samples.isEmpty {
                // gainScale carries the hairpin dynamics gain;
                // the synth-drum path below already applies it
                // via mixVoice, the sampled path used to drop it.
                mixSample(sample, pitch: pitch, note: note, tone: tone,
                          beatSeconds: beatSeconds, at: startFrame,
                          into: &buffer, sampleRate: sampleRate,
                          isPercussion: true, gainScale: gainScale)
                return
            }
            let key = "drum|\(pitch)|\(note.velocity / 16)"
            let makeVoice = {
                Voices.drum(sampleRate: sampleRate, pitch: pitch,
                            velocity: note.velocity)
            }
            let voice = session?.cachedVoice(key: key, make: makeVoice)
                ?? makeVoice()
            mixVoice(voice, at: startFrame, gain: Float(gainScale),
                     into: &buffer)
            return
        }

        // Sampled path (bundled / GP bank), synth fallback.
        // Harmonics take this path too: `pitch` already carries
        // the node offset, so the sample sounds at harmonic
        // pitch instead of the written pitch.
        if tone.source != .synth,
           !note.techniques.contains(.deadNote),
           let provider = options.sampleProvider,
           let sample = provider.sample(trackIndex: trackIndex, tone: tone,
                                        pitch: pitch, note: note,
                                        isPercussion: false),
           !sample.samples.isEmpty {
            mixSample(sample, pitch: pitch, note: note, tone: tone,
                      beatSeconds: beatSeconds, at: startFrame,
                      into: &buffer, sampleRate: sampleRate,
                      gainScale: gainScale, slideDelta: slideDelta,
                      fadeInSeconds: fadeInSeconds,
                      a4Reference: options.a4Reference)
            mixAttackBurst(note: note, at: startFrame,
                           gain: Float(gainScale), into: &buffer,
                           sampleRate: sampleRate)
            return
        }

        let velocityBucket = note.velocity / 16
        let beatBucket = Int(min(4, beatSeconds) * 4)
        let key = "\(tone.kind.rawValue)|\(pitch)|\(velocityBucket)|"
            + "\(note.techniques.rawValue)|\(Int(note.bendSemitones * 2))|"
            + "\(Int((note.bendOriginSemitones ?? 0) * 2))|"
            + "\(Int((note.bendDestinationSemitones ?? -1) * 2))|"
            + "\(note.slideType?.rawValue ?? "-")|"
            + "\(Int((slideDelta ?? 0) * 2))|"
            + "\(beatBucket)|\(Int(tone.brightness * 20))|"
            + "\(Int(tone.decay * 20))|\(Int(tone.drive * 20))|"
            + "\(note.string)|\(Int(options.a4Reference))"
        let makeVoice = {
            Voices.pluck(sampleRate: sampleRate, pitch: pitch, note: note,
                         tone: tone, beatSeconds: beatSeconds,
                         stringCount: track.stringCount,
                         slideDelta: slideDelta,
                         a4Reference: options.a4Reference)
        }
        let voice = session?.cachedVoice(key: key, make: makeVoice)
            ?? makeVoice()
        mixVoice(voice, at: startFrame, gain: Float(gainScale),
                 fadeInSeconds: fadeInSeconds,
                 sampleRate: sampleRate, into: &buffer)
        mixAttackBurst(note: note, at: startFrame,
                       gain: Float(gainScale), into: &buffer,
                       sampleRate: sampleRate)
    }

    /// Slap/pop/tap attack transient over the pitched note:
    /// slap is a low thump + noise, pop a bright snap, tap a
    /// short click. Without it those markings played as plain
    /// fingerstyle notes.
    private static func mixAttackBurst(note: Note, at startFrame: Int,
                                       gain: Float,
                                       into buffer: inout [Float],
                                       sampleRate: Double) {
        let kind: Technique? = note.techniques.contains(.slap)
            ? .slap : note.techniques.contains(.pop) ? .pop
            : note.techniques.contains(.tap) ? .tap : nil
        guard let kind else { return }
        let velocity = Double(note.velocity) / 127
        let seconds = kind == .slap ? 0.09 : kind == .pop ? 0.06 : 0.04
        let frames = Int(seconds * sampleRate)
        var rng = SeededRNG(seed: UInt64(9182 + note.string * 31))
        var lowpass = 0.0
        var previous = 0.0
        for frame in 0..<frames {
            let dest = startFrame + frame
            guard dest >= 0, dest < buffer.count else { continue }
            let time = Double(frame) / sampleRate
            let noise = rng.nextSigned()
            lowpass += 0.25 * (noise - lowpass)
            let value: Double
            switch kind {
            case .slap:
                value = (sin(2 * Double.pi * 92 * time) * 0.8
                    + lowpass * 0.9) * exp(-time * 55)
            case .pop:
                value = (noise - previous) * 0.55 * exp(-time * 80)
            default:
                value = (noise - lowpass) * 0.4 * exp(-time * 120)
            }
            previous = noise
            buffer[dest] += Float(value * 0.3 * velocity) * gain
        }
    }

    private static func mixVoice(_ voice: [Float], at startFrame: Int,
                                 gain: Float,
                                 fadeInSeconds: Double = 0,
                                 sampleRate: Double = 44100,
                                 into buffer: inout [Float]) {
        let skip = max(0, -startFrame)
        let destStart = max(0, startFrame)
        let frames = min(voice.count - skip, buffer.count - destStart)
        guard frames > 0 else { return }
        for index in 0..<frames {
            var factor = gain
            if fadeInSeconds > 0 {
                // Volume swell across the beat (GP fade-in).
                let phase = min(1, Double(skip + index)
                    / (fadeInSeconds * sampleRate))
                factor *= Float(pow(phase, 1.2))
            }
            buffer[destStart + index] += voice[skip + index] * factor
        }
    }

    private static func mixSample(_ sample: SampleBuffer, pitch: Int,
                                  note: Note, tone: ToneSettings,
                                  beatSeconds: Double, at startFrame: Int,
                                  into buffer: inout [Float],
                                  sampleRate: Double,
                                  isPercussion: Bool = false,
                                  gainScale: Double = 1,
                                  slideDelta: Double? = nil,
                                  fadeInSeconds: Double = 0,
                                  a4Reference: Double = 440) {
        let ratio = pow(2.0, (Double(pitch) - sample.rootPitch) / 12.0)
            * (a4Reference / 440) * sample.sampleRate / sampleRate
        let velocity = max(0.05, min(1, Double(note.velocity) / 127))
        // Velocity curve: exponent 1.35 widens the played
        // dynamic range to ~17 dB PPP...FFF (was ~9.6 dB at
        // 0.75, so pp and ff barely differed); the base gain
        // keeps MF at its previous level.
        var amplitude = (isPercussion ? 0.95 : 1.12)
            * pow(velocity, isPercussion ? 1.2 : 1.35)
            * pow(10, sample.gainDb / 20) * gainScale
        if note.techniques.contains(.harmonic) { amplitude *= 0.85 }
        if note.techniques.contains(.ghostNote) { amplitude *= 0.35 }
        // Accent boost stays modest: velocity already selects a
        // louder sample layer and scales amplitude, so the old flat
        // 1.18 triple-counted accented mf notes (Shine On m33).
        if note.techniques.contains(.heavyAccent) {
            amplitude *= 1.12
        } else if note.techniques.contains(.accentuated) {
            amplitude *= 1.08
        }
        // Peak ceiling, mirroring the synth voice normalize() cap:
        // RMS-normalized top layers must not spike past it.
        if !isPercussion, sample.peak > 0,
           amplitude * sample.peak > 0.55 {
            amplitude = 0.55 / sample.peak
        }
        if note.techniques.contains(.hammerOn)
            || note.techniques.contains(.pullOff) { amplitude *= 0.74 }

        var duration = Double(sample.samples.count) / sample.sampleRate
            / pow(2.0, (Double(pitch) - sample.rootPitch) / 12.0)
        if isPercussion {
            // Drums decay naturally (web triggerSampled).
        } else if note.techniques.contains(.harmonic) {
            duration = min(duration, beatSeconds * 1.2 + 0.3)
        } else if tone.kind == .mute || note.techniques.contains(.palmMute) {
            duration = min(duration, 0.3)
        } else if note.techniques.contains(.staccato) {
            duration = min(duration, max(0.16, beatSeconds * 0.7))
        } else if tone.kind.isSustained {
            // Sustained kinds stop with the note (+ release tail).
            let tail = (tone.kind == .choir || tone.kind == .strings)
                ? 0.35 : 0.2
            duration = min(duration, beatSeconds + tail)
        } else if tone.kind == .clean || tone.kind == .jazz
            || tone.kind == .crunch {
            duration = min(duration, max(beatSeconds * 1.35 + 0.18, 0.55)
                * max(0.5, tone.decay))
        } else if !note.techniques.contains(.letRing) {
            duration = min(duration, max(beatSeconds * 2.0 + 0.3, 0.9)
                * max(0.5, tone.decay))
        }
        let frames = Int(duration * sampleRate)
        let firstFrame = max(0, -startFrame)
        guard frames > firstFrame, startFrame + frames > 0 else { return }
        let release = min(isPercussion ? 0.05 : 0.16, duration * 0.35)

        // Velocity/brightness/pickup/string one-pole lowpass.
        let pickupFactor = isPercussion ? 1.0
            : tone.pickup == .neck ? 0.62
            : tone.pickup == .bridge ? 1.25 : 1.0
        let stringDark = isPercussion ? 1.0
            : max(0.72, 1.08 - Double(max(0, note.string - 1)) * 0.07)
        let cutoff = isPercussion ? 18000 : max(700, min(15000,
            (1800 + 9200 * tone.brightness)
                * (0.32 + 0.68 * pow(velocity, 1.4))
                * pickupFactor * stringDark))
        let coefficient = 1 - exp(-2 * Double.pi * cutoff / sampleRate)

        let extraDrive: Double = {
            if isPercussion { return 0 }
            switch tone.kind {
            case .lead: return max(0, tone.drive - 0.8)
            case .crunch: return max(0, tone.drive - 0.45)
            default: return tone.drive
            }
        }()

        let pitchModulated = !isPercussion
            && (note.techniques.contains(.bend)
                || note.techniques.contains(.slide)
                || (note.techniques.contains(.vibrato)
                    && !tone.kind.isSustained))
        let driveGain = 1 + extraDrive * 5
        let driveNorm = tanh(driveGain * 0.6)
        let applyDrive = extraDrive > 0.03
            && (tone.kind == .clean || tone.kind == .jazz
                || extraDrive > 0.1)
        var lowpass = 0.0
        var position = ratio * Double(firstFrame)
        let lastFrame = min(frames, buffer.count - startFrame)
        for frame in firstFrame..<lastFrame {
            let index = Int(position)
            if index >= sample.samples.count { break }
            let fraction = position - Double(index)
            let current = Double(sample.samples[index])
            let next = index + 1 < sample.samples.count
                ? Double(sample.samples[index + 1]) : current
            var value = current * (1 - fraction) + next * fraction

            // Bend / slide / vibrato as playback-rate modulation,
            // following the written curves (pre-bend origin,
            // release destination, slide kind/direction).
            let time = Double(frame) / sampleRate
            var semitones = 0.0
            if !isPercussion {
                let progress = beatSeconds > 0
                    ? time / beatSeconds : 1
                if note.techniques.contains(.bend) {
                    semitones += note.bendSemitones(
                        atProgress: progress)
                }
                if note.techniques.contains(.slide) {
                    semitones += note.slideSemitones(
                        atProgress: progress,
                        targetDelta: slideDelta)
                }
                if note.techniques.contains(.vibrato),
                   !tone.kind.isSustained, time > 0.16 {
                    semitones += 0.32 * min(1, (time - 0.16) / 0.25)
                        * sin(2 * Double.pi * 5.4 * (time - 0.16))
                }
            }
            // pow() per frame was a major render cost; only modulated
            // notes (bend/slide/vibrato) need it.
            position += pitchModulated
                ? ratio * pow(2.0, semitones / 12) : ratio

            lowpass += coefficient * (value - lowpass)
            value = lowpass
            if applyDrive {
                value = tanh(value * driveGain) / driveNorm * 0.6
            }
            var envelope = amplitude
            if fadeInSeconds > 0 {
                envelope *= pow(min(1, time / fadeInSeconds), 1.2)
            }
            // 3 ms raised-cosine attack: several bundled samples
            // peak inside the first millisecond, which reads as a
            // metronome tick at full gain; the fade keeps the pick
            // attack but removes the click edge.
            if !isPercussion, time < 0.003 {
                let phase = time / 0.003
                envelope *= 0.5 - 0.5 * cos(Double.pi * phase)
            }
            let remaining = duration - time
            if remaining < release {
                envelope *= max(0, remaining / release)
            }
            buffer[startFrame + frame] += Float(value * envelope)
        }
    }

    // MARK: Clicks / metronome

    fileprivate static func renderClick(into mix: inout [Float], frameCount: Int,
                                    startSeconds: Double, accent: Bool,
                                    sampleRate: Double,
                                    level: Double = 1) {
        let startFrame = Int(startSeconds * sampleRate)
        let frequency = accent ? 1568.0 : 1046.0
        // Negative startFrame: a click that began just before the
        // window still contributes its tail (skip into the click,
        // keeping its phase/envelope position).
        let frames = min(frameCount - startFrame, Int(0.05 * sampleRate))
        guard frames > max(0, -startFrame) else { return }
        for index in max(0, -startFrame)..<frames {
            let time = Double(index) / sampleRate
            let sample = Float(sin(2 * Double.pi * frequency * time)
                * 0.25 * level * exp(-time * 60))
            mix[(startFrame + index) * 2] += sample
            mix[(startFrame + index) * 2 + 1] += sample
        }
    }

    fileprivate static func renderMetronome(
        score: Score,
        segments: [(Double, Double, Double, Double, Double)],
        countInSeconds: Double, speed: Double,
        into mix: inout [Float], frameCount: Int, sampleRate: Double) {
        guard let firstTrack = score.tracks.first else { return }
        let starts = score.measureStartQuarters()
        for segment in segments {
            for (index, measure) in firstTrack.measures.enumerated() {
                let measureStart = starts[safe: index] ?? Double(index * 4)
                let quartersPerBeat = 4.0
                    / Double(max(1, measure.timeSignatureDenominator))
                for beat in 0..<measure.timeSignatureNumerator {
                    let quarter = measureStart + Double(beat) * quartersPerBeat
                    guard quarter >= segment.1,
                          quarter < segment.1 + segment.2 else { continue }
                    let seconds = countInSeconds + segment.3
                        + (score.seconds(atQuarter: quarter)
                            - score.seconds(atQuarter: segment.1)) / speed
                    // Compound meters (6/8, 9/8, 12/8) group in
                    // threes: strong accent on beat 1, medium on
                    // each dotted-quarter group, weak elsewhere.
                    let compound = measure.timeSignatureDenominator == 8
                        && measure.timeSignatureNumerator % 3 == 0
                        && measure.timeSignatureNumerator > 3
                    let accent = beat == 0
                    let level = accent ? 1.0
                        : compound && beat % 3 == 0 ? 0.75 : 0.5
                    renderClick(into: &mix, frameCount: frameCount,
                                startSeconds: seconds, accent: accent,
                                sampleRate: sampleRate, level: level)
                }
            }
        }
    }

    // MARK: Effects (chorus + feedback delay + Schroeder reverb)

    /// Delay/reverb line state at a window boundary. Carried
    /// across sequential windows so the next window needs no
    /// effect-warming preroll; `endFrame` (absolute performance
    /// frame) is the validity key -- a state is reused only for
    /// the window starting exactly there. Chorus is stateless
    /// given the dry preroll history and absolute LFO phase.
    fileprivate struct EffectState {
        var endFrame: Int
        var delayLine: [Float] = []
        var delayIndex = 0
        var delayLowpass: Float = 0
        var combLines: [[Float]] = []
        var combIndexes: [Int] = []
        var combLowpasses: [Float] = []
        var allpassLines: [[Float]] = []
        var allpassIndexes: [Int] = []
    }

    /// Applies the tone's chorus/delay/reverb to `dry`, processing
    /// from `startFrame` (frames before it are dry history for the
    /// chorus read, already accounted in `state`). With
    /// `processToEnd` the state advances through the whole buffer
    /// and is returned for the next sequential window; without it
    /// (one-note preview) only the sounding range plus a bounded
    /// tail is processed, as before.
    fileprivate static func applyEffects(
        _ dry: [Float], tone: ToneSettings, sampleRate: Double,
        startFrame: Int = 0, absoluteStartFrame: Int = 0,
        state incomingState: EffectState? = nil,
        processToEnd: Bool = false
    ) -> (output: [Float], state: EffectState?) {
        guard tone.chorus > 0.01 || tone.delayMix > 0.01
            || tone.reverb > 0.01 else { return (dry, nil) }
        var state = incomingState ?? EffectState(
            endFrame: absoluteStartFrame + dry.count)
        state.endFrame = absoluteStartFrame + dry.count
        // Only the sounding range needs processing when starting
        // from a zero state: sparse tracks (an organ that enters
        // at bar 100) skip silent spans, and effect tails get a
        // bounded decay extension. A carried state must process
        // from startFrame to the end regardless: its tail sounds
        // into silence and the state must advance past it.
        var first = -1
        var last = -1
        for index in startFrame..<dry.count where dry[index] != 0 {
            if first < 0 { first = index }
            last = index
        }
        if incomingState == nil, first < 0 {
            // Silent buffer, zero state: nothing to process, but
            // the returned state still marks the window end so
            // the next window counts as sequential.
            return (dry, state)
        }
        let tailSeconds = tone.reverb > 0.01 ? 1.1
            : tone.delayMix > 0.01 ? tone.delayTime * 4 + 0.1 : 0.05
        let rangeStart = incomingState != nil ? startFrame : first
        let rangeEnd = processToEnd ? dry.count
            : min(dry.count,
                  last + Int(tailSeconds * sampleRate) + 1)
        var output = dry
        if tone.chorus > 0.01 {
            let baseDelay = Int(0.012 * sampleRate)
            let depth = 0.004 * sampleRate
            let mixAmount = Float(tone.chorus) * 0.5
            for index in rangeStart..<rangeEnd {
                // Absolute LFO phase: continuous across windows
                // instead of restarting at each chunk boundary.
                let modulated = Double(baseDelay)
                    + depth * sin(2 * Double.pi * 0.6
                        * Double(absoluteStartFrame + index)
                        / sampleRate)
                let read = index - Int(modulated)
                if read >= 0 {
                    output[index] += dry[read] * mixAmount
                }
            }
        }
        if tone.delayMix > 0.01 {
            let delayFrames = max(1, Int(tone.delayTime * sampleRate))
            if state.delayLine.count != delayFrames {
                state.delayLine = [Float](
                    repeating: 0, count: delayFrames)
                state.delayIndex = 0
                state.delayLowpass = 0
            }
            for frame in rangeStart..<rangeEnd {
                let delayed = state.delayLine[state.delayIndex]
                state.delayLowpass += 0.35
                    * (delayed - state.delayLowpass)
                state.delayLine[state.delayIndex] = dry[frame]
                    + state.delayLowpass * 0.35
                output[frame] += state.delayLowpass
                    * Float(tone.delayMix)
                state.delayIndex += 1
                if state.delayIndex == delayFrames {
                    state.delayIndex = 0
                }
            }
        }
        if tone.reverb > 0.01 {
            let wet = schroederReverb(dry, rangeStart: rangeStart,
                                      rangeEnd: rangeEnd,
                                      sampleRate: sampleRate,
                                      state: &state)
            let amount = Float(tone.reverb)
            for index in rangeStart..<rangeEnd {
                output[index] += wet[index] * amount
            }
        }
        return (output, state)
    }

    /// 6 delay-line passes over the sounding range per track
    /// per chunk (top render-thread DSP in the 2026-12-31
    /// sample). Index wrap is a compare, not a modulo: integer
    /// division per frame x 6 passes x 16 tracks was pure waste
    /// and the sequence is identical. Line state lives in
    /// `state` so sequential windows continue the reverb instead
    /// of re-warming it from a preroll.
    private static func schroederReverb(_ input: [Float],
                                        rangeStart: Int, rangeEnd: Int,
                                        sampleRate: Double,
                                        state: inout EffectState)
        -> [Float] {
        let combTimes = [0.0297, 0.0371, 0.0411, 0.0437]
        let allpassTimes = [0.005, 0.0017]
        let combLengths = combTimes.map {
            max(1, Int($0 * sampleRate))
        }
        let allpassLengths = allpassTimes.map {
            max(1, Int($0 * sampleRate))
        }
        if state.combLines.map(\.count) != combLengths
            || state.allpassLines.map(\.count) != allpassLengths {
            state.combLines = combLengths.map {
                [Float](repeating: 0, count: $0)
            }
            state.combIndexes = [Int](repeating: 0, count: 4)
            state.combLowpasses = [Float](repeating: 0, count: 4)
            state.allpassLines = allpassLengths.map {
                [Float](repeating: 0, count: $0)
            }
            state.allpassIndexes = [Int](repeating: 0, count: 2)
        }
        var output = [Float](repeating: 0, count: input.count)
        for comb in combTimes.indices {
            let length = combLengths[comb]
            for frame in rangeStart..<rangeEnd {
                let index = state.combIndexes[comb]
                let delayed = state.combLines[comb][index]
                state.combLowpasses[comb] += 0.25
                    * (delayed - state.combLowpasses[comb])
                state.combLines[comb][index] = input[frame] * 0.25
                    + state.combLowpasses[comb] * 0.78
                output[frame] += delayed * 0.25
                state.combIndexes[comb] = index + 1 == length
                    ? 0 : index + 1
            }
        }
        for allpass in allpassTimes.indices {
            let length = allpassLengths[allpass]
            for frame in rangeStart..<rangeEnd {
                let index = state.allpassIndexes[allpass]
                let delayed = state.allpassLines[allpass][index]
                let value = output[frame] + delayed * 0.5
                state.allpassLines[allpass][index] = value
                output[frame] = delayed - value * 0.5
                state.allpassIndexes[allpass] = index + 1 == length
                    ? 0 : index + 1
            }
        }
        return output
    }
}

// MARK: - Synthesized voices (ported from the web synth core)

enum Voices {
    static func pluck(sampleRate: Double, pitch: Int, note: Note,
                      tone: ToneSettings, beatSeconds: Double,
                      stringCount: Int,
                      slideDelta: Double? = nil,
                      a4Reference: Double = 440) -> [Float] {
        let kind = tone.kind
        let velocity = max(0.05, min(1, Double(note.velocity) / 127))
        // Same 1.35 velocity curve as the sampled path; base
        // keeps MF level unchanged (see mixSample).
        var amplitude = 0.78 * pow(velocity, 1.35)
        if note.techniques.contains(.harmonic) { amplitude *= 0.85 }
        if note.techniques.contains(.ghostNote) { amplitude *= 0.32 }
        if note.techniques.contains(.heavyAccent) {
            amplitude *= 1.14
        } else if note.techniques.contains(.accentuated) {
            amplitude *= 1.09
        }
        if note.techniques.contains(.hammerOn)
            || note.techniques.contains(.pullOff) { amplitude *= 0.72 }

        if note.techniques.contains(.deadNote) {
            let frames = Int(0.11 * sampleRate)
            var out = [Float](repeating: 0, count: frames)
            var rng = SeededRNG(seed: UInt64(1234 + pitch * 7))
            var lowpass = 0.0
            for index in 0..<frames {
                lowpass += 0.18 * (rng.nextSigned() - lowpass)
                out[index] = Float(lowpass * amplitude
                    * exp(-Double(index) / (0.018 * sampleRate)))
            }
            return Biquad.run(out, filters: [(.highpass, 180, 0.7, 0)],
                              sampleRate: sampleRate)
        }

        let frequency = a4Reference * pow(2, Double(pitch - 69) / 12)
        if kind.isSustained {
            return sustained(sampleRate: sampleRate, frequency: frequency,
                             note: note, tone: tone,
                             beatSeconds: beatSeconds, amplitude: amplitude,
                             slideDelta: slideDelta)
        }
        if kind == .piano || kind == .epiano || kind == .vibraphone {
            return piano(sampleRate: sampleRate, frequency: frequency,
                         tone: tone, beatSeconds: beatSeconds,
                         amplitude: amplitude)
        }
        return string(sampleRate: sampleRate, frequency: frequency,
                      pitch: pitch, note: note, tone: tone,
                      beatSeconds: beatSeconds, amplitude: amplitude,
                      stringCount: stringCount, slideDelta: slideDelta)
    }

    private static func loudnessTarget(kind: ToneKind) -> Double {
        switch kind {
        case .acoustic: return 0.052
        case .clean: return 0.072
        case .nylon: return 0.062
        case .crunch: return 0.098
        case .lead: return 0.092
        case .bass: return 0.072
        case .piano, .epiano: return 0.042
        case .mute: return 0.04
        case .strings: return 0.03
        case .voice: return 0.033
        case .choir: return 0.03
        case .flute: return 0.03
        case .brass: return 0.036
        case .sax: return 0.036
        case .organ: return 0.032
        case .jazz: return 0.068
        case .vibraphone: return 0.04
        case .pad: return 0.03
        case .synthLead: return 0.04
        case .drums: return 0.06
        }
    }

    private static func normalize(_ buffer: [Float], kind: ToneKind,
                                  amplitude: Double,
                                  sampleRate: Double) -> [Float] {
        var out = buffer
        let take = min(out.count, Int(0.6 * sampleRate))
        var sum = 0.0
        var peak = 0.0
        for index in 0..<take { sum += Double(out[index] * out[index]) }
        for value in out { peak = max(peak, Double(abs(value))) }
        let rms = sqrt(sum / Double(max(1, take)))
        let target = loudnessTarget(kind: kind) * (amplitude / 0.62)
        var scale = rms > 1e-9 ? target / rms : 1
        scale = max(0.05, min(2.6, scale))
        if peak * scale > 0.6 { scale = 0.6 / max(peak, 1e-9) }
        let fade = min(out.count, Int(0.012 * sampleRate))
        for index in out.indices {
            out[index] *= Float(scale)
            if index > out.count - fade, fade > 0 {
                out[index] *= Float(out.count - index) / Float(fade)
            }
        }
        return out
    }

    private static func sustained(sampleRate: Double, frequency: Double,
                                  note: Note, tone: ToneSettings,
                                  beatSeconds: Double,
                                  amplitude: Double,
                                  slideDelta: Double? = nil) -> [Float] {
        let kind = tone.kind
        let release = (kind == .choir || kind == .strings || kind == .pad)
            ? 0.35 : 0.18
        let seconds = max(0.35, min(6, beatSeconds * 1.12 + release))
        let frames = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: frames)
        let attack: Double = {
            switch kind {
            case .voice: return 0.06
            case .choir: return 0.22
            case .strings: return 0.09
            case .flute: return 0.05
            case .brass: return 0.045
            case .sax: return 0.04
            case .pad: return 0.35
            case .synthLead: return 0.015
            default: return 0.02
            }
        }()
        let vibratoRate = kind == .voice ? 5.2 : kind == .flute ? 4.8 : 5.6
        let vibratoDepth: Double = {
            switch kind {
            case .organ: return 0
            case .choir: return 0.06
            case .brass: return 0.05
            case .sax: return 0.10
            case .pad: return 0.04
            case .synthLead: return 0.12
            default: return 0.14
            }
        }()
        let detunes: [Double] = kind == .strings ? [-7, 0, 6]
            : kind == .choir ? [-9, -3, 4, 10]
            : kind == .pad ? [-8, -3, 3, 8]
            : kind == .organ ? [0] : [0, 2.5]
        func harmonicAmp(_ harmonic: Int) -> Double {
            switch kind {
            case .flute:
                return harmonic == 1 ? 1 : harmonic == 2 ? 0.28
                    : harmonic == 3 ? 0.06 : 0.015
            case .voice:
                return pow(1 / Double(harmonic), 0.7)
                    * (harmonic == 2 ? 1.15 : 1)
            case .choir: return pow(1 / Double(harmonic), 1.15)
            case .strings: return pow(1 / Double(harmonic), 0.95)
            case .brass:
                return pow(1 / Double(harmonic), 0.45)
                    * (harmonic <= 4 ? 1 : 0.6)
            case .sax:
                return pow(1 / Double(harmonic), 0.6)
                    * (harmonic % 2 == 1 ? 1 : 0.55)
            case .pad:
                return pow(1 / Double(harmonic), 1.3)
            case .synthLead:
                return pow(1 / Double(harmonic), 0.8)
            default:
                let drawbars = [0.0, 1, 0.55, 0.32, 0.2, 0.12, 0.07]
                return harmonic < drawbars.count ? drawbars[harmonic] : 0.03
            }
        }
        let maxHarmonic = kind == .flute ? 4 : 14
        let tableSize = 2048
        var wave = [Double](repeating: 0, count: tableSize)
        for index in 0..<tableSize {
            var value = 0.0
            for harmonic in 1...maxHarmonic {
                value += harmonicAmp(harmonic)
                    * sin(2 * Double.pi * Double(harmonic * index)
                        / Double(tableSize))
            }
            wave[index] = value
        }
        var phases = [Double](repeating: 0, count: detunes.count)
        var rng = SeededRNG(seed: UInt64(60606 + Int(frequency) * 17))
        var noiseLowpass = 0.0
        let releaseStart = max(attack, seconds - release)
        var envelope = 0.0
        var currentFrequency = frequency
        for frame in 0..<frames {
            let time = Double(frame) / sampleRate
            if frame % 32 == 0 {
                envelope = time < attack
                    ? 0.5 - 0.5 * cos(Double.pi * time / attack)
                    : time > releaseStart
                        ? max(0, 1 - (time - releaseStart) / release) : 1
                envelope *= 0.82 + 0.18 * exp(-time * 2.2)
                let vibrato = time > 0.18
                    ? vibratoDepth * min(1, (time - 0.18) / 0.3)
                        * sin(2 * Double.pi * vibratoRate * (time - 0.18))
                    : 0
                let progress = beatSeconds > 0
                    ? time / beatSeconds : 1
                var bend = 0.0
                if note.techniques.contains(.bend) {
                    bend += note.bendSemitones(atProgress: progress)
                }
                if note.techniques.contains(.slide) {
                    bend += note.slideSemitones(
                        atProgress: progress, targetDelta: slideDelta)
                }
                currentFrequency = frequency * pow(2, (vibrato + bend) / 12)
            }
            var value = 0.0
            for index in detunes.indices {
                let detuned = currentFrequency
                    * pow(2, detunes[index] / 1200)
                phases[index] += detuned * Double(tableSize) / sampleRate
                if phases[index] >= Double(tableSize) {
                    phases[index] -= Double(tableSize)
                }
                let base = Int(phases[index]) % tableSize
                let fraction = phases[index] - floor(phases[index])
                value += wave[base] * (1 - fraction)
                    + wave[(base + 1) % tableSize] * fraction
            }
            value /= Double(detunes.count)
            if kind == .brass || kind == .sax {
                value *= 0.55 + 0.45 * min(1, time * 3.2)
            }
            noiseLowpass += 0.22 * (rng.nextSigned() - noiseLowpass)
            let noiseAmount: Double = {
                switch kind {
                case .flute: return 0.1
                case .sax: return 0.05
                case .voice: return 0.045
                case .strings: return 0.05
                case .choir: return 0.02
                default: return 0.012
                }
            }()
            value += (rng.nextSigned() - noiseLowpass) * noiseAmount
                * min(1, time / 0.05)
            out[frame] = Float(value * envelope)
        }
        let filtered: [Float]
        switch kind {
        case .voice:
            filtered = Biquad.run(out, filters: [
                (.peaking, 730, 1.1, 4), (.peaking, 1090, 1.4, 2.5),
                (.peaking, 2440, 1.8, 1.5), (.highpass, 90, 0.7, 0),
                (.lowpass, 6800, 0.7, 0)], sampleRate: sampleRate)
        case .choir:
            filtered = Biquad.run(out, filters: [
                (.peaking, 650, 1.0, 3), (.peaking, 1080, 1.3, 2),
                (.highpass, 90, 0.7, 0), (.lowpass, 5200, 0.7, 0)],
                sampleRate: sampleRate)
        case .strings:
            filtered = Biquad.run(out, filters: [
                (.peaking, 420, 1.2, 2), (.peaking, 2600, 1.6, 2),
                (.highpass, 70, 0.7, 0), (.lowpass, 7600, 0.7, 0)],
                sampleRate: sampleRate)
        case .flute:
            filtered = Biquad.run(out, filters: [
                (.highpass, 180, 0.7, 0), (.lowpass, 6200, 0.7, 0)],
                sampleRate: sampleRate)
        case .sax:
            filtered = Biquad.run(out, filters: [
                (.peaking, 900, 1.0, 2.5), (.peaking, 2400, 1.5, 2),
                (.highpass, 70, 0.7, 0), (.lowpass, 5200, 0.7, 0)],
                sampleRate: sampleRate)
        case .brass:
            filtered = Biquad.run(out, filters: [
                (.peaking, 1100, 1.0, 2.5), (.highpass, 65, 0.7, 0),
                (.lowpass, 4800 + 2600 * tone.brightness, 0.7, 0)],
                sampleRate: sampleRate)
        default:
            filtered = Biquad.run(out, filters: [
                (.highpass, 55, 0.7, 0), (.lowpass, 5600, 0.7, 0)],
                sampleRate: sampleRate)
        }
        return normalize(filtered, kind: kind, amplitude: amplitude,
                         sampleRate: sampleRate)
    }

    private static func piano(sampleRate: Double, frequency: Double,
                              tone: ToneSettings, beatSeconds: Double,
                              amplitude: Double) -> [Float] {
        let seconds = min(4, max(beatSeconds * 2.2,
                                 2.4 * tone.decay * pow(110 / frequency, 0.25)))
        let frames = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: frames)
        let bright = 0.35 + 0.65 * tone.brightness
        for harmonic in 1...12 {
            let harmonicFrequency = frequency * Double(harmonic)
                * sqrt(1 + 0.00025 * Double(harmonic * harmonic))
            if harmonicFrequency > 9000 { break }
            let amp = pow(1 / Double(harmonic), 0.55)
                * pow(bright, Double(harmonic) * 0.4)
            let tau = seconds / (1.4 + Double(harmonic) * 0.35)
            for frame in 0..<frames {
                let time = Double(frame) / sampleRate
                out[frame] += Float(amp
                    * sin(2 * Double.pi * harmonicFrequency * time)
                    * exp(-time / tau))
            }
        }
        var rng = SeededRNG(seed: UInt64(4242 + Int(frequency) * 13))
        var lowpass = 0.0
        let hammerFrames = min(frames, Int(0.03 * sampleRate))
        for frame in 0..<hammerFrames {
            let time = Double(frame) / sampleRate
            lowpass += 0.35 * (rng.nextSigned() - lowpass)
            out[frame] += Float(lowpass * 0.55 * exp(-time / 0.006))
        }
        let filtered = Biquad.run(out, filters: [
            (.highpass, 45, 0.7, 0), (.peaking, 240, 1.1, 2.5),
            (.peaking, 3200, 1.4, 1.5), (.lowpass, 9200, 0.7, 0)],
            sampleRate: sampleRate)
        return normalize(filtered, kind: .piano, amplitude: amplitude,
                         sampleRate: sampleRate)
    }

    private static func string(sampleRate: Double, frequency: Double,
                               pitch: Int, note: Note, tone: ToneSettings,
                               beatSeconds: Double, amplitude: Double,
                               stringCount: Int,
                               slideDelta: Double? = nil) -> [Float] {
        let kind = tone.kind
        let effectiveBrightness = kind == .bass
            ? 0.10 + 0.34 * max(0, min(1, tone.brightness)) : tone.brightness
        let stringPosition = stringCount > 1
            ? Double(note.string - 1) / Double(stringCount - 1) : 0.5
        var decayScale = tone.decay
        if note.techniques.contains(.palmMute) || kind == .mute {
            decayScale *= 0.16
        }
        if note.techniques.contains(.staccato) { decayScale *= 0.42 }
        if note.techniques.contains(.letRing) { decayScale *= 1.7 }
        if note.techniques.contains(.harmonic) { decayScale *= 0.8 }
        let baseT60: Double = {
            switch kind {
            case .bass: return 1.55
            case .nylon: return 1.7
            case .lead: return 1.85
            case .clean, .jazz: return 1.5
            case .crunch: return 1.4
            case .mute: return 1.2
            default: return 2.0
            }
        }()
        var t60 = baseT60 * decayScale * pow(110 / frequency, 0.32)
            * (1 + 0.25 * stringPosition)
        t60 = max(0.12, min(5, t60))
        let seconds: Double = {
            if kind == .clean || kind == .jazz || kind == .crunch
                || kind == .mute {
                return min(1.7, max(beatSeconds * 1.3 + 0.15,
                                    min(t60 * 0.75, 1.15)))
            }
            return min(2.4, max(beatSeconds * 1.8, min(t60 * 0.8, 2.0)))
        }()
        let frames = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: frames)

        let beta = kind == .nylon ? 0.22 : kind == .bass ? 0.30 : 0.13
        let pickCoefficient = kind == .nylon ? 0.3
            : kind == .bass ? 0.035 + 0.16 * effectiveBrightness
            : 0.42 + 0.45 * tone.brightness

        struct Line {
            var samples: [Double]
            var index: Double = 0
            var previous: Double = 0
            var allpassX: Double = 0
            var allpassY: Double = 0
        }
        func makeLine(detuneCents: Double, seed: UInt64) -> Line {
            let detuned = frequency * pow(2, detuneCents / 1200)
            let length = max(2, Int((sampleRate / detuned).rounded()))
            var rng = SeededRNG(seed: seed)
            var raw = [Double](repeating: 0, count: length)
            var lowpass = 0.0
            for index in 0..<length {
                lowpass += pickCoefficient * (rng.nextSigned() - lowpass)
                raw[index] = lowpass
            }
            let combDelay = max(1, Int((beta * Double(length)).rounded()))
            var line = [Double](repeating: 0, count: length)
            var energy = 0.0
            for index in 0..<length {
                line[index] = raw[index]
                    - 0.72 * raw[(index - combDelay + length) % length]
                energy += line[index] * line[index]
            }
            let norm = 1 / sqrt(energy / Double(length) + 1e-9)
            for index in 0..<length { line[index] *= norm * 0.5 }
            return Line(samples: line)
        }
        var lines = [
            makeLine(detuneCents: 0,
                     seed: UInt64(9871 + pitch * 131 + note.string * 17)),
            makeLine(detuneCents: 2.2 + 2 * stringPosition,
                     seed: UInt64(5431 + pitch * 57)),
        ]
        let weights = [0.72, 0.28]
        let damping = max(0.08, min(0.5,
            0.31 - 0.22 * effectiveBrightness + 0.10 * stringPosition
                + 0.10 * min(1, max(0, Double(pitch - 55) / 30))
                + (kind == .nylon ? 0.10 : 0)
                + (kind == .bass ? 0.30 : 0)))
        let rho = exp(-6.908 / (frequency * t60))
        let allpassCoefficient = 0.12 + 0.25 * stringPosition
        let bending = note.techniques.contains(.bend)
        let slide = note.techniques.contains(.slide)
        let vibrato = note.techniques.contains(.vibrato)
        var rate = 1.0
        for frame in 0..<frames {
            if (bending || slide || vibrato), frame % 32 == 0 {
                let time = Double(frame) / sampleRate
                let progress = beatSeconds > 0
                    ? time / beatSeconds : 1
                var semitones = 0.0
                if bending {
                    semitones += note.bendSemitones(
                        atProgress: progress)
                }
                if slide {
                    semitones += note.slideSemitones(
                        atProgress: progress, targetDelta: slideDelta)
                }
                if vibrato, time > 0.16 {
                    semitones += 0.32 * min(1, (time - 0.16) / 0.25)
                        * sin(2 * Double.pi * 5.4 * (time - 0.16))
                }
                rate = pow(2, semitones / 12)
            }
            var sample = 0.0
            for lineIndex in lines.indices {
                var line = lines[lineIndex]
                let length = line.samples.count
                let base = Int(line.index) % length
                let fraction = line.index - floor(line.index)
                let value = line.samples[base] * (1 - fraction)
                    + line.samples[(base + 1) % length] * fraction
                sample += weights[lineIndex] * value
                var feedback = rho * ((1 - damping) * value
                    + damping * line.previous)
                let allpass = allpassCoefficient * feedback + line.allpassX
                    - allpassCoefficient * line.allpassY
                line.allpassX = feedback
                line.allpassY = allpass
                feedback = allpass
                line.samples[(base + length - 1) % length] = feedback
                line.previous = value
                line.index += rate
                if line.index >= Double(length) {
                    line.index -= Double(length)
                }
                lines[lineIndex] = line
            }
            out[frame] = Float(sample)
        }

        if kind == .bass {
            var rng = SeededRNG(seed: UInt64(31337 + pitch * 29))
            var noise1 = 0.0
            var noise2 = 0.0
            for frame in 0..<frames {
                let time = Double(frame) / sampleRate
                var value = Double(out[frame]) * 0.30
                value += 1.40 * sin(2 * Double.pi * frequency * time)
                    * exp(-time / (t60 * 0.62))
                value += 0.34 * sin(4 * Double.pi * frequency * time + 0.4)
                    * exp(-time / (t60 * 0.30))
                value += 0.08 * sin(6 * Double.pi * frequency * time + 0.9)
                    * exp(-time / (t60 * 0.14))
                noise1 += 0.045 * (rng.nextSigned() - noise1)
                value += noise1 * 1.5 * exp(-time / 0.045)
                noise2 += 0.5 * (rng.nextSigned() - noise2)
                value += (rng.nextSigned() - noise2) * 0.05
                    * exp(-time / 0.012)
                out[frame] = Float(tanh(value * 1.15) / 1.15)
            }
        }
        if kind == .acoustic || kind == .clean || kind == .jazz
            || kind == .nylon {
            let fundamental = kind == .nylon ? 0.03
                : kind == .acoustic ? 0.045 : 0.022
            for frame in 0..<frames {
                let time = Double(frame) / sampleRate
                out[frame] += Float(fundamental
                    * sin(2 * Double.pi * frequency * time)
                    * exp(-time / (t60 * 0.45))
                    + fundamental * 0.35
                    * sin(4 * Double.pi * frequency * time + 0.3)
                    * exp(-time / (t60 * 0.22)))
            }
        }
        if kind != .bass {
            var rng = SeededRNG(seed: UInt64(24680 + pitch * 41
                + note.string * 7))
            let pickAmplitude = kind == .nylon ? 0.06
                : kind == .mute ? 0.10 : kind == .acoustic ? 0.17 : 0.23
            var previousNoise = 0.0
            var lowpassNoise = 0.0
            let pickFrames = min(frames, Int(0.035 * sampleRate))
            for frame in 0..<pickFrames {
                let time = Double(frame) / sampleRate
                let noise = rng.nextSigned()
                let highpass = noise - previousNoise
                previousNoise = noise
                lowpassNoise += 0.25 * (noise - lowpassNoise)
                out[frame] += Float(highpass * pickAmplitude
                    * exp(-time / 0.005)
                    + (noise - lowpassNoise) * pickAmplitude * 0.35
                    * exp(-time / 0.014))
            }
        }

        var filtered: [Float]
        if kind == .acoustic || kind == .nylon {
            filtered = Biquad.run(out, filters: [
                (.peaking, kind == .nylon ? 92 : 98, 2.2, 3.5),
                (.peaking, 185, 2.5, 2.5),
                (.peaking, 420, 1.6, 1.5),
                (.peaking, kind == .nylon ? 1800 : 3200, 1.2,
                 kind == .nylon ? -2 : 1.5),
                (.lowpass, kind == .nylon ? 6000 : 9000, 0.7, 0),
                (.highpass, 62, 0.7, 0)], sampleRate: sampleRate)
        } else if kind == .bass {
            filtered = Biquad.run(out, filters: [
                (.highpass, 34, 0.7, 0), (.peaking, 88, 1.0, 3.2),
                (.peaking, 240, 1.2, 1.6), (.peaking, 850, 1.4, -2.5),
                (.lowpass, 950 + 2600 * effectiveBrightness, 0.7, 0)],
                sampleRate: sampleRate)
        } else {
            filtered = Biquad.run(out, filters: [
                (.highpass, 78, 0.7, 0), (.peaking, 750, 1.0, 1.8),
                (.peaking, 2400, 1.4, 3.0),
                (.lowpass, 4800 + 2400 * tone.brightness, 0.8, 0)],
                sampleRate: sampleRate)
        }

        let drive = tone.drive
        if drive > 0.15 {
            filtered = Biquad.run(filtered, filters: [
                (.highpass, 110 + 140 * drive, 0.7, 0),
                (.peaking, 900, 1.0, 2 * drive)], sampleRate: sampleRate)
            let stages = drive > 0.55 ? 3 : 2
            for stage in 0..<stages {
                let gain = 1 + drive * (stage == 0 ? 7 : 4.5)
                let norm = tanh(gain * 0.42)
                for index in filtered.indices {
                    filtered[index] = Float(
                        tanh(Double(filtered[index]) * gain) / norm * 0.42)
                }
                filtered = Biquad.run(filtered, filters: [
                    (.lowpass, 6800 - 2600 * drive, 0.7, 0)],
                    sampleRate: sampleRate)
            }
            filtered = Biquad.run(filtered, filters: [
                (.peaking, 3200, 1.6, -3 * drive),
                (.lowpass, 5200, 0.8, 0)], sampleRate: sampleRate)
        } else if kind == .clean || kind == .jazz {
            let gain = 1.35 + drive * 2.2
            for index in filtered.indices {
                filtered[index] = Float(
                    tanh(Double(filtered[index]) * gain) / gain * 1.18)
            }
        }
        return normalize(filtered, kind: kind, amplitude: amplitude,
                         sampleRate: sampleRate)
    }

    static func drum(sampleRate: Double, pitch: Int, velocity: Int) -> [Float] {
        let amplitude = pow(max(0.05, Double(velocity) / 127), 1.2)
        var rng = SeededRNG(seed: UInt64(777 + pitch * 31))
        let seconds: Double = {
            switch pitch {
            case 35, 36: return 0.32
            case 38, 40: return 0.22
            case 42, 44: return 0.07
            case 46: return 0.42
            case 54: return 0.28
            case 39: return 0.25
            case 37: return 0.09
            case 56: return 0.45
            case 49...57: return 0.9
            default: return 0.4
            }
        }()
        let frames = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: frames)
        var highpassState = 0.0
        var previousNoise = 0.0
        var lowpass = 0.0
        var phase = 0.0
        func noiseHighpass(_ noise: Double, _ coefficient: Double) -> Double {
            highpassState = coefficient
                * (highpassState + noise - previousNoise)
            previousNoise = noise
            return highpassState
        }
        for frame in 0..<frames {
            let time = Double(frame) / sampleRate
            let noise = rng.nextSigned()
            var value = 0.0
            switch pitch {
            case 35, 36:
                let frequency = 44 + 105 * exp(-time * 38)
                phase += 2 * Double.pi * frequency / sampleRate
                value = sin(phase) * exp(-time * 8.5)
                    + noiseHighpass(noise, 0.6) * 0.65 * exp(-time * 110)
            case 38, 40:
                lowpass += 0.35 * (noise - lowpass)
                value = sin(2 * Double.pi * 185 * time) * 0.95
                    * exp(-time * 30)
                    + sin(2 * Double.pi * 330 * time) * 0.4
                    * exp(-time * 44)
                    + (noise - lowpass) * 0.5 * exp(-time * 24)
                    + noiseHighpass(noise, 0.75) * 0.18 * exp(-time * 90)
            case 41, 43, 45, 47, 48, 50:
                let base = 62 + Double(pitch - 41) * 8.5
                phase += 2 * Double.pi * (base + 34 * exp(-time * 22))
                    / sampleRate
                value = sin(phase) * exp(-time * 7.5)
                    + noiseHighpass(noise, 0.5) * 0.18 * exp(-time * 70)
            case 42, 44, 46:
                let metal = sin(2 * Double.pi * 6230 * time)
                    + sin(2 * Double.pi * 8450 * time)
                    + sin(2 * Double.pi * 10170 * time)
                value = (noiseHighpass(noise, 0.92) * 0.8 + metal * 0.12)
                    * exp(-time * (pitch == 46 ? 11 : 85))
            case 54:
                let metal = sin(2 * Double.pi * 6800 * time)
                    + sin(2 * Double.pi * 9200 * time)
                    + sin(2 * Double.pi * 11800 * time)
                value = (noiseHighpass(noise, 0.9) * 0.55 + metal * 0.14)
                    * exp(-time * 16)
                    * (0.7 + 0.3 * sin(2 * Double.pi * 55 * time))
            case 39:
                lowpass += 0.18 * (noise - lowpass)
                let bursts = exp(-time * 55)
                    + 0.8 * exp(-abs(time - 0.018) * 160)
                    + 0.9 * exp(-abs(time - 0.036) * 90)
                value = (noise - lowpass) * 0.8 * bursts * exp(-time * 9)
            case 37:
                value = (sin(2 * Double.pi * 820 * time) * 0.7
                    + noiseHighpass(noise, 0.7) * 0.4) * exp(-time * 85)
            case 56:
                value = (sin(2 * Double.pi * 587 * time)
                    + 0.7 * sin(2 * Double.pi * 845 * time)) * 0.5
                    * exp(-time * 13)
            default:
                let metal = sin(2 * Double.pi * 5120 * time)
                    + sin(2 * Double.pi * 7340 * time)
                    + sin(2 * Double.pi * 9870 * time)
                value = (noiseHighpass(noise, 0.88) * 0.65 + metal * 0.1)
                    * exp(-time * 4.2)
            }
            out[frame] = Float(value * amplitude)
        }
        var filtered = Biquad.run(out, filters: [
            (.highpass, pitch == 35 || pitch == 36 ? 34 : 120, 0.7, 0)],
            sampleRate: sampleRate)
        let targetPeak: Double = {
            switch pitch {
            case 35, 36: return 0.85
            case 38, 40: return 0.75
            case 42, 44: return 0.34
            case 46: return 0.42
            case 54: return 0.4
            case 37: return 0.45
            case 41, 43, 45, 47, 48, 50: return 0.65
            default: return 0.5
            }
        }()
        var peak = 0.0
        for value in filtered { peak = max(peak, Double(abs(value))) }
        if peak > 1e-9 {
            let scale = Float(targetPeak * amplitude / peak)
            for index in filtered.indices { filtered[index] *= scale }
        }
        return filtered
    }
}

// MARK: - Biquad filters (RBJ cookbook)

enum Biquad {
    enum Kind { case lowpass, highpass, peaking, lowshelf, highshelf }

    static func run(_ input: [Float],
                    filters: [(Kind, Double, Double, Double)],
                    sampleRate: Double) -> [Float] {
        var data = input
        for (kind, frequency, q, gainDb) in filters {
            let omega = 2 * Double.pi * min(frequency, sampleRate * 0.45)
                / sampleRate
            let alpha = sin(omega) / (2 * max(0.1, q))
            let cosOmega = cos(omega)
            let a = pow(10, gainDb / 40)
            var b0 = 0.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0
            switch kind {
            case .lowpass:
                b0 = (1 - cosOmega) / 2
                b1 = 1 - cosOmega
                b2 = (1 - cosOmega) / 2
                a0 = 1 + alpha
                a1 = -2 * cosOmega
                a2 = 1 - alpha
            case .highpass:
                b0 = (1 + cosOmega) / 2
                b1 = -(1 + cosOmega)
                b2 = (1 + cosOmega) / 2
                a0 = 1 + alpha
                a1 = -2 * cosOmega
                a2 = 1 - alpha
            case .peaking:
                b0 = 1 + alpha * a
                b1 = -2 * cosOmega
                b2 = 1 - alpha * a
                a0 = 1 + alpha / a
                a1 = -2 * cosOmega
                a2 = 1 - alpha / a
            case .lowshelf:
                let root = 2 * sqrt(a) * alpha
                b0 = a * ((a + 1) - (a - 1) * cosOmega + root)
                b1 = 2 * a * ((a - 1) - (a + 1) * cosOmega)
                b2 = a * ((a + 1) - (a - 1) * cosOmega - root)
                a0 = (a + 1) + (a - 1) * cosOmega + root
                a1 = -2 * ((a - 1) + (a + 1) * cosOmega)
                a2 = (a + 1) + (a - 1) * cosOmega - root
            case .highshelf:
                let root = 2 * sqrt(a) * alpha
                b0 = a * ((a + 1) + (a - 1) * cosOmega + root)
                b1 = -2 * a * ((a - 1) + (a + 1) * cosOmega)
                b2 = a * ((a + 1) + (a - 1) * cosOmega - root)
                a0 = (a + 1) - (a - 1) * cosOmega + root
                a1 = 2 * ((a - 1) - (a + 1) * cosOmega)
                a2 = (a + 1) - (a - 1) * cosOmega - root
            }
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            for index in data.indices {
                let x = Double(data[index])
                let y = (b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2) / a0
                x2 = x1; x1 = x; y2 = y1; y1 = y
                data[index] = Float(y)
            }
        }
        return data
    }
}

struct SeededRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 1 : seed }
    mutating func nextSigned() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        let value = Double(state >> 11) / Double(1 << 53)
        return value * 2 - 1
    }
}

/// Autocorrelation pitch detection for the tuner (ported from web).
public enum PitchDetector: Sendable {
    public static func detect(samples: [Float], sampleRate: Double) -> Double? {
        let count = samples.count
        guard count > 512 else { return nil }
        var sum = 0.0
        for value in samples { sum += Double(value * value) }
        let rms = sqrt(sum / Double(count))
        if rms < 0.008 { return nil }
        let minLag = max(2, Int(sampleRate / 1000))
        let maxLag = min(count - 1, Int(ceil(sampleRate / 55)))
        guard maxLag > minLag else { return nil }
        var correlations = [Double](repeating: 0, count: maxLag + 1)
        var bestLag = -1
        var bestCorrelation = 0.0
        for lag in minLag...maxLag {
            var numerator = 0.0
            var energy1 = 0.0
            var energy2 = 0.0
            for index in 0..<(count - lag) {
                let a = Double(samples[index])
                let b = Double(samples[index + lag])
                numerator += a * b
                energy1 += a * a
                energy2 += b * b
            }
            let correlation = numerator / sqrt(energy1 * energy2 + 1e-12)
            correlations[lag] = correlation
            if correlation > bestCorrelation {
                bestCorrelation = correlation
                bestLag = lag
            }
        }
        guard bestLag > 0, bestCorrelation >= 0.72 else { return nil }
        // Avoid octave errors: first local peak near the best.
        if bestLag > minLag + 1 {
            for lag in (minLag + 1)..<bestLag {
                if correlations[lag] > correlations[lag - 1],
                   correlations[lag] >= correlations[lag + 1],
                   correlations[lag] > bestCorrelation * 0.92 {
                    bestLag = lag
                    break
                }
            }
        }
        var shift = 0.0
        if bestLag > minLag, bestLag < maxLag {
            let a = correlations[bestLag - 1]
            let b = correlations[bestLag]
            let c = correlations[bestLag + 1]
            let denominator = a - 2 * b + c
            if abs(denominator) > 1e-9 {
                shift = 0.5 * (a - c) / denominator
            }
        }
        return sampleRate / (Double(bestLag) + shift)
    }
}
