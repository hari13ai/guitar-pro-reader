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

/// Validation bounds for untrusted score data. Every parser, the
/// Codable decoders and the model initializers funnel through
/// these, so an extreme value in a file (dots = Int.max,
/// BPM = 1e9, repeat = 100000) can never hang a loop, trap an
/// Int(Double) conversion or blow up an export allocation.
public enum ScoreLimits {
    public static let maxDots = 3
    public static let minBpm = 10.0
    public static let maxBpm = 400.0
    public static let maxNumerator = 32
    public static let validDenominators: Set<Int> =
        [1, 2, 4, 8, 16, 32, 64]
    /// Alternate-ending bitmask is one bit per pass; passes past
    /// 63 cannot be represented (bit 62 is the last usable bit).
    public static let maxRepeatCount = 63
    public static let maxTracks = 256
    public static let maxMeasures = 100_000
    public static let maxVoicesPerMeasure = 64
    public static let maxBeatsPerVoice = 100_000
    public static let maxNotesPerBeat = 256
    public static let maxStrings = 16
    public static let maxFret = 64
    public static let maxCapo = 24

    public static func bpm(_ value: Double) -> Double {
        value.isFinite ? min(maxBpm, max(minBpm, value)) : 120
    }
    public static func dots(_ value: Int) -> Int {
        min(maxDots, max(0, value))
    }
    public static func repeatCount(_ value: Int) -> Int {
        min(maxRepeatCount, max(0, value))
    }
    public static func numerator(_ value: Int) -> Int {
        min(maxNumerator, max(1, value))
    }
    public static func denominator(_ value: Int) -> Int {
        validDenominators.contains(value) ? value : 4
    }
    public static func finite(_ value: Double,
                              fallback: Double = 0) -> Double {
        value.isFinite ? value : fallback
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
    /// Tremolo picking: the note repeats at `tremoloPeriodQuarters`.
    public static let tremoloPicking = Technique(rawValue: 1 << 15)
    /// Trill: alternates with `trillFret` at `trillPeriodQuarters`.
    public static let trill = Technique(rawValue: 1 << 16)
    /// Bass slap / pop / tap attack (GP beat effect 0x20 type).
    public static let slap = Technique(rawValue: 1 << 17)
    public static let pop = Technique(rawValue: 1 << 18)
    public static let tap = Technique(rawValue: 1 << 19)
}

/// Slide direction/kind as written (GP3-5 slide type byte,
/// GPIF Slide element text). A bare `.slide` technique with no
/// type is a legacy/unknown slide: renderers glide toward the
/// next note on the string when one exists, else up a tone.
public enum SlideType: String, Codable, Sendable {
    /// Shift slide: pick, then slide to the next note (re-picked).
    case shift
    /// Legato slide: slide to the next note without re-picking.
    case legato
    /// Slide into this note from below / above.
    case intoFromBelow
    case intoFromAbove
    /// Slide out of this note upward / downward (no target note).
    case outUp
    case outDown
}

/// Harmonic kind as written (GP3-5 harmonic type byte, GPIF
/// HarmonicType). The sounding pitch is derived in
/// `Note.harmonicSemitoneShift`.
public enum HarmonicType: String, Codable, Sendable {
    case natural
    case artificial
    case pinch
    case tap
    case semi
    case feedback
}

/// One shared dynamics table for every format (GP3-5 dynamic byte
/// 1...8 and GPIF PPP...FFF used to map through different tables,
/// so the same marking exported/played at different velocities).
/// MF (the GP default) is 80; the old note default of 95 was F.
public enum Dynamics: Sendable {
    /// PPP, PP, P, MP, MF, F, FF, FFF.
    public static let velocities = [24, 36, 48, 62, 80, 95, 110, 124]
    public static let names = ["PPP", "PP", "P", "MP", "MF", "F",
                               "FF", "FFF"]
    public static func velocity(name: String) -> Int? {
        guard let index = names.firstIndex(
            of: name.trimmingCharacters(in: .whitespaces).uppercased())
        else { return nil }
        return velocities[index]
    }
    public static func name(velocity: Int) -> String {
        var best = names[4]
        var bestDistance = Int.max
        for (index, value) in velocities.enumerated()
        where abs(value - velocity) < bestDistance {
            bestDistance = abs(value - velocity)
            best = names[index]
        }
        return best
    }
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
    /// Slide kind when the file says (nil = unknown/legacy).
    public var slideType: SlideType?
    /// Harmonic kind when the file says (nil = natural assumed).
    public var harmonicType: HarmonicType?
    /// Tapped-harmonic fret (absolute), when written.
    public var harmonicFret: Int?
    /// Bend curve: pitch offset at the note start (pre-bend) and
    /// at the end (release); `bendSemitones` is the peak. Nil
    /// origin = bend up from the written pitch, nil destination
    /// = hold the peak (the plain bend).
    public var bendOriginSemitones: Double?
    public var bendDestinationSemitones: Double?
    /// Grace note before this note on the same string: its fret
    /// (and velocity); nil = no grace note. The grace steals a
    /// short slice before the beat, GP-style.
    public var graceFret: Int?
    public var graceVelocity: Int?
    /// Tremolo-picking repeat period / trill alternation period,
    /// in quarter notes (nil = renderer default).
    public var tremoloPeriodQuarters: Double?
    public var trillFret: Int?
    public var trillPeriodQuarters: Double?

