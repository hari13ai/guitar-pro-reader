import Foundation

// MARK: - Minimal ZIP reader/writer + raw DEFLATE (RFC 1951) decoder
//
// Guitar Pro 7/8 `.gp` files are ZIP archives containing `Content/score.gpif`.
// To avoid third-party dependencies we implement just enough ZIP here:
// reading stored/deflated entries via the central directory, and writing
// DEFLATE-compressed entries (fixed-Huffman LZ77, below).

public enum ZipArchive: Sendable {
    public struct Entry {
        public let name: String
        public let data: Data
    }

    /// Hard caps for untrusted archives (score files are untrusted
    /// input): a ZIP bomb must fail fast instead of freezing/OOMing
    /// the app. 256 MiB matches the GPX container cap.
    public static let maxTotalUncompressedBytes = 256 * 1024 * 1024
    public static let maxEntryCount = 4096

    /// Reads a `.gp` ZIP archive. Only `score.gpif` is decompressed
    /// (the one entry the score parser consumes); other entries
    /// (audio attachments, thumbnails, ...) are header-validated
    /// but never inflated, so a huge or hostile sibling entry
    /// cannot exhaust memory. Archives without a score.gpif have
    /// every entry decompressed under the same total cap (generic
    /// round-trip use). Decompressed entries are CRC32-verified
    /// and their actual size must match the central directory.
    public static func entries(in data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else {
            throw ScoreError.corrupted("zip-too-short")
        }

        // Find End Of Central Directory record (scan backwards,
        // allowing a comment whose length must match exactly).
        var eocd = -1
        let scanStart = max(0, bytes.count - 22 - 65536)
        var i = bytes.count - 22
        while i >= scanStart {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B,
               bytes[i + 2] == 0x05, bytes[i + 3] == 0x06,
               i + 22 + (Int(bytes[i + 20])
                   | (Int(bytes[i + 21]) << 8)) == bytes.count {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0 else {
            throw ScoreError.corrupted("zip-no-directory")
        }

        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16)
                | (Int(bytes[offset + 3]) << 24)
        }

        // Multi-disk archives are not valid .gp files.
        guard u16(eocd + 4) == 0, u16(eocd + 6) == 0 else {
            throw ScoreError.unsupported("zip-multidisk")
        }
        let count = u16(eocd + 10)
        guard count <= maxEntryCount else {
            throw ScoreError.corrupted("zip-too-many-entries \(count)")
        }
        let centralSize = u32(eocd + 12)
        var cursor = u32(eocd + 16)
        guard cursor <= eocd, centralSize <= eocd - cursor else {
            throw ScoreError.corrupted("zip-directory-range")
        }

        // First pass: parse central-directory headers only, so we
        // know whether a score.gpif exists before inflating any.
        struct Header {
            var name: String
            var method: Int
            var crc: UInt32
            var compressedSize: Int
            var uncompressedSize: Int
            var localOffset: Int
        }
        var headers: [Header] = []
        headers.reserveCapacity(count)
        for _ in 0..<count {
            guard cursor + 46 <= eocd,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01,
                  bytes[cursor + 3] == 0x02 else {
                throw ScoreError.corrupted("zip-entry")
            }
            let nameLength = u16(cursor + 28)
            let extraLength = u16(cursor + 30)
            let commentLength = u16(cursor + 32)
            let nameStart = cursor + 46
            guard nameLength <= 4096,
                  nameStart + nameLength + extraLength
                      + commentLength <= eocd else {
                throw ScoreError.corrupted("zip-name")
            }
            let name = String(
                bytes: bytes[nameStart..<(nameStart + nameLength)],
                encoding: .utf8) ?? ""
            // 0xFFFFFFFF sizes/offsets mean ZIP64, which .gp files
            // never use; refuse rather than misread them.
            let compressedSize = u32(cursor + 20)
            let uncompressedSize = u32(cursor + 24)
            let localOffset = u32(cursor + 42)
            guard compressedSize != 0xFFFF_FFFF,
                  uncompressedSize != 0xFFFF_FFFF,
                  localOffset != 0xFFFF_FFFF else {
                throw ScoreError.unsupported("zip64 \(name)")
            }
            headers.append(Header(
                name: name, method: u16(cursor + 10),
                crc: UInt32(u32(cursor + 16)),
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localOffset: localOffset))
            cursor = nameStart + nameLength + extraLength
                + commentLength
        }

        let hasScore = headers.contains {
            $0.name == "Content/score.gpif"
                || $0.name.hasSuffix("score.gpif")
        }
        var result: [Entry] = []
        var totalUncompressed = 0
        for header in headers {
            let isScore = header.name == "Content/score.gpif"
                || header.name.hasSuffix("score.gpif")
            if hasScore, !isScore { continue }
            // Declared size is checked before inflating; the
            // inflater enforces the same cap while decoding, so a
            // lying header cannot bypass it either.
            guard header.uncompressedSize
                    <= maxTotalUncompressedBytes - totalUncompressed
            else {
                throw ScoreError.corrupted(
                    "zip-too-large \(header.name)")
            }
            let localOffset = header.localOffset
            guard localOffset + 30 <= bytes.count,
                  bytes[localOffset] == 0x50,
                  bytes[localOffset + 1] == 0x4B,
                  bytes[localOffset + 2] == 0x03,
                  bytes[localOffset + 3] == 0x04 else {
                throw ScoreError.corrupted(
                    "zip-local \(header.name)")
            }
            let localNameLength = u16(localOffset + 26)
            let localExtraLength = u16(localOffset + 28)
            let payloadStart = localOffset + 30 + localNameLength
                + localExtraLength
            guard payloadStart <= bytes.count,
                  header.compressedSize
                      <= bytes.count - payloadStart else {
                throw ScoreError.corrupted(
                    "zip-data \(header.name)")
            }
            let payload = Array(bytes[payloadStart
                ..<(payloadStart + header.compressedSize)])
            let remainingCap = maxTotalUncompressedBytes
                - totalUncompressed
            let content: [UInt8]
            switch header.method {
            case 0:
                guard payload.count <= remainingCap else {
                    throw ScoreError.corrupted(
                        "zip-too-large \(header.name)")
                }
                content = payload
            case 8:
                content = try Inflate.decompress(
                    payload, maxOutputBytes: remainingCap)
            default:
                throw ScoreError.unsupported(
                    "zip-method \(header.method) \(header.name)")
            }
            guard content.count == header.uncompressedSize else {
                throw ScoreError.corrupted(
                    "zip-size-mismatch \(header.name)")
            }
            guard CRC32.checksum(content) == header.crc else {
                throw ScoreError.corrupted(
                    "zip-crc \(header.name)")
            }
            totalUncompressed += content.count
            result.append(Entry(name: header.name,
                                data: Data(content)))
        }
        return result
    }

