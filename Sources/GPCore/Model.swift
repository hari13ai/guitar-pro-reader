import Foundation

extension String {
    /// Repair double-encoded UTF-8 mojibake ("DÃ­az" for "Díaz",
    /// as written into some GPIF files by their tabbers): if the
    /// string is all Latin-1-range scalars and reinterpreting them
    /// as UTF-8 bytes yields valid text with fewer mojibake
    /// markers, use that. Anything else is returned unchanged.
    func repairingMojibake() -> String {
        guard contains("Ã") || contains("Â") else { return self }
        let scalars = Array(unicodeScalars)
        guard scalars.allSatisfy({ $0.value < 256 }) else { return self }
        let bytes = scalars.map { UInt8($0.value) }
        guard let fixed = String(bytes: bytes, encoding: .utf8),
              fixed != self else { return self }
        func markers(_ s: String) -> Int {
            s.filter { $0 == "Ã" || $0 == "Â" }.count
        }
        return markers(fixed) < markers(self) ? fixed : self
    }
}

// MARK: - Unified score model
//
// All Guitar Pro format parsers (GP3/4/5 binary, GP6 .gpx, GP7/8 .gp,
// GP1 .gtp partial) produce this model; the .gp writer / MIDI exporter /
// synth / tab renderer all consume it. String numbering follows the tab
// convention: string 1 is the highest-pitched (thinnest) string, drawn on
// the top line. `tuning` is highest-string-first.

public enum NoteDuration: Int, Codable, CaseIterable, Comparable, Sendable {
    case whole = 1
    case half = 2
    case quarter = 4
    case eighth = 8
    case sixteenth = 16
    case thirtySecond = 32
    case sixtyFourth = 64

    public static func < (lhs: NoteDuration, rhs: NoteDuration) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var quarterNotes: Double { 4.0 / Double(rawValue) }

    public init?(gpifName: String) {
        switch gpifName {
        case "Whole": self = .whole
        case "Half": self = .half
        case "Quarter": self = .quarter
        case "Eighth": self = .eighth
        case "16th", "Sixteenth": self = .sixteenth
        case "32nd", "ThirtySecond": self = .thirtySecond
        case "64th", "SixtyFourth": self = .sixtyFourth
        default: return nil
        }
    }

    public var gpifName: String {
        switch self {
        case .whole: return "Whole"
        case .half: return "Half"
        case .quarter: return "Quarter"
        case .eighth: return "Eighth"
        case .sixteenth: return "16th"
        case .thirtySecond: return "32nd"
        case .sixtyFourth: return "64th"
        }
    }

    /// GP3/4/5 binary encoding: -2 whole, -1 half, 0 quarter, 1 eighth, ...
    public init?(binaryValue: Int) {
        switch binaryValue {
        case -2: self = .whole
        case -1: self = .half
        case 0: self = .quarter
        case 1: self = .eighth
        case 2: self = .sixteenth
        case 3: self = .thirtySecond
        case 4: self = .sixtyFourth
        default: return nil
        }
    }
}

public struct Technique: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let hammerOn = Technique(rawValue: 1 << 0)
    public static let pullOff = Technique(rawValue: 1 << 1)
    public static let slide = Technique(rawValue: 1 << 2)
    public static let bend = Technique(rawValue: 1 << 3)
    public static let vibrato = Technique(rawValue: 1 << 4)
    public static let palmMute = Technique(rawValue: 1 << 5)
    public static let deadNote = Technique(rawValue: 1 << 6)
    public static let letRing = Technique(rawValue: 1 << 7)
    public static let harmonic = Technique(rawValue: 1 << 8)
    public static let ghostNote = Technique(rawValue: 1 << 9)
    public static let accentuated = Technique(rawValue: 1 << 10)
    public static let tie = Technique(rawValue: 1 << 11)
    public static let staccato = Technique(rawValue: 1 << 12)
    /// Heavy accent (GP note flag 0x02 / GPIF HeavyAccent), drawn
    /// as ^ instead of the plain accent's >.
    public static let heavyAccent = Technique(rawValue: 1 << 13)
    /// Beat-level fade-in / volume swell (GP3-5 beat effect 0x10),
    /// stored on the beat's notes like beat vibrato/harmonic.
    public static let fadeIn = Technique(rawValue: 1 << 14)
}