    public init(id: UUID = UUID(), string: Int, fret: Int, velocity: Int = 80,
                techniques: Technique = [], bendSemitones: Double = 0,
                explicitPitch: Int? = nil,
                leftFinger: Int? = nil, rightFinger: Int? = nil,
                slideType: SlideType? = nil,
                harmonicType: HarmonicType? = nil,
                harmonicFret: Int? = nil,
                bendOriginSemitones: Double? = nil,
                bendDestinationSemitones: Double? = nil,
                graceFret: Int? = nil, graceVelocity: Int? = nil,
                tremoloPeriodQuarters: Double? = nil,
                trillFret: Int? = nil,
                trillPeriodQuarters: Double? = nil) {
        self.id = id
        self.string = min(ScoreLimits.maxStrings, max(1, string))
        self.fret = min(ScoreLimits.maxFret, max(0, fret))
        self.velocity = min(127, max(1, velocity))
        self.techniques = techniques
        self.bendSemitones = min(24, max(-12,
            ScoreLimits.finite(bendSemitones)))
        self.explicitPitch = explicitPitch.map {
            min(127, max(0, $0))
        }
        self.leftFinger = Self.validFinger(leftFinger)
        self.rightFinger = Self.validFinger(rightFinger)
        self.slideType = slideType
        self.harmonicType = harmonicType
        self.harmonicFret = harmonicFret.map {
            min(ScoreLimits.maxFret, max(0, $0))
        }
        self.bendOriginSemitones = bendOriginSemitones.map {
            min(24, max(-12, ScoreLimits.finite($0)))
        }
        self.bendDestinationSemitones =
            bendDestinationSemitones.map {
                min(24, max(-12, ScoreLimits.finite($0)))
            }
        self.graceFret = graceFret.map {
            min(ScoreLimits.maxFret, max(0, $0))
        }
        self.graceVelocity = graceVelocity.map {
            min(127, max(1, $0))
        }
        self.tremoloPeriodQuarters = tremoloPeriodQuarters.map {
            min(4, max(0.01, ScoreLimits.finite($0, fallback: 0.25)))
        }
        self.trillFret = trillFret.map {
            min(ScoreLimits.maxFret, max(0, $0))
        }
        self.trillPeriodQuarters = trillPeriodQuarters.map {
            min(4, max(0.01, ScoreLimits.finite($0, fallback: 0.25)))
        }
    }

    /// Sounding-pitch offset of a harmonic, in semitones. Natural
    /// harmonics sound at the node series: 12th fret +12 (2nd
    /// partial), 7th/19th +19 (3rd), 5th/24th +24 (4th),
    /// 4th/9th/16th +28 (5th), 3rd +31 (6th). Artificial, pinch,
    /// semi and feedback harmonics sound an octave above the
    /// fretted pitch; a tapped harmonic follows the node distance
    /// between the fretted and tapped frets.
    public var harmonicSemitoneShift: Int {
        guard techniques.contains(.harmonic) else { return 0 }
        switch harmonicType ?? .natural {
        case .artificial, .pinch, .semi, .feedback:
            return 12
        case .tap:
            let distance = (harmonicFret ?? (fret + 12)) - fret
            switch distance {
            case 7, 19: return 19
            case 5, 24: return 24
            case 4, 9, 16: return 28
            default: return 12
            }
        case .natural:
            switch fret {
            case 7, 19: return 19
            case 5, 24: return 24
            case 4, 9, 16: return 28
            case 3, 15: return 31
            default: return 12
            }
        }
    }

    /// Bend pitch offset (semitones) at a 0...1 position through
    /// the note: origin (pre-bend) -> peak -> destination
    /// (release), smoothstepped like GP's bend curve. A plain
    /// bend rises over the first 60% and holds.
    public func bendSemitones(atProgress progress: Double) -> Double {
        let peak = bendSemitones > 0 ? bendSemitones : 1
        let origin = bendOriginSemitones ?? 0
        let destination = bendDestinationSemitones ?? peak
        func smooth(_ value: Double) -> Double {
            let clamped = min(1, max(0, value))
            return clamped * clamped * (3 - 2 * clamped)
        }
        if progress < 0.6 {
            return origin + (peak - origin) * smooth(progress / 0.6)
        }
        return peak + (destination - peak)
            * smooth((progress - 0.6) / 0.4)
    }

    /// Slide pitch offset (semitones) at a 0...1 position through
    /// the note. `targetDelta` is the next same-string note's
    /// pitch minus this note's, for shift/legato slides.
    public func slideSemitones(atProgress progress: Double,
                               targetDelta: Double?) -> Double {
        let clamped = min(1, max(0, progress))
        func glide(from start: Double, to end: Double,
                   _ from: Double, _ to: Double) -> Double {
            let phase = min(1, max(0, (clamped - from) / (to - from)))
            let smooth = phase * phase * (3 - 2 * phase)
            return start + (end - start) * smooth
        }
        switch slideType {
        case .intoFromBelow:
            return glide(from: -2, to: 0, 0, 0.45)
        case .intoFromAbove:
            return glide(from: 2, to: 0, 0, 0.45)
        case .outUp:
            return glide(from: 0, to: 4, 0.55, 1)
        case .outDown:
            return glide(from: 0, to: -4, 0.55, 1)
        case .shift:
            // Picked note first, slide lands on the target at the
            // end of the beat.
            return glide(from: 0, to: targetDelta ?? 2, 0.6, 1)
        case .legato, nil:
            return glide(from: 0, to: targetDelta ?? 2, 0.25, 1)
        }
    }

    static func validFinger(_ finger: Int?) -> Int? {
        guard let finger, (0...4).contains(finger) else { return nil }
        return finger
    }

    private enum CodingKeys: String, CodingKey {
        case id, string, fret, velocity, techniques, bendSemitones
        case explicitPitch, leftFinger, rightFinger
        case slideType, harmonicType, harmonicFret
        case bendOriginSemitones, bendDestinationSemitones
        case graceFret, graceVelocity, tremoloPeriodQuarters
        case trillFret, trillPeriodQuarters
    }

