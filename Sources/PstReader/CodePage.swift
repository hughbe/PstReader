//
//  CodePage.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

/// Text in Windows-1252, which a password's CRC is taken of. PtypString8 values are decoded with SwiftMAPI's `String8`.
internal enum CodePage {
    /// Windows-1252's characters for 0x80 to 0x9F, where it differs from Latin-1. Windows gives each byte it doesn't
    /// define (0x81, 0x8D, 0x8F, 0x90 and 0x9D) the character with its value.
    private static let windows1252High: [Unicode.Scalar] = [
        "\u{20AC}", "\u{0081}", "\u{201A}", "\u{0192}", "\u{201E}", "\u{2026}", "\u{2020}", "\u{2021}",
        "\u{02C6}", "\u{2030}", "\u{0160}", "\u{2039}", "\u{0152}", "\u{008D}", "\u{017D}", "\u{008F}",
        "\u{0090}", "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "\u{2022}", "\u{2013}", "\u{2014}",
        "\u{02DC}", "\u{2122}", "\u{0161}", "\u{203A}", "\u{0153}", "\u{009D}", "\u{017E}", "\u{0178}",
    ]

    /// Windows-1252's byte for each character it has from 0x80 to 0x9F.
    private static let windows1252Bytes: [Unicode.Scalar: UInt8] = {
        var bytes: [Unicode.Scalar: UInt8] = [:]
        for (index, scalar) in windows1252High.enumerated() {
            bytes[scalar] = 0x80 + UInt8(index)
        }
        return bytes
    }()

    /// The bytes of `string` in Windows-1252, or nil if it has a character Windows-1252 doesn't.
    static func windows1252Bytes(_ string: String) -> [UInt8]? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.unicodeScalars.count)
        for scalar in string.unicodeScalars {
            if scalar.value < 0x80 || (0xA0...0xFF).contains(scalar.value) {
                bytes.append(UInt8(scalar.value))
            } else if let byte = windows1252Bytes[scalar] {
                bytes.append(byte)
            } else {
                return nil
            }
        }
        return bytes
    }
}
