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
        let ndb = try NDB(dataStream: &bad, checksIntegrity: false)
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
        let ndb = try NDB(dataStream: &bad, checksIntegrity: false)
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

    /// A folder whose property context is damaged is still listed, without its stored properties, and its
    /// messages are still read, as Outlook 97's MSPST32 does. Here a byte of the Inbox PC's page map is changed,
    /// so one of its allocations ends past the map.
    func testFolderWithDamagedPropertiesIsStillRead() throws {
        // getData maps the file read-only, so change a copy.
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        // Block 0x1A8 (the Inbox's PC, NID 0x8082) is at 24704; byte 86 is rgibAlloc[2] of its HNPAGEMAP.
        bytes[24704 + 86] ^= 0x5A
        // Checked, the block's CRC already rejects it; this tests the heap's own checks.
        let pst = try PstFile(data: Data(bytes), options: .skipIntegrityChecks)
        let top = try XCTUnwrap(pst.rootFolder?.children.first { $0.displayName == "Top of Personal Folders" })
        let inbox = try XCTUnwrap(top.children.first { $0.nid.rawValue == 0x8082 })
        XCTAssertNil(inbox.displayName)
        guard case PstReadError.invalidHid = try XCTUnwrap(inbox.propertiesError) else {
            return XCTFail("Unexpected error: \(String(describing: inbox.propertiesError))")
        }
        XCTAssertFalse(try inbox.getMessages().isEmpty)
    }

    /// A folder whose hierarchy table is damaged is still read, without subfolders, and its parent and
    /// siblings are unaffected. Block 0x1AC, at 56128, is the hierarchy table of "Top of Personal Folders".
    func testFolderWithDamagedHierarchyTableIsStillRead() throws {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        bytes[56128 + 10] ^= 0x01
        let pst = try PstFile(data: Data(bytes))
        let root = try XCTUnwrap(pst.rootFolder)
        XCTAssertNil(root.subfoldersError)
        XCTAssertTrue(root.children.contains { $0.displayName == "Search Root" })
        let top = try XCTUnwrap(root.children.first { $0.displayName == "Top of Personal Folders" })
        guard case PstReadError.invalidBlock(bid: 0x1AC, offset: UInt64(56128)) = try XCTUnwrap(top.subfoldersError) else {
            return XCTFail("Unexpected error: \(String(describing: top.subfoldersError))")
        }
        XCTAssertEqual([], top.children.map(\.displayName))
    }

    /// A damaged hierarchy table is an error even for a folder that says it has no subfolders, as with
    /// Outlook 97's MSPST32. In this file the leaf folders' empty hierarchy tables share block 0x4, at 22528;
    /// byte 17 is in its HN's page map.
    func testDamagedHierarchyTableOfFolderWithoutSubfoldersIsAnError() throws {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        bytes[22528 + 17] ^= 0x5A
        let pst = try PstFile(data: Data(bytes))
        let top = try XCTUnwrap(pst.rootFolder?.children.first { $0.displayName == "Top of Personal Folders" })
        let inbox = try XCTUnwrap(top.children.first { $0.displayName == "Inbox" })
        XCTAssertEqual(false, inbox.subfolders)
        guard case PstReadError.invalidBlock(bid: 0x4, offset: 22528) = try XCTUnwrap(inbox.subfoldersError) else {
            return XCTFail("Unexpected error: \(String(describing: inbox.subfoldersError))")
        }
        XCTAssertEqual([], inbox.children.map(\.displayName))
        XCTAssertFalse(try inbox.getMessages().isEmpty)
    }

    /// Later versions of Outlook write some search folders' contents tables as 0xAC tables, which MS-PST
    /// reserves but doesn't describe (libpff's "ac table"). Outlook 97's MSPST32 can't read them either.
    /// The rows must agree with the messages' own properties.
    func testSearchContentsTableWithMoreColumnsThanTCINFOHolds() throws {
        let pst = try PstFile(data: try getData(name: "aspose_Outlook"))
        let folder = try pst.getFolder(nid: NID(rawValue: 0x723))
        XCTAssertTrue(folder.isSearchFolder)
        let messages = try folder.getMessages()
        XCTAssertEqual(17, messages.count)
        XCTAssertEqual(17, folder.contentCount)
        for message in messages {
            let details = try message.getMessageDetails()
            XCTAssertEqual(details.subject, message.subject)
            XCTAssertEqual(details.messageClass, message.messageClass)
            XCTAssertEqual(details.messageDeliveryTime, message.messageDeliveryTime)
        }
        XCTAssertEqual(["LocalFreebusy", "message 1", "message 2"], messages.prefix(3).map { $0.subject ?? "" })

        // An empty one.
        let empty = try PstFile(data: try getData(name: "Personal Folders")).getFolder(nid: NID(rawValue: 0x723))
        XCTAssertEqual(0, try empty.getMessages().count)
    }

    /// Outlook 2007's MSPST32 adds a search folder, All Messages (0x723), to every file, with an 0xAC contents table.
    /// Each column with variable-size values keeps them in a subnode whose heap has the signature 0xA5, and a value
    /// too large for that heap is in a subnode of that subnode: the 3,302-byte PidTagDisplayTo of three of
    /// outlook2007_deleted_details's messages.
    func testOutlook2007AllMessagesFolder() throws {
        for version in ["2007", "2007unicode"] {
            let pst = try PstFile(data: try getData(name: "outlook\(version)_deleted_details"))
            let folder = try pst.getFolder(nid: NID(rawValue: 0x723))
            XCTAssertTrue(folder.isSearchFolder, version)
            XCTAssertEqual("All Messages", folder.displayName, version)
            let messages = try folder.getMessages()
            XCTAssertEqual(4, messages.count, version)
            for message in messages {
                let details = try message.getMessageDetails()
                XCTAssertEqual(details.subject, message.subject, version)
                XCTAssertEqual(details.displayTo, message.displayTo, version)
            }
            XCTAssertEqual([3302, 3302, 3302], messages.compactMap(\.displayTo).map(\.count).filter { $0 > 255 }, version)
        }
    }

    /// [MS-PST] 2.5.3 SPGET_MSGSTATUS: PidTagMessageStatus comes from the contents table, so the
    /// detailed message must keep it.
    func testMessageStatusSurvivesGetMessageDetails() throws {
        let pst = try PstFile(data: try getData(name: "nromanoff@stark-research-labs.com"))
        let root = try XCTUnwrap(pst.rootFolder)

        var checked = 0
        for folder in allFolders(root) where !folder.isSearchFolder {
            for message in try folder.getMessages() {
                guard let status: Int32 = message.getProperty(id: .tagMessageStatus) else {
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

    /// PidTagHtml is in the PidTagInternetCodepage code page, which isn't always UTF-8. SwiftMAPI's htmlBody decodes it.
    func testHtmlBodyUsesInternetCodepage() throws {
        let pst = try PstFile(data: try getData(name: "Outlook_enc"), password: .ignoreProtection)
        let root = try XCTUnwrap(pst.rootFolder)

        var checked = 0
        for folder in allFolders(root) where !folder.isSearchFolder {
            for message in try folder.getMessages() {
                let details = try message.getMessageDetails()
                guard details.bodyHtml != nil, let html = details.htmlBody, details.internetCodepage == 1252 else {
                    continue
                }

                XCTAssertTrue(html.lowercased().contains("<html"), String(html.prefix(40)))
                checked += 1
            }
        }

        XCTAssertGreaterThan(checked, 0)
    }
}
