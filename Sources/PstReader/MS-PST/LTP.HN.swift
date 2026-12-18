//
//  LTP.HN.swift
//  
//
//  Created by Hugh Bellamy on 09/10/2020.
//

import DataStream
import Foundation
import MAPI

/// [MS-PST] 2.3.1 HN (Heap-on-Node)
/// The Heap-on-Node defines a standard heap over a node's data stream. Taking advantage of the
/// flexible structure of the node, the organization of the heap data can take on several forms, depending
/// on how much data is stored in the heap.
/// For heaps whose size exceed the amount of data that can fit in one data block, the first data block in
/// the HN contains a full header record and a trailer record. With the exception of blocks that require an
/// HNBITMAPHDR structure, subsequent data blocks only have an abridged header and a trailer. This is
/// explained in more detail in the following sections. Because the heap is a structure that is defined at a
/// higher layer than the NDB, the heap structures are written to the external data sections of data blocks
/// and do not use any information from the data block's NDB structure.
///
/// Every PC and TC is a heap's contents. `Heap(_:dataBid:)` reads one from a node's data.
public struct Heap: Sendable {
    let ndb: NDB
    /// The file's layout.
    public var type: PstFileType {
        return ndb.type
    }
    /// The heap's blocks: one for each block of the node's data, each with the offsets of its allocations.
    public var blocks: [HNDataBlock]
    /// The data block each of `blocks` was read from.
    let sources: [Block?]

    /// What the heap holds: a PC (`bTypePC`), a TC (`bTypeTC`), or another of the structures of [MS-PST] 2.3.1.2.
    public var clientSignature: ClientSignature? {
        return blocks.first?.bClientSig
    }

    /// The allocation holding the heap's root structure: a PC's or TC's BTHHEADER or TCINFO.
    public var userRoot: HID? {
        return blocks.first?.hidUserRoot
    }

    /// Every allocation in the heap, block by block, in the order of their offsets.
    public var allocations: [HID] {
        return blocks.enumerated().flatMap { blockIndex, block in
            block.rgbidAlloc.indices.dropFirst().map { HID(hidBlockIndex: UInt16(blockIndex), hidIndex: UInt16($0), type: type) }
        }
    }

    /// Reads the heap held in the data tree whose root is `dataBid`: a node's data.
    public init(_ nodeDatabase: NodeDatabase, dataBid: BID) throws {
        try self.init(ndb: nodeDatabase, dataBid: dataBid)
    }

    /// The bytes of an allocation.
    public func data(_ hid: HID) throws -> Data {
        let (block, start, end) = try allocation(hid: hid)
        return Data(block.buffer[start..<end])
    }

    /// Where an allocation is: which of the heap's blocks, and which bytes of its data.
    public func range(of hid: HID) throws -> (block: Int, bytes: Range<Int>) {
        let (_, start, end) = try allocation(hid: hid)
        return (Int(hid.hidBlockIndex), start..<end)
    }
    
    /// One block of a heap ([MS-PST] 2.3.1.6).
    public struct HNDataBlock: Sendable {
        public let index: Int
        public let buffer: [UInt8]
        public let rgbidAlloc: [UInt16]
        /// The block's page map ([MS-PST] 2.3.1.5): its allocation and free counts, and where each allocation
        /// starts.
        public let pageMap: HNPAGEMAP
        /// Where the page map starts: the header's ibHnpm ([MS-PST] 2.3.1.2 to 2.3.1.4). The heap's allocations come
        /// before it, tightly packed ([MS-PST] 2.6.2.1.3).
        public let ibHnpm: UInt16

        // In first block only
        public let bClientSig: ClientSignature?
        public let hidUserRoot: HID?
        
        init(index: Int, buffer: [UInt8], pageMap: HNPAGEMAP, ibHnpm: UInt16, bClientSig: ClientSignature, hidUserRoot: HID) {
            self.index = index
            self.buffer = buffer
            self.rgbidAlloc = pageMap.rgibAlloc
            self.pageMap = pageMap
            self.ibHnpm = ibHnpm
            self.bClientSig = bClientSig
            self.hidUserRoot = hidUserRoot
        }
        
        /// A block with a page map made from its allocations, with no freed items, just after them.
        init(index: Int, buffer: [UInt8], rgbidAlloc: [UInt16], bClientSig: ClientSignature, hidUserRoot: HID) {
            let pageMap = HNPAGEMAP(cAlloc: UInt16(max(rgbidAlloc.count - 1, 0)), cFree: 0, rgibAlloc: rgbidAlloc)
            self.init(index: index, buffer: buffer, pageMap: pageMap, ibHnpm: rgbidAlloc.last ?? 0, bClientSig: bClientSig, hidUserRoot: hidUserRoot)
        }

        /// A block with a page map made from its allocations, with no freed items, just after them.
        init(index: Int, buffer: [UInt8], rgbidAlloc: [UInt16]) {
            self.init(index: index, buffer: buffer, pageMap: HNPAGEMAP(cAlloc: UInt16(max(rgbidAlloc.count - 1, 0)), cFree: 0, rgibAlloc: rgbidAlloc), ibHnpm: rgbidAlloc.last ?? 0)
        }

