import Foundation

// MARK: - WAV writer (16-bit PCM, interleaved stereo)

public enum WavWriter {
    public enum WavError: Error, Equatable, Sendable {
        /// RIFF size fields are UInt32: past ~4 GiB the header
        /// would wrap/trap. Refuse before writing anything.
        case tooLarge(frames: Int64)
        case invalidSampleRate
        case cancelled
    }

    /// Largest frame count whose RIFF chunk size fits UInt32
    /// (36 header bytes + 4 bytes per stereo 16-bit frame).
    public static var maxFrames: Int64 {
        (Int64(UInt32.max) - 36) / 4
    }

    public static func checkFrameCount(_ frames: Int64) throws {
        guard frames >= 0, frames <= maxFrames else {
            throw WavError.tooLarge(frames: frames)
        }
    }

    private static func header(frameCount: Int64,
                               sampleRate: Double) throws -> Data {
        guard sampleRate.isFinite,
              (1_000...768_000).contains(sampleRate) else {
            throw WavError.invalidSampleRate
        }
        try checkFrameCount(frameCount)
        let channels = 2
        let bitsPerSample = 16
        let rate = Int(sampleRate.rounded())
        let byteRate = rate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize = frameCount * Int64(blockAlign)
        var data = Data()
        data.reserveCapacity(44)
        func appendASCII(_ text: String) {
            data.append(contentsOf: text.utf8)
        }
        func appendU32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) {
                data.append(contentsOf: $0)
            }
        }
        func appendU16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) {
                data.append(contentsOf: $0)
            }
        }
        appendASCII("RIFF")
        appendU32(UInt32(36 + dataSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(UInt16(channels))
        appendU32(UInt32(rate))
        appendU32(UInt32(byteRate))
        appendU16(UInt16(blockAlign))
        appendU16(UInt16(bitsPerSample))
        appendASCII("data")
        appendU32(UInt32(dataSize))
        return data
    }

    /// Converts interleaved stereo Float samples to 16-bit PCM
    /// bytes. Chunk-sized: callers stream window by window.
    public static func pcmData(samples: [Float]) -> Data {
        let frameCount = samples.count / 2
        // Preallocated direct fill: the old per-sample
        // append(contentsOf:) paid a bounds/capacity check and a
        // 2-byte memcpy call for every sample of every export
        // window (705k per 8 s stem window). Byte-identical
        // output: same clamp, same Int16 conversion, stored
        // little-endian explicitly.
        var data = Data(count: frameCount * 4)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in 0..<(frameCount * 2) {
                let sample = samples[index]
                let clamped = sample.isFinite
                    ? max(-1, min(1, sample)) : 0
                let bits = UInt16(bitPattern:
                    Int16(clamped * 32767).littleEndian)
                bytes[index * 2] = UInt8(bits & 0xFF)
                bytes[index * 2 + 1] = UInt8(bits >> 8)
            }
        }
        return data
    }

    /// Encodes interleaved stereo Float samples (-1...1) as a
    /// standard RIFF/WAVE 16-bit PCM file. Whole-buffer legacy
    /// API: returns empty Data instead of trapping when the
    /// result would exceed the RIFF size limit; streaming
    /// callers use `StreamWriter` and get a thrown error.
    public static func data(samples: [Float],
                            sampleRate: Double) -> Data {
        let frameCount = Int64(samples.count / 2)
        guard let header = try? header(frameCount: frameCount,
                                       sampleRate: sampleRate)
        else { return Data() }
        var data = header
        data.append(pcmData(samples: samples))
        return data
    }

    /// Streaming WAV writer: header placeholder first, PCM
    /// windows appended as rendered, sizes patched on finish.
    /// The whole song never resides in memory. On cancel/error
    /// the caller deletes the partial file (`abort`).
    public final class StreamWriter {
        private let handle: FileHandle
        private let sampleRate: Double
        public private(set) var framesWritten: Int64 = 0
        private var finished = false

        public init(url: URL, sampleRate: Double) throws {
            guard sampleRate.isFinite,
                  (1_000...768_000).contains(sampleRate) else {
                throw WavError.invalidSampleRate
            }
            self.sampleRate = sampleRate
            _ = FileManager.default.createFile(
                atPath: url.path, contents: nil)
            self.handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: WavWriter.header(
                frameCount: 0, sampleRate: sampleRate))
        }

        public func write(samples: [Float]) throws {
            guard !finished else { throw WavError.cancelled }
            let frames = Int64(samples.count / 2)
            // Check before writing so a partial window never
            // pushes the file past the RIFF limit.
            try WavWriter.checkFrameCount(framesWritten + frames)
            try handle.write(contentsOf: WavWriter.pcmData(
                samples: samples))
            framesWritten += frames
        }

        /// Patches the RIFF/data sizes and closes the file.
        public func finish() throws {
            guard !finished else { return }
            finished = true
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: WavWriter.header(
                frameCount: framesWritten, sampleRate: sampleRate))
            try handle.synchronize()
            try handle.close()
        }

        /// Closes without patching; caller removes the file.
        public func abort() {
            guard !finished else { return }
            finished = true
            try? handle.close()
        }
    }
}