/// Crescendo/decrescendo hairpin marked on a beat (GPIF
/// `<Hairpin>Crescendo|Decrescendo</Hairpin>`, one per beat under
/// the hairpin; GP3-5 has no hairpin, only fade-in). Rendered as a
/// wedge spanning the run of same-kind beats.
public enum Hairpin: String, Codable, Sendable {
    case crescendo
    case decrescendo
}

public struct Note: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// 1 = highest string.
    public var string: Int
    /// Always >= 0 (parsers clamp the -1 dead-note encoding to 0).
    public var fret: Int
    public var velocity: Int
    public var techniques: Technique
    public var bendSemitones: Double
    /// Absolute MIDI pitch for non-fretted notes (piano/drum/voice
    /// staves in GPIF). Encoding these through string/fret clamped
    /// every pitch below 64 to the open-string pitch.
    public var explicitPitch: Int?
    /// Fingering written in the score, GP encoding: 0 = thumb,
    /// 1 = index, 2 = middle, 3 = ring, 4 = little; nil = the
    /// score does not say (GP3-5 signed byte -1, GPIF element
    /// absent). GPIF letters P/I/M/A/C map to 0/1/2/3/4.
    /// Optional so scores encoded before these fields existed
    /// still decode.
    public var leftFinger: Int?
    public var rightFinger: Int?

    public init(id: UUID = UUID(), string: Int, fret: Int, velocity: Int = 95,
                techniques: Technique = [], bendSemitones: Double = 0,
                explicitPitch: Int? = nil,
                leftFinger: Int? = nil, rightFinger: Int? = nil) {
        self.id = id
        self.string = string
        self.fret = max(0, fret)
        self.velocity = min(127, max(1, velocity))
        self.techniques = techniques
        self.bendSemitones = bendSemitones
        self.explicitPitch = explicitPitch
        self.leftFinger = Self.validFinger(leftFinger)
        self.rightFinger = Self.validFinger(rightFinger)
    }

    static func validFinger(_ finger: Int?) -> Int? {
        guard let finger, (0...4).contains(finger) else { return nil }
        return finger
    }
}

public struct Beat: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var duration: NoteDuration
    public var dots: Int
    public var tupletNotes: Int
    public var tupletInTimeOf: Int
    public var isRest: Bool
    public var notes: [Note]
    /// Beat text / lyric syllable.
    public var text: String?
    /// Chord diagram attached to this beat (from the file), if any.
    /// `chordFrets` is per string, highest string first; -1 = muted.
    public var chordName: String?
    public var chordFrets: [Int]
    public var chordBaseFret: Int
    /// Hairpin (渐强/渐弱) covering this beat, if any. Optional so
    /// scores encoded before this field existed still decode.
    public var hairpin: Hairpin?

    public init(id: UUID = UUID(), duration: NoteDuration = .quarter, dots: Int = 0,
                tupletNotes: Int = 0, tupletInTimeOf: Int = 0,
                isRest: Bool = false, notes: [Note] = [], text: String? = nil,
                chordName: String? = nil, chordFrets: [Int] = [],
                chordBaseFret: Int = 0, hairpin: Hairpin? = nil) {
        self.id = id
        self.duration = duration
        self.dots = dots
        self.tupletNotes = tupletNotes
        self.tupletInTimeOf = tupletInTimeOf
        self.isRest = isRest
        self.notes = notes
        self.text = text
        self.chordName = chordName
        self.chordFrets = chordFrets
        self.chordBaseFret = chordBaseFret
        self.hairpin = hairpin
    }

    public var quarterNotes: Double {
        var value = duration.quarterNotes
        var extra = value
        for _ in 0..<max(0, dots) {
            extra /= 2
            value += extra
        }
        if tupletNotes > 0, tupletInTimeOf > 0 {
            value *= Double(tupletInTimeOf) / Double(tupletNotes)
        }
        return value
    }
}