        init(index: Int, buffer: [UInt8], pageMap: HNPAGEMAP, ibHnpm: UInt16) {
            self.index = index
            self.buffer = buffer
            self.rgbidAlloc = pageMap.rgibAlloc
            self.pageMap = pageMap
            self.ibHnpm = ibHnpm
            self.bClientSig = nil
            self.hidUserRoot = nil
        }
    }
    
    init(ndb: NDB, dataBid: BID) throws {
        var blocks: [HNDataBlock] = []
        let read = try ndb.readBlocksWithSources(dataBid: dataBid)

        for entry in read.map(\.bytes).enumerated() {
            var bufferDataStream = DataStream(entry.element)
            // First block contains a HNHDR
            if entry.offset == 0 {
                let header = try HNHDR(dataStream: &bufferDataStream, type: ndb.type)
                try bufferDataStream.seek(to: Int(header.ibHnpm))
                let pageMap = try HNPAGEMAP(dataStream: &bufferDataStream)

                let block = HNDataBlock(index: entry.offset, buffer: entry.element, pageMap: pageMap, ibHnpm: header.ibHnpm, bClientSig: header.bClientSig, hidUserRoot: header.hidUserRoot)
                blocks.append(block)
            }
            // Blocks 8, 136, then every 128th contains a HNBITMAPHDR
            else if (entry.offset == 8 || (entry.offset >= 136 && (entry.offset - 8) % 128 == 0)) {
                let header = try HNBITMAPHDR(dataStream: &bufferDataStream)
                try bufferDataStream.seek(to: Int(header.ibHnpm))
                let pageMap = try HNPAGEMAP(dataStream: &bufferDataStream)

                let block = HNDataBlock(index: entry.offset, buffer: entry.element, pageMap: pageMap, ibHnpm: header.ibHnpm)
                blocks.append(block)
            }
            // All other blocks contain a HNPAGEHDR
            else {
                let header = try HNPAGEHDR(dataStream: &bufferDataStream)
                try bufferDataStream.seek(to: Int(header.ibHnpm))
                let pageMap = try HNPAGEMAP(dataStream: &bufferDataStream)

                let block = HNDataBlock(index: entry.offset, buffer: entry.element, pageMap: pageMap, ibHnpm: header.ibHnpm)
                blocks.append(block)
            }
        }
        
        self.ndb = ndb
        self.blocks = blocks
        self.sources = read.map(\.block)
    }

    /// [MS-PST] 2.3.1.1: hidIndex is 1-based (it MUST NOT be zero) and hidBlockIndex picks the
    /// heap block. Allocation n runs from rgibAlloc[n - 1] to rgibAlloc[n].
    private func allocation(hid: HID) throws -> (block: HNDataBlock, start: Int, end: Int) {
        let blockIndex = Int(hid.hidBlockIndex)
        let index = Int(hid.hidIndex)
        guard blockIndex < blocks.count, index >= 1, index < blocks[blockIndex].rgbidAlloc.count else {
            throw PstReadError.invalidHid(hidBlockIndex: hid.hidBlockIndex, hidIndex: hid.hidIndex)
        }

        let block = blocks[blockIndex]
        let start = Int(block.rgbidAlloc[index - 1])
        let end = Int(block.rgbidAlloc[index])
        // An allocation can't run into the page map after it ([MS-PST] 2.6.2.1.3). Outlook 97's MSPST32 gives
        // MAPI_E_CORRUPT_STORE for a value that does.
        guard start <= end, end <= block.buffer.count, end <= Int(block.ibHnpm) else {
            throw PstReadError.invalidHid(hidBlockIndex: hid.hidBlockIndex, hidIndex: hid.hidIndex)
        }

        return (block, start, end)
    }

    func getDataStream(hid: HID) throws -> DataStream {
        let (block, start, _) = try allocation(hid: hid)
        var dataStream = DataStream(block.buffer)
        try dataStream.seek(to: start)
        return dataStream
    }
    
    /// The size of the allocation the HID refers to; zero for the empty HID.
    func getSize(hid: HID) throws -> UInt16 {
        if hid.isEmpty {
            return 0
        }

        let (_, start, end) = try allocation(hid: hid)
        return UInt16(end - start)
    }
    
    func getBytes<T>(subNodeTree: BTree<Node>?, hnid: HNID, readFunc: (_ dataStream: inout DataStream, _ count: Int) throws -> T) throws -> T? {
        if hnid.isEmpty {
            return nil
        }

        // [MS-PST] 2.3.3.2: an HNID whose NID type is NID_TYPE_HID is a HID; otherwise it is the
        // NID of a subnode.
        if hnid.wValue1 & 0x1F == NIDType.hid.rawValue {
            let hid = try hnid.hid
            if hid.isEmpty {
                return nil
            }
            
            var dataStream = try getDataStream(hid: hid)
            let size = try getSize(hid: hid)
            return try readFunc(&dataStream, Int(size))
        }

        guard let subNodeTree = subNodeTree else {
            try ndb.missingSubnode(hnid.nid)
            return nil
        }

        // A stream over 16 KiB or more of Data shares it, so a large value isn't copied again.
        guard let data = try ndb.readSubNodeData(subNodeTree: subNodeTree, nid: hnid.nid) else {
            return nil
        }
        var dataStream = DataStream(data)
        return try readFunc(&dataStream, data.count)
    }
}
