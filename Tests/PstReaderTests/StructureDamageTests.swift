//
//  StructureDamageTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import DataStream
import Foundation
import MAPI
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
    /// four of 136 rows, padded to 8,180 bytes, and one of 56 rows. MSPST32 reads the bytes lcbTotal adds as more of
    /// the last block. With lcbTotal 1,000 bytes too big, the last block ends in part of a row, and every version
    /// refuses the table (MAPI_E_CORRUPT_STORE). With it 1,020 bytes too big, the 17 rows of zeros have no
    /// PidTagLtpRowId, and every version gives the 600 messages (versions.py's row_matrix_lcb_total_part_row and
    /// row_matrix_lcb_total_whole_rows).
    func testRowMatrixWhoseLcbTotalIsTooBig() throws {
        func inbox(lcbTotal: UInt32) throws -> PstFile.Folder {
            return try folder(nid: 0x8082, in: try damaged("outlook97_many_messages") { bytes in
                for i in 0..<4 { bytes[31424 + 4 + i] = UInt8(truncatingIfNeeded: lcbTotal >> (8 * i)) }
            })
        }
        let intact = try folder(nid: 0x8082, in: try PstFile(data: try getData(name: "outlook97_many_messages")))
        XCTAssertEqual(600, try intact.getMessages().count)

        assertError(try inbox(lcbTotal: 36080 + 1000).getMessages()) {
            if case .invalidRowMatrixRemainder(size: 3360 + 1000, rowSize: 60) = $0 { return true }
            return false
        }
        XCTAssertEqual(600, try inbox(lcbTotal: 36080 + 1020).getMessages().count)
    }

    /// [MS-PST] 2.3.4.4: "Each block except the last one MUST have a size of 8192 bytes". The Inbox's first
    /// row-matrix block, 0x1120 at 92,352, holds 136 rows of 60 bytes (8,160 bytes) padded to 8,180. With its size
    /// 8,160 in its BBT entry (at 103,556) and its trailer, and the XBLOCK's lcbTotal 20 bytes smaller, the rows
    /// still fit, but MSPST32 refuses the table (MAPI_E_CORRUPT_STORE). With `.recover`, the rows are read and the
    /// problem is listed.
    func testRowMatrixBlockThatIsNotFullIsAnError() throws {
        let damage: (inout [UInt8]) -> Void = { bytes in
            for offset in [103556 + 8, 92352 + 8192 - 12] {
                bytes[offset] = 0xE0
                bytes[offset + 1] = 0x1F
            }
            bytes[31424 + 4] = 0xDC
        }
        let inbox = try folder(nid: 0x8082, in: try damaged("outlook97_many_messages", damage))
        assertError(try inbox.getMessages()) {
            if case .rowMatrixBlockNotFull(block: 0, size: 8160) = $0 { return true }
            return false
        }

        var bytes = [UInt8](try getData(name: "outlook97_many_messages"))
        damage(&bytes)
        let pst = try PstFile(data: Data(bytes), options: [.skipIntegrityChecks, .recover])
        XCTAssertEqual(600, try folder(nid: 0x8082, in: pst).getMessages().count)
        XCTAssertTrue(pst.problems.contains(ReadProblem(error: .rowMatrixBlockNotFull(block: 0, size: 8160), recovery: .ignored)), "Problems: \(pst.problems)")

        // FileCheck also reports the CRCs the damage leaves wrong.
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.rowMatrixBlockNotFull(block: 0, size: 8160)), at: .node(NID(rawValue: 0x808E)))), "\(problems)")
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

    /// The attachment's XBLOCK, at 25,344, lists 7 data blocks; its sixth entry, 28 bytes in, is 0xF4. With it
    /// naming block 0x3C, the root folder's 62-byte property context at 24,256, MSPST32 still copies the seventh
    /// block to where it would start if the others were full, at 6 × 8,180 bytes, and leaves the rest of the sixth
    /// block's place unfilled (OutlookBugs.md). PstReader reads the blocks into the same places, with zeros in the gap.
    func testDataBlockShorterThanTheOthersLeavesAGap() throws {
        let original = [UInt8](try getData(name: "outlook97_attachments"))
        let intact = try XCTUnwrap(try bigAttachment(try PstFile(data: Data(original))).attachDataBinary)

        let attachment = try bigAttachment(try damaged { $0[25344 + 28] = 0x3C })
        let data = try XCTUnwrap(attachment.attachDataBinary)
        XCTAssertEqual(50000, data.count)
        XCTAssertEqual(intact.prefix(40900), data.prefix(40900))
        XCTAssertEqual(Data(original[24256..<24318]), data[40900..<40962])
        XCTAssertEqual(Data(count: 8180 - 62), data[40962..<49080])
        XCTAssertEqual(intact.suffix(920), data.suffix(920))

        // The value's location says where the zeros are.
        let location = try XCTUnwrap(try attachment.properties.location(id: 0x3701))
        XCTAssertEqual([40962..<49080], location.zeros)
        XCTAssertEqual([8180, 8180, 8180, 8180, 8180, 62, 920], location.spans.map(\.range.count))
        XCTAssertEqual(24256, location.spans[5].fileRange?.lowerBound)
    }

    /// An lcbTotal more than the tree's 7 blocks could hold (7 × 8,180 = 57,260 bytes) is an error, not
    /// gigabytes of zeros. MSPST32 still tries to return it. The differential fuzzer found that 0xFFFFFFFE here
    /// made PstReader run for minutes.
    func testDataTreeLongerThanItsBlocksCouldHoldIsAnError() throws {
        let full = try XCTUnwrap(try bigAttachment(try damaged { setLcbTotal(&$0, 57260) }).attachDataBinary)
        XCTAssertEqual(57260, full.count)

        for lcbTotal: UInt32 in [57261, 1 << 20, 0xFFFF_FFFE] {
            let attachment = try bigAttachment(try damaged { setLcbTotal(&$0, lcbTotal) })
            var unreadable: [UInt16: Error] = [:]
            _ = attachment.properties.getAllProperties(unreadable: &unreadable)
            guard case PstReadError.invalidLcbTotal(lcbTotal: lcbTotal, capacity: 57260) = try XCTUnwrap(unreadable[0x3701]) else {
                return XCTFail("Unexpected error for \(lcbTotal): \(String(describing: unreadable[0x3701]))")
            }
        }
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

    // MARK: - Damage with matching CRCs

    /// The sample `name`, outlook97_attachments.pst unless given, with `change` made, then the CRCs of the ANSI
    /// blocks at `blocks` (offset, cb) and the pages at `pages` recomputed, as if Outlook had written the damage. It
    /// gets past the integrity checks, so the file is read with the default options.
    private func rewritten(_ name: String = "outlook97_attachments", blocks: [(ib: Int, cb: Int)] = [], pages: [Int] = [], _ change: (inout [UInt8]) -> Void) throws -> Data {
        var bytes = [UInt8](try getData(name: name))
        change(&bytes)
        func store(_ crc: UInt32, at offset: Int) {
            for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: crc >> (8 * i)) }
        }
        for (ib, cb) in blocks {
            // [MS-PST] 2.2.2.8.1: an ANSI block is padded to a multiple of 64 bytes, with its 12-byte trailer
            // (cb, wSig, bid, dwCRC) at the end.
            let size = (cb + 12 + 63) / 64 * 64
            store(bytes[ib..<ib + cb].withUnsafeBytes { CRC32.compute($0) }, at: ib + size - 4)
        }
        for offset in pages {
            // [MS-PST] 2.2.2.7.1: an ANSI page's CRC covers its first 500 bytes, and is its last 4.
            store(bytes[offset..<offset + 500].withUnsafeBytes { CRC32.compute($0) }, at: offset + 508)
        }
        return Data(bytes)
    }

    // The message store's (NID 0x21) data block is at 30784 and holds 336 bytes. The receive folder table's (NID
    // 0x62B) is at 30208 and holds 202. Both are unencrypted heaps: bClientSig, 3 bytes in, is 0xBC for a PC and
    // 0x7C for a TC.

    func testIntactFileOpens() throws {
        // Recomputing the CRCs of intact blocks changes nothing.
        XCTAssertNoThrow(try PstFile(data: try rewritten(blocks: [(30784, 336), (30208, 202)], pages: [21504]) { _ in }))
    }

    /// MSPST32 reads the message store when it logs on (ConfigureMsgService fails), so a file whose store's heap
    /// is damaged is refused, even though its blocks are intact.
    func testDamagedMessageStoreRefusesTheFile() throws {
        let data = try rewritten(blocks: [(30784, 336)]) { $0[30784 + 3] = 0x7C }
        XCTAssertThrowsError(try PstFile(data: data))
        XCTAssertNoThrow(try PstFile(data: data, options: .skipIntegrityChecks))
    }

    /// MSPST32 reads the receive folder table when it logs on (OpenMsgStore fails).
    func testDamagedReceiveFolderTableRefusesTheFile() throws {
        let data = try rewritten(blocks: [(30208, 202)]) { $0[30208 + 3] = 0xBC }
        XCTAssertThrowsError(try PstFile(data: data))
        XCTAssertNoThrow(try PstFile(data: data, options: .skipIntegrityChecks))
    }

    /// Where the receive folder table's TCINFO and row index header are, in its block.
    private func receiveFolderTableLayout() throws -> (tcInfo: Int, rowIndex: Int, records: Int) {
        let pst = try PstFile(data: try getData(name: "outlook97_attachments"))
        let table = try TableContext(pst.nodeDatabase, nid: NID(rawValue: 0x62B))
        var header = DataStream(try table.heap.data(table.tcInfo.hidRowIndex))
        let records = try table.heap.range(of: try BTHHEADER(dataStream: &header, type: .ansi).hidRoot).bytes.lowerBound
        return (try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes.lowerBound, try table.heap.range(of: table.tcInfo.hidRowIndex).bytes.lowerBound, records)
    }

    /// Outlook 97's, 2002's and 2003's MSPST32 read the receive folder table's rows in row matrix order when they
    /// log on, so they open a file whose table's row index has a damaged hidRoot or damaged records. The check
    /// still reports the row index.
    func testReceiveFolderTableRowIndexIsNotRead() throws {
        let layout = try receiveFolderTableLayout()
        // An ANSI HID: hidType 21 isn't an HID.
        let root = try rewritten(blocks: [(30208, 202)]) { $0.replaceSubrange(30208 + layout.rowIndex + 4 ..< 30208 + layout.rowIndex + 8, with: [0xD5, 0x84, 0x82, 0x9D]) }
        XCTAssertNoThrow(try PstFile(data: root))
        XCTAssertTrue(try FileCheck(data: root).problems.contains { $0.location == .node(NID(rawValue: 0x62B)) })
        // An ANSI row index record is dwRowID (4 bytes) then dwRowIndex (2): this one names a row past the matrix.
        let record = try rewritten(blocks: [(30208, 202)]) { $0.replaceSubrange(30208 + layout.records + 4 ..< 30208 + layout.records + 6, with: [0xFF, 0x7F]) }
        XCTAssertNoThrow(try PstFile(data: record))
        XCTAssertTrue(try FileCheck(data: record).problems.contains { $0.location == .node(NID(rawValue: 0x62B)) })
    }

    /// Outlook 2003's MSPST32 checks the receive folder table's row index bType, cbKey and cbEnt when it logs on,
    /// but not its bIdxLevels, and reads no header when hidRowIndex is 0.
    func testReceiveFolderTableRowIndexHeader() throws {
        let layout = try receiveFolderTableLayout()
        func changed(_ offset: Int, _ new: [UInt8]) throws -> Data {
            return try rewritten(blocks: [(30208, 202)]) { $0.replaceSubrange(30208 + offset ..< 30208 + offset + new.count, with: new) }
        }
        assertError(try PstFile(data: try changed(layout.rowIndex, [0]))) {
            if case .invalidBtype(btype: 0) = $0 { return true }
            return false
        }
        assertError(try PstFile(data: try changed(layout.rowIndex + 1, [2]))) {
            if case .invalidCbKey(cbKey: 2) = $0 { return true }
            return false
        }
        assertError(try PstFile(data: try changed(layout.rowIndex + 2, [4]))) {
            if case .invalidCbEnt(cbEnt: 4) = $0 { return true }
            return false
        }
        XCTAssertNoThrow(try PstFile(data: try changed(layout.rowIndex + 3, [1])))
        // An ANSI TCINFO's hidRowIndex follows bType, cCols and rgib, 10 bytes in.
        XCTAssertNoThrow(try PstFile(data: try changed(layout.tcInfo + 10, [0, 0, 0, 0])))
    }

    /// Outlook 97's to 2003's MSPST32 refuse a file whose receive folder table has no PidTagMessageClass column of
    /// the file's string type, or no column 0x66050003, with MAPI_E_EXTENDED_ERROR. Other columns may have any type.
    func testReceiveFolderTableColumnsAreRequired() throws {
        let layout = try receiveFolderTableLayout()
        // The columns follow the 22-byte TCINFO header, 8 bytes each: the tag's type, then its ID, then ibData,
        // cbData and iBit. They're PidTagMessageClass (0x001A001E), 0x66050003, PidTagLtpRowId and PidTagLtpRowVer.
        func retyped(_ column: Int, _ type: UInt16) throws -> Data {
            let offset = 30208 + layout.tcInfo + 22 + 8 * column
            return try rewritten(blocks: [(30208, 202)]) { $0.replaceSubrange(offset ..< offset + 2, with: [UInt8(type & 0xFF), UInt8(type >> 8)]) }
        }
        for (column, type, tag) in [(0, UInt16(0x0102), UInt32(0x001A001E)), (0, 0x001F, 0x001A001E), (1, 0x0002, 0x66050003), (1, 0x0001, 0x66050003)] {
            let data = try retyped(column, type)
            assertError(try PstFile(data: data)) {
                if case .missingColumn(nid: 0x62B, tag: tag) = $0 { return true }
                return false
            }
            XCTAssertNoThrow(try PstFile(data: data, options: .recover))
            let id = UInt16(tag >> 16)
            XCTAssertTrue(try FileCheck(data: data).problems.contains(FileCheck.Problem(.wrongColumnType(expected: UInt16(tag & 0xFFFF), actual: type), at: .node(NID(rawValue: 0x62B)), property: id)))
        }
        XCTAssertNoThrow(try PstFile(data: try retyped(2, 0x0001)))
    }

    /// Every version's MSPST32, from Outlook 97 to 2007, refuses a file whose receive folder table has a row without
    /// a PidTagMessageClass cell, with MAPI_E_NOT_FOUND as it logs on. It reads a row without its other cells.
    func testReceiveFolderRowWithoutMessageClassIsRefused() throws {
        // Outlook 2007's receive folder table is in an unencoded block at 40960, whose first row's cell existence
        // block is at 41074, with a bit for each of its four columns: 0xF0. Each change comes with the block's CRC.
        func changed(_ ceb: UInt8, crc: [UInt8]) throws -> Data {
            var bytes = [UInt8](try getData(name: "outlook2007_deleted"))
            bytes[41074] = ceb
            bytes.replaceSubrange(41212 ..< 41216, with: crc)
            return Data(bytes)
        }
        // Without the bit for PidTagMessageClass (iBit 3).
        let data = try changed(0xE0, crc: [0xB3, 0xF4, 0xE5, 0x4A])
        XCTAssertThrowsError(try PstFile(data: data)) {
            XCTAssertEqual(.missingCell(nid: 0x62B, row: 0, tag: 0x001A001E), $0 as? PstReadError)
        }
        XCTAssertNoThrow(try PstFile(data: data, options: .recover))
        XCTAssertTrue(try FileCheck(data: data).problems.contains {
            $0.location == .node(NID(rawValue: 0x62B)) && $0.kind == .invalid(.missingCell(nid: 0x62B, row: 0, tag: 0x001A001E))
        })
    }

    /// Outlook 97's to 2003's MSPST32 refuse a PST whose message store doesn't store PidTagPstPassword as a
    /// PtypInteger32, with MAPI_E_LOGON_FAILED. MS-PST doesn't require the property.
    func testStoreWithoutPasswordIsRefused() throws {
        let file = try PstFile(data: try getData(name: "outlook97_attachments"))
        let holder = try XCTUnwrap(try XCTUnwrap(file.messageStore).properties.location(id: 0x67FF)?.holder)
        let block = try XCTUnwrap(try file.nodeDatabase.block(holder.bid))
        let start = Int(block.offset) + holder.range.lowerBound
        // A PC record is wPropId (2), wPropType (2) and dwValueHnid (4): this stores the password as 0x67FE, or as
        // a PtypInteger16.
        for (offset, new, problem) in [(0, [UInt8(0xFE), 0x67], FileCheck.Kind.missingProperty), (2, [0x02, 0x00], .wrongPropertyType(expected: 0x0003, actual: 0x0002))] {
            let data = try rewritten(blocks: [(Int(block.offset), block.size)]) { $0.replaceSubrange(start + offset ..< start + offset + 2, with: new) }
            assertError(try PstFile(data: data)) {
                if case .missingProperty(property: .tagPstPassword) = $0 { return true }
                return false
            }
            XCTAssertNoThrow(try PstFile(data: data, options: .recover))
            XCTAssertTrue(try FileCheck(data: data).problems.contains(FileCheck.Problem(problem, at: .node(NID.SpecialInternal.messageStore), property: 0x67FF)))
        }
    }

    /// Outlook 2003's MSPST32 reads the Name-to-ID-Map as it logs on, and refuses a file whose map doesn't store
    /// PidTagNameidBucketCount as a PtypInteger32 from 1 to 0x1000, or its GUID, entry and string streams as
    /// PtypBinary values it can read (OutlookVersions.md). It doesn't read the hash buckets. Outlook 97 to 2002 open
    /// all of these files.
    func testNameToIdMapIsReadWhenOpening() throws {
        let name = "outlook97_named_properties"
        let file = try PstFile(data: try getData(name: name))
        let properties = try PropertyContext.read(file.nodeDatabase, nid: NamedPropertyMap.nid).properties
        // A PC record is wPropId (2), wPropType (2) and dwValueHnid (4).
        func changed(_ id: UInt16, at offset: Int, _ new: [UInt8]) throws -> Data {
            let holder = try XCTUnwrap(try properties.location(id: id)?.holder)
            let block = try XCTUnwrap(try file.nodeDatabase.block(holder.bid))
            let start = Int(block.offset) + holder.range.lowerBound + offset
            return try rewritten(name, blocks: [(Int(block.offset), block.size)]) { $0.replaceSubrange(start ..< start + new.count, with: new) }
        }
        let hid = [UInt8(0xE0), 0x7F, 0x00, 0x00]
        let refused: [(Data, (PstReadError) -> Bool, FileCheck.Problem)] = [
            (try changed(0x0001, at: 0, [0x05, 0x00]), { $0 == .missingProperty(property: .tagNameidBucketCount) },
             FileCheck.Problem(.missingProperty, at: .node(NamedPropertyMap.nid), property: 0x0001)),
            (try changed(0x0001, at: 2, [0x02, 0x00]), { $0 == .missingProperty(property: .tagNameidBucketCount) },
             FileCheck.Problem(.wrongPropertyType(expected: 0x0003, actual: 0x0002), at: .node(NamedPropertyMap.nid), property: 0x0001)),
            (try changed(0x0001, at: 4, [0x01, 0x10, 0x00, 0x00]), { $0 == .invalidNamedProperty(.invalidBucketCount(0x1001)) },
             FileCheck.Problem(.namedPropertyMap(.invalidBucketCount(0x1001)), at: .node(NamedPropertyMap.nid), property: 0x0001)),
            (try changed(0x0004, at: 0, [0x05, 0x00]), { $0 == .missingProperty(property: .tagNameidStreamString) },
             FileCheck.Problem(.missingProperty, at: .node(NamedPropertyMap.nid), property: 0x0004)),
            (try changed(0x0003, at: 2, [0x03, 0x00]), { $0 == .missingProperty(property: .tagNameidStreamEntry) },
             FileCheck.Problem(.wrongPropertyType(expected: 0x0102, actual: 0x0003), at: .node(NamedPropertyMap.nid), property: 0x0003)),
        ]
        for (data, error, problem) in refused {
            assertError(try PstFile(data: data), error)
            XCTAssertNoThrow(try PstFile(data: data, options: .recover))
            let problems = try FileCheck(data: data).problems
            XCTAssertTrue(problems.contains(problem), "\(problems)")
        }
        // The GUID Stream's HNID names a heap item the heap doesn't have.
        let unreadable = try changed(0x0002, at: 4, hid)
        XCTAssertThrowsError(try PstFile(data: unreadable))
        XCTAssertNoThrow(try PstFile(data: unreadable, options: .recover))
        // A bucket isn't read until a name is looked up, so one that can't be read doesn't stop the file opening.
        XCTAssertNoThrow(try PstFile(data: try changed(0x1076, at: 4, hid)))
        XCTAssertNoThrow(try PstFile(data: try changed(0x0001, at: 4, [0x00, 0x10, 0x00, 0x00])))
    }

    // The NBT leaf page at 21504 holds 28 entries of 16 bytes, out of 31 (cEntMax), for NIDs 0x21 to 0x806E.

    /// MSPST32 checks a page's cEntMax and cbEnt against its type ([MS-PST] 2.2.2.7.7.1). This page holds the
    /// message store, so the file is refused.
    func testPageWithWrongCEntMaxRefusesTheFile() throws {
        assertError(try PstFile(data: try rewritten(pages: [21504]) { $0[21504 + 497] = 30 })) {
            if case .invalidCEntMax(cEntMax: 30) = $0 { return true }
            return false
        }
        assertError(try PstFile(data: try rewritten(pages: [21504]) { $0[21504 + 498] = 12 })) {
            if case .invalidCbEnt(cbEnt: 12) = $0 { return true }
            return false
        }
    }

    /// The NBT's root, at 26624, is a branch page whose first entry's key is 0x21. Raised to 0x64C, a binary
    /// search for 0x21 finds no entry with a key at or below it. MSPST32 still finds 0x21 in the first child page,
    /// and so does PstReader.
    func testDamagedFirstKeyOfABranchPageStillReachesItsChild() throws {
        let pst = try PstFile(data: try rewritten(pages: [26624]) { $0[26624] = 0x4C; $0[26625] = 0x06 })
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
    }

    /// Top of Personal Folders' hierarchy table (NID 0x802D) is the block at 56128, holding 258 bytes. Its row
    /// index's keys start 90 bytes in, 6 bytes apart: 0x8042, 0x8082 (the Inbox), 0x80A2 and 0x80C2. MSPST32
    /// takes each row's folder from its PidTagLtpRowId cell, not from the row index ([MS-PST] 2.3.4.4.1), so with
    /// the Inbox's key changed to 0x8083 the Inbox is still listed and its messages still read.
    func testRowIndexKeyDoesNotChooseTheFolder() throws {
        let pst = try PstFile(data: try rewritten(blocks: [(56128, 258)]) { $0[56128 + 96] = 0x83 })
        let inbox = try folder(nid: 0x8082, in: pst)
        XCTAssertEqual("Inbox", inbox.displayName)
        XCTAssertEqual(1, try inbox.getMessages().count)
    }

    // MARK: - Outlook bugs (OutlookBugs.md)

    /// The root folder's (NID 0x122) property context is the block at 24256, holding 62 bytes; its BTH header is
    /// 12 bytes in. With the BTH's cbKey 4 instead of 2, MSPST32 can't read the root's properties. In this file,
    /// GetProps on the root then fails (MAPI_E_CORRUPT_STORE); in files other programs wrote, such as the Enron
    /// sample, MAPI32 crashes on a NULL pointer when it opens the store (OutlookBugs.md). PstReader opens the file,
    /// reports the root's properties in `propertiesError`, and still reads the folders below it.
    func testDamagedRootFolderStillListsItsFolders() throws {
        let pst = try PstFile(data: try rewritten(blocks: [(24256, 62)]) { $0[24256 + 13] = 0x04 })
        let root = try pst.getRootFolder()
        XCTAssertNotNil(root.propertiesError)
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
    }

    /// Deleted Items' (NID 0x8042) property context is the block at 25408, holding 108 bytes; its BTH header is 12
    /// bytes in. With the BTH's bType 0xB6 instead of 0xB5, MSPST32 can't read Deleted Items' properties. Outlook 97's
    /// to 2000's GetProps then fails (MAPI_E_CORRUPT_STORE). Asked for every property, Outlook 2002's MAPI crashes on
    /// a NULL pointer (OutlookBugs.md). PstReader lists the folder, reports its properties in `propertiesError`, and
    /// reads the other folders.
    func testFolderWhosePropertiesCannotBeReadIsListed() throws {
        let pst = try PstFile(data: try rewritten(blocks: [(25408, 108)]) { $0[25408 + 12] = 0xB6 })
        let deletedItems = try folder(nid: 0x8042, in: pst)
        guard case .invalidBtype(btype: 0xB6)? = deletedItems.propertiesError as? PstReadError else {
            return XCTFail("\(String(describing: deletedItems.propertiesError))")
        }
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
    }

    /// The receive folder table's first column, 0x001A001E (PidTagMessageClass), has cbData 4, 48 bytes into
    /// its block at 30208. With cbData 0x84, MSPST32 copies 132 bytes into a 4-byte slot on its stack, overwriting
    /// a pointer it then writes through. A string column's cell is always a 4-byte HNID ([MS-PST] 2.3.4.4), so
    /// PstReader reads it as one, as MSPST32 does in other tables with a wrong cbData.
    func testOversizedStringColumnIsReadAsAnHnid() throws {
        let pst = try PstFile(data: try rewritten(blocks: [(30208, 202)]) { $0[30208 + 48] = 0x84 })
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
    }

    /// With Deleted Items' comment (0x3004) retyped PT_CLSID (0x0048), its value is a 4-byte HNID of a string,
    /// not 16 bytes. MSPST32 returns a GUID pointer made of the string's bytes, which crashes whoever reads it.
    /// PstReader reports the value as unreadable and keeps the folder's other values.
    func testClsidOfTheWrongSizeIsAnError() throws {
        let deletedItems = try folder(nid: 0x8042, in: try damaged { $0[25408 + 30] = 0x48; $0[25408 + 31] = 0x00 })
        XCTAssertThrowsError(try deletedItems.properties.getProperty(id: 0x3004))
        XCTAssertEqual("Deleted Items", deletedItems.displayName)
    }

    /// The value_sizes sample's first message stores its 3,500-byte body in subnode 0x803F; the record is at 31,868,
    /// and the subnode's bidData, 0xA0, at 24,840. With the record's ID changed to PidTagHtml (0x1013) and bidData
    /// naming a block that isn't in the file, Outlook 97's to 2000's GetProps fails for the whole message, and Outlook
    /// 2002's gives PidTagHtml as an error and the message's other properties (OutlookVersions.md). PstReader reads
    /// as Outlook 2002 does.
    func testHtmlWhoseBlockIsMissingIsAnErrorForThatPropertyAlone() throws {
        let message = try inboxMessage(try damaged("outlook97_value_sizes") { bytes in
            bytes[31868] = 0x13
            bytes[31868 + 1] = 0x10
            bytes[24840] = 0x64
            bytes[24840 + 1] = 0x02
        })
        assertError(try message.properties.getProperty(id: 0x1013)) {
            if case .noSuchBlock(bid: 0x264) = $0 { return true }
            return false
        }
        XCTAssertNil(message.propertiesError)
        XCTAssertNotNil(message.subjectText)
    }

    /// With the message's body stored as PidTagRtfCompressed in a subnode whose data block isn't in the file, Outlook
    /// 2007's MSPST32 gives PidTagRtfInSync, which it works out from the RTF body, as the RTF body's error. Outlook
    /// 2003's gives true. PstReader gives Outlook 2007's, and the best body is the RTF body that can't be read.
    func testRtfInSyncIsAnErrorWhenTheRtfBodyCannotBeRead() throws {
        let message = try inboxMessage(try damaged("outlook97_value_sizes") { bytes in
            bytes[31868] = 0x09
            bytes[31868 + 1] = 0x10
            bytes[31868 + 2] = 0x02
            bytes[31868 + 3] = 0x01
            bytes[24840] = 0x64
            bytes[24840 + 1] = 0x02
        })
        for id: UInt16 in [0x1009, 0x0E1F] {
            assertError(try message.properties.getProperty(id: id)) {
                if case .noSuchBlock(bid: 0x264) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(message.properties.propertyIds.contains(0x0E1F))
        XCTAssertEqual(0x1009_0102, try message.properties.getProperty(id: 0x661D) as? Int32)
        XCTAssertNil(message.propertiesError)
    }

    /// The Enron sample's message stores PidTagRtfInSync, true, with RTF and HTML bodies. Outlook 2007's MSPST32 gives
    /// a stored value as stored, and Outlook 2003's ignores it and gives true. With the RTF body's data block not in
    /// the file, Outlook 2007's gives the RTF body's error, as it does for a value it works out. PstReader gives
    /// Outlook 2007's.
    func testStoredRtfInSyncIsAnErrorWhenTheRtfBodyCannotBeRead() throws {
        // The file is encoded with NDB_CRYPT_PERMUTE: 0x41 is false.
        let outOfSync = try inboxMessage(try damaged("sample") { $0[51063] = 0x41 })
        XCTAssertEqual(false, try outOfSync.properties.getProperty(id: 0x0E1F) as? Bool)
        XCTAssertNotNil(try outOfSync.properties.getProperty(id: 0x1009) as? Data)

        let message = try inboxMessage(try damaged("sample") { $0[24929] = 0x05 })
        for id: UInt16 in [0x1009, 0x0E1F] {
            assertError(try message.properties.getProperty(id: id)) {
                if case .noSuchBlock(bid: 0x5B8) = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(message.properties.propertyIds.contains(0x0E1F))
        XCTAssertNil(message.propertiesError)
    }

    /// With a column of the Enron sample's root folder hierarchy table (NID 0x12D) given an iBit of 0x80, past the end
    /// of each row's cell existence block, Outlook 97 to 2002 read the file, Outlook 2003 refuses it
    /// (MAPI_E_EXTENDED_ERROR) and Outlook 2007's MAPI crashes (OutlookVersions.md). PstReader reports the table in the
    /// root folder's subfoldersError, and FileCheck reports the column.
    func testColumnBitPastTheCellExistenceBlock() throws {
        // The file is encoded with NDB_CRYPT_PERMUTE: 0xE2 is 0x80.
        var bytes = [UInt8](try getData(name: "sample"))
        bytes[24433] = 0xE2
        let root = try PstFile(data: Data(bytes), options: .skipIntegrityChecks).getRootFolder()
        XCTAssertTrue(root.children.isEmpty)
        XCTAssertEqual(.invalidCEBBit(iBit: 0x80), root.subfoldersError as? PstReadError)
        XCTAssertTrue(try FileCheck(data: Data(bytes)).problems.contains {
            $0.location == .node(NID(rawValue: 0x12D)) && $0.kind == .invalidColumn(.invalidBit(iBit: 0x80))
        })
    }

    /// With the search gatherer descriptor's (NID 0x2A1) data block not in the BBT, Outlook 2007's MSPST32 crashes
    /// (OutlookBugs.md), and the other versions read the file. PstReader reads it, and FileCheck reports the node.
    func testSearchGathererDescriptorWhoseBlockIsMissing() throws {
        var bytes = [UInt8](try getData(name: "outlook2007_empty"))
        bytes[29349] = 0x02
        let file = try PstFile(data: Data(bytes), options: .skipIntegrityChecks)
        let root = try file.getRootFolder()
        XCTAssertEqual(4, root.children.count)
        XCTAssertEqual(4, try XCTUnwrap(root.children.first { $0.nid.rawValue == 0x8022 }).children.count)
        XCTAssertTrue(try FileCheck(data: Data(bytes)).problems.contains {
            $0.location == .node(NID(rawValue: 0x2A1)) && $0.kind == .missingBlock(BID(rawValue: 0x2BC, type: .ansi))
        })
    }

    /// With the BTH header of the property context of the search folder under the root folder (NID 0x2223) giving a
    /// cbEnt of 0x7F, Outlook 2007's MSPST32 crashes, Outlook 2003's refuses the file and Outlook 2002's MAPI crashes
    /// (OutlookBugs.md). Outlook 97 to 2000 read the file. PstReader reads it, gives the folder's properties as an
    /// error, and FileCheck reports the node.
    func testSearchFolderPropertyContextThatCannotBeRead() throws {
        var bytes = [UInt8](try getData(name: "outlook2007_named_properties"))
        bytes[31758] = 0x7F
        let file = try PstFile(data: Data(bytes), options: .skipIntegrityChecks)
        let search = try XCTUnwrap(try file.getRootFolder().searchFolders.first { $0.nid.rawValue == 0x2223 })
        XCTAssertNotNil(search.propertiesError)
        let root = try file.getRootFolder()
        XCTAssertEqual(4, root.children.count)
        XCTAssertEqual(4, try XCTUnwrap(root.children.first { $0.nid.rawValue == 0x8022 }).children.count)
        XCTAssertTrue(try FileCheck(data: Data(bytes)).problems.contains {
            $0.location == .node(NID(rawValue: 0x2223)) && $0.kind == .invalid(.invalidCbEnt(cbEnt: 0x7F))
        })
    }

    /// With Deleted Items' comment (0x3004) stored by an HNID below 0x20 but not 0, MS-PST makes the HNID a subnode's
    /// NID, which can't exist. Outlook 97's to 2007's MSPST32 give an empty comment, as for HID 0, and so does
    /// PstReader, and FileCheck reports the HNID. An HNID of 0x21 names a subnode the folder doesn't have.
    func testHnidBelow0x20IsAnEmptyValue() throws {
        for hnid: UInt8 in [0x01, 0x02, 0x1F] {
            let file = try damaged { $0[25408 + 32] = hnid }
            let deletedItems = try folder(nid: 0x8042, in: file)
            XCTAssertEqual("", try deletedItems.properties.getProperty(id: 0x3004) as? String, "\(hnid)")
            XCTAssertNil(deletedItems.propertiesError)
        }
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        bytes[25408 + 32] = 0x01
        XCTAssertTrue(try FileCheck(data: Data(bytes)).problems.contains { $0.kind == .emptyValueHnid(1) && $0.property == 0x3004 })

        let deletedItems = try folder(nid: 0x8042, in: try damaged { $0[25408 + 32] = 0x21 })
        assertError(try deletedItems.properties.getProperty(id: 0x3004)) {
            if case .noSuchNode(nid: 0x21) = $0 { return true }
            return false
        }
    }

    /// With Deleted Items' comment (0x3004), "Deleted Items folder", retyped PT_UNICODE (0x001F) in an ANSI file,
    /// Outlook 97's to 2000's MSPST32 read its 20 bytes as 10 UTF-16 characters, and Outlook 2002's reports the
    /// property as not found (OutlookVersions.md). PstReader reads it as Outlook 97 to 2000 do.
    func testUnicodeStringInAnAnsiFileIsReadAsUtf16() throws {
        let deletedItems = try folder(nid: 0x8042, in: try damaged { $0[25408 + 30] = 0x1F; $0[25408 + 31] = 0x00 })
        let stored = Array("Deleted Items folder".utf8)
        let utf16 = (0..<stored.count / 2).map { UInt16(stored[2 * $0]) | UInt16(stored[2 * $0 + 1]) << 8 }
        XCTAssertEqual(String(decoding: utf16, as: UTF16.self), try deletedItems.properties.getProperty(id: 0x3004) as? String)
    }

    /// With Deleted Items' comment (0x3004) retyped 0xFFFF, a type [MS-OXCDATA] 2.11.1 doesn't define, Outlook 2000's
    /// MSPST32 reads past the end of its type table and crashes, and Outlook 97's and 98's return bytes from
    /// elsewhere in their images as the value (OutlookBugs.md). Asked for every property, Outlook 2002's GetProps
    /// gives none of the folder's (OutlookVersions.md). PstReader leaves the value out, keeps the folder's other
    /// values, and FileCheck reports the type.
    func testUndefinedPropertyTypeIsLeftOut() throws {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        bytes[25408 + 30] = 0xFF
        bytes[25408 + 31] = 0xFF
        let deletedItems = try folder(nid: 0x8042, in: try PstFile(data: Data(bytes), options: .skipIntegrityChecks))
        XCTAssertNil(try deletedItems.properties.getProperty(id: 0x3004))
        XCTAssertEqual("Deleted Items", deletedItems.displayName)
        XCTAssertNil(deletedItems.propertiesError)
        XCTAssertTrue(try FileCheck(data: Data(bytes)).problems.contains { $0.kind == .invalidPropertyType(0xFFFF) && $0.property == 0x3004 })
    }

    /// Deleted Items' PidTagSubfolders record is at 25,460. Retyped PtypUnspecified, PtypNull or PtypErrorCode, which
    /// Outlook doesn't store, the folder is still read, and FileCheck reports the type: asked for every property,
    /// Outlook 2002's GetProps gives none of the folder's with a PtypNull or PtypErrorCode (OutlookVersions.md).
    func testStoredNullOrErrorTypeIsReported() throws {
        for type: UInt8 in [0x00, 0x01, 0x0A] {
            var bytes = [UInt8](try getData(name: "outlook97_attachments"))
            bytes[25460 + 2] = type
            bytes[25460 + 3] = 0x00
            let deletedItems = try folder(nid: 0x8042, in: try PstFile(data: Data(bytes), options: .skipIntegrityChecks))
            XCTAssertEqual("Deleted Items", deletedItems.displayName)
            XCTAssertNil(deletedItems.propertiesError)
            let problems = try FileCheck(data: Data(bytes)).problems
            XCTAssertTrue(problems.contains { $0.kind == .unstoredPropertyType(UInt16(type)) && $0.property == 0x360A }, "\(problems)")
        }
    }

    /// With the cEnt of message 0x200024's SLBLOCK (block 0xA6, at 24,832) set to 0x3D01, the block claims 15,617
    /// entries in its 16 bytes. Outlook 97's Inbox Repair Tool reads that many and crashes (OutlookBugs.md).
    /// PstReader lists every message, reads the message's own values, and says why its subnodes can't be read.
    func testSubnodeBlockWithTooManyEntries() throws {
        let pst = try damaged("outlook97_deleted") { $0[24832 + 3] = 0x3D }
        let messages = try folder(nid: 0x8082, in: pst).getMessages()
        XCTAssertEqual([0x200024, 0x200064, 0x2000A4, 0x2000E4, 0x200124, 0x200144], messages.map(\.nid.rawValue))
        let message = try XCTUnwrap(messages.first).getMessageDetails()
        XCTAssertEqual("Kept or deleted 0", message.subject)
        for error in [message.propertiesError, message.recipientsError, message.attachmentsError] {
            XCTAssertNotNil(error)
        }
        XCTAssertNil(try messages[1].getMessageDetails().propertiesError)
    }

    /// Message 0x2000A4 in outlook2003unicode_deleted keeps its 10,000-byte PidTagBody in subnode 0x80BF, whose data tree is
    /// an XBLOCK (0x15A, at 35,776) over two data blocks. With its cEnt set to 0x3102, the block claims 12,546
    /// entries in its 24 bytes. Outlook 2003's Inbox Repair Tool says the XBLOCK has too many entries, reads them all,
    /// and crashes (OutlookBugs.md). PstReader lists every message and reads the message's other values. Reading its
    /// body throws.
    func testXBlockWithTooManyEntries() throws {
        var bytes = [UInt8](try getData(name: "outlook2003unicode_deleted"))
        let original = try PstFile(data: Data(bytes))
        XCTAssertEqual(35776, try XCTUnwrap(try original.nodeDatabase.block(BID(rawValue: 0x15A, type: .unicode))).offset)
        // An XBLOCK is btype (1), cLevel (1), cEnt (2), lcbTotal (4) and its BIDs.
        try patchUnicodeBlock(&bytes, original.nodeDatabase, BID(rawValue: 0x15A, type: .unicode), at: 3, [0x31])

        let pst = try PstFile(data: Data(bytes))
        let messages = try folder(nid: 0x8082, in: pst).getMessages()
        XCTAssertEqual(try folder(nid: 0x8082, in: original).getMessages().map(\.nid.rawValue), messages.map(\.nid.rawValue))
        let message = try XCTUnwrap(messages.first { $0.nid.rawValue == 0x2000A4 }).getMessageDetails()
        XCTAssertNil(message.propertiesError)
        XCTAssertEqual(try XCTUnwrap(try folder(nid: 0x8082, in: original).getMessages().first { $0.nid.rawValue == 0x2000A4 }).getMessageDetails().subject, message.subject)
        XCTAssertThrowsError(try message.properties.getProperty(id: 0x1000))
        XCTAssertTrue(try FileCheck(data: Data(bytes)).problems.contains { $0.location == .subnode(NID(rawValue: 0x80BF), of: NID(rawValue: 0x2000A4)) })
    }

    /// Writes `new` into a Unicode block at `offset` and recomputes its CRC. A Unicode BLOCKTRAILER is cb (2),
    /// wSig (2), dwCRC (4) and bid (8), at the end of the block's 64-byte units.
    private func patchUnicodeBlock(_ bytes: inout [UInt8], _ ndb: NodeDatabase, _ bid: BID, at offset: Int, _ new: [UInt8]) throws {
        let block = try XCTUnwrap(try ndb.block(bid))
        let start = Int(block.offset)
        bytes.replaceSubrange(start + offset ..< start + offset + new.count, with: new)
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        let trailer = start + (block.size + 16 + 63) / 64 * 64 - 16
        bytes.replaceSubrange(trailer + 4 ..< trailer + 8, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }

    /// A Unicode row index record is dwRowID (4 bytes) then dwRowIndex (4). With the root folder's hierarchy table's
    /// first record naming a row far past the row matrix, Outlook 2003's MSPST32 reads past an array of rows and
    /// crashes (OutlookBugs.md). Outlook 2007's reads the rows from the row matrix, and so does PstReader, which reads
    /// every subfolder. FileCheck reports the record.
    func testRowIndexRecordPastTheRowMatrix() throws {
        var bytes = [UInt8](try getData(name: "outlook2003unicode_empty"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let table = try TableContext(ndb, nid: NID(rawValue: 0x12D))
        var header = DataStream(try table.heap.data(table.tcInfo.hidRowIndex))
        let records = try table.heap.range(of: try BTHHEADER(dataStream: &header, type: .unicode).hidRoot).bytes
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0x12D)))
        try patchUnicodeBlock(&bytes, ndb, node.dataBid, at: records.lowerBound + 4, [0x33, 0x2F, 0x7D, 0x70])

        let intact = try PstFile(data: try getData(name: "outlook2003unicode_empty")).getRootFolder()
        let root = try PstFile(data: Data(bytes)).getRootFolder()
        XCTAssertNil(root.subfoldersError)
        XCTAssertEqual(root.children.map(\.nid), intact.children.map(\.nid))
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains { problem in
            guard case .rowPastMatrix = problem.kind else { return false }
            return problem.location == .node(NID(rawValue: 0x12D)) && problem.row == 0
        }, "\(problems)")
    }

    // MARK: - Where Outlook versions differ (OutlookVersions.md)

    /// Every version's MSPST32, from Outlook 97 to 2007, finds a table's column with a binary search on its whole tag,
    /// and gives no value for a column the search misses. Outlook 2007's root folder hierarchy table (NID 0x12D) has
    /// 13 columns, and the search compares a tag with the seventh first. PstReader reads only the columns the search
    /// finds, unless it's recovering.
    func testColumnTheBinarySearchMissesHasNoValue() throws {
        // The TCINFO is in an unencoded block whose CRC is at 43388. The sixth column, PidTagContentCount
        // (0x36020003), has its ID at 42708, and the seventh, PidTagContentUnreadCount (0x36030003), at 42716.
        func renamed(_ offset: Int, to id: UInt8, crc: [UInt8]) throws -> Data {
            var bytes = [UInt8](try getData(name: "outlook2007_named_properties"))
            bytes.replaceSubrange(offset ..< offset + 2, with: [id, 0x00])
            bytes.replaceSubrange(43388 ..< 43392, with: crc)
            return Data(bytes)
        }
        func rows(_ data: Data, options: PstFile.ReadingOptions = []) throws -> [TableContext.TableRow] {
            return try TableContext(PstFile(data: data, options: options).nodeDatabase, nid: NID(rawValue: 0x12D)).getRows()
        }

        // PidTagContentCount renamed 0x00010003: the search misses it. Outlook 97, 2003 and 2007 give
        // MAPI_E_NOT_FOUND for it in every row.
        let missed = try renamed(42708, to: 0x01, crc: [0x11, 0x7C, 0x93, 0x6E])
        XCTAssertEqual(5, try rows(missed).count)
        XCTAssertFalse(try rows(missed).contains { $0.properties.hasProperty(id: 0x0001) })
        XCTAssertTrue(try rows(missed).allSatisfy { $0.properties.hasProperty(id: 0x3001) })
        XCTAssertTrue(try rows(missed, options: .recover).allSatisfy { $0.properties.hasProperty(id: 0x0001) })

        // PidTagContentUnreadCount renamed 0x00020003: the search finds it, but then misses PidTagDisplayName,
        // the fifth column, as Outlook 97's does.
        let found = try renamed(42716, to: 0x02, crc: [0xB0, 0xB6, 0x61, 0x2F])
        XCTAssertTrue(try rows(found).allSatisfy { $0.properties.hasProperty(id: 0x0002) })
        XCTAssertFalse(try rows(found).contains { $0.properties.hasProperty(id: 0x3001) })
        XCTAssertTrue(try rows(found).allSatisfy { $0.properties.hasProperty(id: 0x67F2) })
        // The folders are still listed, with the names their own properties give.
        XCTAssertTrue(try PstFile(data: found).getRootFolder().children.contains { $0.displayName == "Top of Personal Folders" })
    }

    /// Outlook 2007's MSPST32 gives a table's rows from its row matrix, sorted by PidTagLtpRowId, and reads only the
    /// row index's header, and so does PstReader. Outlook 97 to 2003 find each row through the row index, so with two entries
    /// giving the first row they list it twice and lose another, and with a hidRoot that names no heap item they
    /// can't read the table (versions.py's row_index_entry_to_another_row and row_index_hidroot_missing). Outlook
    /// 2007's root folder hierarchy table (NID 0x12D) has five rows.
    func testRowsComeFromTheRowMatrix() throws {
        let original = [UInt8](try getData(name: "outlook2007_named_properties"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let nid = NID(rawValue: 0x12D)
        let table = try TableContext(ndb, nid: nid)
        let node = try XCTUnwrap(try ndb.node(nid))
        let header = try table.heap.range(of: table.tcInfo.hidRowIndex).bytes
        var headerStream = DataStream(try table.heap.data(table.tcInfo.hidRowIndex))
        let records = try table.heap.range(of: try BTHHEADER(dataStream: &headerStream, type: .ansi).hidRoot).bytes
        let index = try table.rowIndex()
        XCTAssertEqual(5, index.count)
        func names(_ bytes: [UInt8]) throws -> [String?] {
            return try TableContext(PstFile(data: Data(bytes)).nodeDatabase, nid: nid).getRows().map {
                try $0.properties.getProperty(id: 0x3001) as? String
            }
        }
        let intact = try names(original)
        XCTAssertEqual(5, intact.count)
        let subfolders = try PstFile(data: Data(original)).getRootFolder().children.map(\.nid)

        // An ANSI row index record is dwRowID (4 bytes) then dwRowIndex (2). The second record gives the first's row.
        var reused = original
        let first = index[0].dwRowIndex
        try patchAnsiBlock(&reused, ndb, node.dataBid, at: records.lowerBound + 6 + 4, [UInt8(first & 0xFF), UInt8(first >> 8)])
        XCTAssertEqual(intact, try names(reused))
        XCTAssertEqual(subfolders, try PstFile(data: Data(reused)).getRootFolder().children.map(\.nid))
        let problems = try FileCheck(data: Data(reused)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.rowReused(dwRowIndex: first), at: .node(nid), row: 1)), "\(problems)")
        XCTAssertTrue(problems.contains(FileCheck.Problem(.rowNotIndexed, at: .node(nid), row: Int(index[1].dwRowIndex))), "\(problems)")

        // BTHHEADER is bType, cbKey, cbEnt, bIdxLevels, then hidRoot.
        var unreadable = original
        try patchAnsiBlock(&unreadable, ndb, node.dataBid, at: header.lowerBound + 4, [0xE0, 0x7F, 0x00, 0x00])
        XCTAssertEqual(intact, try names(unreadable))
        XCTAssertEqual(subfolders, try PstFile(data: Data(unreadable)).getRootFolder().children.map(\.nid))
        XCTAssertTrue(try FileCheck(data: Data(unreadable)).problems.contains { $0.location == .node(nid) })
    }

    /// Outlook 97's deleted sample's Inbox has six messages, whose rows are in the row matrix in the order 0x200024,
    /// 0x200144, 0x200064, 0x200124, 0x2000A4, 0x2000E4. Every version gives them in ascending order of NID. With the
    /// second row's PidTagLtpRowId changed to 0x200014, Outlook 97's MSPST32 still gives the rows in the row index's
    /// order, so that row last, and Outlook 2007's sorts the rows by PidTagLtpRowId, so that row first. PstReader
    /// gives them as Outlook 2007 does.
    func testRowsAreInRowIdOrder() throws {
        let original = [UInt8](try getData(name: "outlook97_deleted"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let nid = NID(rawValue: 0x808E)
        let table = try TableContext(ndb, nid: nid)
        func ids(_ bytes: [UInt8]) throws -> [UInt32] {
            return try TableContext(PstFile(data: Data(bytes)).nodeDatabase, nid: nid).getRows().map(\.nid.rawValue)
        }
        XCTAssertEqual([0x200024, 0x200064, 0x2000A4, 0x2000E4, 0x200124, 0x200144], try ids(original))
        XCTAssertEqual([0, 2, 4, 5, 3, 1], try table.getRows().map(\.position))

        // The rows are 60 bytes, and PidTagLtpRowId is at ibData 0.
        let matrix = try table.heap.range(of: try table.tcInfo.hnidRows.hid).bytes
        var changed = original
        try patchAnsiBlock(&changed, ndb, try XCTUnwrap(try ndb.node(nid)).dataBid, at: matrix.lowerBound + 60, [0x14, 0x00, 0x20, 0x00])
        XCTAssertEqual([0x200014, 0x200024, 0x200064, 0x2000A4, 0x2000E4, 0x200124], try ids(changed))
    }

    private func patchAnsiBlock(_ bytes: inout [UInt8], _ ndb: NodeDatabase, _ bid: BID, at offset: Int, _ new: [UInt8]) throws {
        let block = try XCTUnwrap(try ndb.block(bid))
        let start = Int(block.offset)
        bytes.replaceSubrange(start + offset ..< start + offset + new.count, with: new)
        // [MS-PST] 2.2.2.8.1: an ANSI block is padded to a multiple of 64 bytes, with its 12-byte trailer (cb, wSig,
        // bid, dwCRC) at the end.
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        let end = start + (block.size + 12 + 63) / 64 * 64
        bytes.replaceSubrange(end - 4 ..< end, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }

    /// The NBT leaf page at 21504 has the search activity list's (NID 0x201) entry 112 bytes in, with no data block.
    /// Given one that isn't in the BBT (0x1000), Outlook 97's and 98's MSPST32 refuse the file when they log on
    /// (MAPI_E_EXTENDED_ERROR), and Outlook 2000's opens it. PstReader opens it, as Outlook 2000 does, and FileCheck
    /// reports the missing block.
    func testSearchActivityListWithoutItsBlockOpens() throws {
        let data = try rewritten(pages: [21504]) { $0[21504 + 112 + 5] = 0x10 }
        let pst = try PstFile(data: data)
        XCTAssertEqual("Inbox", try folder(nid: 0x8082, in: pst).displayName)
        XCTAssertTrue(try FileCheck(data: data).problems.contains { $0.kind == .missingBlock(BID(rawValue: 0x1000, type: .ansi)) })
    }

    /// Top of Personal Folders' hierarchy table (NID 0x802D, the block at 56128) has 22-byte rows, whose cell
    /// existence block starts at rgib[TCI_1b], 21, 26 bytes into the block. With 42 there, each row's cell existence
    /// block is past the end of the row. No version of MSPST32 checks this: each reads bits from whatever is past the
    /// row, so Outlook 97 and 98 list the table's four folders and Outlook 2000 lists none, and other values give
    /// other results in each version. PstReader reports the table as damaged.
    func testCellExistenceBlockPastTheRowIsAnError() throws {
        let pst = try PstFile(data: try rewritten(blocks: [(56128, 258)]) { $0[56128 + 26] = 42 })
        let top = try XCTUnwrap(try pst.getRootFolder().children.first { $0.displayName == "Top of Personal Folders" })
        XCTAssertEqual([], top.children.map(\.nid))
        guard case .invalidRgib(b4: 20, b2: 20, b1: 42, bm: 22) = top.subfoldersError as? PstReadError else {
            return XCTFail("Unexpected error: \(String(describing: top.subfoldersError))")
        }
    }

    /// Personal Folders.pst's two search folders (NIDs 0x2223 and 0x80023), listed in its search activity list,
    /// share a contents table, the block at 20160, whose hnidRows is 34 bytes in. Set to 0x8082 (stored 27 E2, as
    /// the file's compressible encryption gives it), it names a subnode the table doesn't have, so neither folder's
    /// contents can be read. Outlook 97's and 98's MSPST32 then give the store a PidTagStoreState of 0, and Outlook
    /// 2000's STORE_HAS_SEARCHES, as for the undamaged file. PstReader gives STORE_HAS_SEARCHES whenever the file
    /// has a search activity list ([MS-PST] 2.5.2.1), as Outlook 2000 does here.
    func testStoreHasSearchesWhenItsSearchFoldersCannotBeRead() throws {
        let pst = try PstFile(data: try rewritten("Personal Folders", blocks: [(20160, 204)]) { $0[20160 + 34] = 0x27; $0[20160 + 35] = 0xE2 })
        XCTAssertEqual(0x0100_0000, try XCTUnwrap(pst.messageStore).properties.getProperty(id: 0x340E) as? Int32)
        XCTAssertThrowsError(try pst.getFolder(nid: NID(rawValue: 0x2223)).getMessages())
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