    /// Decoding goes through the same clamps as the initializer;
    /// synthesized Codable would restore extreme values verbatim.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decodeIfPresent(UUID.self, forKey: .id)
                ?? UUID(),
            string: try container.decodeIfPresent(Int.self,
                                                  forKey: .string) ?? 1,
            fret: try container.decodeIfPresent(Int.self,
                                                forKey: .fret) ?? 0,
            velocity: try container.decodeIfPresent(
                Int.self, forKey: .velocity) ?? 95,
            techniques: try container.decodeIfPresent(
                Technique.self, forKey: .techniques) ?? [],
            bendSemitones: try container.decodeIfPresent(
                Double.self, forKey: .bendSemitones) ?? 0,
            explicitPitch: try container.decodeIfPresent(
                Int.self, forKey: .explicitPitch),
            leftFinger: try container.decodeIfPresent(
                Int.self, forKey: .leftFinger),
            rightFinger: try container.decodeIfPresent(
                Int.self, forKey: .rightFinger),
            slideType: try container.decodeIfPresent(
                SlideType.self, forKey: .slideType),
            harmonicType: try container.decodeIfPresent(
                HarmonicType.self, forKey: .harmonicType),
            harmonicFret: try container.decodeIfPresent(
                Int.self, forKey: .harmonicFret),
            bendOriginSemitones: try container.decodeIfPresent(
                Double.self, forKey: .bendOriginSemitones),
            bendDestinationSemitones: try container.decodeIfPresent(
                Double.self, forKey: .bendDestinationSemitones),
            graceFret: try container.decodeIfPresent(
                Int.self, forKey: .graceFret),
            graceVelocity: try container.decodeIfPresent(
                Int.self, forKey: .graceVelocity),
            tremoloPeriodQuarters: try container.decodeIfPresent(
                Double.self, forKey: .tremoloPeriodQuarters),
            trillFret: try container.decodeIfPresent(
                Int.self, forKey: .trillFret),
            trillPeriodQuarters: try container.decodeIfPresent(
                Double.self, forKey: .trillPeriodQuarters))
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
    /// Grace-note beat (GPIF GraceNotes): parsers merge it into
    /// the following beat's notes as graceFret and drop the beat,
    /// so this is only set transiently / when no beat follows.
    public var isGrace: Bool?
    /// Written strum direction: +1 down (low string first),
    /// -1 up; nil = renderer default (down for fretted chords).
    public var strumDirection: Int?

    public init(id: UUID = UUID(), duration: NoteDuration = .quarter, dots: Int = 0,
                tupletNotes: Int = 0, tupletInTimeOf: Int = 0,
                isRest: Bool = false, notes: [Note] = [], text: String? = nil,
                chordName: String? = nil, chordFrets: [Int] = [],
                chordBaseFret: Int = 0, hairpin: Hairpin? = nil,
                isGrace: Bool? = nil, strumDirection: Int? = nil) {
        self.id = id
        self.duration = duration
        self.dots = ScoreLimits.dots(dots)
        self.tupletNotes = min(32, max(0, tupletNotes))
        self.tupletInTimeOf = min(32, max(0, tupletInTimeOf))
        self.isRest = isRest
        self.notes = Array(notes.prefix(ScoreLimits.maxNotesPerBeat))
        self.text = text
        self.chordName = chordName
        self.chordFrets = chordFrets
            .prefix(ScoreLimits.maxStrings)
            .map { min(ScoreLimits.maxFret, max(-1, $0)) }
        self.chordBaseFret = min(ScoreLimits.maxFret,
                                 max(0, chordBaseFret))
        self.hairpin = hairpin
        self.isGrace = isGrace
        self.strumDirection = strumDirection.map {
            $0 < 0 ? -1 : 1
        }
    }

    public var quarterNotes: Double {
        var value = duration.quarterNotes
        var extra = value
        // Defensive clamp: dots is a public var, and a mutated
        // extreme must not turn this into an endless loop.
        for _ in 0..<ScoreLimits.dots(dots) {
            extra /= 2
            value += extra
        }
        let tupletN = min(32, max(0, tupletNotes))
        let tupletD = min(32, max(0, tupletInTimeOf))
        if tupletN > 0, tupletD > 0 {
            value *= Double(tupletD) / Double(tupletN)
        }
        return value
    }

    private enum CodingKeys: String, CodingKey {
        case id, duration, dots, tupletNotes, tupletInTimeOf, isRest
        case notes, text, chordName, chordFrets, chordBaseFret
        case hairpin, isGrace, strumDirection
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let notes = try container.decodeIfPresent(
            [Note].self, forKey: .notes) ?? []
        guard notes.count <= ScoreLimits.maxNotesPerBeat else {
            throw DecodingError.dataCorruptedError(
                forKey: .notes, in: container,
                debugDescription: "too many notes in beat")
        }
        self.init(
            id: try container.decodeIfPresent(UUID.self, forKey: .id)
                ?? UUID(),
            duration: try container.decodeIfPresent(
                NoteDuration.self, forKey: .duration) ?? .quarter,
            dots: try container.decodeIfPresent(Int.self,
                                                forKey: .dots) ?? 0,
            tupletNotes: try container.decodeIfPresent(
                Int.self, forKey: .tupletNotes) ?? 0,
            tupletInTimeOf: try container.decodeIfPresent(
                Int.self, forKey: .tupletInTimeOf) ?? 0,
            isRest: try container.decodeIfPresent(Bool.self,
                                                  forKey: .isRest)
                ?? notes.isEmpty,
            notes: notes,
            text: try container.decodeIfPresent(String.self,
                                                forKey: .text),
            chordName: try container.decodeIfPresent(
                String.self, forKey: .chordName),
            chordFrets: try container.decodeIfPresent(
                [Int].self, forKey: .chordFrets) ?? [],
            chordBaseFret: try container.decodeIfPresent(
                Int.self, forKey: .chordBaseFret) ?? 0,
            hairpin: try container.decodeIfPresent(
                Hairpin.self, forKey: .hairpin),
            isGrace: try container.decodeIfPresent(
                Bool.self, forKey: .isGrace),
            strumDirection: try container.decodeIfPresent(
                Int.self, forKey: .strumDirection))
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
        self.timeSignatureNumerator = ScoreLimits.numerator(numerator)
        self.timeSignatureDenominator =
            ScoreLimits.denominator(denominator)
        let nonEmpty = voices.filter { !$0.isEmpty }
            .prefix(ScoreLimits.maxVoicesPerMeasure)
            .map { Array($0.prefix(ScoreLimits.maxBeatsPerVoice)) }
        self.voices = nonEmpty.isEmpty ? [[]] : Array(nonEmpty)
        self.sectionName = sectionName
        self.repeatStart = repeatStart
        self.repeatEndCount = ScoreLimits.repeatCount(repeatEndCount)
        // Bitmask of endings 1...63; a negative value is corrupt.
        self.alternateEndings = max(0, alternateEndings)
        self.keySignature = min(7, max(-7, keySignature))
    }

