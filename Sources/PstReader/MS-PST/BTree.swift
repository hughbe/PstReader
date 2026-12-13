//
//  BTree.swift
//  
//
//  Created by Hugh Bellamy on 25/09/2020.
//

import Foundation
import MAPI

/// [MS-PST] 2.2.2.7.7 BTrees
/// BTrees are widely used throughout the PST file format. In the NDB Layer, BTrees are the building
/// blocks for the NBT and BBT, which are used to quickly navigate and search nodes and blocks. The PST
/// file format uses a general BTree implementation that supports up to 8 intermediate levels.
internal struct BTree<T> : CustomDebugStringConvertible where T: TreeNode {
    public var root = TreeIntermediate(key: 0)
    
    public func lookup(key: UInt64, readDeferred: ((TreeIntermediate) throws -> Void)? = nil) rethrows -> T? {
        return try lookupTreeNode(parent: root, key: key, readDeferred: readDeferred) as? T
    }
    
    /// [MS-PST] 2.2.2.7.7: a page's entries are sorted by key. Outlook's MSPST32 finds a key by binary search, as
    /// this does: in an intermediate page, the last entry whose key is at most the one sought; in a leaf page, the
    /// entry with that key. In a damaged page whose entries are out of order, the search may miss an entry, which is
    /// then not found, as it isn't for MSPST32.
    private func lookupTreeNode(parent: TreeIntermediate, key: UInt64, readDeferred: ((TreeIntermediate) throws -> Void)?) rethrows -> TreeNode? {
        if parent.readDeferred {
            try readDeferred!(parent)
        }

        let children = parent.children
        guard let first = children.first else {
            return nil
        }

        var low = 0
        var high = children.count - 1
        if first is TreeIntermediate {
            // A key below every child's goes to the first child, as in Outlook 97's MSPST32: it never compares
            // with the first entry's btkey, so a damaged one there loses nothing. In an intact page that key is
            // the lowest in the subtree ([MS-PST] 2.2.2.7.7.2), so nothing below it can be found anyway.
            var found = first as? TreeIntermediate
            low = 1
            while low <= high {
                let middle = (low + high) / 2
                if children[middle].key <= key {
                    found = children[middle] as? TreeIntermediate
                    low = middle + 1
                } else {
                    high = middle - 1
                }
            }

            guard let next = found else {
                return nil
            }

            return try lookupTreeNode(parent: next, key: key, readDeferred: readDeferred)
        }

        while low <= high {
            let middle = (low + high) / 2
            if children[middle].key == key {
                return children[middle]
            } else if children[middle].key < key {
                low = middle + 1
            } else {
                high = middle - 1
            }
        }

        return nil
    }
    
    public var debugDescription: String {
        return root.debugDescription
    }
}

/// The only thing that a tree node must have is a key
/// Safe to share between threads: a node is changed only while it's being built, before anything else can see it,
/// except the NBT's and BBT's deferred pages, which a lookup reads in while holding `NodeDatabase`'s lock.
internal class TreeNode: CustomDebugStringConvertible, @unchecked Sendable {
    var key: UInt64
    
    public init(key: UInt64) {
        self.key = key
    }
    
    public var debugDescription: String {
        fatalError("Should override")
    }
}

/// Non-terminal tree nodes have children
internal class TreeIntermediate: TreeNode, @unchecked Sendable {
    var children: [TreeNode] = []
    /// The page holding this subtree's entries, when it hasn't been read yet.
    var pageRef: BREF? = nil
    /// Number of BTree pages above this one.
    let depth: Int

    public init(key: UInt64, depth: Int = 0) {
        self.depth = depth
        super.init(key: key)
    }
    var readDeferred: Bool {
        return pageRef != nil
    }
    
    public override var debugDescription: String {
        var s = "Key: \(key)\n"
        for child in children {
            s += "- \(child)"
        }
        
        return s
    }
}

internal class Node: TreeNode, @unchecked Sendable {
    public var type: NIDType
    public var dataBid: BID
    public var subDataBid: BID
    public var parent: NID?
    
    public init(entry: NBTENTRY) {
        self.type = entry.nid.type
        self.dataBid = entry.bidData
        self.subDataBid = entry.bidSub
        self.parent = entry.nidParent
        super.init(key: UInt64(entry.nid.rawValue))
    }
    
    public init(entry: SLENTRY) {
        self.type = entry.nid.type
        self.dataBid = entry.bidData
        self.subDataBid = entry.bidSub
        self.parent = nil
        super.init(key: UInt64(entry.nid.rawValue))
    }
    
    public override var debugDescription: String {
        var s = "Node\n"
        s += "- key: \(key)\n"
        s += "- type: \(type)\n"
        s += "- dataBid: \(dataBid)\n"
        s += "- subDataBid: \(subDataBid)\n"
        if let parent = parent {
            s += "- parent: \(parent)\n"
        }
        return s
    }
}

internal class Block: TreeNode, @unchecked Sendable {
    var bid: BID
    var offset: IB
    var length: UInt16
    var inflatedLength: UInt16
    var cRef: UInt16

    var isInternal: Bool {
        return (key & 0x02) != 0
    }
    
    public init(entry: BBTENTRY) {
        self.bid = entry.BREF.bid
        self.offset = entry.BREF.ib
        self.length = entry.cb
        self.inflatedLength = entry.type == .unicode4K ? entry.cbInflated! : entry.cb
        self.cRef = entry.cRef
        super.init(key: entry.BREF.bid.rawValue)
    }

    init(bid: BID, offset: IB, length: UInt16, inflatedLength: UInt16) {
        self.bid = bid
        self.offset = offset
        self.length = length
        self.inflatedLength = inflatedLength
        self.cRef = 0
        super.init(key: bid.rawValue & ~1)
    }

    init(_ entry: BlockEntry) {
        self.bid = entry.bid
        self.offset = IB(rawValue: entry.offset, type: entry.bid.type)
        self.length = UInt16(entry.size)
        self.inflatedLength = UInt16(entry.inflatedSize)
        self.cRef = entry.referenceCount
        super.init(key: entry.bid.rawValue)
    }
    
    public override var debugDescription: String {
        var s = "Block\n"
        s += "- key: \(key)\n"
        s += "- offset: \(offset)\n"
        s += "- length: \(length)\n"
        s += "- inflatedLength: \(inflatedLength)\n"
        return s
    }
}

/// Which entries of a B-tree level a binary search finds, as MSPST32 finds them. In a sorted level that's all of
/// them. In a damaged one, an entry out of order, or one repeating a key, may not be found, and so isn't read.
/// The entries found are always in order, so a search of only those finds each of them.
func binarySearchReachable<Key: Comparable>(_ keys: [Key]) -> [Bool] {
    if zip(keys, keys.dropFirst()).allSatisfy({ $0 < $1 }) {
        return [Bool](repeating: true, count: keys.count)
    }

    return keys.indices.map { index in
        var low = 0
        var high = keys.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if keys[middle] == keys[index] {
                return middle == index
            } else if keys[middle] < keys[index] {
                low = middle + 1
            } else {
                high = middle - 1
            }
        }

        return false
    }
}
