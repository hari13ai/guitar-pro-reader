import Foundation

// MARK: - Pitch names (sharp / flat spelling)

public enum PitchName: Sendable {
    public static let sharp = ["C", "C#", "D", "D#", "E", "F",
                               "F#", "G", "G#", "A", "A#", "B"]
    public static let flat = ["C", "Db", "D", "Eb", "E", "F",
                              "Gb", "G", "Ab", "A", "Bb", "B"]

    public static func name(pitchClass: Int, preferFlats: Bool) -> String {
        let pc = ((pitchClass % 12) + 12) % 12
        return preferFlats ? flat[pc] : sharp[pc]
    }

    public static func name(pitch: Int, preferFlats: Bool = false) -> String {
        name(pitchClass: pitch, preferFlats: preferFlats)
            + "\(pitch / 12 - 1)"
    }

    /// Key-signature-aware spelling: diatonic pitches take
    /// their scale letter (Eb in Bb major, E# in F# major, Cb
    /// in Gb major); chromatic pitches spell with sharps in
    /// sharp keys, flats in flat keys.
    public static func spelling(pitch: Int, keySignature: Int)
        -> (step: String, alter: Int, octave: Int) {
        let letters = ["C", "D", "E", "F", "G", "A", "B"]
        let naturalPc = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7,
                         "A": 9, "B": 11]
        let key = max(-7, min(7, keySignature))
        let tonicLetters = ["C", "G", "D", "A", "E", "B", "F"]
        let tonicLetter = tonicLetters[((key % 7) + 7) % 7]
        let tonicPc = ((key * 7) % 12 + 12) % 12
        let startIndex = letters.firstIndex(of: tonicLetter) ?? 0
        var diatonic: [Int: (String, Int)] = [:]
        for (offset, step) in [0, 2, 4, 5, 7, 9, 11].enumerated() {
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
            let steps = ["C", "D", "D", "E", "E", "F", "G", "G",
                         "A", "A", "B", "B"]
            let alters = [0, -1, 0, -1, 0, 0, -1, 0, -1, 0, -1, 0]
            step = steps[pitchClass]
            alter = alters[pitchClass]
        } else {
            let steps = ["C", "C", "D", "D", "E", "F", "F", "G",
                         "G", "A", "A", "B"]
            let alters = [0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 1, 0]
            step = steps[pitchClass]
            alter = alters[pitchClass]
        }
        let octave = (pitch - alter - (naturalPc[step] ?? 0)) / 12 - 1
        return (step, alter, octave)
    }

    public static func name(pitch: Int, keySignature: Int) -> String {
        let spelled = spelling(pitch: pitch,
                               keySignature: keySignature)
        let accidental = spelled.alter > 0
            ? String(repeating: "#", count: spelled.alter)
            : spelled.alter < 0
                ? String(repeating: "b", count: -spelled.alter) : ""
        return spelled.step + accidental + "\(spelled.octave)"
    }

    /// Flat-key scores (key signature < 0, or Eb/Bb/Ab pitch classes
    /// dominating the black keys) spell chords with flats: Bb/Eb/Ab
    /// instead of A#/D#/G# (audit 1.2/1.4, B10).
    public static func preferFlats(score: Score) -> Bool {
        if let key = score.tracks.first?.measures.first?.keySignature, key < 0 {
            return true
        }
        var flatPcs = 0
        var sharpPcs = 0
        for track in score.tracks where !track.isPercussion {
            for measure in track.measures {
                for voice in measure.voices {
                    for beat in voice {
                        for note in beat.notes {
                            guard let pitch = track.pitch(for: note) else { continue }
                            switch ((pitch % 12) + 12) % 12 {
                            case 3, 8, 10: flatPcs += 1   // Eb Ab Bb
                            case 1, 6: sharpPcs += 1      // C# F#
                            default: break
                            }
                        }
                    }
                }
            }
        }
        return flatPcs > sharpPcs * 2 && flatPcs >= 8
    }
}

// MARK: - Tone settings & presets

public enum ToneKind: String, Codable, CaseIterable, Sendable {
    case acoustic, clean, jazz, nylon, crunch, lead, bass, piano, epiano
    case mute, voice, choir, strings, flute, brass, sax, organ
    case vibraphone, pad, synthLead, drums

    /// Every kind has bundled samples (Resources/Samples/mapping.json,
    /// 951 FLAC; drums are keyed separately by GM pitch, not a kind).
    public var hasBundledSamples: Bool { true }

    public var isSustained: Bool {
        switch self {
        case .voice, .choir, .strings, .flute, .brass, .sax, .organ,
             .pad, .synthLead:
            return true
        default:
            return false
        }
    }
}

public enum Pickup: String, Codable, CaseIterable, Sendable {
    case neck, middle, bridge
}

/// Where a track's sound comes from.
public enum ToneSource: Equatable, Codable, Sendable {
    /// Bundled samples when available, synth fallback (default).
    case bundled
    /// Pure synthesis, no samples.
    case synth
    /// A loaded Guitar Pro soundbank instrument (set id).
    case gpBank(setId: String)
}

public struct ToneSettings: Codable, Equatable, Sendable {
    public var kind: ToneKind
    public var pickup: Pickup
    public var gain: Double
    public var brightness: Double
    public var decay: Double
    public var drive: Double
    public var reverb: Double
    public var delayMix: Double
    public var delayTime: Double
    /// Chorus mix 0...1 (effect chain; applied in the render).
    public var chorus: Double
    public var source: ToneSource

    public init(kind: ToneKind, pickup: Pickup = .middle, gain: Double,
                brightness: Double, decay: Double, drive: Double,
                reverb: Double, delayMix: Double, delayTime: Double,
                chorus: Double = 0, source: ToneSource = .bundled) {
        self.kind = kind
        self.pickup = pickup
        self.gain = gain
        self.brightness = brightness
        self.decay = decay
        self.drive = drive
        self.reverb = reverb
        self.delayMix = delayMix
        self.delayTime = delayTime
        self.chorus = chorus
        self.source = source
    }

    public static let presets: [ToneSettings] = [
        ToneSettings(kind: .acoustic, gain: 0.95, brightness: 0.58, decay: 1.0,
                     drive: 0, reverb: 0.07, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .clean, gain: 0.88, brightness: 0.72, decay: 0.82,
                     drive: 0.10, reverb: 0.04, delayMix: 0, delayTime: 0.28,
                     chorus: 0.25),
        ToneSettings(kind: .jazz, pickup: .neck, gain: 0.9, brightness: 0.5,
                     decay: 0.9, drive: 0.04, reverb: 0.04, delayMix: 0,
                     delayTime: 0.28),
        ToneSettings(kind: .nylon, gain: 0.92, brightness: 0.45, decay: 0.8,
                     drive: 0, reverb: 0.08, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .crunch, pickup: .bridge, gain: 0.8,
                     brightness: 0.62, decay: 0.8, drive: 0.45, reverb: 0.035,
                     delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .lead, pickup: .bridge, gain: 0.72,
                     brightness: 0.62, decay: 1.15, drive: 0.8, reverb: 0.07,
                     delayMix: 0.12, delayTime: 0.32),
        ToneSettings(kind: .bass, gain: 1.0, brightness: 0.35, decay: 0.8,
                     drive: 0.04, reverb: 0.01, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .piano, gain: 0.85, brightness: 0.55, decay: 1.0,
                     drive: 0, reverb: 0.06, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .epiano, gain: 0.85, brightness: 0.55, decay: 1.0,
                     drive: 0, reverb: 0.06, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .mute, gain: 0.9, brightness: 0.5, decay: 0.5,
                     drive: 0.08, reverb: 0, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .voice, gain: 0.95, brightness: 0.55, decay: 1.0,
                     drive: 0, reverb: 0.09, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .choir, gain: 0.9, brightness: 0.5, decay: 1.0,
                     drive: 0, reverb: 0.12, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .strings, gain: 0.9, brightness: 0.55, decay: 1.0,
                     drive: 0, reverb: 0.10, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .flute, gain: 0.9, brightness: 0.6, decay: 1.0,
                     drive: 0, reverb: 0.08, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .brass, gain: 0.85, brightness: 0.6, decay: 1.0,
                     drive: 0, reverb: 0.07, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .sax, gain: 0.85, brightness: 0.6, decay: 1.0,
                     drive: 0, reverb: 0.07, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .organ, gain: 0.85, brightness: 0.5, decay: 1.0,
                     drive: 0, reverb: 0.09, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .vibraphone, gain: 0.85, brightness: 0.65,
                     decay: 1.1, drive: 0, reverb: 0.08, delayMix: 0,
                     delayTime: 0.28),
        ToneSettings(kind: .pad, gain: 0.8, brightness: 0.45, decay: 1.0,
                     drive: 0, reverb: 0.12, delayMix: 0, delayTime: 0.28),
        ToneSettings(kind: .synthLead, gain: 0.78, brightness: 0.6,
                     decay: 1.0, drive: 0.05, reverb: 0.07,
                     delayMix: 0.1, delayTime: 0.3),
        ToneSettings(kind: .drums, gain: 1.0, brightness: 0.6,
                     decay: 1.0, drive: 0, reverb: 0.03,
                     delayMix: 0, delayTime: 0.28),
    ]

