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

    /// Tables for reading eight bytes at a time, one after another: entry k * 256 + n is the CRC of byte n
    /// followed by k zero bytes. They're one array, read through a pointer, so that a lookup doesn't check
    /// bounds or retain an array: block CRCs are checked on every block read.
    private static let tables: [UInt32] = {
        var tables = table
        for k in 1..<8 {
            tables += (0..<256).map { n in (tables[(k - 1) * 256 + n] >> 8) ^ table[Int(tables[(k - 1) * 256 + n] & 0xFF)] }
        }
        return tables
    }()

    /// [MS-PST] 5.3: the CRC of `bytes`, eight bytes at a time.
    static func compute(_ bytes: UnsafeRawBufferPointer, seed: UInt32 = 0) -> UInt32 {
        return tables.withUnsafeBufferPointer { t in
            let t0 = t.baseAddress!, t1 = t0 + 256, t2 = t0 + 512, t3 = t0 + 768
            let t4 = t0 + 1024, t5 = t0 + 1280, t6 = t0 + 1536, t7 = t0 + 1792
            var crc = seed
            var i = 0
            let count = bytes.count
            while i + 8 <= count {
                let lo = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self)) ^ crc
                let hi = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i + 4, as: UInt32.self))
                crc = t7[Int(lo & 0xFF)] ^ t6[Int((lo >> 8) & 0xFF)] ^ t5[Int((lo >> 16) & 0xFF)] ^ t4[Int(lo >> 24)]
                    ^ t3[Int(hi & 0xFF)] ^ t2[Int((hi >> 8) & 0xFF)] ^ t1[Int((hi >> 16) & 0xFF)] ^ t0[Int(hi >> 24)]
                i += 8
            }
            while i < count {
                crc = t0[Int((crc ^ UInt32(bytes[i])) & 0xFF)] ^ (crc >> 8)
                i += 1
            }
            return crc
        }
    }

    static func compute<S: Sequence>(_ bytes: S, seed: UInt32 = 0) -> UInt32 where S.Element == UInt8 {
        var crc = seed
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }
}
