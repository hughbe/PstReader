//
//  NodeDatabase+Inspection.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import DataStream
import Foundation
import MAPI

/// A node: an entry of the NBT ([MS-PST] 2.2.2.7.7.4), or of a node's subnode BTree (an SLENTRY, 2.2.2.8.3.3.1.1).
public struct NodeEntry: Hashable, CustomStringConvertible, Sendable {
    /// The node's ID. Within a subnode BTree it's unique only among that node's subnodes.
    public let nid: NID
    /// The block holding the node's data, or the root of the data tree holding it.
    public let dataBid: BID
    /// The block holding the node's subnode BTree, if it has one.
    public let subnodeBid: BID?
    /// The parent node's ID, which the NBT keeps for the messaging layer: a folder's parent folder, or a message's
    /// folder. Subnodes have none.
    public let parentNid: NID?

    init(_ node: Node) {
        self.nid = NID(rawValue: UInt32(truncatingIfNeeded: node.key))
        self.dataBid = node.dataBid
        self.subnodeBid = node.subDataBid.rawValue == 0 ? nil : node.subDataBid
        self.parentNid = node.parent
    }

    public var description: String {
        var s = "node 0x\(String(nid.rawValue, radix: 16, uppercase: true)) data 0x\(String(dataBid.rawValue, radix: 16, uppercase: true))"
        if let subnodeBid = subnodeBid {
            s += " subnodes 0x\(String(subnodeBid.rawValue, radix: 16, uppercase: true))"
        }
        if let parentNid = parentNid {
            s += " parent 0x\(String(parentNid.rawValue, radix: 16, uppercase: true))"
        }
        return s
    }
}

/// A block: an entry of the BBT ([MS-PST] 2.2.2.7.7.3).
public struct BlockEntry: Hashable, CustomStringConvertible, Sendable {
    /// The block's ID. Its i bit says whether it's an internal block (an XBLOCK, XXBLOCK, SLBLOCK or SIBLOCK) rather
    /// than a data block.
    public let bid: BID
    /// Where the block starts in the file.
    public let offset: UInt64
    /// How many bytes of data the block stores, before its padding and trailer.
    public let size: Int
    /// How many bytes its data has once inflated: the same as `size`, except for a compressed block of the 4 KiB
    /// layout.
    public let inflatedSize: Int
    /// How many references to the block there are: from nodes, data trees and subnode BTrees, and from open handles
    /// while the file was in use.
    public let referenceCount: UInt16

    /// Whether this is an internal block, which a data tree or subnode BTree is made of, rather than a data block.
    public var isInternal: Bool {
        return bid.internal
    }

    init(_ block: Block) {
        self.bid = block.bid
        self.offset = block.offset.rawValue
        self.size = Int(block.length)
        self.inflatedSize = Int(block.inflatedLength)
        self.referenceCount = block.cRef
    }

    public var description: String {
        return "block 0x\(String(bid.rawValue, radix: 16, uppercase: true)) at \(offset), \(size) bytes, \(referenceCount) references"
    }
}

/// A page of the NBT or BBT ([MS-PST] 2.2.2.7.7.1).
public struct BTreePage: Sendable {
    /// Where the page starts in the file.
    public let offset: UInt64
    /// The page's ID, as the page that points to it gives it.
    public let bid: BID
    /// The page as it's stored: its entries' bytes, its counts and its trailer.
    public let page: BTPAGE
    /// Whether the trailer's CRC matches the page.
    public let crcMatches: Bool
    /// The page's entries, the first `cEnt` of them.
    public let entries: Entries
    /// Entries in the slots after the last, which aren't all zeros. When an entry is removed, the ones after it move
    /// up and the last slot isn't cleared, so these are often entries that have since been moved or removed.
    public let unusedEntries: Entries

    /// A page's entries: an intermediate page's point to the pages below it, and a leaf page's are the NBT's nodes
    /// or the BBT's blocks.
    public enum Entries: Sendable {
        case intermediate([BTENTRY])
        case nodes([NBTENTRY])
        case blocks([BBTENTRY])

        public var count: Int {
            switch self {
            case let .intermediate(entries): return entries.count
            case let .nodes(entries): return entries.count
            case let .blocks(entries): return entries.count
            }
        }
    }
}

/// The blocks a data tree is made of ([MS-PST] 2.2.2.8.3.1, 2.2.2.8.3.2).
public struct DataTree: Sendable {
    /// The tree's first block: a data block, or the XBLOCK or XXBLOCK the rest hang from.
    public let root: BlockEntry
    /// How many bytes the tree's XBLOCK or XXBLOCK says its data blocks hold, if its root is one.
    public let lcbTotal: UInt32?
    /// Its XBLOCKs and XXBLOCKs, in order, starting with the root if it's one.
    public let internalBlocks: [BlockEntry]
    /// Its data blocks, in the order their data runs.
    public let dataBlocks: [BlockEntry]
}

