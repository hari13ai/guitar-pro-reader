import Foundation

// MARK: - Guitar Pro 3/4/5 binary parser
//
// Implemented from the publicly documented GP5.10 file layout (the same
// layout description the open-source tab editors work from), with the
// documented GP3/GP4 conditional fields. It extracts score info, tempo,
// tracks (tuning/capo/program), measures, beats and notes including the
// common techniques. Rare effect payloads (chord diagrams, beat
// effects) are skipped according to the documented sizes.
//
// MIDI routing follows the import logic of alphaTab (CoderLine/alphaTab,
// MPL-2.0; logic studied, no code copied): the channel table is
// 4 ports x 16 channels, a track's port/channel/effectChannel are
// 1-based in the file, an out-of-range port/channel falls back to
// program 0, percussion is track flag bit 0 with program forced to 0,
// the GP5 track tail's 4th byte is the bank, and a mix-table
// instrument change on the first beat of the first measure sets the
// starting program while later ones become program-change automation.
//
// NOTE: this parser has not been verified against a corpus of real-world
// GP3/4/5 files in this environment; see README "已知限制".

public enum GpBinaryParser {
    public static func parse(_ data: Data) throws -> Score {
        let reader = Reader(bytes: [UInt8](data))
        var parser = Parser(reader: reader)
        return try parser.parseScore()
    }

