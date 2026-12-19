//
//  FileCheckTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import DataStream
import MAPI
import XCTest
@testable import PstReader

/// `FileCheck` reads the whole file and lists everything MS-PST says is wrong with it. Each damaged file here has
/// its block or page CRC recomputed, so only the check's own rules can find the fault.
final class FileCheckTests: XCTestCase {
    private static let outlook97Samples = [
        "outlook97_attachments", "outlook97_deleted", "outlook97_deleted_details", "outlook97_empty",
        "outlook97_encryption_compressible", "outlook97_encryption_high", "outlook97_encryption_none",
        "outlook97_folders", "outlook97_huge_attachment", "outlook97_many_messages", "outlook97_named_properties",
        "outlook97_password", "outlook97_property_types", "outlook97_recipients", "outlook97_value_sizes",
    ]

    /// Files Outlook 97's MSPST32 wrote break none of the rules the check applies. That includes the two places
    /// it departs from MS-PST, which the check doesn't report: it keeps PidTagMessageStatus only in the contents
    /// table, and writes no recipient table for a message without recipients.
    func testOutlook97SamplesAreValid() throws {
        for name in Self.outlook97Samples {
            let check = try FileCheck(data: try getData(name: name))
            XCTAssertTrue(check.isValid, "\(name): \(check.problems.prefix(5))")
        }
    }

    /// outlook97_zero_row_size.pst has one table template whose row size is 0, which MSPST32 crashes on
    /// (see OutlookBugs.md). Each folder table made from it is listed.
    func testZeroRowSize() throws {
        let check = try FileCheck(data: try getData(name: "outlook97_zero_row_size"))
        XCTAssertEqual(check.problems.count, 8)
        for problem in check.problems {
            guard case let .invalid(error) = problem.kind, case .invalidRgib(_, _, _, bm: 0) = error else {
                return XCTFail("\(problem)")
            }
        }
    }

    func testPstFileCheckMatchesFileCheck() throws {
        let data = try getData(name: "outlook97_zero_row_size")
        let pst = try PstFile(data: data)
        XCTAssertEqual(pst.check().problems, try FileCheck(data: data).problems)
    }

