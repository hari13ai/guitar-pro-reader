import Foundation

// MARK: - GPIF XML parser (GP6 .gpx / GP7 .gp / GP8 .gp)
//
// GPIF is a set of flat, ID-linked tables:
//   MasterBars -> Bars (one per staff) -> Voices -> Beats -> Notes
//   Beats reference shared Rhythms (GP7/8) or carry Duration inline (GP6).
//
// Conventions that matter:
//  * Tuning pitches are listed from the LOWEST string to the highest.
//  * A note's String property is 0-based from the lowest string.
//  * Our model uses string 1 = highest, tuning highest-first, so both
//    are reversed on import (and reversed back on export).
//
// Instrument data is read from its own elements only, following the
// import logic of alphaTab (CoderLine/alphaTab, MPL-2.0; logic
// studied, no code copied): the first Sounds/Sound gives the starting
// MIDI Program + MSB/LSB bank, a Sound automation in the first bar
// overrides that start, later Sound automations become program
// changes, and percussion is GeneralMidi table="Percussion", an
// InstrumentSet Type of drumKit, or PrimaryChannel 9 (0-based).
// Searching the whole track subtree for the first "Program"/"Type"
// picked up unrelated elements (a second Sound, an Element type).

public enum GpifParser {
    public static func parse(_ data: Data, sourceFormat: String) throws -> Score {
        let root = try XMLTree.parse(data)
        guard root.name == "GPIF" else {
            throw ScoreError.corrupted("gpif-root")
        }

        var score = Score(sourceFormat: sourceFormat)
        if let info = root.child("Score") {
            score.title = info.childText("Title")
            score.subtitle = info.childText("SubTitle")
            score.artist = info.childText("Artist")
            score.album = info.childText("Album")
            score.composer = info.childText("Music")
        }
        score.tempo = parseTempo(root) ?? 120
        let tempoPoints = parseTempoMap(root)

        let bars = table(root, container: "Bars", element: "Bar")
        let voices = table(root, container: "Voices", element: "Voice")
        let beats = table(root, container: "Beats", element: "Beat")
        let notes = table(root, container: "Notes", element: "Note")
        let rhythms = table(root, container: "Rhythms", element: "Rhythm")
        let masterBars = root.child("MasterBars")?.children(named: "MasterBar") ?? []

        // Track skeletons first (name / tuning / program), measures after,
        // because MasterBar.Bars lists one bar id per staff in track order.
        var tracks: [Track] = []
        var staffCounts: [Int] = []
        let trackNodes = root.child("Tracks")?.children(named: "Track") ?? []
        var trackSounds: [[SoundInfo]] = []
        for trackNode in trackNodes {
            let (track, sounds) = parseTrackHeader(trackNode)
            tracks.append(track)
            trackSounds.append(sounds)
            let staves = trackNode.child("Staves")?.children(named: "Staff").count ?? 1
            staffCounts.append(max(1, staves))
        }
        if tracks.isEmpty {
            throw ScoreError.corrupted("gpif-no-tracks")
        }

        // Flatten staff index -> track index. A track normally has one staff
        // (two for piano-style tracks; we merge extra staves into the track
        // as additional voices of the same measure).
        var staffToTrack: [Int] = []
        for (index, count) in staffCounts.enumerated() {
            staffToTrack.append(contentsOf: repeatElement(index, count: count))
        }

        var dynamicState: [String: Int] = [:]
        for masterBar in masterBars {
            let (numerator, denominator) = parseTimeSignature(masterBar.childText("Time"))
            let section = masterBar.child("Section")?.childText("Text")
            let repeatNode = masterBar.child("Repeat")
            let repeatStart = repeatNode.map {
                $0.child("Start") != nil || $0.attributes["start"] == "true"
            } ?? false
            var repeatEndCount = 0
            if let end = repeatNode?.child("End") {
                repeatEndCount = Int(end.attributes["count"] ?? "") ?? 2
            } else if let count = repeatNode?.attributes["count"] {
                repeatEndCount = Int(count) ?? 0
            }
            let alternateEndings = Int(masterBar.childText("AlternateEndings")) ?? 0
            let keySignature = parseKeySignature(masterBar)
            let barIds = intList(masterBar.childText("Bars"))

            var measuresByTrack: [Int: Measure] = [:]
            for (staffIndex, barId) in barIds.enumerated() {
                let trackIndex = staffIndex < staffToTrack.count
                    ? staffToTrack[staffIndex]
                    : min(staffIndex, tracks.count - 1)
                var measure = measuresByTrack[trackIndex]
                    ?? Measure(numerator: numerator, denominator: denominator,
                               voices: [], sectionName: section,
                               repeatStart: repeatStart,
                               repeatEndCount: repeatEndCount,
                               alternateEndings: alternateEndings,
                               keySignature: keySignature)
                if barId >= 0, let barNode = bars[barId] {
                    let voiceIds = intList(barNode.childText("Voices"))
                        .filter { $0 >= 0 }
                    for voiceId in voiceIds {
                        guard let voiceNode = voices[voiceId] else { continue }
                        let beatIds = intList(voiceNode.childText("Beats"))
                        let voiceIndex = measure.voices.count
                        let dynamicKey = "\(trackIndex):\(voiceIndex)"
                        let parsedBeats = beatIds.compactMap { beatId -> Beat? in
                            guard let beatNode = beats[beatId] else { return nil }
                            return parseBeat(beatNode, notes: notes, rhythms: rhythms,
                                             stringCount: tracks[trackIndex].stringCount,
                                             dynamicState: &dynamicState,
                                             dynamicKey: dynamicKey)
                        }
                        // Filter empty voices so notes in voice 1 are not
                        // hidden behind an empty voice 0 (audit B2).
                        if !parsedBeats.isEmpty {
                            measure.voices.append(parsedBeats)
                        }
                    }
                }
                if measure.voices.isEmpty {
                    measure.voices = [[Beat(duration: .whole, isRest: true)]]
                }
                measuresByTrack[trackIndex] = measure
            }
            for index in tracks.indices {
                let measure = measuresByTrack[index]
                    ?? Measure(numerator: numerator, denominator: denominator,
                               voices: [[Beat(duration: .whole, isRest: true)]],
                               sectionName: section,
                               repeatStart: repeatStart,
                               repeatEndCount: repeatEndCount,
                               alternateEndings: alternateEndings,
                               keySignature: keySignature)
                tracks[index].measures.append(measure)
            }
        }

        // Sound automations (after measures exist, so a Position
        // fraction can become a quarter offset): bar 0 / position 0
        // sets the starting program+bank, later ones are program
        // changes. Percussion keeps program 0.
        for index in tracks.indices {
            applySoundAutomations(node: trackNodes[index],
                                  sounds: trackSounds[index],
                                  track: &tracks[index])
        }

        score.tracks = tracks
        if !tempoPoints.isEmpty {
            let starts = score.measureStartQuarters()
            var points: [TempoPoint] = tempoPoints.map { point in
                let bar = min(max(0, point.bar), max(0, starts.count - 1))
                let measureQuarters = tracks.first?.measures[safe: bar]?.quarterNotes ?? 4
                return TempoPoint(
                    quarter: (starts[safe: bar] ?? 0) + point.position * measureQuarters,
                    bpm: point.bpm)
            }
            points.sort { $0.quarter < $1.quarter }
            if let first = points.first, first.quarter > 0 {
                points.insert(TempoPoint(quarter: 0, bpm: score.tempo), at: 0)
            }
            score.tempoMap = points
            if let first = points.first { score.tempo = first.bpm }
        } else {
            score.tempoMap = [TempoPoint(quarter: 0, bpm: score.tempo)]
        }
        return score
    }

