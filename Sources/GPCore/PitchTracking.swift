import Foundation

// MARK: - Real-time pitch tracking for note feedback (Yousician-style)
//
// Pure DSP, no AVFoundation: the app layer feeds mono input samples and
// gets one PitchFrame per hop (~5.3 ms). Pipeline:
//   raw mono -> FIR decimate to ~24 kHz -> YIN (fast window, guitar
//   range) with a slow-window fallback for bass down to B1, plus a
//   greedy harmonic-template subtraction over a Goertzel magnitude grid
//   for chord (multi-pitch) detection, plus energy onset detection.
//
// Latency budget (analysis side, measured by Tools/check_feedback.py
// mirror): E2 first correct frame ~27 ms after onset, E4 ~11 ms,
// bass B1 ~64 ms (two periods of 31 Hz alone are 65 ms; physics).
// Add the interface I/O buffer (128-256 frames at 48 kHz = 2.7-5.3 ms)
// for the end-to-end figure. Detection range B1 (31 Hz) to E6.
//
// The Python mirror in Tools/check_feedback.py re-derives this math
// from the constants below; keep them in sync (the check reads them).

public struct DetectedPitch: Equatable, Sendable {
    /// Fractional MIDI note number (69 = A4).
    public var midi: Double
    public var frequency: Double
    /// 0...1, from the YIN cumulative-mean-normalized difference.
    public var confidence: Double
    public init(midi: Double, frequency: Double, confidence: Double) {
        self.midi = midi
        self.frequency = frequency
        self.confidence = confidence
    }
}

public struct ChordPitch: Equatable, Sendable {
    public var midi: Int
    /// 0...1 relative salience (strongest detected pitch = 1).
    public var confidence: Double
    public init(midi: Int, confidence: Double) {
        self.midi = midi
        self.confidence = confidence
    }
}

public struct PitchFrame: Sendable {
    public var primary: DetectedPitch?
    /// Multi-pitch candidates (empty unless chord analysis is enabled
    /// and signal is present). Best-effort: use for matching expected
    /// chord tones, not as proof of a wrong note.
    public var chordPitches: [ChordPitch]
    /// RMS of the most recent hop (raw input scale).
    public var rms: Double
    /// Peak absolute sample of the hop (raw input scale), for
    /// the input meter and clip detection.
    public var peak: Double
    public var isOnset: Bool
    /// Stream time of the window end, in seconds of audio processed.
    public var streamTime: Double
    public init(primary: DetectedPitch?, chordPitches: [ChordPitch],
                rms: Double, peak: Double = 0, isOnset: Bool,
                streamTime: Double) {
        self.primary = primary
        self.chordPitches = chordPitches
        self.rms = rms
        self.peak = peak
        self.isOnset = isOnset
        self.streamTime = streamTime
    }
}

/// Stateful tracker. All stream state is confined to an internal
/// serial queue: `process` runs synchronously on it and `reset`
/// is enqueued on the same queue, so a reset from the main thread
/// can never race an in-flight analysis (the old contract relied
/// on every caller remembering the queue rule). Configuration
/// properties may be set from any thread.
public final class PitchTracker: @unchecked Sendable {
    // Constants mirrored by Tools/check_feedback.py.
    public static let decimationTargetRate = 24000.0
    public static let firTaps = 31
    public static let firCutoffFactor = 0.42
    public static let hopDecimatedSamples = 128
    public static let fastWindow = 1024
    public static let fastIntegration = 512
    public static let fastMinFrequency = 50.0
    public static let slowWindow = 2048
    public static let slowIntegration = 1024
    public static let slowMinFrequency = 28.0
    public static let maxFrequency = 1500.0
    public static let yinThreshold = 0.15
    public static let yinRejectCmndf = 0.35
    public static let chordGridLowMidi = 23
    public static let chordGridHighMidi = 112
    public static let chordCandidateHighMidi = 88
    public static let chordMaxNotes = 6
    public static let chordStopAbsolute = 0.035
    public static let chordStopRelative = 0.16
    public static let onsetRefractorySeconds = 0.07

