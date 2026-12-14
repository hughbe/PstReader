//
//  CodePage.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import CPstReader
import Foundation

/// Text in Windows code pages, which PtypString8 values and passwords use. Windows-1252, ASCII and Latin-1 are converted
/// here, the same on every platform. Other code pages use Foundation on Apple platforms, and the C library's iconv on
/// Linux, where Foundation converts few of them.
internal enum CodePage {
    /// Windows-1252's characters for 0x80 to 0x9F, where it differs from Latin-1. Nil where it defines none.
    private static let windows1252High: [Unicode.Scalar?] = [
        "\u{20AC}", nil, "\u{201A}", "\u{0192}", "\u{201E}", "\u{2026}", "\u{2020}", "\u{2021}",
        "\u{02C6}", "\u{2030}", "\u{0160}", "\u{2039}", "\u{0152}", nil, "\u{017D}", nil,
        nil, "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "\u{2022}", "\u{2013}", "\u{2014}",
        "\u{02DC}", "\u{2122}", "\u{0161}", "\u{203A}", "\u{0153}", nil, "\u{017E}", "\u{0178}",
    ]

    /// Windows-1252's byte for each character it has from 0x80 to 0x9F.
    private static let windows1252Bytes: [Unicode.Scalar: UInt8] = {
        var bytes: [Unicode.Scalar: UInt8] = [:]
        for (index, scalar) in windows1252High.enumerated() {
            if let scalar = scalar {
                bytes[scalar] = 0x80 + UInt8(index)
            }
        }
        return bytes
    }()

    /// Code pages whose bytes 0x00 to 0x7F are ASCII, so text of only those bytes needs no conversion.
    private static func isAsciiCompatible(_ codePage: UInt32) -> Bool {
        switch codePage {
        case 874, 932, 936, 949, 950, 1250...1258, 10000, 20127, 20866, 21866, 28591...28605, 51932, 54936, 65001:
            return true
        default:
            return false
        }
    }

    private static func isAscii(_ bytes: [UInt8]) -> Bool {
        return bytes.allSatisfy { $0 < 0x80 }
    }

    /// The text of `bytes` in Windows-1252, or nil if they include a byte it doesn't define.
    static func windows1252(_ bytes: [UInt8]) -> String? {
        if isAscii(bytes) {
            return String(decoding: bytes, as: UTF8.self)
        }

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        for byte in bytes {
            if (0x80...0x9F).contains(byte) {
                guard let scalar = windows1252High[Int(byte - 0x80)] else {
                    return nil
                }
                scalars.append(scalar)
            } else {
                scalars.append(Unicode.Scalar(byte))
            }
        }
        return String(scalars)
    }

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

    /// The text of `bytes` in Latin-1, which gives every byte the character with its value.
    static func latin1(_ bytes: [UInt8]) -> String {
        if isAscii(bytes) {
            return String(decoding: bytes, as: UTF8.self)
        }

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        for byte in bytes {
            scalars.append(Unicode.Scalar(byte))
        }
        return String(scalars)
    }

    /// The text of `bytes` in a Windows code page, or nil if the code page isn't known or the bytes aren't valid in it.
    static func decode(_ bytes: [UInt8], codePage: UInt32) -> String? {
        if isAsciiCompatible(codePage) && isAscii(bytes) {
            return String(decoding: bytes, as: UTF8.self)
        }

        switch codePage {
        case 1252:
            return windows1252(bytes)
        case 28591:
            return latin1(bytes)
        case 65001:
            return String(bytes: bytes, encoding: .utf8)
        default:
            break
        }

        #if canImport(Darwin)
        guard let encoding = foundationEncoding(codePage) else {
            return nil
        }
        return String(bytes: bytes, encoding: encoding)
        #else
        return iconv(bytes, codePage: codePage)
        #endif
    }

    #if canImport(Darwin)
    private static func foundationEncoding(_ codePage: UInt32) -> String.Encoding? {
        switch codePage {
        case 1200: return .utf16LittleEndian
        case 1201: return .utf16BigEndian
        case 20127: return .ascii
        case 28592: return .isoLatin2
        case 1250: return .windowsCP1250
        case 1251: return .windowsCP1251
        case 1253: return .windowsCP1253
        case 1254: return .windowsCP1254
        case 932: return .shiftJIS
        case 50220, 50221, 50222: return .iso2022JP
        case 51932, 20932: return .japaneseEUC
        default:
            let cfEncoding = CFStringConvertWindowsCodepageToEncoding(codePage)
            guard cfEncoding != kCFStringEncodingInvalidId else {
                return nil
            }

            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        }
    }
    #else
    /// iconv's names for a Windows code page, most specific first.
    private static func iconvNames(_ codePage: UInt32) -> [String] {
        switch codePage {
        case 1200: return ["UTF-16LE"]
        case 1201: return ["UTF-16BE"]
        case 20127: return ["ASCII"]
        case 28592...28599: return ["ISO-8859-\(codePage - 28590)"]
        case 28603: return ["ISO-8859-13"]
        case 28605: return ["ISO-8859-15"]
        case 932: return ["CP932", "SHIFT_JIS"]
        case 936: return ["CP936", "GBK"]
        case 949: return ["CP949", "UHC"]
        case 950: return ["CP950", "BIG5"]
        case 50220, 50221, 50222: return ["ISO-2022-JP"]
        case 51932, 20932: return ["EUC-JP"]
        case 54936: return ["GB18030"]
        case 20866: return ["KOI8-R"]
        case 21866: return ["KOI8-U"]
        case 10000: return ["MACINTOSH"]
        default: return ["CP\(codePage)"]
        }
    }

    private static func iconv(_ bytes: [UInt8], codePage: UInt32) -> String? {
        if bytes.isEmpty {
            return ""
        }

        for name in iconvNames(codePage) {
            var capacity = bytes.count * 4 + 16
            while true {
                var output = [UInt8](repeating: 0, count: capacity)
                let written = bytes.withUnsafeBytes { source in
                    output.withUnsafeMutableBytes { destination in
                        cpstreader_iconv_to_utf8(name, source.baseAddress, source.count, destination.baseAddress, destination.count)
                    }
                }
                if written >= 0 {
                    return String(decoding: output.prefix(written), as: UTF8.self)
                } else if written == -3 {
                    capacity *= 2
                } else if written == -2 {
                    // iconv doesn't know this name: try the next.
                    break
                } else {
                    return nil
                }
            }
        }
        return nil
    }
    #endif
}