    // MARK: Pieces

    private static func parseTempo(_ root: XMLNode) -> Double? {
        // GP7/8: MasterTrack/Automations/Automation[Type=Tempo]/Value "120 2"
        if let automations = root.child("MasterTrack")?.child("Automations") {
            for automation in automations.children(named: "Automation")
            where automation.childText("Type") == "Tempo" {
                let first = automation.childText("Value")
                    .split(separator: " ").first.map(String.init) ?? ""
                if let value = Double(first), value > 0 { return value }
            }
        }
        // GP6 sometimes stores it on the score / master track directly.
        for name in ["Tempo", "MasterTempo"] {
            if let text = root.child("Score")?.childText(name),
               let value = Double(text), value > 0 {
                return value
            }
        }
        return nil
    }

    /// One Sounds/Sound entry: identity for Sound-automation matching
    /// ("Path;Name;Role") plus its MIDI program/bank.
    struct SoundInfo {
        var name: String
        var path: String
        var role: String
        var program: Int
        var bank: Int
    }

    private static func parseTrackHeader(_ node: XMLNode)
        -> (Track, [SoundInfo]) {
        var track = Track(name: node.childText("Name"))
        if track.name.isEmpty { track.name = "Track" }
        track.shortName = node.childText("ShortName")

        // Tuning: GP7/8 keeps it on the staff, GP6 on the track itself.
        // Search the whole track subtree for the Tuning property.
        if let property = findProperty(in: node, named: "Tuning") {
            let pitches = intList(property.childText("Pitches"))
            if !pitches.isEmpty {
                track.tuning = pitches.reversed() // file: low->high, model: high->low
            }
        }
        if let property = findProperty(in: node, named: "CapoFret")
            ?? findProperty(in: node, named: "Capo") {
            track.capo = Int(property.childText("Fret")) ?? Int(property.text) ?? 0
        }

        // Sounds/Sound/MIDI, scoped: the first Sound is the starting
        // instrument (a Sound automation may override it below).
        var sounds: [SoundInfo] = []
        for sound in node.child("Sounds")?.children(named: "Sound") ?? [] {
            let midi = sound.child("MIDI")
            let msb = Int(midi?.childText("MSB") ?? "") ?? 0
            let lsb = Int(midi?.childText("LSB") ?? "") ?? 0
            sounds.append(SoundInfo(
                name: sound.childText("Name"),
                path: sound.childText("Path"),
                role: sound.childText("Role"),
                program: min(127, max(0,
                    Int(midi?.childText("Program") ?? "") ?? 0)),
                bank: max(0, msb) * 128 + max(0, lsb)))
        }
        if let first = sounds.first {
            track.midiProgram = first.program
            track.midiBank = first.bank
        } else if let program = Int(
            node.child("GeneralMidi")?.childText("Program") ?? "") {
            // GP6-style fallback, still scoped to GeneralMidi.
            track.midiProgram = min(127, max(0, program))
        }

        // InstrumentSet/Type and MIDI routing, scoped to their own
        // elements. PrimaryChannel is 0-based in GPIF.
        track.instrumentType = node.child("InstrumentSet")?
            .childText("Type") ?? ""
        let generalMidi = node.child("GeneralMidi")
        let midiConnection = node.child("MidiConnection")
        track.midiPort = max(0, Int(midiConnection?.childText("Port")
            ?? "") ?? 0)
        let primaryChannel = Int(midiConnection?
            .childText("PrimaryChannel") ?? "")
            ?? Int(generalMidi?.childText("PrimaryChannel") ?? "")
        if let primaryChannel {
            track.midiChannel = min(15, max(0, primaryChannel))
        }
        let instrumentRef = node.child("Instrument")?
            .attributes["ref"] ?? ""
        if generalMidi?.attributes["table"] == "Percussion"
            || track.instrumentType == "drumKit"
            || primaryChannel == 9
            || instrumentRef.lowercased().contains("drm")
            || GpBinaryParser.hasDrumName(track.name) {
            track.isPercussion = true
            track.midiProgram = 0
        }
        // Volume/Pan written by our own .gp exporter (round-trip).
        if let property = findProperty(in: node, named: "Volume"),
           let value = Double(property.childText("Volume")) {
            track.volume = min(1.2, max(0, value))
        }
        if let property = findProperty(in: node, named: "Pan"),
           let value = Double(property.childText("Pan")) {
            track.pan = min(1, max(-1, value))
        }
        return (track, sounds)
    }

