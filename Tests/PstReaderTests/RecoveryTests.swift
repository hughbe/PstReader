//
//  RecoveryTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import XCTest
@testable import PstReader

/// `.recover` reads past damage the default rejects, and lists what it read past in `problems`. Each test damages
/// outlook97_attachments.pst, without recomputing any CRCs: recovery reads blocks and pages with wrong CRCs as they
/// are, so each test also shows the block or page's `readAnyway` problem.
final class RecoveryTests: XCTestCase {
    private func damaged(_ change: (inout [UInt8]) -> Void) throws -> Data {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        change(&bytes)
        return Data(bytes)
    }

    private func topFolders(_ pst: PstFile) throws -> [PstFile.Folder] {
        return try XCTUnwrap(try pst.getRootFolder().children.first { $0.displayName == "Top of Personal Folders" }).children
    }

    private func folder(nid: UInt32, in pst: PstFile) throws -> PstFile.Folder {
        return try XCTUnwrap(try topFolders(pst).first { $0.nid.rawValue == nid })
    }

    private func assertProblem(_ pst: PstFile, _ error: PstReadError, _ recovery: ReadProblem.Recovery, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(pst.problems.contains(ReadProblem(error: error, recovery: recovery)), "Problems: \(pst.problems)", file: file, line: line)
    }

    /// Reads every folder, message, recipient and attachment, and every value of each.
    private func readEverything(_ pst: PstFile) throws {
        var unreadable: [UInt16: Error] = [:]
        func visit(_ folder: PstFile.Folder) throws {
            _ = folder.properties.getAllProperties(unreadable: &unreadable)
            for message in (try? folder.getMessages()) ?? [] {
                guard let message = try? message.getMessageDetails() else { continue }
                _ = message.properties.getAllProperties(unreadable: &unreadable)
                for attachment in message.attachments {
                    _ = try? attachment.getAttachmentDetails().properties.getAllProperties(unreadable: &unreadable)
                }
            }
            for child in folder.children {
                try visit(child)
            }
        }
        try visit(try pst.getRootFolder())
    }

    func testIntactFilesHaveNoProblems() throws {
        for name in ["outlook97_attachments", "outlook97_folders", "outlook97_many_messages"] {
            let pst = try PstFile(data: try getData(name: name), options: .recover)
            try readEverything(pst)
            XCTAssertEqual([], pst.problems, name)
        }
    }

    /// Deleted Items' comment, "Deleted Items folder", is 73 bytes into its property context's block at 25408.
    /// With one byte changed the block's CRC is wrong: by default its properties are lost; recovery reads them,
    /// including the damaged byte.
    func testDamagedBlockIsReadAnyway() throws {
        let data = try damaged { $0[25408 + 73] = UInt8(ascii: "d") }
        XCTAssertNotNil(try folder(nid: 0x8042, in: try PstFile(data: data)).propertiesError)

        let pst = try PstFile(data: data, options: .recover)
        let deletedItems = try folder(nid: 0x8042, in: pst)
        XCTAssertNil(deletedItems.propertiesError)
        XCTAssertEqual("deleted Items folder", try deletedItems.properties.getProperty(id: 0x3004) as? String)
        XCTAssertTrue(pst.problems.contains { if case .invalidBlock = $0.error { return $0.recovery == .readAnyway }; return false })
    }

    /// With Deleted Items' first two property records swapped (StructureDamageTests), a binary search can't find
    /// its display name. Recovery finds it.
    func testRecordOutOfOrderIsFound() throws {
        let data = try damaged { bytes in
            let first = Array(bytes[25428..<25436])
            bytes.replaceSubrange(25428..<25436, with: bytes[25436..<25444])
            bytes.replaceSubrange(25436..<25444, with: first)
        }
        let pst = try PstFile(data: data, options: .recover)
        XCTAssertEqual("Deleted Items", try folder(nid: 0x8042, in: pst).displayName)
        assertProblem(pst, .entryOutOfOrder(key: 0x3001), .searchedEveryEntry)
    }

    /// The NBT's root page, at 26624, has two entries: keys 0x21 and 0x806F. With the second key 0x10, a binary
    /// search for 0x21 goes to the second child and misses, so by default the file can't be opened. Recovery
    /// searches every entry.
    func testNodeOutOfOrderIsFound() throws {
        let data = try damaged { $0[26624 + 12] = 0x10; $0[26624 + 13] = 0x00 }
        XCTAssertThrowsError(try PstFile(data: data))

        let pst = try PstFile(data: data, options: .recover)
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
        assertProblem(pst, .entryOutOfOrder(key: 0x21), .searchedEveryEntry)
    }

