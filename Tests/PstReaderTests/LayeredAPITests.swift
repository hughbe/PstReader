//
//  LayeredAPITests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI
import XCTest
import PstReader

/// The node database, heap, PC and TC layers, through the public API only. The expected values come from a separate
/// parser of the same files, written from MS-PST in Python: outlook97_attachments.pst has 50 nodes and 48 blocks;
/// its NBT has pages at 0x5400, 0x6800 (the root) and 0x6C00, and its BBT at 0x4800, 0x6600 and 0x6E00.
final class LayeredAPITests: XCTestCase {
    private func open(_ name: String) throws -> PstFile {
        return try PstFile(data: try getData(name: name))
    }

    private func bid(_ rawValue: UInt64, _ db: NodeDatabase) -> BID {
        return BID(rawValue: rawValue, type: db.type)
    }

    func testHeaderLeadsToTheRootPages() throws {
        let db = try open("outlook97_attachments").nodeDatabase
        XCTAssertEqual(.ansi, db.type)
        XCTAssertEqual(0x6800, db.header.root.BREFNBT.ib.rawValue)
        XCTAssertEqual(0x6800, try db.nodeBTreePages().first?.offset)
    }

    func testPagesNodesAndBlocks() throws {
        let db = try open("outlook97_attachments").nodeDatabase
        let nodePages = try db.nodeBTreePages()
        let blockPages = try db.blockBTreePages()
        XCTAssertEqual([0x6800, 0x5400, 0x6C00], nodePages.map(\.offset))
        XCTAssertEqual(Set([0x4800, 0x6600, 0x6E00]), Set(blockPages.map(\.offset)))
        XCTAssertTrue((nodePages + blockPages).allSatisfy(\.crcMatches))

        // Every entry of the leaf pages is found by a lookup, and is the same entry.
        let nodes = try db.nodes()
        XCTAssertEqual(50, nodes.count)
        for node in nodes {
            XCTAssertEqual(node, try db.node(node.nid))
        }
        let blocks = try db.blocks()
        XCTAssertEqual(48, blocks.count)
        for block in blocks {
            XCTAssertEqual(block, try db.block(block.bid))
            XCTAssertNoThrow(try db.checkTrailer(of: block), "\(block)")
            XCTAssertEqual(block.bid.rawValue & ~1, try db.trailer(of: block).bid.rawValue & ~1)
            XCTAssertEqual(block.size, Int(try db.trailer(of: block).bb))
        }

        let store = try XCTUnwrap(try db.node(NID.SpecialInternal.messageStore))
        XCTAssertEqual(0x94, store.dataBid.rawValue)
        XCTAssertNil(store.subnodeBid)
        let storeBlock = try XCTUnwrap(try db.block(store.dataBid))
        XCTAssertEqual(30784, storeBlock.offset)
        XCTAssertEqual(336, storeBlock.size)
        XCTAssertFalse(storeBlock.isInternal)
    }

    /// outlook97_deleted.pst: Outlook 97 removed node 0x200164, a message in the folder it then deleted, from the
    /// NBT, but its entry is still in a leaf page's unused slots.
    func testUnusedEntriesKeepARemovedNode() throws {
        let db = try open("outlook97_deleted").nodeDatabase
        let current = Set(try db.nodes().map(\.nid.rawValue))
        XCTAssertFalse(current.contains(0x200164))
        XCTAssertNil(try db.node(NID(rawValue: 0x200164)))

        let unused = try db.nodeBTreePages().flatMap { page -> [NBTENTRY] in
            guard case let .nodes(entries) = page.unusedEntries else {
                return []
            }
            return entries
        }
        let removed = try XCTUnwrap(unused.first { $0.nid.rawValue == 0x200164 })
        XCTAssertEqual(0x8122, removed.nidParent.rawValue)
    }

    /// The big attachment's data is a data tree: an XBLOCK (0xDA, at 25344) over 7 data blocks holding 50,000 bytes.
    func testDataTree() throws {
        let db = try open("outlook97_attachments").nodeDatabase
        let tree = try db.dataTree(bid(0xDA, db))
        XCTAssertEqual(25344, tree.root.offset)
        XCTAssertTrue(tree.root.isInternal)
        XCTAssertEqual(50000, tree.lcbTotal)
        XCTAssertEqual([tree.root], tree.internalBlocks)
        XCTAssertEqual(7, tree.dataBlocks.count)
        XCTAssertEqual(50000, tree.dataBlocks.reduce(0) { $0 + $1.size })

        // The tree's data is its blocks' data, in order, and arrives the same in pieces.
        let data = try db.data(bid(0xDA, db))
        XCTAssertEqual(data, try tree.dataBlocks.reduce(into: Data()) { $0 += try db.data(of: $1) })
        var pieces = Data()
        try db.data(bid(0xDA, db)) { pieces += Data($0) }
        XCTAssertEqual(data, pieces)

        // With no encryption, a data block is stored as it reads.
        let first = try XCTUnwrap(tree.dataBlocks.first)
        XCTAssertEqual(try db.data(of: first), try db.storedData(of: first))
    }

    /// With compressible encryption, a block is stored encoded and reads decoded.
    func testEncodedBlocks() throws {
        let db = try open("outlook97_encryption_compressible").nodeDatabase
        let store = try XCTUnwrap(try db.node(NID.SpecialInternal.messageStore))
        let block = try XCTUnwrap(try db.block(store.dataBid))
        let decoded = try db.data(of: block)
        XCTAssertNotEqual(try db.storedData(of: block), decoded)
        // [MS-PST] 2.3.1.2: a heap's first block starts with HNHDR, whose bSig is 0xEC.
        XCTAssertEqual(0xEC, decoded[2])
        XCTAssertEqual(decoded, try db.data(store.dataBid))
    }