    /// Applies Track/Automations Sound entries to a parsed track.
    private static func applySoundAutomations(node: XMLNode,
                                              sounds: [SoundInfo],
                                              track: inout Track) {
        guard let automations = node.child("Automations") else { return }
        for automation in automations.children(named: "Automation")
        where automation.childText("Type") == "Sound" {
            let value = automation.childText("Value")
            // Value is "Path;Name;Role" (GP7/8); tolerate a bare
            // sound name or a numeric index into Sounds.
            let parts = value.split(separator: ";",
                                    omittingEmptySubsequences: false)
                .map(String.init)
            let sound = sounds.first {
                parts.count >= 2 && $0.path == parts[0]
                    && $0.name == parts[1]
            } ?? sounds.first { $0.name == value }
                ?? sounds.first { parts.count >= 2 && $0.name == parts[1] }
                ?? Int(value).flatMap { sounds[safe: $0] }
            guard let sound, !track.isPercussion else { continue }
            let bar = Int(automation.childText("Bar")) ?? 0
            let position = Double(automation.childText("Position")) ?? 0
            if bar == 0, position == 0 {
                track.midiProgram = sound.program
                track.midiBank = sound.bank
            } else {
                let measureQuarters = track.measures[safe: bar]?
                    .quarterNotes ?? 4
                let offset = position * measureQuarters
                track.programChanges.removeAll {
                    $0.measure == bar && $0.quarterOffset == offset
                }
                track.programChanges.append(ProgramChange(
                    measure: bar, quarterOffset: offset,
                    program: sound.program, bank: sound.bank))
            }
        }
        track.programChanges.sort {
            ($0.measure, $0.quarterOffset) < ($1.measure, $1.quarterOffset)
        }
    }

