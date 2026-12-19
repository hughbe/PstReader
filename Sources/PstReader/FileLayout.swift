//
//  FileLayout.swift
//
//
//  Created by Hugh Bellamy on 19/12/2026.
//

import Foundation
import MAPI

/// What each part of a .pst or .ost file holds: the header, the allocation map pages, the pages of the node and block
/// BTrees, and every block the block BTree lists, with the nodes that use it. Space that holds none of these is free or
/// unaccounted for, as the AMaps mark it.
///
/// A .pst file has three layers ([MS-PST] 1.3.1). The node database (NDB) stores nodes, each with its data in blocks and
/// its subnodes in a subnode BTree. The lists, tables and properties layer (LTP) stores heaps, property contexts and table
/// contexts in a node's data. The messaging layer stores folders, messages and attachments as nodes and subnodes. The
/// layout is the NDB's view of the file; each block's uses give the node, and so the messaging object, it belongs to.
public struct FileLayout: Sendable {
    /// What a region of the file holds.
    public enum Kind: Hashable, Sendable {
        /// The file header ([MS-PST] 2.2.2.6).
        case header
        /// Space before the first AMap that holds neither the header nor the DList.
        case reserved
        /// The DList ([MS-PST] 2.2.2.7.4).
        case densityList
        /// An AMap, PMap or FMap page ([MS-PST] 2.2.2.7.2, 2.2.2.7.3, 2.2.2.7.5).
        case allocationMap(PageType)
        /// A page of the node BTree, which lists every node ([MS-PST] 2.2.2.7.7).
        case nodeBTree
        /// A page of the block BTree, which lists every block ([MS-PST] 2.2.2.7.7).
        case blockBTree
        /// A data block: part of a node's or subnode's data ([MS-PST] 2.2.2.8.3.1).
        case dataBlock
        /// An XBLOCK or XXBLOCK of a data tree, or an SLBLOCK or SIBLOCK of a subnode BTree ([MS-PST] 2.2.2.8.3.2,
        /// 2.2.2.8.3.3).
        case internalBlock
        /// A block the block BTree lists that no node uses. Outlook frees such a block when its reference count falls to
        /// zero, so it often holds an older version of an object, or a deleted one.
        case unreferencedBlock
        /// Space the AMaps mark as free. It can still hold the bytes of something deleted.
        case free
        /// Space the AMaps mark as allocated that no page or listed block is in. It can hold a block the block BTree no
        /// longer lists.
        case unaccounted
    }

    /// A node that uses a block, and how.
    public struct BlockUse: Hashable, Sendable {
        /// The node in the node BTree.
        public let node: NID
        /// The subnodes from `node` down to the one that uses the block, if a subnode does.
        public let subnodes: [NID]
        /// Whether the block is part of the subnode BTree of `owner`, rather than part of its data.
        public let inSubnodeBTree: Bool

        /// The node or subnode that uses the block.
        public var owner: NID {
            return subnodes.last ?? node
        }
    }

    /// A range of the file and what it holds.
    public struct Region: Sendable {
        /// Where the region is in the file. A block's region includes its padding and trailer.
        public let range: Range<UInt64>
        public let kind: Kind
        /// For a block, its block BTree entry.
        public let block: BlockEntry?
        /// For a block, the nodes that use it. A block has one use, except one that several nodes share.
        public let uses: [BlockUse]
        /// For a BTree page, its level: 0 for a leaf page.
        public let level: UInt8?
    }

    /// How many bytes the file has.
    public let fileSize: UInt64
    public let type: PstFileType
    /// The regions, by where they start. Regions overlap only in a damaged file.
    public let regions: [Region]
    /// Nodes whose data tree or subnode BTree couldn't be read. The blocks they would use may be listed as unreferenced.
    public let unreadableNodes: [NID]

    /// How many bytes each kind of region takes up.
    public var bytesByKind: [Kind: UInt64] {
        var bytes: [Kind: UInt64] = [:]
        for region in regions {
            bytes[region.kind, default: 0] += UInt64(region.range.count)
        }
        return bytes
    }

    /// The regions that hold any of `range`, in order. The regions are found by binary search.
    public func regions(overlapping range: Range<UInt64>) -> ArraySlice<Region> {
        // The first region that ends after the range starts. Regions are sorted by start and, in an undamaged file,
        // don't overlap, so their ends are sorted too.
        var low = 0
        var high = regions.count
        while low < high {
            let middle = (low + high) / 2
            if regions[middle].range.upperBound <= range.lowerBound {
                low = middle + 1
            } else {
                high = middle
            }
        }
        var end = low
        while end < regions.count && regions[end].range.lowerBound < range.upperBound {
            end += 1
        }
        return regions[low ..< end]
    }