    /// Writes a ZIP archive, DEFLATE-compressing entries when that is
    /// smaller than storing them (saved .gp files were 0.9-1.5 MB
    /// uncompressed before; audit B8).
    public static func archive(entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()

        func appendU16(_ value: Int, to data: inout Data) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
        }
        func appendU32(_ value: Int, to data: inout Data) {
            for shift in [0, 8, 16, 24] {
                data.append(UInt8((value >> shift) & 0xFF))
            }
        }

        for entry in entries {
            let nameBytes = [UInt8](entry.name.utf8)
            let raw = [UInt8](entry.data)
            let crc = CRC32.checksum(raw)
            let compressed = Deflate.compress(raw)
            let useDeflate = compressed.count < raw.count
            let payload = useDeflate ? compressed : raw
            let method = useDeflate ? 8 : 0
            let localOffset = out.count

            appendU32(0x04034B50, to: &out)
            appendU16(20, to: &out)          // version needed
            appendU16(0x0800, to: &out)      // UTF-8 filename flag
            appendU16(method, to: &out)
            appendU16(0, to: &out)           // mod time
            appendU16(0x21, to: &out)        // mod date (1980-01-01)
            appendU32(Int(crc), to: &out)
            appendU32(payload.count, to: &out)
            appendU32(entry.data.count, to: &out)
            appendU16(nameBytes.count, to: &out)
            appendU16(0, to: &out)
            out.append(contentsOf: nameBytes)
            out.append(contentsOf: payload)

            appendU32(0x02014B50, to: &central)
            appendU16(20, to: &central)
            appendU16(20, to: &central)
            appendU16(0x0800, to: &central)
            appendU16(method, to: &central)
            appendU16(0, to: &central)
            appendU16(0x21, to: &central)
            appendU32(Int(crc), to: &central)
            appendU32(payload.count, to: &central)
            appendU32(entry.data.count, to: &central)
            appendU16(nameBytes.count, to: &central)
            appendU16(0, to: &central)       // extra
            appendU16(0, to: &central)       // comment
            appendU16(0, to: &central)       // disk
            appendU16(0, to: &central)       // internal attrs
            appendU32(0, to: &central)       // external attrs
            appendU32(localOffset, to: &central)
            central.append(contentsOf: nameBytes)
        }