public struct Measure: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var timeSignatureNumerator: Int
    public var timeSignatureDenominator: Int
    /// Voices with no beats are filtered out by the parsers, so voice 0 is
    /// never an empty shell hiding notes in voice 1 (audit bug B2).
    public var voices: [[Beat]]
    public var sectionName: String?
    public var repeatStart: Bool
    /// 0 = no repeat end; otherwise total passes (2 = play twice).
    public var repeatEndCount: Int
    /// Alternate-ending bitmask: bit 0 = 1st ending, bit 1 = 2nd, ...
    public var alternateEndings: Int
    /// Sharps positive, flats negative (e.g. -3 = Eb major / C minor).
    public var keySignature: Int

    public init(id: UUID = UUID(), numerator: Int = 4, denominator: Int = 4,
                voices: [[Beat]] = [[]], sectionName: String? = nil,
                repeatStart: Bool = false, repeatEndCount: Int = 0,
                alternateEndings: Int = 0, keySignature: Int = 0) {
        self.id = id
        self.timeSignatureNumerator = max(1, numerator)
        self.timeSignatureDenominator = max(1, denominator)
        let nonEmpty = voices.filter { !$0.isEmpty }
        self.voices = nonEmpty.isEmpty ? [[]] : nonEmpty
        self.sectionName = sectionName
        self.repeatStart = repeatStart
        self.repeatEndCount = repeatEndCount
        self.alternateEndings = alternateEndings
        self.keySignature = keySignature
    }

    public var beats: [Beat] { voices.first ?? [] }

    /// Index of the first voice that actually contains notes (for editing).
    public var primaryVoiceIndex: Int {
        voices.firstIndex { voice in voice.contains { !$0.notes.isEmpty } } ?? 0
    }

    public var quarterNotes: Double {
        Double(timeSignatureNumerator) * 4.0
            / Double(max(1, timeSignatureDenominator))
    }
}

/// A mid-score instrument change (GP3-5 mix-table instrument change,
/// GPIF Sound automation after the first bar). The change that sits on
/// the very first beat of the first measure is not recorded here: it
/// becomes the track's starting `midiProgram` instead (the same rule
/// alphaTab applies when importing; see GpBinaryParser/GpifParser).
public struct ProgramChange: Codable, Equatable, Sendable {
    /// 0-based measure index.
    public var measure: Int
    /// Offset from the measure start, in quarter notes.
    public var quarterOffset: Double
    /// GM program 0...127 in effect from this position on.
    public var program: Int
    /// Bank select value (MSB * 128 + LSB); 0 = default bank.
    public var bank: Int

    public init(measure: Int, quarterOffset: Double = 0,
                program: Int, bank: Int = 0) {
        self.measure = max(0, measure)
        self.quarterOffset = max(0, quarterOffset)
        self.program = min(127, max(0, program))
        self.bank = max(0, bank)
    }
}

