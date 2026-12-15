//
//  IntegrityCheckTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
import XCTest
@testable import PstReader

/// [MS-PST] 2.2.2.6, 2.2.2.7.1 and 2.2.2.8.1: PstReader checks the header's CRCs, the file's size, page CRCs
/// and block trailers, as Outlook does, unless `.skipIntegrityChecks` is given. Outlook 97's MSPST32
/// rejects a file whose header or B-tree pages are damaged, and leaves out an object whose block is.
final class IntegrityCheckTests: XCTestCase {
    /// outlook97_attachments.pst is ANSI. Its ROOT is at 0xA4; the NBT's root page is at 26624.
    private func damaged(_ change: (inout [UInt8]) -> Void) throws -> Data {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        change(&bytes)
        return Data(bytes)
    }

    private func assertThrows<T>(_ expression: @autoclosure () throws -> T, _ matches: (PstReadError) -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard let error = error as? PstReadError, matches(error) else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
        }
    }

    func testIntactFileOpens() throws {
        let pst = try PstFile(data: try getData(name: "outlook97_attachments"))
        XCTAssertNotNil(pst.rootFolder)
    }

    func testDamagedHeaderIsRejected() throws {
        // wVerClient, inside the 471 bytes dwCRCPartial covers.
        let data = try damaged { $0[12] ^= 0x01 }
        assertThrows(try PstFile(data: data)) {
            if case .invalidHeaderCRC = $0 { return true }
            return false
        }
        XCTAssertNotNil(try PstFile(data: data, options: .skipIntegrityChecks).rootFolder)
    }

    func testTruncatedFileIsRejected() throws {
        let data = try damaged { $0.removeLast(4096) }
        assertThrows(try PstFile(data: data)) {
            if case let .fileTruncated(expectedSize, actualSize) = $0 { return expectedSize == 98304 && actualSize == 94208 }
            return false
        }
        XCTAssertNoThrow(try PstFile(data: data, options: .skipIntegrityChecks))
    }

    func testDamagedPageIsRejected() throws {
        // An unused byte of the NBT's root page, which has two 12-byte entries.
        let data = try damaged { $0[26624 + 495] ^= 0x01 }
        assertThrows(try PstFile(data: data)) {
            if case let .invalidPage(bid, offset) = $0 { return bid == 121 && offset == 26624 }
            return false
        }
        XCTAssertNotNil(try PstFile(data: data, options: .skipIntegrityChecks).rootFolder)
    }

    /// [MS-PST] 2.2.2.7.1, 5.5: a page's wSig is the signature of its offset and BID, and MSPST32 refuses a file
    /// with a page whose wSig is wrong. The CRC doesn't cover the trailer, so it still matches.
    func testPageWithTheWrongSignatureIsRejected() throws {
        // An ANSI PAGETRAILER is ptype (1), ptypeRepeat (1), wSig (2), bid (4), dwCRC (4), at 500.
        let data = try damaged { $0[26624 + 502] ^= 0x01 }
        assertThrows(try PstFile(data: data)) {
            if case let .invalidPage(bid, offset) = $0 { return bid == 121 && offset == 26624 }
            return false
        }
        XCTAssertNotNil(try PstFile(data: data, options: .skipIntegrityChecks).rootFolder)
    }

    /// [MS-PST] 2.2.2.8.1, 5.5: a block's wSig is the signature of its offset and BID. As with MSPST32, a block
    /// whose wSig is wrong can't be read.
    func testBlockWithTheWrongSignatureIsCaught() throws {
        let ndb = try PstFile(data: try getData(name: "outlook97_attachments")).nodeDatabase
        let block = try XCTUnwrap(try ndb.block(BID(rawValue: 0x1A8, type: .ansi)))
        // An ANSI BLOCKTRAILER is cb (2), wSig (2), bid (4), dwCRC (4), at the end of the block's 64-byte units.
        let trailer = Int(block.offset) + (block.size + 12 + 63) / 64 * 64 - 12
        let data = try damaged { $0[trailer + 2] ^= 0x01 }

        let inbox = try folder(nid: 0x8082, in: try PstFile(data: data))
        guard case PstReadError.invalidBlock(bid: 0x1A8, offset: 24704) = try XCTUnwrap(inbox.propertiesError) else {
            return XCTFail("Unexpected error: \(String(describing: inbox.propertiesError))")
        }
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: try PstFile(data: data, options: .skipIntegrityChecks)).displayName)
    }

    private func topOfPersonalFolders(_ pst: PstFile) throws -> PstFile.Folder {
        return try XCTUnwrap(try pst.getRootFolder().children.first { $0.displayName == "Top of Personal Folders" })
    }

    private func folder(nid: UInt32, in pst: PstFile) throws -> PstFile.Folder {
        return try XCTUnwrap(try topOfPersonalFolders(pst).children.first { $0.nid.rawValue == nid })
    }

    /// Block 0x1A8, at 24704, is the Inbox's property context (NID 0x8082). As MSPST32 does, the Inbox is still
    /// listed and its message still read; only its stored properties are missing.
    func testFolderWithDamagedBlockKeepsItsSubfoldersAndMessages() throws {
        let intactInbox = try folder(nid: 0x8082, in: try PstFile(data: try getData(name: "outlook97_attachments")))
        XCTAssertNil(intactInbox.propertiesError)

        let inbox = try folder(nid: 0x8082, in: try PstFile(data: try damaged { $0[24704 + 86] ^= 0x5A }))
        guard case PstReadError.invalidBlock(bid: 0x1A8, offset: 24704) = try XCTUnwrap(inbox.propertiesError) else {
            return XCTFail("Unexpected error: \(String(describing: inbox.propertiesError))")
        }
        XCTAssertNil(inbox.displayName)
        XCTAssertNil(inbox.subfoldersError)
        XCTAssertEqual(try intactInbox.getMessages().map(\.nid.rawValue), try inbox.getMessages().map(\.nid.rawValue))
        XCTAssertFalse(try inbox.getMessages().isEmpty)
    }

    /// A change that keeps the heap valid is only caught by the block's CRC: here the Inbox's display name
    /// ("Inbox", at byte 60 of block 0x1A8) becomes "Inbix".
    func testDamagedBlockCRCIsCaught() throws {
        let data = try damaged { $0[24704 + 63] = UInt8(ascii: "i") }
        let inbox = try folder(nid: 0x8082, in: try PstFile(data: data))
        XCTAssertNil(inbox.displayName)
        XCTAssertNotNil(inbox.propertiesError)

        let unchecked = try folder(nid: 0x8082, in: try PstFile(data: data, options: .skipIntegrityChecks))
        XCTAssertEqual("Inbix", unchecked.displayName)
        XCTAssertNil(unchecked.propertiesError)
    }

    /// A block's trailer must give its own BID and size ([MS-PST] 2.2.2.8.1); a CRC-valid trailer for
    /// another block is still rejected. Block 0x1A8's 92 bytes and 12-byte trailer fill 128 bytes, so its
    /// trailer's bid is at 24704 + 120.
    func testBlockTrailerWithAnotherBIDIsRejected() throws {
        let inbox = try folder(nid: 0x8082, in: try PstFile(data: try damaged { $0[24704 + 120] = 0xAC }))
        XCTAssertNotNil(inbox.propertiesError)
        XCTAssertNil(inbox.displayName)
    }

    /// MSPST32 reads the message store (block 0x94, at 30784), the root folder (block 0x3C, at 24256) and the
    /// receive folder table (block 0x80, at 30208) when it logs on, and rejects a file in which any is damaged.
    func testDamagedLogonBlockIsRejected() throws {
        for (bid, offset) in [(UInt64(0x94), 30784), (0x3C, 24256), (0x80, 30208)] {
            let data = try damaged { $0[offset + 10] ^= 0x01 }
            assertThrows(try PstFile(data: data)) {
                if case let .invalidBlock(damagedBid, damagedOffset) = $0 { return damagedBid == bid && damagedOffset == UInt64(offset) }
                return false
            }
            XCTAssertNoThrow(try PstFile(data: data, options: .skipIntegrityChecks))
        }
    }

    /// Message 0x200024 is in the Inbox. Its subnode BTree is block 0x19A (at 24832), and its attachment table
    /// is block 0x194 (at 57024). As MSPST32 does, the message is still read without what they hold.
    private func inboxMessage(_ data: Data) throws -> PstFile.Message {
        let inbox = try folder(nid: 0x8082, in: try PstFile(data: data))
        return try XCTUnwrap(try inbox.getMessages().first { $0.nid.rawValue == 0x200024 }).getMessageDetails()
    }

    func testDamagedAttachmentTableKeepsTheMessage() throws {
        let intact = try inboxMessage(try getData(name: "outlook97_attachments"))
        XCTAssertFalse(intact.attachments.isEmpty)

        let message = try inboxMessage(try damaged { $0[57024 + 10] ^= 0x01 })
        XCTAssertEqual(intact.subject, message.subject)
        XCTAssertEqual(intact.recipients.count, message.recipients.count)
        XCTAssertNil(message.recipientsError)
        XCTAssertNil(message.propertiesError)
        XCTAssertEqual([], message.attachments.map(\.nid.rawValue))
        guard case PstReadError.invalidBlock(bid: 0x194, offset: 57024) = try XCTUnwrap(message.attachmentsError) else {
            return XCTFail("Unexpected error: \(String(describing: message.attachmentsError))")
        }
    }

    func testDamagedSubnodeTreeKeepsTheMessage() throws {
        let intact = try inboxMessage(try getData(name: "outlook97_attachments"))
        let message = try inboxMessage(try damaged { $0[24832 + 10] ^= 0x01 })
        XCTAssertEqual(intact.subject, message.subject)
        XCTAssertEqual([], message.attachments.map(\.nid.rawValue))
        XCTAssertEqual(0, message.recipients.count)
        for error in [message.propertiesError, message.recipientsError, message.attachmentsError] {
            guard case PstReadError.invalidBlock(bid: 0x19A, offset: 24832) = try XCTUnwrap(error) else {
                return XCTFail("Unexpected error: \(String(describing: error))")
            }
        }
    }

    /// Blocks 0xDA to 0xF4 hold the data of the message's second attachment, which is stored in a subnode.
    /// As with MSPST32, damage to one of them loses only that value: the attachment's other properties are
    /// still read. Block 0xDC is at 81856.
    func testDamagedValueLosesOnlyThatValue() throws {
        let intact = try XCTUnwrap(try inboxMessage(try getData(name: "outlook97_attachments")).attachments.dropFirst().first)
        let intactProperties = try intact.getAttachmentDetails().properties.getAllProperties()
        XCTAssertNotNil(intactProperties[0x3701] as Any?)

        let attachment = try XCTUnwrap(try inboxMessage(try damaged { $0[81856 + 10] ^= 0x01 }).attachments.dropFirst().first)
        let details = try attachment.getAttachmentDetails()
        XCTAssertNil(details.propertiesError)
        var unreadable: [UInt16: Error] = [:]
        let properties = details.properties.getAllProperties(unreadable: &unreadable)
        XCTAssertEqual(Set(intactProperties.keys).subtracting([0x3701]), Set(properties.keys))
        XCTAssertEqual([0x3701], Array(unreadable.keys))
        guard case PstReadError.invalidBlock(bid: 0xDC, offset: 81856) = try XCTUnwrap(unreadable[0x3701]) else {
            return XCTFail("Unexpected error: \(String(describing: unreadable[0x3701]))")
        }
        XCTAssertEqual(intact.displayName, details.displayName)
        XCTAssertNil(details.attachDataBinary)
    }

    /// Block 0x8 (at 22656) is the contents table shared by the empty folders. As with MSPST32, which fails to
    /// open those tables with MAPI_E_CORRUPT_DATA, a damaged table is an error even for an empty folder.
    func testDamagedTableOfEmptyFolderIsAnError() throws {
        let pst = try PstFile(data: try damaged { $0[22656 + 10] ^= 0x01 })
        let root = try pst.getRootFolder()
        XCTAssertEqual(0, root.contentCount)
        assertThrows(try root.getMessages()) {
            if case .invalidBlock(bid: 0x8, offset: 22656) = $0 { return true }
            return false
        }

        // The Inbox has its own table, so it still lists its message.
        XCTAssertFalse(try folder(nid: 0x8082, in: pst).getMessages().isEmpty)
    }

    /// The second leaf page of the node BTree (at 26624's child, at 27648) holds NIDs 0x806F to 0x200024. As
    /// with MSPST32, damage to it only loses those nodes: the file opens and the other folders are read.
    func testDamagedLowerPageOnlyLosesWhatIsBelowIt() throws {
        let pst = try PstFile(data: try damaged { $0[27648 + 495] ^= 0x01 })
        let top = try topOfPersonalFolders(pst)
        let inbox = try XCTUnwrap(top.children.first { $0.nid.rawValue == 0x8082 })
        guard case PstReadError.invalidPage(_, 27648) = try XCTUnwrap(inbox.propertiesError) else {
            return XCTFail("Unexpected error: \(String(describing: inbox.propertiesError))")
        }
        XCTAssertEqual("Deleted Items", top.children.first { $0.nid.rawValue == 0x8042 }?.displayName)
    }
}