        let centralOffset = out.count
        out.append(central)
        appendU32(0x06054B50, to: &out)
        appendU16(0, to: &out)
        appendU16(0, to: &out)
        appendU16(entries.count, to: &out)
        appendU16(entries.count, to: &out)
        appendU32(central.count, to: &out)
        appendU32(centralOffset, to: &out)
        appendU16(0, to: &out)
        return out
    }
}

public enum CRC32: Sendable {
    private static let table: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB88320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }

    public static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - DEFLATE decoder

enum Inflate {
    private struct BitReader {
        let bytes: [UInt8]
        var position = 0      // byte index
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        mutating func bits(_ count: Int) throws -> Int {
            while bitCount < count {
                guard position < bytes.count else {
                    throw ScoreError.corrupted("deflate-eof")
                }
                bitBuffer |= UInt32(bytes[position]) << bitCount
                position += 1
                bitCount += 8
            }
            let value = Int(bitBuffer & UInt32((1 << count) - 1))
            bitBuffer >>= count
            bitCount -= count
            return value
        }

        mutating func alignToByte() {
            let drop = bitCount % 8
            bitBuffer >>= drop
            bitCount -= drop
        }
    }

    private struct Huffman {
        /// counts[len] = number of codes with that length (len 1...15).
        let counts: [Int]
        /// Symbols sorted by (length, symbol).
        let symbols: [Int]

        init(lengths: [Int]) throws {
            // Reject oversubscribed code-length sets: without this
            // the symbol table build below writes out of bounds on
            // a crafted stream.
            var kraft = 0
            for length in lengths where length > 0 {
                guard length <= 15 else {
                    throw ScoreError.corrupted("deflate-codelen")
                }
                kraft += 1 << (15 - length)
            }
            guard kraft <= (1 << 15) else {
                throw ScoreError.corrupted("deflate-oversubscribed")
            }
            var counts = [Int](repeating: 0, count: 16)
            for length in lengths where length > 0 {
                counts[length] += 1
            }
            var offsets = [Int](repeating: 0, count: 16)
            for length in 1..<15 {
                offsets[length + 1] = offsets[length] + counts[length]
            }
            var symbols = [Int](repeating: 0, count: lengths.count)
            var next = offsets
            for (symbol, length) in lengths.enumerated() where length > 0 {
                symbols[next[length]] = symbol
                next[length] += 1
            }
            self.counts = counts
            self.symbols = symbols
        }