    public var beats: [Beat] { voices.first ?? [] }

    /// Index of the first voice that actually contains notes (for editing).
    public var primaryVoiceIndex: Int {
        voices.firstIndex { voice in voice.contains { !$0.notes.isEmpty } } ?? 0
    }

    public var quarterNotes: Double {
        Double(ScoreLimits.numerator(timeSignatureNumerator)) * 4.0
            / Double(ScoreLimits.denominator(
                timeSignatureDenominator))
    }

    private enum CodingKeys: String, CodingKey {
        case id, timeSignatureNumerator, timeSignatureDenominator
        case voices, sectionName, repeatStart, repeatEndCount
        case alternateEndings, keySignature
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let voices = try container.decodeIfPresent(
            [[Beat]].self, forKey: .voices) ?? [[]]
        guard voices.count <= ScoreLimits.maxVoicesPerMeasure,
              voices.allSatisfy({
                  $0.count <= ScoreLimits.maxBeatsPerVoice
              }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .voices, in: container,
                debugDescription: "measure too large")
        }
        self.init(
            id: try container.decodeIfPresent(UUID.self, forKey: .id)
                ?? UUID(),
            numerator: try container.decodeIfPresent(
                Int.self, forKey: .timeSignatureNumerator) ?? 4,
            denominator: try container.decodeIfPresent(
                Int.self, forKey: .timeSignatureDenominator) ?? 4,
            voices: voices,
            sectionName: try container.decodeIfPresent(
                String.self, forKey: .sectionName),
            repeatStart: try container.decodeIfPresent(
                Bool.self, forKey: .repeatStart) ?? false,
            repeatEndCount: try container.decodeIfPresent(
                Int.self, forKey: .repeatEndCount) ?? 0,
            alternateEndings: try container.decodeIfPresent(
                Int.self, forKey: .alternateEndings) ?? 0,
            keySignature: try container.decodeIfPresent(
                Int.self, forKey: .keySignature) ?? 0)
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
        self.measure = min(ScoreLimits.maxMeasures, max(0, measure))
        self.quarterOffset = min(1024, max(0,
            ScoreLimits.finite(quarterOffset)))
        self.program = min(127, max(0, program))
        self.bank = min(16383, max(0, bank))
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
    /// Whether this is a fretted string track (guitar/bass/banjo/
    /// ukulele/mandolin), set by parsers that know. Nil = unknown
    /// (older documents, binary formats): `fretted` then falls
    /// back to name/program identification. Capo simulation and
    /// chord strumming apply only to fretted tracks -- a piano or
    /// vocal track that merely carries the default 6-string
    /// tuning must never be transposed by the capo simulator.
    public var isFretted: Bool?
    /// Per-piece drum mix (kick/snare/hats/toms/cymbals/other)
    /// for percussion tracks; nil = every piece at unity, center.
    /// Optional so documents saved before this field decode.
    public var drumMix: DrumMixSettings?
    public var measures: [Measure]

