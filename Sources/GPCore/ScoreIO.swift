import Foundation

// MARK: - Format detection, .gp saving, MIDI export

public enum ScoreIO {
    /// Parses any supported Guitar Pro file by sniffing its content
    /// (extension is only a hint).
    public static func parse(data: Data, filename: String = "") throws -> Score {
        guard data.count >= 4 else { throw ScoreError.corrupted("file-too-short") }
        let magic = [UInt8](data.prefix(4))

        if magic == [0x50, 0x4B, 0x03, 0x04] { // "PK\x03\x04" ZIP -> .gp
            let entries = try ZipArchive.entries(in: data)
            guard let gpif = entries.first(where: {
                $0.name == "Content/score.gpif" || $0.name.hasSuffix("score.gpif")
            }) else {
                throw ScoreError.corrupted("zip-no-gpif")
            }
            return try GpifParser.parse(gpif.data, sourceFormat: "GP7/8 (.gp)")
        }
        if GpxContainer.isGpx(data) {
            let gpif = try GpxContainer.extractScoreGpif(from: data)
            return try GpifParser.parse(gpif, sourceFormat: "GP6 (.gpx)")
        }
        // Binary GP3/4/5: version string after a length byte.
        let head = String(bytes: data.prefix(31), encoding: .isoLatin1) ?? ""
        if head.contains("GUITAR PRO") || head.contains("GUITARE PRO") {
            return try GpBinaryParser.parse(data)
        }
        // Raw GPIF XML (some tools export score.gpif directly).
        if let text = String(data: data.prefix(512), encoding: .utf8),
           text.contains("<GPIF") {
            return try GpifParser.parse(data, sourceFormat: "GPIF XML")
        }
        throw ScoreError.unrecognizedFormat
    }

    // MARK: Save as .gp (ZIP + GPIF XML)

    public static func gpData(for score: Score) -> Data {
        let xml = GpifWriter.xml(for: score)
        return ZipArchive.archive(entries: [
            (name: "Content/score.gpif", data: Data(xml.utf8)),
        ])
    }

    // MARK: MIDI export

    public static func midiData(for score: Score, transpose: Int = 0,
                                capoSimulation: Int = 0,
                                expandRepeats: Bool = false) -> Data {
        MidiWriter.data(for: score, transpose: transpose,
                        capoSimulation: capoSimulation,
                        expandRepeats: expandRepeats)
    }
}

// MARK: - GPIF writer

