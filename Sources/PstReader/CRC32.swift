//
//  CRC32.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

/// [MS-PST] 5.3 CRC Calculation
/// The reflected CRC-32 (polynomial 0xEDB88320) with the seed MS-PST requires, zero, and no final
/// XOR. This is not the same value as zlib's `crc32`, which starts and ends with 0xFFFFFFFF.
internal enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 {
            c = c & 1 != 0 ? (c >> 1) ^ 0xEDB88320 : c >> 1
        }
        return c
    }

    static func compute<S: Sequence>(_ bytes: S, seed: UInt32 = 0) -> UInt32 where S.Element == UInt8 {
        var crc = seed
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }
}