    private static func parseBeat(_ node: XMLNode, notes: [Int: XMLNode],
                                  rhythms: [Int: XMLNode], stringCount: Int,
                                  dynamicState: inout [String: Int],
                                  dynamicKey: String) -> Beat {
        var beat = Beat()
        // Rhythm: GP7/8 shared table, GP6 inline Duration/Dots/Tuplet.
        if let ref = node.child("Rhythm")?.attributes["ref"],
           let rhythmId = Int(ref), let rhythm = rhythms[rhythmId] {
            beat.duration = NoteDuration(gpifName: rhythm.childText("NoteValue")) ?? .quarter
            if let dots = rhythm.child("AugmentationDot")?.attributes["count"] {
                beat.dots = Int(dots) ?? 0
            }
            if let tuplet = rhythm.child("PrimaryTuplet") {
                beat.tupletNotes = Int(tuplet.attributes["num"] ?? "") ?? 0
                beat.tupletInTimeOf = Int(tuplet.attributes["den"] ?? "") ?? 0
            }
        } else {
            beat.duration = NoteDuration(gpifName: node.childText("Duration")) ?? .quarter
            beat.dots = Int(node.childText("Dots")) ?? 0
            if let tuplet = node.child("Tuplet") {
                beat.tupletNotes = Int(tuplet.childText("Number")) ?? 0
                beat.tupletInTimeOf = Int(tuplet.childText("NumberOfNotes")) ?? 0
                if beat.tupletInTimeOf == 0, beat.tupletNotes > 0 {
                    // Common tuplets: 3 in time of 2, 5/6/7 in time of 4, 9 in time of 8.
                    beat.tupletInTimeOf = beat.tupletNotes == 3 ? 2
                        : (beat.tupletNotes <= 7 ? 4 : 8)
                }
            }
        }
        if let text = node.child("Text")?.text, !text.isEmpty {
            beat.text = text
        }
        if let chord = node.child("Chord") {
            let name = chord.childText("Name")
            let fretsText = chord.childText("Frets").isEmpty
                ? chord.childText("Diagram") : chord.childText("Frets")
            if !name.isEmpty {
                beat.chordName = name
                beat.chordFrets = intList(fretsText)
            }
        }
        // Hairpin (渐强/渐弱): GPIF marks every beat under the
        // wedge with <Hairpin>Crescendo|Decrescendo</Hairpin>.
        let hairpinText = node.childText("Hairpin")
            .trimmingCharacters(in: .whitespaces).lowercased()
        switch hairpinText {
        case "crescendo": beat.hairpin = .crescendo
        case "decrescendo", "diminuendo": beat.hairpin = .decrescendo
        default: break
        }
        // Beat-level technique elements/properties (whole-beat palm
        // mute / let ring / vibrato / harmonic / fade-in in some
        // GP versions) apply to every note of the beat.
        var beatTechniques: Technique = []
        for child in node.children {
            switch child.name {
            case "PalmMuted": beatTechniques.insert(.palmMute)
            case "LetRing": beatTechniques.insert(.letRing)
            case "Vibrato", "WideVibrato":
                beatTechniques.insert(.vibrato)
            case "Harmonic": beatTechniques.insert(.harmonic)
            case "FadeIn": beatTechniques.insert(.fadeIn)
            case "Staccato": beatTechniques.insert(.staccato)
            case "Accent": beatTechniques.insert(.accentuated)
            case "HeavyAccent": beatTechniques.insert(.heavyAccent)
            default: break
            }
        }
        if let properties = node.child("Properties") {
            for property in properties.children(named: "Property") {
                switch property.attributes["name"] {
                case "PalmMuted": beatTechniques.insert(.palmMute)
                case "LetRing": beatTechniques.insert(.letRing)
                case "Vibrato": beatTechniques.insert(.vibrato)
                case "HarmonicType", "Harmonic":
                    beatTechniques.insert(.harmonic)
                case "FadeIn": beatTechniques.insert(.fadeIn)
                case "Hairpin":
                    let value = property.text
                        .trimmingCharacters(in: .whitespaces)
                        .lowercased()
                    if value.contains("crescendo"),
                       !value.contains("decrescendo") {
                        beat.hairpin = .crescendo
                    } else if value.contains("decrescendo")
                                || value.contains("diminuendo") {
                        beat.hairpin = .decrescendo
                    }
                default: break
                }
            }
        }
        let noteIds = intList(node.childText("Notes"))
        beat.notes = noteIds.compactMap { noteId in
            guard let noteNode = notes[noteId] else { return nil }
            return parseNote(noteNode, stringCount: stringCount)
        }
        if !beatTechniques.isEmpty {
            for index in beat.notes.indices {
                beat.notes[index].techniques.formUnion(beatTechniques)
            }
        }
        // Dynamic marking (PP..FFF) -> velocity, inherited per voice.
        let dynamics = ["PPP": 28, "PP": 40, "P": 52, "MP": 66,
                        "MF": 80, "F": 95, "FF": 110, "FFF": 122]
        let dynamicText = node.childText("Dynamic")
            .trimmingCharacters(in: .whitespaces).uppercased()
        if let velocity = dynamics[dynamicText] {
            dynamicState[dynamicKey] = velocity
        }
        if let velocity = dynamicState[dynamicKey] {
            for index in beat.notes.indices {
                beat.notes[index].velocity = velocity
            }
        }
        beat.isRest = beat.notes.isEmpty
        return beat
    }