    /// The NBT leaf page at 21504 holds 16-byte entries. With cbEnt 12 its entries would be misread, so by default
    /// the file can't be opened; recovery reads them at 16 bytes.
    func testPageWithWrongEntrySizeUsesTheRequiredSize() throws {
        let data = try damaged { $0[21504 + 498] = 12 }
        XCTAssertThrowsError(try PstFile(data: data))

        let pst = try PstFile(data: data, options: .recover)
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
        assertProblem(pst, .invalidCbEnt(cbEnt: 12), .usedRequiredSize)
    }

    /// The root folder's property context (block at 24256) has a BTH header 12 bytes in. With cbKey 4 instead of
    /// 2 every record would be misread, so by default the root's properties are lost; recovery reads them at the
    /// sizes MS-PST requires.
    func testPropertyContextWithWrongKeySizeUsesTheRequiredSize() throws {
        let data = try damaged { $0[24256 + 13] = 0x04 }
        XCTAssertNotNil(try PstFile(data: data, options: .skipIntegrityChecks).getRootFolder().propertiesError)

        let pst = try PstFile(data: data, options: .recover)
        let root = try pst.getRootFolder()
        XCTAssertNil(root.propertiesError)
        XCTAssertEqual(try PstFile(data: try getData(name: "outlook97_attachments")).getRootFolder().properties.propertyIds, root.properties.propertyIds)
        assertProblem(pst, .invalidCbKey(cbKey: 4), .usedRequiredSize)
    }

    /// Opening a file reads the message store in full, as Outlook does, so a damaged one (here its heap's
    /// bClientSig, 3 bytes into the block at 30784) refuses the file by default. Recovery opens it, and the
    /// folders still read.
    func testDamagedMessageStoreStillOpens() throws {
        let data = try damaged { $0[30784 + 3] = 0x7C }
        XCTAssertThrowsError(try PstFile(data: data))

        let pst = try PstFile(data: data, options: .recover)
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
    }

    /// Top of Personal Folders' hierarchy table (block at 56128) has 22-byte rows from 114 bytes in, each ending
    /// in a 1-byte cell existence bitmap whose top bit is the PidTagLtpRowId column's. With the Inbox row's (the
    /// second) bit cleared, the row names no folder, so by default the Inbox isn't listed. Recovery takes it from
    /// the row index.
    func testRowWithoutRowIDUsesTheRowIndexKey() throws {
        let data = try damaged { $0[56128 + 136 + 21] &= 0x7F }
        XCTAssertFalse(try topFolders(try PstFile(data: data, options: .skipIntegrityChecks)).contains { $0.nid.rawValue == 0x8082 })

        let pst = try PstFile(data: data, options: .recover)
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
        assertProblem(pst, .missingRowID(dwRowID: 0x8082), .usedRowIndexKey)
    }

    /// The big attachment's data tree (its XBLOCK at 25344) holds 50,000 bytes. With lcbTotal 1 MiB, the default
    /// fails the value; recovery returns the blocks' 50,000 bytes as they are.
    func testWrongLcbTotalReadsEveryBlock() throws {
        let data = try damaged { bytes in
            let lcbTotal: UInt32 = 1 << 20
            for i in 0..<4 { bytes[25344 + 4 + i] = UInt8(truncatingIfNeeded: lcbTotal >> (8 * i)) }
        }
        func bigAttachment(_ pst: PstFile) throws -> PstFile.Attachment {
            let inbox = try folder(nid: 0x8082, in: pst)
            let message = try XCTUnwrap(try inbox.getMessages().first).getMessageDetails()
            return try XCTUnwrap(message.attachments.dropFirst().first).getAttachmentDetails()
        }
        let intact = try XCTUnwrap(try bigAttachment(try PstFile(data: try getData(name: "outlook97_attachments"))).attachDataBinary)

        let pst = try PstFile(data: data, options: .recover)
        XCTAssertEqual(intact, try bigAttachment(pst).attachDataBinary)
        assertProblem(pst, .invalidLcbTotal(lcbTotal: 1 << 20, capacity: 57260), .readEveryBlock)
    }
}