    public init(id: UUID = UUID(), name: String, shortName: String = "",
                midiProgram: Int = 25, midiPort: Int = 0,
                midiChannel: Int = 0, midiBank: Int = 0,
                programChanges: [ProgramChange] = [],
                isPercussion: Bool = false,
                tuning: [Int] = [64, 59, 55, 50, 45, 40], capo: Int = 0,
                volume: Double = 0.8, pan: Double = 0,
                instrumentType: String = "", measures: [Measure] = [],
                isFretted: Bool? = nil,
                drumMix: DrumMixSettings? = nil) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.midiProgram = min(127, max(0, midiProgram))
        self.midiPort = min(255, max(0, midiPort))
        self.midiChannel = min(15, max(0, midiChannel))
        self.midiBank = min(16383, max(0, midiBank))
        self.programChanges = Array(programChanges.prefix(4096))
        self.isPercussion = isPercussion
        self.tuning = tuning.isEmpty ? [64, 59, 55, 50, 45, 40]
            : tuning.prefix(ScoreLimits.maxStrings)
                .map { min(127, max(0, $0)) }
        self.capo = min(ScoreLimits.maxCapo, max(0, capo))
        self.volume = min(1.2, max(0,
            ScoreLimits.finite(volume, fallback: 0.8)))
        self.pan = min(1, max(-1, ScoreLimits.finite(pan)))
        self.instrumentType = instrumentType
        self.measures = Array(measures.prefix(
            ScoreLimits.maxMeasures))
        self.isFretted = isFretted
        self.drumMix = drumMix
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, shortName, midiProgram, midiPort, midiChannel
        case midiBank, programChanges, isPercussion, tuning, capo
        case volume, pan, instrumentType, measures, isFretted
        case drumMix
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
        midiBank = min(16383, max(0, try container.decodeIfPresent(
            Int.self, forKey: .midiBank) ?? 0))
        programChanges = Array((try container.decodeIfPresent(
            [ProgramChange].self, forKey: .programChanges) ?? [])
            .prefix(4096))
        isPercussion = try container.decodeIfPresent(
            Bool.self, forKey: .isPercussion) ?? false
        let decodedTuning = try container.decodeIfPresent(
            [Int].self, forKey: .tuning) ?? []
        tuning = decodedTuning.isEmpty ? [64, 59, 55, 50, 45, 40]
            : decodedTuning.prefix(ScoreLimits.maxStrings)
                .map { min(127, max(0, $0)) }
        capo = min(ScoreLimits.maxCapo, max(0,
            try container.decodeIfPresent(Int.self, forKey: .capo)
                ?? 0))
        volume = min(1.2, max(0, ScoreLimits.finite(
            try container.decodeIfPresent(Double.self,
                                          forKey: .volume) ?? 0.8,
            fallback: 0.8)))
        pan = min(1, max(-1, ScoreLimits.finite(
            try container.decodeIfPresent(Double.self, forKey: .pan)
                ?? 0)))
        instrumentType = try container.decodeIfPresent(
            String.self, forKey: .instrumentType) ?? ""
        let decodedMeasures = try container.decodeIfPresent(
            [Measure].self, forKey: .measures) ?? []
        guard decodedMeasures.count <= ScoreLimits.maxMeasures else {
            throw DecodingError.dataCorruptedError(
                forKey: .measures, in: container,
                debugDescription: "too many measures")
        }
        measures = decodedMeasures
        isFretted = try container.decodeIfPresent(
            Bool.self, forKey: .isFretted)
        drumMix = try container.decodeIfPresent(
            DrumMixSettings.self, forKey: .drumMix)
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
        if let explicit = note.explicitPitch {
            return min(127, max(0, explicit))
        }
        guard note.string >= 1, note.string <= tuning.count else {
            return nil
        }
        // Clamped arithmetic: public vars can be mutated past the
        // initializer bounds, and tuning + capo + fret must never
        // overflow-trap.
        let open = min(127, max(0, tuning[note.string - 1]))
        let pitch = open + min(ScoreLimits.maxCapo, max(0, capo))
            + min(ScoreLimits.maxFret, max(0, note.fret))
        return min(127, pitch)
    }

    /// Pitch as heard: written pitch plus the harmonic node
    /// offset. Playback, MIDI/AU export and judging use this;
    /// notation and chord recognition keep the written pitch.
    public func soundingPitch(for note: Note) -> Int? {
        pitch(for: note).map { $0 + note.harmonicSemitoneShift }
    }

    /// Fretted-string track? Parser verdict first; otherwise the
    /// same identification the tone mapper uses (explicit name
    /// wins over program, since finished scores write guitar
    /// tracks with piano programs and vice versa).
    public var fretted: Bool {
        if isPercussion { return false }
        if let isFretted { return isFretted }
        let text = (name + " " + shortName + " " + instrumentType)
            .lowercased()
        if text.contains("bassoon") { return false }
        let frettedNames = ["guitar", "bass", "banjo", "ukulele",
                            "mandolin", "吉他", "贝斯", "贝司"]
        if frettedNames.contains(where: { text.contains($0) }) {
            return true
        }
        let nonFrettedNames = ["piano", "keyboard", "vocal", "voice",
                               "choir", "strings", "violin", "bassoon", "cello",
                               "flute", "sax", "brass", "trumpet",
                               "organ", "synth", "pad", "钢琴", "人声",
                               "弦乐", "合唱"]
        if nonFrettedNames.contains(where: { text.contains($0) }) {
            return false
        }
        // GM guitar (24...31) and bass (32...39) families, plus
        // banjo/shamisen/koto; everything else keeps its pitch.
        return (24...39).contains(midiProgram)
            || (105...107).contains(midiProgram)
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
        self.quarter = min(4_000_000, max(0,
            ScoreLimits.finite(quarter)))
        self.bpm = ScoreLimits.bpm(bpm)
    }

    private enum CodingKeys: String, CodingKey { case quarter, bpm }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            quarter: try container.decodeIfPresent(
                Double.self, forKey: .quarter) ?? 0,
            bpm: try container.decodeIfPresent(
                Double.self, forKey: .bpm) ?? 120)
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
        self.tempo = ScoreLimits.bpm(tempo)
        self.tempoMap = Array(tempoMap.prefix(100_000))
        self.tracks = Array(tracks.prefix(ScoreLimits.maxTracks))
        self.sourceFormat = sourceFormat
    }

    private enum CodingKeys: String, CodingKey {
        case title, subtitle, artist, album, composer, tempo
        case tempoMap, tracks, sourceFormat
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tracks = try container.decodeIfPresent(
            [Track].self, forKey: .tracks) ?? []
        guard tracks.count <= ScoreLimits.maxTracks else {
            throw DecodingError.dataCorruptedError(
                forKey: .tracks, in: container,
                debugDescription: "too many tracks")
        }
        self.init(
            title: try container.decodeIfPresent(
                String.self, forKey: .title) ?? "",
            subtitle: try container.decodeIfPresent(
                String.self, forKey: .subtitle) ?? "",
            artist: try container.decodeIfPresent(
                String.self, forKey: .artist) ?? "",
            album: try container.decodeIfPresent(
                String.self, forKey: .album) ?? "",
            composer: try container.decodeIfPresent(
                String.self, forKey: .composer) ?? "",
            tempo: try container.decodeIfPresent(
                Double.self, forKey: .tempo) ?? 120,
            tempoMap: try container.decodeIfPresent(
                [TempoPoint].self, forKey: .tempoMap) ?? [],
            tracks: tracks,
            sourceFormat: try container.decodeIfPresent(
                String.self, forKey: .sourceFormat) ?? "")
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
        // Re-clamp every point: tempo/tempoMap are public vars and
        // parsers assign them directly, bypassing the initializer.
        // Fast path (playback hot path: the 60 fps cursor, LCD and
        // every rendered beat convert through here; a 2026-12-31
        // sample showed this getter as a top render-thread frame
        // because it allocated + sorted on every call): a map that
        // is already sorted, clamped and anchored at quarter 0 is
        // returned as-is -- the slow path below would produce
        // exactly these points. The scan is O(points) with no
        // allocation; callers that convert in a loop should still
        // hoist the map and use the `tempoMap:` overloads.
        if let first = tempoMap.first, first.quarter == 0 {
            var previousQuarter = 0.0
            var alreadyEffective = true
            for point in tempoMap {
                if point.quarter < previousQuarter
                    || point.quarter > 4_000_000
                    || !point.quarter.isFinite
                    || point.bpm != ScoreLimits.bpm(point.bpm) {
                    alreadyEffective = false
                    break
                }
                previousQuarter = point.quarter
            }
            if alreadyEffective { return tempoMap }
        }
        let safeTempo = ScoreLimits.bpm(tempo)
        if tempoMap.isEmpty {
            return [TempoPoint(quarter: 0, bpm: safeTempo)]
        }
        var map = tempoMap
            .map { TempoPoint(quarter: $0.quarter, bpm: $0.bpm) }
            .sorted { $0.quarter < $1.quarter }
        if map[0].quarter > 0 {
            map.insert(TempoPoint(quarter: 0, bpm: safeTempo), at: 0)
        }
        return map
    }

    public func tempo(atQuarter quarter: Double) -> Double {
        var bpm = ScoreLimits.bpm(tempo)
        for point in effectiveTempoMap where point.quarter <= quarter {
            bpm = point.bpm
        }
        return ScoreLimits.bpm(bpm)
    }

    /// Seconds from quarter 0 to `quarter` at the given speed multiplier.
    public func seconds(atQuarter quarter: Double, speed: Double = 1) -> Double {
        seconds(atQuarter: quarter, speed: speed,
                tempoMap: effectiveTempoMap)
    }

    /// `seconds(atQuarter:speed:)` against a hoisted tempo map
    /// (from `effectiveTempoMap`, non-empty and anchored at 0).
    /// Loop callers (the renderer's per-beat conversion) pass the
    /// map they resolved once instead of rebuilding it per beat.
    public func seconds(atQuarter quarter: Double, speed: Double = 1,
                        tempoMap map: [TempoPoint]) -> Double {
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
        quarter(atSeconds: seconds, speed: speed,
                tempoMap: effectiveTempoMap)
    }

    /// `quarter(atSeconds:speed:)` against a hoisted tempo map;
    /// see `seconds(atQuarter:speed:tempoMap:)`.
    public func quarter(atSeconds seconds: Double, speed: Double = 1,
                        tempoMap map: [TempoPoint]) -> Double {
        let target = seconds * max(0.05, speed)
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
        tempo = ScoreLimits.bpm(bpm)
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

// MARK: - Drum piece mix (Top10 #6, basic)
//
// A percussion track is one track in the mixer, but drummers mix
// the kit by piece: kick under the bass, snare up, hats down.
// Pieces are GM pitch groups; each carries volume/pan/mute/solo.
// The renderer applies gain per note and, when any piece is
// panned, renders the drum track as two mono sides (see Synth).

public enum DrumPiece: String, Codable, CaseIterable, Sendable {
    case kick
    case snare
    case hiHat
    case toms
    case cymbals
    case other

    /// GM percussion pitch -> piece. Unlisted pitches (shakers,
    /// cowbell, congas, ...) land in `other`, never dropped.
    public static func piece(forPitch pitch: Int) -> DrumPiece {
        switch pitch {
        case 35, 36:
            return .kick
        case 38, 40:
            return .snare
        case 42, 44, 46:
            return .hiHat
        case 41, 43, 45, 47, 48, 50:
            return .toms
        case 49, 51, 52, 53, 55, 57, 59:
            return .cymbals
        default:
            return .other
        }
    }

    /// Representative GM pitches, for matrix rows / UI listing.
    public var representativePitches: [Int] {
        switch self {
        case .kick: return [36]
        case .snare: return [38]
        case .hiHat: return [42, 46]
        case .toms: return [50, 48, 47, 45, 43, 41]
        case .cymbals: return [49, 51]
        case .other: return []
        }
    }
}

public struct DrumPieceMix: Codable, Equatable, Sendable {
    /// 0...1.5, 1 = unity (same headroom as track volume 1.2+).
    public var volume: Double
    /// -1 (hard left) ... 1 (hard right), equal-power in Synth.
    public var pan: Double
    public var muted: Bool
    public var solo: Bool

    public init(volume: Double = 1, pan: Double = 0,
                muted: Bool = false, solo: Bool = false) {
        self.volume = min(1.5, max(0,
            ScoreLimits.finite(volume, fallback: 1)))
        self.pan = min(1, max(-1, ScoreLimits.finite(pan)))
        self.muted = muted
        self.solo = solo
    }

    private enum CodingKeys: String, CodingKey {
        case volume, pan, muted, solo
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            volume: try container.decodeIfPresent(
                Double.self, forKey: .volume) ?? 1,
            pan: try container.decodeIfPresent(
                Double.self, forKey: .pan) ?? 0,
            muted: try container.decodeIfPresent(
                Bool.self, forKey: .muted) ?? false,
            solo: try container.decodeIfPresent(
                Bool.self, forKey: .solo) ?? false)
    }

    public var isDefault: Bool {
        volume == 1 && pan == 0 && !muted && !solo
    }
}