// MARK: - Measure duration validation

/// One measure whose beats do not add up to the time signature.
/// Editing keeps such measures (finished scores contain pickups and
/// incomplete bars); the UI flags them with a red line instead of
/// blocking the edit.
public struct MeasureIssue: Equatable, Sendable {
    public var trackIndex: Int
    public var measureIndex: Int
    public var voiceIndex: Int
    /// Expected length in quarter notes (from the time signature).
    public var expectedQuarters: Double
    /// Actual summed beat length in quarter notes.
    public var actualQuarters: Double

    public var isTooLong: Bool { actualQuarters > expectedQuarters }
}

public enum MeasureValidator {
    public static func issues(in score: Score) -> [MeasureIssue] {
        var result: [MeasureIssue] = []
        for (trackIndex, track) in score.tracks.enumerated() {
            for (measureIndex, measure) in track.measures.enumerated() {
                for (voiceIndex, voice) in measure.voices.enumerated()
                where !voice.isEmpty {
                    let actual = voice.reduce(0) { $0 + $1.quarterNotes }
                    if abs(actual - measure.quarterNotes) > 1e-6 {
                        result.append(MeasureIssue(
                            trackIndex: trackIndex,
                            measureIndex: measureIndex,
                            voiceIndex: voiceIndex,
                            expectedQuarters: measure.quarterNotes,
                            actualQuarters: actual))
                    }
                }
            }
        }
        return result
    }

    /// Measure indexes (any track/voice) with a duration problem,
    /// for the red-line overlay on the selected track.
    public static func issueMeasures(in score: Score,
                                     trackIndex: Int) -> Set<Int> {
        Set(issues(in: score)
            .filter { $0.trackIndex == trackIndex }
            .map(\.measureIndex))
    }
}

// MARK: - MusicXML export

/// What MusicXML cannot carry from this score, reported to the user
/// before exporting so nothing is lost silently.
public enum MusicXMLLoss: String, CaseIterable, Sendable {
    case techniques
    case bend
    case programChanges
    case capo
    case voices
    case chordDiagrams
    case tones
    case drums
}

public enum MusicXMLWriter {
    /// Divisions per quarter note. 1920 keeps 64th-note triplets
    /// integral (1920 / 16 / 3 * 2 = 80).
    static let divisions = 1920

    public static func losses(for score: Score) -> [MusicXMLLoss] {
        var found: Set<MusicXMLLoss> = [.tones]
        for track in score.tracks {
            if !track.programChanges.isEmpty { found.insert(.programChanges) }
            if track.capo != 0 { found.insert(.capo) }
            if track.isPercussion { found.insert(.drums) }
            for measure in track.measures {
                if measure.voices.count > 1 { found.insert(.voices) }
                for voice in measure.voices {
                    for beat in voice {
                        if !beat.chordFrets.isEmpty {
                            found.insert(.chordDiagrams)
                        }
                        if beat.hairpin != nil {
                            found.insert(.techniques)
                        }
                        for note in beat.notes {
                            if note.techniques.contains(.bend) {
                                found.insert(.bend)
                            }
                            let approximated: Technique = [
                                .palmMute, .deadNote, .harmonic,
                                .letRing, .ghostNote, .staccato,
                                .fadeIn,
                            ]
                            if !note.techniques
                                .intersection(approximated).isEmpty {
                                found.insert(.techniques)
                            }
                        }
                    }
                }
            }
        }
        return MusicXMLLoss.allCases.filter { found.contains($0) }
    }