    private static func parseNote(_ node: XMLNode, stringCount: Int) -> Note? {
        var gpString: Int?
        var fret: Int?
        var techniques: Technique = []
        var bendSemitones = 0.0
        var leftFinger: Int?
        var rightFinger: Int?

        if let properties = node.child("Properties") {
            for property in properties.children(named: "Property") {
                switch property.attributes["name"] {
                case "String":
                    gpString = Int(property.childText("String"))
                case "Fret":
                    fret = Int(property.childText("Fret"))
                case "Muted":
                    techniques.insert(.deadNote)
                case "Ghost":
                    techniques.insert(.ghostNote)
                case "PalmMuted":
                    techniques.insert(.palmMute)
                case "LetRing":
                    techniques.insert(.letRing)
                case "Vibrato":
                    techniques.insert(.vibrato)
                case "HarmonicType", "Harmonic":
                    techniques.insert(.harmonic)
                case "Slide":
                    techniques.insert(.slide)
                case "HopoOrigin":
                    techniques.insert(.hammerOn)
                case "HopoDestination":
                    techniques.insert(.pullOff)
                case "Accent":
                    techniques.insert(.accentuated)
                case "HeavyAccent":
                    techniques.insert(.heavyAccent)
                case "Staccato":
                    techniques.insert(.staccato)
                case "DeadNote":
                    techniques.insert(.deadNote)
                case "GhostNote":
                    techniques.insert(.ghostNote)
                case "FadeIn":
                    techniques.insert(.fadeIn)
                case "LeftFingering":
                    leftFinger = fingerValue(
                        property.childText("LeftFingering").isEmpty
                            ? property.text
                            : property.childText("LeftFingering"))
                case "RightFingering":
                    rightFinger = fingerValue(
                        property.childText("RightFingering").isEmpty
                            ? property.text
                            : property.childText("RightFingering"))
                case "Bended":
                    techniques.insert(.bend)
                case "BendOriginValue", "BendMiddleValue", "BendDestinationValue":
                    // GPIF bend values: 100 = one whole tone.
                    if let value = Double(property.childText("Float")) {
                        bendSemitones = max(bendSemitones, value / 50.0)
                        techniques.insert(.bend)
                    }
                default:
                    break
                }
            }
        }
        // Technique elements (presence-based in GPIF).
        for child in node.children {
            switch child.name {
            case "Tie":
                if child.child("Destination") != nil { techniques.insert(.tie) }
            case "Hopo":
                // Origin = this note starts a hammer/pull; direction is
                // resolved by pitch comparison in the renderer, so record
                // hammerOn as the generic slur marker plus pullOff when
                // the file says so explicitly.
                techniques.insert(.hammerOn)
            case "Slide":
                techniques.insert(.slide)
            case "Bend":
                techniques.insert(.bend)
                // GPIF bend values: 100 = one whole tone.
                let values = ["OriginValue", "MiddleValue", "DestinationValue"]
                    .compactMap { Double(child.childText($0)) }
                if let peak = values.max() {
                    bendSemitones = peak / 50.0
                }
            case "Vibrato", "WideVibrato":
                techniques.insert(.vibrato)
            case "PalmMuted":
                techniques.insert(.palmMute)
            case "LetRing":
                techniques.insert(.letRing)
            case "DeadNote", "Muted":
                techniques.insert(.deadNote)
            case "GhostNote":
                techniques.insert(.ghostNote)
            case "Accent":
                techniques.insert(.accentuated)
            case "HeavyAccent":
                techniques.insert(.heavyAccent)
            case "FadeIn":
                techniques.insert(.fadeIn)
            case "Staccato":
                techniques.insert(.staccato)
            case "Harmonic":
                techniques.insert(.harmonic)
            case "LeftFingering":
                // <LeftFingering>A</LeftFingering>: a letter, not a
                // number (see fingerValue).
                leftFinger = fingerValue(child.text)
            case "RightFingering":
                rightFinger = fingerValue(child.text)
            default:
                break
            }
        }

        guard let gpStringValue = gpString, let fretValue = fret else {
            // Non-fretted note (e.g. piano/drum staff): keep it playable by
            // mapping its pitch property if present, else skip the note.
            if let midiText = findProperty(in: node, named: "Midi")?.childText("Number"),
               let pitch = Int(midiText) {
                return Note(string: 1, fret: 0, techniques: techniques,
                             explicitPitch: pitch,
                             leftFinger: leftFinger,
                             rightFinger: rightFinger)
            }
            // GP6 non-fretted notes carry Tone/Step + Octave/Number
            // (verified against real files: pitch = octave*12 + step).
            if let toneProperty = findProperty(in: node, named: "Tone"),
               let octaveProperty = findProperty(in: node, named: "Octave") {
                let toneText = toneProperty.childText("Step").isEmpty
                    ? toneProperty.childText("Tone") : toneProperty.childText("Step")
                let octaveText = octaveProperty.childText("Number").isEmpty
                    ? octaveProperty.childText("Octave") : octaveProperty.childText("Number")
                if let tone = Int(toneText), let octave = Int(octaveText) {
                    let pitch = octave * 12 + tone
                    return Note(string: 1, fret: 0,
                                techniques: techniques,
                                explicitPitch: pitch,
                                leftFinger: leftFinger,
                                rightFinger: rightFinger)
                }
            }
            // GP6 drum notes: Element/Variation -> GM drum pitch.
            if let elementText = findProperty(in: node, named: "Element")?
                .childText("Element"), let element = Int(elementText) {
                let variationText = findProperty(in: node, named: "Variation")?
                    .childText("Variation") ?? ""
                let variation = Int(variationText) ?? 0
                if let pitch = gp6DrumPitch(element: element,
                                             variation: variation) {
                    return Note(string: 1, fret: 0,
                                techniques: techniques,
                                explicitPitch: pitch,
                                leftFinger: leftFinger,
                                rightFinger: rightFinger)
                }
            }
            return nil
        }
        // File string 0 = lowest; model string 1 = highest.
        let string = max(1, min(stringCount, stringCount - gpStringValue))
        if fretValue < 0 {
            // Dead/muted note encoded as fret -1; draw x, not 0/?.
            techniques.insert(.deadNote)
        }
        return Note(string: string, fret: fretValue,
                    techniques: techniques, bendSemitones: bendSemitones,
                    leftFinger: leftFinger, rightFinger: rightFinger)
    }