        func decode(reader: inout BitReader) throws -> Int {
            var code = 0
            var first = 0
            var index = 0
            for length in 1...15 {
                code |= try reader.bits(1)
                let count = counts[length]
                if code - first < count {
                    let symbolIndex = index + (code - first)
                    guard symbols.indices.contains(symbolIndex) else {
                        throw ScoreError.corrupted("deflate-huffman")
                    }
                    return symbols[symbolIndex]
                }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            throw ScoreError.corrupted("deflate-huffman")
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
                                     35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
                                      3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
                                       257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
                                       8193, 12289, 16385, 24577]
    private static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
                                        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    /// Decompresses with a hard output cap: exceeding
    /// `maxOutputBytes` throws instead of allocating (ZIP bomb).
    static func decompress(_ bytes: [UInt8],
                           maxOutputBytes: Int) throws -> [UInt8] {
        var reader = BitReader(bytes: bytes)
        var output: [UInt8] = []
        output.reserveCapacity(min(maxOutputBytes,
                                   max(1024, bytes.count * 3)))
        func checkCap(_ additional: Int) throws {
            guard additional <= maxOutputBytes - output.count else {
                throw ScoreError.corrupted("deflate-too-large")
            }
        }

        var isFinal = false
        while !isFinal {
            isFinal = try reader.bits(1) == 1
            let blockType = try reader.bits(2)
            switch blockType {
            case 0:
                reader.alignToByte()
                let length = try reader.bits(16)
                let complement = try reader.bits(16)
                guard complement == (length ^ 0xFFFF) else {
                    throw ScoreError.corrupted("deflate-stored-nlen")
                }
                try checkCap(length)
                for _ in 0..<length {
                    output.append(UInt8(try reader.bits(8)))
                }
            case 1, 2:
                let literal: Huffman
                let distance: Huffman
                if blockType == 1 {
                    var literalLengths = [Int](repeating: 8, count: 288)
                    for i in 144...255 { literalLengths[i] = 9 }
                    for i in 256...279 { literalLengths[i] = 7 }
                    literal = try Huffman(lengths: literalLengths)
                    distance = try Huffman(lengths: [Int](repeating: 5, count: 30))
                } else {
                    let literalCount = try reader.bits(5) + 257
                    let distanceCount = try reader.bits(5) + 1
                    let codeLengthCount = try reader.bits(4) + 4
                    let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                    var codeLengths = [Int](repeating: 0, count: 19)
                    for i in 0..<codeLengthCount {
                        codeLengths[order[i]] = try reader.bits(3)
                    }
                    let codeHuffman = try Huffman(lengths: codeLengths)
                    var lengths: [Int] = []
                    lengths.reserveCapacity(literalCount + distanceCount)
                    while lengths.count < literalCount + distanceCount {
                        let symbol = try codeHuffman.decode(reader: &reader)
                        switch symbol {
                        case 0...15:
                            lengths.append(symbol)
                        case 16:
                            guard let previous = lengths.last else {
                                throw ScoreError.corrupted("deflate-repeat")
                            }
                            let repeatCount = try reader.bits(2) + 3
                            guard lengths.count + repeatCount
                                    <= literalCount + distanceCount
                            else {
                                throw ScoreError.corrupted(
                                    "deflate-codelen-count")
                            }
                            lengths.append(contentsOf: repeatElement(previous, count: repeatCount))
                        case 17:
                            let repeatCount = try reader.bits(3) + 3
                            guard lengths.count + repeatCount
                                    <= literalCount + distanceCount
                            else {
                                throw ScoreError.corrupted(
                                    "deflate-codelen-count")
                            }
                            lengths.append(contentsOf: repeatElement(0, count: repeatCount))
                        case 18:
                            let repeatCount = try reader.bits(7) + 11
                            guard lengths.count + repeatCount
                                    <= literalCount + distanceCount
                            else {
                                throw ScoreError.corrupted(
                                    "deflate-codelen-count")
                            }
                            lengths.append(contentsOf: repeatElement(0, count: repeatCount))
                        default:
                            throw ScoreError.corrupted("deflate-codelen")
                        }
                    }
                    guard lengths.count == literalCount + distanceCount else {
                        throw ScoreError.corrupted("deflate-codelen-count")
                    }
                    literal = try Huffman(lengths: Array(lengths[..<literalCount]))
                    distance = try Huffman(lengths: Array(lengths[literalCount...]))
                }

                while true {
                    let symbol = try literal.decode(reader: &reader)
                    if symbol < 256 {
                        try checkCap(1)
                        output.append(UInt8(symbol))
                    } else if symbol == 256 {
                        break
                    } else {
                        let lengthIndex = symbol - 257
                        guard lengthIndex < lengthBase.count else {
                            throw ScoreError.corrupted("deflate-length")
                        }
                        var length = lengthBase[lengthIndex]
                        if lengthExtra[lengthIndex] > 0 {
                            length += try reader.bits(lengthExtra[lengthIndex])
                        }
                        let distanceSymbol = try distance.decode(reader: &reader)
                        guard distanceSymbol < distanceBase.count else {
                            throw ScoreError.corrupted("deflate-distance")
                        }
                        var dist = distanceBase[distanceSymbol]
                        if distanceExtra[distanceSymbol] > 0 {
                            dist += try reader.bits(distanceExtra[distanceSymbol])
                        }
                        guard dist <= output.count else {
                            throw ScoreError.corrupted("deflate-backref")
                        }
                        try checkCap(length)
                        var source = output.count - dist
                        for _ in 0..<length {
                            output.append(output[source])
                            source += 1
                        }
                    }
                }
            default:
                throw ScoreError.corrupted("deflate-block")
            }
        }
        return output
    }
}

// MARK: - DEFLATE compressor (fixed Huffman + greedy LZ77)
//
// Mirrors a Python prototype verified against zlib raw-deflate
// round-trips (empty / text / XML / random inputs).

enum Deflate {
    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15,
        17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163,
        195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1,
        2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33,
        49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
        4097, 6145, 8193, 12289, 16385, 24577]
    private static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4,
        5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    private struct BitWriter {
        var out: [UInt8] = []
        var buffer: UInt32 = 0
        var count = 0

        mutating func bits(_ value: Int, _ bitCount: Int) {
            buffer |= UInt32(value) << UInt32(count)
            count += bitCount
            while count >= 8 {
                out.append(UInt8(buffer & 0xFF))
                buffer >>= 8
                count -= 8
            }
        }

        /// Huffman codes are emitted most-significant bit first.
        mutating func code(_ code: Int, _ length: Int) {
            var reversed = 0
            for i in 0..<length {
                reversed = (reversed << 1) | ((code >> i) & 1)
            }
            bits(reversed, length)
        }

        mutating func finish() -> [UInt8] {
            if count > 0 {
                out.append(UInt8(buffer & 0xFF))
                buffer = 0
                count = 0
            }
            return out
        }
    }