public struct DrumMixSettings: Codable, Equatable, Sendable {
    /// Keyed by DrumPiece raw value (JSON-safe dictionary).
    public var pieces: [String: DrumPieceMix]

    public init(pieces: [String: DrumPieceMix] = [:]) {
        // Keep only known pieces, re-clamped through the init.
        var cleaned: [String: DrumPieceMix] = [:]
        for piece in DrumPiece.allCases {
            if let mix = pieces[piece.rawValue] {
                cleaned[piece.rawValue] = DrumPieceMix(
                    volume: mix.volume, pan: mix.pan,
                    muted: mix.muted, solo: mix.solo)
            }
        }
        self.pieces = cleaned
    }

    private enum CodingKeys: String, CodingKey { case pieces }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(pieces: try container.decodeIfPresent(
            [String: DrumPieceMix].self, forKey: .pieces) ?? [:])
    }

    public func mix(for piece: DrumPiece) -> DrumPieceMix {
        pieces[piece.rawValue] ?? DrumPieceMix()
    }

    public mutating func setMix(_ mix: DrumPieceMix,
                                for piece: DrumPiece) {
        if mix.isDefault {
            pieces[piece.rawValue] = nil
        } else {
            pieces[piece.rawValue] = DrumPieceMix(
                volume: mix.volume, pan: mix.pan,
                muted: mix.muted, solo: mix.solo)
        }
    }

    public var hasSolo: Bool {
        pieces.values.contains { $0.solo }
    }

    /// True when the renderer must split the drum track into
    /// left/right sides (any audible piece panned off center).
    public var hasPan: Bool {
        DrumPiece.allCases.contains {
            let mix = self.mix(for: $0)
            return mix.pan != 0 && gain(for: $0) > 0
        }
    }

    public var isDefault: Bool {
        pieces.values.allSatisfy { $0.isDefault }
    }

    /// Effective linear gain for a piece: mute wins over solo;
    /// any solo silences every non-solo piece.
    public func gain(for piece: DrumPiece) -> Double {
        let mix = self.mix(for: piece)
        if mix.muted { return 0 }
        if hasSolo && !mix.solo { return 0 }
        return min(1.5, max(0,
            ScoreLimits.finite(mix.volume, fallback: 1)))
    }

    public func gain(forPitch pitch: Int) -> Double {
        gain(for: DrumPiece.piece(forPitch: pitch))
    }

    public func pan(forPitch pitch: Int) -> Double {
        mix(for: DrumPiece.piece(forPitch: pitch)).pan
    }

    /// Equal-power pan coefficients (left, right) for a pitch:
    /// center = (0.707, 0.707), hard left = (1, 0). The mono
    /// renderer path divides by 0.707 so center stays unity;
    /// see Synth's drum side rendering.
    public func panCoefficients(forPitch pitch: Int)
        -> (left: Double, right: Double) {
        let pan = min(1, max(-1, pan(forPitch: pitch)))
        let angle = (pan + 1) * Double.pi / 4
        return (cos(angle), sin(angle))
    }
}

