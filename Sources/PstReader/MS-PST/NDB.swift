//
//  NDB.swift
//  
//
//  Created by Hugh Bellamy on 25/09/2020.
//

import DataStream
import Foundation
import MAPI

/// [MS-PST] 1.3.1.1 Node Database (NDB) Layer
/// The NDB layer consists of a database of nodes, which represents the lower-level storage facilities of the PST file format.
/// From an implementation standpoint, the NDB layer consists of the header, file allocation information, blocks, nodes, and
/// two BTrees: the Node BTree (NBT) and the Block BTree (BBT).
/// The NBT contains references to all of the accessible nodes in the PST file. Its BTree implementation
/// allows for efficient searches to locate any specific node. Each node reference is represented using a
/// set of four properties that includes its NID, parent NID, data BID, and subnode BID. The data BID
/// points to the block that contains the data associated with the node, and the subnode BID points to the
/// block that contains references to subnodes of this node. Top-level NIDs are unique across the PST and
/// are searchable from the NBT. Subnode NIDs are only unique within a node and are not searchable (or
/// found) from the NBT. The parent NID is an optimization for the higher layers and has no meaning for
/// the NDB Layer.
/// The BBT contains references to all of the data blocks of the PST file. Its BTree implementation allows
/// for efficient searches to locate any specific block. A block reference is represented using a set of four
/// properties, which includes its BID, IB, CB, and CREF. The IB is the offset within the file where the
/// block is located. The CB is the count of bytes stored within the block. The CREF is the count of
/// references to the data stored within the block.
/// The roots of the NBT and BBT can be accessed from the header of the PST file.
internal class NDB {
    public var type: PstFileType {
        return header.type
    }

    /// Whether this is an offline storage table (OST) file rather than a PST.
    public var isOst: Bool {
        return header.wMagicClient == 0x4F53
    }

    private var dataStream: DataStream
    private var header: HEADER
    private var nodeTree = BTree<Node>()
    private var blockTree = BTree<Block>()
    public var deferReadingNodes = false
    /// Whether to check the header's CRCs and the file's size, and each page and block trailer's BID, size
    /// and CRC, as Outlook does. Off, damaged pages and blocks are read as they are.
    private let checksIntegrity: Bool
    /// Blocks whose trailers have been checked, so a block read again isn't checked again.
    private var checkedBlocks = Set<UInt64>()

    init(dataStream: inout DataStream, checksIntegrity: Bool = true) throws {
        self.dataStream = dataStream
        self.checksIntegrity = checksIntegrity
        let header = try HEADER(dataStream: &dataStream)
        guard header.bCryptMethod != .windowsInformationProtection else {
            throw PstReadError.unsupportedWindowsInformationProtection
        }
        self.header = header

        if checksIntegrity {
            try checkHeader()
        }

        try readBTPage(dataStream: &dataStream, offset: header.root.BREFNBT.ib, bid: header.root.BREFNBT.bid, ptype: .nodeBTree, parent: nodeTree.root)
        try readBTPage(dataStream: &dataStream, offset: header.root.BREFBBT.ib, bid: header.root.BREFBBT.bid, ptype: .blockBTree, parent: blockTree.root)
    }

    /// [MS-PST] 2.2.2.6: dwCRCPartial covers the 471 bytes from wMagicClient, and in Unicode files
    /// dwCRCFull covers the 516 bytes from wMagicClient to bidNextB. ROOT's ibFileEof is the file's size.
    private func checkHeader() throws {
        func crc(count: Int) throws -> UInt32 {
            var stream = dataStream
            try stream.seek(to: 8)
            return try stream.peekUnsafeBytes(count: count) { CRC32.compute($0) }
        }

        let partial = try crc(count: 471)
        guard partial == header.dwCRCPartial else {
            throw PstReadError.invalidHeaderCRC(expected: header.dwCRCPartial, actual: partial)
        }
        if let dwCRCFull = header.dwCRCFull {
            let full = try crc(count: 516)
            guard full == dwCRCFull else {
                throw PstReadError.invalidHeaderCRC(expected: dwCRCFull, actual: full)
            }
        }

        guard header.root.ibFileEof.rawValue <= UInt64(dataStream.count) else {
            throw PstReadError.fileTruncated(expectedSize: header.root.ibFileEof.rawValue, actualSize: UInt64(dataStream.count))
        }
    }

