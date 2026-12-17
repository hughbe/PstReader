//
//  Provenance.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI

/// Some of the bytes of one block's data.
///
/// A block's data is what the block stores, decoded ([MS-PST] 5.1, 5.2) and, in the 4 KiB layout, inflated. So
/// `range` is in the bytes `NodeDatabase.data(_:)` returns for `bid`. When the block isn't compressed, the same bytes
/// are at `fileRange` in the file, encoded with the file's cipher.
public struct ByteSpan: Hashable, CustomStringConvertible, Sendable {
    /// The data block's ID.
    public let bid: BID
    /// Where the block starts in the file.
    public let blockOffset: UInt64
    /// The bytes, in the block's decoded data.
    public let range: Range<Int>
    /// Whether the block is compressed, so its data isn't at the same positions in the file.
    public let isCompressed: Bool

    /// Where the bytes are in the file, if the block isn't compressed. They're stored encoded with the file's cipher.
    public var fileRange: Range<UInt64>? {
        guard !isCompressed else {
            return nil
        }
        return blockOffset + UInt64(range.lowerBound) ..< blockOffset + UInt64(range.upperBound)
    }

    init(block: Block, range: Range<Int>) {
        self.bid = block.bid
        self.blockOffset = block.offset.rawValue
        self.range = range
        self.isCompressed = block.length != block.inflatedLength
    }

    /// Some of these bytes, from `offset` for `count` bytes.
    func narrowed(from offset: Int, count: Int) -> ByteSpan {
        let start = range.lowerBound + offset
        return ByteSpan(bid: bid, blockOffset: blockOffset, range: start ..< start + count, isCompressed: isCompressed)
    }

    private init(bid: BID, blockOffset: UInt64, range: Range<Int>, isCompressed: Bool) {
        self.bid = bid
        self.blockOffset = blockOffset
        self.range = range
        self.isCompressed = isCompressed
    }

    public var description: String {
        let where_ = fileRange.map { "file \($0.lowerBound)..<\($0.upperBound)" } ?? "compressed"
        return "block 0x\(String(bid.rawValue, radix: 16, uppercase: true)) bytes \(range.lowerBound)..<\(range.upperBound) (\(where_))"
    }
}

/// Where a stored value's bytes are in the file: provenance for a forensic report.
///
/// A PC record ([MS-PST] 2.3.3.3) holds a value of 4 bytes or fewer itself, and a table cell ([MS-PST] 2.3.4.4.2)
/// one of 8 bytes or fewer; any other value is in a heap allocation or a subnode the record or cell names.
public struct ValueLocation: Hashable, CustomStringConvertible, Sendable {
    public enum Storage: Hashable, Sendable {
        /// The PC record holds the value.
        case inRecord
        /// The table cell holds the value.
        case inCell
        /// A heap allocation holds the value: in the PC's or TC's heap, or for a 0xAC table's column, the column's
        /// own heap.
        case inHeap(HID)
        /// A subnode's data holds the value. For a PtypObject value, the heap allocation the record names gives
        /// the subnode.
        case inSubnode(NID)
        /// The record or cell names no data: the value is empty, or nil.
        case empty
    }

    /// How the value is stored.
    public let storage: Storage
    /// Where the PC record or table cell is. A PC record is 8 bytes: the property ID, its type and dwValueHnid.
    public let holder: ByteSpan?
    /// Where the value's bytes are, in order. For a value in a record or cell, the bytes of it that hold the
    /// value. Empty for an empty value.
    public let spans: [ByteSpan]
    /// Where the value has zero bytes that aren't in the file, as ranges of the value's bytes. The spans' bytes
    /// fill the rest, in order. A damaged data tree adds them: after its data, where its `lcbTotal` gives more than
    /// its blocks hold ([MS-PST] 2.2.2.8.3.1), and after a data block before the last that holds less than a whole
    /// block.
    public let zeros: [Range<Int>]