    public static func preset(kind: ToneKind) -> ToneSettings {
        presets.first { $0.kind == kind } ?? presets[1]
    }

    /// Default tone for a track, by instrument identification.
    ///
    /// Parsing (port/channel/bank, first-bar program, program
    /// changes, percussion flags) follows alphaTab's import logic
    /// (CoderLine/alphaTab, MPL-2.0; logic studied, no code copied),
    /// and alphaTab then maps the program literally to GM. Finished
    /// scores, however, routinely carry substitute programs (Shine
    /// On: Organ tracks on program 60 = french horn; Every Breath:
    /// Strings and Distortion Gtr. on program 0 = piano; Nightwish:
    /// voice tracks on programs 73/64 = flute/sax), so identification
    /// here is: program first, but an explicit non-guitar instrument
    /// name wins over a conflicting program.
    ///
    /// Resolution order:
    /// 1. Percussion flag -> drums preset.
    /// 2. Explicit non-guitar family in the name (voice/choir/organ/
    ///    strings/sax/flute/brass/piano/epiano/pad/vibraphone/bass)
    ///    wins over the program, even next to a guitar word
    ///    ("Organ / Guitar" is an organ). Bass excludes bassoon /
    ///    bass clarinet / bass trombone / bass drum.
    /// 3. Guitar name (or a solo/lead/rhythm role name): program
    ///    24...39 gives the subtype, except solo/lead role +
    ///    program 29...31 -> lead and rhythm role + program
    ///    30/31 -> crunch. Program outside that range falls back to
    ///    name subtype keywords (dist/lead/overdrive/jazz/nylon/
    ///    acoustic/clean...), else clean.
    /// 4. No instrument in the name: the GM program table, with a
    ///    low-tuning bass override only when program <= 31 (a
    ///    strings/piano program on a low-tuned staff stays itself).
    public static func `default`(for track: Track) -> ToneSettings {
        preset(kind: identifyKind(for: track))
    }

    /// The identification above, as a kind. Also used with a copied
    /// track whose midiProgram is a later program change, so playback
    /// can follow instrument changes by position.
    static func identifyKind(for track: Track) -> ToneKind {
        if track.isPercussion { return .drums }
        let name = NameFamily(trackName: track.name)
        let prog = track.midiProgram

        if let explicit = name.explicitKind {
            return explicit
        }

        // Sparse "Distortion" layer (Every Breath: program 0, active
        // in <15% of measures) is an arranger's extra, not the lead:
        // crunch, so it does not steal the mix. "Disto" is a rhythm
        // role name even without a guitar word (Nightwish
        // "Emppu(Disto)", program 30, low register: crunch, not
        // lead). After the explicit-family check so a "Disto Bass"
        // stays bass; a lead role name still wins over "Disto".
        if name.hasWord(stems: ["distortion"]),
           track.activeMeasureFraction < 0.15 {
            return .crunch
        }
        if name.hasWord(stems: ["disto"]), !name.isLeadRole {
            return .crunch
        }

        if name.isGuitar || name.isLeadRole || name.isRhythmRole {
            if (32...39).contains(prog) {
                // Bass-range program on a guitar-role track is a
                // substitute program (Lydia "Lead", program 33,
                // range G3-E6) unless the track really is a bass:
                // few low strings and no high notes.
                if isBassLike(track) { return .bass }
                if name.isLeadRole { return .lead }
                if name.isRhythmRole { return .crunch }
                return name.guitarSubtype ?? .clean
            }
            if (24...31).contains(prog) {
                if name.isLeadRole, (29...31).contains(prog) {
                    return .lead
                }
                if name.isRhythmRole, (30...31).contains(prog) {
                    return .crunch
                }
                // Rhythm role on the jazz-guitar program is a clean
                // funk rhythm part (The Wall), not a jazz box,
                // unless the name actually says jazz.
                if name.isRhythmRole, prog == 26,
                   !name.hasWord(exact: ["jazz"]) {
                    return .clean
                }
                return gmKind(program: prog)
            }
            if name.isGuitar {
                return name.guitarSubtype ?? .clean
            }
            // Role name only, program outside the guitar/bass range:
            // the program is the instrument (rule 4).
        }

        let tuning = track.tuning.filter { $0 > 0 }
        let bassByTuning = tuning.count >= 3 && tuning.count <= 5
            && (tuning.min() ?? 99) <= 31
        if bassByTuning, prog <= 31 { return .bass }
        return gmKind(program: prog)
    }

    /// Kind in effect after a mid-score program change. A mix-table
    /// / Sound-automation change is a deliberate instrument switch
    /// at that position (alphaTab program-change automation), not a
    /// static substitute program, so it maps through the GM table
    /// directly — "Organ / Guitar" really becomes a guitar where
    /// the file switches it to program 30 — keeping only the
    /// lead/rhythm role adjustments for guitar tracks.
    static func kind(for track: Track, program: Int) -> ToneKind {
        if program == track.midiProgram {
            return identifyKind(for: track)
        }
        if track.isPercussion { return .drums }
        let name = NameFamily(trackName: track.name)
        if name.isLeadRole, (29...31).contains(program) { return .lead }
        if name.isRhythmRole, (30...31).contains(program) {
            return .crunch
        }
        if name.isRhythmRole, program == 26,
           !name.hasWord(exact: ["jazz"]) {
            return .clean
        }
        // A switch into the bass range on a guitar-role track keeps
        // the role (same substitute-program logic as identifyKind).
        if (32...39).contains(program), !isBassLike(track) {
            if name.isLeadRole { return .lead }
            if name.isRhythmRole { return .crunch }
            if name.isGuitar { return name.guitarSubtype ?? .clean }
        }
        return gmKind(program: program)
    }

    /// A track that really is a bass despite a guitar role name:
    /// 3-5 strings tuned low and no notes in the guitar's upper
    /// register. Lydia's "Lead" (6 strings, up to E6) is not.
    static func isBassLike(_ track: Track) -> Bool {
        let tuning = track.tuning.filter { $0 > 0 }
        guard tuning.count >= 3, tuning.count <= 5,
              (tuning.min() ?? 99) <= 31 else { return false }
        var maxPitch = 0
        for measure in track.measures {
            for voice in measure.voices {
                for beat in voice {
                    for note in beat.notes {
                        if let pitch = track.pitch(for: note) {
                            maxPitch = max(maxPitch, pitch)
                        }
                    }
                }
            }
        }
        return maxPitch < 60
    }

    /// Full GM program -> kind table (128 programs).
    static func gmKind(program prog: Int) -> ToneKind {
        switch prog {
        case 0...3: return .piano
        case 4...7: return .epiano
        case 8...15: return .vibraphone
        case 16...23: return .organ
        case 24: return .nylon
        case 25: return .acoustic
        case 26: return .jazz
        case 27: return .clean
        case 28: return .mute
        case 29: return .crunch
        case 30, 31: return .lead
        case 32...39: return .bass
        case 40...46: return .strings
        case 47: return .brass     // timpani
        case 48, 49: return .strings
        case 50, 51: return .pad   // synth strings 1/2
        case 52, 53: return .choir
        case 54: return .voice     // synth voice
        case 55: return .brass     // orchestra hit
        case 56...63: return .brass
        case 64...67: return .sax
        case 68...79: return .flute
        case 80...87: return .synthLead
        case 88...103: return .pad
        case 104: return .nylon      // sitar
        case 105: return .acoustic   // banjo
        case 106, 107: return .nylon // shamisen, koto
        case 108: return .vibraphone // kalimba
        case 109: return .organ      // bagpipe
        case 110: return .strings    // fiddle
        case 111: return .sax        // shanai
        case 112...118: return .vibraphone
        case 119...127: return .pad  // reverse cymbal, sound effects
        default: return .acoustic
        }
    }

