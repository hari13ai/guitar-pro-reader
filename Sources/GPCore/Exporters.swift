import Foundation

// MARK: - WAV writer (16-bit PCM, interleaved stereo)

public enum WavWriter {
    /// Encodes interleaved stereo Float samples (-1...1) as a
    /// standard RIFF/WAVE 16-bit PCM file.
    public static func data(samples: [Float], sampleRate: Double) -> Data {
        let channels = 2
        let bitsPerSample = 16
        let frameCount = samples.count / channels
        let byteRate = Int(sampleRate) * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize = frameCount * blockAlign

        var data = Data()
        data.reserveCapacity(44 + dataSize)
        func appendASCII(_ text: String) { data.append(contentsOf: text.utf8) }
        func appendU32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func appendU16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        appendASCII("RIFF")
        appendU32(UInt32(36 + dataSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(UInt16(channels))
        appendU32(UInt32(Int(sampleRate)))
        appendU32(UInt32(byteRate))
        appendU16(UInt16(blockAlign))
        appendU16(UInt16(bitsPerSample))
        appendASCII("data")
        appendU32(UInt32(dataSize))
        for sample in samples.prefix(frameCount * channels) {
            let clamped = max(-1, min(1, sample))
            appendU16(UInt16(bitPattern: Int16(clamped * 32767)))
        }
        return data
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
                let bpm = Int(score.tempo.rounded())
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
                if voiceIndex > 0 {
                    // Rewind to the measure start for the next voice.
                    let total = voiceDuration(of: measure.voices[0])
                    out += "      <backup><duration>\(total)</duration>"
                        + "</backup>\n"
                }
                for beat in voice {
                    out += beatXml(beat: beat, track: track,
                                   voice: voiceIndex + 1)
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
                                voice: Int) -> String {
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
                out += "      <note>"
                if noteIndex > 0 { out += "<chord/>" }
                let pitch = track.pitch(for: note) ?? 60
                out += pitchXml(pitch)
                out += "<duration>\(units)</duration>"
                    + "<voice>\(voice)</voice><type>\(typeName)</type>"
                out += dotsXml(beat)
                out += timeModificationXml(beat)
                if note.techniques.contains(.tie) {
                    out += "<tie type=\"stop\"/>"
                }
                out += notationsXml(note: note)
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
        String(repeating: "<dot/>", count: max(0, beat.dots))
    }

    private static func timeModificationXml(_ beat: Beat) -> String {
        guard beat.tupletNotes > 0, beat.tupletInTimeOf > 0 else {
            return ""
        }
        return "<time-modification><actual-notes>\(beat.tupletNotes)"
            + "</actual-notes><normal-notes>\(beat.tupletInTimeOf)"
            + "</normal-notes></time-modification>"
    }

    private static func notationsXml(note: Note) -> String {
        var inner = ""
        if note.techniques.contains(.tie) {
            inner += "<tied type=\"stop\"/>"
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

    private static func pitchXml(_ pitch: Int) -> String {
        // Sharp spelling; key-signature-aware spelling is a known
        // approximation noted in the loss report via .tones only
        // when other losses exist.
        let steps = ["C", "C", "D", "D", "E", "F", "F", "G", "G", "A",
                     "A", "B"]
        let alters = [0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1, 0]
        let pitchClass = ((pitch % 12) + 12) % 12
        let octave = pitch / 12 - 1
        var out = "<pitch><step>\(steps[pitchClass])</step>"
        if alters[pitchClass] != 0 {
            out += "<alter>\(alters[pitchClass])</alter>"
        }
        out += "<octave>\(octave)</octave></pitch>"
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