enum GpifWriter {
    static func xml(for score: Score) -> String {
        var rhythms: [(duration: NoteDuration, dots: Int, tupletNotes: Int, tupletInTimeOf: Int)] = []
        func rhythmId(for beat: Beat) -> Int {
            let key = (beat.duration, beat.dots, beat.tupletNotes, beat.tupletInTimeOf)
            if let index = rhythms.firstIndex(where: {
                $0.duration == key.0 && $0.dots == key.1
                    && $0.tupletNotes == key.2 && $0.tupletInTimeOf == key.3
            }) {
                return index
            }
            rhythms.append(key)
            return rhythms.count - 1
        }

        var noteXml: [String] = []
        var beatXml: [String] = []
        var voiceXml: [String] = []
        var barXml: [String] = []
        // barIds[measure][track]
        var barIds: [[Int]] = Array(
            repeating: Array(repeating: -1, count: score.tracks.count),
            count: score.measureCount)

        for (trackIndex, track) in score.tracks.enumerated() {
            for (measureIndex, measure) in track.measures.enumerated() {
                var voiceIds: [Int] = []
                for voice in measure.voices {
                    var beatIds: [Int] = []
                    for beat in voice {
                        var noteIds: [Int] = []
                        for note in beat.notes {
                            let id = noteXml.count
                            noteIds.append(id)
                            noteXml.append(noteElement(note, stringCount: track.stringCount, id: id))
                        }
                        let beatId = beatXml.count
                        beatIds.append(beatId)
                        var element = "<Beat id=\"\(beatId)\">"
                        element += "<Rhythm ref=\"\(rhythmId(for: beat))\"/>"
                        if !noteIds.isEmpty {
                            element += "<Notes>"
                                + noteIds.map(String.init).joined(separator: " ")
                                + "</Notes>"
                        }
                        if let text = beat.text {
                            element += "<Text>\(escape(text))</Text>"
                        }
                        if let chordName = beat.chordName {
                            element += "<Chord><Name>\(escape(chordName))</Name>"
                            if !beat.chordFrets.isEmpty {
                                element += "<Frets>"
                                    + beat.chordFrets.map(String.init)
                                        .joined(separator: " ")
                                    + "</Frets>"
                            }
                            element += "</Chord>"
                        }
                        if let velocity = beat.notes.map(\.velocity).max() {
                            element += "<Dynamic>\(dynamicName(velocity))</Dynamic>"
                        }
                        if let hairpin = beat.hairpin {
                            element += "<Hairpin>"
                                + (hairpin == .crescendo
                                   ? "Crescendo" : "Decrescendo")
                                + "</Hairpin>"
                        }
                        element += "</Beat>"
                        beatXml.append(element)
                    }
                    let voiceId = voiceXml.count
                    voiceIds.append(voiceId)
                    voiceXml.append("<Voice id=\"\(voiceId)\"><Beats>"
                        + beatIds.map(String.init).joined(separator: " ")
                        + "</Beats></Voice>")
                }
                let barId = barXml.count
                if measureIndex < barIds.count {
                    barIds[measureIndex][trackIndex] = barId
                }
                barXml.append("<Bar id=\"\(barId)\"><Voices>"
                    + voiceIds.map(String.init).joined(separator: " ")
                    + "</Voices></Bar>")
            }
        }

        var masterBarXml: [String] = []
        for measureIndex in 0..<score.measureCount {
            let reference = score.tracks.first?.measures[safe: measureIndex]
            let numerator = reference?.timeSignatureNumerator ?? 4
            let denominator = reference?.timeSignatureDenominator ?? 4
            var element = "<MasterBar><Time>\(numerator)/\(denominator)</Time>"
            if let reference {
                if reference.keySignature != 0 {
                    element += "<KeySignature><AccidentalCount>"
                        + "\(reference.keySignature)</AccidentalCount></KeySignature>"
                }
                if reference.repeatStart || reference.repeatEndCount > 0 {
                    element += "<Repeat>"
                    if reference.repeatStart { element += "<Start/>" }
                    if reference.repeatEndCount > 0 {
                        element += "<End count=\"\(reference.repeatEndCount)\"/>"
                    }
                    element += "</Repeat>"
                }
                if reference.alternateEndings != 0 {
                    element += "<AlternateEndings>"
                        + "\(reference.alternateEndings)</AlternateEndings>"
                }
                if let section = reference.sectionName {
                    element += "<Section><Text>\(escape(section))</Text></Section>"
                }
            }
            element += "<Bars>"
                + barIds[measureIndex].map(String.init).joined(separator: " ")
                + "</Bars></MasterBar>"
            masterBarXml.append(element)
        }

        var trackXml: [String] = []
        for (index, track) in score.tracks.enumerated() {
            // File order is lowest string first.
            let pitches = track.tuning.reversed().map(String.init).joined(separator: " ")
            trackXml.append("""
            <Track id="\(index)"><Name>\(escape(track.name))</Name>\
            <ShortName>\(escape(track.shortName))</ShortName>\
            <Properties>\
            <Property name="Volume"><Volume>\(track.volume)</Volume></Property>\
            <Property name="Pan"><Pan>\(track.pan)</Pan></Property>\
            </Properties>\
            <Staves><Staff><Properties>\
            <Property name="Tuning"><Pitches>\(pitches)</Pitches></Property>\
            <Property name="CapoFret"><Fret>\(track.capo)</Fret></Property>\
            </Properties></Staff></Staves>\
            <Sounds><Sound><Name>\(escape(track.name))</Name>\
            <MIDI><LSB>\(track.midiBank % 128)</LSB>\
            <MSB>\(track.midiBank / 128)</MSB>\
            <Program>\(track.midiProgram)</Program></MIDI></Sound></Sounds></Track>
            """)
        }

        var rhythmXml: [String] = []
        for (index, rhythm) in rhythms.enumerated() {
            var element = "<Rhythm id=\"\(index)\"><NoteValue>\(rhythm.duration.gpifName)</NoteValue>"
            if rhythm.dots > 0 {
                element += "<AugmentationDot count=\"\(rhythm.dots)\"/>"
            }
            if rhythm.tupletNotes > 0, rhythm.tupletInTimeOf > 0 {
                element += "<PrimaryTuplet num=\"\(rhythm.tupletNotes)\" den=\"\(rhythm.tupletInTimeOf)\"/>"
            }
            element += "</Rhythm>"
            rhythmXml.append(element)
        }

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <GPIF>
        <Score><Title>\(escape(score.title))</Title><SubTitle>\(escape(score.subtitle))</SubTitle>\
        <Artist>\(escape(score.artist))</Artist><Album>\(escape(score.album))</Album>\
        <Music>\(escape(score.composer))</Music></Score>
        <MasterTrack><Automations>\(automationXml(score: score))</Automations></MasterTrack>
        <Tracks>\(trackXml.joined())</Tracks>
        <MasterBars>\(masterBarXml.joined())</MasterBars>
        <Bars>\(barXml.joined())</Bars>
        <Voices>\(voiceXml.joined())</Voices>
        <Beats>\(beatXml.joined())</Beats>
        <Notes>\(noteXml.joined())</Notes>
        <Rhythms>\(rhythmXml.joined())</Rhythms>
        </GPIF>
        """
    }

    private static func noteElement(_ note: Note, stringCount: Int, id: Int) -> String {
        // Model string 1 = highest; file string 0 = lowest.
        let gpString = max(0, stringCount - note.string)
        var element = "<Note id=\"\(id)\"><Properties>"
        if let explicit = note.explicitPitch {
            element += "<Property name=\"Midi\"><Number>\(explicit)</Number></Property>"
        } else {
            element += "<Property name=\"String\"><String>\(gpString)</String></Property>"
            element += "<Property name=\"Fret\"><Fret>\(note.fret)</Fret></Property>"
        }
        if note.techniques.contains(.deadNote) {
            element += "<Property name=\"Muted\"><Enable/></Property>"
        }
        if note.techniques.contains(.ghostNote) {
            element += "<Property name=\"Ghost\"><Enable/></Property>"
        }
        if note.techniques.contains(.palmMute) {
            element += "<Property name=\"PalmMuted\"><Enable/></Property>"
        }
        if note.techniques.contains(.letRing) {
            element += "<Property name=\"LetRing\"><Enable/></Property>"
        }
        if note.techniques.contains(.vibrato) {
            element += "<Property name=\"Vibrato\"><Enable/></Property>"
        }
        if note.techniques.contains(.harmonic) {
            let kind = note.harmonicType ?? .natural
            element += "<Property name=\"HarmonicType\">"
                + "<HarmonicType>\(kind.rawValue.capitalized)"
                + "</HarmonicType></Property>"
        }
        if note.techniques.contains(.slide) {
            // Flags bitmask matching the reader: 1 shift,
            // 2 legato, 4 out-down, 8 out-up, 16 in-from-below,
            // 32 in-from-above.
            let flags: Int
            switch note.slideType {
            case .shift: flags = 1
            case .legato, nil: flags = 2
            case .outDown: flags = 4
            case .outUp: flags = 8
            case .intoFromBelow: flags = 16
            case .intoFromAbove: flags = 32
            }
            element += "<Property name=\"Slide\"><Flags>\(flags)"
                + "</Flags></Property>"
        }
        if note.techniques.contains(.hammerOn) {
            element += "<Property name=\"HopoOrigin\"><Enable/></Property>"
        }
        if note.techniques.contains(.pullOff) {
            element += "<Property name=\"HopoDestination\"><Enable/></Property>"
        }
        element += "</Properties>"
        // Fingering elements (letters P/I/M/A/C = thumb...little),
        // the form GPIF readers (incl. ours) parse back.
        let fingerLetters = ["P", "I", "M", "A", "C"]
        if let left = note.leftFinger, fingerLetters.indices.contains(left) {
            element += "<LeftFingering>\(fingerLetters[left])</LeftFingering>"
        }
        if let right = note.rightFinger,
           fingerLetters.indices.contains(right) {
            element += "<RightFingering>\(fingerLetters[right])</RightFingering>"
        }
        if note.techniques.contains(.tie) {
            element += "<Tie><Destination/></Tie>"
        }
        if note.techniques.contains(.bend) {
            let peak = Int((note.bendSemitones * 50).rounded())
            let origin = Int(((note.bendOriginSemitones ?? 0) * 50)
                .rounded())
            let destination = Int(
                ((note.bendDestinationSemitones
                    ?? note.bendSemitones) * 50).rounded())
            element += "<Bend><OriginOffset>0</OriginOffset>"
                + "<OriginValue>\(origin)</OriginValue>"
                + "<MiddleOffset>50</MiddleOffset>"
                + "<MiddleValue>\(peak)</MiddleValue>"
                + "<DestinationOffset>100</DestinationOffset>"
                + "<DestinationValue>\(destination)</DestinationValue></Bend>"
        }
        if note.techniques.contains(.accentuated) { element += "<Accent/>" }
        if note.techniques.contains(.heavyAccent) {
            element += "<HeavyAccent/>"
        }
        if note.techniques.contains(.staccato) { element += "<Staccato/>" }
        if note.techniques.contains(.fadeIn) { element += "<FadeIn/>" }
        element += "</Note>"
        return element
    }

    private static func dynamicName(_ velocity: Int) -> String {
        Dynamics.name(velocity: velocity)
    }

    private static func automationXml(score: Score) -> String {
        let starts = score.measureStartQuarters()
        var xml = ""
        for point in score.effectiveTempoMap {
            var bar = 0
            var position = 0.0
            for (index, start) in starts.enumerated()
            where point.quarter >= start {
                bar = index
                let measureQuarters = score.tracks.first?
                    .measures[safe: index]?.quarterNotes ?? 4
                position = measureQuarters > 0
                    ? (point.quarter - start) / measureQuarters : 0
            }
            xml += "<Automation><Type>Tempo</Type><Linear>false</Linear>"
                + "<Bar>\(bar)</Bar><Position>\(position)</Position>"
                + "<Visible>true</Visible>"
                + "<Value>\(Int(point.bpm.rounded())) 2</Value></Automation>"
        }
        return xml
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - Standard MIDI File writer (format 1)
//
// Conductor track carries the full tempo map and every time-signature
// change (audit B9).

enum MidiWriter {
    private static let ticksPerQuarter = 480

    /// One performance segment: score quarters [start, end)
    /// placed at `expandedStart` on the export timeline.
    private struct Segment {
        var scoreStart: Double
        var scoreEnd: Double
        var expandedStart: Double
    }

    static func data(for score: Score, transpose: Int,
                     capoSimulation: Int,
                     expandRepeats: Bool = false) -> Data {
        let segments = makeSegments(score: score,
                                    expandRepeats: expandRepeats)
        // Channel allocation: melodic tracks get distinct
        // channels (skipping 9); past 15 melodic tracks the
        // channel set repeats on the next MIDI port (meta
        // 0x21), so no two tracks ever collide on one port.
        let melodicChannels = (0..<16).filter { $0 != 9 }
        var melodicIndex = 0
        var assignments: [(channel: Int, port: Int)] = []
        for track in score.tracks {
            if track.isPercussion {
                assignments.append((9, 0))
            } else {
                assignments.append((
                    melodicChannels[melodicIndex % melodicChannels.count],
                    melodicIndex / melodicChannels.count))
                melodicIndex += 1
            }
        }
        var tracksData: [Data] = [conductorTrack(score: score,
                                                 segments: segments)]
        for (index, track) in score.tracks.enumerated() {
            tracksData.append(noteTrack(
                score: score, track: track,
                channel: assignments[index].channel,
                port: assignments[index].port,
                transpose: transpose, capoSimulation: capoSimulation,
                segments: segments))
        }
        var out = Data()
        out.append(contentsOf: [UInt8]("MThd".utf8))
        appendU32(6, to: &out)
        appendU16(1, to: &out)
        appendU16(tracksData.count, to: &out)
        appendU16(ticksPerQuarter, to: &out)
        for track in tracksData {
            out.append(contentsOf: [UInt8]("MTrk".utf8))
            appendU32(track.count, to: &out)
            out.append(track)
        }
        return out
    }

    private static func makeSegments(score: Score,
                                     expandRepeats: Bool) -> [Segment] {
        if expandRepeats,
           let expanded = RepeatExpander.segments(score: score) {
            var segments: [Segment] = []
            var cursor = 0.0
            for segment in expanded {
                segments.append(Segment(
                    scoreStart: segment.scoreStart,
                    scoreEnd: segment.scoreEnd,
                    expandedStart: cursor))
                cursor += segment.scoreEnd - segment.scoreStart
            }
            if !segments.isEmpty { return segments }
        }
        return [Segment(scoreStart: 0,
                        scoreEnd: score.totalQuarters,
                        expandedStart: 0)]
    }

    /// Every expanded-timeline position a score quarter sounds
    /// at (once per repeat pass covering it).
    private static func expandedPositions(
        of quarter: Double, segments: [Segment]) -> [Double] {
        segments.compactMap { segment in
            quarter >= segment.scoreStart - 1e-9
                && quarter < segment.scoreEnd - 1e-9
                ? segment.expandedStart + (quarter - segment.scoreStart)
                : nil
        }
    }

    private static func tick(_ quarter: Double) -> Int {
        Int((quarter * Double(ticksPerQuarter)).rounded())
    }

    private static func conductorTrack(score: Score,
                                       segments: [Segment]) -> Data {
        var events: [(tick: Int, bytes: [UInt8])] = []
        for point in score.effectiveTempoMap {
            let microseconds = Int(60_000_000 / max(1, point.bpm))
            for position in expandedPositions(of: point.quarter,
                                              segments: segments) {
                events.append((tick(position),
                               [0xFF, 0x51, 0x03,
                                UInt8((microseconds >> 16) & 0xFF),
                                UInt8((microseconds >> 8) & 0xFF),
                                UInt8(microseconds & 0xFF)]))
            }
        }
        let starts = score.measureStartQuarters()
        if let first = score.tracks.first {
            var lastSignature: (Int, Int)?
            // Walk measures in performance order so a signature
            // change inside a repeat is emitted on each pass
            // only when it actually changes.
            var orderedMeasures: [(measure: Measure, position: Double)] = []
            for segment in segments {
                for (index, measure) in first.measures.enumerated() {
                    let start = starts[safe: index] ?? 0
                    if start >= segment.scoreStart - 1e-9,
                       start < segment.scoreEnd - 1e-9 {
                        orderedMeasures.append((
                            measure,
                            segment.expandedStart
                                + (start - segment.scoreStart)))
                    }
                }
            }
            for (measure, position) in orderedMeasures {
                let signature = (measure.timeSignatureNumerator,
                                 measure.timeSignatureDenominator)
                if lastSignature == nil
                    || lastSignature!.0 != signature.0
                    || lastSignature!.1 != signature.1 {
                    let power = Int(log2(Double(max(1, signature.1))))
                    events.append((tick(position),
                                   [0xFF, 0x58, 0x04,
                                    UInt8(clamping: signature.0),
                                    UInt8(max(0, power)), 24, 8]))
                    lastSignature = signature
                }
                if let section = measure.sectionName {
                    let bytes = [UInt8](section.utf8)
                    events.append((tick(position),
                                   [0xFF, 0x06,
                                    UInt8(min(127, bytes.count))]
                                    + Array(bytes.prefix(127))))
                }
            }
        }
        return serialize(events: events)
    }

    /// One note to place on the timeline (already expanded for
    /// grace/tremolo/trill; ties flagged for merging).
    private struct RawNote {
        var startQuarter: Double
        var endQuarter: Double
        var pitch: Int
        var velocity: Int
        var isTieDestination: Bool
        var bendCurve: [(quarter: Double, semitones: Double)] = []
        var fadeIn: Bool = false
        var expression: Double? = nil
    }

    private static func noteTrack(score: Score, track: Track,
                                  channel: Int, port: Int,
                                  transpose: Int,
                                  capoSimulation: Int,
                                  segments: [Segment]) -> Data {
        var events: [(tick: Int, bytes: [UInt8])] = []
        let nameBytes = [UInt8](track.name.utf8)
        events.append((0, [0xFF, 0x03, UInt8(min(127, nameBytes.count))]
            + Array(nameBytes.prefix(127))))
        if port > 0 {
            events.append((0, [0xFF, 0x21, 0x01, UInt8(clamping: port)]))
        }
        if !track.isPercussion {
            if track.midiBank > 0 {
                events.append((0, [UInt8(0xB0 | channel), 0,
                                   UInt8(clamping: track.midiBank / 128)]))
                events.append((0, [UInt8(0xB0 | channel), 32,
                                   UInt8(clamping: track.midiBank % 128)]))
            }
            events.append((0, [UInt8(0xC0 | channel),
                               UInt8(min(127, max(0, track.midiProgram)))]))
            let starts = score.measureStartQuarters()
            for change in track.programChanges {
                let quarter = (starts[safe: change.measure]
                    ?? Double(change.measure * 4)) + change.quarterOffset
                for position in expandedPositions(of: quarter,
                                                  segments: segments) {
                    if change.bank != track.midiBank, change.bank > 0 {
                        events.append((tick(position),
                                       [UInt8(0xB0 | channel), 0,
                                        UInt8(clamping: change.bank / 128)]))
                        events.append((tick(position),
                                       [UInt8(0xB0 | channel), 32,
                                        UInt8(clamping: change.bank % 128)]))
                    }
                    events.append((tick(position),
                                   [UInt8(0xC0 | channel),
                                    UInt8(clamping: change.program)]))
                }
            }
            events.append((0, [UInt8(0xB0 | channel), 7,
                               UInt8(min(127, max(0, Int(track.volume * 127))))]))
            events.append((0, [UInt8(0xB0 | channel), 10,
                               UInt8(min(127, max(0,
                                   Int((track.pan + 1) / 2 * 127))))]))
            // Pitch-bend range +-12 semitones (RPN 0), so bend
            // and slide curves below mean what they say.
            events.append((0, [UInt8(0xB0 | channel), 101, 0]))
            events.append((0, [UInt8(0xB0 | channel), 100, 0]))
            events.append((0, [UInt8(0xB0 | channel), 6, 12]))
            events.append((0, [UInt8(0xB0 | channel), 38, 0]))
            events.append((0, [UInt8(0xB0 | channel), 101, 127]))
            events.append((0, [UInt8(0xB0 | channel), 100, 127]))
        }
        let pitchOffset = track.isPercussion
            ? 0 : transpose + (track.fretted ? capoSimulation : 0)
        let measureStarts = score.measureStartQuarters()

        // Hairpin gain per beat (same ramp as playback).
        var hairpinGain: [UUID: Double] = [:]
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
                    let phase = Double(index - runStart) / Double(span)
                    hairpinGain[beats[index].id] = kind == .crescendo
                        ? 0.6 + 0.52 * phase : 1.12 - 0.52 * phase
                }
                runStart = runEnd + 1
            }
        }

        // Collect raw notes per voice (slide targets need the
        // voice sequence).
        var raw: [RawNote] = []
        for voiceIndex in 0..<voiceCount {
            var flatBeats: [(beat: Beat, start: Double)] = []
            for (measureIndex, measure) in track.measures.enumerated()
            where voiceIndex < measure.voices.count {
                var cursor = measureStarts[safe: measureIndex] ?? 0
                for beat in measure.voices[voiceIndex] {
                    flatBeats.append((beat, cursor))
                    cursor += beat.quarterNotes
                }
            }
            for (beatIndex, entry) in flatBeats.enumerated() {
                let beat = entry.beat
                let beatStart = entry.start
                if beat.isRest || beat.notes.isEmpty { continue }
                let bpm = score.tempo(atQuarter: beatStart)
                let secondsPerQuarter = 60 / max(20, bpm)
                let ordered = beat.notes.sorted { $0.string > $1.string }
                for (noteIndex, note) in ordered.enumerated() {
                    if note.techniques.contains(.deadNote) { continue }
                    guard let basePitch = track.soundingPitch(for: note)
                    else { continue }
                    let pitch = basePitch + pitchOffset
                    guard pitch >= 0, pitch <= 127 else { continue }
                    // Strum delay matches playback: 11 ms per
                    // string, fretted chords only, written
                    // direction honored.
                    let strumIndex = beat.strumDirection == -1
                        ? ordered.count - 1 - noteIndex : noteIndex
                    let strumQuarters = ordered.count > 1 && track.fretted
                        ? Double(strumIndex) * 0.011 / secondsPerQuarter
                        : 0
                    let start = beatStart + strumQuarters
                    let end = beatStart + beat.quarterNotes
                    let gain = hairpinGain[beat.id] ?? 1
                    let velocity = min(127, max(1, Int(
                        (Double(note.velocity) * gain).rounded())))
                    // Slide target: next note on the same string.
                    var slideDelta: Double?
                    if note.techniques.contains(.slide),
                       let written = track.pitch(for: note) {
                        for next in flatBeats[(beatIndex + 1)...] {
                            if let target = next.beat.notes.first(
                                where: {
                                    $0.string == note.string
                                        && !$0.techniques
                                            .contains(.deadNote)
                                }),
                               let targetPitch = track.pitch(
                                   for: target) {
                                slideDelta = Double(
                                    targetPitch - written)
                                break
                            }
                            if !next.beat.notes.isEmpty { break }
                        }
                    }
                    func bendCurve(
                        from curveStart: Double,
                        to curveEnd: Double
                    ) -> [(quarter: Double, semitones: Double)] {
                        guard note.techniques.contains(.bend)
                                || note.techniques.contains(.slide)
                        else { return [] }
                        return [0.0, 0.3, 0.6, 1.0].map { progress in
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
                            return (curveStart
                                        + (curveEnd - curveStart)
                                            * progress,
                                    semitones)
                        }
                    }
                    // Grace note just before the beat.
                    if let graceFret = note.graceFret, track.fretted,
                       let open = track.tuning[safe: note.string - 1] {
                        let gracePitch = open + track.capo + graceFret
                            + pitchOffset
                        if (0...127).contains(gracePitch) {
                            let graceQuarters = min(
                                0.12, max(0.05,
                                          beat.quarterNotes
                                              * secondsPerQuarter * 0.3))
                                / secondsPerQuarter
                            raw.append(RawNote(
                                startQuarter: start - graceQuarters,
                                endQuarter: start,
                                pitch: gracePitch,
                                velocity: note.graceVelocity
                                    ?? max(1, velocity - 12),
                                isTieDestination: false))
                        }
                    }
                    if note.techniques.contains(.tremoloPicking),
                       !track.isPercussion {
                        let period = note.tremoloPeriodQuarters ?? 0.25
                        let repeats = max(1, min(32, Int(
                            (beat.quarterNotes / max(0.03, period))
                                .rounded())))
                        let step = beat.quarterNotes / Double(repeats)
                        for repeatIndex in 0..<repeats {
                            raw.append(RawNote(
                                startQuarter: start
                                    + Double(repeatIndex) * step,
                                endQuarter: start
                                    + Double(repeatIndex + 1) * step,
                                pitch: pitch, velocity: velocity,
                                isTieDestination: false))
                        }
                    } else if note.techniques.contains(.trill),
                              !track.isPercussion,
                              let trillFret = note.trillFret {
                        let period = note.trillPeriodQuarters ?? 0.125
                        let segmentsCount = max(2, min(64, Int(
                            (beat.quarterNotes / max(0.03, period))
                                .rounded())))
                        let step = beat.quarterNotes
                            / Double(segmentsCount)
                        let trillPitch = pitch + (trillFret - note.fret)
                        for segment in 0..<segmentsCount {
                            let segmentPitch = segment % 2 == 0
                                ? pitch : trillPitch
                            guard (0...127).contains(segmentPitch)
                            else { continue }
                            raw.append(RawNote(
                                startQuarter: start
                                    + Double(segment) * step,
                                endQuarter: start
                                    + Double(segment + 1) * step,
                                pitch: segmentPitch,
                                velocity: velocity,
                                isTieDestination: false))
                        }
                    } else {
                        raw.append(RawNote(
                            startQuarter: start,
                            endQuarter: end,
                            pitch: pitch, velocity: velocity,
                            isTieDestination: note.techniques
                                .contains(.tie),
                            bendCurve: bendCurve(from: start, to: end),
                            fadeIn: note.techniques.contains(.fadeIn),
                            expression: hairpinGain[beat.id].map {
                                min(1, $0 / 1.12)
                            }))
                    }
                }
            }
        }

        // Place raw notes on the expanded timeline in performance
        // order. Ties merge into the active note of the same
        // pitch wherever they fall -- across barlines and repeat
        // passes alike; a note is closed at its own end tick,
        // never truncated at a measure boundary.
        var placed: [RawNote] = []
        for segment in segments {
            for note in raw
            where note.startQuarter >= segment.scoreStart - 1e-9
                && note.startQuarter < segment.scoreEnd - 1e-9 {
                var copy = note
                let shift = segment.expandedStart - segment.scoreStart
                copy.startQuarter += shift
                copy.endQuarter += shift
                copy.bendCurve = note.bendCurve.map {
                    ($0.quarter + shift, $0.semitones)
                }
                placed.append(copy)
            }
        }
        placed.sort {
            ($0.startQuarter, $0.pitch) < ($1.startQuarter, $1.pitch)
        }

        var active: [Int: (startTick: Int, velocity: Int,
                           endTick: Int)] = [:]
        func closeNote(pitch: Int, endTick: Int) {
            guard let started = active.removeValue(forKey: pitch)
            else { return }
            events.append((started.startTick,
                           [UInt8(0x90 | channel),
                            UInt8(clamping: pitch),
                            UInt8(clamping: started.velocity)]))
            events.append((max(endTick, started.startTick + 1),
                           [UInt8(0x80 | channel),
                            UInt8(clamping: pitch), 0]))
        }
        func bendEvent(tick bendTick: Int, semitones: Double) {
            let value = min(16383, max(0, Int(
                8192 + semitones / 12 * 8192)))
            events.append((bendTick,
                           [UInt8(0xE0 | channel),
                            UInt8(value & 0x7F),
                            UInt8((value >> 7) & 0x7F)]))
        }
        for note in placed {
            let startTick = tick(note.startQuarter)
            let endTick = tick(note.endQuarter)
            if note.isTieDestination, active[note.pitch] != nil {
                active[note.pitch]?.endTick = max(
                    active[note.pitch]?.endTick ?? endTick, endTick)
                continue
            }
            if let existing = active[note.pitch] {
                closeNote(pitch: note.pitch,
                          endTick: min(existing.endTick, startTick))
            }
            active[note.pitch] = (startTick, note.velocity, endTick)
            for point in note.bendCurve {
                bendEvent(tick: tick(point.quarter),
                          semitones: point.semitones)
            }
            if !note.bendCurve.isEmpty {
                bendEvent(tick: endTick, semitones: 0)
            }
            if note.fadeIn {
                // Expression swell across the note, then restore.
                for step in 0...4 {
                    let phase = Double(step) / 4
                    let value = Int(15 + 112 * pow(phase, 1.2))
                    events.append((
                        startTick + Int(Double(endTick - startTick)
                                        * phase),
                        [UInt8(0xB0 | channel), 11,
                         UInt8(clamping: value)]))
                }
                events.append((endTick,
                               [UInt8(0xB0 | channel), 11, 127]))
            } else if let expression = note.expression {
                events.append((startTick,
                               [UInt8(0xB0 | channel), 11,
                                UInt8(clamping: Int(
                                    expression * 127))]))
            }
        }
        for (pitch, started) in active {
            closeNote(pitch: pitch, endTick: started.endTick)
        }
        return serialize(events: events)
    }

    private static func serialize(events: [(tick: Int, bytes: [UInt8])]) -> Data {
        let sorted = events.sorted { a, b in
            if a.tick != b.tick { return a.tick < b.tick }
            let aOff = (a.bytes.first ?? 0) & 0xF0 == 0x80
            let bOff = (b.bytes.first ?? 0) & 0xF0 == 0x80
            return aOff && !bOff
        }
        var out = Data()
        var lastTick = 0
        for event in sorted {
            appendVariableLength(max(0, event.tick - lastTick), to: &out)
            lastTick = max(lastTick, event.tick)
            out.append(contentsOf: event.bytes)
        }
        appendVariableLength(0, to: &out)
        out.append(contentsOf: [0xFF, 0x2F, 0x00])
        return out
    }

    private static func appendVariableLength(_ value: Int, to data: inout Data) {
        var buffer: [UInt8] = [UInt8(value & 0x7F)]
        var rest = value >> 7
        while rest > 0 {
            buffer.insert(UInt8((rest & 0x7F) | 0x80), at: 0)
            rest >>= 7
        }
        data.append(contentsOf: buffer)
    }

    private static func appendU16(_ value: Int, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendU32(_ value: Int, to data: inout Data) {
        for shift in [24, 16, 8, 0] {
            data.append(UInt8((value >> shift) & 0xFF))
        }
    }
}