    private let lock = NSLock()
    /// Serial queue owning every piece of stream state below.
    private let stateQueue = DispatchQueue(
        label: "instpro.pitch-tracker-state", qos: .userInitiated)
    private var _rmsGate = 0.004
    private var _referenceFrequency = 440.0
    private var _wantsChordAnalysis = false
    private var _expectedMidiRange: ClosedRange<Int>?

    /// Signal below this RMS is treated as silence (no analysis).
    public var rmsGate: Double {
        get { lock.lock(); defer { lock.unlock() }; return _rmsGate }
        set { lock.lock(); _rmsGate = newValue; lock.unlock() }
    }
    /// Tuning reference A4 in Hz (415...466, default 440).
    /// Detected MIDI numbers are relative to it, so a tuner
    /// calibrated to A442 reads 0 cents at 442 Hz.
    public var referenceFrequency: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            return _referenceFrequency
        }
        set {
            lock.lock()
            _referenceFrequency = min(466, max(415, newValue))
            lock.unlock()
            // Chord-grid coefficients depend on the reference;
            // rebuild them on the state queue.
            stateQueue.async { [weak self] in
                guard let self, self.rawSampleRate > 0 else { return }
                self.configure(sampleRate: self.rawSampleRate)
            }
        }
    }
    /// Run the (more expensive) chord analysis on alternate hops.
    public var wantsChordAnalysis: Bool {
        get { lock.lock(); defer { lock.unlock() }
              return _wantsChordAnalysis }
        set { lock.lock(); _wantsChordAnalysis = newValue; lock.unlock() }
    }
    /// Hint from the judge: when the expected notes are low, the slow
    /// YIN window runs every hop with a narrowed lag range.
    public var expectedMidiRange: ClosedRange<Int>? {
        get { lock.lock(); defer { lock.unlock() }
              return _expectedMidiRange }
        set { lock.lock(); _expectedMidiRange = newValue; lock.unlock() }
    }

    // Stream state (process-queue confined).
    private var rawBuffer: [Float] = []
    private var rawSampleRate: Double = 0
    private var samplesSinceHop = 0
    private var totalSamples: Int64 = 0
    private var hopIndex = 0
    private var trailingRms = 0.0
    private var previousHopRms = 0.0
    private var lastOnsetTime = -1.0
    private var firCoefficients: [Float] = []
    private var decimationFactor = 1
    private var hannWindow: [Float] = []
    private var goertzelCoefficients: [Int: Double] = [:]
    /// Last chord result, repeated on hops without chord analysis so
    /// the detected pitch set does not flicker at half the hop rate
    /// (flicker would make a ringing chord look freshly attacked).
    private var lastChordPitches: [ChordPitch] = []

    public init() {}

    /// Enqueued on the state queue, in order with `process`
    /// calls already submitted: pending analysis finishes first,
    /// then the stream state clears.
    public func reset() {
        stateQueue.async { [self] in resetLocked() }
    }

    private func resetLocked() {
        rawBuffer = []
        rawSampleRate = 0
        samplesSinceHop = 0
        totalSamples = 0
        hopIndex = 0
        trailingRms = 0
        previousHopRms = 0
        lastOnsetTime = -1
        lastChordPitches = []
    }

    /// Feed raw mono samples; returns one frame per completed hop.
    public func process(samples: [Float], sampleRate: Double)
        -> [PitchFrame] {
        stateQueue.sync {
            processLocked(samples: samples, sampleRate: sampleRate)
        }
    }

    private func processLocked(samples input: [Float],
                               sampleRate: Double) -> [PitchFrame] {
        guard sampleRate.isFinite,
              (8_000...384_000).contains(sampleRate),
              !input.isEmpty else { return [] }
        // Backpressure: a caller that fell behind (queue backlog,
        // huge tap buffer) must not make analysis chew through
        // seconds of stale audio hop by hop. Keep only the most
        // recent ~0.35 s; stream time still advances by the full
        // input so timestamps stay honest.
        let maxChunkSamples = 16_384
        let samples = input.count > maxChunkSamples
            ? Array(input.suffix(maxChunkSamples)) : input
        let droppedSamples = input.count - samples.count
        if sampleRate != rawSampleRate {
            configure(sampleRate: sampleRate)
        }
        rawBuffer.append(contentsOf: samples)
        totalSamples += Int64(input.count)
        samplesSinceHop += samples.count
        _ = droppedSamples
        // Keep only what the slowest window needs, plus slack.
        let keep = Self.slowWindow * decimationFactor + 8192
        if rawBuffer.count > keep {
            rawBuffer.removeFirst(rawBuffer.count - keep)
        }
        let hopRaw = Self.hopDecimatedSamples * decimationFactor
        var frames: [PitchFrame] = []
        while samplesSinceHop >= hopRaw {
            samplesSinceHop -= hopRaw
            hopIndex += 1
            frames.append(analyzeHop(hopRawSamples: hopRaw))
        }
        return frames
    }

    private func configure(sampleRate: Double) {
        rawSampleRate = sampleRate
        rawBuffer = []
        samplesSinceHop = 0
        totalSamples = 0
        hopIndex = 0
        trailingRms = 0
        previousHopRms = 0
        lastOnsetTime = -1
        decimationFactor = max(
            1, Int((sampleRate / Self.decimationTargetRate).rounded()))
        firCoefficients = Self.makeFirCoefficients(
            factor: decimationFactor)
        let decimatedRate = sampleRate / Double(decimationFactor)
        hannWindow = (0..<Self.slowWindow).map { index in
            Float(0.5 - 0.5 * cos(2 * Double.pi * Double(index)
                                  / Double(Self.slowWindow - 1)))
        }
        goertzelCoefficients = [:]
        for midi in Self.chordGridLowMidi...Self.chordGridHighMidi {
            let frequency = referenceFrequency
                * pow(2, Double(midi - 69) / 12)
            goertzelCoefficients[midi] = 2 * cos(
                2 * Double.pi * frequency / decimatedRate)
        }
    }

    /// Windowed-sinc lowpass, cutoff 0.42/factor cycles per input
    /// sample (just under the decimated Nyquist).
    static func makeFirCoefficients(factor: Int) -> [Float] {
        let taps = firTaps
        let cutoff = firCutoffFactor / Double(factor)
        let center = Double(taps - 1) / 2
        var coefficients: [Double] = []
        var sum = 0.0
        for index in 0..<taps {
            let offset = Double(index) - center
            let sinc = offset == 0
                ? 1.0
                : sin(Double.pi * 2 * cutoff * offset)
                    / (Double.pi * 2 * cutoff * offset)
            let hamming = 0.54 - 0.46 * cos(
                2 * Double.pi * Double(index) / Double(taps - 1))
            let value = 2 * cutoff * sinc * hamming
            coefficients.append(value)
            sum += value
        }
        return coefficients.map { Float($0 / sum) }
    }

    /// Decimate the last `outputCount * factor` raw samples.
    private func decimatedTail(outputCount: Int) -> [Float]? {
        let factor = decimationFactor
        let needed = outputCount * factor
        guard rawBuffer.count >= needed else { return nil }
        let start = rawBuffer.count - needed
        if factor == 1 {
            return Array(rawBuffer[start...])
        }
        let taps = firCoefficients.count
        let center = taps / 2
        var output = [Float](repeating: 0, count: outputCount)
        rawBuffer.withUnsafeBufferPointer { raw in
            firCoefficients.withUnsafeBufferPointer { fir in
                for index in 0..<outputCount {
                    let centerIndex = start + index * factor
                    var sum: Float = 0
                    for tap in 0..<taps {
                        let source = centerIndex + tap - center
                        if source >= 0, source < raw.count {
                            sum += raw[source] * fir[tap]
                        }
                    }
                    output[index] = sum
                }
            }
        }
        return output
    }

    private func analyzeHop(hopRawSamples: Int) -> PitchFrame {
        let streamTime = Double(totalSamples) / rawSampleRate
        let gate = rmsGate
        // Hop RMS from the raw tail.
        var sumSquares = 0.0
        var hopPeak = 0.0
        let hopStart = max(0, rawBuffer.count - hopRawSamples)
        for index in hopStart..<rawBuffer.count {
            let value = Double(rawBuffer[index])
            sumSquares += value * value
            hopPeak = max(hopPeak, abs(value))
        }
        let hopCount = max(1, rawBuffer.count - hopStart)
        let hopRms = (sumSquares / Double(hopCount)).squareRoot()

        let isOnset = hopRms > max(gate * 2.5, trailingRms * 2.0)
            && hopRms > previousHopRms * 1.15
            && streamTime - lastOnsetTime > Self.onsetRefractorySeconds
        if isOnset {
            lastOnsetTime = streamTime
        } else {
            trailingRms += (hopRms - trailingRms) * 0.08
        }
        previousHopRms = hopRms

        guard hopRms > gate,
              let decimated = decimatedTail(outputCount: Self.slowWindow)
        else {
            lastChordPitches = []
            return PitchFrame(primary: nil, chordPitches: [],
                              rms: hopRms, peak: hopPeak,
                              isOnset: isOnset,
                              streamTime: streamTime)
        }
        let decimatedRate = rawSampleRate / Double(decimationFactor)
        let fastSamples = Array(decimated.suffix(Self.fastWindow))
        let fast = Self.yin(samples: fastSamples, sampleRate: decimatedRate,
                            minFrequency: Self.fastMinFrequency,
                            maxFrequency: Self.maxFrequency,
                            integration: Self.fastIntegration,
                            referenceFrequency: referenceFrequency)
        let hint = expectedMidiRange
        let expectsLow = (hint?.lowerBound ?? 99) < 55
        var primary = fast
        let needsSlow = fast == nil || (fast?.confidence ?? 0) < 0.75
            || (fast?.midi ?? 99) < 55 || expectsLow
        // The slow window runs on EVERY hop that needs it, never
        // alternate hops: below the fast window's 50 Hz floor
        // (bass B0/E1/A1, drop tunings) fast YIN returns nil, so
        // alternate-hop slow analysis made exactly half the
        // frames empty and the tuner flickered on/off at the
        // publish rate. The extra cost is bounded: slow YIN only
        // runs while the signal is low, weak or unrecognized,
        // never for a confident guitar-range note.
        if needsSlow {
            var slowMin = Self.slowMinFrequency
            var slowMax = Self.maxFrequency
            if let hint {
                // Narrow the lag range around the expected notes:
                // cheaper and avoids octave-down false locks.
                slowMin = max(Self.slowMinFrequency,
                              referenceFrequency
                                  * pow(2, Double(hint.lowerBound - 69)
                                        / 12) * 0.89)
                slowMax = min(Self.maxFrequency,
                              referenceFrequency
                                  * pow(2, Double(hint.upperBound - 69)
                                        / 12) * 1.12)
            }
            if slowMax > slowMin,
               let slow = Self.yin(samples: decimated,
                                   sampleRate: decimatedRate,
                                   minFrequency: slowMin,
                                   maxFrequency: slowMax,
                                   integration: Self.slowIntegration,
                                   referenceFrequency:
                                       referenceFrequency) {
                primary = Self.selectPrimary(fast: fast, slow: slow)
            }
        }

        if wantsChordAnalysis {
            if hopIndex % 2 == 0 {
                lastChordPitches = chordPitches(
                    samples: decimated, sampleRate: decimatedRate)
            }
        } else {
            lastChordPitches = []
        }
        let chord = lastChordPitches
        return PitchFrame(primary: primary, chordPitches: chord,
                          rms: hopRms, peak: hopPeak,
                          isOnset: isOnset, streamTime: streamTime)
    }

    /// YIN with a fixed integration length anchored at the window end,
    /// so recent samples always contribute (latency) and cost is
    /// integration * lagRange regardless of window size.
    static func yin(samples: [Float], sampleRate: Double,
                    minFrequency: Double, maxFrequency: Double,
                    integration: Int,
                    referenceFrequency: Double = 440)
        -> DetectedPitch? {
        let count = samples.count
        let maxLag = min(Int(sampleRate / minFrequency), count - integration)
        let minLag = max(2, Int(sampleRate / maxFrequency))
        guard maxLag > minLag, integration > 64 else { return nil }
        var difference = [Double](repeating: 0, count: maxLag + 1)
        samples.withUnsafeBufferPointer { buffer in
            let referenceStart = count - integration
            for lag in 1...maxLag {
                var sum = 0.0
                let start = referenceStart - lag
                for index in 0..<integration {
                    let delta = Double(buffer[start + index])
                        - Double(buffer[referenceStart + index])
                    sum += delta * delta
                }
                difference[lag] = sum
            }
        }
        // Cumulative mean normalized difference.
        var cmndf = [Double](repeating: 1, count: maxLag + 1)
        var running = 0.0
        for lag in 1...maxLag {
            running += difference[lag]
            cmndf[lag] = running > 1e-12
                ? difference[lag] * Double(lag) / running : 1
        }
        var chosenLag: Int?
        var lag = minLag
        while lag <= maxLag {
            if cmndf[lag] < yinThreshold {
                while lag + 1 <= maxLag, cmndf[lag + 1] < cmndf[lag] {
                    lag += 1
                }
                chosenLag = lag
                break
            }
            lag += 1
        }
        if chosenLag == nil {
            var bestLag = minLag
            for candidate in minLag...maxLag
            where cmndf[candidate] < cmndf[bestLag] {
                bestLag = candidate
            }
            guard cmndf[bestLag] <= yinRejectCmndf else { return nil }
            chosenLag = bestLag
        }
        guard let bestLag = chosenLag else { return nil }
        var shift = 0.0
        if bestLag > 0, bestLag < maxLag {
            let a = cmndf[bestLag - 1]
            let b = cmndf[bestLag]
            let c = cmndf[bestLag + 1]
            let denominator = a - 2 * b + c
            if abs(denominator) > 1e-12 {
                shift = 0.5 * (a - c) / denominator
            }
        }
        let frequency = sampleRate / (Double(bestLag) + shift)
        guard frequency > 0 else { return nil }
        return DetectedPitch(
            midi: 69 + 12 * log2(frequency / referenceFrequency),
            frequency: frequency,
            confidence: max(0, min(1, 1 - cmndf[bestLag])))
    }

    /// Greedy harmonic-template subtraction over a semitone magnitude
    /// grid (Goertzel). Each chosen pitch subtracts its expected
    /// harmonic series (with Hann leakage into neighbouring grid
    /// points, which matters at bass frequencies where a semitone is
    /// narrower than the analysis bin) before the next pick, which
    /// suppresses subharmonic and harmonic false positives.
    private func chordPitches(samples: [Float],
                              sampleRate: Double) -> [ChordPitch] {
        let offsets = [0, 12, 19, 24]
        let weights = [1.0, 0.55, 0.32, 0.18]
        let binHz = sampleRate / Double(samples.count)
        var residual: [Int: Double] = [:]
        for midi in Self.chordGridLowMidi...Self.chordGridHighMidi {
            residual[midi] = goertzelMagnitude(samples: samples, midi: midi)
        }
        var chosen: [ChordPitch] = []
        var firstSalience = 0.0
        for _ in 0..<Self.chordMaxNotes {
            var bestMidi: Int?
            var bestSalience = 0.0
            for midi in Self.chordGridLowMidi...Self.chordCandidateHighMidi {
                if chosen.contains(where: { abs($0.midi - midi) <= 1 }) {
                    continue
                }
                var salience = 0.0
                for harmonic in 0..<4 {
                    salience += weights[harmonic]
                        * (residual[midi + offsets[harmonic]] ?? 0)
                }
                if salience > bestSalience {
                    bestSalience = salience
                    bestMidi = midi
                }
            }
            guard let midi = bestMidi else { break }
            if chosen.isEmpty { firstSalience = bestSalience }
            if bestSalience < max(Self.chordStopAbsolute,
                                  Self.chordStopRelative * firstSalience) {
                break
            }
            let confidence = firstSalience > 0
                ? min(1, bestSalience / firstSalience) : 0
            chosen.append(ChordPitch(midi: midi, confidence: confidence))
            let fundamental = residual[midi] ?? 0
            for harmonic in 0..<4 {
                let key = midi + offsets[harmonic]
                let amplitude = weights[harmonic] * fundamental
                let keyFrequency = referenceFrequency
                    * pow(2, Double(key - 69) / 12)
                for delta in -3...3 {
                    let neighbor = key + delta
                    guard residual[neighbor] != nil else { continue }
                    let neighborFrequency = referenceFrequency
                        * pow(2, Double(neighbor - 69) / 12)
                    let offsetHz = abs(neighborFrequency - keyFrequency)
                    let ratio = offsetHz / binHz
                    let leakage = ratio < 3
                        ? 1 / (1 + pow(ratio / 0.9, 2)) : 0.02
                    residual[neighbor] = max(
                        0, (residual[neighbor] ?? 0) - amplitude * leakage)
                }
            }
        }
        return chosen.sorted { $0.midi < $1.midi }
    }

    private func goertzelMagnitude(samples: [Float], midi: Int) -> Double {
        guard let coefficient = goertzelCoefficients[midi],
              hannWindow.count == samples.count else { return 0 }
        var previous1 = 0.0
        var previous2 = 0.0
        for index in samples.indices {
            let value = Double(samples[index] * hannWindow[index])
            let current = value + coefficient * previous1 - previous2
            previous2 = previous1
            previous1 = current
        }
        let power = previous1 * previous1 + previous2 * previous2
            - coefficient * previous1 * previous2
        return (max(0, power)).squareRoot() / (Double(samples.count) / 4)
    }
}