    /// Moves `dataStream` to `offset`, checking that `count` bytes from there lie inside the file.
    private func seek(dataStream: inout DataStream, offset: IB, count: Int) throws {
        guard offset.rawValue <= UInt64(dataStream.count), count <= dataStream.count - Int(offset.rawValue) else {
            throw PstReadError.offsetOutOfRange(offset: offset.rawValue)
        }

        try dataStream.seek(to: Int(offset.rawValue))
    }

    /// [MS-PST] 2.2.2.7.7: a BTree has at most 8 levels, each page sits one level below its parent,
    /// and every page belongs to the tree being read (2.2.2.7.7.1).
    func readBTPage(dataStream: inout DataStream, offset: IB, bid: BID, ptype: PageType, parent: TreeIntermediate) throws {
        guard parent.depth < 8 else {
            throw PstReadError.bTreeTooDeep
        }

        try seek(dataStream: &dataStream, offset: offset, count: Int(type.pageSize))

        // [MS-PST] 2.2.2.7.1: dwCRC covers the page up to its trailer. The trailer's bid isn't compared with the
        // BREF that points to the page, although Outlook's MSPST32 does: when Aspose.Email rewrites a page, it
        // leaves the old BID in the header or parent page that points to it, and the page is otherwise intact.
        let pageCRC = checksIntegrity ? try dataStream.peekUnsafeBytes(count: Int(type.pageSize - type.pageTrailerSize)) { CRC32.compute($0) } : 0
        let page = try BTPAGE(dataStream: &dataStream, type: type)
        guard page.pageTrailer.ptype == ptype else {
            throw PstReadError.invalidPageEntryType(pageEntryType: page.pageTrailer.ptype.rawValue)
        }
        if checksIntegrity {
            guard page.pageTrailer.dwCRC == pageCRC else {
                throw PstReadError.invalidPage(bid: bid.rawValue, offset: offset.rawValue)
            }
        }
        
        // [MS-PST] 2.2.2.7.7.1: entries can be padded, so implementations MUST advance by cbEnt.
        guard page.cbEnt > 0, Int(page.cEnt) * Int(page.cbEnt) <= page.rgentries.count else {
            throw PstReadError.invalidCbEnt(cbEnt: page.cbEnt)
        }

        var entriesDataStream = DataStream(page.rgentries)
        for i in 0..<Int(page.cEnt) {
            try entriesDataStream.seek(to: i * Int(page.cbEnt))
            if page.cLevel > 0 {
                let entry = try BTENTRY(dataStream: &entriesDataStream, type: type)
                let intermediate = TreeIntermediate(key: entry.btkey, depth: parent.depth + 1)
                parent.children.append(intermediate)
                if deferReadingNodes {
                    intermediate.pageRef = entry.BREF
                } else {
                    do {
                        try readBTPage(dataStream: &dataStream, offset: entry.BREF.ib, bid: entry.BREF.bid, ptype: ptype, parent: intermediate)
                    } catch {
                        // As with Outlook's MSPST32, a damaged page below the root only loses what is below it:
                        // the page is read again, and throws again, when a lookup needs it.
                        intermediate.children = []
                        intermediate.pageRef = entry.BREF
                    }
                }
            } else if page.pageTrailer.ptype == .nodeBTree {
                let entry = try NBTENTRY(dataStream: &entriesDataStream, type: type)
                parent.children.append(Node(entry: entry))
            } else if page.pageTrailer.ptype == .blockBTree {
                let entry = try BBTENTRY(dataStream: &entriesDataStream, type: type)
                parent.children.append(Block(entry: entry))
            } else {
                throw PstReadError.invalidPageEntryType(pageEntryType: page.pageTrailer.ptype.rawValue)
            }
        }
    }
    
