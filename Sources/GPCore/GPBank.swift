import Foundation

// MARK: - Guitar Pro soundbank (.gp7bank) local loading
//
// A .gp7bank file is an AMARCHIVE container: 9-byte magic, then
// version/count/tocBytes/headerSize as little-endian UInt32, then a TOC
// of (offset UInt64, size UInt32, NUL-terminated name) entries. One entry
// is Samples.xml describing every sample (midi/string/dynamic/classes)
// and its waves (pickup/file/gain/repitch); wave files are Ogg Vorbis.
// Instrument "sets" are small JSON files next to the banks:
// {"id","name","instrumentSet","soundbanks":[{"soundbank": bankId}]}.
//
// Only the header, TOC and Samples.xml are read up front; wave data is
// read on demand by offset, so multi-GB libraries load instantly and
// stay where the user keeps them (nothing is copied or uploaded).

public struct GPBankWave: Equatable, Sendable {
    public var pickup: String
    public var file: String
    public var gainDb: Double
    public var repitch: Double
}

public struct GPBankSample: Equatable, Sendable {
    public var midi: Int
    public var string: Int
    public var dynamic: String
    public var option: String
    public var classes: [String]
    public var waves: [GPBankWave]
}

public struct GPBankEntry: Equatable, Sendable {
    public var offset: UInt64
    public var size: UInt32
}

public struct GPBank: Equatable, Sendable {
    public var id: String
    public var name: String
    public var type: String
    /// Tuning low-to-high as stored in Samples.xml.
    public var tuning: [Int]
    public var samples: [GPBankSample]
    public var entries: [String: GPBankEntry]
    /// Local file the wave data is read from (security-scoped by caller).
    public var fileURL: URL

    public static func == (lhs: GPBank, rhs: GPBank) -> Bool {
        lhs.id == rhs.id && lhs.fileURL == rhs.fileURL
    }
}

public struct GPInstrumentSet: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var instrumentSet: String
    public var bankId: String
}

public enum GPBankLoader: Sendable {
    /// Caps for untrusted bank files. A single Ogg wave is a few
    /// hundred KB; 64 MiB is generous and keeps every downstream
    /// Int32 conversion (stb_vorbis length) far from trapping.
    public static let maxWaveBytes = 64 * 1024 * 1024
    public static let maxSamplesXmlBytes = 32 * 1024 * 1024
    public static let maxTocBytes = 32 * 1024 * 1024
    public static let maxEntryCount = 200_000
    public static let maxSampleCount = 100_000
    public static let maxSetJsonBytes = 1024 * 1024

    /// Parses the AMARCHIVE header + TOC + Samples.xml of one bank file.
    public static func loadBank(url: URL) throws -> GPBank {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        func read(at offset: UInt64, count: Int) throws -> Data {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count),
                  data.count == count else {
                throw ScoreError.corrupted("gpbank-truncated")
            }
            return data
        }