// MARK: - Fast/slow window selection

extension PitchTracker {
    /// Deterministic multi-resolution selection (mirrored by
    /// Tools/check_tuner_stability.py and check_feedback.py).
    /// The old rule ("slow wins if its confidence is within 0.1
    /// of fast") flipped between two windows whose estimates
    /// differ by a few cents, and let a confident fast-window
    /// octave-up harmonic (2f of a bass string, whose
    /// fundamental is below the fast floor) beat the true
    /// fundamental. Rules, in order:
    /// 1. Only one window produced a pitch: take it.
    /// 2. Slow sits an octave below fast with usable confidence:
    ///    the fundamental wins (harmonic-template octave
    ///    correction, as in MPM/YIN tuners).
    /// 3. Windows agree: slow below MIDI 55 (longer window =
    ///    steadier cents at bass periods), fast above (newer
    ///    samples = lower latency).
    /// 4. Genuine disagreement: slow must win by a margin, so
    ///    the choice cannot chatter frame to frame.
    static func selectPrimary(fast: DetectedPitch?,
                              slow: DetectedPitch) -> DetectedPitch {
        guard let fast else { return slow }
        if abs(slow.midi - (fast.midi - 12)) < 0.6,
           slow.confidence >= 0.70 {
            return slow
        }
        if abs(slow.midi - fast.midi) < 0.6 {
            return slow.midi < 55 ? slow : fast
        }
        return slow.confidence > fast.confidence + 0.08
            ? slow : fast
    }
}

