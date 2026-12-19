//
//  ProvenanceTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import DataStream
import Foundation
import MAPI
import XCTest
@testable import PstReader

/// Where each value is in the file. Every stored value of every folder, message, contents table row, recipient,
/// attachment and embedded message in the samples below is read back from the bytes its location gives, and
/// decoded independently of the reader.
final class ProvenanceTests: XCTestCase {
    /// ANSI, Unicode and the 4 KiB layout; values in records, cells, heaps and subnodes; multi-block values;
    /// embedded messages; and the property types Outlook 97 writes.
    static let samples = [
        "outlook97_property_types", "outlook97_value_sizes", "outlook97_attachments", "outlook97_huge_attachment",
        "outlook97_named_properties", "submessage", "aspose_Outlook", "pstreadertests@outlook.com", "example-2013",
    ]

    func testEveryValueComesFromItsLocation() throws {
        for name in Self.samples {
            let pst = try PstFile(data: try getData(name: name), password: .ignoreProtection)
            var verifier = Verifier(ndb: pst.nodeDatabase)
            try verifier.visit(pst)
            XCTAssertEqual([], verifier.failures.prefix(10).map { "\(name): \($0)" })
            XCTAssertGreaterThan(verifier.checked, 50, name)
        }
    }

    /// A heap value's HID is the dwValueHnid its PC record stores, and each object gives the file it's in.
    func testHidRawValueIsTheRecordsHnid() throws {
        let pst = try PstFile(data: try getData(name: "outlook97_attachments"))
        let store = try XCTUnwrap(pst.messageStore)
        // PidTagDisplayName: a string in the store PC's heap.
        let name = try XCTUnwrap(store.properties.location(id: 0x3001))
        guard case let .inHeap(hid) = name.storage else { return XCTFail("\(name)") }
        let holder = try XCTUnwrap(name.holder)
        let record = try pst.nodeDatabase.data(holder.bid).subdata(in: holder.range)
        // The record is wPropId, wPropType, then dwValueHnid, little-endian.
        let hnid = record[record.startIndex + 4 ..< record.startIndex + 8].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        XCTAssertEqual(hnid, hid.rawValue)
        XCTAssertEqual(hid.description, String(format: "0x%08X", hnid))
        XCTAssertFalse(hid.isEmpty)

        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + folder.children.flatMap(folders)
        }
        let message = try XCTUnwrap(folders(try pst.getRootFolder()).lazy.compactMap { try? $0.getMessages().first }.first)
        XCTAssertEqual(message.file.nodeDatabase.header.bCryptMethod, pst.nodeDatabase.header.bCryptMethod)
        XCTAssertEqual(message.folder?.file.nodeDatabase.header.bCryptMethod, pst.nodeDatabase.header.bCryptMethod)
    }

    /// A value of each kind of storage, with offsets from parsing the file separately.
    func testKindsOfStorage() throws {
        let pst = try PstFile(data: try getData(name: "outlook97_attachments"))
        let store = try XCTUnwrap(pst.messageStore)
        // PidTagDisplayName: a string in the store PC's heap.
        let name = try XCTUnwrap(store.properties.location(id: 0x3001))
        guard case .inHeap = name.storage else { return XCTFail("\(name)") }
        XCTAssertEqual(1, name.spans.count)
        XCTAssertEqual(8, name.holder?.range.count)
        XCTAssertNotNil(name.spans[0].fileRange)

        // A large attachment's data: in a subnode, across many blocks, in order.
        let huge = try PstFile(data: try getData(name: "outlook97_huge_attachment"))
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + folder.children.flatMap(folders)
        }
        let message = try XCTUnwrap(folders(try huge.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.first { (try? $0.getMessageDetails().attachments.isEmpty) == false })
        let attachment = try XCTUnwrap(try message.getMessageDetails().attachments.first).getAttachmentDetails()
        let data = try XCTUnwrap(try attachment.properties.getProperty(id: 0x3701) as? Data)
        let location = try XCTUnwrap(attachment.properties.location(id: 0x3701))
        guard case .inSubnode = location.storage else { return XCTFail("\(location)") }
        XCTAssertEqual(data.count, location.count)
        XCTAssertGreaterThan(location.spans.count, 1)
        var reassembled = Data()
        for span in location.spans {
            reassembled += try huge.nodeDatabase.data(span.bid).subdata(in: span.range)
        }
        XCTAssertEqual(data, reassembled)

        // Calculated properties have no location.
        // A folder's entry ID is calculated, and not stored ([MS-PST] 2.5.3).
        let root = try pst.getRootFolder()
        XCTAssertNotNil(try root.properties.getProperty(id: 0x0FFF))
        XCTAssertTrue(root.properties.isCalculated(id: 0x0FFF))
        XCTAssertNil(try root.properties.location(id: 0x0FFF))
        XCTAssertFalse(store.properties.isCalculated(id: 0x3001))

        // A subject with a prefix is stored with a marker and the prefix's length ([MS-PST] 2.5.3.1.1), which PstReader
        // removes, so PstReader calculates it from the stored value.
        let withSubject = try XCTUnwrap(folders(root).flatMap { (try? $0.getMessages()) ?? [] }.compactMap { try? $0.getMessageDetails() }.first { ((try? $0.properties.getProperty(id: 0x0037)) as? String)?.isEmpty == false })
        let subject = try XCTUnwrap(try withSubject.properties.getProperty(id: 0x0037) as? String)
        XCTAssertTrue(withSubject.properties.isCalculated(id: 0x0037))
        let subjectLocation = try XCTUnwrap(withSubject.properties.location(id: 0x0037))
        var stored = Data()
        for span in subjectLocation.spans {
            stored += try pst.nodeDatabase.data(span.bid).subdata(in: span.range)
        }
        // An ANSI file stores it as an 8-bit string.
        let storedSubject = LTP.decodeString8([UInt8](stored), codePage: nil)
        XCTAssertTrue(storedSubject.hasSuffix(subject), "\(storedSubject.debugDescription) \(subject.debugDescription)")
    }

    /// In a compressed block of the 4 KiB layout the bytes aren't at the same positions in the file.
    func testCompressedBlocksHaveNoFileRange() throws {
        let pst = try PstFile(data: try getData(name: "example-2013"))
        var verifier = Verifier(ndb: pst.nodeDatabase)
        try verifier.visit(pst)
        XCTAssertGreaterThan(verifier.compressedSpans, 0)
        XCTAssertGreaterThan(verifier.uncompressedSpans, 0)
    }
}

