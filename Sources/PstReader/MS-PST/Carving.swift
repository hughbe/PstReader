//
//  Carving.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import DataStream
import Foundation
import MAPI

/// A block found in the file that the BBT doesn't reference.
///
/// [MS-PST] 2.6.1.3.1: the node database is never changed in place. A changed node's data is written to new blocks,
/// and the old ones are only dropped from the BBT, so they stay in the file until their space is used again. So do
/// the blocks of a deleted message or folder.
public struct CarvedBlock: Hashable, CustomStringConvertible, Sendable {
    /// The block's ID, from its trailer.
    public let bid: BID
    /// Where the block starts in the file.
    public let offset: UInt64
    /// How many bytes of data the block stores.
    public let size: Int
    /// How many bytes its data has once inflated: the same as `size`, except for a compressed block of the 4 KiB
    /// layout.
    public let inflatedSize: Int
    /// The block's trailer, whose size, BID and CRC match its data.
    public let trailer: BLOCKTRAILER
    /// The BBT's entry for the same BID, when the BBT lists it at another offset: this is then an older copy of that
    /// block.
    public let listedElsewhere: BlockEntry?
    /// Whether the AMaps mark the block's space as allocated ([MS-PST] 2.2.2.7.2). Free space is what's left of a
    /// block that was freed, and the next write may reuse it. Allocated space that nothing references was never
    /// freed: a block Outlook lost track of, perhaps when it closed without finishing a write.
    public let space: Allocation

    /// Whether this is an internal block (an XBLOCK, XXBLOCK, SLBLOCK or SIBLOCK) rather than a data block.
    public var isInternal: Bool {
        return bid.internal
    }

    public static func == (lhs: CarvedBlock, rhs: CarvedBlock) -> Bool {
        return lhs.bid == rhs.bid && lhs.offset == rhs.offset
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(bid)
        hasher.combine(offset)
    }

    public var description: String {
        return "unreferenced block 0x\(String(bid.rawValue, radix: 16, uppercase: true)) at \(offset), \(size) bytes"
    }

    var block: Block {
        return Block(bid: bid, offset: IB(rawValue: offset, type: bid.type), length: UInt16(size), inflatedLength: UInt16(inflatedSize))
    }
}

/// What carving a file found: the blocks nothing references, and the heaps, property contexts and table contexts
/// that can be read from them. Make one with `NodeDatabase.carve()`.
///
/// Each recovered PC or TC is a node's data that the file no longer refers to: a deleted message, folder or
/// attachment, or an older version of one that's since been changed. BIDs only increase ([MS-PST] 2.2.2.2), so of two
/// copies of the same object, the one with the higher BID was written later.
public final class Carving: Sendable {
    /// The blocks the BBT doesn't reference, in the order they're in the file.
    public let blocks: [CarvedBlock]
    /// A view of the node database that also finds these blocks by BID, so a data tree or subnode BTree made of
    /// carved blocks reads as one made of live blocks.
    public let nodeDatabase: NodeDatabase
    /// The property contexts read from carved heaps: messages, folders, attachments and other objects.
    public let propertyContexts: [RecoveredPropertyContext]
    /// The table contexts read from carved heaps: older versions of folders' hierarchy and contents tables, and of
    /// messages' recipient and attachment tables.
    public let tableContexts: [RecoveredTableContext]
    /// Carved heaps that couldn't be read as the PC or TC their header says they are, and why.
    public let unreadable: [(block: CarvedBlock, error: Error)]