public struct Track: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var shortName: String
    /// Starting GM program 0...127 (first-bar changes folded in).
    public var midiProgram: Int
    /// MIDI port, normalized to 0-based (GP3-5 files store 1-based,
    /// GPIF stores 0-based; parsers convert).
    public var midiPort: Int
    /// MIDI channel, normalized to 0-based (percussion = 9).
    public var midiChannel: Int
    /// Starting bank select value (MSB * 128 + LSB); 0 = default.
    public var midiBank: Int
    /// Later instrument changes, sorted by position.
    public var programChanges: [ProgramChange]
    public var isPercussion: Bool
    /// Open-string MIDI pitches, highest string first.
    public var tuning: [Int]
    public var capo: Int
    /// 0...1 (from the file; the mixer edits this)
    public var volume: Double
    /// -1...1
    public var pan: Double
    /// GPIF instrument type text when present ("" otherwise).
    public var instrumentType: String
    public var measures: [Measure]

    public init(id: UUID = UUID(), name: String, shortName: String = "",
                midiProgram: Int = 25, midiPort: Int = 0,
                midiChannel: Int = 0, midiBank: Int = 0,
                programChanges: [ProgramChange] = [],
                isPercussion: Bool = false,
                tuning: [Int] = [64, 59, 55, 50, 45, 40], capo: Int = 0,
                volume: Double = 0.8, pan: Double = 0,
                instrumentType: String = "", measures: [Measure] = []) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.midiProgram = min(127, max(0, midiProgram))
        self.midiPort = max(0, midiPort)
        self.midiChannel = min(15, max(0, midiChannel))
        self.midiBank = max(0, midiBank)
        self.programChanges = programChanges
        self.isPercussion = isPercussion
        self.tuning = tuning.isEmpty ? [64, 59, 55, 50, 45, 40] : tuning
        self.capo = capo
        self.volume = volume
        self.pan = pan
        self.instrumentType = instrumentType
        self.measures = measures
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, shortName, midiProgram, midiPort, midiChannel
        case midiBank, programChanges, isPercussion, tuning, capo
        case volume, pan, instrumentType, measures
    }

    /// Tolerant decoding: documents saved before the MIDI routing
    /// fields existed decode with the defaults above.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        shortName = try container.decodeIfPresent(String.self,
                                                  forKey: .shortName) ?? ""
        midiProgram = min(127, max(0, try container.decodeIfPresent(
            Int.self, forKey: .midiProgram) ?? 25))
        midiPort = max(0, try container.decodeIfPresent(
            Int.self, forKey: .midiPort) ?? 0)
        midiChannel = min(15, max(0, try container.decodeIfPresent(
            Int.self, forKey: .midiChannel) ?? 0))
        midiBank = max(0, try container.decodeIfPresent(
            Int.self, forKey: .midiBank) ?? 0)
        programChanges = try container.decodeIfPresent(
            [ProgramChange].self, forKey: .programChanges) ?? []
        isPercussion = try container.decodeIfPresent(
            Bool.self, forKey: .isPercussion) ?? false
        let decodedTuning = try container.decodeIfPresent(
            [Int].self, forKey: .tuning) ?? []
        tuning = decodedTuning.isEmpty ? [64, 59, 55, 50, 45, 40]
            : decodedTuning
        capo = try container.decodeIfPresent(Int.self, forKey: .capo) ?? 0
        volume = try container.decodeIfPresent(Double.self,
                                               forKey: .volume) ?? 0.8
        pan = try container.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        instrumentType = try container.decodeIfPresent(
            String.self, forKey: .instrumentType) ?? ""
        measures = try container.decodeIfPresent(
            [Measure].self, forKey: .measures) ?? []
    }

    public var stringCount: Int { max(1, tuning.count) }

    /// Program in effect at a score quarter position, following
    /// `programChanges`. `measureStarts` is Score.measureStartQuarters().
    public func program(atQuarter quarter: Double,
                        measureStarts: [Double]) -> Int {
        var program = midiProgram
        for change in programChanges {
            let start = (measureStarts[safe: change.measure]
                ?? Double(change.measure * 4)) + change.quarterOffset
            if quarter >= start - 1e-9 { program = change.program }
        }
        return program
    }

    public func pitch(for note: Note) -> Int? {
        if let explicit = note.explicitPitch { return explicit }
        guard note.string >= 1, note.string <= tuning.count else { return nil }
        return tuning[note.string - 1] + capo + max(0, note.fret)
    }

    public var noteCount: Int {
        measures.reduce(0) { sum, measure in
            sum + measure.voices.reduce(0) { $0 + $1.reduce(0) { $0 + $1.notes.count } }
        }
    }

    /// Fraction of measures containing at least one note (sparse-track test).
    public var activeMeasureFraction: Double {
        guard !measures.isEmpty else { return 0 }
        let active = measures.filter { measure in
            measure.voices.contains { $0.contains { !$0.notes.isEmpty } }
        }.count
        return Double(active) / Double(measures.count)
    }
}

