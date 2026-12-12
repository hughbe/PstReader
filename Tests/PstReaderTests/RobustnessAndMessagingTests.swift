//
//  RobustnessAndMessagingTests.swift
//
//  Malformed input must throw rather than trap, and the Messaging layer must follow [MS-PST] 2.4 and
//  the calculated-property rules in 2.5.
//

import DataStream
import Foundation
import MAPI
import XCTest
@testable import PstReader

final class RobustnessAndMessagingTests: XCTestCase {
    private func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        return [folder] + (folder.children + folder.searchFolders).flatMap(allFolders)
    }

    private func patched(_ data: Data, at offset: Int, _ bytes: [UInt8]) -> Data {
        var data = data
        data.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        return data
    }

    private func bid(_ value: UInt64) throws -> BID {
        var stream = DataStream(withUnsafeBytes(of: value.littleEndian) { [UInt8]($0) })
        return try BID(dataStream: &stream, type: .unicode)
    }

    // MARK: - NDB

    /// [MS-PST] 2.2.2.5: BREFs point inside the file (ibFileEof). A truncated file must throw.
    func testTruncatedFileThrows() throws {
        let data = try getData(name: "pstreadertests@outlook.com")
        XCTAssertThrowsError(try PstFile(data: data.prefix(1024)))
    }

    /// [MS-PST] 2.2.2.7.7.1: the NBT root must be an NBT page and the BBT root a BBT page.
    func testSwappedBTreeRootsThrow() throws {
        let data = try getData(name: "pstreadertests@outlook.com")
        // Unicode ROOT is at 180; BREFNBT is at +36 and BREFBBT at +52, 16 bytes each.
        let nbt = [UInt8](data[216..<232])
        let bbt = [UInt8](data[232..<248])
        let swapped = patched(patched(data, at: 216, bbt), at: 232, nbt)
        XCTAssertThrowsError(try PstFile(data: swapped))
    }

    /// [MS-PST] 2.2.2.8.3.1: an XBLOCK points to data blocks, so one that points to itself must throw
    /// instead of recursing until the stack overflows.
    func testSelfReferencingXBLOCKThrows() throws {
        let data = try getData(name: "pstreadertests@outlook.com")
        // XBLOCK with BID 250 at 52096: btype, cLevel, cEnt, lcbTotal, then 8-byte BIDs.
        XCTAssertEqual([0x01, 0x01], [UInt8](data[52096..<52098]))
        var good = DataStream(data)
        XCTAssertNoThrow(try NDB(dataStream: &good).readBlocks(dataBid: try bid(250)))

        var bad = DataStream(patched(data, at: 52104, withUnsafeBytes(of: UInt64(250).littleEndian) { [UInt8]($0) }))
        let ndb = try NDB(dataStream: &bad)
        XCTAssertThrowsError(try ndb.readBlocks(dataBid: try bid(250)))
    }

    /// [MS-PST] 2.2.2.8.3.3.2.1: an SIENTRY points to an SLBLOCK, so an SIBLOCK that points to itself
    /// must throw.
    func testSelfReferencingSIBLOCKThrows() throws {
        let data = try getData(name: "pstreadertests@outlook.com")
        // SLBLOCK with BID 1398 at 32128. Make it an SIBLOCK (cLevel 1) whose first SIENTRY's bid
        // (at +8 +8) is 1398.
        XCTAssertEqual([0x02, 0x00], [UInt8](data[32128..<32130]))
        let selfReference = withUnsafeBytes(of: UInt64(1398).littleEndian) { [UInt8]($0) }
        var bad = DataStream(patched(patched(data, at: 32129, [0x01]), at: 32144, selfReference))
        let ndb = try NDB(dataStream: &bad)
        XCTAssertThrowsError(try ndb.readSubNodeBTree(bid: try bid(1398)))
    }

    /// [MS-PST] 2.2.2.2: only the r bit is ignored when looking up a BID; the upper 32 bits of a
    /// Unicode BID still count.
    func testBlockLookupKeepsUpperBIDBits() throws {
        var stream = DataStream(try getData(name: "pstreadertests@outlook.com"))
        let ndb = try NDB(dataStream: &stream)
        XCTAssertNotNil(try ndb.lookupBlock(bid: try bid(4)))
        XCTAssertNotNil(try ndb.lookupBlock(bid: try bid(5)))
        XCTAssertNil(try ndb.lookupBlock(bid: try bid(0x1_0000_0004)))
    }

    // MARK: - LTP

    /// [MS-PST] 2.5: PtypString8 values are in the ANSI code page, not ASCII.
    func testString8UsesCodePage() {
        XCTAssertEqual("Café", LTP.decodeString8([0x43, 0x61, 0x66, 0xE9], codePage: nil))
        XCTAssertEqual("\u{2019}", LTP.decodeString8([0x92], codePage: 1252))
        XCTAssertEqual("Привет", LTP.decodeString8([0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2], codePage: 1251))
        XCTAssertEqual("日本", LTP.decodeString8([0x93, 0xFA, 0x96, 0x7B], codePage: 932))
        // 0x81 is undefined in Windows-1252, so Latin-1 keeps the text.
        XCTAssertEqual("a\u{81}", LTP.decodeString8([0x61, 0x81], codePage: nil))
    }

    /// [MS-PST] 2.3.3.4.2: offsets in a variable-size multi-valued property must stay inside it.
    func testMultiValuedOffsetsAreValidated() throws {
        // Two items, at offsets 12 and 14, in a 16-byte value.
        var good = DataStream([2, 0, 0, 0, 12, 0, 0, 0, 14, 0, 0, 0, 0x41, 0x42, 0x43, 0x44] as [UInt8])
        XCTAssertEqual([[0x41, 0x42], [0x43, 0x44]], try LTP.readMultiValued(dataStream: &good, count: 16) { try $0.readBytes(count: $1) })

        var outOfRange = DataStream([2, 0, 0, 0, 12, 0, 0, 0, 40, 0, 0, 0, 0x41, 0x42, 0x43, 0x44] as [UInt8])
        XCTAssertThrowsError(try LTP.readMultiValued(dataStream: &outOfRange, count: 16) { try $0.readBytes(count: $1) })

        var backwards = DataStream([2, 0, 0, 0, 14, 0, 0, 0, 12, 0, 0, 0, 0x41, 0x42, 0x43, 0x44] as [UInt8])
        XCTAssertThrowsError(try LTP.readMultiValued(dataStream: &backwards, count: 16) { try $0.readBytes(count: $1) })

        var tooManyItems = DataStream([0xFF, 0xFF, 0, 0, 0, 0, 0, 0] as [UInt8])
        XCTAssertThrowsError(try LTP.readMultiValued(dataStream: &tooManyItems, count: 8) { try $0.readBytes(count: $1) })
    }

    /// [MS-PST] 2.3.3.3: a zero-length PtypBinary is stored with a zero HID, but the property exists.
    func testEmptyBinaryIsPresent() throws {
        let pst = try PstFile(data: try getData(name: "aspose_Outlook"))
        let root = try XCTUnwrap(pst.rootFolder)

        var emptyEncodings = 0
        for folder in allFolders(root) where !folder.isSearchFolder {
            for message in try folder.getMessages() {
                for attachment in try message.getMessageDetails().attachments {
                    let details = try attachment.getAttachmentDetails()
                    if let encoding: Data = details.getProperty(id: .tagAttachEncoding), encoding.isEmpty {
                        emptyEncodings += 1
                    }
                }
            }
        }

        XCTAssertGreaterThan(emptyEncodings, 0)
    }

    // MARK: - Messaging

    /// [MS-PST] 2.5.3.1.1: the subject, subject prefix and normalized subject.
    func testSubjectParts() {
        typealias Parts = CalculatedProperties.SubjectParts
        XCTAssertEqual(Parts(prefix: "RE: ", normalizedSubject: "SUB"), Parts(stored: "\u{01}\u{05}RE: SUB"))
        XCTAssertEqual(Parts(prefix: "", normalizedSubject: "Success"), Parts(stored: "\u{01}\u{01}Success"))
        XCTAssertEqual(Parts(prefix: "FW:  ", normalizedSubject: "Hello"), Parts(stored: "FW:  Hello"))
        XCTAssertEqual(Parts(prefix: "", normalizedSubject: "Re 2: x"), Parts(stored: "Re 2: x"))
        XCTAssertEqual(Parts(prefix: "", normalizedSubject: "123: x"), Parts(stored: "123: x"))
        XCTAssertEqual(Parts(prefix: "", normalizedSubject: "ABCD: x"), Parts(stored: "ABCD: x"))
        XCTAssertEqual(Parts(prefix: "", normalizedSubject: ""), Parts(stored: ""))
    }

    /// [MS-PST] 2.5.2.3: PidTagHasAttachments is calculated from mfHasAttach (SPGET_HASATTACH), and
    /// PidTagSubject is returned without its prefix marker (SPGET_SUBJECT).
    func testCalculatedMessageProperties() throws {
        let pst = try PstFile(data: try getData(name: "2k_outlook_qwerty1234"), password: .ignoreProtection)
        let root = try XCTUnwrap(pst.rootFolder)

        var withAttachments = 0
        for folder in allFolders(root) where !folder.isSearchFolder {
            for message in try folder.getMessages() {
                let details = try message.getMessageDetails()
                for candidate in [message, details] {
                    let flagged = candidate.messageFlags?.contains(.hasAttachment) ?? false
                    XCTAssertEqual(flagged, candidate.hasAttachments)
                    XCTAssertFalse(candidate.subject?.unicodeScalars.first?.value == 1)
                    if let subject = candidate.subject {
                        XCTAssertEqual(subject, (candidate.subjectPrefix ?? "") + (candidate.normalizedSubject ?? ""))
                    }
                }

                if details.hasFileAttachments {
                    withAttachments += 1
                    XCTAssertFalse(details.attachments.isEmpty)
                }
            }
        }

        XCTAssertGreaterThan(withAttachments, 0)
    }

    /// [MS-PST] 2.5.3 SPGET_MSGSTATUS: PidTagMessageStatus comes from the contents table, so the
    /// detailed message must keep it.
    func testMessageStatusSurvivesGetMessageDetails() throws {
        let pst = try PstFile(data: try getData(name: "nromanoff@stark-research-labs.com"))
        let root = try XCTUnwrap(pst.rootFolder)

        var checked = 0
        for folder in allFolders(root) where !folder.isSearchFolder {
            for message in try folder.getMessages() {
                guard let status: UInt32 = message.getProperty(id: .tagMessageStatus) else {
                    continue
                }

                XCTAssertEqual(status, try message.getMessageDetails().getProperty(id: .tagMessageStatus))
                checked += 1
            }
        }

        XCTAssertGreaterThan(checked, 0)
    }

    /// [MS-PST] 2.4.8.6.1: search folders are Folder objects listed in the hierarchy table. Their
    /// messages come from the search contents table.
    func testSearchFoldersAreListed() throws {
        let pst = try PstFile(data: try getData(name: "pstreadertests@outlook.com.ost"))
        let root = try XCTUnwrap(pst.rootFolder)
        let searchFolders = allFolders(root).filter(\.isSearchFolder)
        XCTAssertGreaterThanOrEqual(searchFolders.count, 7)
        XCTAssertTrue(root.children.allSatisfy { !$0.isSearchFolder })
        for folder in searchFolders {
            XCTAssertNoThrow(try folder.getMessages())
            XCTAssertTrue(folder.children.isEmpty)
        }
    }

    /// PidTagHtml is in the PidTagInternetCodepage code page, which isn't always UTF-8.
    func testHtmlBodyUsesInternetCodepage() throws {
        let pst = try PstFile(data: try getData(name: "Outlook_enc"), password: .ignoreProtection)
        let root = try XCTUnwrap(pst.rootFolder)

        var checked = 0
        for folder in allFolders(root) where !folder.isSearchFolder {
            for message in try folder.getMessages() {
                let details = try message.getMessageDetails()
                guard let html = details.bodyHtmlString, details.internetCodepage == 1252 else {
                    continue
                }

                XCTAssertTrue(html.lowercased().contains("<html"), String(html.prefix(40)))
                checked += 1
            }
        }

        XCTAssertGreaterThan(checked, 0)
    }
}