    init(nodeDatabase ndb: NodeDatabase) throws {
        let type = ndb.type
        let fileSize = UInt64(ndb.dataStream.count)
        let pageSize = UInt64(type.pageSize)
        let alignment = UInt64(type.blockAlignment)
        var regions: [Region] = []

        // The header, the DList and the space before the first AMap.
        let firstAMap = min(type.firstAllocationMapOffset, fileSize)
        let headerSize = min(UInt64(type == .ansi ? 512 : 564), firstAMap)
        regions.append(Region(range: 0 ..< headerSize, kind: .header, block: nil, uses: [], level: nil))
        let maps = try? ndb.allocationMaps()
        if let list = maps?.densityList, list.offset >= headerSize, list.offset + pageSize <= firstAMap {
            if list.offset > headerSize {
                regions.append(Region(range: headerSize ..< list.offset, kind: .reserved, block: nil, uses: [], level: nil))
            }
            regions.append(Region(range: list.offset ..< list.offset + pageSize, kind: .densityList, block: nil, uses: [], level: nil))
            if list.offset + pageSize < firstAMap {
                regions.append(Region(range: list.offset + pageSize ..< firstAMap, kind: .reserved, block: nil, uses: [], level: nil))
            }
        } else if headerSize < firstAMap {
            regions.append(Region(range: headerSize ..< firstAMap, kind: .reserved, block: nil, uses: [], level: nil))
        }

        // The allocation map pages.
        for map in maps?.allocationMaps ?? [] {
            regions.append(Region(range: map.page.offset ..< min(map.page.offset + pageSize, fileSize), kind: .allocationMap(.allocationMap),
                                  block: nil, uses: [], level: nil))
        }
        for page in maps?.pageMaps ?? [] {
            regions.append(Region(range: page.offset ..< min(page.offset + pageSize, fileSize), kind: .allocationMap(.allocationPageMap),
                                  block: nil, uses: [], level: nil))
        }
        for page in maps?.freeMaps ?? [] {
            regions.append(Region(range: page.offset ..< min(page.offset + pageSize, fileSize), kind: .allocationMap(.freeMap),
                                  block: nil, uses: [], level: nil))
        }

        // The BTree pages.
        for page in try ndb.nodeBTreePages() {
            regions.append(Region(range: page.offset ..< min(page.offset + pageSize, fileSize), kind: .nodeBTree, block: nil, uses: [],
                                  level: page.page.cLevel))
        }
        for page in try ndb.blockBTreePages() {
            regions.append(Region(range: page.offset ..< min(page.offset + pageSize, fileSize), kind: .blockBTree, block: nil, uses: [],
                                  level: page.page.cLevel))
        }

        // Which nodes use each block. A node's data tree and subnode BTree are walked, and each subnode's in turn.
        var uses: [UInt64: [BlockUse]] = [:]
        var unreadable: [NID] = []
        func record(_ blocks: [BlockEntry], node: NID, subnodes: [NID], inSubnodeBTree: Bool) {
            let use = BlockUse(node: node, subnodes: subnodes, inSubnodeBTree: inSubnodeBTree)
            for block in blocks {
                uses[block.bid.rawValue & ~1, default: []].append(use)
            }
        }
        func visit(dataBid: BID, subnodeBid: BID?, node: NID, path: [NID], depth: Int) {
            do {
                // A node with no data has a data BID of 0.
                if dataBid.rawValue != 0 {
                    let tree = try ndb.dataTree(dataBid)
                    record(tree.internalBlocks + tree.dataBlocks, node: node, subnodes: path, inSubnodeBTree: false)
                }
                if let subnodeBid, depth < 8 {
                    let subnodes = try ndb.subnodes(subnodeBid)
                    record(try ndb.subnodeBTreeBlocks(subnodeBid), node: node, subnodes: path, inSubnodeBTree: true)
                    for entry in subnodes.entries {
                        visit(dataBid: entry.dataBid, subnodeBid: entry.subnodeBid, node: node, path: path + [entry.nid], depth: depth + 1)
                    }
                }
            } catch {
                unreadable.append(path.last ?? node)
            }
        }
        for node in try ndb.nodes() {
            visit(dataBid: node.dataBid, subnodeBid: node.subnodeBid, node: node.nid, path: [], depth: 0)
        }

        // The blocks.
        for block in try ndb.blocks() {
            let size = (UInt64(block.size) + UInt64(type.blockTrailerSize) + alignment - 1) / alignment * alignment
            let range = block.offset ..< min(block.offset + size, fileSize)
            let blockUses = uses[block.bid.rawValue & ~1] ?? []
            let kind: Kind = blockUses.isEmpty ? .unreferencedBlock : block.isInternal ? .internalBlock : .dataBlock
            regions.append(Region(range: range, kind: kind, block: block, uses: blockUses, level: nil))
        }

        regions.sort { $0.range.lowerBound < $1.range.lowerBound }

        // The space between, as free or unaccounted for, by what the AMaps say of each unit.
        var gaps: [Region] = []
        var covered = firstAMap
        func fill(_ gap: Range<UInt64>) {
            guard !gap.isEmpty else {
                return
            }
            guard let maps, maps.areValid else {
                gaps.append(Region(range: gap, kind: .unaccounted, block: nil, uses: [], level: nil))
                return
            }
            let unit = UInt64(type == .unicode4K ? 512 : 64)
            var start = gap.lowerBound
            var current: Kind?
            var offset = gap.lowerBound
            while offset < gap.upperBound {
                let next = min((offset / unit + 1) * unit, gap.upperBound)
                let kind: Kind = maps.allocation(of: offset ..< next) == .free ? .free : .unaccounted
                if kind != current {
                    if let current, start < offset {
                        gaps.append(Region(range: start ..< offset, kind: current, block: nil, uses: [], level: nil))
                    }
                    current = kind
                    start = offset
                }
                offset = next
            }
            if let current, start < gap.upperBound {
                gaps.append(Region(range: start ..< gap.upperBound, kind: current, block: nil, uses: [], level: nil))
            }
        }
        for region in regions where region.range.upperBound > firstAMap {
            if region.range.lowerBound > covered {
                fill(covered ..< region.range.lowerBound)
            }
            covered = max(covered, region.range.upperBound)
        }
        if covered < fileSize {
            fill(covered ..< fileSize)
        }

        self.fileSize = fileSize
        self.type = type
        self.regions = (regions + gaps).sorted { $0.range.lowerBound < $1.range.lowerBound }
        self.unreadableNodes = unreadable
    }
}

public extension PstFile {
    /// What each part of the file holds, and which node uses each block. It reads every node's data tree and subnode
    /// BTree, so it takes a while for a large file.
    func layout() throws -> FileLayout {
        return try FileLayout(nodeDatabase: nodeDatabase)
    }
}