private struct Verifier {
    let ndb: NodeDatabase
    var failures: [String] = []
    var checked = 0
    var compressedSpans = 0
    var uncompressedSpans = 0
    private var blockData: [UInt64: Data] = [:]

    init(ndb: NodeDatabase) {
        self.ndb = ndb
    }

    mutating func visit(_ pst: PstFile) throws {
        if let store = pst.messageStore { try check("store", store.properties) }
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + (folder.children + folder.searchFolders).flatMap(folders)
        }
        for folder in folders(try pst.getRootFolder()) {
            try check("folder \(folder.nid)", folder.properties)
            for message in ((try? folder.getMessages()) ?? []) + ((try? folder.getAssociatedContents()) ?? []) {
                try check("row \(message.nid)", message.properties, isRow: true)
                guard let details = try? message.getMessageDetails() else { continue }
                try visit(details, "message \(message.nid)")
            }
        }
    }

    private mutating func visit(_ message: PstFile.Message, _ name: String) throws {
        try check(name, message.properties)
        for recipient in message.recipients {
            try check("\(name) recipient", recipient.properties, isRow: true)
        }
        for attachment in message.attachments {
            try check("\(name) attachment row", attachment.properties, isRow: true)
            guard let details = try? attachment.getAttachmentDetails() else { continue }
            try check("\(name) attachment", details.properties)
            if let embedded = try? details.getEmbeddedMessage() {
                try visit(embedded, "\(name) embedded")
            }
        }
    }

    private mutating func bytes(of span: ByteSpan) throws -> Data {
        let key = span.bid.rawValue & ~1
        if blockData[key] == nil {
            blockData[key] = try ndb.data(span.bid)
        }
        let data = blockData[key]!
        guard span.range.upperBound <= data.count else {
            throw PstReadError.invalidPropertySize(expected: 0, actual: 0)
        }
        return data.subdata(in: span.range)
    }

    private mutating func check(_ name: String, _ properties: PropertiesReader, isRow: Bool = false) throws {
        for id in properties.propertyIds {
            guard !properties.isCalculated(id: id), let value = try? properties.getProperty(id: id), let location = try properties.location(id: id) else {
                continue
            }
            var bytes = Data()
            var zeros = location.zeros[...]
            for span in location.spans {
                while let range = zeros.first, range.lowerBound == bytes.count {
                    bytes += Data(count: range.count)
                    zeros = zeros.dropFirst()
                }
                bytes += try self.bytes(of: span)
                if span.isCompressed {
                    compressedSpans += 1
                    if span.fileRange != nil { failures.append("\(name) \(String(id, radix: 16)): compressed span has a file range") }
                } else {
                    uncompressedSpans += 1
                }
            }
            for range in zeros {
                bytes += Data(count: range.count)
            }
            if let holder = location.holder {
                let record = try self.bytes(of: holder)
                if isRow {
                    // A cell holding an HNID is 4 bytes.
                    if location.storage != .inCell && record.count != 4 {
                        failures.append("\(name) \(String(id, radix: 16)): cell \(record as NSData)")
                    }
                } else if record.count != 8 || UInt16(record[record.startIndex]) | UInt16(record[record.startIndex + 1]) << 8 != id {
                    // A PC record starts with the property's ID.
                    failures.append("\(name) \(String(id, radix: 16)): record \(record as NSData)")
                }
            } else {
                failures.append("\(name) \(String(id, radix: 16)): no holder")
            }
            if !Self.matches(value, bytes, codePage: (try? properties.getProperty(id: 0x3FFD)) as? Int32) {
                failures.append("\(name) \(String(id, radix: 16)): \(value) from \(location): \(bytes.prefix(32) as NSData)")
            }
            checked += 1
        }
    }

    /// Whether `bytes` decode to `value`, as MS-OXCDATA 2.11.1 stores each type.
    static func matches(_ value: Any?, _ bytes: Data, codePage: Int32?) -> Bool {
        let b = [UInt8](bytes)
        func integer(_ count: Int) -> UInt64? {
            guard b.count >= count else { return nil }
            return b.prefix(count).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        }
        switch value {
        case nil:
            return b.isEmpty
        case let value as Data:
            return Data(b) == value
        case let value as String:
            if b.isEmpty {
                return value.isEmpty
            }
            // MAPI passes a string NUL-terminated, so its value ends at the first NUL code unit.
            let units = stride(from: 0, to: b.count - 1, by: 2).map { UInt16(b[$0]) | UInt16(b[$0 + 1]) << 8 }
            let end = units.firstIndex(of: 0).map { $0 * 2 } ?? b.count
            if String(bytes: b[..<end], encoding: .utf16LittleEndian) == value {
                return true
            }
            return LTP.decodeString8(b, codePage: codePage.map { UInt32(bitPattern: $0) }) == value
        case let value as Bool:
            return b.count >= 1 && (b[0] != 0) == value
        case let value as Int16:
            return integer(2) == UInt64(UInt16(bitPattern: value))
        case let value as Int32:
            return integer(4) == UInt64(UInt32(bitPattern: value))
        case let value as UInt32:
            return integer(4) == UInt64(value)
        case let value as Float:
            return integer(4).map { Float(bitPattern: UInt32($0)) == value || (value.isNaN && Float(bitPattern: UInt32($0)).isNaN) } ?? false
        case let value as Int64:
            return integer(8) == UInt64(bitPattern: value)
        case let value as Double:
            guard let raw = integer(8) else { return false }
            return Double(bitPattern: raw) == value || Double(Int64(bitPattern: raw)) / 10_000 == value || (value.isNaN && Double(bitPattern: raw).isNaN)
        case let value as Date:
            guard let raw = integer(8) else { return false }
            // FILETIME ([MS-DTYP] 2.3.3), or a PtypFloatingTime's OLE date.
            let fileTime = Date(timeIntervalSince1970: (Double(raw) - 116_444_736_000_000_000) / 10_000_000)
            let oleDate = Date(timeIntervalSince1970: (Double(bitPattern: raw) - 25_569) * 86_400)
            return abs(fileTime.timeIntervalSince(value)) < 0.001 || abs(oleDate.timeIntervalSince(value)) < 0.001
        case let value as [Any]:
            // MS-PST 2.3.3.4: fixed-size elements are packed; variable-size ones start with their count.
            if value.isEmpty {
                return b.isEmpty || integer(4) == 0
            }
            if value.first is String || value.first is Data {
                return integer(4) == UInt64(value.count)
            }
            return b.count % value.count == 0
        default:
            // GUIDs, server IDs, restrictions and rule actions: at least some bytes.
            return !b.isEmpty
        }
    }
}