    public static func xml(for score: Score) -> String {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        out += "<!DOCTYPE score-partwise PUBLIC "
            + "\"-//Recordare//DTD MusicXML 3.1 Partwise//EN\" "
            + "\"http://www.musicxml.org/dtds/partwise.dtd\">\n"
        out += "<score-partwise version=\"3.1\">\n"
        out += "  <work><work-title>\(escape(score.title))</work-title></work>\n"
        if !score.composer.isEmpty {
            out += "  <identification><creator type=\"composer\">"
                + "\(escape(score.composer))</creator></identification>\n"
        }
        out += "  <part-list>\n"
        for (index, track) in score.tracks.enumerated() {
            out += "    <score-part id=\"P\(index + 1)\">"
                + "<part-name>\(escape(track.name))</part-name>"
                + "<midi-instrument id=\"P\(index + 1)-I1\">"
                + "<midi-channel>\(track.midiChannel + 1)</midi-channel>"
                + "<midi-program>\(track.midiProgram + 1)</midi-program>"
                + "</midi-instrument></score-part>\n"
        }
        out += "  </part-list>\n"
        for (index, track) in score.tracks.enumerated() {
            out += partXml(score: score, track: track, index: index)
        }
        out += "</score-partwise>\n"
        return out
    }

    private static func partXml(score: Score, track: Track,
                                index: Int) -> String {
        var out = "  <part id=\"P\(index + 1)\">\n"
        var previousKey: Int? = nil
        var previousNumerator = 0
        var previousDenominator = 0
        for (measureIndex, measure) in track.measures.enumerated() {
            out += "    <measure number=\"\(measureIndex + 1)\">\n"
            let keyChanged = previousKey != measure.keySignature
            let timeChanged = previousNumerator
                != measure.timeSignatureNumerator
                || previousDenominator != measure.timeSignatureDenominator
            if measureIndex == 0 || keyChanged || timeChanged {
                out += "      <attributes>\n"
                if measureIndex == 0 {
                    out += "        <divisions>\(divisions)</divisions>\n"
                }
                if keyChanged {
                    out += "        <key><fifths>\(measure.keySignature)"
                        + "</fifths></key>\n"
                }
                if timeChanged {
                    out += "        <time><beats>"
                        + "\(measure.timeSignatureNumerator)</beats>"
                        + "<beat-type>\(measure.timeSignatureDenominator)"
                        + "</beat-type></time>\n"
                }
                if measureIndex == 0 {
                    if track.isPercussion {
                        out += "        <clef><sign>percussion</sign></clef>\n"
                    } else {
                        out += "        <staff-details><staff-lines>"
                            + "\(track.stringCount)</staff-lines>"
                            + "</staff-details>\n"
                        out += "        <clef><sign>TAB</sign><line>"
                            + "\(track.stringCount)</line></clef>\n"
                    }
                }
                out += "      </attributes>\n"
                previousKey = measure.keySignature
                previousNumerator = measure.timeSignatureNumerator
                previousDenominator = measure.timeSignatureDenominator
            }
            if measureIndex == 0, index == 0 {
                let bpm = Int(ScoreLimits.bpm(score.tempo).rounded())
                out += "      <direction placement=\"above\">"
                    + "<direction-type><metronome>"
                    + "<beat-unit>quarter</beat-unit>"
                    + "<per-minute>\(bpm)</per-minute></metronome>"
                    + "</direction-type><sound tempo=\"\(bpm)\"/>"
                    + "</direction>\n"
            }
            if let section = measure.sectionName, !section.isEmpty {
                out += "      <direction placement=\"above\">"
                    + "<direction-type><rehearsal>\(escape(section))"
                    + "</rehearsal></direction-type></direction>\n"
            }
            if measure.repeatStart {
                out += "      <barline location=\"left\">"
                    + "<bar-style>heavy-light</bar-style>"
                    + "<repeat direction=\"forward\"/></barline>\n"
            }
            for (voiceIndex, voice) in measure.voices.enumerated() {
                // Tie origins: a note whose next same-string
                // note (this measure or the next) is a tie
                // destination. MusicXML needs <tie type="start"/>
                // on the origin as well as stop on the
                // destination; only stop was written before.
                var tieOrigins: Set<UUID> = []
                var slideStops: Set<UUID> = []
                let nextMeasure = track.measures[safe: measureIndex + 1]
                let sequence = voice
                    + (nextMeasure?.voices[safe: voiceIndex] ?? [])
                for (beatIndex, beat) in sequence.enumerated()
                where beatIndex < voice.count {
                    for note in beat.notes {
                        guard beatIndex + 1 < sequence.count
                        else { continue }
                        let next = sequence[beatIndex + 1]
                        if next.notes.contains(where: {
                            $0.string == note.string
                                && $0.techniques.contains(.tie)
                        }) {
                            tieOrigins.insert(note.id)
                        }
                        if note.techniques.contains(.slide),
                           let target = next.notes.first(where: {
                               $0.string == note.string
                           }) {
                            slideStops.insert(target.id)
                        }
                    }
                }
                if voiceIndex > 0 {
                    // Rewind to the measure start for the next voice.
                    let total = voiceDuration(of: measure.voices[0])
                    out += "      <backup><duration>\(total)</duration>"
                        + "</backup>\n"
                }
                for beat in voice {
                    out += beatXml(beat: beat, track: track,
                                   voice: voiceIndex + 1,
                                   keySignature: measure.keySignature,
                                   tieOrigins: tieOrigins,
                                   slideStops: slideStops)
                }
            }
            if measure.repeatEndCount > 0 {
                out += "      <barline location=\"right\">"
                    + "<bar-style>light-heavy</bar-style>"
                    + "<repeat direction=\"backward\" times=\""
                    + "\(measure.repeatEndCount)\"/></barline>\n"
            }
            out += "    </measure>\n"
        }
        out += "  </part>\n"
        return out
    }