    /// GPIF fingering letter -> model finger (0 thumb ... 4
    /// little). The letters are the Spanish p-i-m-a system plus
    /// C for the little finger: P = pulgar (thumb), I = indice
    /// (index), M = medio (middle), A = anular (ring), C =
    /// chico (little) -- so A is the ring finger (3), not the
    /// index. Full words and T (thumb) are accepted defensively.
    static func fingerValue(_ text: String) -> Int? {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased() {
        case "P", "T", "THUMB": return 0
        case "I", "INDEX": return 1
        case "M", "MIDDLE": return 2
        case "A", "RING", "ANULAR": return 3
        case "C", "LITTLE", "PINKY", "CHICO": return 4
        default: return nil
        }
    }

    private static func parseTempoMap(_ root: XMLNode)
        -> [(bar: Int, position: Double, bpm: Double)] {
        guard let automations = root.child("MasterTrack")?.child("Automations")
        else { return [] }
        var points: [(bar: Int, position: Double, bpm: Double)] = []
        for automation in automations.children(named: "Automation")
        where automation.childText("Type") == "Tempo" {
            let first = automation.childText("Value")
                .split(separator: " ").first.map(String.init) ?? ""
            guard let bpm = Double(first), bpm > 0 else { continue }
            points.append((bar: Int(automation.childText("Bar")) ?? 0,
                           position: Double(automation.childText("Position")) ?? 0,
                           bpm: bpm))
        }
        return points
    }