// MARK: - Tuner display stabilization
//
// Professional tuners (TC Electronic, Peterson, Guitar Pro) do
// not show the raw per-hop estimate: the needle is ballistics-
// smoothed, the note name has hysteresis at the semitone
// boundary, weak/decaying signal holds the last reading and
// fades instead of blanking, and spurious frames (octave
// blips, pick attack) never reach the display. This stabilizer
// is that layer. It sits ONLY on the tuner display path: note
// feedback keeps the raw low-latency frames.
//
// Mirrored by Tools/check_tuner_stability.py; keep constants in
// sync (the check reads them from this file).

/// One stabilized tuner readout, ready to render as-is.
public struct TunerReading: Equatable, Sendable {
    /// Smoothed fractional MIDI (median + EMA).
    public var midi: Double
    /// Displayed note, switched with hysteresis so a string
    /// sitting near a semitone boundary does not flip names.
    public var noteMidi: Int
    /// Cents from `noteMidi`; may reach about +/-60 inside the
    /// hysteresis dead band (needle clamps at +/-50).
    public var cents: Double
    /// Frequency of the smoothed pitch at the A4 reference.
    public var frequency: Double
    /// Smoothed YIN confidence of accepted frames.
    public var confidence: Double
    /// 1 while live; fades 1 -> 0 while a held reading expires.
    public var strength: Double
    /// True when no fresh frame backs this reading (hold).
    public var isHeld: Bool
    /// In-tune latch with hysteresis (enter <=4, exit >=7
    /// cents) so the green glow cannot flash at the threshold.
    public var isInTune: Bool
}