public struct TempoPoint: Codable, Equatable, Sendable {
    public var quarter: Double
    public var bpm: Double
    public init(quarter: Double, bpm: Double) {
        self.quarter = quarter
        self.bpm = bpm
    }
}

public struct Score: Codable, Equatable, Sendable {
    public var title: String
    public var subtitle: String
    public var artist: String
    public var album: String
    public var composer: String
    /// Initial tempo (BPM, quarter notes). Mirrors tempoMap[0] when present.
    public var tempo: Double
    /// Tempo changes over the score, sorted by quarter, first at quarter 0.
    public var tempoMap: [TempoPoint]
    public var tracks: [Track]
    /// Language-neutral source tag: "GP7/8 (.gp)", "GP6 (.gpx)",
    /// "GP5", "GP1-partial", "demo", "GPIF XML". The UI localizes it.
    public var sourceFormat: String

    public init(title: String = "", subtitle: String = "", artist: String = "",
                album: String = "", composer: String = "", tempo: Double = 120,
                tempoMap: [TempoPoint] = [], tracks: [Track] = [],
                sourceFormat: String = "") {
        self.title = title
        self.subtitle = subtitle
        self.artist = artist
        self.album = album
        self.composer = composer
        self.tempo = tempo
        self.tempoMap = tempoMap
        self.tracks = tracks
        self.sourceFormat = sourceFormat
    }

    public var measureCount: Int { tracks.map(\.measures.count).max() ?? 0 }
    public var noteCount: Int { tracks.reduce(0) { $0 + $1.noteCount } }
    public var isPartiallyDecoded: Bool { sourceFormat == "GP1-partial" }

    public func measureStartQuarters() -> [Double] {
        guard let first = tracks.first else { return [] }
        var starts: [Double] = []
        var cursor = 0.0
        for measure in first.measures {
            starts.append(cursor)
            cursor += measure.quarterNotes
        }
        return starts
    }

    public var totalQuarters: Double {
        guard let first = tracks.first else { return 0 }
        return first.measures.reduce(0) { $0 + $1.quarterNotes }
    }

    public func measureIndex(atQuarter quarter: Double) -> Int {
        let starts = measureStartQuarters()
        var index = 0
        for (i, start) in starts.enumerated() where quarter >= start {
            index = i
        }
        return index
    }

    // MARK: Tempo map (single source of truth for all timing)

    public var effectiveTempoMap: [TempoPoint] {
        if tempoMap.isEmpty {
            return [TempoPoint(quarter: 0, bpm: max(20, tempo))]
        }
        var map = tempoMap.sorted { $0.quarter < $1.quarter }
        if map[0].quarter > 0 {
            map.insert(TempoPoint(quarter: 0, bpm: max(20, tempo)), at: 0)
        }
        return map
    }

    public func tempo(atQuarter quarter: Double) -> Double {
        var bpm = max(20, tempo)
        for point in effectiveTempoMap where point.quarter <= quarter {
            bpm = point.bpm
        }
        return max(20, bpm)
    }

    /// Seconds from quarter 0 to `quarter` at the given speed multiplier.
    public func seconds(atQuarter quarter: Double, speed: Double = 1) -> Double {
        let map = effectiveTempoMap
        var seconds = 0.0
        var previousQuarter = 0.0
        var previousBpm = map[0].bpm
        for point in map {
            if point.quarter <= 0 {
                previousBpm = point.bpm
                continue
            }
            if quarter <= point.quarter { break }
            seconds += (point.quarter - previousQuarter) * 60.0 / previousBpm
            previousQuarter = point.quarter
            previousBpm = point.bpm
        }
        seconds += max(0, quarter - previousQuarter) * 60.0 / previousBpm
        return seconds / max(0.05, speed)
    }

