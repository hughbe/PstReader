//
//  NativeRoutineTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import CPstReader
import Foundation
import XCTest
@testable import PstReader

/// The C routines PstReader runs on every block it reads (CPstReader), checked against plain implementations of
/// [MS-PST] 5.1 and 5.3 at every length and alignment that takes a different path through them.
final class NativeRoutineTests: XCTestCase {
    private var generator = SystemRandomNumberGenerator()

    private func randomBytes(_ count: Int) -> [UInt8] {
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }

    /// [MS-PST] 5.3, one bit at a time.
    private func referenceCRC(_ bytes: ArraySlice<UInt8>, seed: UInt32) -> UInt32 {
        var crc = seed
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = crc & 1 != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
        }
        return crc
    }

    func testCRCMatchesTheSpecification() {
        let bytes = randomBytes(9000)
        for count in Array(0...80) + [511, 512, 4096, 8176, 8180, 9000 - 15] {
            for offset in 0..<16 where offset + count <= bytes.count {
                let seed: UInt32 = count % 3 == 0 ? 0 : UInt32.random(in: 0...UInt32.max, using: &generator)
                let slice = bytes[offset..<offset + count]
                let crc = slice.withUnsafeBytes { CRC32.compute($0, seed: seed) }
                XCTAssertEqual(referenceCRC(slice, seed: seed), crc, "\(count) bytes from \(offset)")
            }
        }
    }

    func testCRCOfTheSpecificationsExampleValues() {
        // The value MS-PST's CRC gives for no bytes is its seed; a known string checks the polynomial.
        XCTAssertEqual(0, [UInt8]().withUnsafeBytes { CRC32.compute($0) })
        let bytes = Array("123456789".utf8)
        XCTAssertEqual(referenceCRC(bytes[...], seed: 0), bytes.withUnsafeBytes { CRC32.compute($0) })
        XCTAssertEqual(CRC32.compute(bytes), bytes.withUnsafeBytes { CRC32.compute($0) })
    }

    /// [MS-PST] 5.1: compressible encryption replaces each byte with its entry in mpbbI.
    func testSubstitutionMatchesTheTable() throws {
        let bytes = randomBytes(300)
        for count in 0...100 {
            for offset in 0..<17 {
                let source = Array(bytes[offset..<offset + count])
                var copied = [UInt8](repeating: 0xAA, count: count + 2)
                try source.withUnsafeBytes { s in
                    try copied.withUnsafeMutableBytes { d in
                        if count > 0 {
                            try Crypto.decrypt(from: s.baseAddress!, to: d.baseAddress! + 1, count: count, method: .permute, key: 0)
                        }
                    }
                }
                let expected = source.map { Crypto.mpbbI[Int($0)] }
                XCTAssertEqual(expected, Array(copied[1..<count + 1]), "\(count) bytes from \(offset)")
                XCTAssertEqual(0xAA, copied[0])
                XCTAssertEqual(0xAA, copied[count + 1], "wrote past the end")

                var inPlace = source
                try Crypto.decrypt(buffer: &inPlace, method: .permute, key: 0, offset: 0, count: count)
                XCTAssertEqual(expected, inPlace, "in place, \(count) bytes")
            }
        }
        // Every byte value, at every position in a 16-byte group.
        let all = (0..<512).map { UInt8(truncatingIfNeeded: $0 * 7 + $0 / 256) }
        var decoded = all
        try Crypto.decrypt(buffer: &decoded, method: .permute, key: 0, offset: 0, count: all.count)
        XCTAssertEqual(all.map { Crypto.mpbbI[Int($0)] }, decoded)
    }

    func testCyclicDecryptionCopiesAsItDecodes() throws {
        let source = randomBytes(1000)
        var inPlace = source
        try Crypto.decrypt(buffer: &inPlace, method: .cyclic, key: 0x12345678, offset: 0, count: source.count)
        var copied = [UInt8](repeating: 0, count: source.count)
        try source.withUnsafeBytes { s in
            try copied.withUnsafeMutableBytes { d in
                try Crypto.decrypt(from: s.baseAddress!, to: d.baseAddress!, count: source.count, method: .cyclic, key: 0x12345678)
            }
        }
        XCTAssertEqual(inPlace, copied)
        XCTAssertNotEqual(source, copied)
    }

    /// `original`, compressed with zlib as a raw deflate stream (level 9, no zlib header), as a 4 KiB layout block
    /// holds after its header. It's stored here, rather than compressed when the test runs, so the test is the same
    /// on every platform.
    private static let deflatedBase64 =
        "7dHnW40BGAfgU53GaUkiM0J2SoRQyN4zUSFJZMuotFAqUqEoQsqmjagUhUqUmZWiUJFCCU350IcuV5rnQ+/7/P6E+7o5AoJCXGER" +
        "UTGeuISklHQrmdaybeTatpNv36Fjp85dFLp2U+zeo6dSr959+vbrP0B5oIrqILXBQ9SHDhuuMWLkKE2t0WPGao8bP2HipMlTpk6b" +
        "PmPmrNlz5s6br7NAd+EiPX2DxUuWGi4zWm68wmTlKtPVa9auW79h4yazzVu2bjO3sNxuZW1ja7dj5y57h92OTs579rrsc3Vz33/g" +
        "oIfnocNe3keO+hw7fsL3pJ//qdNnzp47f+HipYDAoOCQ0LDLV66GX7seERl1Izrm5q3YuNt37sYnJN5Luv8gOeXho8dPnj5Lff7i" +
        "5avXaW/SM96+y8x6/+Fjdk7up895X/ILvn77Xlj0o/jnr98lpRzQQadC/ysvo5sOOug06NXycrrpoIPOfnoNeQXddNBBZzf9H3kl" +
        "3XTQQWcvvRb5H7rpoIPOTvp/5By66aCDzj56HXIBuumgg84uej1yQbrpoIPOHnoD5EJ000EHnR30Bsq5dNNBB5359EbIhemmgw46" +
        "s+mNlIvQTQcddObSmyAXpZsOOujMpDdRLkY3HXTQmUdvhpxHNx100JlFb6ZcnG466KAzh84HuQTddNBBZwadT3JJuumgg97y6XyU" +
        "S9FNBx30lk2vAg=="

    func testInflate() throws {
        let original = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 % 251 + $0 / 1000) })
        let deflated = [UInt8](try XCTUnwrap(Data(base64Encoded: Self.deflatedBase64)))

        func inflate(_ source: [UInt8], capacity: Int) -> (Int, [UInt8]) {
            var destination = [UInt8](repeating: 0, count: capacity)
            let written = source.withUnsafeBytes { s in
                destination.withUnsafeMutableBytes { d in
                    cpstreader_inflate(s.baseAddress, s.count, d.baseAddress, capacity)
                }
            }
            return (written, destination)
        }

        let (written, inflated) = inflate(deflated, capacity: original.count)
        XCTAssertEqual(original.count, written)
        XCTAssertEqual(original, Data(inflated))

        // A stream holding more than the room given fills it.
        let (prefixWritten, prefix) = inflate(deflated, capacity: 1000)
        XCTAssertEqual(1000, prefixWritten)
        XCTAssertEqual(original.prefix(1000), Data(prefix))

        // A stream cut short, or that isn't deflate data, is an error.
        XCTAssertEqual(-1, inflate(Array(deflated.prefix(deflated.count / 2)), capacity: original.count).0)
        XCTAssertEqual(-1, inflate([0xFF, 0xFF, 0xFF, 0xFF], capacity: 100).0)
    }
}