    /// Track-name family parsing with word boundaries, so substrings
    /// do not misfire ("Keyboard: Tsumugi Kotobuki" is not a koto,
    /// "Chorus" is not a choir, "bagpipe" is not a pipe). ASCII
    /// keywords match whole tokens or token stems; CJK keywords match
    /// as substrings. Family priority only breaks ties between two
    /// explicit names ("Fiddle / Vibraphone" -> vibraphone,
    /// "Tenor Sax" -> sax, "Synth Strings" -> pad,
    /// "Electric Piano" -> epiano).
    struct NameFamily {
        let original: String
        let lower: String
        let tokens: [String]

        init(trackName: String) {
            original = trackName
            lower = trackName.lowercased()
            tokens = lower.split {
                !$0.isLetter && !$0.isNumber
            }.map(String.init)
        }

        /// Token equals a word, or starts with a stem ("sax" matches
        /// "saxophone", "dist" matches "distortion").
        func hasWord(exact: [String] = [], stems: [String] = []) -> Bool {
            tokens.contains { token in
                exact.contains(token)
                    || stems.contains { token.hasPrefix($0) }
            }
        }

        func hasPhrase(_ phrases: [String]) -> Bool {
            phrases.contains { lower.contains($0) }
        }

        func hasCJK(_ words: [String]) -> Bool {
            words.contains { original.contains($0) }
        }

        var isGuitar: Bool {
            hasWord(exact: ["gtr"], stems: ["guitar"])
                || hasCJK(["吉他"])
        }

        var isLeadRole: Bool {
            hasWord(exact: ["solo", "lead"])
                || hasCJK(["主音", "主奏"])
        }

        var isRhythmRole: Bool {
            hasWord(exact: ["rhythm"]) || hasCJK(["节奏"])
        }

        /// Explicit non-guitar instrument family, if the name has
        /// one. Plucked folk instruments (harp/banjo/sitar...) only
        /// count when no guitar is named.
        var explicitKind: ToneKind? {
            let bassExcluded = hasWord(exact: ["bassoon", "bassdrum"])
                || hasPhrase(["bass clarinet", "bass trombone",
                              "bass drum"])
                || hasCJK(["巴松", "低音单簧管", "低音长号"])
            if !bassExcluded,
               hasWord(stems: ["bass", "bajo", "baixo"])
                || hasCJK(["贝斯", "贝司"]) {
                return .bass
            }
            if hasWord(stems: ["choir"]) || hasCJK(["合唱团"]) {
                return .choir
            }
            if hasWord(stems: ["sax"]) || hasCJK(["萨克斯"]) {
                return .sax
            }
            if hasWord(exact: ["vox", "soprano", "alto", "tenor"],
                       stems: ["voice", "vocal", "singer", "voix",
                               "voz"])
                || hasCJK(["人声", "主唱", "演唱", "和声", "伴唱",
                           "男声", "女声", "童声"]) {
                return .voice
            }
            if hasWord(exact: ["bell", "bells"],
                       stems: ["vibraphone", "marimba", "xylophone",
                               "glockenspiel", "celesta", "kalimba"])
                || hasPhrase(["music box"])
                || hasCJK(["颤音琴", "马林巴", "木琴", "钟琴",
                           "钢片琴", "八音盒"]) {
                return .vibraphone
            }
            if hasPhrase(["synth strings"]) || hasCJK(["合成弦乐"]) {
                return .pad
            }
            // Singular "String" is a string section too (Lydia
            // "String 2", program 75, was flute), unless a guitar
            // is named ("6 String Guitar" is a guitar).
            if hasWord(exact: ["strings"],
                       stems: ["violin", "viola", "cello",
                               "violoncello", "fiddle"])
                || (hasWord(exact: ["string"]) && !isGuitar)
                || hasPhrase(["string ensemble", "string section"])
                || hasCJK(["弦乐", "小提琴", "大提琴", "中提琴",
                           "二胡"]) {
                return .strings
            }
            if hasWord(stems: ["bagpipe"]) || hasCJK(["风笛"]) {
                return .organ
            }
            if hasWord(exact: ["pipe", "pipes"],
                       stems: ["flute", "piccolo", "recorder", "oboe",
                               "clarinet", "bassoon", "whistle"])
                || hasPhrase(["english horn"])
                || hasCJK(["长笛", "短笛", "双簧管", "单簧管",
                           "巴松", "口哨", "笛"]) {
                return .flute
            }
            if hasWord(exact: ["horn", "horns"],
                       stems: ["brass", "trumpet", "trombone", "tuba",
                               "timpani"])
                || hasCJK(["铜管", "小号", "长号", "圆号", "大号",
                           "定音鼓"]) {
                return .brass
            }
            if hasWord(exact: ["organ", "organs", "accordion",
                               "harmonica"])
                || hasCJK(["风琴", "手风琴", "口琴"]) {
                return .organ
            }
            if hasWord(exact: ["epiano"],
                       stems: ["rhodes", "harpsichord", "wurlitzer"])
                || hasPhrase(["electric piano", "e-piano"])
                || hasCJK(["电钢", "电子琴", "羽管键琴"]) {
                return .epiano
            }
            if hasPhrase(["synth lead", "lead synth"])
                || hasCJK(["合成主音"]) {
                return .synthLead
            }
            if hasWord(exact: ["pad", "pads"]) || hasCJK(["铺底"]) {
                return .pad
            }
            if !isGuitar,
               hasWord(exact: ["fx", "synth"], stems: ["sampler"])
                || hasCJK(["合成器", "音效", "效果"]) {
                return .pad
            }
            if hasWord(exact: ["piano", "pianos", "keys"],
                       stems: ["keyboard"])
                || hasCJK(["钢琴", "键盘"]) {
                return .piano
            }
            if !isGuitar {
                if hasWord(exact: ["harp", "banjo", "mandolin",
                                   "ukulele"])
                    || hasCJK(["竖琴", "班卓", "曼陀林", "尤克里里"]) {
                    return .acoustic
                }
                if hasWord(exact: ["sitar", "koto", "shamisen"])
                    || hasCJK(["西塔", "古筝", "三味线"]) {
                    return .nylon
                }
            }
            return nil
        }

        /// Guitar subtype from name keywords, for when the program
        /// is a substitute outside the guitar/bass range.
        var guitarSubtype: ToneKind? {
            if hasWord(exact: ["muted", "mute"]) || hasCJK(["闷音"]) {
                return .mute
            }
            if hasWord(stems: ["dist"]) || hasCJK(["失真"]) {
                return .lead
            }
            if isLeadRole { return .lead }
            if hasWord(stems: ["overdriv"]) || hasCJK(["过载"]) {
                return .crunch
            }
            if hasWord(exact: ["jazz"]) || hasCJK(["爵士"]) {
                return .jazz
            }
            if hasWord(exact: ["nylon", "classical"])
                || hasCJK(["尼龙", "古典"]) {
                return .nylon
            }
            if hasWord(exact: ["acoustic", "steel"])
                || hasCJK(["木吉他"]) {
                return .acoustic
            }
            if hasWord(exact: ["clean"]) || hasCJK(["清音"]) {
                return .clean
            }
            return nil
        }
    }
}

// MARK: - Mix role gains (audit 1.1-1.4 corrections applied)

public struct MixRole: Equatable, Sendable {
    /// Localization key suffix, e.g. "rhythmGuitar".
    public var roleKey: String
    public var gain: Double
    public var pan: Double
}