    /// Inverse of `seconds(atQuarter:speed:)`.
    public func quarter(atSeconds seconds: Double, speed: Double = 1) -> Double {
        let target = seconds * max(0.05, speed)
        let map = effectiveTempoMap
        var elapsed = 0.0
        var previousQuarter = 0.0
        var previousBpm = map[0].bpm
        for point in map {
            if point.quarter <= 0 {
                previousBpm = point.bpm
                continue
            }
            let segment = (point.quarter - previousQuarter) * 60.0 / previousBpm
            if target <= elapsed + segment {
                return previousQuarter + (target - elapsed) * previousBpm / 60.0
            }
            elapsed += segment
            previousQuarter = point.quarter
            previousBpm = point.bpm
        }
        return previousQuarter + (target - elapsed) * previousBpm / 60.0
    }

    /// Editing the headline tempo also rewrites tempoMap[0] (audit B4).
    public mutating func setTempo(_ bpm: Double) {
        tempo = min(400, max(20, bpm))
        if tempoMap.isEmpty {
            tempoMap = [TempoPoint(quarter: 0, bpm: tempo)]
        } else {
            tempoMap.sort { $0.quarter < $1.quarter }
            if tempoMap[0].quarter <= 0 {
                tempoMap[0].bpm = tempo
            } else {
                tempoMap.insert(TempoPoint(quarter: 0, bpm: tempo), at: 0)
            }
        }
    }

    public static func demo() -> Score {
        func beat(_ duration: NoteDuration, _ notes: [(Int, Int)]) -> Beat {
            Beat(duration: duration,
                 notes: notes.map { Note(string: $0.0, fret: $0.1) })
        }
        let riff: [Measure] = (0..<4).map { bar in
            let root = [0, 0, 3, 5][bar]
            var measure = Measure(voices: [[
                beat(.eighth, [(6, root)]),
                beat(.eighth, [(6, root)]),
                beat(.eighth, [(5, root + 2)]),
                beat(.eighth, [(6, root)]),
                beat(.quarter, [(4, root + 2), (3, root + 2)]),
                beat(.quarter, [(6, root), (5, root + 2), (4, root + 2)]),
            ]])
            if bar == 0 { measure.sectionName = "Intro" }
            return measure
        }
        let lead = Measure(voices: [[
            beat(.quarter, [(1, 12)]),
            beat(.eighth, [(1, 15)]),
            beat(.eighth, [(2, 13)]),
            beat(.half, [(2, 12)]),
        ]])
        var score = Score(title: "Demo Riff", artist: "InstPro",
                          tempo: 112, sourceFormat: "demo")
        score.tempoMap = [TempoPoint(quarter: 0, bpm: 112)]
        score.tracks = [
            Track(name: "Rhythm Guitar", midiProgram: 29, measures: riff),
            Track(name: "Lead Guitar", midiProgram: 30,
                  measures: [lead, lead, lead, lead]),
            Track(name: "Bass", midiProgram: 33,
                  tuning: [43, 38, 33, 28],
                  measures: (0..<4).map { bar in
                      let root = [0, 0, 3, 5][bar]
                      return Measure(voices: [[
                          beat(.half, [(4, root)]),
                          beat(.half, [(4, root + 7)]),
                      ]])
                  }),
        ]
        return score
    }
}

/// Errors carry language-neutral detail codes; the UI localizes them.
public enum ScoreError: Error, Equatable, Sendable {
    case unrecognizedFormat
    case corrupted(String)
    case unsupported(String)
}

extension Array {
    public subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