    private func readDeferred(intermediate: TreeIntermediate, ptype: PageType) throws {
        guard let pageRef = intermediate.pageRef else {
            return
        }

        var dataStream = self.dataStream
        try self.readBTPage(dataStream: &dataStream, offset: pageRef.ib, bid: pageRef.bid, ptype: ptype, parent: intermediate)
        intermediate.pageRef = nil
    }
    
    /// Look up a node in the main node b-tree
    public func lookupNode(nid: NID) throws -> Node? {
        return try nodeTree.lookup(key: UInt64(nid.rawValue)) { try self.readDeferred(intermediate: $0, ptype: .nodeBTree) }
    }
    
    public func readSubNodeBTree(bid: BID) throws -> BTree<Node>? {
        if bid.rawValue == 0 {
            return nil
        }

        let tree = BTree<Node>()
        try readSubNodeBTree(bid: bid, parent: tree.root, allowSIBLOCK: true)
        return tree
    }
    
    /// Returns a stream over exactly the block's data (inflated for compressed 4K blocks), so a
    /// structure whose counts overrun the block throws instead of reading the bytes after it.
    private func readAndDecompress(block: Block) throws -> DataStream {
        if checksIntegrity && !checkedBlocks.contains(block.key) {
            try checkTrailer(block: block)
            checkedBlocks.insert(block.key)
        }

        try seek(dataStream: &dataStream, offset: block.offset, count: Int(block.length))
        
        if type == .unicode4K && block.length != block.inflatedLength {
            let signature: UInt16 = try dataStream.read(endianess: .bigEndian)
            if signature != 0x789C {
                throw PstReadError.invalidDeflateStreamSignature(signature: signature)
            }
            
            let data = Data(try dataStream.readBytes(count: Int(block.length)))
            if #available(OSX 10.15, *) {
                let nsData = try (data as NSData).decompressed(using: .zlib)
                return DataStream(nsData as Data)
            } else {
                throw PstReadError.zlibNotSupported
            }
        } else {
            return DataStream(slicing: dataStream, startIndex: Int(block.offset.rawValue), count: Int(block.length))
        }
    }
    
    /// Reads a node's data and subnode BTree blocks, so their trailers are checked. A node that doesn't exist
    /// is left alone.
    func checkBlocks(nid: NID) throws {
        guard let node = try lookupNode(nid: nid) else {
            return
        }

        _ = try readBlocks(dataBid: node.dataBid)
        _ = try readSubNodeBTree(bid: node.subDataBid)
    }

    /// [MS-PST] 2.2.2.8.1: a block's trailer ends its allocation, which is its data and trailer rounded up
    /// to a multiple of 64 bytes (512 in the 4 KiB layout). The trailer's cb and bid are the block's, and
    /// dwCRC covers the cb bytes of stored data.
    private func checkTrailer(block: Block) throws {
        let alignment = type.blockAlignment
        let trailerSize = Int(type.blockTrailerSize)
        let allocation = (Int(block.length) + trailerSize + alignment - 1) / alignment * alignment
        let trailerOffset = Int(block.offset.rawValue) + allocation - trailerSize
        guard block.offset.rawValue <= UInt64(Int.max - allocation), trailerOffset + trailerSize <= dataStream.count else {
            throw PstReadError.invalidBlock(bid: block.key, offset: block.offset.rawValue)
        }

        var stream = dataStream
        try stream.seek(to: trailerOffset)
        let trailer = try BLOCKTRAILER(dataStream: &stream, type: type)
        try stream.seek(to: Int(block.offset.rawValue))
        let crc = try stream.peekUnsafeBytes(count: Int(block.length)) { CRC32.compute($0) }
        // [MS-PST] 2.2.2.2: the r bit (bit 0) is reserved, so it isn't compared.
        guard trailer.bb == block.length, (trailer.bid.rawValue ^ block.key) & ~1 == 0, trailer.dwCRC == crc else {
            throw PstReadError.invalidBlock(bid: block.key, offset: block.offset.rawValue)
        }
    }

    /// When a data block has a subnode, it can be a simple node, or a two-level tree
    /// This reads a sub node and builds suitable data structures, so that we can later access data held in it
    private func readSubNodeBTree(bid: BID, parent: TreeIntermediate, allowSIBLOCK: Bool) throws {
        guard let block = try lookupBlock(bid: bid) else {
            throw PstReadError.noSuchBlock(bid: bid.rawValue)
        }
        
        /// [MS-PST] 2.2.2.8.3.3 Subnode BTree
        /// The subnode BTree collectively refers to all the elements that make up a subnode. The subnode BTree  is a BTree that is made up
        /// of SIBLOCK and SLBLOCK structures, which contain SIENTRY and SLENTRY structures, respectively. These structures are
        /// defined in the following sections.
        var blockDataStream = try readAndDecompress(block: block)
        let position = blockDataStream.position

        let btype: UInt8 = try blockDataStream.read()
        if btype != 0x02 {
            throw PstReadError.invalidBtype(btype: btype)
        }
        
        let cLevel: UInt8 = try blockDataStream.read()
        try blockDataStream.seek(to: position)
        switch cLevel {
        case 0x01 where !allowSIBLOCK:
            // [MS-PST] 2.2.2.8.3.3.2.1: an SIENTRY points to an SLBLOCK.
            throw PstReadError.invalidCLevel(cLevel: cLevel)
        // [MS-PST] 2.2.2.8.3.3: entries are sorted by NID, and MSPST32 finds them by binary search, so an entry out
        // of order in a damaged block is left out when such a search wouldn't find it.
        case 0x00:
            let slBlock = try SLBLOCK(dataStream: &blockDataStream, type: type)
            let reachable = binarySearchReachable(slBlock.rgentries.map(\.nid.rawValue))
            for (entry, isReachable) in zip(slBlock.rgentries, reachable) where isReachable {
                parent.children.append(Node(entry: entry))
            }
        case 0x01:
            let siBlock = try SIBLOCK(dataStream: &blockDataStream, type: type)
            let reachable = binarySearchReachable(siBlock.rgentries.map(\.nid.rawValue))
            for (entry, isReachable) in zip(siBlock.rgentries, reachable) where isReachable {
                let intermediate = TreeIntermediate(key: UInt64(entry.nid.rawValue))
                parent.children.append(intermediate)
                
                // Read child nodes in tree
                try readSubNodeBTree(bid: entry.bid, parent: intermediate, allowSIBLOCK: false)
            }
        default:
            throw PstReadError.invalidCLevel(cLevel: cLevel)
        }
    }
    
    // Look up a block in the main data block b-tree
    public func lookupBlock(bid: BID) throws -> Block? {
        // [MS-PST] 2.2.2.2: clear only the r bit (bit 0), which is reserved but sometimes set.
        return try blockTree.lookup(key: bid.rawValue & ~1) { try self.readDeferred(intermediate: $0, ptype: .blockBTree) }
    }
    
    public func readBlocks(dataBid: BID) throws -> [[UInt8]] {
        var blocks: [[UInt8]] = []
        try readBlocks(dataBid: dataBid, blocks: &blocks, maxLevel: 2)
        return blocks
    }

    /// [MS-PST] 2.2.2.8.3: an XXBLOCK (cLevel 2) points to XBLOCKs, and an XBLOCK (cLevel 1) points
    /// to data blocks. `maxLevel` is the highest level allowed at this point in the tree.
    private func readBlocks(dataBid: BID, blocks: inout [[UInt8]], maxLevel: UInt8) throws {
        guard let block = try lookupBlock(bid: dataBid) else {
            throw PstReadError.noSuchBlock(bid: dataBid.rawValue)
        }
        
        var blockDataStream = try readAndDecompress(block: block)
        if block.isInternal {
            let position = blockDataStream.position
            let btype: UInt8 = try blockDataStream.read()
            if btype != 0x01 {
                throw PstReadError.invalidBtype(btype: btype)
            }
            
            let cLevel: UInt8 = try blockDataStream.read()
            try blockDataStream.seek(to: position)
            guard cLevel >= 1 && cLevel <= maxLevel else {
                throw PstReadError.invalidCLevel(cLevel: cLevel)
            }

            let startCount = blocks.reduce(0) { $0 + $1.count }
            let lcbTotal: UInt32
            if cLevel == 0x01 {
                let xBlock = try XBLOCK(dataStream: &blockDataStream, type: type)
                // A data tree with no blocks holds nothing lcbTotal could describe: MSPST32 fails it.
                guard xBlock.cEnt > 0 else {
                    throw PstReadError.invalidCEnt(cEnt: xBlock.cEnt)
                }
                lcbTotal = xBlock.lcbTotal
                for bid in xBlock.rgbid {
                    try readBlocks(dataBid: bid, blocks: &blocks, maxLevel: 0)
                }
            } else {
                let xxBlock = try XXBLOCK(dataStream: &blockDataStream, type: type)
                guard xxBlock.cEnt > 0 else {
                    throw PstReadError.invalidCEnt(cEnt: xxBlock.cEnt)
                }
                lcbTotal = xxBlock.lcbTotal
                for bid in xxBlock.rgbid {
                    try readBlocks(dataBid: bid, blocks: &blocks, maxLevel: 1)
                }
            }

            // [MS-PST] 2.2.2.8.3.1, 2.2.2.8.3.2: lcbTotal is the size of all the data the tree refers to. When
            // it isn't, MSPST32 trusts lcbTotal: it cuts the data short, or fills the rest with zeros.
            var readCount = blocks.reduce(0) { $0 + $1.count } - startCount
            while readCount > Int(lcbTotal) {
                let excess = readCount - Int(lcbTotal)
                if blocks[blocks.count - 1].count <= excess {
                    readCount -= blocks.removeLast().count
                } else {
                    blocks[blocks.count - 1].removeLast(excess)
                    readCount -= excess
                }
            }
            if readCount < Int(lcbTotal) {
                blocks.append([UInt8](repeating: 0, count: Int(lcbTotal) - readCount))
            }
        } else {
            var buffer = try blockDataStream.readBytes(count: Int(block.inflatedLength))
            // [MS-PST] 5.2: the cyclic key is the lower DWORD of the block's BID.
            try Crypto.decrypt(buffer: &buffer, method: header.bCryptMethod, key: UInt32(truncatingIfNeeded: block.key), offset: 0, count: buffer.count)
            blocks.append(buffer)
        }
    }
    
    public func readSubNodeBlock(subNodeTree: BTree<Node>, nid: NID) throws -> [UInt8] {
        if nid.rawValue == 0 {
            return []
        }
        
        guard let node = subNodeTree.lookup(key: UInt64(nid.rawValue)) else {
            return []
        }

        // A subnode's data is always at bidData. bidSub, when set, holds that subnode's own
        // children (for example an embedded message's recipient and attachment tables) and
        // does not replace the data. [MS-PST] 2.2.2.8.3.3.1.1, 2.4.6.2.2
        return try readBlock(dataBid: node.dataBid)
    }
    
    public func readBlock(dataBid: BID) throws -> [UInt8] {
        let blocks = try readBlocks(dataBid: dataBid)
        let totalSize = blocks.map { $0.count }.reduce(0, +)
        var result: [UInt8] = []
        result.reserveCapacity(totalSize)
        for block in blocks {
            result.append(contentsOf: block)
        }
        
        return result
    }
}