// MARK: - Two-voice editing (Top10 #9, basic)
//
// Measure.voices already carries multiple voices; these are the
// bounded, index-checked mutations an editor UI needs. Every
// operation returns false instead of trapping on a stale index.
// An intentionally empty second voice is kept in memory (direct
// assignment bypasses Measure.init's empty-voice filter); it is
// dropped again on Codable round-trip, which is fine -- an empty
// voice carries no notes to lose.

public enum VoiceEditor {
    /// Grow `measure` to at least `count` voices (1...4 for the
    /// basic editor; the model itself allows more).
    @discardableResult
    public static func ensureVoices(_ measure: inout Measure,
                                    count: Int) -> Bool {
        let target = min(4, max(1, count))
        while measure.voices.count < target {
            measure.voices.append([])
        }
        return measure.voices.count >= target
    }

    /// Replace one beat. Voice is created when missing.
    @discardableResult
    public static func setBeat(_ beat: Beat, voice: Int,
                               beatIndex: Int,
                               in measure: inout Measure) -> Bool {
        guard voice >= 0, voice < 4, beatIndex >= 0 else {
            return false
        }
        ensureVoices(&measure, count: voice + 1)
        guard beatIndex < measure.voices[voice].count else {
            return false
        }
        measure.voices[voice][beatIndex] = beat
        return true
    }

    /// Insert a beat (append when beatIndex == count).
    @discardableResult
    public static func insertBeat(_ beat: Beat, voice: Int,
                                  at beatIndex: Int,
                                  in measure: inout Measure) -> Bool {
        guard voice >= 0, voice < 4, beatIndex >= 0 else {
            return false
        }
        ensureVoices(&measure, count: voice + 1)
        guard beatIndex <= measure.voices[voice].count,
              measure.voices[voice].count
                  < ScoreLimits.maxBeatsPerVoice else {
            return false
        }
        measure.voices[voice].insert(beat, at: beatIndex)
        return true
    }

    @discardableResult
    public static func deleteBeat(voice: Int, beatIndex: Int,
                                  in measure: inout Measure) -> Bool {
        guard measure.voices.indices.contains(voice),
              measure.voices[voice].indices.contains(beatIndex)
        else { return false }
        measure.voices[voice].remove(at: beatIndex)
        return true
    }

    /// Fill a voice with rests matching the time signature, the
    /// starting point for writing a second voice into a bar that
    /// only has one. Quarter-note rests, remainder as one beat
    /// of the closest duration (basic editor granularity).
    @discardableResult
    public static func fillWithRests(voice: Int,
                                     in measure: inout Measure) -> Bool {
        guard voice >= 0, voice < 4 else { return false }
        ensureVoices(&measure, count: voice + 1)
        var remaining = measure.quarterNotes
        var beats: [Beat] = []
        while remaining >= 1 {
            beats.append(Beat(duration: .quarter, isRest: true))
            remaining -= 1
        }
        if remaining >= 0.5 {
            beats.append(Beat(duration: .eighth, isRest: true))
            remaining -= 0.5
        }
        if remaining >= 0.25 {
            beats.append(Beat(duration: .sixteenth, isRest: true))
        }
        measure.voices[voice] = beats
        return true
    }

    /// Copy one voice over another (new beat/note ids so tie and
    /// hairpin lookups keyed by id never alias the source).
    @discardableResult
    public static func copyVoice(from source: Int, to target: Int,
                                 in measure: inout Measure) -> Bool {
        guard measure.voices.indices.contains(source),
              target >= 0, target < 4, source != target else {
            return false
        }
        ensureVoices(&measure, count: target + 1)
        measure.voices[target] = measure.voices[source].map { beat in
            var copy = beat
            copy.id = UUID()
            copy.notes = beat.notes.map { note in
                var noteCopy = note
                noteCopy.id = UUID()
                return noteCopy
            }
            return copy
        }
        return true
    }

    @discardableResult
    public static func swapVoices(_ first: Int, _ second: Int,
                                  in measure: inout Measure) -> Bool {
        guard measure.voices.indices.contains(first),
              measure.voices.indices.contains(second),
              first != second else { return false }
        measure.voices.swapAt(first, second)
        return true
    }

    /// Summed length of a voice in quarter notes (0 when absent).
    public static func voiceQuarters(_ voice: Int,
                                     in measure: Measure) -> Double {
        guard measure.voices.indices.contains(voice) else { return 0 }
        return measure.voices[voice].reduce(0) {
            $0 + $1.quarterNotes
        }
    }