    init(nodeDatabase original: NodeDatabase, blocks: [CarvedBlock]) throws {
        self.blocks = blocks
        let byBid = Dictionary(blocks.filter { $0.listedElsewhere == nil }.map { ($0.bid.rawValue & ~1, $0.block) }, uniquingKeysWith: { first, _ in first })
        let nodeDatabase = NodeDatabase(original, carvedBlocks: byBid)
        self.nodeDatabase = nodeDatabase

        // A heap's first block is a data block, or a data tree's XBLOCK or XXBLOCK, that no carved data tree refers
        // to. Its first bytes are an HNHDR, whose bSig is 0xEC ([MS-PST] 2.3.1.2).
        var inTrees = Set<UInt64>()
        for block in blocks where block.isInternal && block.listedElsewhere == nil {
            if let tree = try? nodeDatabase.dataTree(block.bid) {
                for child in tree.internalBlocks.dropFirst() + tree.dataBlocks {
                    inTrees.insert(child.bid.rawValue & ~1)
                }
            }
        }

        // The subnode BTrees nothing references, which a recovered PC's subnodes may be in.
        let subnodeIndex = SubnodeIndex(blocks.filter { block in
            guard block.isInternal, block.listedElsewhere == nil, let data = try? nodeDatabase.data(of: block), data.count >= 2 else {
                return false
            }
            return data[data.startIndex] == 0x02
        }, nodeDatabase: nodeDatabase)

        // The NBT's unused slots can still hold the entry of a node that's been removed or has changed since: its
        // NID, parent, data block and subnode BTree.
        var nodeEntries: [UInt64: NBTENTRY] = [:]
        for page in (try? original.nodeBTreePages()) ?? [] {
            if case let .nodes(entries) = page.unusedEntries {
                for entry in entries where nodeEntries[entry.bidData.rawValue & ~1] == nil {
                    nodeEntries[entry.bidData.rawValue & ~1] = entry
                }
            }
        }

        var propertyContexts: [RecoveredPropertyContext] = []
        var tableContexts: [RecoveredTableContext] = []
        var unreadable: [(block: CarvedBlock, error: Error)] = []
        for block in blocks where block.listedElsewhere == nil && !inTrees.contains(block.bid.rawValue & ~1) {
            // [MS-PST] 2.3.1.2: a heap's first block starts with an HNHDR: ibHnpm, then bSig 0xEC and bClientSig. Check
            // that before reading the rest, which for the root of a large data tree is a lot to read.
            guard Carving.startsWithHeapHeader(block, nodeDatabase: nodeDatabase),
                  let heap = try? Heap(nodeDatabase, dataBid: block.bid), let signature = heap.clientSignature,
                  let first = heap.blocks.first?.buffer, first.count > 2, first[2] == 0xEC else {
                continue
            }

            let nodeEntry = nodeEntries[block.bid.rawValue & ~1]
            do {
                switch signature {
                case .pc:
                    var context = try PropertyContext(ndb: nodeDatabase, subNodeTree: nil, heapOnNode: heap, dataBid: block.bid)
                    let (subnodeBid, source) = Carving.subnodes(for: context, nodeEntry: nodeEntry, nodeDatabase: nodeDatabase, index: subnodeIndex, near: block.bid)
                    var withSubnodes: PropertyContext? = nil
                    if let subnodeBid = subnodeBid {
                        do {
                            withSubnodes = try nodeDatabase.readSubNodeBTree(bid: subnodeBid).map { tree in
                                try PropertyContext(ndb: nodeDatabase, subNodeTree: tree, heapOnNode: heap, dataBid: block.bid)
                            }
                        } catch {
                            context.subNodeTreeError = error
                        }
                    } else if !Carving.referencedSubnodes(context).isEmpty {
                        context.subNodeTreeError = PstReadError.subnodeTreeNotFound
                    }
                    propertyContexts.append(RecoveredPropertyContext(block: block, context: withSubnodes ?? context, nodeEntry: nodeEntry, subnodeBid: withSubnodes == nil ? nil : subnodeBid, subnodesFoundBy: withSubnodes == nil ? nil : source))
                case .tc, .ac:
                    let tree = try nodeEntry.flatMap { node in node.bidSub.rawValue == 0 ? nil : try nodeDatabase.readSubNodeBTree(bid: node.bidSub) }
                    let context = try TableContext(ndb: nodeDatabase, subNodeTree: tree, heapOnNode: heap, dataBid: block.bid)
                    tableContexts.append(RecoveredTableContext(block: block, context: context, nodeEntry: nodeEntry))
                default:
                    continue
                }
            } catch {
                unreadable.append((block, error))
            }
        }
        self.propertyContexts = propertyContexts
        self.tableContexts = tableContexts
        self.unreadable = unreadable
    }

    /// Whether a carved data block, or the first data block of a carved data tree, starts with an HNHDR.
    private static func startsWithHeapHeader(_ block: CarvedBlock, nodeDatabase: NodeDatabase) -> Bool {
        let first: Data?
        if block.isInternal {
            guard let tree = try? nodeDatabase.dataTree(block.bid), let leaf = tree.dataBlocks.first else {
                return false
            }
            first = try? nodeDatabase.data(of: leaf)
        } else {
            first = try? nodeDatabase.data(of: block)
        }
        guard let first = first, first.count > 3 else {
            return false
        }
        return first[first.startIndex + 2] == 0xEC && ClientSignature(rawValue: first[first.startIndex + 3]) != nil
    }

