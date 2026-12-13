//
//  Report.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation

/// What a command found, written as text or JSON. Objects keep their keys in the order they're given.
public indirect enum Report: Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    /// Text with line breaks, such as a hex dump: written as an indented block in text, and as a string in JSON.
    case block(String)
    case array([Report])
    case object([(String, Report)])

    /// The report as JSON, indented two spaces.
    public var json: String {
        var out = ""
        writeJSON(to: &out, indent: 0)
        return out + "\n"
    }

    /// The report as text, one value to a line, indented two spaces for each level.
    public var text: String {
        var out = ""
        switch self {
        case let .object(fields):
            writeFields(fields, to: &out, indent: 0)
        case let .array(items):
            writeItems(items, to: &out, indent: 0)
        default:
            out = scalarText + "\n"
        }
        return out
    }

    private func writeJSON(to out: inout String, indent: Int) {
        let pad = String(repeating: " ", count: indent + 2)
        switch self {
        case .null:
            out += "null"
        case let .bool(value):
            out += value ? "true" : "false"
        case let .int(value):
            out += String(value)
        case let .uint(value):
            out += String(value)
        case let .double(value):
            out += value.isFinite ? String(value) : "null"
        case let .string(value), let .block(value):
            Report.writeJSONString(value, to: &out)
        case let .array(items):
            guard !items.isEmpty else {
                out += "[]"
                return
            }
            out += "[\n"
            for (index, item) in items.enumerated() {
                out += pad
                item.writeJSON(to: &out, indent: indent + 2)
                out += index == items.count - 1 ? "\n" : ",\n"
            }
            out += String(repeating: " ", count: indent) + "]"
        case let .object(fields):
            guard !fields.isEmpty else {
                out += "{}"
                return
            }
            out += "{\n"
            for (index, (key, value)) in fields.enumerated() {
                out += pad
                Report.writeJSONString(key, to: &out)
                out += ": "
                value.writeJSON(to: &out, indent: indent + 2)
                out += index == fields.count - 1 ? "\n" : ",\n"
            }
            out += String(repeating: " ", count: indent) + "}"
        }
    }

    private static func writeJSONString(_ string: String, to out: inout String) {
        out += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    /// A scalar's text on one line. Line breaks and other control characters in a string are escaped, so every
    /// value stays on its own line.
    private var scalarText: String {
        switch self {
        case .null:
            return "null"
        case let .bool(value):
            return value ? "true" : "false"
        case let .int(value):
            return String(value)
        case let .uint(value):
            return String(value)
        case let .double(value):
            return String(value)
        case let .string(value):
            guard !value.isEmpty else {
                return "\"\""
            }
            var out = ""
            for scalar in value.unicodeScalars {
                switch scalar {
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                case _ where scalar.value < 0x20:
                    out += "\\u{\(String(scalar.value, radix: 16))}"
                default:
                    out.unicodeScalars.append(scalar)
                }
            }
            return out
        case .block, .array, .object:
            return ""
        }
    }

    private func writeFields(_ fields: [(String, Report)], to out: inout String, indent: Int) {
        let pad = String(repeating: " ", count: indent)
        for (key, value) in fields {
            switch value {
            case let .object(subfields) where !subfields.isEmpty:
                out += "\(pad)\(key):\n"
                writeFields(subfields, to: &out, indent: indent + 2)
            case let .array(items) where !items.isEmpty:
                out += "\(pad)\(key):\n"
                writeItems(items, to: &out, indent: indent + 2)
            case .object:
                out += "\(pad)\(key): {}\n"
            case .array:
                out += "\(pad)\(key): []\n"
            case let .block(text):
                out += "\(pad)\(key):\n"
                Report.writeBlock(text, to: &out, indent: indent + 2)
            default:
                out += "\(pad)\(key): \(value.scalarText)\n"
            }
        }
    }

    private func writeItems(_ items: [Report], to out: inout String, indent: Int) {
        let pad = String(repeating: " ", count: indent)
        for item in items {
            switch item {
            case let .object(fields) where !fields.isEmpty:
                // The first field goes on the dash's line, and the rest line up under it.
                var rest = ""
                writeFields(fields, to: &rest, indent: indent + 2)
                out += pad + "- " + rest.dropFirst(indent + 2)
            case let .array(subitems) where !subitems.isEmpty:
                out += "\(pad)-\n"
                writeItems(subitems, to: &out, indent: indent + 2)
            case .object:
                out += "\(pad)- {}\n"
            case .array:
                out += "\(pad)- []\n"
            case let .block(text):
                out += "\(pad)-\n"
                Report.writeBlock(text, to: &out, indent: indent + 2)
            default:
                out += "\(pad)- \(item.scalarText)\n"
            }
        }
    }

    private static func writeBlock(_ text: String, to out: inout String, indent: Int) {
        let pad = String(repeating: " ", count: indent)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) where !line.isEmpty {
            out += pad + line + "\n"
        }
    }
}
