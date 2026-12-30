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
                                capoSimulation: Int = 0) -> Data {
        MidiWriter.data(for: score, transpose: transpose,
                        capoSimulation: capoSimulation)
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
            element += "<Property name=\"HarmonicType\"><Enable/></Property>"
        }
        if note.techniques.contains(.slide) {
            element += "<Property name=\"Slide\"><Enable/></Property>"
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
            let value = Int((note.bendSemitones * 50).rounded())
            element += "<Bend><OriginOffset>0</OriginOffset><OriginValue>0</OriginValue>"
                + "<MiddleOffset>50</MiddleOffset><MiddleValue>\(value)</MiddleValue>"
                + "<DestinationOffset>100</DestinationOffset>"
                + "<DestinationValue>\(value)</DestinationValue></Bend>"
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
        switch velocity {
        case ..<34: return "PPP"
        case ..<46: return "PP"
        case ..<59: return "P"
        case ..<73: return "MP"
        case ..<88: return "MF"
        case ..<103: return "F"
        case ..<116: return "FF"
        default: return "FFF"
        }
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

    static func data(for score: Score, transpose: Int,
                     capoSimulation: Int) -> Data {
        var tracksData: [Data] = [conductorTrack(score: score)]
        for (index, track) in score.tracks.enumerated() {
            tracksData.append(noteTrack(
                score: score, track: track, index: index,
                transpose: transpose, capoSimulation: capoSimulation))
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

    private static func tick(_ quarter: Double) -> Int {
        Int((quarter * Double(ticksPerQuarter)).rounded())
    }

    private static func conductorTrack(score: Score) -> Data {
        var events: [(tick: Int, bytes: [UInt8])] = []
        for point in score.effectiveTempoMap {
            let microseconds = Int(60_000_000 / max(1, point.bpm))
            events.append((tick(point.quarter),
                           [0xFF, 0x51, 0x03,
                            UInt8((microseconds >> 16) & 0xFF),
                            UInt8((microseconds >> 8) & 0xFF),
                            UInt8(microseconds & 0xFF)]))
        }
        let starts = score.measureStartQuarters()
        var lastSignature: (Int, Int)?
        if let first = score.tracks.first {
            for (index, measure) in first.measures.enumerated() {
                let signature = (measure.timeSignatureNumerator,
                                 measure.timeSignatureDenominator)
                if lastSignature == nil
                    || lastSignature!.0 != signature.0
                    || lastSignature!.1 != signature.1 {
                    let power = Int(log2(Double(max(1, signature.1))))
                    events.append((tick(starts[safe: index] ?? 0),
                                   [0xFF, 0x58, 0x04,
                                    UInt8(clamping: signature.0),
                                    UInt8(max(0, power)), 24, 8]))
                    lastSignature = signature
                }
                if let section = measure.sectionName {
                    let bytes = [UInt8](section.utf8)
                    events.append((tick(starts[safe: index] ?? 0),
                                   [0xFF, 0x06, UInt8(min(127, bytes.count))]
                                    + Array(bytes.prefix(127))))
                }
            }
        }
        return serialize(events: events)
    }

    private static func noteTrack(score: Score, track: Track, index: Int,
                                  transpose: Int,
                                  capoSimulation: Int) -> Data {
        let channel = track.isPercussion
            ? 9 : (index % 16 == 9 ? 10 : index % 16)
        var events: [(tick: Int, bytes: [UInt8])] = []
        let nameBytes = [UInt8](track.name.utf8)
        events.append((0, [0xFF, 0x03, UInt8(min(127, nameBytes.count))]
            + Array(nameBytes.prefix(127))))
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
                if change.bank != track.midiBank, change.bank > 0 {
                    events.append((tick(quarter),
                                   [UInt8(0xB0 | channel), 0,
                                    UInt8(clamping: change.bank / 128)]))
                    events.append((tick(quarter),
                                   [UInt8(0xB0 | channel), 32,
                                    UInt8(clamping: change.bank % 128)]))
                }
                events.append((tick(quarter),
                               [UInt8(0xC0 | channel),
                                UInt8(clamping: change.program)]))
            }
            events.append((0, [UInt8(0xB0 | channel), 7,
                               UInt8(min(127, max(0, Int(track.volume * 127))))]))
            events.append((0, [UInt8(0xB0 | channel), 10,
                               UInt8(min(127, max(0,
                                   Int((track.pan + 1) / 2 * 127))))]))
        }
        let pitchOffset = track.isPercussion
            ? 0 : transpose + (track.tuning.count >= 4 ? capoSimulation : 0)
        let measureStarts = score.measureStartQuarters()
        var active: [Int: (startTick: Int, velocity: Int)] = [:]
        var pendingEnds: [Int: Int] = [:]

        func closeNote(pitch: Int, endTick: Int) {
            guard let started = active.removeValue(forKey: pitch) else { return }
            events.append((started.startTick,
                           [UInt8(0x90 | channel), UInt8(clamping: pitch),
                            UInt8(clamping: started.velocity)]))
            events.append((max(endTick, started.startTick + 1),
                           [UInt8(0x80 | channel), UInt8(clamping: pitch), 0]))
        }

        for (measureIndex, measure) in track.measures.enumerated() {
            let measureStart = measureStarts[safe: measureIndex]
                ?? Double(measureIndex * 4)
            for voice in measure.voices {
                var cursor = measureStart
                for beat in voice {
                    let startTick = tick(cursor)
                    let endTick = tick(cursor + beat.quarterNotes)
                    if !beat.isRest {
                        for note in beat.notes
                        where !note.techniques.contains(.deadNote) {
                            guard let basePitch = track.pitch(for: note)
                            else { continue }
                            let pitch = basePitch + pitchOffset
                            guard pitch >= 0, pitch <= 127 else { continue }
                            if note.techniques.contains(.tie),
                               active[pitch] != nil {
                                pendingEnds[pitch] = endTick
                                continue
                            }
                            closeNote(pitch: pitch, endTick: startTick)
                            active[pitch] = (startTick,
                                             min(127, max(1, note.velocity)))
                            pendingEnds[pitch] = endTick
                        }
                    }
                    cursor += beat.quarterNotes
                }
            }
            let measureEndTick = tick(measureStart + measure.quarterNotes)
            for (pitch, endTick) in pendingEnds
            where endTick <= measureEndTick {
                closeNote(pitch: pitch, endTick: endTick)
                pendingEnds.removeValue(forKey: pitch)
            }
        }
        for (pitch, endTick) in pendingEnds {
            closeNote(pitch: pitch, endTick: endTick)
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