public enum Mixer: Sendable {
    public static func role(track: Track, tone: ToneSettings,
                            allTracks: [Track], trackIndex: Int) -> MixRole {
        if track.isPercussion {
            // Drums carry the transient layer and must sit on top
            // of the sustained bed, not level with it: at gain 1.0
            // the Shine On drum stem rendered below each of its two
            // bass stems (wet RMS 0.063 vs 0.075) and the snare-body
            // band sat ~9 dB under the rest of the band, so the kit
            // was audible solo but masked in the full mix. 1.45
            // (+3.2 dB) puts drum/rest RMS at about -2 dB; solo
            // loudness is unchanged because the master-gain trim
            // cap below removes the old solo boost.
            return MixRole(roleKey: "drums", gain: 1.45, pan: 0)
        }
        // Wall: clean rhythm riff must cut through (0.9 -> 1.0);
        // lead trimmed (0.85 -> 0.8). Money: jazz entry added (was
        // falling back to acoustic). Voice layers trimmed so doubled
        // vocals don't stack too loud (Nightwish).
        let table: [ToneKind: MixRole] = [
            .bass: MixRole(roleKey: "bass", gain: 0.8, pan: 0),
            .lead: MixRole(roleKey: "leadGuitar", gain: 0.8, pan: 0.08),
            .crunch: MixRole(roleKey: "rhythmGuitar", gain: 0.72, pan: -0.35),
            .clean: MixRole(roleKey: "rhythmGuitar", gain: 1.0, pan: -0.3),
            .jazz: MixRole(roleKey: "rhythmGuitar", gain: 0.85, pan: -0.2),
            .acoustic: MixRole(roleKey: "acousticGuitar", gain: 1.05, pan: -0.28),
            .nylon: MixRole(roleKey: "nylonGuitar", gain: 0.85, pan: -0.25),
            .mute: MixRole(roleKey: "mutedGuitar", gain: 0.9, pan: -0.3),
            .piano: MixRole(roleKey: "keyboard", gain: 0.75, pan: 0.18),
            .epiano: MixRole(roleKey: "keyboard", gain: 0.75, pan: 0.18),
            .strings: MixRole(roleKey: "strings", gain: 0.75, pan: -0.22),
            .voice: MixRole(roleKey: "voice", gain: 1.0, pan: 0),
            .choir: MixRole(roleKey: "choir", gain: 0.8, pan: 0.22),
            .flute: MixRole(roleKey: "wind", gain: 0.95, pan: 0.28),
            .brass: MixRole(roleKey: "brass", gain: 0.7, pan: -0.25),
            .sax: MixRole(roleKey: "sax", gain: 0.85, pan: 0.22),
            .organ: MixRole(roleKey: "organPad", gain: 0.7, pan: 0.15),
            .vibraphone: MixRole(roleKey: "keyboard", gain: 0.75, pan: 0.18),
            .pad: MixRole(roleKey: "organPad", gain: 0.65, pan: 0.12),
            .synthLead: MixRole(roleKey: "leadGuitar", gain: 0.75, pan: 0.08),
        ]
        var role = table[tone.kind] ?? table[.acoustic]!
        let lower = track.name.lowercased()
        if lower.contains("rhythm") || track.name.contains("节奏"),
           tone.kind != .bass {
            role.roleKey = "rhythmGuitar"
        }
        if (lower.contains("lead") || lower.contains("solo")
            || track.name.contains("主音")),
           [.clean, .crunch, .acoustic, .jazz].contains(tone.kind) {
            role.roleKey = "leadGuitar"
            role.gain = min(role.gain, 0.8)
            role.pan = 0.08
        }
        // The file's own pan wins when it is clearly set; otherwise
        // alternate same-kind accompaniment tracks left/right.
        if abs(track.pan) > 0.05 {
            role.pan = max(-0.85, min(0.85, track.pan))
        } else if role.pan != 0 {
            var occurrence = 0
            for (index, other) in allTracks.enumerated() where index < trackIndex {
                if !other.isPercussion,
                   ToneSettings.default(for: other).kind == tone.kind {
                    occurrence += 1
                }
            }
            if occurrence % 2 == 1 { role.pan = -role.pan }
            if occurrence >= 2 { role.gain *= 0.85 }
        }
        return role
    }

    /// Master compensation by audible track count. Deliberately
    /// gentle: the density trim in masterGain(score:audible:)
    /// already measures the actual note energy, so a steep
    /// 1/sqrt(n-1) count curve double-penalized many-track
    /// scores whose tracks are mostly sparse (Shine On: 16
    /// audible tracks, median 7 active per measure — the old
    /// curve floored at 0.55 and the full mix peaked at 0.28,
    /// wasting ~11 dB of headroom, while a soloed drum track
    /// got 1.15 x 1.3 trim and sounded 8.4 dB hotter than the
    /// same kit inside the mix). One extra track in four is
    /// treated as one more simultaneous voice.
    public static func masterGain(audibleCount: Int) -> Double {
        max(0.72, min(1.05,
                      1.18 / sqrt(1 + Double(max(0, audibleCount - 1)) / 4)))
    }

    /// Density-aware master gain. Track-count compensation alone
    /// made a few-track, chord-dense score (The Wall: 5 tracks,
    /// 5-note Dm chords throughout) render ~11 dB hotter than
    /// many-track sparse scores. Estimate the score's note-energy
    /// density (kind weight x velocity x effective duration per
    /// quarter) and pull dense scores down / lift sparse ones,
    /// clamped so the correction stays a trim, not a remix.
    /// Mirrors the web version's loudnessGainForScore.
    public static func masterGain(score: Score,
                                  audible: [Int]) -> Double {
        let base = masterGain(audibleCount: audible.count)
        let total = score.totalQuarters
        guard total > 0, !audible.isEmpty,
              let first = score.tracks.first else { return base }
        // Per-measure energy density, p75 (the loud sections set
        // perceived loudness; a whole-song average is diluted by
        // sparse intros). Plucked kinds ring ~2.5 quarters
        // regardless of beat length — short-beat chord tails
        // stacking is what made The Wall render hot.
        var measureEnergy = [Double](
            repeating: 0, count: first.measures.count)
        for index in audible where score.tracks.indices.contains(index) {
            let track = score.tracks[index]
            let kind = ToneSettings.identifyKind(for: track)
            let weight = kindEnergyWeight(kind: kind,
                                          percussion: track.isPercussion)
            let sustained = kind.isSustained && !track.isPercussion
            let volume2 = track.volume * track.volume
            for (measureIndex, measure) in track.measures.enumerated()
            where measureIndex < measureEnergy.count {
                for voice in measure.voices {
                    for beat in voice where !beat.notes.isEmpty {
                        let quarters = beat.quarterNotes
                        let effective = track.isPercussion ? 0.5
                            : sustained ? min(quarters, 4) : 2.5
                        // Same-beat chord tails stack coherently;
                        // energy exceeds the per-note sum (The
                        // Wall's repeated 5-note Dm chords).
                        let chordFactor = track.isPercussion ? 1
                            : 1 + (sustained ? 0.25 : 1.0)
                                * Double(beat.notes.count - 1)
                        for note in beat.notes {
                            let velocity = Double(note.velocity) / 95
                            measureEnergy[measureIndex] += weight
                                * velocity * velocity * effective
                                * volume2 * chordFactor
                        }
                    }
                }
            }
        }
        let densities = measureEnergy.enumerated().map { index, energy in
            energy / max(0.25, first.measures[index].quarterNotes)
        }.sorted()
        guard !densities.isEmpty else { return base }
        let density = densities[min(densities.count - 1,
                                     densities.count * 3 / 4)]
        guard density > 0 else { return base }
        // Upper cap 1.05, not 1.3: the density reference (38) is
        // calibrated on full mixes, so boosting a sparse solo /
        // few-track render by +2.3 dB only made soloed tracks
        // sound far louder than they sit in the mix (the other
        // half of the Shine On drums-vanish report). Dense-score
        // pull-down (floor 0.32) is unchanged.
        let trim = max(0.32, min(1.05, pow(38 / density, 0.65)))
        return base * trim
    }

    /// Relative per-note energy by kind (sample RMS targets and
    /// role gains folded in, normalized so clean guitar = 1).
    static func kindEnergyWeight(kind: ToneKind,
                                 percussion: Bool) -> Double {
        if percussion { return 3 }
        switch kind {
        case .crunch, .lead: return 4
        case .bass: return 2.5
        case .clean, .jazz, .acoustic: return 3
        case .nylon: return 2
        case .mute: return 1.5
        case .piano, .epiano, .vibraphone: return 1
        case .flute, .brass, .sax: return 0.4
        case .synthLead: return 0.6
        case .voice, .choir, .strings, .organ: return 0.25
        case .pad: return 0.2
        case .drums: return 3
        }
    }

