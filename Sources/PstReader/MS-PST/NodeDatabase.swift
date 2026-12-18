//
//  NodeDatabase.swift
//  
//
//  Created by Hugh Bellamy on 25/09/2020.
//

import CPstReader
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
///
/// `PstFile.nodeDatabase` gives a file's node database. Through it, every node, block and BTree page of the file can
/// be looked up and read as it is stored, which the messaging layer (`PstFile`) and the LTP layer (`Heap`,
/// `PropertyContext`, `TableContext`) are built on.
/// Safe to share between threads: each read takes its own copy of `dataStream`, and the BTrees, the blocks
/// checked so far and the problems found are only read and written while holding `lock` or `problemLock`.
public final class NodeDatabase: @unchecked Sendable {
    /// The file's layout: ANSI, Unicode, or the 4 KiB Unicode layout of newer OSTs.
    public var type: PstFileType {
        return header.type
    }

    /// Whether this is an offline storage table (OST) file rather than a PST.
    public var isOst: Bool {
        return header.wMagicClient == 0x4F53
    }

    /// The whole file. Each read takes its own copy to move through, so reads can run on several threads.
    let dataStream: DataStream
    /// The file's header ([MS-PST] 2.2.2.6), with the ROOT that leads to the NBT and BBT.
    public let header: HEADER
    private var nodeTree = BTree<Node>()
    private var blockTree = BTree<Block>()
    /// Whether a BTree page below the root is read only when a lookup first needs it, rather than when the file is
    /// opened. Opening then takes the same time however large the file is, and only the pages that are needed are
    /// ever read. A damaged page is reported when a lookup needs it, either way.
    let deferReadingNodes: Bool
    /// Whether to check the header's CRCs and the file's size, and each page and block trailer's BID, size
    /// and CRC, as Outlook does. Off, damaged pages and blocks are read as they are.
    private let checksIntegrity: Bool
    /// Whether to read past damage that would otherwise be an error, recording each in `problems`
    /// (`PstFile.ReadingOptions.recover`).
    let recovers: Bool
    /// What `.recover` has read past so far, in the order it was found, each once.
    private var problemList: [ReadProblem] = []
    private var problemSet = Set<ReadProblem>()
    /// Guards the problems, which are recorded while `lock` may be held.
    private let problemLock = Lock()
    /// Every node and block of the NBT and BBT, by key, built the first time a binary search misses in recovery.
    private var recoveryNodes: [UInt64: Node]? = nil
    private var recoveryBlocks: [UInt64: Block]? = nil
    /// Blocks whose trailers have been checked, so a block read again isn't checked again.
    private var checkedBlocks = Set<UInt64>()
    /// Guards `checkedBlocks` and the BTrees, whose pages are read the first time a lookup needs them.
    private let lock: Lock
    /// Blocks the BBT doesn't reference, by BID, which a carving view (`Carving.nodeDatabase`) also finds. BIDs are
    /// never reused ([MS-PST] 2.2.2.2), so a block the BBT doesn't list is the only block with its BID.
    private let carvedBlocks: [UInt64: Block]

    init(dataStream: inout DataStream, checksIntegrity: Bool = true, recovers: Bool = false) throws {
        self.lock = Lock()
        self.carvedBlocks = [:]
        self.deferReadingNodes = true
        self.dataStream = dataStream
        self.checksIntegrity = checksIntegrity
        self.recovers = recovers
        let header = try HEADER(dataStream: &dataStream)
        guard header.bCryptMethod != .windowsInformationProtection else {
            throw PstReadError.unsupportedWindowsInformationProtection
        }
        self.header = header

        // [MS-PST] 2.2.2.5: fAMapValid MUST be one of the values MS-PST defines. MSPST32 opens a file whose isn't,
        // so `.recover` reads past it, taking the AMaps as invalid.
        if FAMapValid(rawValue: header.root.fAMapValidRawValue) == nil {
            try recover(.invalidFAMapValid(fAMapValid: header.root.fAMapValidRawValue), by: .readAnyway)
        }

        if checksIntegrity {
            do {
                try checkHeader()
            } catch let error as PstReadError {
                try recover(error, by: .readAnyway)
            }
            // MSPST32 checks the first PMap's trailer as it opens a file, unless fAMapValid says the maps aren't valid.
            if let pageMap = try firstPageMap(), !pageMap.isValid {
                try recover(.invalidPageMap(offset: pageMap.offset), by: .ignored)
            }
        }

        try readBTPage(dataStream: &dataStream, offset: header.root.BREFNBT.ib, bid: header.root.BREFNBT.bid, ptype: .nodeBTree, parent: nodeTree.root)
        try readBTPage(dataStream: &dataStream, offset: header.root.BREFBBT.ib, bid: header.root.BREFBBT.bid, ptype: .blockBTree, parent: blockTree.root)
    }