    /// The subnodes a PC's records name. [MS-PST] 2.3.3.2: a record's HNID is a HID, or the NID of a subnode holding
    /// the value.
    static func referencedSubnodes(_ context: PropertyContext) -> Set<UInt32> {
        return Set(context.records.compactMap { record -> UInt32? in
            guard record.dwValueHnid.hidType != .hid, record.dwValueHnid.rawValue != 0, !record.wPropType.isFixedSizeOfAtMost4Bytes else {
                return nil
            }
            return record.dwValueHnid.rawValue
        })
    }

    /// The subnode BTree a recovered PC's values are in, and how it was found. A removed node's entry gives it
    /// exactly. Otherwise it's the carved subnode BTree holding every subnode the PC's records refer to, or, if more
    /// than one does, the one whose BID is closest to the PC's: an object's blocks are written together, so their
    /// BIDs are close.
    private static func subnodes(for context: PropertyContext, nodeEntry: NBTENTRY?, nodeDatabase: NodeDatabase, index: SubnodeIndex, near bid: BID) -> (BID?, RecoveredPropertyContext.SubnodeSource?) {
        if let nodeEntry = nodeEntry, nodeEntry.bidSub.rawValue != 0 {
            return (nodeEntry.bidSub, .nodeEntry)
        }

        let referenced = referencedSubnodes(context)
        guard !referenced.isEmpty else {
            return (nil, nil)
        }

        let candidates = index.trees(holdingAll: referenced)
        let distance = { (block: CarvedBlock) -> UInt64 in
            let a = block.bid.bidIndex
            let b = bid.bidIndex
            return a > b ? a - b : b - a
        }
        guard let best = candidates.min(by: { distance($0) < distance($1) }) else {
            return (nil, nil)
        }
        return (best.bid, candidates.count == 1 ? .onlyMatchingTree : .closestOfMatchingTrees(candidates.count))
    }
}

/// The carved subnode BTrees, by the subnode NIDs they hold, each read once.
struct SubnodeIndex {
    private let trees: [CarvedBlock]
    private let byNid: [UInt32: [Int]]

    init(_ blocks: [CarvedBlock], nodeDatabase: NodeDatabase) {
        var trees: [CarvedBlock] = []
        var byNid: [UInt32: [Int]] = [:]
        for block in blocks {
            guard let tree = try? nodeDatabase.subnodes(block.bid) else {
                continue
            }
            for nid in Set(tree.entries.map(\.nid.rawValue)) {
                byNid[nid, default: []].append(trees.count)
            }
            trees.append(block)
        }
        self.trees = trees
        self.byNid = byNid
    }

    /// The trees that hold a subnode with each of these NIDs.
    func trees(holdingAll nids: Set<UInt32>) -> [CarvedBlock] {
        var result: Set<Int>? = nil
        for nid in nids {
            let holding = Set(byNid[nid] ?? [])
            result = result.map { $0.intersection(holding) } ?? holding
            if result!.isEmpty {
                return []
            }
        }
        return (result ?? []).sorted().map { trees[$0] }
    }
}

/// A property context read from a carved heap.
public struct RecoveredPropertyContext: Sendable {
    /// The heap's first block.
    public let block: CarvedBlock
    /// The PC, read from the carved blocks. Its values in subnodes can be read only if `subnodeBid` was found;
    /// otherwise its `subnodesError` says why not.
    public let context: PropertyContext
    /// The NBT entry left in an unused slot of a page that points to this PC's data, if there is one: the NID,
    /// parent and subnode BTree of the node the PC belonged to.
    public let nodeEntry: NBTENTRY?
    /// The subnode BTree the PC's subnodes were read from, if it was found.
    public let subnodeBid: BID?
    /// How the subnode BTree was found.
    public let subnodesFoundBy: SubnodeSource?

    /// How a recovered PC's subnode BTree was found.
    public enum SubnodeSource: Equatable, Sendable {
        /// The node's entry, left in an unused slot of the NBT, names it.
        case nodeEntry
        /// It's the only carved subnode BTree that holds every subnode the PC's records refer to. This is inferred,
        /// not recorded in the file, but subnode NIDs are allocated from the file's counter, so they rarely repeat.
        case onlyMatchingTree
        /// Several carved subnode BTrees hold every subnode the PC's records refer to, and this one's BID is closest
        /// to the PC's: an object's blocks are written together. This is a guess.
        case closestOfMatchingTrees(Int)
    }
}

/// A table context read from a carved heap.
public struct RecoveredTableContext: Sendable {
    /// The heap's first block.
    public let block: CarvedBlock
    /// The TC, read from the carved blocks.
    public let context: TableContext
    /// The NBT entry left in an unused slot of a page that points to this TC's data, if there is one.
    public let nodeEntry: NBTENTRY?
}