    private static func literalCode(_ symbol: Int) -> (code: Int, length: Int) {
        if symbol < 144 { return (0x30 + symbol, 8) }
        if symbol < 256 { return (0x190 + symbol - 144, 9) }
        if symbol < 280 { return (symbol - 256, 7) }
        return (0xC0 + symbol - 280, 8)
    }

    static func compress(_ data: [UInt8]) -> [UInt8] {
        var writer = BitWriter()
        writer.bits(1, 1) // final block
        writer.bits(1, 2) // fixed Huffman
        let count = data.count
        var table: [Int: [Int]] = [:]
        func key(at index: Int) -> Int {
            (Int(data[index]) << 16) | (Int(data[index + 1]) << 8)
                | Int(data[index + 2])
        }
        var index = 0
        while index < count {
            var bestLength = 0
            var bestDistance = 0
            if index + 2 < count, let candidates = table[key(at: index)] {
                for candidate in candidates.suffix(32).reversed() {
                    let distance = index - candidate
                    if distance > 32768 || distance <= 0 { continue }
                    var length = 0
                    while index + length < count, length < 258,
                          data[candidate + length] == data[index + length] {
                        length += 1
                    }
                    if length > bestLength {
                        bestLength = length
                        bestDistance = distance
                    }
                    if length >= 258 { break }
                }
            }
            if bestLength >= 3 {
                var lengthIndex = 0
                for i in lengthBase.indices where lengthBase[i] <= bestLength {
                    lengthIndex = i
                }
                let literal = literalCode(257 + lengthIndex)
                writer.code(literal.code, literal.length)
                if lengthExtra[lengthIndex] > 0 {
                    writer.bits(bestLength - lengthBase[lengthIndex],
                                lengthExtra[lengthIndex])
                }
                var distanceIndex = 0
                for i in distanceBase.indices
                where distanceBase[i] <= bestDistance {
                    distanceIndex = i
                }
                writer.code(distanceIndex, 5)
                if distanceExtra[distanceIndex] > 0 {
                    writer.bits(bestDistance - distanceBase[distanceIndex],
                                distanceExtra[distanceIndex])
                }
                let insertEnd = min(index + bestLength, count - 2)
                if insertEnd > index {
                    for position in index..<insertEnd {
                        table[key(at: position), default: []].append(position)
                    }
                }
                index += bestLength
            } else {
                let literal = literalCode(Int(data[index]))
                writer.code(literal.code, literal.length)
                if index + 2 < count {
                    table[key(at: index), default: []].append(index)
                }
                index += 1
            }
        }
        let end = literalCode(256)
        writer.code(end.code, end.length)
        return writer.finish()
    }
}
