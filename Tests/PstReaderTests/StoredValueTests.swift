//
//  StoredValueTests.swift
//
//  PropertiesReader.storedValue(id:): a property's type and bytes as the file stores them.
//

import Foundation
import MAPI
import WindowsDataTypes
import XCTest
@testable import PstReader

final class StoredValueTests: XCTestCase {
    private func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        return [folder] + (folder.children + folder.searchFolders).flatMap(allFolders)
    }

    private func fixtureURLs() throws -> [URL] {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }
            .filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.path < $1.path }
    }

    private func integer<T: FixedWidthInteger>(_ data: Data, as: T.Type) -> T? {
        guard data.count == MemoryLayout<T>.size else {
            return nil
        }
        return data.reversed().reduce(T(0)) { $0 << 8 | T($1) }
    }

    /// Whether `stored` decodes to `value`, for the types whose decoding doesn't need a code page or a structure parser.
    /// Nil for the other types.
    private func matches(_ stored: StoredValue, _ value: Any?, codePage: UInt32) -> Bool? {
        switch stored {
        case let .values(type, values):
            switch type {
            case 0x1102: return (value as? [Data]) == values
            case 0x101F: return (value as? [String])?.count == values.count
            case 0x101E: return (value as? [String]) == values.map { String8(bytes: $0, codePage: codePage).string }
            default: return nil
            }
        case let .bytes(type, data):
            switch type {
            case 0x0002: return integer(data, as: Int16.self) == value as? Int16
            case 0x0003: return integer(data, as: Int32.self) == value as? Int32
            case 0x0004: return integer(data, as: UInt32.self) == (value as? Float)?.bitPattern
            case 0x0005: return integer(data, as: UInt64.self) == (value as? Double)?.bitPattern
            case 0x000A: return integer(data, as: UInt32.self) == value as? UInt32
            case 0x000B: return data.count == 1 && (data[data.startIndex] != 0) == value as? Bool
            case 0x0014: return integer(data, as: Int64.self) == value as? Int64
            case 0x0040:
                guard let raw = integer(data, as: UInt64.self) else {
                    return false
                }
                return FILETIME(rawValue: raw).date == value as? Date
            case 0x001F:
                var units = [UInt16](repeating: 0, count: data.count / 2)
                _ = units.withUnsafeMutableBytes { data.copyBytes(to: $0) }
                let text = String(decoding: units.map(UInt16.init(littleEndian:)), as: UTF16.self)
                return text.prefix { $0 != "\0" } == (value as? String).map { Substring($0) }
            case 0x001E: return String8(bytes: data, codePage: codePage).string == value as? String
            case 0x0102: return data == value as? Data
            case 0x0048: return data.count == 16 && (value as? GUID).map { $0.description.isEmpty == false } == true
            case 0x1003: return data.count == 4 * ((value as? [Int32])?.count ?? -1)
            case 0x1040: return data.count == 8 * ((value as? [Date])?.count ?? -1)
            default: return nil
            }
        }
    }

    private func check(_ properties: PropertiesReader, _ where: String, checked: inout Int, differences: inout [String]) {
        for id in properties.propertyIds where !properties.isCalculated(id: id) {
            guard let stored = try? properties.storedValue(id: id) else {
                continue
            }
            guard let value = try? properties.getProperty(id: id) else {
                continue
            }
            switch matches(stored, value, codePage: properties.string8CodePage) {
            case true?:
                checked += 1
            case false?:
                differences.append("\(`where`) 0x\(String(id, radix: 16)): \(stored) is read as \(value)")
            case nil:
                break
            }
        }
    }

    /// Every stored property of every message, recipient and attachment in the fixtures decodes to what
    /// `getProperty` reads. PtypString8 values decode with `string8CodePage`.
    func testStoredValuesDecodeToTheValuesRead() throws {
        var checked = 0
        var differences: [String] = []
        for url in try fixtureURLs() {
            guard let pst = try? PstFile(contentsOf: url), (try? pst.getRootFolder()) != nil else {
                continue
            }
            let name = url.lastPathComponent
            for folder in allFolders(try pst.getRootFolder()) {
                check(folder.properties, "\(name) folder \(folder.nid)", checked: &checked, differences: &differences)
                for summary in (try? folder.getMessages()) ?? [] {
                    guard let message = try? summary.getMessageDetails() else {
                        continue
                    }
                    check(message.properties, "\(name) message \(message.nid)", checked: &checked, differences: &differences)
                    for (index, recipient) in message.recipients.enumerated() {
                        check(recipient.properties, "\(name) message \(message.nid) recipient \(index)", checked: &checked, differences: &differences)
                    }
                    for attachment in message.attachments {
                        check(attachment.properties, "\(name) attachment row \(attachment.nid)", checked: &checked, differences: &differences)
                        if let details = try? attachment.getAttachmentDetails() {
                            check(details.properties, "\(name) attachment \(attachment.nid)", checked: &checked, differences: &differences)
                        }
                    }
                }
            }
        }
        XCTAssertEqual([], Array(differences.prefix(20)))
        XCTAssertGreaterThan(checked, 100_000)
    }

    func testValuesInRecordsAndCells() throws {
        let pst = try PstFile(data: try getData(name: "DFRWS2009-Outlook-Email"))
        let messages = try allFolders(try pst.getRootFolder()).flatMap { try $0.getMessages() }.map { try $0.getMessageDetails() }
        let message = try XCTUnwrap(messages.first { !$0.recipients.isEmpty && $0.properties.hasProperty(id: 0x0E06) })

        // PidTagImportance (PtypInteger32) is in its PC record.
        XCTAssertEqual(.bytes(type: 0x0003, Data([1, 0, 0, 0])), try message.properties.storedValue(id: 0x0017))

        // A PtypTime is in the heap: its 8 bytes are the FILETIME.
        guard case let .bytes(type, data)? = try message.properties.storedValue(id: 0x0E06) else {
            return XCTFail("No PidTagMessageDeliveryTime")
        }
        XCTAssertEqual(0x0040, type)
        XCTAssertEqual(8, data.count)

        // A recipient's PidTagRecipientType is in its table cell.
        let recipient = try XCTUnwrap(message.recipients.first)
        guard case let .bytes(type: 0x0003, recipientType)? = try recipient.properties.storedValue(id: 0x0C15) else {
            return XCTFail("No PidTagRecipientType")
        }
        XCTAssertEqual(4, recipientType.count)

        XCTAssertNil(try message.properties.storedValue(id: 0x7FFE))
    }

    func testMultipleValuedStrings() throws {
        let data = Data([2, 0, 0, 0, 12, 0, 0, 0, 14, 0, 0, 0, 0x41, 0, 0x42, 0, 0x43, 0])
        XCTAssertEqual(.values(type: 0x101F, [Data([0x41, 0]), Data([0x42, 0, 0x43, 0])]), try StoredValue(type: 0x101F, data: data))
        XCTAssertEqual(.values(type: 0x1102, []), try StoredValue(type: 0x1102, data: Data()))
        XCTAssertThrowsError(try StoredValue(type: 0x1102, data: Data([9, 0, 0, 0])))
        XCTAssertEqual(.bytes(type: 0x0102, data), try StoredValue(type: 0x0102, data: data))
        XCTAssertEqual(.bytes(type: 0x000B, Data([1])), StoredValue.inline(type: 0x000B, raw: 0xFFFF_FF01, size: 1))
    }
}