/// A node's subnode BTree ([MS-PST] 2.2.2.8.3.3): the subnodes that hold its larger values and its tables.
public struct SubnodeTree: Sendable {
    let tree: BTree<Node>

    /// The subnodes, in order.
    public var entries: [NodeEntry] {
        var entries: [NodeEntry] = []
        func visit(_ intermediate: TreeIntermediate) {
            for child in intermediate.children {
                if let child = child as? TreeIntermediate {
                    visit(child)
                } else if let node = child as? Node {
                    entries.append(NodeEntry(node))
                }
            }
        }
        visit(tree.root)
        return entries
    }

    /// The subnode with this ID, if there is one.
    public func node(_ nid: NID) -> NodeEntry? {
        return tree.lookup(key: UInt64(nid.rawValue)).map(NodeEntry.init)
    }
}

public extension NodeDatabase {
    /// The NBT's entry for a node, if there is one. Subnodes aren't in the NBT: use `subnodes(of:)`.
    func node(_ nid: NID) throws -> NodeEntry? {
        return try lookupNode(nid: nid).map(NodeEntry.init)
    }

    /// The BBT's entry for a block, if there is one.
    func block(_ bid: BID) throws -> BlockEntry? {
        return try lookupBlock(bid: bid).map(BlockEntry.init)
    }

    /// Every node in the NBT's leaf pages, in the order the pages hold them.
    func nodes() throws -> [NodeEntry] {
        return try nodeBTreePages().flatMap { page -> [NodeEntry] in
            guard case let .nodes(entries) = page.entries else {
                return []
            }
            return entries.map { NodeEntry(Node(entry: $0)) }
        }
    }

    /// Every block in the BBT's leaf pages, in the order the pages hold them.
    func blocks() throws -> [BlockEntry] {
        return try blockBTreePages().flatMap { page -> [BlockEntry] in
            guard case let .blocks(entries) = page.entries else {
                return []
            }
            return entries.map { BlockEntry(Block(entry: $0)) }
        }
    }

    /// Every page of the NBT, each before the pages below it. In recovery, a page that can't be read is left out, with
    /// what's below it, and listed in `problems`.
    func nodeBTreePages() throws -> [BTreePage] {
        return try pages(root: header.root.BREFNBT, ptype: .nodeBTree)
    }

    /// Every page of the BBT, each before the pages below it. In recovery, a page that can't be read is left out, with
    /// what's below it, and listed in `problems`.
    func blockBTreePages() throws -> [BTreePage] {
        return try pages(root: header.root.BREFBBT, ptype: .blockBTree)
    }

    private func pages(root: BREF, ptype: PageType) throws -> [BTreePage] {
        var pages: [BTreePage] = []
        func visit(_ ref: BREF, depth: Int) throws {
            // [MS-PST] 2.2.2.7.7: a BTree has at most 8 levels.
            guard depth < 8 else {
                try recover(.bTreeTooDeep, by: .ignored)
                return
            }
            let page: BTreePage
            do {
                page = try self.page(offset: ref.ib, bid: ref.bid, ptype: ptype)
            } catch let error as PstReadError where recovers && depth > 0 {
                try recover(error, by: .ignored)
                return
            }
            pages.append(page)
            if case let .intermediate(entries) = page.entries {
                for entry in entries {
                    try visit(entry.BREF, depth: depth + 1)
                }
            }
        }
        try visit(root, depth: 0)
        return pages
    }

    /// A block's data as it's stored in the file: encoded, and for a compressed block of the 4 KiB layout, compressed.
    func storedData(of block: BlockEntry) throws -> Data {
        var stream = dataStream
        try seek(dataStream: &stream, offset: IB(rawValue: block.offset, type: type), count: block.size)
        // A copy, so that its indices start at 0, rather than a slice of the file's data.
        return Data(try stream.readData(count: block.size))
    }

    /// A block's data, decoded and inflated. A data block's data is part of a node's data; an internal block's is an
    /// XBLOCK, XXBLOCK, SLBLOCK or SIBLOCK, which are never encoded.
    func data(of block: BlockEntry) throws -> Data {
        let internalBlock = Block(block)
        if block.isInternal {
            try checkTrailerOnce(block: internalBlock)
            return try storedData(of: block)
        }
        var data = Data(count: block.inflatedSize)
        try data.withUnsafeMutableBytes { buffer in
            try readLeaf(internalBlock, count: block.inflatedSize, into: buffer.baseAddress)
        }
        return data
    }