private extension PropertyType {
    /// Whether a value of this type is stored in a PC record's dwValueHnid itself ([MS-PST] 2.3.3.3).
    var isFixedSizeOfAtMost4Bytes: Bool {
        switch self {
        case .integer16, .integer32, .floating32, .boolean, .errorCode:
            return true
        default:
            return false
        }
    }
}

public extension NodeDatabase {
    /// Finds every block in the file that the BBT doesn't reference: every place a block trailer could end whose
    /// size, signature, and CRC over the data before it, match. Blocks are found wherever they are, including in space the
    /// file has freed.
    func unreferencedBlocks() throws -> [CarvedBlock] {
        let alignment = type.blockAlignment
        let trailerSize = Int(type.blockTrailerSize)
        let maxSize = Int(type.blockSize) - trailerSize
        // [MS-PST] 2.2.2.7.2: the first AMap page is at 0x4400, after the header; blocks and pages come after it.
        let firstOffset = 0x4400
        var listed: [UInt64: BlockEntry] = [:]
        var listedOffsets = Set<UInt64>()
        for block in try blocks() {
            listed[block.bid.rawValue & ~1] = block
            listedOffsets.insert(block.offset)
        }

        var candidates: [(start: Int, end: Int)] = []
        var stream = dataStream
        try stream.seek(to: 0)
        let count = stream.count
        try stream.peekUnsafeBytes(count: count) { bytes in
            var end = firstOffset + alignment
            while end <= count {
                defer { end += alignment }
                let cb = Int(bytes.loadUnaligned(fromByteOffset: end - trailerSize, as: UInt16.self).littleEndian)
                guard cb > 0, cb <= maxSize else {
                    continue
                }
                let allocation = (cb + trailerSize + alignment - 1) / alignment * alignment
                let start = end - allocation
                guard start >= firstOffset, !listedOffsets.contains(UInt64(start)) else {
                    continue
                }
                let crcOffset = type.isUnicode ? end - trailerSize + 4 : end - trailerSize + 8
                let crc = bytes.loadUnaligned(fromByteOffset: crcOffset, as: UInt32.self).littleEndian
                guard CRC32.compute(UnsafeRawBufferPointer(rebasing: bytes[start..<start + cb])) == crc else {
                    continue
                }
                candidates.append((start, end))
            }
        }

        let maps = try? allocationMaps()
        return try candidates.compactMap { start, end in
            var stream = dataStream
            try stream.seek(to: end - trailerSize)
            let trailer = try BLOCKTRAILER(dataStream: &stream, type: type)
            // Zeroed space looks like a block whose data and CRC are 0. Its wSig is 0 too, not the signature of its
            // offset and BID ([MS-PST] 5.5).
            guard trailer.wSig == signature(ib: UInt64(start), bid: trailer.bid.rawValue) else {
                return nil
            }
            // In the 4 KiB layout the trailer gives the inflated size, as the BBT does. A few unreferenced blocks give 0:
            // their data isn't compressed.
            let inflatedSize = type == .unicode4K && trailer.cbInflated ?? 0 != 0 ? Int(trailer.cbInflated!) : Int(trailer.bb)
            let space = maps?.allocation(of: UInt64(start) ..< UInt64(end)) ?? .unknown
            return CarvedBlock(bid: trailer.bid, offset: UInt64(start), size: Int(trailer.bb), inflatedSize: inflatedSize, trailer: trailer, listedElsewhere: listed[trailer.bid.rawValue & ~1], space: space)
        }
    }

    /// Carves the file: finds the blocks the BBT doesn't reference, and reads the heaps, property contexts and table
    /// contexts they hold. These are deleted objects, and older versions of objects that have since changed.
    func carve() throws -> Carving {
        return try Carving(nodeDatabase: self, blocks: try unreferencedBlocks())
    }

    /// A carved block's bytes as they're stored in the file: encoded, and for the 4 KiB layout perhaps compressed.
    func storedData(of block: CarvedBlock) throws -> Data {
        var stream = dataStream
        try stream.seek(to: Int(block.offset))
        return try stream.readData(count: block.size)
    }

    /// A carved block's data, decoded and inflated.
    func data(of block: CarvedBlock) throws -> Data {
        let internalBlock = block.block
        if block.isInternal {
            var stream = dataStream
            try stream.seek(to: Int(block.offset))
            return try stream.readData(count: block.size)
        }
        var data = Data(count: block.inflatedSize)
        try data.withUnsafeMutableBytes { buffer in
            try readLeaf(internalBlock, count: block.inflatedSize, into: buffer.baseAddress)
        }
        return data
    }
}
