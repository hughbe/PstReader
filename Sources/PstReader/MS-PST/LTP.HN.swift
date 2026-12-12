//
//  LTP.HN.swift
//  
//
//  Created by Hugh Bellamy on 09/10/2020.
//

import DataStream
import MAPI

internal extension LTP {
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
    struct HN {
        private var ndb: NDB
        public var type: PstFileType {
            return ndb.type
        }
        public var blocks: [HNDataBlock]
        
        public struct HNDataBlock {
            public let index: Int
            public let buffer: [UInt8]
            public let rgbidAlloc: [UInt16]
            
            // In first block only
            public let bClientSig: ClientSignature?
            public let hidUserRoot: HID?
            
            public init(index: Int, buffer: [UInt8], rgbidAlloc: [UInt16], bClientSig: ClientSignature, hidUserRoot: HID) {
                self.index = index
                self.buffer = buffer
                self.rgbidAlloc = rgbidAlloc
                self.bClientSig = bClientSig
                self.hidUserRoot = hidUserRoot
            }
            
            public init(index: Int, buffer: [UInt8], rgbidAlloc: [UInt16]) {
                self.index = index
                self.buffer = buffer
                self.rgbidAlloc = rgbidAlloc
                self.bClientSig = nil
                self.hidUserRoot = nil
            }
        }
        
        public init(ndb: NDB, dataBid: BID) throws {
            var blocks: [HNDataBlock] = []

            for entry in try ndb.readBlocks(dataBid: dataBid).enumerated() {
                var bufferDataStream = DataStream(entry.element)
                // First block contains a HNHDR
                if entry.offset == 0 {
                    let header = try HNHDR(dataStream: &bufferDataStream, type: ndb.type)
                    try bufferDataStream.seek(to: Int(header.ibHnpm))
                    let pageMap = try HNPAGEMAP(dataStream: &bufferDataStream)

                    let block = HNDataBlock(index: entry.offset, buffer: entry.element, rgbidAlloc: pageMap.rgibAlloc, bClientSig: header.bClientSig, hidUserRoot: header.hidUserRoot)
                    blocks.append(block)
                }
                // Blocks 8, 136, then every 128th contains a HNBITMAPHDR
                else if (entry.offset == 8 || (entry.offset >= 136 && (entry.offset - 8) % 128 == 0)) {
                    let header = try HNBITMAPHDR(dataStream: &bufferDataStream)
                    try bufferDataStream.seek(to: Int(header.ibHnpm))
                    let pageMap = try HNPAGEMAP(dataStream: &bufferDataStream)

                    let block = HNDataBlock(index: entry.offset, buffer: entry.element, rgbidAlloc: pageMap.rgibAlloc)
                    blocks.append(block)
                }
                // All other blocks contain a HNPAGEHDR
                else {
                    let header = try HNPAGEHDR(dataStream: &bufferDataStream)
                    try bufferDataStream.seek(to: Int(header.ibHnpm))
                    let pageMap = try HNPAGEMAP(dataStream: &bufferDataStream)

                    let block = HNDataBlock(index: entry.offset, buffer: entry.element, rgbidAlloc: pageMap.rgibAlloc)
                    blocks.append(block)
                }
            }
            
            self.ndb = ndb
            self.blocks = blocks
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
            guard start <= end, end <= block.buffer.count else {
                throw PstReadError.invalidHid(hidBlockIndex: hid.hidBlockIndex, hidIndex: hid.hidIndex)
            }

            return (block, start, end)
        }

        public func getDataStream(hid: HID) throws -> DataStream {
            let (block, start, _) = try allocation(hid: hid)
            var dataStream = DataStream(block.buffer)
            try dataStream.seek(to: start)
            return dataStream
        }
        
        /// The size of the allocation the HID refers to; zero for the empty HID.
        public func getSize(hid: HID) throws -> UInt16 {
            if hid.hidIndex == 0 {
                return 0
            }

            let (_, start, end) = try allocation(hid: hid)
            return UInt16(end - start)
        }
        
        public func getBytes<T>(subNodeTree: BTree<Node>?, hnid: HNID, readFunc: (_ dataStream: inout DataStream, _ count: Int) throws -> T) throws -> T? {
            // [MS-PST] 2.3.3.2: an HNID whose NID type is NID_TYPE_HID is a HID; otherwise it is the
            // NID of a subnode.
            if hnid.wValue1 & 0x1F == NIDType.hid.rawValue {
                let hid = try hnid.hid
                if hid.hidIndex == 0 {
                    return nil
                }
                
                var dataStream = try getDataStream(hid: hid)
                let size = try getSize(hid: hid)
                return try readFunc(&dataStream, Int(size))
            }

            guard let subNodeTree = subNodeTree else {
                return nil
            }

            // A stream over 16 KiB or more of Data shares it, so a large value isn't copied again.
            let data = try ndb.readSubNodeData(subNodeTree: subNodeTree, nid: hnid.nid)
            var dataStream = DataStream(data)
            return try readFunc(&dataStream, data.count)
        }
    }
}