        let header = try read(at: 0, count: 25)
        let magic = String(bytes: header.prefix(9), encoding: .utf8) ?? ""
        guard magic == "AMARCHIVE" else {
            throw ScoreError.corrupted("gpbank-not-amarchive")
        }
        func u32(_ data: Data, _ offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }
        let count = Int(u32(header, 13))
        let tocBytes = Int(u32(header, 17))
        let headerSize = Int(u32(header, 21))
        guard count > 0, count <= maxEntryCount, tocBytes > 0,
              tocBytes <= maxTocBytes,
              headerSize >= 25, headerSize < 1_000_000 else {
            throw ScoreError.corrupted("gpbank-header")
        }
        // Every TOC entry must point inside the actual file.
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0,
              UInt64(headerSize) + UInt64(tocBytes) <= fileSize else {
            throw ScoreError.corrupted("gpbank-truncated")
        }
        let toc = try read(at: UInt64(headerSize), count: tocBytes)
        var entries: [String: GPBankEntry] = [:]
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 12 <= toc.count else { break }
            var offset: UInt64 = 0
            for i in 0..<8 {
                offset |= UInt64(toc[cursor + i]) << UInt64(i * 8)
            }
            let size = u32(toc, cursor + 8)
            cursor += 12
            var end = cursor
            while end < toc.count, toc[end] != 0 { end += 1 }
            guard end - cursor <= 4096 else {
                throw ScoreError.corrupted("gpbank-entry-name")
            }
            let name = String(bytes: toc[cursor..<end],
                              encoding: .utf8) ?? ""
            cursor = end + 1
            guard offset <= fileSize,
                  UInt64(size) <= fileSize - offset else {
                throw ScoreError.corrupted(
                    "gpbank-entry-range \(name)")
            }
            if !name.isEmpty, entries[name] == nil {
                entries[name] = GPBankEntry(offset: offset, size: size)
            }
        }
        guard let xmlEntry = entries["Samples.xml"] else {
            throw ScoreError.corrupted("gpbank-no-samples-xml")
        }
        guard xmlEntry.size <= UInt32(maxSamplesXmlBytes) else {
            throw ScoreError.corrupted("gpbank-samples-xml-too-large")
        }
        let xmlData = try read(at: xmlEntry.offset,
                               count: Int(xmlEntry.size))
        return try parseSamplesXml(xmlData, entries: entries, fileURL: url)
    }

    static func parseSamplesXml(_ data: Data,
                                entries: [String: GPBankEntry],
                                fileURL: URL) throws -> GPBank {
        guard data.count <= maxSamplesXmlBytes else {
            throw ScoreError.corrupted("gpbank-samples-xml-too-large")
        }
        let root = try XMLTree.parse(data)
        var samples: [GPBankSample] = []
        func walk(_ node: XMLNode, classes: [String]) {
            for child in node.children {
                switch child.name {
                case "Node":
                    walk(child, classes: classes
                        + [child.attributes["class"] ?? ""])
                case "Samples":
                    for sampleNode in child.children
                    where sampleNode.name == "Sample" {
                        guard samples.count < maxSampleCount else {
                            return
                        }
                        let waves = sampleNode.children
                            .filter { $0.name == "Wave" }
                            .prefix(64)
                            .map { wave in
                                GPBankWave(
                                    pickup: wave.attributes["pickup"] ?? "",
                                    file: wave.attributes["file"] ?? "",
                                    gainDb: min(48, max(-96,
                                        ScoreLimits.finite(
                                            Double(wave.attributes["gain"] ?? "") ?? 0))),
                                    repitch: min(24, max(-24,
                                        ScoreLimits.finite(
                                            Double(wave.attributes["repitch"] ?? "") ?? 0))))
                            }
                        samples.append(GPBankSample(
                            midi: min(127, max(0,
                                Int(sampleNode.attributes["midi"] ?? "") ?? 0)),
                            string: min(ScoreLimits.maxStrings, max(0,
                                Int(sampleNode.attributes["string"] ?? "") ?? 0)),
                            dynamic: sampleNode.attributes["dynamic"] ?? "",
                            option: sampleNode.attributes["option"] ?? "",
                            classes: classes.filter { !$0.isEmpty },
                            waves: waves))
                    }
                default:
                    walk(child, classes: classes)
                }
            }
        }
        walk(root, classes: [])
        let fallbackId = fileURL.deletingPathExtension().lastPathComponent
        return GPBank(
            id: root.attributes["id"] ?? fallbackId,
            name: root.attributes["name"] ?? fallbackId,
            type: root.attributes["type"] ?? "",
            tuning: (root.attributes["tuning"] ?? "")
                .split(whereSeparator: { $0 == " " || $0 == "\n" })
                .prefix(ScoreLimits.maxStrings)
                .compactMap { Int($0) }
                .map { min(127, max(0, $0)) },
            samples: samples,
            entries: entries,
            fileURL: fileURL)
    }

    /// Reads one wave file's raw bytes (Ogg Vorbis) from the bank.
    public static func waveData(bank: GPBank,
                                fileName: String) -> Data? {
        guard let entry = bank.entries[fileName],
              entry.size > 0,
              entry.size <= UInt32(maxWaveBytes) else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: bank.fileURL)
        else { return nil }
        defer { try? handle.close() }
        do {
            // Re-validate against the file as it exists now (it
            // may have been replaced since the TOC was parsed).
            let fileSize = try handle.seekToEnd()
            guard entry.offset <= fileSize,
                  UInt64(entry.size) <= fileSize - entry.offset
            else { return nil }
            try handle.seek(toOffset: entry.offset)
            guard let data = try handle.read(
                upToCount: Int(entry.size)),
                  data.count == Int(entry.size) else { return nil }
            return data
        } catch {
            return nil
        }
    }

    /// Parses one instrument-set JSON file.
    public static func loadSet(url: URL) -> GPInstrumentSet? {
        let fileSize = (try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? Int.max
        guard fileSize <= maxSetJsonBytes,
              let data = try? Data(contentsOf: url),
              data.count <= maxSetJsonBytes,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let id = dict["id"] as? String else { return nil }
        var bankId = id
        if let soundbanks = dict["soundbanks"] as? [[String: Any]],
           let first = soundbanks.first,
           let value = first["soundbank"] as? String {
            bankId = value
        }
        return GPInstrumentSet(
            id: id,
            name: dict["name"] as? String ?? id,
            instrumentSet: dict["instrumentSet"] as? String ?? "",
            bankId: bankId)
    }

    /// Picks the best sample for a note: articulation class (pick/finger/
    /// harmonic), sustain, nearest pitch, matching string, dynamic layer
    /// by velocity, then the requested pickup wave.
    public static func pickSample(bank: GPBank, pitch: Int, note: Note,
                                  tone: ToneSettings)
        -> (sample: GPBankSample, wave: GPBankWave)? {
        var pool = bank.samples
        guard !pool.isEmpty else { return nil }
        let wantClass = note.techniques.contains(.harmonic) ? "harmonic"
            : (tone.kind == .acoustic || tone.kind == .nylon) ? "finger" : "pick"
        let byClass = pool.filter { $0.classes.contains(wantClass) }
        if !byClass.isEmpty { pool = byClass }
        let sustain = pool.filter { $0.classes.contains("sustain") }
        if !sustain.isEmpty { pool = sustain }

        let velocity = note.velocity
        let dynamic = velocity < 62 ? "mf"
            : velocity < 88 ? "f" : velocity < 112 ? "ff" : "fff"
        let stringCount = bank.tuning.isEmpty ? 6 : bank.tuning.count
        let bankString = note.string >= 1 && note.string <= stringCount
            ? stringCount - note.string + 1 : 0

        var best: GPBankSample?
        var bestScore = Double.greatestFiniteMagnitude
        for sample in pool {
            var score = Double(abs(sample.midi - pitch)) * 10
            if bankString > 0, sample.string == bankString {
                score -= 6
            } else if sample.string > 0 {
                score += Double(abs(sample.string - bankString)) * 1.5
            }
            if sample.dynamic == dynamic {
                score -= 4
            } else if !sample.dynamic.isEmpty {
                score += 2
            }
            if score < bestScore {
                bestScore = score
                best = sample
            }
        }
        guard let sample = best, !sample.waves.isEmpty else { return nil }
        let wave = sample.waves.first { $0.pickup == tone.pickup.rawValue }
            ?? sample.waves[0]
        return (sample, wave)
    }

    /// Default instrument set for a track kind. Set ids are the real
    /// ids from the standard soundbank's set JSON files; the previous
    /// table named sets that do not exist ("German-Piano",
    /// "Jazz-Guitar") and defaulted every other kind to a Strat, so
    /// organ/strings tracks played as electric guitar from the bank.
    public static func preferredSetIds(kind: ToneKind) -> [String] {
        switch kind {
        case .acoustic: return ["Jumbo-Steel", "12-Steel"]
        case .nylon: return ["Concerto-Nylon", "Modern-Nylon"]
        case .bass: return ["Modern-Bass", "Jazz-Bass"]
        case .piano: return ["German-APiano", "Upright-APiano"]
        case .epiano: return ["MarkI-EPiano", "200A-EPiano"]
        case .jazz: return ["ES-Guitar", "Strat-Guitar"]
        case .clean: return ["Strat-Guitar", "Tele-Guitar"]
        case .crunch: return ["Custom-Guitar", "Strat-Guitar"]
        case .lead: return ["Metal-Guitar", "Custom-Guitar"]
        case .mute: return ["Tele-Guitar", "Strat-Guitar"]
        case .organ: return ["Rock-Organ", "Full-Organ", "Jazz-Organ"]
        case .strings: return ["Mellotron-Strings", "Violin1-Ensemble"]
        case .choir: return ["MetaChoir-Pad", "Mellotron-Choir"]
        case .voice: return ["Vocal-Pad"]
        case .flute: return ["Flute-Solo", "Mellotron-Flute"]
        case .brass: return ["Trumpet-Solo", "FrenchHorn-Solo"]
        case .sax: return ["Tenor-Sax", "Alto-Sax"]
        case .vibraphone: return ["Vibraphone-Tuned", "Celesta-Tuned"]
        case .pad: return ["OBStrings-Pad", "SolinaString-Pad"]
        case .synthLead: return ["Classic-Lead", "Fat-Lead"]
        case .drums: return []
        }
    }

    public static func instrumentSetName(kind: ToneKind) -> String {
        switch kind {
        case .bass: return "electricBass"
        case .nylon: return "nylonGuitar"
        case .acoustic: return "steelGuitar"
        case .piano: return "acousticPiano"
        case .epiano: return "electricPiano"
        case .organ: return "electricOrgan"
        case .strings: return "mellotronStrings"
        case .choir: return "choir"
        case .voice: return "voice"
        case .flute: return "flute"
        case .brass: return "trumpet"
        case .sax: return "saxophone"
        case .vibraphone: return "vibraphone"
        case .pad: return "padSynthesizer"
        case .synthLead: return "leadSynthesizer"
        case .drums: return "drumKit"
        case .clean, .jazz, .crunch, .lead, .mute:
            return "electricGuitar"
        }
    }
}