    /// Drum-name guard: a few scores name the drum track but forget
    /// the percussion flag (library audit: 9 tracks). Shared with the
    /// GPIF parser.
    static func hasDrumName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let drum = lower.contains("drum") || lower.contains("percuss")
            || name.contains("爵士鼓") || name.contains("打击乐")
            || name.contains("敲击乐")
        let melodic = lower.contains("guitar") || lower.contains("gtr")
            || lower.contains("bass") || name.contains("吉他")
            || name.contains("贝斯")
        return drum && !melodic
    }

    // MARK: Byte reader

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        var remaining: Int { bytes.count - offset }

        mutating func byte() throws -> Int {
            guard offset < bytes.count else {
                throw ScoreError.corrupted("binary-eof@\(offset)")
            }
            defer { offset += 1 }
            return Int(bytes[offset])
        }

        mutating func signedByte() throws -> Int {
            let value = try byte()
            return value > 127 ? value - 256 : value
        }

        mutating func int16() throws -> Int {
            let low = try byte()
            let high = try byte()
            let value = low | (high << 8)
            return value > 32767 ? value - 65536 : value
        }

        mutating func int32() throws -> Int {
            var value = 0
            for shift in [0, 8, 16, 24] {
                value |= try byte() << shift
            }
            return value > Int32.max ? value - 4294967296 : value
        }

        mutating func skip(_ count: Int) throws {
            guard count >= 0, offset + count <= bytes.count else {
                throw ScoreError.corrupted("binary-skip@\(offset)+\(count)")
            }
            offset += count
        }

        mutating func rawBytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0, offset + count <= bytes.count else {
                throw ScoreError.corrupted("binary-read@\(offset)+\(count)")
            }
            defer { offset += count }
            return Array(bytes[offset..<(offset + count)])
        }

        static func decodeString(_ bytes: [UInt8]) -> String {
            let trimmed = Array(bytes.prefix { $0 != 0 })
            if let utf8 = String(bytes: trimmed, encoding: .utf8) {
                return utf8.trimmingCharacters(in: .whitespaces)
                    .repairingMojibake()
            }
            // Older files often carry GBK/GB2312 (Chinese tabs) or cp1252
            // bytes. 0x80000632 is NSGB2312StringEncoding; if it yields
            // nothing we fall back to Latin-1 so parsing never fails here.
            let gb2312 = String.Encoding(rawValue: 0x8000_0632)
            if let gb = String(bytes: trimmed, encoding: gb2312) {
                return gb.trimmingCharacters(in: .whitespaces)
            }
            return (String(bytes: trimmed, encoding: .isoLatin1) ?? "")
                .trimmingCharacters(in: .whitespaces)
        }

        /// int32 field length (including the length byte), byte length, text.
        mutating func intByteSizeString() throws -> String {
            let fieldLength = try int32()
            guard fieldLength >= 1 else { return "" }
            let length = try byte()
            let text = Reader.decodeString(try rawBytes(length))
            let extra = fieldLength - 1 - length
            if extra > 0 { try skip(extra) }
            return text
        }

        /// Byte length followed by a fixed-size field (track name: 40).
        mutating func byteSizeString(fieldSize: Int) throws -> String {
            let length = try byte()
            let field = try rawBytes(fieldSize)
            return Reader.decodeString(Array(field.prefix(min(length, fieldSize))))
        }
    }

    // MARK: Parser

    private struct Parser {
        var reader: Reader
        var major = 5
        var minor = 10
        var currentMeasureIndex = 0
        var currentTrackIndex = 0
        /// Quarter offset of the beat being parsed within its measure.
        var currentBeatOffset = 0.0
        /// Mix-table tempo changes in file order, with the beat's
        /// quarter offset inside its measure (rubato scores write
        /// several changes inside one measure; all are kept).
        var pendingTempoChanges: [(measure: Int, offset: Double,
                                    bpm: Double)] = []
        /// Mix-table instrument changes in file order:
        /// (track, measure, quarter offset in measure, program).
        var pendingInstrumentChanges: [(track: Int, measure: Int,
                                        offset: Double, program: Int)] = []
        var is51: Bool { major > 5 || (major == 5 && minor >= 10) }

        mutating func parseScore() throws -> Score {
            // Version header: length byte + 30-byte field.
            let versionLength = try reader.byte()
            let versionField = try reader.rawBytes(30)
            let version = Reader.decodeString(
                Array(versionField.prefix(min(versionLength, 30))))
            guard version.contains("GUITAR PRO") || version.contains("GUITARE PRO") else {
                throw ScoreError.unrecognizedFormat
            }
            parseVersion(version)
            if major < 3 {
                return try parseGP1Partial(version: version)
            }

            var score = Score(sourceFormat: "GP\(major)")
            score.title = try reader.intByteSizeString()
            score.subtitle = try reader.intByteSizeString()
            score.artist = try reader.intByteSizeString()
            score.album = try reader.intByteSizeString()
            if major >= 5 { _ = try reader.intByteSizeString() } // words
            score.composer = try reader.intByteSizeString()
            _ = try reader.intByteSizeString() // copyright
            _ = try reader.intByteSizeString() // tabber
            _ = try reader.intByteSizeString() // instructions
            let noticeCount = try reader.int32()
            for _ in 0..<max(0, noticeCount) {
                _ = try reader.intByteSizeString()
            }

            if major <= 4 { _ = try reader.byte() } // shuffle / triplet feel
            if major >= 4 {
                _ = try reader.int32() // lyric track
                for _ in 0..<5 {
                    _ = try reader.int32() // start bar
                    let length = try reader.int32()
                    try reader.skip(max(0, length))
                }
            }
            if is51 {
                // RSE master volume/EQ: volume, unknown, 11 EQ bytes.
                _ = try reader.int32()
                _ = try reader.int32()
                try reader.skip(11)
            }
            if major >= 5 {
                // Page setup.
                for _ in 0..<7 { _ = try reader.int32() }
                _ = try reader.int16()
                for _ in 0..<10 { _ = try reader.intByteSizeString() }
            }

            if major >= 5 { _ = try reader.intByteSizeString() } // tempo text
            let rawTempo = Double(try reader.int32())
            score.tempo = rawTempo > 0
                ? ScoreLimits.bpm(rawTempo) : 120
            if is51 { _ = try reader.byte() } // hide tempo
            if major >= 4 {
                _ = try reader.signedByte() // key
                try reader.skip(3)
                _ = try reader.byte() // octave
            } else {
                _ = try reader.int32() // key
            }

            // 64 MIDI channels: program, volume, pan, then 6 effect bytes.
            var channelPrograms: [Int] = []
            var channelVolumes: [Int] = []
            var channelPans: [Int] = []
            for _ in 0..<64 {
                channelPrograms.append(try reader.int32())
                channelVolumes.append(try reader.byte())
                channelPans.append(try reader.byte())
                try reader.skip(6)
            }

            if major >= 5 {
                try reader.skip(38) // musical directions
                _ = try reader.int32() // master reverb
            }

            let measureCount = try reader.int32()
            let trackCount = try reader.int32()
            guard measureCount > 0, measureCount < 100_000,
                  trackCount > 0, trackCount < 256 else {
                throw ScoreError.corrupted("binary-counts \(measureCount)/\(trackCount)")
            }

            struct Header {
                var numerator: Int
                var denominator: Int
                var section: String?
                var repeatStart: Bool
                var repeatEndCount: Int
                var alternateEndings: Int
                var keySignature: Int
            }
            var headers: [Header] = []
            var numerator = 4
            var denominator = 4
            var keySignature = 0
            pendingTempoChanges = []
            currentMeasureIndex = 0
            for measureIndex in 0..<measureCount {
                currentMeasureIndex = measureIndex
                // GP5 quirk (verified on a real v5.10 file): a padding byte
                // precedes every measure header after the first.
                if major >= 5, measureIndex > 0 { _ = try reader.byte() }
                let flags = try reader.byte()
                var section: String? = nil
                if flags & 0x01 != 0 { numerator = try reader.byte() }
                if flags & 0x02 != 0 { denominator = try reader.byte() }
                var repeatEndCount = 0
                if flags & 0x08 != 0 {
                    repeatEndCount = try reader.byte()
                }
                var alternateEndings = 0
                if major < 5 {
                    if flags & 0x10 != 0 {
                        alternateEndings = try reader.byte()
                    }
                    if flags & 0x20 != 0 {
                        section = try reader.intByteSizeString()
                        _ = try reader.int32() // color
                    }
                    if flags & 0x40 != 0 {
                        keySignature = try reader.signedByte()
                        _ = try reader.byte()
                    }
                } else {
                    if flags & 0x20 != 0 {
                        section = try reader.intByteSizeString()
                        _ = try reader.int32()
                    }
                    if flags & 0x40 != 0 {
                        keySignature = try reader.signedByte()
                        _ = try reader.byte()
                    }
                    if flags & 0x03 != 0 { _ = try reader.int32() } // beam values
                    // GP5 alternate endings take no extra byte: the
                    // value is the first of the two tail bytes
                    // (verified on real files with volta brackets;
                    // consuming an extra byte desynced the parse).
                    let tail1 = try reader.byte()
                    _ = try reader.byte() // padding
                    if flags & 0x10 != 0 {
                        alternateEndings = tail1
                    }
                }
                headers.append(Header(
                    numerator: max(1, numerator),
                    denominator: max(1, denominator),
                    section: section,
                    repeatStart: flags & 0x04 != 0,
                    repeatEndCount: repeatEndCount,
                    alternateEndings: alternateEndings,
                    keySignature: keySignature))
            }

            if major >= 5 { _ = try reader.byte() } // padding before track headers
            var tracks: [Track] = []
            for _ in 0..<trackCount {
                tracks.append(try parseTrackHeader(
                    channelPrograms: channelPrograms,
                    channelVolumes: channelVolumes,
                    channelPans: channelPans))
            }
            if major >= 5 { _ = try reader.byte() } // padding before beats

            pendingTempoChanges = []
            pendingInstrumentChanges = []
            currentMeasureIndex = 0
            for measureIndex in 0..<measureCount {
                currentMeasureIndex = measureIndex
                for trackIndex in 0..<trackCount {
                    currentTrackIndex = trackIndex
                    let voiceCount = major >= 5 ? 2 : 1
                    var voices: [[Beat]] = []
                    for _ in 0..<voiceCount {
                        let beatCount = try reader.int32()
                        guard beatCount >= 0, beatCount < 100_000 else {
                            throw ScoreError.corrupted("binary-beats \(beatCount)")
                        }
                        var beats: [Beat] = []
                        var cursor = 0.0
                        for _ in 0..<beatCount {
                            currentBeatOffset = cursor
                            let beat = try parseBeat(
                                stringCount: tracks[trackIndex].stringCount)
                            cursor += beat.quarterNotes
                            beats.append(beat)
                        }
                        if !beats.isEmpty { voices.append(beats) }
                    }
                    // Padding after each track; tolerate a missing final
                    // byte (real files may end exactly at the last beat).
                    if major >= 5, reader.remaining > 0 { _ = try reader.byte() }
                    let header = headers[measureIndex]
                    tracks[trackIndex].measures.append(Measure(
                        numerator: header.numerator,
                        denominator: header.denominator,
                        voices: voices.isEmpty
                            ? [[Beat(duration: .whole, isRest: true)]]
                            : voices,
                        sectionName: header.section,
                        repeatStart: header.repeatStart,
                        repeatEndCount: header.repeatEndCount,
                        alternateEndings: header.alternateEndings,
                        keySignature: header.keySignature))
                }
            }

            // Mix-table instrument changes: a change on the first beat
            // of the first measure is the track's starting program;
            // later changes are program-change automation. Percussion
            // keeps program 0. Duplicate positions: last one wins.
            for change in pendingInstrumentChanges {
                guard tracks.indices.contains(change.track),
                      !tracks[change.track].isPercussion else { continue }
                if change.measure == 0, change.offset == 0 {
                    tracks[change.track].midiProgram = change.program
                } else {
                    var changes = tracks[change.track].programChanges
                    changes.removeAll {
                        $0.measure == change.measure
                            && $0.quarterOffset == change.offset
                    }
                    changes.append(ProgramChange(
                        measure: change.measure,
                        quarterOffset: change.offset,
                        program: change.program,
                        bank: tracks[change.track].midiBank))
                    changes.sort {
                        ($0.measure, $0.quarterOffset)
                            < ($1.measure, $1.quarterOffset)
                    }
                    tracks[change.track].programChanges = changes
                }
            }

            score.tracks = tracks
            score.tempoMap = [TempoPoint(quarter: 0, bpm: score.tempo)]
            if !pendingTempoChanges.isEmpty {
                let starts = score.measureStartQuarters()
                var points = score.tempoMap
                for change in pendingTempoChanges {
                    points.append(TempoPoint(
                        quarter: (starts[safe: change.measure] ?? 0)
                            + change.offset,
                        bpm: change.bpm))
                }
                points.sort { $0.quarter < $1.quarter }
                // Same position written by several tracks (or voices):
                // the last one in file order wins, so no zero-length
                // segment keeps a stale tempo (Shine On m63: the
                // 138 after 127 must survive).
                var deduped: [TempoPoint] = []
                for point in points {
                    if let last = deduped.last,
                       abs(last.quarter - point.quarter) < 1e-9 {
                        deduped[deduped.count - 1] = point
                    } else {
                        deduped.append(point)
                    }
                }
                score.tempoMap = deduped
            }
            return score
        }

        private mutating func parseVersion(_ version: String) {
            // e.g. "FICHIER GUITAR PRO v5.10", "FICHIER GUITAR PRO L4.06"
            let digits = version.filter { $0.isNumber || $0 == "." }
            let parts = digits.split(separator: ".")
            if let first = parts.first, let value = Int(first) { major = value }
            if parts.count > 1, let value = Int(parts[1]) { minor = value }
        }

        /// GP1/GP2 (.gtp) partial parser.
        ///
        /// The v1.04 layout uses fixed-size Delphi-style string fields and
        /// 8 fixed track records; those offsets were verified against a
        /// real v1.04 sample (title/artist/comment/tempo/track names/
        /// tunings). The beat/note encoding of GP1 is not publicly
        /// documented, so notes are NOT decoded: the returned score has
        /// the tracks with a single empty measure and says so in
        /// `sourceFormat`. This is a known limitation, not silent data loss.
        private mutating func parseGP1Partial(version: String) throws -> Score {
            let bytes = reader.bytes
            func cString(at offset: Int) -> String {
                guard offset < bytes.count else { return "" }
                var end = offset
                while end < bytes.count, bytes[end] != 0 { end += 1 }
                return Reader.decodeString(Array(bytes[offset..<end]))
            }
            func int32LE(at offset: Int) -> Int {
                guard offset + 4 <= bytes.count else { return 0 }
                return Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                    | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
            }
            guard bytes.count > 1100 else {
                throw ScoreError.corrupted("gp1-too-short")
            }
            var score = Score(sourceFormat: "GP1-partial")
            score.title = cString(at: 33)
            score.artist = cString(at: 135)
            score.tempo = bytes.count > 287 && bytes[287] > 0
                ? ScoreLimits.bpm(Double(bytes[287])) : 120

            var tunings: [[Int]] = []
            for index in 0..<7 {
                let base = 299 + 28 * index
                let count = int32LE(at: base)
                var pitches: [Int] = []
                if count > 0, count <= 7 {
                    for string in 0..<count {
                        pitches.append(int32LE(at: base + 4 + 4 * string))
                    }
                }
                tunings.append(pitches)
            }
            for index in 0..<8 {
                let base = 521 + 71 * index
                guard base + 16 < bytes.count else { break }
                var track = Track(name: cString(at: base + 16))
                if track.name.isEmpty { track.name = "Track \(index + 1)" }
                track.midiProgram = min(127, Int(bytes[base + 2]))
                track.isPercussion = bytes[base + 15] == 10
                    || track.name.lowercased().contains("percussion")
                if track.isPercussion {
                    track.midiProgram = 0
                    track.midiChannel = 9
                }
                if index < tunings.count, !tunings[index].isEmpty {
                    track.tuning = tunings[index]
                }
                track.measures = [Measure(voices: [[Beat(duration: .whole, isRest: true)]])]
                score.tracks.append(track)
            }
            if score.tracks.isEmpty {
                throw ScoreError.unsupported("gp1-empty \(version)")
            }
            return score
        }

        private mutating func parseTrackHeader(channelPrograms: [Int],
                                               channelVolumes: [Int],
                                               channelPans: [Int]) throws -> Track {
            let flags = try reader.byte()
            var track = Track(name: try reader.byteSizeString(fieldSize: 40))
            let stringCount = try reader.int32()
            var tuning: [Int] = []
            for index in 0..<7 {
                let pitch = try reader.int32()
                if index < stringCount { tuning.append(pitch) }
            }
            if !tuning.isEmpty { track.tuning = tuning }
            // Port / channel / effect channel are 1-based in the file
            // (drums = channel 10); the channel table is 4 ports x 16
            // channels, so the row is (port - 1) * 16 + (channel - 1).
            // Indexing by channel alone read the wrong program for
            // every port > 1 track, and indexing with the raw 1-based
            // channel shifted programs by one row. An out-of-range
            // port/channel has no table row: program defaults to 0.
            let port = try reader.int32()
            let channel = try reader.int32()
            _ = try reader.int32() // effects channel (1-based, unused)
            _ = try reader.int32() // fret count
            track.capo = try reader.int32()
            _ = try reader.int32() // color
            track.isPercussion = flags & 0x01 != 0
                || GpBinaryParser.hasDrumName(track.name)
            track.midiPort = max(0, port - 1)
            track.midiChannel = min(15, max(0, channel - 1))
            if (1...4).contains(port), (1...16).contains(channel) {
                let channelIndex = (port - 1) * 16 + (channel - 1)
                track.midiProgram = min(127, max(0,
                    channelPrograms[channelIndex]))
                let volume = channelVolumes[channelIndex]
                let pan = channelPans[channelIndex]
                if volume > 0, volume <= 16 {
                    track.volume = min(1, Double(volume) / 16)
                }
                if pan >= 0, pan <= 16 {
                    track.pan = max(-1, min(1, Double(pan - 8) / 8))
                }
            } else {
                track.midiProgram = 0
            }
            // Percussion program is forced to 0; the channel row's
            // program is not a drum-kit number.
            if track.isPercussion { track.midiProgram = 0 }
            if is51 {
                // Track settings fixed part; byte 4 (after staff
                // flags / MIDI auto / RSE accent) is the bank.
                let tail = try reader.rawBytes(49)
                track.midiBank = Int(tail[3])
                _ = try reader.intByteSizeString() // effect 1 name
                _ = try reader.intByteSizeString() // effect 2 name
            } else if major == 5 {
                let tail = try reader.rawBytes(45)
                track.midiBank = Int(tail[3])
            }
            return track
        }

        private mutating func parseBeat(stringCount: Int) throws -> Beat {
            let flags = try reader.byte()
            var beat = Beat()
            beat.dots = flags & 0x01 != 0 ? 1 : 0
            var restType: Int? = nil
            if flags & 0x40 != 0 {
                restType = try reader.signedByte()
            }
            let durationValue = try reader.signedByte()
            beat.duration = NoteDuration(binaryValue: durationValue) ?? .quarter
            if flags & 0x20 != 0 {
                let tuplet = try reader.int32()
                if tuplet > 0 {
                    beat.tupletNotes = tuplet
                    beat.tupletInTimeOf = tuplet == 3 ? 2 : (tuplet <= 7 ? 4 : 8)
                }
            }
            if flags & 0x02 != 0 {
                if let chord = try readChordDiagram(stringCount: stringCount) {
                    beat.chordName = chord.name
                    beat.chordFrets = chord.frets
                    beat.chordBaseFret = chord.baseFret
                }
            }
            if flags & 0x04 != 0 {
                beat.text = try reader.intByteSizeString()
            }
            var beatTechniques: Technique = []
            if flags & 0x08 != 0 {
                let effects = try parseBeatEffects()
                beatTechniques = effects.techniques
                beat.strumDirection = effects.strumDirection
            }
            if flags & 0x10 != 0 { try readMixTableChange() }

            let stringMask = try reader.byte()
            var notes: [Note] = []
            // Bit (7 - string): string 1 -> bit 6, string 6 -> bit 1, string 7 -> bit 0.
            for string in 1...7 where stringMask & (1 << (7 - string)) != 0 {
                if let note = try parseNote(string: string), string <= stringCount {
                    notes.append(note)
                }
            }
            if major >= 5 {
                // Transpose data is per-beat (after all notes), verified on
                // a real v5.10 file.
                let transpose = try reader.int16()
                if transpose & 0x0800 != 0 { _ = try reader.byte() }
            }
            if !beatTechniques.isEmpty {
                for index in notes.indices {
                    notes[index].techniques.formUnion(beatTechniques)
                }
            }
            beat.notes = notes
            beat.isRest = restType != nil || notes.isEmpty
            return beat
        }

        private mutating func parseNote(string: Int) throws -> Note? {
            let flags = try reader.byte()
            var note = Note(string: string, fret: 0)
            var hasType = false
            if flags & 0x20 != 0 {
                hasType = true
                let type = try reader.byte()
                if type == 2 { note.techniques.insert(.tie) }
                if type == 3 { note.techniques.insert(.deadNote) }
            }
            if major < 5, flags & 0x01 != 0 {
                try reader.skip(2) // time-independent duration
            }
            if flags & 0x10 != 0 {
                let dynamic = try reader.byte()
                if dynamic >= 1, dynamic <= 8 {
                    note.velocity = Dynamics.velocities[dynamic - 1]
                }
            }
            if hasType {
                let rawFret = try reader.signedByte()
                if rawFret < 0 {
                    // Dead/muted note encoded as fret -1 (some files
                    // omit the type-3 marker); draw x, not 0 or ?.
                    note.techniques.insert(.deadNote)
                }
                note.fret = max(0, rawFret)
            }
            if flags & 0x80 != 0 {
                // Left- then right-hand fingering, signed bytes:
                // -1 = not written, 0 = thumb, 1...4 = index...little.
                note.leftFinger = Note.validFinger(
                    try reader.signedByte())
                note.rightFinger = Note.validFinger(
                    try reader.signedByte())
            }
            if major >= 5, flags & 0x01 != 0 {
                try reader.skip(8) // time-independent duration data
            }
            if major >= 5 {
                _ = try reader.byte() // padding
            }
            if flags & 0x04 != 0 { note.techniques.insert(.ghostNote) }
            if flags & 0x40 != 0 {
                note.techniques.insert(.accentuated)
            }
            if flags & 0x02 != 0 {
                note.techniques.insert(.heavyAccent)
            }
            if flags & 0x08 != 0 {
                try parseNoteEffects(into: &note)
            }
            return hasType ? note : nil
        }

        private mutating func parseNoteEffects(into note: inout Note) throws {
            let effect1 = try reader.byte()
            let effect2 = major >= 4 ? try reader.byte() : 0
            if effect1 & 0x01 != 0 {
                note.techniques.insert(.bend)
                let curve = try readBend()
                note.bendSemitones = curve.peak
                note.bendOriginSemitones = curve.origin
                note.bendDestinationSemitones = curve.destination
            }
            if effect1 & 0x02 != 0 { note.techniques.insert(.hammerOn) }
            if major < 4, effect1 & 0x04 != 0 { note.techniques.insert(.slide) }
            if effect1 & 0x08 != 0 { note.techniques.insert(.letRing) }
            if effect1 & 0x10 != 0 {
                // Grace note: fret, dynamic, transition, duration,
                // plus position byte in GP5. Keep fret/dynamic;
                // the grace sounds just before this note.
                let graceFret = try reader.signedByte()
                let graceDynamic = try reader.byte()
                _ = try reader.byte() // transition
                _ = try reader.byte() // duration
                if major >= 5 { _ = try reader.byte() }
                if graceFret >= 0 {
                    note.graceFret = Int(graceFret)
                    if graceDynamic >= 1, graceDynamic <= 8 {
                        note.graceVelocity =
                            Dynamics.velocities[graceDynamic - 1]
                    }
                }
            }
            if effect2 & 0x02 != 0 { note.techniques.insert(.palmMute) }
            if effect2 & 0x04 != 0 {
                // Tremolo picking speed: 1 eighth, 2 sixteenth,
                // 3 thirty-second repeats.
                note.techniques.insert(.tremoloPicking)
                let speed = try reader.byte()
                note.tremoloPeriodQuarters = speed <= 1 ? 0.5
                    : speed == 2 ? 0.25 : 0.125
            }
            if effect2 & 0x08 != 0 {
                note.techniques.insert(.slide)
                // GP slide type: -2 out-down, -1 out-up,
                // 1 into-from-below, 2 into-from-above,
                // 3 shift, 4 legato.
                switch try reader.signedByte() {
                case -2: note.slideType = .outDown
                case -1: note.slideType = .outUp
                case 1: note.slideType = .intoFromBelow
                case 2: note.slideType = .intoFromAbove
                case 3: note.slideType = .shift
                case 4: note.slideType = .legato
                default: break
                }
            }
            if effect2 & 0x10 != 0 {
                note.techniques.insert(.harmonic)
                let harmonicType = try reader.byte()
                switch harmonicType {
                case 1: note.harmonicType = .natural
                case 2: note.harmonicType = .artificial
                case 3:
                    note.harmonicType = major >= 5 ? .tap : .pinch
                case 4: note.harmonicType = .pinch
                case 5: note.harmonicType = .semi
                case 6: note.harmonicType = .feedback
                default: note.harmonicType = .natural
                }
                if harmonicType == 2 { try reader.skip(3) }      // artificial
                // GP5 type 3 = tapped harmonic + fret byte; GP3/4
                // type 3 = pinch harmonic, no extra byte (reading
                // one desyncs the whole file — 5 library scores).
                else if harmonicType == 3, major >= 5 {
                    note.harmonicFret = Int(try reader.byte())
                }
            }
            if effect2 & 0x20 != 0 {
                // Trill: target fret + period (1 sixteenth,
                // 2 thirty-second, 3 sixty-fourth alternation).
                note.techniques.insert(.trill)
                note.trillFret = Int(try reader.signedByte())
                let period = try reader.byte()
                note.trillPeriodQuarters = period <= 1 ? 0.25
                    : period == 2 ? 0.125 : 0.0625
            }
            if effect2 & 0x40 != 0 { note.techniques.insert(.vibrato) }
            if effect2 & 0x01 != 0 { note.techniques.insert(.staccato) }
        }

        /// Bend curve in semitones: peak plus the first point
        /// (pre-bend origin) and last point (release
        /// destination). Value is percent of a whole tone:
        /// 100 = 2 semitones.
        private mutating func readBend() throws
            -> (peak: Double, origin: Double?, destination: Double?) {
            _ = try reader.byte() // bend type
            _ = try reader.int32() // preset height
            let pointCount = try reader.int32()
            var points: [(position: Int, value: Int)] = []
            for _ in 0..<max(0, min(pointCount, 100)) {
                let position = try reader.int32()
                let value = try reader.int32()
                points.append((position, value))
                _ = try reader.byte() // vibrato type
            }
            points.sort { $0.position < $1.position }
            let peak = points.map(\.value).max() ?? 0
            return (Double(peak) / 50.0,
                    points.first.map { Double($0.value) / 50.0 },
                    points.last.map { Double($0.value) / 50.0 })
        }

        private mutating func readChordDiagram(stringCount: Int) throws
            -> (name: String, frets: [Int], baseFret: Int)? {
            let format = try reader.byte()
            if format == 0 {
                let name = try reader.intByteSizeString()
                let baseFret = try reader.int32()
                var frets: [Int] = []
                if baseFret != 0 {
                    for _ in 0..<stringCount {
                        frets.append(try reader.int32())
                    }
                }
                if name.isEmpty { return nil }
                return (name, frets, baseFret)
            }
            // GP4-style diagram, field by field.
            _ = try reader.byte()          // sharp/flat
            try reader.skip(3)
            _ = try reader.byte()          // root
            if major < 4 { try reader.skip(3) }
            _ = try reader.byte()          // type
            if major < 4 { try reader.skip(3) }
            _ = try reader.byte()          // extension option
            if major < 4 { try reader.skip(3) }
            _ = try reader.int32()         // bass note
            _ = try reader.byte()          // +/- option
            try reader.skip(4)             // unknown
            let name = try reader.byteSizeString(fieldSize: 20)
            try reader.skip(2)
            _ = try reader.byte()          // fifth tonality
            if major < 4 { try reader.skip(3) }
            _ = try reader.byte()          // ninth tonality
            if major < 4 { try reader.skip(3) }
            _ = try reader.byte()          // eleventh tonality
            if major < 4 { try reader.skip(3) }
            let baseFret = try reader.int32()
            var frets: [Int] = []
            for _ in 0..<7 { frets.append(try reader.int32()) }
            _ = try reader.byte()          // barre count
            try reader.skip(5 + 5 + 5)     // barre positions/starts/ends
            try reader.skip(7)             // interval flags
            _ = try reader.byte()          // padding
            try reader.skip(7)             // fingering
            _ = try reader.byte()          // show fingering
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return nil }
            return (trimmed, Array(frets.prefix(stringCount)), baseFret)
        }

        /// GP3-5 beat effects. Byte 1: 0x01 vibrato, 0x02 wide
        /// vibrato, 0x04 natural harmonic, 0x08 artificial harmonic,
        /// 0x10 fade in, 0x20 slap/pop/tap (type byte), 0x40 stroke
        /// (two speed bytes). Byte 2 (GP4+): 0x01 rasgueado, 0x02
        /// pickstroke (direction byte), 0x04 tremolo bar (bend
        /// payload). Vibrato/harmonic/fade-in apply to every note
        /// of the beat and are returned for the caller to merge;
        /// the rest are consumed to stay in sync.
        private mutating func parseBeatEffects() throws
            -> (techniques: Technique, strumDirection: Int?) {
            let effect1 = try reader.byte()
            let effect2 = major >= 4 ? try reader.byte() : 0
            var techniques: Technique = []
            var strumDirection: Int?
            if effect1 & 0x03 != 0 { techniques.insert(.vibrato) }
            if effect1 & 0x0C != 0 { techniques.insert(.harmonic) }
            if effect1 & 0x10 != 0 { techniques.insert(.fadeIn) }
            if effect1 & 0x20 != 0 {
                // Slap/pop/tap type: 1 tap, 2 slap, 3 pop.
                switch try reader.byte() {
                case 1: techniques.insert(.tap)
                case 2: techniques.insert(.slap)
                case 3: techniques.insert(.pop)
                default: break
                }
                if major < 4 { _ = try reader.int32() }
            }
            if effect2 & 0x04 != 0 {
                _ = try readBend() // tremolo bar
            }
            if effect1 & 0x40 != 0 {
                // Stroke speeds: a nonzero up speed with no down
                // speed is an up-strum, and vice versa.
                let upSpeed = try reader.byte()
                let downSpeed = try reader.byte()
                if upSpeed > 0, downSpeed == 0 {
                    strumDirection = -1
                } else if downSpeed > 0 {
                    strumDirection = 1
                }
            }
            if effect2 & 0x02 != 0 {
                // Pickstroke direction: 1 up, 2 down.
                let direction = try reader.byte()
                if direction == 1 { strumDirection = -1 }
                else if direction == 2 { strumDirection = 1 }
            }
            return (techniques, strumDirection)
        }

        private mutating func readMixTableChange() throws {
            // Instrument: -1 = unchanged, otherwise the new GM
            // program from this beat on (applied after the beat loop,
            // where the first-beat change becomes the start program).
            let instrument = try reader.signedByte()
            if instrument >= 0 {
                pendingInstrumentChanges.append(
                    (track: currentTrackIndex,
                     measure: currentMeasureIndex,
                     offset: currentBeatOffset,
                     program: min(127, instrument)))
            }
            if major >= 5 { try reader.skip(16) } // RSE data
            var changed: [Bool] = []
            for _ in 0..<6 {
                changed.append(try reader.signedByte() != -1)
            }
            if major >= 5 { _ = try reader.intByteSizeString() } // tempo text
            let tempoValue = try reader.int32()
            let tempoChanged = tempoValue != -1
            // Keep every change at its beat position: rubato parts
            // (Shine On) write several per measure, down to ~12 BPM.
            // The old per-measure first-only capture lost the inner
            // changes and kept a stale tempo for the rest of the song.
            if tempoChanged, tempoValue >= 5, tempoValue < 400 {
                pendingTempoChanges.append(
                    (measure: currentMeasureIndex,
                     offset: currentBeatOffset,
                     bpm: Double(tempoValue)))
            }
            for flag in changed where flag {
                _ = try reader.byte() // transition bars
            }
            if tempoChanged {
                _ = try reader.byte()
                if is51 { _ = try reader.byte() }
            }
            if major >= 4 { _ = try reader.byte() } // applied tracks mask
            if major >= 5 { _ = try reader.byte() } // padding
            if is51 {
                _ = try reader.intByteSizeString()
                _ = try reader.intByteSizeString()
            }
        }
    }
}