    /// A view of `other` that also finds the blocks in `carvedBlocks` by BID. It shares `other`'s BTrees.
    init(_ other: NodeDatabase, carvedBlocks: [UInt64: Block]) {
        self.lock = other.lock
        self.carvedBlocks = carvedBlocks
        self.dataStream = other.dataStream
        self.header = other.header
        self.checksIntegrity = other.checksIntegrity
        self.recovers = other.recovers
        self.nodeTree = other.nodeTree
        self.blockTree = other.blockTree
        self.deferReadingNodes = other.deferReadingNodes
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
    func seek(dataStream: inout DataStream, offset: IB, count: Int) throws {
        guard offset.rawValue <= UInt64(dataStream.count), count <= dataStream.count - Int(offset.rawValue) else {
            throw PstReadError.offsetOutOfRange(offset: offset.rawValue)
        }

        try dataStream.seek(to: Int(offset.rawValue))
    }

    /// Reads the BTree page at `offset` and adds its entries below `parent`: an intermediate page's as subtrees,
    /// read now or when a lookup first needs them, and a leaf page's as nodes or blocks.
    func readBTPage(dataStream: inout DataStream, offset: IB, bid: BID, ptype: PageType, parent: TreeIntermediate) throws {
        // [MS-PST] 2.2.2.7.7: a BTree has at most 8 levels.
        guard parent.depth < 8 else {
            throw PstReadError.bTreeTooDeep
        }

        let page = try self.page(offset: offset, bid: bid, ptype: ptype, in: dataStream)
        switch page.entries {
        case let .intermediate(entries):
            for entry in entries {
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
            }
        case let .nodes(entries):
            parent.children.append(contentsOf: entries.map { Node(entry: $0) })
        case let .blocks(entries):
            parent.children.append(contentsOf: entries.map { Block(entry: $0) })
        }
    }

    /// Reads and checks the BTree page at `offset`, which `bid` names, of the tree `ptype` says, from the file or from
    /// `source`.
    func page(offset: IB, bid: BID, ptype: PageType, in source: DataStream? = nil) throws -> BTreePage {
        var dataStream = source ?? self.dataStream
        try seek(dataStream: &dataStream, offset: offset, count: Int(type.pageSize))

        // [MS-PST] 2.2.2.7.1: dwCRC covers the page up to its trailer. The trailer's bid isn't compared with the
        // BREF that points to the page, although Outlook's MSPST32 does and FileCheck reports it: when Aspose.Email
        // rewrites a page, it leaves the old BID in the header or parent page that points to it, and the page is
        // otherwise intact.
        let pageCRC = try dataStream.peekUnsafeBytes(count: Int(type.pageSize - type.pageTrailerSize)) { CRC32.compute($0) }
        let page = try BTPAGE(dataStream: &dataStream, type: type)
        guard page.pageTrailer.ptype == ptype else {
            throw PstReadError.invalidPageEntryType(pageEntryType: page.pageTrailer.ptype.rawValue)
        }
        let crcMatches = page.pageTrailer.dwCRC == pageCRC
        // [MS-PST] 2.2.2.7.1: wSig is the signature of the page's offset and BID. MSPST32 refuses a file with a page
        // whose wSig is wrong.
        let signatureMatches = page.pageTrailer.wSig == signature(ib: offset.rawValue, bid: page.pageTrailer.bid.rawValue)
        if checksIntegrity && !(crcMatches && signatureMatches) {
            try recover(.invalidPage(bid: bid.rawValue, offset: offset.rawValue), by: .readAnyway)
        }

        // [MS-PST] 2.2.2.7.7.1: a page's cLevel is 0 for a leaf and more for an intermediate page. Outlook 97's
        // MSPST32 also refuses a child page whose cLevel isn't below its parent's, but this doesn't: Aspose.Email
        // leaves pages like that in files it writes (destination.pst has a level-3 page below a level-2 one), whose
        // entries are otherwise intact. The depth check in readBTPage still stops a tree that loops.
        // [MS-PST] 2.2.2.7.7.1: entries can be padded, so implementations MUST advance by cbEnt, which can't be less
        // than an entry; cEntMax is how many entries of that size fit in the page, and cEnt how many there are.
        // MSPST32 refuses a page whose cbEnt isn't exactly an entry's size, or whose cEntMax isn't what fits.
        let entrySize: Int
        switch (page.cLevel > 0, ptype, type) {
        case (true, _, .ansi): entrySize = 12
        case (true, _, _): entrySize = 24
        case (false, .nodeBTree, .ansi): entrySize = 16
        case (false, .nodeBTree, _): entrySize = 32
        case (false, _, .ansi): entrySize = 12
        case (false, _, _): entrySize = 24
        }
        var stride = Int(page.cbEnt)
        if stride < entrySize {
            try recover(.invalidCbEnt(cbEnt: page.cbEnt), by: .usedRequiredSize)
            stride = entrySize
        }
        let fits = page.rgentries.count / stride
        if Int(page.cEntMax) != fits {
            try recover(.invalidCEntMax(cEntMax: page.cEntMax), by: .ignored)
        }
        var count = Int(page.cEnt)
        if count > fits || page.cEnt > page.cEntMax {
            try recover(.invalidCEnt(cEnt: UInt16(page.cEnt)), by: .readWhatFits)
            count = min(count, fits)
        }

        // The slots after the last entry: where entries have been removed, they may still be there.
        let unused = (count..<fits).filter { i in page.rgentries[i * stride..<(i + 1) * stride].contains { $0 != 0 } }
        func entries(_ indices: [Int]) throws -> BTreePage.Entries {
            var stream = DataStream(page.rgentries)
            func each<T>(_ read: (inout DataStream) throws -> T) throws -> [T] {
                return try indices.map { i in
                    try stream.seek(to: i * stride)
                    return try read(&stream)
                }
            }
            if page.cLevel > 0 {
                return .intermediate(try each { try BTENTRY(dataStream: &$0, type: type) })
            } else if ptype == .nodeBTree {
                return .nodes(try each { try NBTENTRY(dataStream: &$0, type: type) })
            } else {
                return .blocks(try each { try BBTENTRY(dataStream: &$0, type: type) })
            }
        }

        return BTreePage(offset: offset.rawValue, bid: bid, page: page, crcMatches: crcMatches, entries: try entries(Array(0..<count)), unusedEntries: try entries(unused))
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
    func lookupNode(nid: NID) throws -> Node? {
        let key = UInt64(nid.rawValue)
        let found = try lock.withLock {
            try nodeTree.lookup(key: key) { try self.readDeferred(intermediate: $0, ptype: .nodeBTree) }
        }
        guard found == nil, recovers else {
            return found
        }

        // A binary search misses an entry whose page's keys are out of order. Recovery searches every entry.
        let all = lock.withLock { () -> [UInt64: Node] in
            if recoveryNodes == nil {
                recoveryNodes = everyEntry(of: nodeTree, ptype: .nodeBTree)
            }
            return recoveryNodes!
        }
        guard let node = all[key] else {
            return nil
        }
        try recover(.entryOutOfOrder(key: key), by: .searchedEveryEntry)
        return node
    }

    /// Every entry of `tree`, by key, keeping the first of any repeated key. Pages that can't be read are left out.
    private func everyEntry<T: TreeNode>(of tree: BTree<T>, ptype: PageType) -> [UInt64: T] {
        var entries: [UInt64: T] = [:]
        func visit(_ intermediate: TreeIntermediate) {
            if intermediate.readDeferred {
                guard (try? readDeferred(intermediate: intermediate, ptype: ptype)) != nil else {
                    return
                }
            }
            for child in intermediate.children {
                if let child = child as? TreeIntermediate {
                    visit(child)
                } else if let entry = child as? T, entries[entry.key] == nil {
                    entries[entry.key] = entry
                }
            }
        }
        visit(tree.root)
        return entries
    }

    /// What `.recover` has read past so far.
    public var problems: [ReadProblem] {
        return problemLock.withLock { problemList }
    }

    /// Throws `error` or, in recovery, records it with what was done instead, so the caller can read on.
    /// [MS-PST] 2.3.3.2: an HNID that isn't an HID is the NID of a subnode of the node it's in. A value naming a
    /// subnode the node doesn't have can't be read: Outlook 97's MSPST32 refuses a message store with one. With
    /// `.recover`, the value is left out.
    func missingSubnode(_ nid: NID) throws {
        try recover(.noSuchNode(nid: nid.rawValue), by: .leftOut)
    }

    func recover(_ error: PstReadError, by recovery: ReadProblem.Recovery) throws {
        guard recovers else {
            throw error
        }
        let problem = ReadProblem(error: error, recovery: recovery)
        problemLock.withLock {
            if problemSet.insert(problem).inserted {
                problemList.append(problem)
            }
        }
    }
    
    func readSubNodeBTree(bid: BID) throws -> BTree<Node>? {
        if bid.rawValue == 0 {
            return nil
        }

        let tree = BTree<Node>()
        try readSubNodeBTree(bid: bid, parent: tree.root, allowSIBLOCK: true)
        return tree
    }
    
    /// Returns a stream over exactly the block's data (inflated for compressed 4K blocks), so a
    /// structure whose counts overrun the block throws instead of reading the bytes after it.
    func readAndDecompress(block: Block) throws -> DataStream {
        try checkTrailerOnce(block: block)
        var stream = dataStream
        try seek(dataStream: &stream, offset: block.offset, count: Int(block.length))
        
        if type == .unicode4K && block.length != block.inflatedLength {
            let inflated = try [UInt8](unsafeUninitializedCapacity: Int(block.inflatedLength)) { buffer, count in
                try inflate(block: block, from: stream, into: UnsafeMutableRawPointer(buffer.baseAddress!))
                count = Int(block.inflatedLength)
            }
            return DataStream(inflated)
        } else {
            return DataStream(slicing: dataStream, startIndex: Int(block.offset.rawValue), count: Int(block.length))
        }
    }

    /// Checks a block's trailer the first time the block is read, if integrity is being checked.
    func checkTrailerOnce(block: Block) throws {
        guard checksIntegrity, !lock.withLock({ checkedBlocks.contains(block.key) }) else {
            return
        }

        do {
            try checkTrailer(block: block)
        } catch let error as PstReadError {
            try recover(error, by: .readAnyway)
        }
        lock.withLock { _ = checkedBlocks.insert(block.key) }
    }
    
    /// Reads a node's data blocks, so their trailers are checked. A node that doesn't exist is left alone. Its
    /// subnode BTree isn't read: Outlook 97's, 2002's and 2003's MSPST32 open a file whose message store, root
    /// folder or receive folder table has a bidSub that names no block, or a block that isn't a subnode block.
    func checkBlocks(nid: NID) throws {
        guard let node = try lookupNode(nid: nid) else {
            return
        }

        _ = try readBlocks(dataBid: node.dataBid)
    }

    /// [MS-PST] 2.2.2.8.1: a block's trailer ends its allocation, which is its data and trailer rounded up
    /// to a multiple of 64 bytes (512 in the 4 KiB layout). The trailer's cb and bid are the block's, its wSig
    /// is the signature of the block's offset and BID, and dwCRC covers the cb bytes of stored data.
    /// Where a block's trailer is: at the end of its allocation.
    func trailerOffset(of block: Block) throws -> Int {
        let alignment = type.blockAlignment
        let trailerSize = Int(type.blockTrailerSize)
        let allocation = (Int(block.length) + trailerSize + alignment - 1) / alignment * alignment
        guard block.offset.rawValue <= UInt64(Int.max - allocation) else {
            throw PstReadError.invalidBlock(bid: block.key, offset: block.offset.rawValue)
        }
        let trailerOffset = Int(block.offset.rawValue) + allocation - trailerSize
        guard trailerOffset + trailerSize <= dataStream.count else {
            throw PstReadError.invalidBlock(bid: block.key, offset: block.offset.rawValue)
        }
        return trailerOffset
    }

    /// [MS-PST] 5.5: a page's or block's signature, from its offset and BID.
    func signature(ib: UInt64, bid: UInt64) -> UInt16 {
        let value = ib ^ bid
        return UInt16(truncatingIfNeeded: value >> 16) ^ UInt16(truncatingIfNeeded: value)
    }

    func checkTrailer(block: Block) throws {
        let trailerOffset = try self.trailerOffset(of: block)
        var stream = dataStream
        try stream.seek(to: trailerOffset)
        let trailer = try BLOCKTRAILER(dataStream: &stream, type: type)
        try stream.seek(to: Int(block.offset.rawValue))
        let crc = try stream.peekUnsafeBytes(count: Int(block.length)) { CRC32.compute($0) }
        // [MS-PST] 2.2.2.2: the r bit (bit 0) is reserved, so it isn't compared. MSPST32 can't read a block whose
        // wSig is wrong.
        guard trailer.bb == block.length, (trailer.bid.rawValue ^ block.key) & ~1 == 0, trailer.dwCRC == crc,
              trailer.wSig == signature(ib: block.offset.rawValue, bid: trailer.bid.rawValue) else {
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
            for entry in try searchable(slBlock.rgentries, key: { UInt64($0.nid.rawValue) }) {
                parent.children.append(Node(entry: entry))
            }
        case 0x01:
            let siBlock = try SIBLOCK(dataStream: &blockDataStream, type: type)
            for entry in try searchable(siBlock.rgentries, key: { UInt64($0.nid.rawValue) }) {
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
    func lookupBlock(bid: BID) throws -> Block? {
        // [MS-PST] 2.2.2.2: clear only the r bit (bit 0), which is reserved but sometimes set.
        let key = bid.rawValue & ~1
        let found = try lock.withLock {
            try blockTree.lookup(key: key) { try self.readDeferred(intermediate: $0, ptype: .blockBTree) }
        }
        if found == nil, let carved = carvedBlocks[key] {
            return carved
        }
        guard found == nil, recovers else {
            return found
        }

        let all = lock.withLock { () -> [UInt64: Block] in
            if recoveryBlocks == nil {
                recoveryBlocks = everyEntry(of: blockTree, ptype: .blockBTree)
            }
            return recoveryBlocks!
        }
        guard let block = all[key] else {
            return nil
        }
        try recover(.entryOutOfOrder(key: key), by: .searchedEveryEntry)
        return block
    }

    /// [MS-PST] 2.2.2.7.7, 2.2.2.8.3.3, 2.3.2: a level's entries are sorted by key, and MSPST32 finds them by binary
    /// search, so an entry out of order in a damaged level is left out when such a search wouldn't find it. In
    /// recovery the others are kept too, after the ones a search finds, and the result is sorted so a binary
    /// search finds them all.
    func searchable<Entry>(_ entries: [Entry], key: (Entry) -> UInt64) throws -> [Entry] {
        let keys = entries.map(key)
        let reachable = binarySearchReachable(keys)
        var result = zip(entries, reachable).filter { $0.1 }.map { $0.0 }
        guard recovers, result.count < entries.count else {
            return result
        }

        var seen = Set(result.map(key))
        for (entry, isReachable) in zip(entries, reachable) where !isReachable && seen.insert(key(entry)).inserted {
            try recover(.entryOutOfOrder(key: key(entry)), by: .searchedEveryEntry)
            result.append(entry)
        }
        return result.enumerated().sorted { (key($0.element), $0.offset) < (key($1.element), $1.offset) }.map(\.element)
    }
    
    /// The data a data tree refers to ([MS-PST] 2.2.2.8.3), one array for each data block, as a heap or a table's
    /// row matrix is read.
    func readBlocks(dataBid: BID) throws -> [[UInt8]] {
        return try readBlocksWithSources(dataBid: dataBid).map(\.bytes)
    }

    /// As `readBlocks`, with the data block each array comes from: nil for zeros a damaged lcbTotal adds.
    func readBlocksWithSources(dataBid: BID) throws -> [(block: Block?, bytes: [UInt8])] {
        var segments: [Segment] = []
        try collectSegments(dataBid: dataBid, segments: &segments, maxLevel: 2)
        return try segments.map { segment in
            let bytes = try [UInt8](unsafeUninitializedCapacity: segment.count) { buffer, count in
                if let block = segment.block {
                    try readLeaf(block, count: segment.count, into: buffer.baseAddress.map(UnsafeMutableRawPointer.init))
                } else {
                    buffer.initialize(repeating: 0)
                }
                count = segment.count
            }
            return (segment.block, bytes)
        }
    }

    /// The pieces of a data tree's data, read as one value, without reading them: each data block and how many
    /// bytes of it the value uses, or with no block, a number of zeros.
    func dataSegments(dataBid: BID) throws -> [(block: Block?, count: Int)] {
        var segments: [Segment] = []
        try collectSegments(dataBid: dataBid, segments: &segments, maxLevel: 2, asValue: true)
        return segments.map { ($0.block, $0.count) }
    }

    /// The data a data tree refers to ([MS-PST] 2.2.2.8.3), in one piece: each block is decoded straight from the
    /// file into it, so a value as large as an attachment is copied once.
    func readData(dataBid: BID) throws -> Data {
        var segments: [Segment] = []
        try collectSegments(dataBid: dataBid, segments: &segments, maxLevel: 2, asValue: true)
        let count = segments.reduce(0) { $0 + $1.count }
        guard count > 0 else {
            return Data()
        }

        // Every byte is written below, so the buffer isn't zeroed first.
        guard let destination = malloc(count) else {
            throw PstReadError.outOfMemory(count: count)
        }

        do {
            var offset = 0
            for segment in segments {
                if let block = segment.block {
                    try readLeaf(block, count: segment.count, into: destination + offset)
                } else {
                    // Where lcbTotal says there's more data than the blocks hold, or a block before the last holds
                    // less than a whole block, the rest is zeros.
                    memset(destination + offset, 0, segment.count)
                }
                offset += segment.count
            }
        } catch {
            free(destination)
            throw error
        }

        return Data(bytesNoCopy: destination, count: count, deallocator: .free)
    }

    /// Calls `body` with a data tree's data a piece at a time, in order, so a large value never has to be held in
    /// memory at once. Each piece is at most one block's data, and is valid only during the call.
    func readData(dataBid: BID, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        var segments: [Segment] = []
        try collectSegments(dataBid: dataBid, segments: &segments, maxLevel: 2, asValue: true)
        guard let largest = segments.map(\.count).max(), largest > 0 else {
            return
        }

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: largest, alignment: 16)
        defer { buffer.deallocate() }
        for segment in segments where segment.count > 0 {
            if let block = segment.block {
                try readLeaf(block, count: segment.count, into: buffer.baseAddress!)
            } else {
                // Where lcbTotal says there's more data than the blocks hold, or a block before the last holds less
                // than a whole block, the rest is zeros.
                memset(buffer.baseAddress!, 0, segment.count)
            }
            try body(UnsafeRawBufferPointer(start: buffer.baseAddress!, count: segment.count))
        }
    }

    /// Part of a data tree's data: the first `count` bytes of a data block or, with no block, `count` zeros.
    private struct Segment {
        let block: Block?
        var count: Int
    }

    /// [MS-PST] 2.2.2.8.3: an XXBLOCK (cLevel 2) points to XBLOCKs, and an XBLOCK (cLevel 1) points
    /// to data blocks. `maxLevel` is the highest level allowed at this point in the tree. With `asValue`, each of an
    /// XBLOCK's data blocks is placed where MSPST32 places it when it reads the tree as one value.
    private func collectSegments(dataBid: BID, segments: inout [Segment], maxLevel: UInt8, asValue: Bool = false) throws {
        guard let block = try lookupBlock(bid: dataBid) else {
            throw PstReadError.noSuchBlock(bid: dataBid.rawValue)
        }

        guard block.isInternal else {
            if maxLevel == 1 {
                try recover(.dataBlockInXXBlock(bid: dataBid.rawValue), by: .readAnyway)
            }
            segments.append(Segment(block: block, count: Int(block.inflatedLength)))
            return
        }

        var blockDataStream = try readAndDecompress(block: block)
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

        let start = segments.count
        let lcbTotal: UInt32
        if cLevel == 0x01 {
            let xBlock = try XBLOCK(dataStream: &blockDataStream, type: type)
            // A data tree with no blocks holds nothing lcbTotal could describe: MSPST32 fails it.
            if xBlock.cEnt == 0 {
                try recover(.invalidCEnt(cEnt: xBlock.cEnt), by: .readEveryBlock)
            }
            lcbTotal = xBlock.lcbTotal
            for bid in xBlock.rgbid {
                try collectSegments(dataBid: bid, segments: &segments, maxLevel: 0)
            }
        } else {
            let xxBlock = try XXBLOCK(dataStream: &blockDataStream, type: type)
            if xxBlock.cEnt == 0 {
                try recover(.invalidCEnt(cEnt: xxBlock.cEnt), by: .readEveryBlock)
            }
            lcbTotal = xxBlock.lcbTotal
            for bid in xxBlock.rgbid {
                try collectSegments(dataBid: bid, segments: &segments, maxLevel: 1, asValue: asValue)
            }
        }

        // [MS-PST] 2.2.2.8.3.1, 2.2.2.8.3.2: lcbTotal is the size of all the data the tree refers to. When
        // it isn't, MSPST32 trusts lcbTotal: it cuts the data short, or reads on past the last block (into the
        // block's padding and trailer, then memory it never filled). Here the rest is zeros instead. A block
        // that's cut off entirely isn't read, as MSPST32 doesn't read it.
        //
        // An lcbTotal more than the tree's blocks could ever hold isn't a size at all: MSPST32 still trusts it,
        // up to whatever it can allocate, but here it's an error, so a damaged size can't make a reader produce
        // gigabytes of zeros.
        //
        // In recovery, a wrong lcbTotal reads every block's data as it is, neither cut short nor padded.
        let blockCapacity = Int(type.blockSize) - Int(type.blockTrailerSize)
        let capacity = segments[start...].reduce(0) { $0 + max($1.count, blockCapacity) }
        var readCount = segments[start...].reduce(0) { $0 + $1.count }
        if recovers && readCount != Int(lcbTotal) {
            try recover(.invalidLcbTotal(lcbTotal: lcbTotal, capacity: capacity), by: .readEveryBlock)
            return
        }
        guard Int(lcbTotal) <= capacity else {
            throw PstReadError.invalidLcbTotal(lcbTotal: lcbTotal, capacity: capacity)
        }

        // MSPST32 copies each of an XBLOCK's data blocks to where it would start if every block before it were
        // full, so a block before the last that holds less leaves a gap, which it doesn't fill. Here the gap is
        // zeros, as at the end.
        if asValue && cLevel == 0x01 {
            for index in stride(from: segments.count - 2, through: start, by: -1) where segments[index].count < blockCapacity {
                let gap = blockCapacity - segments[index].count
                segments.insert(Segment(block: nil, count: gap), at: index + 1)
                readCount += gap
            }
        }

        while readCount > Int(lcbTotal) {
            let excess = readCount - Int(lcbTotal)
            if segments[segments.count - 1].count <= excess {
                readCount -= segments.removeLast().count
            } else {
                segments[segments.count - 1].count -= excess
                readCount -= excess
            }
        }
        if readCount < Int(lcbTotal) {
            segments.append(Segment(block: nil, count: Int(lcbTotal) - readCount))
        }
    }

    /// Decodes the first `count` bytes of a data block's data into `destination`, checking the block's trailer
    /// first. Its bytes go straight from the file to `destination`, decrypted ([MS-PST] 5.1, 5.2) as they're
    /// copied, or inflated there first if the block is compressed.
    func readLeaf(_ block: Block, count: Int, into destination: UnsafeMutableRawPointer?) throws {
        try checkTrailerOnce(block: block)
        var stream = dataStream
        try seek(dataStream: &stream, offset: block.offset, count: Int(block.length))
        guard count > 0, let destination = destination else {
            return
        }

        // [MS-PST] 5.2: the cyclic key is the lower DWORD of the block's BID.
        let key = UInt32(truncatingIfNeeded: block.key)
        if type == .unicode4K && block.length != block.inflatedLength {
            if count == Int(block.inflatedLength) {
                try inflate(block: block, from: stream, into: destination)
            } else {
                let inflated = try [UInt8](unsafeUninitializedCapacity: Int(block.inflatedLength)) { buffer, inflatedCount in
                    try inflate(block: block, from: stream, into: UnsafeMutableRawPointer(buffer.baseAddress!))
                    inflatedCount = Int(block.inflatedLength)
                }
                inflated.withUnsafeBytes { destination.copyMemory(from: $0.baseAddress!, byteCount: count) }
            }
            try Crypto.decrypt(from: UnsafeRawPointer(destination), to: destination, count: count, method: header.bCryptMethod, key: key)
        } else {
            guard count <= Int(block.length) else {
                throw PstReadError.invalidBlock(bid: block.key, offset: block.offset.rawValue)
            }
            try stream.peekUnsafeBytes(count: count) { source in
                try Crypto.decrypt(from: source.baseAddress!, to: destination, count: count, method: header.bCryptMethod, key: key)
            }
        }
    }

    /// Inflates a compressed block of the 4 KiB layout, which `stream` is at, into exactly its `cbInflated` bytes
    /// at `destination`. Its data is a zlib stream: a 2-byte header, then deflate data.
    private func inflate(block: Block, from stream: DataStream, into destination: UnsafeMutableRawPointer) throws {
        var stream = stream
        let signature: UInt16 = try stream.read(endianess: .bigEndian)
        if signature != 0x789C {
            throw PstReadError.invalidDeflateStreamSignature(signature: signature)
        }

        let inflatedCount = Int(block.inflatedLength)
        let written = try stream.peekUnsafeBytes(count: Int(block.length) - 2) { source in
            cpstreader_inflate(source.baseAddress, source.count, destination, inflatedCount)
        }
        guard written == inflatedCount else {
            throw PstReadError.invalidDeflateStream(bid: block.key)
        }
    }

    /// A subnode's data, or nil when, with `.recover`, the subnode isn't there and its value is left out.
    func readSubNodeData(subNodeTree: BTree<Node>, nid: NID) throws -> Data? {
        if nid.rawValue == 0 {
            return Data()
        }
        
        guard let node = subNodeTree.lookup(key: UInt64(nid.rawValue)) else {
            try missingSubnode(nid)
            return nil
        }

        // A subnode's data is always at bidData. bidSub, when set, holds that subnode's own
        // children (for example an embedded message's recipient and attachment tables) and
        // does not replace the data. [MS-PST] 2.2.2.8.3.3.1.1, 2.4.6.2.2
        return try readData(dataBid: node.dataBid)
    }
}