    /// The trailer after a block's data ([MS-PST] 2.2.2.8.1).
    func trailer(of block: BlockEntry) throws -> BLOCKTRAILER {
        var stream = dataStream
        try stream.seek(to: try trailerOffset(of: Block(block)))
        return try BLOCKTRAILER(dataStream: &stream, type: type)
    }

    /// Checks a block's trailer as Outlook does: its size, its BID and its CRC must match the block. Throws
    /// `invalidBlock` if they don't.
    func checkTrailer(of block: BlockEntry) throws {
        try checkTrailer(block: Block(block))
    }

    /// The data a node's data tree refers to, in one piece.
    func data(_ bid: BID) throws -> Data {
        return try readData(dataBid: bid)
    }

    /// Calls `body` with the data a data tree refers to a piece at a time, in order, so a large value never has to
    /// be held in memory at once. Each piece is at most one block's data, and is valid only during the call.
    func data(_ bid: BID, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        try readData(dataBid: bid, body)
    }

    /// The blocks of the data tree whose root is `bid`.
    func dataTree(_ bid: BID) throws -> DataTree {
        guard let root = try lookupBlock(bid: bid) else {
            throw PstReadError.noSuchBlock(bid: bid.rawValue)
        }
        guard root.isInternal else {
            return DataTree(root: BlockEntry(root), lcbTotal: nil, internalBlocks: [], dataBlocks: [BlockEntry(root)])
        }

        var internalBlocks: [BlockEntry] = []
        var dataBlocks: [BlockEntry] = []
        var lcbTotal: UInt32? = nil
        func visit(_ block: Block, maxLevel: UInt8) throws {
            guard block.isInternal else {
                if maxLevel == 1 {
                    try recover(.dataBlockInXXBlock(bid: block.bid.rawValue), by: .readAnyway)
                }
                dataBlocks.append(BlockEntry(block))
                return
            }
            internalBlocks.append(BlockEntry(block))
            var stream = try readAndDecompress(block: block)
            let start = stream.position
            let btype: UInt8 = try stream.read()
            guard btype == 0x01 else {
                throw PstReadError.invalidBtype(btype: btype)
            }
            let cLevel: UInt8 = try stream.read()
            try stream.seek(to: start)
            guard cLevel >= 1 && cLevel <= maxLevel else {
                throw PstReadError.invalidCLevel(cLevel: cLevel)
            }
            let rgbid: [BID]
            if cLevel == 1 {
                let xBlock = try XBLOCK(dataStream: &stream, type: type)
                lcbTotal = lcbTotal ?? xBlock.lcbTotal
                rgbid = xBlock.rgbid
            } else {
                let xxBlock = try XXBLOCK(dataStream: &stream, type: type)
                lcbTotal = lcbTotal ?? xxBlock.lcbTotal
                rgbid = xxBlock.rgbid
            }
            for bid in rgbid {
                guard let child = try lookupBlock(bid: bid) else {
                    throw PstReadError.noSuchBlock(bid: bid.rawValue)
                }
                try visit(child, maxLevel: cLevel - 1)
            }
        }
        try visit(root, maxLevel: 2)
        return DataTree(root: BlockEntry(root), lcbTotal: lcbTotal, internalBlocks: internalBlocks, dataBlocks: dataBlocks)
    }

    /// The subnode BTree whose root block is `bid`.
    func subnodes(_ bid: BID) throws -> SubnodeTree {
        guard let tree = try readSubNodeBTree(bid: bid) else {
            throw PstReadError.noSuchBlock(bid: bid.rawValue)
        }
        return SubnodeTree(tree: tree)
    }

    /// The blocks of the subnode BTree whose root is `bid` ([MS-PST] 2.2.2.8.3.3): its SLBLOCK, or its SIBLOCK and then
    /// the SLBLOCKs that lists, in order.
    func subnodeBTreeBlocks(_ bid: BID) throws -> [BlockEntry] {
        guard let block = try lookupBlock(bid: bid) else {
            throw PstReadError.noSuchBlock(bid: bid.rawValue)
        }
        var stream = try readAndDecompress(block: block)
        let position = stream.position
        _ = try stream.read() as UInt8
        let cLevel: UInt8 = try stream.read()
        try stream.seek(to: position)
        guard cLevel == 0x01 else {
            return [BlockEntry(block)]
        }
        let siBlock = try SIBLOCK(dataStream: &stream, type: type)
        return try [BlockEntry(block)] + siBlock.rgentries.compactMap { try lookupBlock(bid: $0.bid).map(BlockEntry.init) }
    }

    /// A node's subnode BTree, if it has one.
    func subnodes(of node: NodeEntry) throws -> SubnodeTree? {
        guard let subnodeBid = node.subnodeBid else {
            return nil
        }
        return try subnodes(subnodeBid)
    }
}