public struct TunerReadingStabilizer: Sendable {
    // Constants mirrored by Tools/check_tuner_stability.py.
    public static let acquireConfidence = 0.78
    public static let consistentConfidence = 0.60
    public static let acquireFrames = 5
    public static let jumpFrames = 6
    public static let candidateToleranceSemitones = 0.35
    public static let consistentSemitones = 0.8
    public static let medianWindowSize = 5
    public static let emaTauSeconds = 0.055
    public static let emaFastTauSeconds = 0.03
    public static let noteHysteresisSemitones = 0.60
    public static let holdSeconds = 0.9
    public static let fadeSeconds = 0.7
    public static let inTuneEnterCents = 4.0
    public static let inTuneExitCents = 7.0

    private var smoothedMidi: Double?
    private var noteMidi: Int?
    private var medianWindow: [Double] = []
    private var candidateValues: [Double] = []
    private var candidateNeedsOnset = false
    private var lastAcceptedTime: Double?
    private var lastFrameTime: Double?
    private var smoothedConfidence = 0.0
    private var inTune = false

    public init() {}

    public mutating func reset() {
        self = TunerReadingStabilizer()
    }

    /// Feed one pitch frame (every hop). Returns the reading to
    /// display, or nil when there is nothing credible to show.
    public mutating func ingest(primary: DetectedPitch?,
                                isOnset: Bool,
                                streamTime: Double,
                                referenceFrequency: Double)
        -> TunerReading? {
        // Stream clock restarted (tracker reset / device
        // change): ages computed against the old clock would
        // hold a stale reading indefinitely.
        if let last = lastFrameTime, streamTime < last - 0.5 {
            reset()
        }
        let dt: Double
        if let last = lastFrameTime, streamTime > last {
            dt = min(0.1, streamTime - last)
        } else {
            dt = 128.0 / 24000.0 // one nominal hop
        }
        lastFrameTime = streamTime

        if let primary, primary.midi.isFinite,
           primary.confidence.isFinite {
            accept(primary, isOnset: isOnset,
                   streamTime: streamTime, dt: dt)
        }
        guard let smoothed = smoothedMidi, let note = noteMidi,
              let acceptedAt = lastAcceptedTime else { return nil }
        let age = max(0, streamTime - acceptedAt)
        let strength: Double
        if age <= Self.holdSeconds {
            strength = 1
        } else {
            strength = 1 - (age - Self.holdSeconds)
                / Self.fadeSeconds
        }
        guard strength > 0 else {
            reset()
            return nil
        }
        let cents = (smoothed - Double(note)) * 100
        if inTune {
            if abs(cents) >= Self.inTuneExitCents { inTune = false }
        } else if abs(cents) <= Self.inTuneEnterCents {
            inTune = true
        }
        return TunerReading(
            midi: smoothed, noteMidi: note, cents: cents,
            frequency: referenceFrequency
                * pow(2, (smoothed - 69) / 12),
            confidence: smoothedConfidence,
            strength: min(1, strength),
            isHeld: age > 0.12, isInTune: inTune)
    }