    /// Normalize file volumes toward their median so one quiet rhythm
    /// track (Wall vol 0.5 vs lead 0.8125) is not buried (audit 1.1).
    public static func normalizedVolume(_ volume: Double,
                                        median: Double) -> Double {
        guard median > 0.05, volume > 0.05 else { return max(0.05, volume) }
        let ratio = median / volume
        let correction = pow(max(0.7, min(1.6, ratio)), 0.5)
        return min(1.1, volume * correction)
    }
}

// MARK: - Chord recognition

public struct RecognizedChord: Equatable, Sendable {
    public var name: String
    public var rootPitchClass: Int
    public var suffix: String
}

public enum ChordRecognizer: Sendable {
    static let qualities: [(String, [Int])] = [
        ("maj7", [0, 4, 7, 11]), ("7", [0, 4, 7, 10]),
        ("m7", [0, 3, 7, 10]), ("mMaj7", [0, 3, 7, 11]),
        ("6", [0, 4, 7, 9]), ("m6", [0, 3, 7, 9]),
        ("9", [0, 4, 7, 10, 2]), ("maj9", [0, 4, 7, 11, 2]),
        ("m9", [0, 3, 7, 10, 2]), ("add9", [0, 4, 7, 2]),
        ("madd9", [0, 3, 7, 2]), ("sus4", [0, 5, 7]),
        ("sus2", [0, 2, 7]), ("7sus4", [0, 5, 7, 10]),
        ("dim7", [0, 3, 6, 9]), ("m7b5", [0, 3, 6, 10]),
        ("dim", [0, 3, 6]), ("aug", [0, 4, 8]),
        ("5", [0, 7]), ("m", [0, 3, 7]), ("", [0, 4, 7]),
    ]

    public static func recognize(pitches: [Int],
                                 preferFlats: Bool = false) -> RecognizedChord? {
        let clean = Array(Set(pitches))
        guard clean.count >= 2 else { return nil }
        let pcs = Array(Set(clean.map { (($0 % 12) + 12) % 12 }))
        guard pcs.count >= 2, let bass = clean.min() else { return nil }
        let bassPc = ((bass % 12) + 12) % 12
        var best: (chord: RecognizedChord, score: Int)?
        for root in pcs {
            let intervals = Set(pcs.map { ($0 - root + 12) % 12 })
            for (suffix, template) in qualities {
                let templateSet = Set(template)
                if !intervals.contains(0) { continue }
                if intervals.subtracting(templateSet).isEmpty == false { continue }
                let essential = template.filter { $0 != 7 }
                if essential.contains(where: { !intervals.contains($0) }) { continue }
                if pcs.count < 3, suffix != "5" { continue }
                let missing = template.filter { !intervals.contains($0) }.count
                var score = 100 - missing * 12 - template.count
                if root == bassPc { score += 8 }
                if best.map({ score > $0.score }) ?? true {
                    var name = PitchName.name(pitchClass: root,
                                              preferFlats: preferFlats) + suffix
                    if bassPc != root {
                        name += "/" + PitchName.name(pitchClass: bassPc,
                                                     preferFlats: preferFlats)
                    }
                    best = (RecognizedChord(name: name, rootPitchClass: root,
                                            suffix: suffix), score)
                }
            }
        }
        return best?.chord
    }
}

public struct ChordEvent: Equatable, Sendable {
    public var quarter: Double
    public var name: String
    /// Diagram frets, highest string first, -1 muted; empty if unknown.
    public var frets: [Int]
    public var baseFret: Int
    /// Notes that produced the chord (track/string/fret), for the diagram.
    public var notes: [(trackIndex: Int, string: Int, fret: Int)]

    public static func == (lhs: ChordEvent, rhs: ChordEvent) -> Bool {
        lhs.quarter == rhs.quarter && lhs.name == rhs.name
            && lhs.frets == rhs.frets && lhs.baseFret == rhs.baseFret
    }
}