    /// A subnode BTree whose entry holds the subnode BTree itself is listed, not read forever.
    func testSubnodeTreeThatHoldsItself() throws {
        var bytes = [UInt8](try getData(name: "Personal Folders"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        // SLBLOCK 0x392's seventh entry (at 4 + 6 × 12) gets the SLBLOCK itself as its bidSub.
        try patchBlock(&bytes, ndb, BID(rawValue: 0x392, type: .ansi), at: 4 + 6 * 12 + 8, [0x92, 0x03, 0x00, 0x00])

        let check = try FileCheck(data: Data(bytes))
        XCTAssertTrue(check.problems.contains { $0.kind == .reachedTwice }, "\(check.problems)")
        // Reading the file is unaffected: the reader doesn't follow a subnode's own subnodes there.
        XCTAssertNoThrow(try PstFile(data: Data(bytes)).getRootFolder().description)
    }

    /// The root folder's hierarchy table, its heap, and its TCINFO's place in the file.
    private func rootHierarchyTable(_ bytes: [UInt8]) throws -> (ndb: NodeDatabase, table: TableContext, block: BlockEntry) {
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0x12D)))
        let table = try TableContext(ndb, nid: node.nid)
        let block = try XCTUnwrap(try ndb.block(node.dataBid))
        XCTAssertEqual(table.heap.blocks.count, 1)
        return (ndb, table, block)
    }

    /// sample2.pst has a heap at NID 0xC01 whose client signature, 0x9C, MS-PST reserves. Outlook 2007's MSPST32 reads
    /// it as it logs on, and refuses the file (MAPI_E_FAILONEPROVIDER) when its hidUserRoot names no allocation or
    /// isn't an HID. FileCheck checks such a heap's structure, whatever its client signature ([MS-PST] 2.3.1).
    func testHeapOfAReservedTypeWhoseUserRootIsInvalid() throws {
        // The file is encoded with NDB_CRYPT_PERMUTE: 0x41 0xE8 is 0xE00, and 0xBC 0x88 is 0x1FF4.
        for (bytes01, expected) in [([0x41, 0xE8], PstReadError.invalidHid(hidBlockIndex: 0, hidIndex: 112)),
                                    ([0xBC, 0x88], PstReadError.invalidHidType(hidType: 20))] as [([UInt8], PstReadError)] {
            var bytes = [UInt8](try getData(name: "sample2"))
            bytes[20420] = bytes01[0]
            bytes[20421] = bytes01[1]
            XCTAssertEqual(try FileCheck(data: Data(bytes)).problems.filter { $0.location == .node(NID(rawValue: 0xC01)) }.map(\.kind),
                           [.invalid(expected)])
        }
        XCTAssertFalse(try FileCheck(data: try getData(name: "sample2")).problems.contains { $0.location == .node(NID(rawValue: 0xC01)) })
    }

    /// Outlook 2010 writes node 0xE01, a heap with the client signature 0xCC, which MS-PST reserves, listing the NID of
    /// each message. FileCheck checks its heap as it checks 0xC01's.
    func testOutlook2010sHeapOfAReservedType() throws {
        let original = [UInt8](try getData(name: "outlook2010_named_properties"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0xE01)))
        let heap = try ndb.readData(dataBid: node.dataBid)
        XCTAssertEqual([0xEC, 0xCC], [UInt8](heap[2 ..< 4]))
        XCTAssertFalse(try FileCheck(data: Data(original)).problems.contains { $0.location == .node(NID(rawValue: 0xE01)) })
        // hidUserRoot set to 0xE00, which names allocation 112 of the heap's first block.
        var bytes = original
        try patchBlock(&bytes, ndb, node.dataBid, at: 4, [0x00, 0x0E, 0x00, 0x00])
        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems.filter { $0.location == .node(NID(rawValue: 0xE01)) }.map(\.kind),
                       [.invalid(.invalidHid(hidBlockIndex: 0, hidIndex: 112))])
    }

    /// [MS-PST] 2.3.1.1: an HID's hidIndex is 1-based. A hidUserRoot of 0x80000000 has a hidBlockIndex of 0x8000 and
    /// a hidIndex of 0. Outlook 2007's MSPST32 refuses a file whose node 0xC01 has it, with MAPI_E_FAILONEPROVIDER,
    /// and Outlook 2010's opens it.
    func testHeapUserRootWhoseIndexIsZero() throws {
        let original = [UInt8](try getData(name: "outlook2010_named_properties"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0xC01)))
        var bytes = original
        try patchBlock(&bytes, ndb, node.dataBid, at: 4, [0x00, 0x00, 0x00, 0x80])
        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems.filter { $0.location == .node(NID(rawValue: 0xC01)) }.map(\.kind),
                       [.invalid(.invalidHid(hidBlockIndex: 0x8000, hidIndex: 0))])
    }

    /// Node 0xC01 is a heap with the client signature 0x9C, whose user root is a 4-byte HID that names a BTH with
    /// 16-byte keys and 4-byte data, in every file Outlook 2007 and later write. Outlook 2010's Inbox Repair Tool stops
    /// its scan when the HID or the BTH is damaged.
    func testNode0xC01() throws {
        let original = [UInt8](try getData(name: "outlook2010_named_properties"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0xC01)))
        func problems(at offset: Int, _ patch: [UInt8]) throws -> [FileCheck.Kind] {
            var bytes = original
            try patchBlock(&bytes, ndb, node.dataBid, at: offset, patch)
            return try FileCheck(data: Data(bytes)).problems.filter { $0.location == .node(NID(rawValue: 0xC01)) }.map(\.kind)
        }
        XCTAssertEqual(try problems(at: 3, [0xCC]), [.wrongHeaderValue(field: "bClientSig", stored: 0xCC, expected: 0x9C)])
        XCTAssertEqual(try problems(at: 4, [0x00, 0x00, 0x00, 0x00]), [.invalid(.invalidHid(hidBlockIndex: 0, hidIndex: 0))])
        // The user root naming the BTH header, which is 8 bytes, instead of the HID.
        XCTAssertEqual(try problems(at: 4, [0x40]), [.wrongValueSize(expected: 4, actual: 8)])
        // The HID naming no allocation, and with a hidType that isn't 0.
        XCTAssertEqual(try problems(at: 13, [0x69]), [.invalid(.invalidHid(hidBlockIndex: 0, hidIndex: 842))])
        XCTAssertEqual(try problems(at: 12, [0x8E]), [.notAnHid(field: "BTH header", hidType: 14)])
        XCTAssertEqual(try problems(at: 12, [0xBE]), [.invalid(.invalidHidType(hidType: 30))])
        // The BTH header's bType, cbKey and cbEnt.
        XCTAssertEqual(try problems(at: 16, [0x8F]), [.invalid(.invalidBtype(btype: 0x8F))])
        XCTAssertEqual(try problems(at: 17, [0x8F]), [.invalid(.invalidCbKey(cbKey: 0x8F))])
        XCTAssertEqual(try problems(at: 18, [0xE2]), [.invalid(.invalidCbEnt(cbEnt: 0xE2))])
        // A bSig other than 0xEC, which leaves a heap that can't be read.
        XCTAssertFalse(try problems(at: 2, [0xED]).isEmpty)
    }

    /// Every file Outlook 2007 and later write gives the tables in nodes 0x6B6, 0x6D7 and 0x6F8 the same columns, and
    /// Outlook 2010's Inbox Repair Tool reports a table there whose heap can't be read or that lacks one of them.
    func testColumnsOfTheTablesInNodesOfUndefinedTypes() throws {
        let original = [UInt8](try getData(name: "outlook2010_deleted"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0x6F8)))
        func problems(at offset: Int, _ patch: [UInt8]) throws -> [FileCheck.Problem] {
            var bytes = original
            try patchBlock(&bytes, ndb, node.dataBid, at: offset, patch)
            return try FileCheck(data: Data(bytes)).problems.filter { $0.location == .node(NID(rawValue: 0x6F8)) }
        }
        XCTAssertEqual(try problems(at: 2, [0xF5]).map(\.kind), [.invalid(.invalidBSig(bSig: 0xF5))])
        // PidTagLtpRowVer's column, given the property ID 0xD2F3, which leaves the columns in order.
        XCTAssertEqual(try problems(at: 69, [0xD2]), [FileCheck.Problem(.missingColumn, at: .node(NID(rawValue: 0x6F8)), property: 0x67F3)])
    }

    /// Outlook 2007 writes three tables in nodes whose NID types MS-PST doesn't define: 0x6B6, 0x6D7 and 0x6F8 (types
    /// 0x16, 0x17 and 0x18). Its MSPST32 reads them as it logs on, and crashes on or refuses a file in which one is
    /// damaged. FileCheck reads such a node as the context its heap's client signature names. In an ANSI file, the
    /// row indexes of 0x6D7 and 0x6F8 have 4-byte dwRowIndex values, which isn't a problem.
    func testTableInANodeOfAnUndefinedType() throws {
        XCTAssertFalse(try FileCheck(data: try getData(name: "outlook2007_named_properties")).problems.contains {
            [0x6B6, 0x6D7, 0x6F8].map { FileCheck.Location.node(NID(rawValue: $0)) }.contains($0.location)
        })
        // Node 0x6D7's TCINFO, in an unencoded block, with rgib[TCI_bm] set to 0 and the block's CRC.
        var bytes = [UInt8](try getData(name: "outlook2007_named_properties"))
        bytes[24156] = 0x00
        bytes.replaceSubrange(24316 ..< 24320, with: [0xDE, 0x9B, 0xC7, 0x5B])
        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems.filter { $0.location == .node(NID(rawValue: 0x6D7)) }.map(\.kind),
                       [.invalid(.invalidRgib(b4: 40, b2: 40, b1: 40, bm: 0))])
    }

    /// [MS-PST] 2.4.4.4.1, 2.4.5.3.1: a table has the columns its kind of table requires. Outlook 97's Inbox
    /// Repair Tool reports a missing one too. Here a column is renamed, keeping the columns in order: the root
    /// hierarchy table's PidTagContentCount (0x3602) and a message's own recipient table's PidTagResponsibility
    /// (0x0E0F), which is in a subnode.
    func testMissingColumn() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let column = try XCTUnwrap(table.columns.firstIndex { $0.tag.id == 0x3602 })
        XCTAssertEqual(0x3603, table.columns[column + 1].tag.id)
        let tcInfo = try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes
        // TCINFO's columns start at 22; each starts with its tag, type then ID.
        try patchBlock(&bytes, ndb, block.bid, at: tcInfo.lowerBound + 22 + column * 8 + 2, [0x01, 0x36])

        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems.filter { $0.kind == .missingColumn },
                       [FileCheck.Problem(.missingColumn, at: .node(NID(rawValue: 0x12D)), property: 0x3602)])

        var recipients = [UInt8](try getData(name: "outlook97_recipients"))
        let recipientsNdb = try PstFile(data: Data(recipients)).nodeDatabase
        let message = try XCTUnwrap(try recipientsNdb.node(NID(rawValue: 0x200024)))
        let subnodes = try XCTUnwrap(try recipientsNdb.subnodes(of: message))
        let recipientTable = try TableContext(recipientsNdb, nid: NID(rawValue: 0x692), in: subnodes)
        let recipientColumn = try XCTUnwrap(recipientTable.columns.firstIndex { $0.tag.id == 0x0E0F })
        XCTAssertLessThan(recipientTable.columns[recipientColumn - 1].tag.id, 0x0E0E)
        let recipientInfo = try recipientTable.heap.range(of: try XCTUnwrap(recipientTable.heap.userRoot)).bytes
        try patchBlock(&recipients, recipientsNdb, BID(rawValue: 0xA0, type: .ansi), at: recipientInfo.lowerBound + 22 + recipientColumn * 8 + 2, [0x0E, 0x0E])

        let problems = try FileCheck(data: Data(recipients)).problems.filter { $0.kind == .missingColumn }
        XCTAssertEqual(problems.map(\.property), [0x0E0F], "\(problems)")
        XCTAssertEqual("node 0x12D, property 0x3602: missingColumn ([MS-PST] 2.4.4.4.1, 2.4.4.5.1, 2.4.4.6.1, 2.4.8.6.2.1, 2.4.5.3.1, 2.4.6.1.1)",
                       FileCheck.Problem(.missingColumn, at: .node(NID(rawValue: 0x12D)), property: 0x3602).description)
    }

    /// [MS-PST] 2.3.4.2: a column's cbData is its type's size, or 4 for a value stored by HNID.
    func testColumnOfTheWrongSize() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let column = try XCTUnwrap(table.columns.firstIndex { $0.tag.id == 0x3001 })
        let tcInfo = try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes
        // TCINFO's columns start at 22; each is 8 bytes, with cbData at 6.
        try patchBlock(&bytes, ndb, block.bid, at: tcInfo.lowerBound + 22 + column * 8 + 6, [8])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalidColumn(.wrongSize(cbData: 8, expected: 4)), at: .node(NID(rawValue: 0x12D)), property: 0x3001)), "\(problems)")
    }

    /// [MS-PST] 2.3.4.1: a table's deprecated hidIndex MUST be zero.
    func testNonzeroHidIndex() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let tcInfo = try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes
        try patchBlock(&bytes, ndb, block.bid, at: tcInfo.lowerBound + 18, [0x60, 0, 0, 0])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [FileCheck.Problem(.notZero(field: "hidIndex", value: 0x60), at: .node(NID(rawValue: 0x12D)))])
    }

    /// MSPST32 ignores the deprecated hidIndex, so a table whose hidIndex isn't a valid HID, here with type 0x14,
    /// is still read, and the check reports the field.
    func testHidIndexOfAnyTypeIsIgnored() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let tcInfo = try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes
        try patchBlock(&bytes, ndb, block.bid, at: tcInfo.lowerBound + 18, [0xF4, 0x1F, 0, 0])

        let root = try PstFile(data: Data(bytes)).getRootFolder()
        XCTAssertNil(root.subfoldersError)
        XCTAssertEqual(root.children.count, 4)
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [FileCheck.Problem(.notZero(field: "hidIndex", value: 0x1FF4), at: .node(NID(rawValue: 0x12D)))])
    }

    /// [MS-PST] 2.3.2: a PC's keys are unique. A binary search finds only one of two records with the same key,
    /// so the other isn't read, but the check still reports it.
    func testDuplicatePropertyIdIsReported() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let file = try PstFile(data: Data(bytes))
        // PidTagValidFolderMask (0x35DF) is a PT_LONG, so its record holds the value, after its key and type.
        let span = try XCTUnwrap(try XCTUnwrap(file.messageStore).properties.location(id: 0x35DF)?.spans.first)
        try patchBlock(&bytes, file.nodeDatabase, span.bid, at: span.range.lowerBound - 4, [0xE0, 0x35])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.duplicate(key: 0x35E0), at: .node(NID.SpecialInternal.messageStore))), "\(problems)")
    }

    /// [MS-PST] 2.3.4.3 and 2.3.4.4.1: each row index entry gives its own row, whose PidTagLtpRowId is the
    /// entry's dwRowID.
    func testRowIndexGivingOneRowTwice() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        XCTAssertGreaterThanOrEqual(try table.rowIndex().count, 2)
        // The row index's BTH header is at hidRowIndex, and its records, 6 bytes each in an ANSI file, at hidRoot.
        var header = DataStream(try table.heap.data(table.tcInfo.hidRowIndex))
        let records = try table.heap.range(of: try BTHHEADER(dataStream: &header, type: ndb.type).hidRoot).bytes
        let first = try table.rowIndex()[0].dwRowIndex
        try patchBlock(&bytes, ndb, block.bid, at: records.lowerBound + 6 + 4, [UInt8(first & 0xFF), UInt8(first >> 8)])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains { $0.kind == .rowReused(dwRowIndex: first) && $0.row == 1 }, "\(problems)")
        XCTAssertTrue(problems.contains { if case .rowIdDiffers = $0.kind { return $0.row == 1 } else { return false } }, "\(problems)")
    }

    /// [MS-PST] 2.2.2.7.7.3: a BBT entry's BREF gives where its block is. Given the search domain object's block
    /// at 0xFFFFFFFE, past the end of the file, Outlook 2003's and 2007's MSPST32 refuse the file and Outlook 2010's
    /// reads the block again and again. PstReader opens the file and reads every folder and message, refuses the
    /// block, and FileCheck reports it.
    func testBlockPastTheEndOfTheFile() throws {
        var bytes = [UInt8](try getData(name: "Personal Folders"))
        let original = try PstFile(data: Data(bytes))
        let bid = try XCTUnwrap(try original.nodeDatabase.node(NID(rawValue: 0x261))).dataBid
        let (pageOffset, entry) = try leafEntry(original.nodeDatabase, root: original.nodeDatabase.header.root.BREFBBT, ptype: .blockBTree, key: bid.rawValue)
        // An ANSI BBTENTRY's BREF is bid (4), ib (4).
        try patchPage(&bytes, pageOffset: pageOffset, at: entry + 4, [0xFE, 0xFF, 0xFF, 0xFF])

        func contents(_ pst: PstFile) throws -> [String] {
            var found: [String] = []
            func walk(_ folder: PstFile.Folder) throws {
                found.append(folder.displayName ?? "")
                found += try folder.getMessages().map { try $0.getMessageDetails().subject ?? "" }
                for child in folder.children {
                    try walk(child)
                }
            }
            try walk(try pst.getRootFolder())
            return found
        }
        let pst = try PstFile(data: Data(bytes))
        XCTAssertEqual(try contents(original), try contents(pst))
        XCTAssertThrowsError(try pst.nodeDatabase.readBlocksWithSources(dataBid: bid))
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains { if case .afterEndOfFile = $0.kind { return $0.location == .block(bid) } else { return false } }, "\(problems)")
    }

    /// [MS-PST] 2.2.2.7.7.3.1: a block's reference count is one for its BBT entry and one for each reference.
    func testWrongReferenceCount() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let bid = try XCTUnwrap(try ndb.node(NID(rawValue: 0x21))).dataBid
        let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFBBT, ptype: .blockBTree, key: bid.rawValue)
        // An ANSI BBTENTRY is BREF (8), cb (2), cRef (2).
        try patchPage(&bytes, pageOffset: pageOffset, at: entry + 10, [3, 0])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [FileCheck.Problem(.wrongReferenceCount(stored: 3, expected: 2), at: .block(bid))])
    }

    /// [MS-PST] 2.2.2.7.7.4: only a folder's or message's nidParent is nonzero.
    func testNidParentOfAnInternalNode() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFNBT, ptype: .nodeBTree, key: 0x21)
        // An ANSI NBTENTRY is nid, bidData, bidSub and nidParent, 4 bytes each.
        try patchPage(&bytes, pageOffset: pageOffset, at: entry + 12, [0x22, 0x01, 0, 0])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [FileCheck.Problem(.notZero(field: "nidParent", value: 0x122), at: .node(NID(rawValue: 0x21)))])
    }

    /// Outlook 97's, 2002's and 2003's MSPST32 read the message store's, root folder's and receive folder table's
    /// data when they log on, but not their subnode BTrees, so a bidSub that names no block, or a data block, in
    /// one of those nodes doesn't stop them. PstReader opens such a file too, and the check reports the bidSub.
    func testBidSubOfANodeReadAtLogon() throws {
        let original = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let dataBlock = try XCTUnwrap(try ndb.lookupNode(nid: NID(rawValue: 0x8042))).dataBid.rawValue
        for nid: UInt64 in [0x21, 0x122, 0x62B] {
            for bid: UInt32 in [0x9E, UInt32(dataBlock)] {
                var bytes = original
                let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFNBT, ptype: .nodeBTree, key: nid)
                // An ANSI NBTENTRY is nid, bidData, bidSub and nidParent, 4 bytes each.
                try patchPage(&bytes, pageOffset: pageOffset, at: entry + 8, withUnsafeBytes(of: bid.littleEndian, Array.init))

                XCTAssertNoThrow(try PstFile(data: Data(bytes)), "0x\(String(nid, radix: 16)) 0x\(String(bid, radix: 16))")
                let problems = try FileCheck(data: Data(bytes)).problems
                XCTAssertTrue(problems.contains { $0.location == .node(NID(rawValue: UInt32(nid))) }, "0x\(String(nid, radix: 16)) 0x\(String(bid, radix: 16)): \(problems)")
            }
        }
    }

    /// [MS-PST] 2.4.4.1.1, 2.4.5.1.1 and 2.4.6.2.1 give the required properties' types. MSPST32 gives one stored
    /// with another type as MAPI_E_NOT_FOUND.
    func testRequiredPropertyOfAnotherTypeIsReported() throws {
        var bytes = [UInt8](try getData(name: "outlook2003_attachments"))
        let file = try PstFile(data: Data(bytes))
        XCTAssertEqual([], try FileCheck(data: Data(bytes)).problems)
        let messages = try allFolders(try file.getRootFolder()).flatMap { try $0.getMessages() }
        let message = try XCTUnwrap(messages.first { $0.nid.rawValue == 0x200024 }).getMessageDetails()
        let attachment = try XCTUnwrap(message.attachments.first).getAttachmentDetails()
        // A PC record is wPropId (2), wPropType (2) and dwValueHnid (4).
        for (properties, id, type) in [(message.properties, UInt16(0x300B), UInt16(0x001E)), (attachment.properties, 0x3705, 0x000B)] {
            let holder = try XCTUnwrap(try properties.location(id: id)?.holder)
            try patchBlock(&bytes, file.nodeDatabase, holder.bid, at: holder.range.lowerBound + 2, [UInt8(type & 0xFF), UInt8(type >> 8)])
        }

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [
            FileCheck.Problem(.wrongPropertyType(expected: 0x0102, actual: 0x001E), at: .node(message.nid), property: 0x300B),
            FileCheck.Problem(.wrongPropertyType(expected: 0x0003, actual: 0x000B), at: .subnode(attachment.nid, of: message.nid), property: 0x3705),
            // The attachment table's row still has the stored integer.
            FileCheck.Problem(.rowDiffers(inObject: "true", inRow: "1"), at: .subnode(NID.SpecialInternal.attachmentTable, of: message.nid), property: 0x3705, row: 0),
        ])
    }

    private func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        return [folder] + (folder.children + folder.searchFolders).flatMap(allFolders)
    }

    // Outlook 2003 writes a search folder, "Content.Filter" (NID 0x2223), with a search criteria object (0x2227)
    // and an empty search contents table (0x2230). Its search management queue (0x1E1) holds one SUD, which adds
    // that search folder.

    /// [MS-PST] 2.4.8.6.4: a search criteria object is a PC, so its heap is checked.
    func testSearchCriteriaObjectIsRead() throws {
        var bytes = [UInt8](try getData(name: "outlook2003_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0x2227)))
        // A heap's HNHDR is ibHnpm (2), bSig (1) and bClientSig (1).
        try patchBlock(&bytes, ndb, node.dataBid, at: 3, [0x9D])
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.invalidBClientSig(bClientSig: 0x9D)), at: .node(NID(rawValue: 0x2227)))), "\(problems)")
    }

    /// [MS-PST] 2.4.8.6.1: a search folder's PC has the properties a folder's must have, with their types.
    func testSearchFolderRequiredProperties() throws {
        let original = [UInt8](try getData(name: "outlook2003_encryption_none"))
        let searchFolder = NID(rawValue: 0x2223)
        for (offset, new, problem) in [(0, [UInt8(0x0B), 0x36], FileCheck.Problem(.missingProperty, at: .node(searchFolder), property: 0x360A)),
                                       (2, [0x02, 0x00], FileCheck.Problem(.wrongPropertyType(expected: 0x0003, actual: 0x0002), at: .node(searchFolder), property: 0x3602))] {
            var bytes = original
            let (ndb, context, block, records) = try pcRecords(bytes, of: searchFolder)
            let id: UInt16 = problem.property == 0x360A ? 0x360A : 0x3602
            try patchBlock(&bytes, ndb, block.bid, at: try record(id, in: context, at: records) + offset, new)
            let problems = try FileCheck(data: Data(bytes)).problems
            XCTAssertTrue(problems.contains(problem), "\(problems)")
        }
    }

    /// [MS-PST] 2.4.8.4.2: the search activity list (NID 0x201) names the search folders. In a file Outlook 2007 or
    /// later has opened, which has node 0x6B6, it names every search folder except All Messages (NID 0x723), and
    /// nothing else, as Outlook 2007's Inbox Repair Tool requires. Outlook 2010 doesn't add All Messages. Outlook
    /// 2003's samples don't list their Content.Filter search folder (NID 0x2223), and aren't checked.
    func testSearchActivityList() throws {
        XCTAssertEqual([], try FileCheck(data: try getData(name: "outlook2003_encryption_none")).problems)

        let original = [UInt8](try getData(name: "outlook2007_encryption_none"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let list = NID(rawValue: 0x201)
        let node = try XCTUnwrap(try ndb.node(list))
        XCTAssertEqual([0x23, 0x22, 0x00, 0x00], [UInt8](try ndb.readData(dataBid: node.dataBid)))
        XCTAssertEqual([], try FileCheck(data: Data(original)).problems)

        // The list names a folder that isn't in the file, in place of the Content.Filter folder.
        var bytes = original
        try patchBlock(&bytes, ndb, node.dataBid, at: 0, [0x23, 0x81, 0x00, 0x00])
        XCTAssertEqual(Set(try FileCheck(data: Data(bytes)).problems), [
            FileCheck.Problem(.searchActivityListNamesNoFolder(NID(rawValue: 0x8123)), at: .node(list), row: 0),
            FileCheck.Problem(.notInSearchActivityList, at: .node(NID(rawValue: 0x2223))),
        ])

        // The list names All Messages, which is a search folder, in place of the Content.Filter folder.
        bytes = original
        try patchBlock(&bytes, ndb, node.dataBid, at: 0, [0x23, 0x07, 0x00, 0x00])
        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems, [FileCheck.Problem(.notInSearchActivityList, at: .node(NID(rawValue: 0x2223)))])

        // Outlook 2010's file, without All Messages: an empty list leaves out the Content.Filter folder.
        let outlook2010 = [UInt8](try getData(name: "outlook2010_encryption_none"))
        let ndb2010 = try PstFile(data: Data(outlook2010)).nodeDatabase
        XCTAssertNil(try ndb2010.node(NID(rawValue: 0x723)))
        XCTAssertEqual([], try FileCheck(data: Data(outlook2010)).problems)
        bytes = outlook2010
        let node2010 = try XCTUnwrap(try ndb2010.node(list))
        try patchBlock(&bytes, ndb2010, node2010.dataBid, at: 0, [0x23, 0x81, 0x00, 0x00])
        XCTAssertEqual(Set(try FileCheck(data: Data(bytes)).problems), [
            FileCheck.Problem(.searchActivityListNamesNoFolder(NID(rawValue: 0x8123)), at: .node(list), row: 0),
            FileCheck.Problem(.notInSearchActivityList, at: .node(NID(rawValue: 0x2223))),
        ])

        // Outlook closed this file with its search work waiting in the search management queue, and the list is
        // empty. Outlook 2010's Inbox Repair Tool reports the Content.Filter folder missing from it.
        let waiting = try FileCheck(data: try getData(name: "backup"))
        XCTAssertFalse(waiting.problems.contains { $0.kind == .notInSearchActivityList }, "\(waiting.problems)")
    }

    /// [MS-PST] 2.4.8.1.1, 2.4.8.2.5, 2.4.8.3: the search management queue's SUDs. A SUD is wFlags (2 bytes),
    /// wSUDType (2) and SUDData (16), and a SUD_SRCH_ADD's data starts with its search folder's NID. The queue
    /// node's nidParent is the byte offset of its head.
    func testSearchManagementQueue() throws {
        let original = [UInt8](try getData(name: "outlook2003_encryption_none"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let queue = NID(rawValue: 0x1E1)
        let node = try XCTUnwrap(try ndb.node(queue))
        XCTAssertEqual([], try FileCheck(data: Data(original)).problems)

        var bytes = original
        try patchBlock(&bytes, ndb, node.dataBid, at: 4, [0x23, 0x81, 0x00, 0x00])
        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems, [FileCheck.Problem(.missingSearchObject(NID(rawValue: 0x8123)), at: .node(queue), row: 0)])

        bytes = original
        try patchBlock(&bytes, ndb, node.dataBid, at: 2, [0x00, 0x00])
        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems, [FileCheck.Problem(.invalidSudType(0), at: .node(queue), row: 0)])

        // An ANSI NBTENTRY is nid, bidData, bidSub and nidParent, 4 bytes each. The queue holds one SUD, so its head
        // can be 0 or 20.
        for (head, valid) in [(UInt32(20), true), (7, false), (40, false)] {
            bytes = original
            let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFNBT, ptype: .nodeBTree, key: 0x1E1)
            try patchPage(&bytes, pageOffset: pageOffset, at: entry + 12, withUnsafeBytes(of: head.littleEndian, Array.init))
            XCTAssertEqual(try FileCheck(data: Data(bytes)).problems, valid ? [] : [FileCheck.Problem(.invalidQueueHead(head: head, cbData: 20), at: .node(queue))], "\(head)")
        }
    }

    /// [MS-PST] 2.2.2.7.7.4: a Unicode NBT entry's NID is a 4-byte NID extended to 8 bytes, so its top four bytes
    /// are zero. Outlook leaves other values in the entry's dwPadding, which MS-PST says MUST be zero, so that
    /// isn't reported.
    func testNbtEntryNidIsExtendedWithZeros() throws {
        let original = [UInt8](try getData(name: "outlook2003unicode_empty"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        XCTAssertEqual(ndb.type, .unicode)
        let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFNBT, ptype: .nodeBTree, key: 0x1E1)
        // A Unicode NBTENTRY is nid (8 bytes), bidData (8), bidSub (8), nidParent (4) and dwPadding (4). A Unicode
        // page's CRC covers its first 496 bytes and is at 500.
        func patched(_ offset: Int, _ new: [UInt8]) -> Data {
            var bytes = original
            bytes.replaceSubrange(pageOffset + entry + offset ..< pageOffset + entry + offset + new.count, with: new)
            let crc = CRC32.compute(bytes[pageOffset ..< pageOffset + 496])
            bytes.replaceSubrange(pageOffset + 500 ..< pageOffset + 504, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
            return Data(bytes)
        }
        let problems = try FileCheck(data: patched(4, [0x4B])).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.notZero(field: "NBTENTRY.dwNidExtended", value: 0x4B), at: .page(offset: UInt64(pageOffset)))), "\(problems)")
        XCTAssertEqual([], try FileCheck(data: patched(28, [0x02])).problems)
    }

    /// Top of Personal Folders' contents table (0x802E) in outlook2003unicode_encryption_none, with its bidSub naming
    /// block 0x9C, a heap. Read as an SLBLOCK, the heap's first bytes give a btype of 0x4E and a cEnt of 48,364, far
    /// more entries than its 90 bytes hold. Outlook 2010's MSPST32 looks a subnode up there by binary search without
    /// checking either, reads past the block and crashes (OutlookBugs.md). Outlook 2003 and 2007 open the file.
    /// PstReader refuses the folder's contents table, and the check reports the node.
    func testSubnodeBTreeThatIsAHeap() throws {
        var bytes = [UInt8](try getData(name: "outlook2003unicode_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFNBT, ptype: .nodeBTree, key: 0x802E)
        // A Unicode NBTENTRY's bidSub is 16 bytes in. A Unicode page's CRC covers its first 496 bytes and is at 500.
        bytes.replaceSubrange(pageOffset + entry + 16 ..< pageOffset + entry + 24, with: [0x9C, 0, 0, 0, 0, 0, 0, 0])
        let crc = CRC32.compute(bytes[pageOffset ..< pageOffset + 496])
        bytes.replaceSubrange(pageOffset + 500 ..< pageOffset + 504, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
        let pst = try PstFile(data: Data(bytes))
        let top = try XCTUnwrap(try pst.getRootFolder().children.first { $0.nid.rawValue == 0x8022 })
        XCTAssertNil(top.propertiesError)
        XCTAssertThrowsError(try top.getMessages()) {
            guard case .invalidBtype(btype: 0x4E)? = $0 as? PstReadError else { return XCTFail("\($0)") }
        }
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.invalidBtype(btype: 0x4E)), at: .node(NID(rawValue: 0x802E)))), "\(problems)")
    }

    /// [MS-PST] 2.4.4.4.1 and 2.4.8.6.2.1 give the types of a table's required columns. In an ANSI file a string
    /// column is PtypString8.
    func testRequiredColumnsHaveTheirTypes() throws {
        let original = [UInt8](try getData(name: "outlook2003_encryption_none"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        // An ANSI TCINFO's column descriptions start 22 bytes in, 8 bytes each, with the tag's type then its ID.
        func column(_ nid: UInt32, _ tag: UInt32) throws -> (bid: BID, offset: Int) {
            let table = try TableContext(ndb, nid: NID(rawValue: nid))
            let index = try XCTUnwrap(table.tcInfo.rgTCOLDESC.firstIndex { UInt32($0.tag.id) << 16 | UInt32($0.tag.rawType) == tag })
            let node = try XCTUnwrap(try ndb.node(NID(rawValue: nid)))
            return (node.dataBid, try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes.lowerBound + 22 + 8 * index)
        }

        var bytes = original
        var place = try column(0x60D, 0x3001001E)
        try patchBlock(&bytes, ndb, place.bid, at: place.offset, [0x48, 0x00])
        var problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.wrongColumnType(expected: 0x001E, actual: 0x0048), at: .node(NID(rawValue: 0x60D)), property: 0x3001)), "\(problems)")

        bytes = original
        place = try column(0x610, 0x67F10003)
        try patchBlock(&bytes, ndb, place.bid, at: place.offset + 2, [0xF0, 0x67])
        problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.missingColumn, at: .node(NID(rawValue: 0x610)), property: 0x67F1)), "\(problems)")
    }

    /// [MS-PST] 2.4.4.3: a contents table row's subject is the message's. A message whose PidTagSubject is
    /// stored as another property has none.
    func testRowWithAValueItsObjectLacks() throws {
        var bytes = [UInt8](try getData(name: "outlook2003_deleted"))
        let message = NID(rawValue: 0x200024)
        let (ndb, context, block, records) = try pcRecords(bytes, of: message)
        try patchBlock(&bytes, ndb, block.bid, at: try record(0x0037, in: context, at: records), [0x46, 0x00])
        let folder = try XCTUnwrap(try XCTUnwrap(try ndb.node(message)).parentNid)
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains {
            guard case let .rowDiffers(inObject, _) = $0.kind else { return false }
            return inObject == "nil" && $0.location == .node(NID(type: .contentsTable, nid: folder)) && $0.property == 0x0037
        }, "\(problems)")
    }

    /// [MS-PST] 2.2.2.6: MSPST32 sets dwReserved1 and dwReserved2 while it has a file open and clears them when it
    /// closes it. Outlook98Backup.pst was copied, or left, with them set.
    func testFileMarkedOpen() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        XCTAssertEqual([], try FileCheck(data: Data(bytes)).problems)

        // dwReserved1 and dwReserved2, at 0x10, as they are in Outlook98Backup.pst. dwCRCPartial covers
        // them, in an ANSI header as in a Unicode one.
        bytes.replaceSubrange(0x10 ..< 0x18, with: [0xB0, 0x99, 0, 0, 0x04, 0xB5, 0x04, 0])
        withUnsafeBytes(of: CRC32.compute(bytes[8 ..< 479]).littleEndian) { bytes.replaceSubrange(4 ..< 8, with: $0) }
        let expected = [FileCheck.Problem(.markedOpen(dwReserved1: 0x99B0, dwReserved2: 0x4B504), at: .header)]
        XCTAssertEqual(expected, try FileCheck(data: Data(bytes)).problems)
        XCTAssertNoThrow(try PstFile(data: Data(bytes)).getRootFolder())

        let backup = try FileCheck(data: try getData(name: "Outlook98Backup")).problems
        XCTAssertEqual(expected, backup.filter { $0.location == .header })
    }

    /// [MS-PST] 2.2.2.7.1: a BTree page's trailer gives the page's BID, the one its parent page's entry gives.
    /// MSPST32 refuses a file where they differ, from either side. PstReader reads it.
    func testPageBidDiffersFromItsParentEntry() throws {
        let original = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(original)).nodeDatabase
        let root = ndb.header.root.BREFNBT
        let rootPage = try ndb.page(offset: root.ib, bid: root.bid, ptype: .nodeBTree)
        guard case let .intermediate(entries) = rootPage.entries else {
            return XCTFail("The NBT's root is a leaf")
        }
        let child = entries[0].BREF
        let expected = [FileCheck.Problem(.pageBidDiffers(inTrailer: child.bid.rawValue, inReference: 0x7F), at: .page(offset: child.ib.rawValue))]

        // An ANSI BTENTRY is btkey (4), then a BREF: bid (4), ib (4).
        var parentChanged = original
        try patchPage(&parentChanged, pageOffset: Int(root.ib.rawValue), at: 4, [0x7F, 0, 0, 0])
        XCTAssertEqual(try FileCheck(data: Data(parentChanged)).problems, expected)
        XCTAssertNoThrow(try PstFile(data: Data(parentChanged)).getRootFolder())

        // An ANSI PAGETRAILER is ptype (1), ptypeRepeat (1), wSig (2), bid (4), dwCRC (4), at 500. wSig is the
        // signature of the page's offset and BID, and the CRC doesn't cover the trailer.
        var trailerChanged = original
        let wSig = ndb.signature(ib: child.ib.rawValue, bid: 0x7F)
        trailerChanged.replaceSubrange(Int(child.ib.rawValue) + 502 ..< Int(child.ib.rawValue) + 508, with: [UInt8(wSig & 0xFF), UInt8(wSig >> 8), 0x7F, 0, 0, 0])
        XCTAssertEqual(try FileCheck(data: Data(trailerChanged)).problems, [FileCheck.Problem(.pageBidDiffers(inTrailer: 0x7F, inReference: child.bid.rawValue), at: .page(offset: child.ib.rawValue))])
    }

    /// [MS-PST] 2.2.2.2: writers set a BID's reserved bit to zero. MSPST32 ignores the bit in an NBT entry, and so
    /// does PstReader.
    func testReservedBitInAnNBTEntry() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let bid = try XCTUnwrap(try ndb.node(NID(rawValue: 0x21))).dataBid
        let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFNBT, ptype: .nodeBTree, key: 0x21)
        // An ANSI NBTENTRY is nid, bidData, bidSub and nidParent, 4 bytes each.
        try patchPage(&bytes, pageOffset: pageOffset, at: entry + 4, withUnsafeBytes(of: UInt32(bid.rawValue | 1).littleEndian, Array.init))

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [FileCheck.Problem(.reservedBitSet(field: "NBTENTRY.bidData", bid: bid.rawValue | 1), at: .node(NID(rawValue: 0x21)))])
    }

    /// [MS-PST] 2.2.2.2: a block whose BBT entry has the reserved bit set can't be found, by MSPST32 or by
    /// PstReader.
    func testReservedBitInABBTEntry() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let bid = try XCTUnwrap(try ndb.node(NID(rawValue: 0x21))).dataBid
        let (pageOffset, entry) = try leafEntry(ndb, root: ndb.header.root.BREFBBT, ptype: .blockBTree, key: bid.rawValue)
        // An ANSI BBTENTRY is BREF (8), cb (2), cRef (2), and a BREF is bid (4), ib (4).
        try patchPage(&bytes, pageOffset: pageOffset, at: entry, withUnsafeBytes(of: UInt32(bid.rawValue | 1).littleEndian, Array.init))

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.reservedBitSet(field: "BBTENTRY.bid", bid: bid.rawValue | 1), at: .block(BID(rawValue: bid.rawValue | 1, type: .ansi)))), "\(problems)")
    }

    /// [MS-PST] 2.2.2.2: a block's trailer gives its BID with the reserved bit clear.
    func testReservedBitInABlockTrailer() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let bid = try XCTUnwrap(try ndb.node(NID(rawValue: 0x21))).dataBid
        let block = try XCTUnwrap(try ndb.block(bid))
        // An ANSI BLOCKTRAILER is cb (2), wSig (2), bid (4), dwCRC (4), at the end of the block's 64-byte units.
        // wSig is the signature of the block's offset and BID.
        let trailer = Int(block.offset) + (block.size + 12 + 63) / 64 * 64 - 12
        let wSig = ndb.signature(ib: block.offset, bid: bid.rawValue | 1)
        bytes.replaceSubrange(trailer + 2 ..< trailer + 4, with: withUnsafeBytes(of: wSig.littleEndian, Array.init))
        bytes.replaceSubrange(trailer + 4 ..< trailer + 8, with: withUnsafeBytes(of: UInt32(bid.rawValue | 1).littleEndian, Array.init))

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [FileCheck.Problem(.reservedBitSet(field: "BLOCKTRAILER.bid", bid: bid.rawValue | 1), at: .block(bid))])
    }

    // MARK: - Values and property types

    /// The message store's property context, and where its BTH records are.
    private func storeRecords(_ bytes: [UInt8]) throws -> (ndb: NodeDatabase, context: PropertyContext, block: BlockEntry, records: Range<Int>) {
        return try pcRecords(bytes, of: NID.SpecialInternal.messageStore)
    }

    /// A node's PC, its block, and where its BTH records are in the block.
    private func pcRecords(_ bytes: [UInt8], of nid: NID) throws -> (ndb: NodeDatabase, context: PropertyContext, block: BlockEntry, records: Range<Int>) {
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let node = try XCTUnwrap(try ndb.node(nid))
        let context = try PropertyContext.read(ndb, nid: node.nid)
        var header = DataStream(try context.heap.data(try XCTUnwrap(context.heap.userRoot)))
        let records = try context.heap.range(of: try BTHHEADER(dataStream: &header, type: ndb.type).hidRoot).bytes
        return (ndb, context, try XCTUnwrap(try ndb.block(node.dataBid)), records)
    }

    /// Where a property's PC record is: an ANSI record is wPropId (2), wPropType (2) and dwValueHnid (4).
    private func record(_ id: UInt16, in context: PropertyContext, at records: Range<Int>) throws -> Int {
        return records.lowerBound + 8 * (try XCTUnwrap(context.records.firstIndex { $0.wPropId == id }))
    }

    /// [MS-PST] 2.3.3.2: an HNID that isn't an HID names a subnode, and the message store has none. Outlook 97's
    /// MSPST32 refuses the store. Reading the value throws, and recovery leaves it out and says so.
    func testValueInAMissingSubnode() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, context, block, records) = try storeRecords(bytes)
        try patchBlock(&bytes, ndb, block.bid, at: try record(0x0FF9, in: context, at: records) + 4, [0x41, 0x01, 0, 0])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.noSuchNode(nid: 0x141)), at: .node(NID.SpecialInternal.messageStore), property: 0x0FF9)), "\(problems)")

        var strict = DataStream(Data(bytes))
        let strictStore = try PropertyContext.read(try NodeDatabase(dataStream: &strict), nid: NID.SpecialInternal.messageStore)
        XCTAssertThrowsError(try strictStore.properties.getProperty(id: 0x0FF9)) { error in
            XCTAssertEqual(error as? PstReadError, .noSuchNode(nid: 0x141))
        }
        var recovering = DataStream(Data(bytes))
        let recoveringDatabase = try NodeDatabase(dataStream: &recovering, recovers: true)
        let recoveredStore = try PropertyContext.read(recoveringDatabase, nid: NID.SpecialInternal.messageStore)
        XCTAssertNil(try recoveredStore.properties.getProperty(id: 0x0FF9))
        XCTAssertEqual(try recoveredStore.properties.getProperty(id: 0x3001) as? String, "Personal Folders")
        XCTAssertEqual(recoveringDatabase.problems, [ReadProblem(error: .noSuchNode(nid: 0x141), recovery: .leftOut)])
    }

    /// [MS-PST] 2.3.1.1: hidIndex MUST NOT be zero. Only the HID that is all zero is empty: a zero hidIndex with
    /// another hidBlockIndex is corrupt. Outlook 97's MSPST32 gives MAPI_E_CORRUPT_DATA for the value and reads the
    /// object's other values; its Inbox Repair Tool logs an invalid HNID.
    func testZeroHidIndexInAnotherBlock() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let searchRoot = NID(rawValue: 0x8062)
        let (ndb, context, block, records) = try pcRecords(bytes, of: searchRoot)
        let comment = try record(0x3004, in: context, at: records)
        XCTAssertEqual(0, context.records.first { $0.wPropId == 0x3004 }?.dwValueHnid.rawValue)
        XCTAssertEqual("", try context.properties.getProperty(id: 0x3004) as? String)
        // The HNID's last byte is hidBlockIndex's high byte: 0xD7000000.
        try patchBlock(&bytes, ndb, block.bid, at: comment + 7, [0xD7])

        let error = PstReadError.invalidHid(hidBlockIndex: 0xD700, hidIndex: 0)
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(error), at: .node(searchRoot), property: 0x3004)), "\(problems)")

        // As with any value that can't be read, in recovery too.
        for recovers in [false, true] {
            var dataStream = DataStream(Data(bytes))
            let damaged = try PropertyContext.read(try NodeDatabase(dataStream: &dataStream, recovers: recovers), nid: searchRoot)
            XCTAssertThrowsError(try damaged.properties.getProperty(id: 0x3004)) { XCTAssertEqual($0 as? PstReadError, error) }
            XCTAssertEqual("Search Root", try damaged.properties.getProperty(id: 0x3001) as? String)
        }
    }

    /// [MS-PST] 2.6.2.1.3: a heap's allocations are tightly packed, with the page map after them at an even offset.
    /// Outlook 97's Inbox Repair Tool reports a page map anywhere else. MSPST32 reads a last allocation that ends
    /// short of the page map, and gives MAPI_E_CORRUPT_STORE for one that runs into it. PstReader
    /// throws invalidHid for that one.
    func testMisplacedPageMap() throws {
        let original = [UInt8](try getData(name: "outlook97_folders"))
        let folder = NID(rawValue: 0x8542)
        let (ndb, context, block, _) = try pcRecords(original, of: folder)
        let heapBlock = try XCTUnwrap(context.heap.blocks.first)
        XCTAssertEqual(76, heapBlock.ibHnpm)
        XCTAssertEqual([12, 20, 60, 68, 76], heapBlock.pageMap.rgibAlloc)
        // The last allocation is the container class.
        XCTAssertEqual(0x80, context.records.first { $0.wPropId == 0x3613 }?.dwValueHnid.rawValue)
        XCTAssertEqual("IPF.Note", try context.properties.getProperty(id: 0x3613) as? String)
        XCTAssertEqual([], try FileCheck(data: Data(original)).problems.filter { problem in
            if case .misplacedPageMap = problem.kind { return true } else { return false }
        })
        // The page map: cAlloc, cFree, then rgibAlloc.
        let end = Int(heapBlock.ibHnpm) + 4 + 2 * (heapBlock.pageMap.rgibAlloc.count - 1)

        for (allocationsEnd, value) in [(UInt16(74), "IPF.No"), (77, nil), (78, nil)] {
            var bytes = original
            try patchBlock(&bytes, ndb, block.bid, at: end, [UInt8(allocationsEnd), 0])

            let problems = try FileCheck(data: Data(bytes)).problems
            XCTAssertTrue(problems.contains(FileCheck.Problem(.misplacedPageMap(ibHnpm: 76, allocationsEnd: allocationsEnd), at: .node(folder))), "\(problems)")

            let damaged = try PropertyContext.read(try PstFile(data: Data(bytes)).nodeDatabase, nid: folder)
            XCTAssertEqual("Child 26", try damaged.properties.getProperty(id: 0x3001) as? String)
            if let value {
                XCTAssertEqual(value, try damaged.properties.getProperty(id: 0x3613) as? String)
            } else {
                XCTAssertThrowsError(try damaged.properties.getProperty(id: 0x3613)) {
                    XCTAssertEqual($0 as? PstReadError, .invalidHid(hidBlockIndex: 0, hidIndex: 4))
                }
            }
        }
        XCTAssertEqual("node 0x8542: misplacedPageMap(ibHnpm: 76, allocationsEnd: 77) ([MS-PST] 2.3.1.5, 2.6.2.1.3)",
                       FileCheck.Problem(.misplacedPageMap(ibHnpm: 76, allocationsEnd: 77), at: .node(folder)).description)
    }

    /// [MS-PST] 2.3.1.5: a heap's cFree is the number of its freed allocations, which have length 0. Outlook 97's to
    /// 2007's MSPST32 read a heap whose cFree is wrong, but refuse the store when they allocate in it. Outlook 2010's
    /// calls DebugBreak, which ends the process.
    func testWrongFreeCount() throws {
        let original = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, context, block, _) = try storeRecords(original)
        let heapBlock = try XCTUnwrap(context.heap.blocks.first)
        XCTAssertEqual(0, heapBlock.pageMap.cFree)
        XCTAssertFalse(zip(heapBlock.pageMap.rgibAlloc, heapBlock.pageMap.rgibAlloc.dropFirst()).contains { $0 == $1 })
        XCTAssertEqual([], try FileCheck(data: Data(original)).problems)

        for cFree in [UInt16(1), heapBlock.pageMap.cAlloc + 1] {
            var bytes = original
            // The page map: cAlloc, cFree, then rgibAlloc.
            try patchBlock(&bytes, ndb, block.bid, at: Int(heapBlock.ibHnpm) + 2, [UInt8(cFree & 0xFF), UInt8(cFree >> 8)])
            XCTAssertEqual([FileCheck.Problem(.wrongFreeCount(cFree: cFree, freed: 0), at: .node(NID.SpecialInternal.messageStore))],
                           try FileCheck(data: Data(bytes)).problems)
            XCTAssertNoThrow(try PstFile(data: Data(bytes)).getRootFolder())
        }
    }

    /// [MS-PST] 2.3.3.3: a record's wPropType is a type [MS-OXCDATA] 2.11.1 defines; 0x0009 isn't one.
    func testUndefinedPropertyType() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, context, block, records) = try storeRecords(bytes)
        try patchBlock(&bytes, ndb, block.bid, at: try record(0x35DF, in: context, at: records) + 2, [0x09, 0])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalidPropertyType(0x0009), at: .node(NID.SpecialInternal.messageStore), property: 0x35DF)), "\(problems)")
    }

    /// [MS-OXPROPS]: the store's folder entry IDs are PtypBinary. MSPST32 refuses a store whose
    /// PidTagViewsEntryId is stored as PtypNull, though reading it gives nothing wrong. PtypNull is also a type Outlook
    /// doesn't store.
    func testStoreEntryIdOfTheWrongType() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, context, block, records) = try storeRecords(bytes)
        try patchBlock(&bytes, ndb, block.bid, at: try record(0x35E5, in: context, at: records) + 2, [0x01, 0])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems, [
            FileCheck.Problem(.unstoredPropertyType(0x0001), at: .node(NID.SpecialInternal.messageStore), property: 0x35E5),
            FileCheck.Problem(.wrongPropertyType(expected: 0x0102, actual: 0x0001), at: .node(NID.SpecialInternal.messageStore), property: 0x35E5),
        ])
    }

    /// [MS-PST] 2.4.3.2: an entry ID's rgbFlags are zero. MSPST32 doesn't open the folder that the store's
    /// PidTagIpmSubtreeEntryId names when they aren't.
    func testStoreEntryIdWithFlags() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let file = try PstFile(data: Data(bytes))
        let span = try XCTUnwrap(try file.messageStore?.properties.location(id: 0x35E0)?.spans.first)
        XCTAssertFalse(try FileCheck(data: Data(bytes)).problems.contains { $0.kind == .unresolvedEntryId })
        try patchBlock(&bytes, file.nodeDatabase, span.bid, at: span.range.lowerBound, [0xFE, 0xFF, 0xFF, 0xFF])

        XCTAssertEqual(try FileCheck(data: Data(bytes)).problems,
                       [FileCheck.Problem(.unresolvedEntryId, at: .node(NID.SpecialInternal.messageStore), property: 0x35E0)])
    }

    // MARK: - Named property IDs

    /// [MS-PST] 2.4.2.2, 2.4.7: a property ID of 0x8000 or more is a named property's, so the named property map
    /// has an entry for it. outlook97_encryption_none's map is empty, so 0x8000 is unmapped; as the message's
    /// last record, PidTagSearchKey (0x300B), it keeps the records in order.
    func testUnmappedNamedProperty() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let message = NID(rawValue: 0x200024)
        let (ndb, context, block, records) = try pcRecords(bytes, of: message)
        XCTAssertEqual(0x300B, context.records.last?.wPropId)
        XCTAssertEqual(0, try PstFile(data: Data(bytes)).namedPropertyMap().entries.count)
        try patchBlock(&bytes, ndb, block.bid, at: try record(0x300B, in: context, at: records), [0x00, 0x80])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems.filter { $0.kind == .unmappedNamedProperty },
                       [FileCheck.Problem(.unmappedNamedProperty, at: .node(message), property: 0x8000)])
        XCTAssertEqual("node 0x200024, property 0x8000: unmappedNamedProperty ([MS-PST] 2.4.2.2, 2.4.7)",
                       FileCheck.Problem(.unmappedNamedProperty, at: .node(message), property: 0x8000).description)
    }

    /// A table column for an unmapped named property ID is listed when a row has a value in it. The root hierarchy
    /// table's last column, PidTagLtpRowVer (0x67F3), has a value in every row.
    func testUnmappedNamedPropertyColumn() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let column = try XCTUnwrap(table.columns.firstIndex { $0.tag.id == 0x67F3 })
        XCTAssertEqual(column, table.columns.count - 1)
        let tcInfo = try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes
        // TCINFO's columns start at 22; each starts with its tag, type then ID.
        try patchBlock(&bytes, ndb, block.bid, at: tcInfo.lowerBound + 22 + column * 8 + 2, [0x00, 0x80])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertEqual(problems.filter { $0.kind == .unmappedNamedProperty },
                       [FileCheck.Problem(.unmappedNamedProperty, at: .node(NID(rawValue: 0x12D)), property: 0x8000)])
    }

    /// Aspose.Email stores named properties its map doesn't have on messages and in contents tables.
    func testAsposeUnmappedNamedProperties() throws {
        let problems = try FileCheck(data: try getData(name: "test")).problems.filter { $0.kind == .unmappedNamedProperty }
        XCTAssertEqual(1213, problems.count)
        XCTAssertTrue(problems.contains(FileCheck.Problem(.unmappedNamedProperty, at: .node(NID(rawValue: 0x200044)), property: 0x80DF)))
        XCTAssertTrue(problems.contains(FileCheck.Problem(.unmappedNamedProperty, at: .node(NID(rawValue: 0x810E)), property: 0x80B1)))
    }

    /// Outlook leaves a contents table column for a named property ID that its map doesn't have, with no value in
    /// any row. The check follows Outlook, so it doesn't list such a column.
    func testOutlookEmptyUnmappedColumn() throws {
        for (name, table, id) in [("Outlook98Backup.pst", 0x802E, 0x8002), ("sample", 0x808E, 0x81F8)] as [(String, UInt32, UInt16)] {
            let data = try getData(name: name)
            let pst = try PstFile(data: data)
            let contents = try TableContext(pst.nodeDatabase, nid: NID(rawValue: table))
            XCTAssertTrue(contents.columns.contains { $0.tag.id == id }, name)
            XCTAssertNil(try pst.namedPropertyMap().entry(for: id), name)
            XCTAssertFalse(try contents.rows().contains { $0.properties.hasProperty(id: id) }, name)
            XCTAssertFalse(try FileCheck(data: data).problems.contains { $0.kind == .unmappedNamedProperty }, name)
        }
    }

    // MARK: - Tables

    /// [MS-PST] 2.4.4.4.1: PidTagLtpRowId is PtypInteger32. MSPST32 can't read the table's rows when it isn't.
    func testRowIdColumnOfTheWrongType() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let column = try XCTUnwrap(table.columns.firstIndex { $0.tag.id == 0x67F2 })
        let tcInfo = try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes
        // A column's tag is its type, then its ID; PtypErrorCode is 0x000A.
        try patchBlock(&bytes, ndb, block.bid, at: tcInfo.lowerBound + 22 + column * 8, [0x0A, 0])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalidColumn(.wrongType(rawType: 0x000A)), at: .node(NID(rawValue: 0x12D)), property: 0x67F2)), "\(problems)")
    }

    /// [MS-PST] 2.3.4.4.1: a row names its object in its PidTagLtpRowId cell. A row without it is left out when
    /// reading, as MSPST32 leaves it out, and the check lists it.
    func testRowWithoutItsRowId() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let matrix = try table.heap.range(of: try table.tcInfo.hnidRows.hid).bytes
        // Each row's CEB follows its 1-byte values, at TCI_1b; PidTagLtpRowId is iBit 0, the CEB's top bit.
        let ceb = matrix.lowerBound + Int(table.tcInfo.rgib.b1)
        try patchBlock(&bytes, ndb, block.bid, at: ceb, [bytes[Int(block.offset) + ceb] & 0x7F])

        let problems = try FileCheck(data: Data(bytes)).problems
        let rowId = try table.rowIndex()[0].dwRowID.rawValue
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.missingRowID(dwRowID: rowId)), at: .node(NID(rawValue: 0x12D)), row: 0)), "\(problems)")
        let subfolders = try PstFile(data: Data(bytes)).getRootFolder().children.map(\.nid.rawValue)
        XCTAssertEqual(subfolders.count, try table.rowIndex().count - 1)
        XCTAssertFalse(subfolders.contains(rowId))
    }

    /// [MS-PST] 2.3.2.1: an empty BTH has no levels. MSPST32 refuses a store whose receive folder table's
    /// empty row index says it has some.
    func testLevelsOnAnEmptyBTH() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        // The folder hierarchy table template has no rows.
        let node = try XCTUnwrap(try ndb.node(NID(rawValue: 0x60D)))
        let table = try TableContext(ndb, nid: node.nid)
        XCTAssertEqual(try table.rowIndex().count, 0)
        // BTHHEADER is bType, cbKey, cbEnt, then bIdxLevels.
        let header = try table.heap.range(of: table.tcInfo.hidRowIndex).bytes
        try patchBlock(&bytes, ndb, node.dataBid, at: header.lowerBound + 3, [1])

        // Every empty folder's hierarchy table shares the template's block, so each has the damage.
        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.notZero(field: "bIdxLevels", value: 1), at: .node(node.nid))), "\(problems)")
        XCTAssertTrue(problems.allSatisfy { $0.kind == .notZero(field: "bIdxLevels", value: 1) }, "\(problems)")
    }

    /// [MS-PST] 2.3.2.2, 2.3.2.3: a BTH's records are packed, so its allocation holds a whole number of them, and
    /// an index record points to the next level. With levels added to a row index whose leaf has 6-byte records,
    /// neither holds. Strict reading refuses the table; recovery reads it as it is and says what was wrong.
    func testRowIndexReadAsTheWrongLevel() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let header = try table.heap.range(of: table.tcInfo.hidRowIndex).bytes
        var stream = DataStream(try table.heap.data(table.tcInfo.hidRowIndex))
        let leafSize = try table.heap.data(try BTHHEADER(dataStream: &stream, type: ndb.type).hidRoot).count
        try patchBlock(&bytes, ndb, block.bid, at: header.lowerBound + 3, [1])

        let problems = try FileCheck(data: Data(bytes)).problems.filter { $0.location == .node(NID(rawValue: 0x12D)) }
        if leafSize % 8 != 0 {
            XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.invalidBthAllocation(size: leafSize, recordSize: 8)), at: .node(NID(rawValue: 0x12D)))), "\(problems)")
        } else {
            // Each record's hidNextLevel is a row's dwRowID read as an HID: the Search Root's, 0x8062, is
            // hidBlockIndex 0x8062 with hidIndex 0, which isn't the empty HID, so it's invalid.
            XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.invalidHid(hidBlockIndex: 0x8062, hidIndex: 0)), at: .node(NID(rawValue: 0x12D)))), "\(problems)")
        }

        var recovering = DataStream(Data(bytes))
        let recoveringDatabase = try NodeDatabase(dataStream: &recovering, recovers: true)
        _ = try TableContext(recoveringDatabase, nid: NID(rawValue: 0x12D)).rowIndex()
        XCTAssertFalse(recoveringDatabase.problems.isEmpty)
    }

    /// [MS-PST] 2.3.4.4: a row matrix in a heap allocation is a whole number of rows. MSPST32 refuses a store whose
    /// receive folder table's isn't.
    func testRowMatrixOfPartialRows() throws {
        var bytes = [UInt8](try getData(name: "outlook97_encryption_none"))
        let (ndb, table, block) = try rootHierarchyTable(bytes)
        let tcInfo = try table.heap.range(of: try XCTUnwrap(table.heap.userRoot)).bytes
        let matrix = try table.heap.data(try table.tcInfo.hnidRows.hid).count
        let rowSize = Int(table.tcInfo.rgib.bm) + 1
        XCTAssertNotEqual(matrix % rowSize, 0)
        // TCI_bm, the row size, is the fourth of TCINFO's rgib offsets, at 8.
        try patchBlock(&bytes, ndb, block.bid, at: tcInfo.lowerBound + 8, [UInt8(rowSize & 0xFF), UInt8(rowSize >> 8)])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains(FileCheck.Problem(.invalid(.invalidRowMatrixRemainder(size: matrix, rowSize: rowSize)), at: .node(NID(rawValue: 0x12D)))), "\(problems)")
    }

    // MARK: - Data trees

    /// [MS-PST] 2.2.2.8.3.2: an XXBLOCK's entries are XBLOCKs. An XBLOCK whose cLevel says it's an XXBLOCK names
    /// data blocks, which MSPST32 can't read. Recovery reads them as they are.
    func testDataBlockInAnXXBlock() throws {
        var bytes = [UInt8](try getData(name: "outlook97_many_messages"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        var found: (node: NodeEntry, xBlock: BlockEntry, child: BID)?
        for node in try ndb.nodes() where node.dataBid.rawValue != 0 {
            let tree = try ndb.dataTree(node.dataBid)
            if tree.internalBlocks.count == 1, let child = tree.dataBlocks.first {
                found = (node, tree.internalBlocks[0], child.bid)
                break
            }
        }
        let (node, xBlock, child) = try XCTUnwrap(found)
        // An XBLOCK is btype (1), then cLevel (1).
        try patchBlock(&bytes, ndb, xBlock.bid, at: 1, [2])

        let problems = try FileCheck(data: Data(bytes)).problems
        XCTAssertTrue(problems.contains { $0.kind == .invalid(.dataBlockInXXBlock(bid: child.rawValue)) }, "\(problems)")

        var recovering = DataStream(Data(bytes))
        let recoveringDatabase = try NodeDatabase(dataStream: &recovering, recovers: true)
        XCTAssertEqual(try recoveringDatabase.readData(dataBid: node.dataBid), try ndb.readData(dataBid: node.dataBid))
        XCTAssertTrue(recoveringDatabase.problems.contains(ReadProblem(error: .dataBlockInXXBlock(bid: child.rawValue), recovery: .readAnyway)))
    }

    // MARK: - Damaging ANSI files

    /// Writes `new` into a block's data at `offset` and recomputes the block's CRC. The block must be unencrypted:
    /// an internal block, or any block of a file without encryption.
    private func patchBlock(_ bytes: inout [UInt8], _ ndb: NodeDatabase, _ bid: BID, at offset: Int, _ new: [UInt8]) throws {
        XCTAssertEqual(ndb.type, .ansi)
        let block = try XCTUnwrap(try ndb.block(bid))
        let start = Int(block.offset)
        bytes.replaceSubrange(start + offset ..< start + offset + new.count, with: new)
        // An ANSI BLOCKTRAILER is cb (2), wSig (2), bid (4), dwCRC (4), at the end of the block's 64-byte units.
        let trailer = start + (block.size + 12 + 63) / 64 * 64 - 12
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        bytes.replaceSubrange(trailer + 8 ..< trailer + 12, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }

    /// Writes `new` into an ANSI BTree page at `offset` and recomputes the page's CRC, which covers its first 500
    /// bytes and is at 508.
    private func patchPage(_ bytes: inout [UInt8], pageOffset: Int, at offset: Int, _ new: [UInt8]) throws {
        bytes.replaceSubrange(pageOffset + offset ..< pageOffset + offset + new.count, with: new)
        let crc = CRC32.compute(bytes[pageOffset ..< pageOffset + 500])
        bytes.replaceSubrange(pageOffset + 508 ..< pageOffset + 512, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }

    /// The offset of the leaf page holding `key`, and the offset of its entry in the page.
    private func leafEntry(_ ndb: NodeDatabase, root: BREF, ptype: PageType, key: UInt64) throws -> (page: Int, entry: Int) {
        var ref = root
        while true {
            let page = try ndb.page(offset: ref.ib, bid: ref.bid, ptype: ptype)
            let cbEnt = Int(page.page.cbEnt)
            switch page.entries {
            case let .intermediate(entries):
                ref = try XCTUnwrap(entries.last { $0.btkey <= key }).BREF
            case let .nodes(entries):
                let index = try XCTUnwrap(entries.firstIndex { UInt64($0.nid.rawValue) == key })
                return (Int(ref.ib.rawValue), index * cbEnt)
            case let .blocks(entries):
                let index = try XCTUnwrap(entries.firstIndex { $0.BREF.bid.rawValue & ~1 == key & ~1 })
                return (Int(ref.ib.rawValue), index * cbEnt)
            }
        }
    }
}
