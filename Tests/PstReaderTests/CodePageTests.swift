//
//  CodePageTests.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import DataStream
import Foundation
import MAPI
@testable import PstReader
import XCTest

/// PtypString8 values and passwords in Windows code pages, which must convert the same on Linux as on Apple platforms.
final class CodePageTests: XCTestCase {
    func testWindows1252() {
        XCTAssertEqual("Café \u{20AC}\u{2019}\u{0178}", CodePage.windows1252([0x43, 0x61, 0x66, 0xE9, 0x20, 0x80, 0x92, 0x9F]))
        for undefined: UInt8 in [0x81, 0x8D, 0x8F, 0x90, 0x9D] {
            XCTAssertNil(CodePage.windows1252([0x61, undefined]))
        }

        #if canImport(Darwin)
        // The same as Foundation, which converted these before.
        for byte in UInt8.min...UInt8.max {
            XCTAssertEqual(String(bytes: [byte], encoding: .windowsCP1252), CodePage.windows1252([byte]), "\(byte)")
        }
        #endif
    }

    func testWindows1252Bytes() {
        for byte in UInt8.min...UInt8.max {
            guard let text = CodePage.windows1252([byte]) else {
                continue
            }
            XCTAssertEqual([byte], CodePage.windows1252Bytes(text), "\(byte)")
        }
        XCTAssertEqual([0x63, 0x61, 0x66, 0xE9], CodePage.windows1252Bytes("café"))
        XCTAssertNil(CodePage.windows1252Bytes("日本"))
    }

    func testLatin1() {
        XCTAssertEqual("a\u{81}\u{FF}", CodePage.latin1([0x61, 0x81, 0xFF]))
    }

    /// Foundation on Linux returned no text for long Windows-1252 values, such as a 100,000-byte body.
    func testLongText() {
        let line = Array("The quick brown fox jumps over the lazy dog. 0123456789\r\n".utf8)
        let ascii = Array(repeating: line, count: 2_000).flatMap { $0 }
        XCTAssertEqual(String(decoding: ascii, as: UTF8.self), LTP.decodeString8(ascii, codePage: 1252))
        XCTAssertEqual(String(decoding: ascii, as: UTF8.self), LTP.decodeString8(ascii, codePage: nil))
        let accented = Array(repeating: [0x43, 0x61, 0x66, 0xE9, 0x0D, 0x0A] as [UInt8], count: 20_000).flatMap { $0 }
        XCTAssertEqual(String(repeating: "Café\r\n", count: 20_000), LTP.decodeString8(accented, codePage: 1252))
    }

    /// Code pages that Linux converts with iconv and Apple platforms with Foundation.
    func testOtherCodePages() {
        XCTAssertEqual("Привет", CodePage.decode([0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2], codePage: 1251))
        XCTAssertEqual("Zażółć", CodePage.decode([0x5A, 0x61, 0xBF, 0xF3, 0xB3, 0xE6], codePage: 1250))
        XCTAssertEqual("Ελλάδα", CodePage.decode([0xC5, 0xEB, 0xEB, 0xDC, 0xE4, 0xE1], codePage: 1253))
        XCTAssertEqual("日本", CodePage.decode([0x93, 0xFA, 0x96, 0x7B], codePage: 932))
        XCTAssertEqual("详细", CodePage.decode([0xCF, 0xEA, 0xCF, 0xB8], codePage: 936))
        XCTAssertEqual("한국", CodePage.decode([0xC7, 0xD1, 0xB1, 0xB9], codePage: 949))
        XCTAssertEqual("台灣", CodePage.decode([0xA5, 0x78, 0xC6, 0x57], codePage: 950))
        XCTAssertEqual("日本", CodePage.decode([0x1B, 0x24, 0x42, 0x46, 0x7C, 0x4B, 0x5C, 0x1B, 0x28, 0x42], codePage: 50220))
        XCTAssertEqual("é", CodePage.decode([0xC3, 0xA9], codePage: 65001))
        XCTAssertEqual("é", CodePage.decode([0xE9, 0x00], codePage: 1200))
        XCTAssertEqual("", CodePage.decode([], codePage: 1251))
        XCTAssertEqual("plain", CodePage.decode(Array("plain".utf8), codePage: 936))

        // Bytes a code page doesn't define, and code pages that don't exist, give nil, so the caller falls back.
        XCTAssertNil(CodePage.decode([0xC3], codePage: 65001))
        XCTAssertNil(CodePage.decode([0xE9], codePage: 4_000_000))
        XCTAssertEqual("\u{E9}", LTP.decodeString8([0xE9], codePage: 4_000_000))
    }

    /// MAPI gives a string value as a NUL-terminated string, so MSPST32 gives each value up to its first NUL.
    func testStringValuesEndAtTheirFirstNul() throws {
        XCTAssertEqual("Del", LTP.decodeString8(Array("Del\0ted Items".utf8), codePage: nil))
        XCTAssertEqual("Deleted Item", LTP.decodeString8(Array("Deleted Item\0".utf8), codePage: nil))
        XCTAssertEqual("", LTP.decodeString8([0, 0x41], codePage: 1252))
        XCTAssertEqual("\u{65E5}", LTP.decodeString8([0x93, 0xFA, 0, 0x41], codePage: 932))

        func unicode(_ bytes: [UInt8]) throws -> String {
            var stream = DataStream(bytes)
            return try LTP.decodeString(&stream, count: bytes.count)
        }
        XCTAssertEqual("Del", try unicode(Array("Del\0ted Items".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })))
        XCTAssertEqual("Items", try unicode(Array("Items".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })))
        // A 0 byte that is half of a code unit isn't a NUL.
        XCTAssertEqual("\u{0100}A", try unicode([0x00, 0x01, 0x41, 0x00]))
    }

    /// A folder's PidTagDisplayName with a NUL after "Del" is "Del", as Outlook 97's, 2002's and 2003's MSPST32
    /// give such a value.
    func testStringValueWithNulInFile() throws {
        var bytes = [UInt8](try getData(name: "outlook2003_encryption_none"))
        let file = try PstFile(data: Data(bytes))
        let folder = try file.getFolder(nid: NID(rawValue: 0x8042))
        let span = try XCTUnwrap(try folder.properties.location(id: 0x3001)?.spans.first)
        let block = try XCTUnwrap(try file.nodeDatabase.block(span.bid))
        let start = Int(block.offset)
        bytes[start + span.range.lowerBound + 3] = 0
        // An ANSI BLOCKTRAILER's dwCRC is at 8, in the last 12 bytes of the block's 64-byte units.
        let trailer = start + (block.size + 12 + 63) / 64 * 64 - 12
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        bytes.replaceSubrange(trailer + 8 ..< trailer + 12, with: withUnsafeBytes(of: crc.littleEndian, Array.init))

        let patched = try PstFile(data: Data(bytes)).getFolder(nid: NID(rawValue: 0x8042))
        XCTAssertEqual(try patched.properties.getProperty(id: 0x3001) as? String, "Del")
    }
}
