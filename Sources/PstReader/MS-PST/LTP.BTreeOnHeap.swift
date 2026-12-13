//
//  LTP.BTreeOnHeap.swift
//  
//
//  Created by Hugh Bellamy on 09/10/2020.
//

import DataStream

internal extension LTP {
    /// [MS-PST] 2.3.2 BTree-on-Heap (BTH)
    /// A BTree-on-Heap implements a classic BTree on a heap node. A BTH consists of several parts: A
    /// header, the BTree records, and optional BTree data. The following diagram shows a high-level
    /// schematic of a BTH.
    /// The preceding diagram shows a BTH with two levels of indices. The top-level index (Key, HID) value
    /// pairs actually point to heap items that contain the Level 1 Indices, which, in turn, point to heap items
    /// that contain the leaf (Key, data) value pairs. Each of the six boxes in the diagram actually represents
    /// six separate items allocated out of the same HN, as indicated by their associated HIDs.
    struct BTreeOnHeap<T> where T: BTH {
        public let bthList: [T]
        /// Where each of `bthList` is: its leaf allocation, and its offset in the allocation.
        let positions: [(hid: HID, offset: Int)]
        /// The size of each record.
        let recordSize: Int
        
        /// Reads a BTH whose header must give `sizes`, by default its records' own ([MS-PST] 2.3.2.1).
        public init(heapOnNode: HN, hid: HID, type: PstFileType, sizes: (cbKey: UInt8, cbEnt: UInt8)? = nil) throws {
            var dataStream = try heapOnNode.getDataStream(hid: hid)
            // bType is checked before the rest of the header is read, so it's the error reported when both are wrong.
            let ndb = heapOnNode.ndb
            var bTypeStream = dataStream
            let bType: UInt8 = try bTypeStream.read()
            if bType != ClientSignature.bth.rawValue {
                try ndb.recover(.invalidBtype(btype: bType), by: .ignored)
            }
            let header = try BTHHEADER(dataStream: &dataStream, type: type)
            // Records are read at their own layout, so a header giving other sizes would misread every one of
            // them. Outlook 97's MSPST32 can't read such a BTH either. Recovery reads them at the sizes MS-PST
            // requires instead.
            let sizes = sizes ?? T.sizes(type: type)
            if header.cbKey != sizes.cbKey {
                try ndb.recover(.invalidCbKey(cbKey: header.cbKey), by: .usedRequiredSize)
            }
            if header.cbEnt != sizes.cbEnt {
                try ndb.recover(.invalidCbEnt(cbEnt: header.cbEnt), by: .usedRequiredSize)
            }

            var positions: [(hid: HID, offset: Int)] = []
            func readBTHIndexHelper(hid: HID, level: UInt8, bthList: inout [T]) throws {
                // An empty BTH has hidRoot set to zero. [MS-PST] 2.3.2.1
                if hid.hidIndex == 0 {
                    return
                }

                let start = try heapOnNode.getDataStream(hid: hid).position
                let allocationSize = Int(try heapOnNode.getSize(hid: hid))

                if level == 0 {
                    /// [MS-PST] 2.3.2.3 Leaf BTH (Data) Records
                    /// Leaf BTH records contain the actual data associated with each key entry. The BTH records are tightly
                    /// packed (that is, byte-aligned), and each record is exactly cbKey + cbEnt bytes in size. The number of
                    /// data records can be determined based on the size of the heap allocation.
                    let recordSize = Int(sizes.cbKey) + Int(sizes.cbEnt)
                    if allocationSize % recordSize != 0 {
                        try ndb.recover(.invalidBthAllocation(size: allocationSize, recordSize: recordSize), by: .readWhatFits)
                    }
                    let recCount = allocationSize / recordSize
                    bthList.reserveCapacity(bthList.count + recCount)

                    var dataStream = try heapOnNode.getDataStream(hid: hid)
                    for i in 0..<recCount {
                        try dataStream.seek(to: start + i * recordSize)
                        let bth = try T(dataStream: &dataStream, type: heapOnNode.type)
                        bthList.append(bth)
                        positions.append((hid, i * recordSize))
                    }
                } else {
                    /// [MS-PST] 2.3.2.2 Intermediate BTH (Index) Records
                    /// Index records do not contain actual data, but point to other index records or leaf records. The format
                    /// of the intermediate index record is as follows. The number of index records can be determined based
                    /// on the size of the heap allocation. The key is cbKey bytes, followed by a 4-byte hidNextLevel.
                    let recordSize = Int(sizes.cbKey) + 4
                    if allocationSize % recordSize != 0 {
                        try ndb.recover(.invalidBthAllocation(size: allocationSize, recordSize: recordSize), by: .readWhatFits)
                    }
                    let recCount = allocationSize / recordSize
                    var dataStream = try heapOnNode.getDataStream(hid: hid)
                    for i in 0..<recCount {
                        try dataStream.seek(to: start + i * recordSize)
                        let intermediate = try IntermediateBTH(dataStream: &dataStream, cbKey: sizes.cbKey, type: heapOnNode.type)
                        if intermediate.hidNextLevel.hidIndex == 0 {
                            try ndb.recover(.emptyIndexRecord, by: .leftOut)
                            continue
                        }
                        do {
                            try readBTHIndexHelper(hid: intermediate.hidNextLevel, level: level - 1, bthList: &bthList)
                        } catch let error as PstReadError where ndb.recovers {
                            // In recovery, a level that can't be read loses only the records under it.
                            try ndb.recover(error, by: .leftOut)
                        }
                    }
                }
            }

            var bthList: [T] = []
            try readBTHIndexHelper(hid: header.hidRoot, level: header.bIdxLevels, bthList: &bthList)
            self.bthList = bthList
            self.positions = positions
            self.recordSize = Int(sizes.cbKey) + Int(sizes.cbEnt)
        }
    }
}
