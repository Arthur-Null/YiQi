import Foundation

public enum QiGzip {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func crc32(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in d { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    public static func compress(_ d: Data) throws -> Data {
        let raw = try (d as NSData).compressed(using: .zlib) as Data
        var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
        out += raw
        for v in [crc32(d), UInt32(truncatingIfNeeded: d.count)] {
            out += withUnsafeBytes(of: v.littleEndian) { Data($0) }
        }
        return out
    }

    public static func decompress(_ d: Data) throws -> Data {
        guard d.count > 18, d[d.startIndex] == 0x1F, d[d.startIndex + 1] == 0x8B, d[d.startIndex + 2] == 8,
              d[d.startIndex + 3] == 0
        else { throw CocoaError(.coderReadCorrupt) }
        let body = d.subdata(in: (d.startIndex + 10)..<(d.endIndex - 8))
        let result = try (body as NSData).decompressed(using: .zlib) as Data
        func word(_ offset: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 | (UInt32(d[d.endIndex - 8 + offset + $1]) << (8 * $1)) }
        }
        guard crc32(result) == word(0), UInt32(truncatingIfNeeded: result.count) == word(4)
        else { throw CocoaError(.coderReadCorrupt) }
        return result
    }
}

