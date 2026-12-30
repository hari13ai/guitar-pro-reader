import Foundation

// MARK: - Guitar Pro 6 `.gpx` container (BCFZ / BCFS)
//
// Despite the task description people often assume, a real `.gpx` file is
// NOT a ZIP. It is a sector-based file system ("BCFS", 4 KiB sectors),
// usually wrapped in a bit-level LZ77-style compression ("BCFZ").
// Inside it sits `score.gpif`, the same GPIF XML used by GP7/8.
// We also accept a plain ZIP containing score.gpif, since some tools
// produce that when re-saving.

public enum GpxContainer {
    private static let sectorSize = 0x1000
    private static let maxDecompressedSize = 256 * 1024 * 1024

    public static func isGpx(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let header = String(bytes: data.prefix(4), encoding: .ascii)
        return header == "BCFZ" || header == "BCFS"
    }

    /// Returns the bytes of `score.gpif` inside the container.
    public static func extractScoreGpif(from data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { throw ScoreError.corrupted("gpx-too-short") }
        let header = String(bytes: bytes[0..<4], encoding: .ascii) ?? ""
        let fileSystem: [UInt8]
        switch header {
        case "BCFZ":
            fileSystem = try decompress(bytes)
        case "BCFS":
            fileSystem = Array(bytes.dropFirst(4))
        default:
            throw ScoreError.corrupted("gpx-container")
        }
        guard let score = readFile(named: "score.gpif", in: fileSystem) else {
            throw ScoreError.corrupted("gpx-no-gpif")
        }
        return Data(score)
    }

    // MARK: BCFZ decompression

    private struct BitReader {
        let bytes: [UInt8]
        var byteIndex: Int
        var bitIndex = 0 // 0 = most significant bit of current byte

        var atEnd: Bool { byteIndex >= bytes.count }

        mutating func readBit() -> Int {
            guard byteIndex < bytes.count else { return 0 }
            let bit = (Int(bytes[byteIndex]) >> (7 - bitIndex)) & 1
            bitIndex += 1
            if bitIndex == 8 {
                bitIndex = 0
                byteIndex += 1
            }
            return bit
        }

        /// Reads `count` bits, first bit is most significant.
        mutating func read(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count {
                value = (value << 1) | readBit()
            }
            return value
        }

        /// Reads `count` bits, first bit is least significant.
        mutating func readReversed(_ count: Int) -> Int {
            var value = 0
            for i in 0..<count {
                value |= readBit() << i
            }
            return value
        }
    }

    private static func decompress(_ bytes: [UInt8]) throws -> [UInt8] {
        guard bytes.count >= 8 else { throw ScoreError.corrupted("bcfz-too-short") }
        let expected = Int(bytes[4]) | (Int(bytes[5]) << 8)
            | (Int(bytes[6]) << 16) | (Int(bytes[7]) << 24)
        guard expected > 4, expected <= maxDecompressedSize else {
            throw ScoreError.corrupted("bcfz-length \(expected)")
        }
        var reader = BitReader(bytes: bytes, byteIndex: 8)
        var output: [UInt8] = []
        output.reserveCapacity(expected)

        while output.count < expected, !reader.atEnd {
            if reader.readBit() == 1 {
                // Back-reference chunk.
                let wordSize = reader.read(4)
                let offset = reader.readReversed(wordSize)
                let size = reader.readReversed(wordSize)
                guard offset > 0, offset <= output.count else {
                    throw ScoreError.corrupted("bcfz-offset")
                }
                for _ in 0..<size {
                    output.append(output[output.count - offset])
                    if output.count >= expected { break }
                }
            } else {
                // Literal chunk: 2-bit (reversed) length, then raw bytes.
                let size = reader.readReversed(2)
                for _ in 0..<size {
                    output.append(UInt8(reader.read(8)))
                    if output.count >= expected { break }
                }
            }
        }
        guard output.count >= 4 else { throw ScoreError.corrupted("bcfz-empty") }
        // The decompressed payload starts with the "BCFS" magic; strip it.
        return Array(output.dropFirst(4))
    }

    // MARK: BCFS sector file system

    private static func readFile(named name: String, in fileSystem: [UInt8]) -> [UInt8]? {
        func int32(at offset: Int) -> Int? {
            guard offset + 4 <= fileSystem.count else { return nil }
            return Int(fileSystem[offset]) | (Int(fileSystem[offset + 1]) << 8)
                | (Int(fileSystem[offset + 2]) << 16) | (Int(fileSystem[offset + 3]) << 24)
        }

        var sector = 0
        while (sector + 1) * sectorSize <= fileSystem.count {
            let base = sector * sectorSize
            sector += 1
            // File-entry sectors start with the value 2.
            guard int32(at: base) == 2 else { continue }
            // Name: NUL-terminated ASCII at offset 0x04 (field is 0x80 bytes).
            var nameBytes: [UInt8] = []
            var cursor = base + 0x04
            while cursor < base + 0x84, cursor < fileSystem.count, fileSystem[cursor] != 0 {
                nameBytes.append(fileSystem[cursor])
                cursor += 1
            }
            let entryName = String(bytes: nameBytes, encoding: .ascii) ?? ""
            guard entryName == name || entryName.hasSuffix("/" + name) else { continue }
            guard let fileSize = int32(at: base + 0x8C),
                  fileSize >= 0, fileSize <= maxDecompressedSize else { return nil }
            // Sector list at 0x94: int32 sector indices, 0-terminated.
            // The list itself may run past the entry sector for large files,
            // so we simply read it linearly from the image.
            var content: [UInt8] = []
            content.reserveCapacity(fileSize)
            var listOffset = base + 0x94
            while content.count < fileSize {
                guard let dataSector = int32(at: listOffset), dataSector > 0 else { break }
                listOffset += 4
                let start = dataSector * sectorSize
                guard start < fileSystem.count else { return nil }
                let end = min(start + sectorSize, fileSystem.count)
                content.append(contentsOf: fileSystem[start..<end])
            }
            guard content.count >= fileSize else { return nil }
            return Array(content.prefix(fileSize))
        }
        return nil
    }
}
