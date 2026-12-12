//
//  StructureDamageTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
import XCTest
@testable import PstReader

/// Damage inside a block's structures, as Outlook 97's MSPST32 reads it. Each file is opened with
/// `.skipIntegrityChecks`, as if the block's CRC had been recomputed after the damage, so the damage reaches the
/// structures rather than being caught by the block's trailer.
final class StructureDamageTests: XCTestCase {
    private func damaged(_ name: String = "outlook97_attachments", _ change: (inout [UInt8]) -> Void) throws -> PstFile {
        var bytes = [UInt8](try getData(name: name))
        change(&bytes)
        return try PstFile(data: Data(bytes), options: .skipIntegrityChecks)
    }

    private func folder(nid: UInt32, in pst: PstFile) throws -> PstFile.Folder {
        let top = try XCTUnwrap(try pst.getRootFolder().children.first { $0.displayName == "Top of Personal Folders" })
        return try XCTUnwrap(top.children.first { $0.nid.rawValue == nid })
    }

    private func inboxMessage(_ pst: PstFile) throws -> PstFile.Message {
        return try XCTUnwrap(try folder(nid: 0x8082, in: pst).getMessages().first { $0.nid.rawValue == 0x200024 }).getMessageDetails()
    }

    private func assertError<T>(_ expression: @autoclosure () throws -> T, _ matches: (PstReadError) -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard let error = error as? PstReadError, matches(error) else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
        }
    }

    private func swap(_ bytes: inout [UInt8], at offset: Int, size: Int) {
        let first = Array(bytes[offset..<offset + size])
        bytes.replaceSubrange(offset..<offset + size, with: bytes[offset + size..<offset + 2 * size])
        bytes.replaceSubrange(offset + size..<offset + 2 * size, with: first)
    }

    // MARK: - Property records

    // Block 0x44, at 25408, is Deleted Items' (NID 0x8042) property context. Its records, 8 bytes each, start 20
    // bytes in: 0x3001 (display name), 0x3004 (comment), 0x3602, 0x3603 and 0x360A.

    func testIntactRecords() throws {
        let deletedItems = try folder(nid: 0x8042, in: try PstFile(data: try getData(name: "outlook97_attachments")))
        XCTAssertEqual("Deleted Items", deletedItems.displayName)
        XCTAssertEqual("Deleted Items folder", try deletedItems.properties.getProperty(id: 0x3004) as? String)
    }

    /// MSPST32 finds a record by binary search. With the first two records swapped, such a search for 0x3001
    /// looks at 0x3602, then 0x3004, and gives up; 0x3004 is still found.
    func testRecordOutOfOrderIsLeftOut() throws {
        let deletedItems = try folder(nid: 0x8042, in: try damaged { swap(&$0, at: 25408 + 20, size: 8) })
        XCTAssertNil(deletedItems.displayName)
        XCTAssertEqual("Deleted Items folder", try deletedItems.properties.getProperty(id: 0x3004) as? String)
    }

    /// With 0x3004's record renamed 0x3001, a binary search for 0x3001 finds the first of the two.
    func testRepeatedRecordKeepsTheOneFound() throws {
        let deletedItems = try folder(nid: 0x8042, in: try damaged { $0[25408 + 28] = 0x01; $0[25408 + 29] = 0x30 })
        XCTAssertEqual("Deleted Items", deletedItems.displayName)
        XCTAssertNil(try deletedItems.properties.getProperty(id: 0x3004))
    }

    // MARK: - Tables

    // Block 0x4, at 22528, is the hierarchy table the empty folders share. Its TCINFO is 20 bytes in.

    /// MSPST32 refuses a table with no columns (MAPI_E_CORRUPT_STORE).
    func testTableWithoutColumnsIsAnError() throws {
        let deletedItems = try folder(nid: 0x8042, in: try damaged { $0[22528 + 20 + 1] = 0 })
        guard case PstReadError.invalidColumnCount(cCols: 0) = try XCTUnwrap(deletedItems.subfoldersError) else {
            return XCTFail("Unexpected error: \(String(describing: deletedItems.subfoldersError))")
        }
    }

    /// MSPST32 refuses a table whose row matrix can't be found (MAPI_E_EXTENDED_ERROR), even with no rows.
    func testTableWithoutRowMatrixIsAnError() throws {
        // hnidRows: a HID past the end of the heap.
        let deletedItems = try folder(nid: 0x8042, in: try damaged { $0[22528 + 20 + 14] = 0xE0; $0[22528 + 20 + 15] = 0x01 })
        guard case PstReadError.invalidHid = try XCTUnwrap(deletedItems.subfoldersError) else {
            return XCTFail("Unexpected error: \(String(describing: deletedItems.subfoldersError))")
        }
    }

    /// outlook97_many_messages.pst's Inbox has 600 rows of 60 bytes, in an XBLOCK at 31424 that lists five blocks:
    /// four of 136 rows, padded to 8,180 bytes, and one of 56 rows. With lcbTotal 1,000 bytes too big, the row
    /// matrix has a sixth block, and MSPST32 refuses the table (MAPI_E_CORRUPT_STORE).
    func testRowMatrixOfTheWrongSizeIsAnError() throws {
        let intact = try folder(nid: 0x8082, in: try PstFile(data: try getData(name: "outlook97_many_messages")))
        XCTAssertEqual(600, try intact.getMessages().count)

        let inbox = try folder(nid: 0x8082, in: try damaged("outlook97_many_messages") { bytes in
            let lcbTotal = UInt32(36080 + 1000)
            for i in 0..<4 { bytes[31424 + 4 + i] = UInt8(truncatingIfNeeded: lcbTotal >> (8 * i)) }
        })
        assertError(try inbox.getMessages()) {
            if case .invalidRowMatrixSize = $0 { return true }
            return false
        }
    }

    // MARK: - Data trees

    // Block 0xDA, at 25344, is the XBLOCK of big.bin, the 50,000-byte second attachment of the Inbox's message.

    private func bigAttachment(_ pst: PstFile) throws -> PstFile.Attachment {
        return try XCTUnwrap(try inboxMessage(pst).attachments.dropFirst().first).getAttachmentDetails()
    }

    private func setLcbTotal(_ bytes: inout [UInt8], _ lcbTotal: UInt32) {
        for i in 0..<4 { bytes[25344 + 4 + i] = UInt8(truncatingIfNeeded: lcbTotal >> (8 * i)) }
    }

    /// MSPST32 trusts lcbTotal: a value whose data tree says it's shorter than its blocks is cut short...
    func testDataTreeShorterThanItsBlocksIsCutShort() throws {
        let intact = try XCTUnwrap(try bigAttachment(try PstFile(data: try getData(name: "outlook97_attachments"))).attachDataBinary)
        XCTAssertEqual(50000, intact.count)

        let data = try XCTUnwrap(try bigAttachment(try damaged { setLcbTotal(&$0, 49999) }).attachDataBinary)
        XCTAssertEqual(intact.prefix(49999), data)
    }

    /// ...and one whose data tree says it's longer has zeros after its data.
    func testDataTreeLongerThanItsBlocksIsZeroFilled() throws {
        let intact = try XCTUnwrap(try bigAttachment(try PstFile(data: try getData(name: "outlook97_attachments"))).attachDataBinary)

        let data = try XCTUnwrap(try bigAttachment(try damaged { setLcbTotal(&$0, 51000) }).attachDataBinary)
        XCTAssertEqual(intact, data.prefix(50000))
        XCTAssertEqual(Data(count: 1000), data.suffix(1000))
    }

    /// A data tree with no blocks is an error, as it is for MSPST32.
    func testDataTreeWithoutBlocksIsAnError() throws {
        let attachment = try bigAttachment(try damaged { $0[25344 + 2] = 0; $0[25344 + 3] = 0 })
        var unreadable: [UInt16: Error] = [:]
        _ = attachment.properties.getAllProperties(unreadable: &unreadable)
        guard case PstReadError.invalidCEnt(cEnt: 0) = try XCTUnwrap(unreadable[0x3701]) else {
            return XCTFail("Unexpected error: \(String(describing: unreadable[0x3701]))")
        }
    }

    // MARK: - Subnode BTrees

    /// Block 0x19A, at 24832, is the Inbox message's SLBLOCK: the attachment table (0x671) and three attachments
    /// (0x8025, 0x8045 and 0x8065), 12 bytes each from 4 bytes in. With the first two swapped, a binary search
    /// still finds the attachment table, but not the first attachment.
    func testSubnodeOutOfOrderIsLeftOut() throws {
        let message = try inboxMessage(try damaged { swap(&$0, at: 24832 + 4, size: 12) })
        XCTAssertNil(message.attachmentsError)
        XCTAssertEqual([0x8025, 0x8045, 0x8065], message.attachments.map(\.nid.rawValue))
        assertError(try message.attachments[0].getAttachmentDetails()) {
            if case .noSuchNode(nid: 0x8025) = $0 { return true }
            return false
        }
        XCTAssertNoThrow(try message.attachments[1].getAttachmentDetails())
    }

    // MARK: - Files that crash Outlook 97

    /// outlook97_zero_row_size.pst is outlook97_attachments.pst with the row size of the hierarchy table its empty
    /// folders share (block 0x4) set to 0, and the block's CRC recomputed, so it passes the integrity checks. MSPST32
    /// divides by the row size when it opens the table and crashes (OutlookBugs.md). PstReader must instead report
    /// the table as damaged and read everything else.
    func testZeroRowSizeDoesNotCrash() throws {
        let intact = try PstFile(data: try getData(name: "outlook97_attachments"))
        let pst = try PstFile(data: try getData(name: "outlook97_zero_row_size"))

        func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            [folder] + folder.children.flatMap(allFolders)
        }

        let intactFolders = allFolders(try intact.getRootFolder())
        let folders = allFolders(try pst.getRootFolder())
        XCTAssertEqual(intactFolders.map(\.nid.rawValue), folders.map(\.nid.rawValue))

        var damaged = 0
        for (intactFolder, folder) in zip(intactFolders, folders) {
            XCTAssertNil(folder.propertiesError)
            XCTAssertEqual(intactFolder.displayName, folder.displayName)
            if intactFolder.children.isEmpty {
                // Every folder without subfolders shares the damaged table.
                guard case PstReadError.invalidRgib(b4: _, b2: _, b1: _, bm: 0) = try XCTUnwrap(folder.subfoldersError) else {
                    return XCTFail("Unexpected error: \(String(describing: folder.subfoldersError))")
                }
                damaged += 1
            } else {
                XCTAssertNil(folder.subfoldersError)
            }

            // Messages, recipients and attachments are untouched, and describing them doesn't crash either.
            let intactMessages = try intactFolder.getMessages().map { try $0.getMessageDetails() }
            let messages = try folder.getMessages().map { try $0.getMessageDetails() }
            XCTAssertEqual(intactMessages.map(\.subject), messages.map(\.subject))
            for message in messages {
                XCTAssertNil(message.attachmentsError)
                for attachment in message.attachments {
                    XCTAssertFalse(String(describing: try attachment.getAttachmentDetails()).isEmpty)
                }
                XCTAssertFalse(String(describing: message).isEmpty)
            }
            XCTAssertFalse(String(describing: folder).isEmpty)
        }
        XCTAssertEqual(7, damaged)
    }

    func testBinarySearchReachable() {
        XCTAssertEqual([], binarySearchReachable([UInt16]()))
        XCTAssertEqual([true, true, true, true], binarySearchReachable([1, 2, 3, 4]))
        // A search for 4 looks at 3, then 5; one for 2 looks at 3, then 4.
        XCTAssertEqual([false, false, true, true, true], binarySearchReachable([4, 2, 3, 5, 6]))
        XCTAssertEqual([false, true, true, true], binarySearchReachable([4, 1, 5, 6]))
        // A repeated key is found once.
        XCTAssertEqual([false, true, true, true], binarySearchReachable([1, 1, 2, 3]))
    }
}