    /// True when both voices fill the bar exactly (the state a
    /// two-voice edit should end in; MeasureValidator flags the
    /// rest in the UI).
    public static func voicesFillMeasure(_ measure: Measure) -> Bool {
        measure.voices.allSatisfy { voice in
            voice.isEmpty
                || abs(voice.reduce(0) { $0 + $1.quarterNotes }
                       - measure.quarterNotes) <= 1e-6
        }
    }
}

// MARK: - Drum matrix editing (Top10 #9, basic)
//
// A step-sequencer view of one percussion measure: rows are GM
// drum pitches, columns are equal steps (16ths by default).
// Reading quantizes existing beats to the nearest step; writing
// rebuilds voice 0 as one beat per step, preserving other
// voices. Velocities survive the round trip per cell.

public struct DrumMatrix: Equatable, Sendable {
    /// Row pitches, top row first (cymbals -> kick, kit order).
    public var pitches: [Int]
    /// Steps per measure (16 in 4/4 at 16th resolution).
    public var steps: Int
    /// Quarter notes per step.
    public var stepQuarters: Double
    /// cells[row][step] = velocity, nil = empty.
    public var cells: [[Int?]]

    public static let defaultPitches: [Int] = [
        49, 51, 46, 42, 50, 48, 47, 45, 43, 41, 38, 36,
    ]

    public init(pitches: [Int] = DrumMatrix.defaultPitches,
                steps: Int, stepQuarters: Double = 0.25) {
        self.pitches = pitches.map { min(127, max(0, $0)) }
        self.steps = min(64, max(1, steps))
        self.stepQuarters = min(4, max(0.0625,
            ScoreLimits.finite(stepQuarters, fallback: 0.25)))
        self.cells = Array(
            repeating: Array(repeating: nil, count: self.steps),
            count: self.pitches.count)
    }

    /// Steps that fill a measure at the given resolution.
    public static func steps(for measure: Measure,
                             stepQuarters: Double = 0.25) -> Int {
        let step = min(4, max(0.0625,
            ScoreLimits.finite(stepQuarters, fallback: 0.25)))
        return min(64, max(1,
            Int((measure.quarterNotes / step).rounded())))
    }

    /// Read voice 0 of a measure into the grid. Notes whose
    /// pitch has no row are kept out of the grid (apply()
    /// preserves them, see below).
    public init(measure: Measure,
                pitches: [Int] = DrumMatrix.defaultPitches,
                stepQuarters: Double = 0.25) {
        self.init(pitches: pitches,
                  steps: DrumMatrix.steps(
                      for: measure, stepQuarters: stepQuarters),
                  stepQuarters: stepQuarters)
        var cursor = 0.0
        for beat in measure.beats {
            let step = Int((cursor / self.stepQuarters).rounded())
            cursor += beat.quarterNotes
            guard step >= 0, step < steps, !beat.isRest else {
                continue
            }
            for note in beat.notes {
                guard let pitch = note.explicitPitch,
                      let row = self.pitches.firstIndex(of: pitch)
                else { continue }
                cells[row][step] = note.velocity
            }
        }
    }

    public func velocity(row: Int, step: Int) -> Int? {
        guard cells.indices.contains(row),
              cells[row].indices.contains(step) else { return nil }
        return cells[row][step]
    }

    /// Toggle a cell; turning on uses `velocity` (default 100).
    @discardableResult
    public mutating func toggle(row: Int, step: Int,
                                velocity: Int = 100) -> Bool {
        guard cells.indices.contains(row),
              cells[row].indices.contains(step) else { return false }
        if cells[row][step] == nil {
            cells[row][step] = min(127, max(1, velocity))
        } else {
            cells[row][step] = nil
        }
        return true
    }

    @discardableResult
    public mutating func setVelocity(_ velocity: Int?,
                                     row: Int, step: Int) -> Bool {
        guard cells.indices.contains(row),
              cells[row].indices.contains(step) else { return false }
        cells[row][step] = velocity.map { min(127, max(1, $0)) }
        return true
    }

    public var activeCellCount: Int {
        cells.reduce(0) { $0 + $1.compactMap { $0 }.count }
    }

    /// Note duration matching the step size (16th default).
    public var stepDuration: NoteDuration {
        switch stepQuarters {
        case 4...: return .whole
        case 2..<4: return .half
        case 1..<2: return .quarter
        case 0.5..<1: return .eighth
        case 0.25..<0.5: return .sixteenth
        case 0.125..<0.25: return .thirtySecond
        default: return .sixtyFourth
        }
    }

    /// Write the grid back into voice 0 of `measure`. Notes in
    /// the old voice 0 whose pitch has no matrix row are kept at
    /// their quantized step, so editing the grid never deletes a
    /// shaker/cowbell part the matrix does not show. Other
    /// voices are untouched.
    public func apply(to measure: inout Measure) {
        var preserved: [Int: [Note]] = [:]
        var cursor = 0.0
        for beat in measure.beats {
            let step = Int((cursor / stepQuarters).rounded())
            cursor += beat.quarterNotes
            guard step >= 0, step < steps, !beat.isRest else {
                continue
            }
            for note in beat.notes
            where note.explicitPitch == nil
                || !pitches.contains(note.explicitPitch ?? -1) {
                preserved[step, default: []].append(note)
            }
        }
        var beats: [Beat] = []
        for step in 0..<steps {
            var notes: [Note] = preserved[step] ?? []
            for row in pitches.indices {
                if let velocity = cells[row][step] {
                    notes.append(Note(
                        string: 1, fret: 0, velocity: velocity,
                        explicitPitch: pitches[row]))
                }
            }
            beats.append(Beat(duration: stepDuration,
                              isRest: notes.isEmpty,
                              notes: notes))
        }
        if measure.voices.isEmpty {
            measure.voices = [beats]
        } else {
            measure.voices[0] = beats
        }
    }
}