    private static func voiceDuration(of voice: [Beat]) -> Int {
        voice.reduce(0) { $0 + durationUnits(for: $1) }
    }

    static func durationUnits(for beat: Beat) -> Int {
        max(1, Int((beat.quarterNotes * Double(divisions)).rounded()))
    }

    private static func beatXml(beat: Beat, track: Track,
                                voice: Int, keySignature: Int,
                                tieOrigins: Set<UUID>,
                                slideStops: Set<UUID>) -> String {
        var out = ""
        if let chordName = beat.chordName, !chordName.isEmpty,
           let harmony = harmonyXml(name: chordName) {
            out += harmony
        }
        let units = durationUnits(for: beat)
        let typeName = noteTypeName(beat.duration)
        if beat.isRest || beat.notes.isEmpty {
            out += "      <note><rest/><duration>\(units)</duration>"
                + "<voice>\(voice)</voice><type>\(typeName)</type>"
                + dotsXml(beat) + timeModificationXml(beat) + "</note>\n"
        } else {
            for (noteIndex, note) in beat.notes.enumerated() {
                // Grace note before its main note (no duration).
                if let graceFret = note.graceFret,
                   let open = track.tuning[safe: note.string - 1] {
                    out += "      <note><grace/>"
                        + pitchXml(open + track.capo + graceFret,
                                   keySignature: keySignature)
                        + "<voice>\(voice)</voice><type>16th</type>"
                        + "</note>\n"
                }
                out += "      <note>"
                if noteIndex > 0 { out += "<chord/>" }
                let pitch = track.pitch(for: note) ?? 60
                out += pitchXml(pitch, keySignature: keySignature)
                out += "<duration>\(units)</duration>"
                    + "<voice>\(voice)</voice><type>\(typeName)</type>"
                out += dotsXml(beat)
                out += timeModificationXml(beat)
                if note.techniques.contains(.tie) {
                    out += "<tie type=\"stop\"/>"
                }
                if tieOrigins.contains(note.id) {
                    out += "<tie type=\"start\"/>"
                }
                out += notationsXml(
                    note: note,
                    isTieOrigin: tieOrigins.contains(note.id),
                    isSlideStop: slideStops.contains(note.id))
                if note.techniques.contains(.deadNote)
                    || note.techniques.contains(.ghostNote) {
                    out += "<notehead>x</notehead>"
                }
                out += "</note>\n"
            }
        }
        if let text = beat.text, !text.isEmpty {
            // Lyrics attach to the last note element above; MusicXML
            // wants them inside <note>, so emit as a direction instead
            // to keep the structure valid for rests too.
            out += "      <direction placement=\"below\">"
                + "<direction-type><words>\(escape(text))</words>"
                + "</direction-type></direction>\n"
        }
        return out
    }