public enum ChordTimeline: Sendable {
    /// Builds the chord timeline. Only guitar/keyboard-ish tracks feed
    /// recognition (voice/strings/bass passing tones polluted it in the
    /// web version, audit B10); file chord diagrams always win.
    public static func build(score: Score,
                             preferFlats: Bool? = nil) -> [ChordEvent] {
        let starts = score.measureStartQuarters()
        // Callers that already cached the spelling verdict pass it
        // in; recomputing here would rescan every note.
        let preferFlats = preferFlats
            ?? PitchName.preferFlats(score: score)
        struct Bucket {
            var pitches: [Int] = []
            var diagram: (name: String, frets: [Int], baseFret: Int)?
            var notes: [(Int, Int, Int)] = []
        }
        var buckets: [Int: Bucket] = [:] // key = quarter * 48
        func add(quarter: Double, pitch: Int?,
                 diagram: (String, [Int], Int)?,
                 note: (Int, Int, Int)?) {
            let key = Int((quarter * 48).rounded())
            var bucket = buckets[key] ?? Bucket()
            if let pitch { bucket.pitches.append(pitch) }
            if let diagram, bucket.diagram == nil {
                bucket.diagram = (diagram.0, diagram.1, diagram.2)
            }
            if let note { bucket.notes.append(note) }
            buckets[key] = bucket
        }

        for (trackIndex, track) in score.tracks.enumerated()
        where !track.isPercussion {
            let kind = ToneSettings.default(for: track).kind
            let feedsRecognition: Bool = {
                switch kind {
                case .acoustic, .clean, .jazz, .nylon, .crunch, .lead,
                     .piano, .epiano, .mute, .organ:
                    return true
                default:
                    return false
                }
            }()
            for (measureIndex, measure) in track.measures.enumerated() {
                for voice in measure.voices {
                    var cursor = starts[safe: measureIndex] ?? 0
                    for beat in voice {
                        let quarter = cursor
                        cursor += beat.quarterNotes
                        if let name = beat.chordName {
                            add(quarter: quarter, pitch: nil,
                                diagram: (name, beat.chordFrets,
                                          beat.chordBaseFret), note: nil)
                        }
                        guard feedsRecognition else { continue }
                        for note in beat.notes
                        where !note.techniques.contains(.deadNote) {
                            if let pitch = track.pitch(for: note) {
                                add(quarter: quarter, pitch: pitch, diagram: nil,
                                    note: (trackIndex, note.string, note.fret))
                            }
                        }
                    }
                }
            }
        }

        var timeline: [ChordEvent] = []
        for key in buckets.keys.sorted() {
            guard let bucket = buckets[key] else { continue }
            let quarter = Double(key) / 48.0
            let name: String?
            var frets: [Int] = []
            var baseFret = 0
            if let diagram = bucket.diagram {
                name = diagram.name
                frets = diagram.frets
                baseFret = diagram.baseFret
            } else {
                name = ChordRecognizer.recognize(
                    pitches: bucket.pitches, preferFlats: preferFlats)?.name
            }
            guard let chordName = name else { continue }
            if timeline.last?.name == chordName { continue }
            timeline.append(ChordEvent(
                quarter: quarter, name: chordName, frets: frets,
                baseFret: baseFret,
                notes: bucket.notes.map {
                    (trackIndex: $0.0, string: $0.1, fret: $0.2)
                }))
        }

        // Measure-level fallback for arpeggiated measures with no chord.
        if let first = score.tracks.first {
            // Covered measures in one sweep over the (sorted)
            // timeline; the old per-measure `timeline.contains`
            // scan was O(measures x events) on the main thread at
            // load (348 x events on Shine On).
            var covered = Set<Int>()
            var measureCursor = 0
            for event in timeline {
                while measureCursor + 1 < starts.count,
                      starts[measureCursor + 1] <= event.quarter {
                    measureCursor += 1
                }
                if measureCursor < starts.count,
                   event.quarter >= starts[measureCursor] {
                    covered.insert(measureCursor)
                }
            }
            for (measureIndex, _) in first.measures.enumerated() {
                let start = starts[safe: measureIndex] ?? 0
                if covered.contains(measureIndex) {
                    continue
                }
                var pitches: [Int] = []
                for track in score.tracks where !track.isPercussion {
                    guard let measure = track.measures[safe: measureIndex]
                    else { continue }
                    for voice in measure.voices {
                        for beat in voice {
                            for note in beat.notes {
                                if let pitch = track.pitch(for: note) {
                                    pitches.append(pitch)
                                }
                            }
                        }
                    }
                }
                if let chord = ChordRecognizer.recognize(
                    pitches: pitches, preferFlats: preferFlats) {
                    timeline.append(ChordEvent(quarter: start, name: chord.name,
                                               frets: [], baseFret: 0, notes: []))
                }
            }
        }
        timeline.sort { $0.quarter < $1.quarter }

        // Drop passing chords shorter than half a beat (except at
        // measure starts), then merge consecutive duplicates.
        var filtered: [ChordEvent] = []
        for (index, event) in timeline.enumerated() {
            let nextQuarter = index + 1 < timeline.count
                ? timeline[index + 1].quarter : event.quarter + 4
            // Binary search: was a linear `starts.contains` per
            // event, O(events x measures) at load.
            var low = 0
            var high = starts.count - 1
            var nearestStart = -1
            while low <= high {
                let mid = (low + high) / 2
                if starts[mid] <= event.quarter {
                    nearestStart = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            let atMeasureStart = (nearestStart >= 0
                    && abs(starts[nearestStart] - event.quarter) < 0.01)
                || (nearestStart + 1 < starts.count
                    && abs(starts[nearestStart + 1] - event.quarter) < 0.01)
            if nextQuarter - event.quarter < 0.5, !atMeasureStart,
               !event.frets.isEmpty == false {
                continue
            }
            if filtered.last?.name == event.name { continue }
            filtered.append(event)
        }
        return filtered
    }

    public static func current(in timeline: [ChordEvent],
                               atQuarter quarter: Double) -> ChordEvent? {
        // Binary search (timeline is quarter-sorted); this is
        // called several times per 15 Hz playback publish and
        // used to linear-scan every event.
        var low = 0
        var high = timeline.count - 1
        var result: ChordEvent?
        while low <= high {
            let mid = (low + high) / 2
            if timeline[mid].quarter <= quarter + 0.001 {
                result = timeline[mid]
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result ?? timeline.first
    }
}

// MARK: - Scales & chord library

public enum ScaleMode: String, CaseIterable, Sendable {
    case major, minor, pentMaj, pentMin, blues, dorian, mixolydian

    public var intervals: [Int] {
        switch self {
        case .major: return [0, 2, 4, 5, 7, 9, 11]
        case .minor: return [0, 2, 3, 5, 7, 8, 10]
        case .pentMaj: return [0, 2, 4, 7, 9]
        case .pentMin: return [0, 3, 5, 7, 10]
        case .blues: return [0, 3, 5, 6, 7, 10]
        case .dorian: return [0, 2, 3, 5, 7, 9, 10]
        case .mixolydian: return [0, 2, 4, 5, 7, 9, 10]
        }
    }
}

/// Common open/barre shapes, frets highest string first, -1 muted.
public enum ChordLibrary: Sendable {
    public static let shapes: [(name: String, frets: [Int])] = [
        ("C", [0, 1, 0, 2, 3, -1]), ("G", [3, 0, 0, 0, 2, 3]),
        ("D", [2, 3, 2, 0, -1, -1]), ("A", [0, 2, 2, 2, 0, -1]),
        ("E", [0, 0, 1, 2, 2, 0]), ("F", [1, 1, 2, 3, 3, 1]),
        ("Am", [0, 1, 2, 2, 0, -1]), ("Em", [0, 0, 0, 2, 2, 0]),
        ("Dm", [1, 3, 2, 0, -1, -1]), ("Bm", [2, 3, 4, 4, 2, 2]),
        ("G7", [1, 0, 0, 0, 2, 3]), ("Cadd9", [3, 3, 0, 2, 3, -1]),
        ("Dsus2", [0, 3, 2, 0, -1, -1]), ("Asus2", [0, 0, 2, 2, 0, -1]),
        ("A7", [0, 2, 0, 2, 0, -1]), ("E7", [0, 0, 1, 0, 2, 0]),
        ("D7", [2, 1, 2, 0, -1, -1]), ("B7", [2, 0, 2, 1, 2, -1]),
        ("Cmaj7", [0, 0, 0, 2, 3, -1]), ("Am7", [0, 1, 0, 2, 0, -1]),
        ("Em7", [0, 3, 0, 2, 2, 0]), ("Dm7", [1, 1, 2, 0, -1, -1]),
        ("F#m", [2, 2, 2, 4, 4, 2]), ("C#m", [4, 5, 6, 6, 4, -1]),
        ("Bb", [1, 3, 3, 3, 1, -1]), ("Eb", [3, 4, 3, 1, -1, -1]),
        ("Ab", [4, 4, 5, 6, 6, 4]), ("Db", [1, 2, 1, 3, 4, -1]),
        ("Gsus4", [3, 1, 0, 0, 2, 3]), ("Dsus4", [3, 3, 2, 0, -1, -1]),
        ("Asus4", [0, 3, 2, 2, 0, -1]), ("Esus4", [0, 0, 2, 2, 2, 0]),
    ]
}

// MARK: - Fretboard helpers

/// The finger shown for one active note. `finger` is 1 = index
/// ... 4 = little; 0 means an open string when suggested, or
/// the thumb when it comes from the score (GP encoding), shown
/// as "T" so the two never look alike. `isFromScore` separates
/// fingering written in the file from our suggestion; the UI
/// draws the two differently (bold vs italic).
public struct FingerAssignment: Equatable, Sendable {
    public var finger: Int
    public var isFromScore: Bool
    public init(finger: Int, isFromScore: Bool) {
        self.finger = finger
        self.isFromScore = isFromScore
    }
    public var label: String {
        isFromScore && finger == 0 ? "T" : "\(finger)"
    }
}

public struct ActiveNote: Equatable, Sendable {
    public var string: Int
    public var fret: Int
    public var pitch: Int
    public var isSelected: Bool
    /// Fingering written in the score (0 thumb ... 4 little).
    public var leftFinger: Int?
    public var rightFinger: Int?
    public var isDead: Bool
    /// Finger to display: the score's own when written, else a
    /// position-based suggestion. Nil for dead notes, which get
    /// no finger label at all.
    public var fingerAssignment: FingerAssignment?
    public init(string: Int, fret: Int, pitch: Int, isSelected: Bool = false,
                leftFinger: Int? = nil, rightFinger: Int? = nil,
                isDead: Bool = false,
                fingerAssignment: FingerAssignment? = nil) {
        self.string = string
        self.fret = fret
        self.pitch = pitch
        self.isSelected = isSelected
        self.leftFinger = leftFinger
        self.rightFinger = rightFinger
        self.isDead = isDead
        self.fingerAssignment = fingerAssignment
    }
}

public enum Fretboard: Sendable {
    /// Right-hand finger letter (p-i-m-a-c) for a model finger.
    public static func rightFingerLabel(_ finger: Int?) -> String? {
        guard let finger, (0...4).contains(finger) else { return nil }
        return ["p", "i", "m", "a", "c"][finger]
    }

    public static func activeNotes(track: Track, score: Score,
                                   atQuarter quarter: Double,
                                   measureStarts: [Double]? = nil)
        -> [ActiveNote] {
        if track.isPercussion { return [] }
        let starts = measureStarts ?? score.measureStartQuarters()
        // Only the measure containing the quarter (plus the previous
        // one, for a beat ringing over an incomplete barline) can
        // contain sounding notes. This used to scan every beat of
        // the track, several times per UI redraw during playback.
        var low = 0
        var high = starts.count - 1
        var current = 0
        while low <= high {
            let mid = (low + high) / 2
            if starts[mid] <= quarter {
                current = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let firstMeasure = max(0, current - 1)
        let lastMeasure = min(track.measures.count - 1, current)
        guard lastMeasure >= firstMeasure else { return [] }
        var entries: [(onset: Double, measure: Int, note: Note,
                       pitch: Int)] = []
        for measureIndex in firstMeasure...lastMeasure {
            let measure = track.measures[measureIndex]
            for voice in measure.voices {
                var cursor = starts[safe: measureIndex] ?? 0
                for beat in voice {
                    let duration = beat.quarterNotes
                    if quarter >= cursor - 1e-9,
                       quarter < cursor + duration - 1e-9, !beat.isRest {
                        for note in beat.notes {
                            if let pitch = track.pitch(for: note) {
                                entries.append((cursor, measureIndex,
                                                note, pitch))
                            }
                        }
                    }
                    cursor += duration
                }
            }
        }
        // Finger assignment is per beat onset: notes of one beat
        // share a hand position, and the position is estimated
        // from the surrounding beats of the same track.
        var assignments: [Int: FingerAssignment?] = [:]
        var groups: [Int: [Int]] = [:]
        for (index, entry) in entries.enumerated() {
            groups[Int((entry.onset * 960).rounded()), default: []]
                .append(index)
        }
        for (_, indices) in groups {
            guard let first = indices.first else { continue }
            let groupNotes = indices.map { entries[$0].note }
            let anchor = positionAnchor(
                track: track, starts: starts,
                centerOnset: entries[first].onset,
                centerMeasure: entries[first].measure,
                groupNotes: groupNotes)
            let fretted = groupNotes.filter {
                $0.fret > 0 && !$0.techniques.contains(.deadNote)
            }
            let minFret = fretted.map(\.fret).min()
            let barre = minFret != nil
                && fretted.filter { $0.fret == minFret }.count >= 3
            for index in indices {
                let note = entries[index].note
                assignments[index] = assignment(
                    for: note, anchor: anchor, minFret: minFret,
                    barre: barre)
            }
        }
        return entries.enumerated().map { index, entry in
            ActiveNote(
                string: entry.note.string, fret: entry.note.fret,
                pitch: entry.pitch,
                leftFinger: entry.note.leftFinger,
                rightFinger: entry.note.rightFinger,
                isDead: entry.note.techniques.contains(.deadNote),
                fingerAssignment: assignments[index] ?? nil)
        }
    }

    private static func assignment(for note: Note, anchor: Int,
                                   minFret: Int?, barre: Bool)
        -> FingerAssignment? {
        // Dead/muted notes have no fingering to show; the old
        // `?? 0` fallback labelled them open strings.
        if note.techniques.contains(.deadNote) { return nil }
        if let left = note.leftFinger {
            return FingerAssignment(finger: left, isFromScore: true)
        }
        if note.fret == 0 {
            return FingerAssignment(finger: 0, isFromScore: false)
        }
        if barre, note.fret == minFret {
            return FingerAssignment(finger: 1, isFromScore: false)
        }
        return FingerAssignment(
            finger: max(1, min(4, note.fret - anchor + 1)),
            isFromScore: false)
    }

    /// Hand position (the fret the index finger sits on) for a
    /// beat, estimated from the same track's beats within four
    /// beats either side. The old rule anchored on the current
    /// beat alone (`finger = fret - beatMinFret + 1`), so every
    /// single note was finger 1. Here the position is the
    /// four-fret span covering the most window notes, nearer
    /// beats weighted more (1/(1+distance)), ties broken toward
    /// the current beat's lowest fret. On the user's scores
    /// (17,698 non-percussion, non-dead notes, no written
    /// fingering) this moves the 0/1/2/3/4 split from
    /// 28.4/58.8/4.4/7.1/1.4 to 28.4/33.4/9.9/18.8/9.5.
    private static func positionAnchor(track: Track, starts: [Double],
                                       centerOnset: Double,
                                       centerMeasure: Int,
                                       groupNotes: [Note]) -> Int {
        let groupFretted = groupNotes.filter {
            $0.fret > 0 && !$0.techniques.contains(.deadNote)
        }
        guard let currentMin = groupFretted.map(\.fret).min() else {
            return 1
        }
        let events = windowEvents(track: track, starts: starts,
                                  centerOnset: centerOnset,
                                  centerMeasure: centerMeasure)
        guard let center = events.firstIndex(where: {
            abs($0.onset - centerOnset) < 1e-6
        }) else { return currentMin }
        var window: [(fret: Int, weight: Double)] = []
        for index in max(0, center - 4)...min(events.count - 1, center + 4) {
            let weight = 1.0 / (1.0 + Double(abs(index - center)))
            for note in events[index].notes
            where note.fret > 0
                && !note.techniques.contains(.deadNote) {
                window.append((note.fret, weight))
            }
        }
        guard let maxFret = window.map(\.fret).max() else {
            return currentMin
        }
        var bestAnchor = currentMin
        var bestScore = -Double.infinity
        for anchor in 1...max(1, maxFret) {
            var score = -0.01 * Double(abs(anchor - currentMin))
            for entry in window
            where entry.fret >= anchor && entry.fret <= anchor + 3 {
                score += entry.weight
            }
            if score > bestScore {
                bestScore = score
                bestAnchor = anchor
            }
        }
        return bestAnchor
    }

    /// Beat onsets of the track around a center onset, voices
    /// merged by onset (rests included: they occupy a beat of
    /// the window). The measure range expands until four beats
    /// either side are covered or the track ends, so playback
    /// redraws never scan the whole track.
    private static func windowEvents(track: Track, starts: [Double],
                                     centerOnset: Double,
                                     centerMeasure: Int)
        -> [(onset: Double, notes: [Note])] {
        var radius = 4
        while true {
            let first = max(0, centerMeasure - radius)
            let last = min(track.measures.count - 1,
                           centerMeasure + radius)
            guard last >= first else { return [] }
            var byKey: [Int: (onset: Double, notes: [Note])] = [:]
            for measureIndex in first...last {
                for voice in track.measures[measureIndex].voices {
                    var cursor = starts[safe: measureIndex] ?? 0
                    for beat in voice {
                        let key = Int((cursor * 960).rounded())
                        if byKey[key] == nil {
                            byKey[key] = (cursor, [])
                        }
                        if !beat.isRest {
                            byKey[key]?.notes.append(
                                contentsOf: beat.notes)
                        }
                        cursor += beat.quarterNotes
                    }
                }
            }
            let events = byKey.values.sorted { $0.onset < $1.onset }
            let coversAll = first == 0
                && last == track.measures.count - 1
            if coversAll { return events }
            if let center = events.firstIndex(where: {
                abs($0.onset - centerOnset) < 1e-6
            }), center >= 4, events.count - 1 - center >= 4 {
                return events
            }
            radius *= 2
        }
    }

    /// Fingers by string for notes that already carry an
    /// assignment (from `activeNotes`); notes without one fall
    /// back to the current-beat rule. Dead notes are omitted.
    public static func suggestedFingers(notes: [ActiveNote]) -> [Int: Int] {
        var result: [Int: Int] = [:]
        let fretted = notes.filter { $0.fret > 0 && !$0.isDead }
        let minFret = fretted.map(\.fret).min()
        let barre = minFret != nil
            && fretted.filter { $0.fret == minFret }.count >= 3
        for note in notes where !note.isDead {
            if let assignment = note.fingerAssignment {
                result[note.string] = assignment.finger
            } else if let left = note.leftFinger {
                result[note.string] = left
            } else if note.fret == 0 {
                result[note.string] = 0
            } else if let minFret {
                result[note.string] = barre && note.fret == minFret
                    ? 1
                    : max(1, min(4, note.fret - minFret + 1))
            }
        }
        return result
    }

    public static func stringFret(track: Track,
                                  pitch: Int) -> (string: Int, fret: Int)? {
        var best: (string: Int, fret: Int, score: Double)?
        for (index, open) in track.tuning.enumerated() {
            let fret = pitch - open - track.capo
            guard fret >= 0, fret <= 24 else { continue }
            let score = abs(Double(fret) - 7) + Double(index) * 0.01
            if best.map({ score < $0.score }) ?? true {
                best = (index + 1, fret, score)
            }
        }
        guard let found = best else { return nil }
        return (found.string, found.fret)
    }
}

// MARK: - Repeat expansion

public struct RepeatSegment: Equatable, Sendable {
    public var scoreStart: Double
    public var scoreEnd: Double
    public init(scoreStart: Double, scoreEnd: Double) {
        self.scoreStart = scoreStart
        self.scoreEnd = scoreEnd
    }
}

public enum RepeatExpander: Sendable {
    /// Measure segments in performance order, honoring repeat start/end
    /// and alternate endings. Returns nil when there is nothing to expand.
    public static func segments(score: Score) -> [RepeatSegment]? {
        guard let track = score.tracks.first else { return nil }
        let starts = score.measureStartQuarters()
        let total = score.totalQuarters
        func endQuarter(_ index: Int) -> Double {
            index + 1 < starts.count ? starts[index + 1] : total
        }
        let hasRepeat = track.measures.contains {
            $0.repeatStart || $0.repeatEndCount > 0 || $0.alternateEndings != 0
        }
        guard hasRepeat else { return nil }

        var segments: [RepeatSegment] = []
        var repeatStart = 0
        var pass = 1
        var index = 0
        var guardCount = 0
        while index < track.measures.count {
            guardCount += 1
            if guardCount > track.measures.count * 16 + 64 { break }
            let measure = track.measures[index]
            if measure.repeatStart { repeatStart = index }
            let alternate = max(0, measure.alternateEndings)
            // Pass is clamped to the alternate-ending mask width:
            // 1 << (pass - 1) traps once pass exceeds 63.
            let passBit = 1 << (min(ScoreLimits.maxRepeatCount,
                                    max(1, pass)) - 1)
            if alternate != 0, alternate & passBit == 0 {
                index += 1
                continue
            }
            segments.append(RepeatSegment(
                scoreStart: starts[safe: index] ?? 0,
                scoreEnd: endQuarter(index)))
            let repeatEndCount = ScoreLimits.repeatCount(
                measure.repeatEndCount)
            if repeatEndCount > 0, pass < repeatEndCount {
                pass += 1
                index = repeatStart
                continue
            }
            if repeatEndCount > 0 {
                pass = 1
                repeatStart = index + 1
            }
            index += 1
        }
        return segments.isEmpty ? nil : segments
    }
}

// MARK: - Jianpu / numbered notation (Top10 #8, basic)
//
// 简谱 display model: 1 = tonic of the key signature, 2...7 the
// major scale degrees, 0 = rest. Chromatic pitches take a #
// (sharp keys / C major) or b (flat keys) on the nearest degree.
// Octave dots: one combining dot above/below per octave away
// from the tonic's home octave (the tonic nearest middle C).
// Duration marks follow the usual convention: underlines for
// eighth-and-shorter, " -" extensions for half/whole, a dot
// for dotted values. This is the text/model layer a canvas
// renderer draws from; it makes no layout decisions.

public struct JianpuNote: Equatable, Sendable {
    /// 1...7 scale degree, 0 = rest.
    public var degree: Int
    /// -1 flat, 0 natural, 1 sharp (chromatic pitches only).
    public var accidental: Int
    /// +1 = one dot above, -1 = one dot below, etc.
    public var octaveDots: Int

    public init(degree: Int, accidental: Int = 0,
                octaveDots: Int = 0) {
        self.degree = min(7, max(0, degree))
        self.accidental = min(1, max(-1, accidental))
        self.octaveDots = min(3, max(-3, octaveDots))
    }

    /// Display text, e.g. "1", "#4", "b7", "5" + combining dot
    /// above (U+0307) / below (U+0323) per octave.
    public var text: String {
        var result = accidental > 0 ? "#"
            : accidental < 0 ? "b" : ""
        result += String(degree)
        if octaveDots > 0 {
            result += String(repeating: "\u{0307}",
                             count: octaveDots)
        } else if octaveDots < 0 {
            result += String(repeating: "\u{0323}",
                             count: -octaveDots)
        }
        return result
    }
}

public enum Jianpu {
    /// Tonic pitch class for a key signature (sharps positive):
    /// fifths * 7 mod 12 (C=0, G=7, F=5, Eb=3, ...).
    public static func tonicPitchClass(keySignature: Int) -> Int {
        let key = min(7, max(-7, keySignature))
        return ((key * 7) % 12 + 12) % 12
    }

    /// "1=C" / "1=G" / "1=Eb" header text for a key signature.
    public static func keyLabel(keySignature: Int) -> String {
        let tonic = tonicPitchClass(keySignature: keySignature)
        let name = PitchName.name(
            pitchClass: tonic, preferFlats: keySignature < 0)
        return "1=\(name)"
    }

    /// Home-octave tonic pitch: the tonic nearest middle C
    /// (C4=60 in C major, G4=67 in G major, F4=65 in F major).
    static func referenceTonic(keySignature: Int) -> Int {
        let pc = tonicPitchClass(keySignature: keySignature)
        return pc <= 6 ? 60 + pc : 48 + pc
    }

    /// Convert a MIDI pitch to a jianpu degree in the given key.
    public static func note(pitch: Int,
                            keySignature: Int) -> JianpuNote {
        let clamped = min(127, max(0, pitch))
        let tonic = tonicPitchClass(keySignature: keySignature)
        let offset = ((clamped - tonic) % 12 + 12) % 12
        // Major scale semitone offsets by degree 1...7.
        let scale = [0, 2, 4, 5, 7, 9, 11]
        var degree = 1
        var accidental = 0
        if let index = scale.firstIndex(of: offset) {
            degree = index + 1
        } else if keySignature < 0 {
            // Flat spelling: b2, b3, b5, b6, b7.
            let flatMap: [Int: Int] = [1: 2, 3: 3, 6: 5, 8: 6,
                                       10: 7]
            degree = flatMap[offset] ?? 1
            accidental = -1
        } else {
            // Sharp spelling: #1, #2, #4, #5, #6.
            let sharpMap: [Int: Int] = [1: 1, 3: 2, 6: 4, 8: 5,
                                        10: 6]
            degree = sharpMap[offset] ?? 1
            accidental = 1
        }
        // Octave dots relative to the home tonic: floor division
        // so a pitch just below the tonic (7 under 1) already
        // carries one dot below, as written jianpu does.
        let reference = referenceTonic(
            keySignature: keySignature)
        let distance = clamped - reference
        var octaveDots = distance / 12
        if distance < 0 && distance % 12 != 0 {
            octaveDots -= 1
        }
        // A chromatic flat/sharp spelling can sit in the next
        // degree's octave (b1 above the tonic is really b2 of
        // the home octave in flat keys); the maps above already
        // pick the in-octave degree, so no correction is needed
        // beyond clamping in JianpuNote.init.
        return JianpuNote(degree: degree,
                          accidental: accidental,
                          octaveDots: octaveDots)
    }

    /// Underlines under the digit: eighth 1, 16th 2, 32nd 3,
    /// 64th 4; quarter and longer 0.
    public static func underlines(for duration: NoteDuration)
        -> Int {
        switch duration {
        case .whole, .half, .quarter: return 0
        case .eighth: return 1
        case .sixteenth: return 2
        case .thirtySecond: return 3
        case .sixtyFourth: return 4
        }
    }

    /// One beat as jianpu text: rest "0", single note, or a
    /// chord as stacked degrees joined by "/" (basic display;
    /// a canvas renderer stacks them vertically). Duration
    /// marks: " -" per extra quarter for half/whole, "." for
    /// dotted, underlines as combining low line (U+0332).
    public static func text(for beat: Beat, track: Track,
                            keySignature: Int) -> String {
        let pitches = beat.notes.compactMap {
            track.pitch(for: $0)
        }.sorted()
        var body: String
        if beat.isRest || pitches.isEmpty {
            body = "0"
        } else {
            body = pitches.map {
                note(pitch: $0, keySignature: keySignature).text
            }.joined(separator: "/")
        }
        let lines = underlines(for: beat.duration)
        if lines > 0 {
            body += String(repeating: "\u{0332}", count: lines)
        }
        if beat.dots > 0 {
            body += String(repeating: ".",
                           count: ScoreLimits.dots(beat.dots))
        }
        // Half = "1 -", whole = "1 - - -" (one dash per extra
        // quarter note).
        let extraQuarters = Int(beat.quarterNotes.rounded()) - 1
        if extraQuarters > 0,
           (beat.duration == .half || beat.duration == .whole) {
            body += String(repeating: " -",
                           count: extraQuarters)
        }
        return body
    }

    /// One measure (one voice) as space-separated jianpu with
    /// barlines: "| 1 2 3 5 |". Key header is separate
    /// (`keyLabel`) so callers show it once per system.
    public static func measureText(_ measure: Measure,
                                   track: Track,
                                   voice: Int = 0) -> String {
        guard measure.voices.indices.contains(voice) else {
            return "| |"
        }
        let beats = measure.voices[voice].map {
            text(for: $0, track: track,
                 keySignature: measure.keySignature)
        }
        return "| " + beats.joined(separator: " ") + " |"
    }
}
