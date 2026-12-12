//
//  CRC32.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import CPstReader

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

    /// [MS-PST] 5.3: the CRC of `bytes`, by the system zlib, whose CRC-32 is the same apart from inverting the
    /// value before and after. Apple's uses the CPU's carry-less multiply, about 16 times as fast as reading eight
    /// bytes at a time through tables. Block CRCs are checked on every block read.
    static func compute(_ bytes: UnsafeRawBufferPointer, seed: UInt32 = 0) -> UInt32 {
        guard let base = bytes.baseAddress else {
            return seed
        }

        return cpstreader_crc32(seed, base, bytes.count)
    }

    static func compute<S: Sequence>(_ bytes: S, seed: UInt32 = 0) -> UInt32 where S.Element == UInt8 {
        var crc = seed
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }
}