    func testHeapAndPropertyContext() throws {
        let pst = try open("outlook97_attachments")
        let db = pst.nodeDatabase
        let store = try PropertyContext.read(db, nid: NID.SpecialInternal.messageStore)
        XCTAssertEqual(.pc, store.heap.clientSignature)
        let userRoot = try XCTUnwrap(store.heap.userRoot)
        // [MS-PST] 2.3.2.1: a PC's BTHHEADER: bType 0xB5, cbKey 2, cbEnt 6.
        XCTAssertEqual(Data([0xB5, 0x02, 0x06]), try store.heap.data(userRoot).prefix(3))
        XCTAssertTrue(store.heap.allocations.contains { $0.hidIndex == userRoot.hidIndex && $0.hidBlockIndex == userRoot.hidBlockIndex })

        // The records are in order, and are the store's stored properties.
        let ids = store.records.map(\.wPropId)
        XCTAssertEqual(ids.sorted(), ids)
        XCTAssertEqual(ids, store.properties.propertyIds)
        let displayName = try XCTUnwrap(store.records.first { $0.wPropId == PropertyId.tagDisplayName.rawValue })
        XCTAssertEqual(.string8, displayName.wPropType)
        XCTAssertEqual("Personal Folders", try store.properties.getProperty(id: displayName.wPropId) as? String)
    }

    /// Top of Personal Folders' hierarchy table (0x802D) has a row for each of its four subfolders.
    func testTableContext() throws {
        let pst = try open("outlook97_attachments")
        let db = pst.nodeDatabase
        let table = try TableContext(db, nid: NID(rawValue: 0x802D))
        XCTAssertEqual(.tc, table.heap.clientSignature)
        XCTAssertEqual(6, table.columns.count)
        XCTAssertTrue(table.columns.contains { $0.tag.id == 0x3001 })

        let rows = try table.rows()
        XCTAssertEqual(try table.rowIndex().count, rows.count)
        XCTAssertTrue(rows.allSatisfy(\.hasLtpRowId))
        let top = try XCTUnwrap(try pst.getRootFolder().children.first { $0.displayName == "Top of Personal Folders" })
        XCTAssertEqual(Set(top.children.map(\.nid.rawValue)), Set(rows.map(\.nid.rawValue)))
        XCTAssertEqual(Set(top.children.compactMap(\.displayName)), Set(rows.compactMap { try? $0.properties.getProperty(id: 0x3001) as? String }))
    }

    /// A message's subnodes hold its recipient and attachment tables, and its attachments.
    func testSubnodesAndTheMessagingLayer() throws {
        let pst = try open("outlook97_attachments")
        let db = pst.nodeDatabase
        let top = try XCTUnwrap(try pst.getRootFolder().children.first { $0.displayName == "Top of Personal Folders" })
        let inbox = try XCTUnwrap(top.children.first { $0.displayName == "Inbox" })
        let message = try XCTUnwrap(try inbox.getMessages().first).getMessageDetails()

        let node = try XCTUnwrap(try db.node(message.nid))
        XCTAssertEqual(inbox.nid.rawValue, node.parentNid?.rawValue)
        let subnodes = try XCTUnwrap(try db.subnodes(of: node))
        XCTAssertNotNil(subnodes.node(NID.SpecialInternal.attachmentTable))
        XCTAssertEqual(Set(message.attachments.map(\.nid.rawValue)), Set(subnodes.entries.map(\.nid.rawValue)).intersection(message.attachments.map(\.nid.rawValue)))
        XCTAssertEqual(message.attachments.count, try TableContext(db, nid: NID.SpecialInternal.attachmentTable, in: subnodes).rows().count)

        // An attachment's PC is a subnode's.
        let attachment = try XCTUnwrap(message.attachments.first)
        let context = try PropertyContext.read(db, nid: attachment.nid, in: subnodes)
        XCTAssertEqual(try attachment.getAttachmentDetails().properties.propertyIds.filter { context.properties.propertyIds.contains($0) }, context.properties.propertyIds)
    }

    /// In every sample file that opens: each node and block the BTree pages list is found by a lookup, and each
    /// node's data reads the same block by block as in one piece.
    func testEveryFileReadsTheSameThroughEachLayer() throws {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil))
        let urls = enumerator.compactMap { $0 as? URL }.filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
        var files = 0
        var nodes = 0
        var blocks = 0
        for url in urls {
            guard let db = (try? PstFile(data: Data(contentsOf: url, options: .mappedIfSafe), password: .ignoreProtection))?.nodeDatabase else {
                continue
            }
            files += 1
            for block in try db.blocks() {
                XCTAssertEqual(block, try db.block(block.bid), url.lastPathComponent)
                blocks += 1
            }
            for node in try db.nodes() {
                XCTAssertEqual(node, try db.node(node.nid), url.lastPathComponent)
                nodes += 1
                guard let tree = try? db.dataTree(node.dataBid), let data = try? db.data(node.dataBid) else {
                    continue
                }
                let joined = try tree.dataBlocks.reduce(into: Data()) { $0 += try db.data(of: $1) }
                if let lcbTotal = tree.lcbTotal, Int(lcbTotal) != joined.count {
                    // The data is cut to lcbTotal, or padded to it.
                    XCTAssertEqual(joined.prefix(min(joined.count, Int(lcbTotal))), data.prefix(min(joined.count, Int(lcbTotal))), "\(url.lastPathComponent) \(node)")
                } else {
                    XCTAssertEqual(joined, data, "\(url.lastPathComponent) \(node)")
                }
            }
        }
        XCTAssertGreaterThan(files, 60)
        print("Checked \(nodes) nodes and \(blocks) blocks in \(files) files")
    }
}