    private static func dotsXml(_ beat: Beat) -> String {
        String(repeating: "<dot/>",
               count: ScoreLimits.dots(beat.dots))
    }

    private static func timeModificationXml(_ beat: Beat) -> String {
        guard beat.tupletNotes > 0, beat.tupletInTimeOf > 0 else {
            return ""
        }
        return "<time-modification><actual-notes>\(beat.tupletNotes)"
            + "</actual-notes><normal-notes>\(beat.tupletInTimeOf)"
            + "</normal-notes></time-modification>"
    }

    private static func notationsXml(note: Note,
                                     isTieOrigin: Bool = false,
                                     isSlideStop: Bool = false)
        -> String {
        var inner = ""
        if note.techniques.contains(.tie) {
            inner += "<tied type=\"stop\"/>"
        }
        if isTieOrigin {
            inner += "<tied type=\"start\"/>"
        }
        if note.techniques.contains(.hammerOn) {
            inner += "<slur type=\"start\" number=\"1\"/>"
        }
        if note.techniques.contains(.pullOff) {
            inner += "<slur type=\"stop\" number=\"1\"/>"
        }
        var technical = ""
        if note.explicitPitch == nil {
            technical += "<string>\(note.string)</string>"
                + "<fret>\(note.fret)</fret>"
        }
        if note.techniques.contains(.hammerOn) {
            technical += "<hammer-on type=\"start\"/>"
        }
        if note.techniques.contains(.pullOff) {
            technical += "<pull-off type=\"stop\"/>"
        }
        if note.techniques.contains(.bend) {
            technical += "<bend><bend-alter>"
                + "\(note.bendSemitones)</bend-alter></bend>"
        }
        if note.techniques.contains(.harmonic) {
            technical += "<harmonic><natural/></harmonic>"
        }
        if !technical.isEmpty {
            inner += "<technical>\(technical)</technical>"
        }
        if note.techniques.contains(.slide) {
            inner += "<glissando type=\"start\" line-type=\"solid\"/>"
        }
        if isSlideStop {
            inner += "<glissando type=\"stop\" line-type=\"solid\"/>"
        }
        if note.techniques.contains(.vibrato) {
            inner += "<ornaments><wavy-line type=\"start\"/></ornaments>"
        }
        if note.techniques.contains(.accentuated) {
            inner += "<articulations><accent/></articulations>"
        }
        if note.techniques.contains(.heavyAccent) {
            inner += "<articulations><strong-accent/></articulations>"
        }
        if note.techniques.contains(.staccato) {
            inner += "<articulations><staccato/></articulations>"
        }
        guard !inner.isEmpty else { return "" }
        return "<notations>\(inner)</notations>"
    }