    private static func parseKeySignature(_ masterBar: XMLNode) -> Int {
        if let node = masterBar.child("KeySignature") {
            if let count = Int(node.childText("AccidentalCount")) {
                return count
            }
            if let count = Int(node.attributes["accidentalCount"] ?? "") {
                return count
            }
        }
        if let key = masterBar.child("Key"),
           let count = Int(key.childText("AccidentalCount")) {
            return count
        }
        return 0
    }

    private static func gp6DrumPitch(element: Int, variation: Int) -> Int? {
        switch element {
        case 0: return 36
        case 1: return variation == 1 ? 40 : 38
        case 2: return 37
        case 3: return 39
        case 4: return 41
        case 5: return 43
        case 6: return 45
        case 7: return 47
        case 8: return 48
        case 9: return 50
        case 10: return variation >= 2 ? 46 : 42
        case 11: return 44
        case 12: return 57
        case 13: return 49
        case 14: return 55
        case 15: return variation >= 2 ? 53 : 51
        case 16: return 52
        default: return min(81, 35 + element)
        }
    }

    // MARK: Helpers

    private static func table(_ root: XMLNode, container: String,
                              element: String) -> [Int: XMLNode] {
        var result: [Int: XMLNode] = [:]
        for node in root.child(container)?.children(named: element) ?? [] {
            if let id = Int(node.attributes["id"] ?? "") {
                result[id] = node
            }
        }
        return result
    }

    private static func intList(_ text: String) -> [Int] {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            .compactMap { Int($0) }
    }

    private static func parseTimeSignature(_ text: String) -> (Int, Int) {
        let parts = text.split(separator: "/")
        guard parts.count == 2,
              let numerator = Int(parts[0]), let denominator = Int(parts[1]),
              numerator > 0, denominator > 0 else {
            return (4, 4)
        }
        return (numerator, denominator)
    }

    private static func findProperty(in node: XMLNode, named name: String) -> XMLNode? {
        if node.name == "Property", node.attributes["name"] == name {
            return node
        }
        for child in node.children {
            if let found = findProperty(in: child, named: name) { return found }
        }
        return nil
    }

}

// MARK: - Tiny XML tree on top of Foundation's XMLParser

final class XMLNode {
    let name: String
    let attributes: [String: String]
    var children: [XMLNode] = []
    var textParts: [String] = []

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    var text: String {
        textParts.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .repairingMojibake()
    }

    func child(_ name: String) -> XMLNode? {
        children.first { $0.name == name }
    }

    func children(named name: String) -> [XMLNode] {
        children.filter { $0.name == name }
    }

    func childText(_ name: String) -> String {
        child(name)?.text ?? ""
    }
}

enum XMLTree {
    static func parse(_ data: Data) throws -> XMLNode {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse(), let root = delegate.root else {
            let detail = parser.parserError?.localizedDescription ?? "xml-parse-error"
            throw ScoreError.corrupted("gpif-xml: \(detail)")
        }
        return root
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var root: XMLNode?
        private var stack: [XMLNode] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String]) {
            let node = XMLNode(name: elementName, attributes: attributeDict)
            if let parent = stack.last {
                parent.children.append(node)
            } else {
                root = node
            }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.textParts.append(string)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            if !stack.isEmpty { stack.removeLast() }
        }
    }
}
