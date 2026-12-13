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
        
        /// Reads a BTH whose header must give `sizes`, by default its records' own ([MS-PST] 2.3.2.1).
        public init(heapOnNode: HN, hid: HID, type: PstFileType, sizes: (cbKey: UInt8, cbEnt: UInt8)? = nil) throws {
            var dataStream = try heapOnNode.getDataStream(hid: hid)
            let header = try BTHHEADER(dataStream: &dataStream, type: type)
            // Records are read at their own layout, so a header giving other sizes would misread every one of
            // them. Outlook 97's MSPST32 can't read such a BTH either.
            let sizes = sizes ?? T.sizes(type: type)
            guard header.cbKey == sizes.cbKey else {
                throw PstReadError.invalidCbKey(cbKey: header.cbKey)
            }
            guard header.cbEnt == sizes.cbEnt else {
                throw PstReadError.invalidCbEnt(cbEnt: header.cbEnt)
            }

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
                    let recordSize = Int(header.cbKey) + Int(header.cbEnt)
                    let recCount = allocationSize / recordSize
                    bthList.reserveCapacity(bthList.count + recCount)

                    var dataStream = try heapOnNode.getDataStream(hid: hid)
                    for i in 0..<recCount {
                        try dataStream.seek(to: start + i * recordSize)
                        let bth = try T(dataStream: &dataStream, type: heapOnNode.type)
                        bthList.append(bth)
                    }
                } else {
                    /// [MS-PST] 2.3.2.2 Intermediate BTH (Index) Records
                    /// Index records do not contain actual data, but point to other index records or leaf records. The format
                    /// of the intermediate index record is as follows. The number of index records can be determined based
                    /// on the size of the heap allocation. The key is cbKey bytes, followed by a 4-byte hidNextLevel.
                    let recordSize = Int(header.cbKey) + 4
                    let recCount = allocationSize / recordSize
                    var dataStream = try heapOnNode.getDataStream(hid: hid)
                    for i in 0..<recCount {
                        try dataStream.seek(to: start + i * recordSize)
                        let intermediate = try IntermediateBTH(dataStream: &dataStream, cbKey: header.cbKey, type: heapOnNode.type)
                        try readBTHIndexHelper(hid: intermediate.hidNextLevel, level: level - 1, bthList: &bthList)
                    }
                }
            }

            var bthList: [T] = []
            try readBTHIndexHelper(hid: header.hidRoot, level: header.bIdxLevels, bthList: &bthList)
            self.bthList = bthList
        }
    }
}