    /// Key-signature-aware spelling: diatonic pitches take
    /// their scale letter (Eb in Bb major, E# in F# major, Cb
    /// in Gb major); chromatic pitches spell with sharps in
    /// sharp keys and flats in flat keys. The old writer used
    /// sharps everywhere, so Eb major exported as D#.
    static func spelling(pitch: Int, keySignature: Int)
        -> (step: String, alter: Int, octave: Int) {
        let letters = ["C", "D", "E", "F", "G", "A", "B"]
        let naturalPc = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7,
                         "A": 9, "B": 11]
        let key = max(-7, min(7, keySignature))
        // Tonic letter by fifths: -7 Cb ... 0 C ... 7 C#.
        let tonicLetters = ["C", "G", "D", "A", "E", "B", "F"]
        let tonicLetter = tonicLetters[((key % 7) + 7) % 7]
        let tonicPc = ((key * 7) % 12 + 12) % 12
        let startIndex = letters.firstIndex(of: tonicLetter) ?? 0
        let majorSteps = [0, 2, 4, 5, 7, 9, 11]
        var diatonic: [Int: (String, Int)] = [:]
        for (offset, step) in majorSteps.enumerated() {
            let letter = letters[(startIndex + offset) % 7]
            let pc = (tonicPc + step) % 12
            var alter = pc - (naturalPc[letter] ?? 0)
            if alter > 6 { alter -= 12 }
            if alter < -6 { alter += 12 }
            diatonic[pc] = (letter, alter)
        }
        let pitchClass = ((pitch % 12) + 12) % 12
        let step: String
        let alter: Int
        if let found = diatonic[pitchClass] {
            step = found.0
            alter = found.1
        } else if key < 0 {
            let flatSteps = ["C", "D", "D", "E", "E", "F", "G",
                             "G", "A", "A", "B", "B"]
            let flatAlters = [0, -1, 0, -1, 0, 0, -1, 0, -1, 0,
                              -1, 0]
            step = flatSteps[pitchClass]
            alter = flatAlters[pitchClass]
        } else {
            let sharpSteps = ["C", "C", "D", "D", "E", "F", "F",
                              "G", "G", "A", "A", "B"]
            let sharpAlters = [0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1, 0]
            step = sharpSteps[pitchClass]
            alter = sharpAlters[pitchClass]
        }
        let octave = (pitch - alter - (naturalPc[step] ?? 0)) / 12 - 1
        return (step, alter, octave)
    }

    private static func pitchXml(_ pitch: Int,
                                 keySignature: Int) -> String {
        let spelled = spelling(pitch: pitch,
                               keySignature: keySignature)
        var out = "<pitch><step>\(spelled.step)</step>"
        if spelled.alter != 0 {
            out += "<alter>\(spelled.alter)</alter>"
        }
        out += "<octave>\(spelled.octave)</octave></pitch>"
        return out
    }

    private static func noteTypeName(_ duration: NoteDuration) -> String {
        switch duration {
        case .whole: return "whole"
        case .half: return "half"
        case .quarter: return "quarter"
        case .eighth: return "eighth"
        case .sixteenth: return "16th"
        case .thirtySecond: return "32nd"
        case .sixtyFourth: return "64th"
        }
    }

    /// Minimal chord-name -> <harmony> conversion (root + kind).
    private static func harmonyXml(name: String) -> String? {
        let roots: [(String, String, Int)] = [
            ("C#", "C", 1), ("Db", "D", -1), ("D#", "D", 1),
            ("Eb", "E", -1), ("F#", "F", 1), ("Gb", "G", -1),
            ("G#", "G", 1), ("Ab", "A", -1), ("A#", "A", 1),
            ("Bb", "B", -1), ("C", "C", 0), ("D", "D", 0),
            ("E", "E", 0), ("F", "F", 0), ("G", "G", 0),
            ("A", "A", 0), ("B", "B", 0),
        ]
        for (prefix, step, alter) in roots where name.hasPrefix(prefix) {
            let suffix = String(name.dropFirst(prefix.count))
                .split(separator: "/").first.map(String.init) ?? ""
            let kind: String
            switch suffix {
            case "": kind = "major"
            case "m", "min": kind = "minor"
            case "7": kind = "dominant"
            case "maj7", "M7": kind = "major-seventh"
            case "m7", "min7": kind = "minor-seventh"
            case "dim": kind = "diminished"
            case "aug": kind = "augmented"
            case "sus4": kind = "suspended-fourth"
            case "sus2": kind = "suspended-second"
            case "5": kind = "power"
            case "6": kind = "major-sixth"
            case "m6": kind = "minor-sixth"
            case "9": kind = "dominant-ninth"
            case "add9": kind = "major-ninth"
            default: kind = "other"
            }
            var out = "      <harmony><root><root-step>\(step)</root-step>"
            if alter != 0 {
                out += "<root-alter>\(alter)</root-alter>"
            }
            out += "</root><kind>\(kind)</kind></harmony>\n"
            return out
        }
        return nil
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