    private mutating func accept(_ pitch: DetectedPitch,
                                 isOnset: Bool,
                                 streamTime: Double, dt: Double) {
        guard let smoothed = smoothedMidi else {
            // Acquisition: a few consistent, confident frames
            // before anything is shown (pick-attack transients
            // and octave blips die here).
            guard pitch.confidence >= Self.acquireConfidence
            else { return }
            trackCandidate(pitch.midi, isOnset: isOnset)
            if candidateValues.count >= Self.acquireFrames {
                lockOntoCandidate(streamTime: streamTime,
                                  confidence: pitch.confidence)
            }
            return
        }
        let distance = abs(pitch.midi - smoothed)
        if distance <= Self.consistentSemitones {
            // Same string: even a weak frame (decaying tail)
            // refreshes the hold; it just moves the needle
            // less. Below the consistent floor it is noise.
            guard pitch.confidence >= Self.consistentConfidence
            else { return }
            candidateValues = []
            medianWindow.append(pitch.midi)
            if medianWindow.count > Self.medianWindowSize {
                medianWindow.removeFirst()
            }
            let median = Self.median(medianWindow)
            // EMA ballistics: steady tau for jitter, faster tau
            // when the player is genuinely moving the pitch
            // (tuning peg, bend) so the needle does not lag.
            let tau = abs(median - smoothed) > 0.35
                ? Self.emaFastTauSeconds : Self.emaTauSeconds
            var alpha = 1 - exp(-dt / tau)
            if pitch.confidence < 0.72 { alpha *= 0.35 }
            smoothedMidi = smoothed + (median - smoothed) * alpha
            applyNoteHysteresis()
            smoothedConfidence += (pitch.confidence
                - smoothedConfidence) * 0.2
            lastAcceptedTime = streamTime
        } else {
            // Far frame: a new string or a spurious octave.
            // Only a consistent run (shorter right after an
            // onset, which is what a real string change looks
            // like) may replace the held reading.
            guard pitch.confidence >= Self.acquireConfidence
            else { return }
            trackCandidate(pitch.midi, isOnset: isOnset)
            let needed = candidateNeedsOnset
                ? Self.acquireFrames : Self.jumpFrames
            if candidateValues.count >= needed {
                lockOntoCandidate(streamTime: streamTime,
                                  confidence: pitch.confidence)
            }
        }
    }

    private mutating func trackCandidate(_ midi: Double,
                                         isOnset: Bool) {
        if let first = candidateValues.first,
           abs(midi - first) <= Self.candidateToleranceSemitones {
            candidateValues.append(midi)
        } else {
            candidateValues = [midi]
            candidateNeedsOnset = isOnset
        }
        if isOnset { candidateNeedsOnset = true }
    }

    private mutating func lockOntoCandidate(streamTime: Double,
                                            confidence: Double) {
        let median = Self.median(candidateValues)
        smoothedMidi = median
        noteMidi = Int(median.rounded())
        medianWindow = candidateValues
        candidateValues = []
        candidateNeedsOnset = false
        inTune = false
        smoothedConfidence = confidence
        lastAcceptedTime = streamTime
    }

    private mutating func applyNoteHysteresis() {
        guard let smoothed = smoothedMidi, var note = noteMidi
        else { return }
        while smoothed > Double(note)
            + Self.noteHysteresisSemitones { note += 1 }
        while smoothed < Double(note)
            - Self.noteHysteresisSemitones { note -= 1 }
        noteMidi = note
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1
            ? sorted[middle]
            : (sorted[middle - 1] + sorted[middle]) / 2
    }
}