    init(storage: Storage, holder: ByteSpan?, spans: [ByteSpan], zeros: [Range<Int>] = []) {
        self.storage = storage
        self.holder = holder
        self.spans = spans
        self.zeros = zeros
    }

    /// How many bytes the value has.
    public var count: Int {
        return spans.reduce(0) { $0 + $1.range.count } + zeros.reduce(0) { $0 + $1.count }
    }

    public var description: String {
        var s = "\(storage)"
        if let holder = holder {
            s += ", record in \(holder)"
        }
        for span in spans {
            s += ", \(span)"
        }
        for range in zeros {
            s += ", zeros not in the file at \(range.lowerBound)..<\(range.upperBound)"
        }
        return s
    }
}

extension NodeDatabase {
    /// Where a data tree's data is: each data block's bytes, in order, and where the value has zeros that aren't in
    /// the file.
    func dataSpans(dataBid: BID) throws -> (spans: [ByteSpan], zeros: [Range<Int>]) {
        var spans: [ByteSpan] = []
        var zeros: [Range<Int>] = []
        var offset = 0
        for segment in try dataSegments(dataBid: dataBid) where segment.count > 0 {
            if let block = segment.block {
                spans.append(ByteSpan(block: block, range: 0 ..< segment.count))
            } else if let last = zeros.last, last.upperBound == offset {
                zeros[zeros.count - 1] = last.lowerBound ..< offset + segment.count
            } else {
                zeros.append(offset ..< offset + segment.count)
            }
            offset += segment.count
        }
        return (spans, zeros)
    }

    /// Where a subnode's data is.
    func subnodeLocation(_ nid: NID, in subnodes: BTree<Node>?, holder: ByteSpan?) throws -> ValueLocation {
        guard let node = subnodes?.lookup(key: UInt64(nid.rawValue)) else {
            throw PstReadError.noSuchNode(nid: nid.rawValue)
        }
        let (spans, zeros) = try dataSpans(dataBid: node.dataBid)
        return ValueLocation(storage: .inSubnode(nid), holder: holder, spans: spans, zeros: zeros)
    }
}

extension Heap {
    /// Where an allocation is in the file.
    func span(of hid: HID) throws -> ByteSpan? {
        let (block, bytes) = try range(of: hid)
        guard block < sources.count, let source = sources[block] else {
            return nil
        }
        return ByteSpan(block: source, range: bytes)
    }

    /// Where the value an HNID names is ([MS-PST] 2.3.3.2): a heap allocation, or a subnode's data.
    func location(of hnid: HNID, subnodes: BTree<Node>?, holder: ByteSpan?) throws -> ValueLocation {
        if hnid.rawValue == 0 {
            return ValueLocation(storage: .empty, holder: holder, spans: [])
        }
        if hnid.hidType == .hid {
            let hid = try hnid.hid
            if hid.isEmpty {
                return ValueLocation(storage: .empty, holder: holder, spans: [])
            }
            let span = try span(of: hid)
            return ValueLocation(storage: .inHeap(hid), holder: holder, spans: span.map { $0.range.isEmpty ? [] : [$0] } ?? [])
        }
        return try ndb.subnodeLocation(hnid.nid, in: subnodes, holder: holder)
    }
}

extension PropertyType {
    /// The bytes of dwValueHnid a PC record's value takes, for the types a PC record holds itself ([MS-PST] 2.3.3.3).
    var sizeInRecord: Int? {
        switch self {
        case .boolean:
            return 1
        case .integer16:
            return 2
        case .integer32, .floating32, .errorCode:
            return 4
        default:
            return nil
        }
    }

    /// Whether a table cell holds the value itself, rather than an HNID ([MS-PST] 2.3.4.4.2).
    var isInCell: Bool {
        switch self {
        case .boolean, .integer16, .integer32, .floating32, .errorCode, .floating64, .currency, .floatingTime, .integer64, .time:
            return true
        default:
            return false
        }
    }
}
