//
//  LTP.TableContext.swift
//  
//
//  Created by Hugh Bellamy on 09/10/2020.
//

import DataStream
import Foundation
import MAPI
import WindowsDataTypes

/// [MS-PST] 2.3.4 Table Context (TC)
/// A Table Context represents a table with rows of columns. From an implementation perspective, a TC is
/// a complex, composite structure that is built on top of an HN. The presence of a TC is indicated at both
/// the NDB and LTP Layers. At the NDB Layer, a TC is indicated through one of the special NID_TYPEs,
/// and at the LTP Layer, a value of bTypeTC for bClientSig in the HNHDR structure is reserved for
/// TCs. The underlying TC data is separated into 3 entries: a header with Column descriptors, a
/// RowIndex (a nested BTH), and the actual table data (known as the Row Matrix).
/// The Row Matrix contains the actual row data for the TC. New rows are appended to the end of the Row
/// Matrix, which means that the rows are not sorted in any meaningful manner. To provide a way to
/// efficiently search the Row Matrix for a particular data row, each TC also contains an embedded BTH,
/// known as the RowIndex, to provide a 32-bit "primary index" for the Row Matrix. Each 32-bit value is a
/// key that uniquely identifies a row within the Row Matrix.
/// In practice, the Row Matrix is stored in a subnode because of its typical size, but in rare cases, a TC
/// can fit into a single data block if it is small enough. To facilitate navigation between rows, each row of
/// data is of the same size, and the size is stored in the TCINFO header structure (section 2.3.4.1). To
/// further help with data packing and alignment, the data values are grouped according to its
/// corresponding data size. DWORD and ULONGLONG values are grouped first, followed by WORD-sized
/// data, and then byte-sized data. The TCINFO structure contains an array of offsets that points to the
/// starting offset of each group of data.
/// The TC also includes a construct known as a Cell Existence Bitmap (CEB), which is used to denote
/// whether a particular column in a particular row actually "exists". A CEB is present at the end of each
/// row of data in the Row Matrix that indicates which columns in that row exists and which columns don't
/// exist.
/// HNHDR.hidUserRoot points to the TCINFO header and its column descriptors. TCINFO.hidRowIndex
/// locates the RowIndex on the heap, and TCINFO.hnidRows locates the Row Matrix on the heap or in a subnode.
///
/// `TableContext(_:nid:in:)` reads a node's or subnode's TC.
public struct TableContext: LTPContext, Sendable {
    let ndb: NDB
    /// The table's TCINFO: its columns, and where its row index and row matrix are.
    public let tcInfo: TCINFO
    let heapOnNode: HN
    /// The row index's BTH, or nil for a table read in row matrix order (`inMatrixOrder`).
    let bTreeOnHeap: BTreeOnHeap<TCROWID>?
    let subNodeTree: BTree<Node>?

    /// The table's columns ([MS-PST] 2.3.4.2).
    public var columns: [TCOLDESC] {
        return tcInfo.rgTCOLDESC
    }
    /// The heap the TC is stored in.
    public var heap: Heap {
        return heapOnNode
    }
    /// The row index ([MS-PST] 2.3.4.3): each row's ID and its position in the row matrix, in ascending order of ID.
    public var rowIndex: [TCROWID] {
        return bTreeOnHeap?.bthList ?? []
    }
    /// The node's subnode BTree, which holds a large row matrix and values too large for the heap.
    public var subnodes: SubnodeTree? {
        return subNodeTree.map(SubnodeTree.init)
    }

    /// Reads the TC of a node, or of one of the subnodes in `subnodes`.
    public init(_ nodeDatabase: NodeDatabase, nid: NID, in subnodes: SubnodeTree? = nil) throws {
        if let subnodes = subnodes {
            try self.init(ndb: nodeDatabase, nid: nid, subNodeTree: subnodes.tree)
        } else {
            try self.init(ndb: nodeDatabase, nid: nid)
        }
    }
    /// The heaps that columns of an 0xAC table keep their variable-size values in, by subnode NID.
    let valueHeaps: [UInt32: HN]
    
    init(ndb: NDB, subNodeTree: BTree<Node>?, dataBid: BID) throws {
        try self.init(ndb: ndb, subNodeTree: subNodeTree, heapOnNode: try HN(ndb: ndb, dataBid: dataBid), dataBid: dataBid)
    }

    init(ndb: NDB, subNodeTree: BTree<Node>?, heapOnNode: HN, dataBid: BID, readsRowIndex: Bool = true) throws {
        self.subNodeTree = subNodeTree
        self.ndb = ndb

        self.heapOnNode = heapOnNode
        guard let firstBlock = heapOnNode.blocks.first else {
            throw PstReadError.corruptedHeapNode(dataBid: dataBid.rawValue)
        }
        
        var dataStream = try heapOnNode.getDataStream(hid: firstBlock.hidUserRoot!)
        switch firstBlock.bClientSig! {
        case .tc:
            self.tcInfo = try TCINFO(dataStream: &dataStream, type: ndb.type)
            self.valueHeaps = [:]
        case .ac:
            func subNode(_ nid: NID) throws -> Node {
                guard let node = subNodeTree?.lookup(key: UInt64(nid.rawValue)) else {
                    throw PstReadError.noSuchNode(nid: nid.rawValue)
                }

                return node
            }

            let tcInfo = try TCINFO(acDataStream: &dataStream, type: ndb.type) { nid in
                return Array(try ndb.readData(dataBid: try subNode(nid).dataBid))
            }
            var valueHeaps: [UInt32: HN] = [:]
            // In order, so a damaged file always reports the same error.
            for nid in Set(tcInfo.rgTCOLDESC.compactMap { $0.valuesNid?.rawValue }).sorted() {
                valueHeaps[nid] = try HN(ndb: ndb, dataBid: try subNode(NID(rawValue: nid)).dataBid)
            }

            self.tcInfo = tcInfo
            self.valueHeaps = valueHeaps
        default:
            throw PstReadError.invalidContext(expected: ClientSignature.tc.rawValue, actual: firstBlock.bClientSig!.rawValue)
        }
        
        /// [MS-PST] 2.3.4.3 The RowIndex
        /// The hidRowIndex member in TCINFO points to an embedded BTH that contains an array of
        /// (dwRowID, dwRowIndex) value pairs, which provides a 32-bit primary index for searching the Row
        /// Matrix. Simply put, the RowIndex maps dwRowID, a unique identifier, to the index of a particular
        /// row in the Row Matrix.
        /// The RowIndex itself is a generic mechanism to provide a 32-bit primary key and therefore it is up to
        /// the implementation to decide what value to use for the primary key. However, an NID value is used as
        /// the primary key because of its uniqueness within a PST.
        /// The following is the layout of the BTH data record used in the RowIndex.
        // 0xAC tables, which later Outlooks write, have 4-byte dwRowIndex values even in ANSI files
        // (aspose_Outlook.pst). Reading the first 2 bytes of each still gives the row's index.
        let rowIndexSizes = firstBlock.bClientSig! == .ac ? (cbKey: UInt8(4), cbEnt: UInt8(4)) : TCROWID.sizes(type: ndb.type)
        if readsRowIndex {
            self.bTreeOnHeap = try BTreeOnHeap<TCROWID>(heapOnNode: heapOnNode, hid: tcInfo.hidRowIndex, type: ndb.type, sizes: rowIndexSizes)
        } else {
            // Outlook 2003's MSPST32 checks the row index's bType, cbKey and cbEnt then, but not its bIdxLevels or
            // hidRoot, and reads no header when hidRowIndex is 0.
            if !tcInfo.hidRowIndex.isEmpty {
                var header = try heapOnNode.getDataStream(hid: tcInfo.hidRowIndex)
                let bType: UInt8 = try header.read()
                let cbKey: UInt8 = try header.read()
                let cbEnt: UInt8 = try header.read()
                if bType != ClientSignature.bth.rawValue {
                    try ndb.recover(.invalidBtype(btype: bType), by: .ignored)
                }
                if cbKey != rowIndexSizes.cbKey {
                    try ndb.recover(.invalidCbKey(cbKey: cbKey), by: .usedRequiredSize)
                }
                if cbEnt != rowIndexSizes.cbEnt {
                    try ndb.recover(.invalidCbEnt(cbEnt: cbEnt), by: .usedRequiredSize)
                }
            }
            self.bTreeOnHeap = nil
        }

        // MSPST32 refuses to open a table with no columns, or whose row matrix can't be found, even when the
        // table has no rows.
        guard tcInfo.cCols > 0 else {
            throw PstReadError.invalidColumnCount(cCols: Int(tcInfo.cCols))
        }
        if tcInfo.hnidRows.hidType == .hid {
            _ = try heapOnNode.getSize(hid: try tcInfo.hnidRows.hid)
        } else if tcInfo.hnidRows.nid.rawValue != 0 && subNodeTree?.lookup(key: UInt64(tcInfo.hnidRows.nid.rawValue)) == nil {
            throw PstReadError.noSuchNode(nid: tcInfo.hnidRows.nid.rawValue)
        }
    }

    /// The receive folder table (NID 0x62B, [MS-PST] 2.4.1) as MSPST32 reads it when it logs on, whose rows are
    /// each row in the row matrix, in order. Outlook 97's, 2002's and 2003's MSPST32 open a file whose receive
    /// folder table's row index has a damaged hidRoot or damaged records, so they don't use the row index then.
    static func inMatrixOrder(_ ndb: NDB, nid: NID) throws -> TableContext {
        guard let node = try ndb.lookupNode(nid: nid) else {
            throw PstReadError.noSuchNode(nid: nid.rawValue)
        }
        let heap = try HN(ndb: ndb, dataBid: node.dataBid)
        let unread = try TableContext(ndb: ndb, subNodeTree: nil, heapOnNode: heap, dataBid: node.dataBid, readsRowIndex: false)
        // The subnode BTree is read only when the row matrix is in a subnode.
        guard unread.tcInfo.hnidRows.hidType != .hid, unread.tcInfo.hnidRows.nid.rawValue != 0 else {
            return unread
        }
        let subNodeTree = try ndb.readSubNodeBTree(bid: node.subDataBid)
        return try TableContext(ndb: ndb, subNodeTree: subNodeTree, heapOnNode: heap, dataBid: node.dataBid, readsRowIndex: false)
    }

    /// Reads the table's rows.
    func getRows() throws -> [TableRow] {
        let rows = try self.rows()
        return rows.indices.map { rows[$0] }
    }

    /// The rows of a table whose rows are objects (folders, messages or attachments), each with the object's
    /// NID: [MS-PST] 2.4.4.4, 2.4.4.5 and 2.4.6.2 say a row's PidTagLtpRowId cell holds it. Outlook's MSPST32
    /// takes the object from that cell, not from the row index's dwRowID, and a row without the cell has no
    /// object it can open, so it's left out here. In recovery the row index's key, dwRowID, names its object.
    func objectRows() throws -> Rows {
        let rows = try self.rows()
        guard ndb.recovers else {
            return rows.objects()
        }
        for entry in rows.entries where !entry.hasRowID {
            try ndb.recover(.missingRowID(dwRowID: entry.nid.rawValue), by: .usedRowIndexKey)
        }
        return rows
    }

    /// The table's rows, each one's values decoded when they're read. Every row is checked here, so reading
    /// a value can only fail on the value itself.
    public func rows() throws -> Rows {
        // The data rows may be held in line, or in a sub node
        if tcInfo.hnidRows.hidType == .hid {
            // Data is in line
            let data = try heapOnNode.getBytes(subNodeTree: subNodeTree, hnid: tcInfo.hnidRows) { (dataStream, count) in
                return try dataStream.readBytes(count: count)
            }
            guard let dataForBlock = data else {
                return Rows(table: self, blocks: [], entries: [])
            }
            let rowSize = Int(tcInfo.rgib.bm)
            if rowSize > 0, dataForBlock.count % rowSize != 0 {
                try ndb.recover(.invalidRowMatrixRemainder(size: dataForBlock.count, rowSize: rowSize), by: .readWhatFits)
            }
            
            let source = try heapOnNode.span(of: try tcInfo.hnidRows.hid)
            return try readTableData(dataBlocks: [RowDataBlock(buffer: dataForBlock, source: source)])
        } else if tcInfo.hnidRows.nid.rawValue != 0 {
            guard let subNode = subNodeTree?.lookup(key: UInt64(tcInfo.hnidRows.nid.rawValue)) else {
                throw PstReadError.noSuchNode(nid: tcInfo.hnidRows.nid.rawValue)
            }
            
            // The row matrix is the subnode's data at bidData; any bidSub it has holds nothing
            // the matrix needs.
            
            let dataBlocks = try ndb.readBlocksWithSources(dataBid: subNode.dataBid).map { block, bytes in
                RowDataBlock(buffer: bytes, source: block.map { ByteSpan(block: $0, range: 0 ..< bytes.count) })
            }
            return try readTableData(dataBlocks: dataBlocks)
        } else {
            return Rows(table: self, blocks: [], entries: [])
        }
    }
    
    func readValue(column: TCOLDESC, blockDataStream: inout DataStream, rowOffset: Int, codePage: UInt32?) throws -> Any? {
        try blockDataStream.seek(to: rowOffset + Int(column.ibData))
        func readData<T>(hnid: HNID, readFunc: (inout DataStream, Int) throws -> T) throws -> T? {
            let heap = column.valuesNid.flatMap { valueHeaps[$0.rawValue] } ?? heapOnNode
            return try heap.getBytes(subNodeTree: subNodeTree, hnid: hnid, readFunc: readFunc)
        }
        
        /// [MS-PST] 2.3.4.4.2 Variable-sized Data
        /// With respect to the TC, variable-sized data is defined as any data type that allows a variable size
        /// (such as strings), or any fixed-size data type that exceeds 8 bytes (for example, a GUID). In the case
        /// of variable-sized data, the actual data is stored elsewhere in the heap or in a subnode, and the HNID
        /// that references the data is stored the corresponding rgdwData slot instead. The following is a list of
        /// the property types that are stored using an HNID. A complete list of property types is specified in
        /// [MS-OXCDATA] section 2.11.1.
        ///  PtypString
        ///  PtypString8
        ///  PtypBinary
        ///  PtypObject
        ///  PtypGuid
        ///  All multi-valued types
        /// The following table illustrates the handling of fixed- and variable-sized data in the TC (see section
        /// 2.3.3.2 for determining if an HNID is an HID or an NID).
        /// Variable size? | Fixed data size | NID_TYPE(dwValueHnid) == NID_TYPE_HID? | rgdwData value
        /// ----------------------------------------------------------------------------------------------------
        /// N                               | <= 8 bytes*      |-                                       | Data value
        ///                | > 8 bytes*                    | Y                                                                                       | HID
        /// Y                                | -                                    | Y                                                                                       | HID (<= 3580 bytes)
        ///                |                 | N                                      | NID (subnode, > 3580 bytes)
        /// This contrasts with the PC in that the TC stores 8-byte values inline (in rgdwData), whereas a PC
        /// would use an HNID for any data that exceeds 4-bytes in size.
        func readMultiValuedPropertiesWithFixedSizeBaseType<T>(hnid: HNID, size: Int = MemoryLayout<T>.size, readFunc: (inout DataStream) throws -> T) throws -> [T]? {
            if hnid.rawValue == 0 {
                return []
            }
            
            return try readData(hnid: hnid) { (dataStream, count) in
                let count = count / size
                var elements: [T] = []
                elements.reserveCapacity(count)
                for _ in 0..<count {
                    let element = try readFunc(&dataStream)
                    elements.append(element)
                }
                
                return elements
            }
        }
        
        func readMultiValuedPropertiesWithVariableSizeBaseType<T>(hnid: HNID, readFunc: (inout DataStream, Int) throws -> T) throws -> [T]? {
            if hnid.rawValue == 0 {
                return []
            }
            
            return try readData(hnid: hnid) { (dataStream, count) in
                try LTP.readMultiValued(dataStream: &dataStream, count: count, readFunc: readFunc)
            }
        }

        switch column.tag.type {
        case .unspecified:
            return nil
        case .null:
            return nil
        case .integer16:
            if column.cbData != 2 {
                throw PstReadError.invalidPropertySize(expected: 2, actual: column.cbData)
            }

            // [MS-OXCDATA] 2.11.1: PtypInteger16, PtypInteger32 and PtypInteger64 are signed.
            return try blockDataStream.read(endianess: .littleEndian) as Int16
        case .integer32:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }

            return try blockDataStream.read(endianess: .littleEndian) as Int32
        case .floating32:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }

            return try blockDataStream.readFloat(endianess: .littleEndian)
        case .floating64:
            if column.cbData != 8 {
                throw PstReadError.invalidPropertySize(expected: 8, actual: column.cbData)
            }

            return try blockDataStream.readDouble(endianess: .littleEndian)
        case .currency:
            if column.cbData != 8 {
                throw PstReadError.invalidPropertySize(expected: 8, actual: column.cbData)
            }

            return Double(currency: try blockDataStream.read(endianess: .littleEndian))
        case .floatingTime:
            if column.cbData != 8 {
                throw PstReadError.invalidPropertySize(expected: 8, actual: column.cbData)
            }

            return Date(floatingTime: try blockDataStream.readDouble(endianess: .littleEndian))
        case .errorCode:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }

            return try blockDataStream.read(endianess: .littleEndian) as UInt32
        case .boolean:
            if column.cbData != 1 {
                throw PstReadError.invalidPropertySize(expected: 1, actual: column.cbData)
            }
            
            let rawValue: UInt8 = try blockDataStream.read()
            return rawValue != 0x00
        case .objectOrEmbeddedTable:
            // [MS-PST] 2.3.4.4.2: PtypObject cells are an HNID to the object's {Nid, ulSize}.
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }

            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return nil
            }

            return try readData(hnid: hnid) { (dataStream, count) -> Data? in
                let nid = try NID(dataStream: &dataStream)
                guard let subNodeTree = subNodeTree else {
                    if nid.rawValue != 0 {
                        try ndb.missingSubnode(nid)
                    }
                    return nil
                }

                return try ndb.readSubNodeData(subNodeTree: subNodeTree, nid: nid)
            }
        case .integer64:
            if column.cbData != 8 {
                throw PstReadError.invalidPropertySize(expected: 8, actual: column.cbData)
            }

            return try blockDataStream.read(endianess: .littleEndian) as Int64
        case .string8:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return ""
            }
            
            return try readData(hnid: hnid) { LTP.decodeString8(try $0.readBytes(count: $1), codePage: codePage) }
        case .string:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }

            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return ""
            }

            return try readData(hnid: hnid) { try LTP.decodeString(&$0, count: $1) }
        case .time:
            if column.cbData != 8 {
                throw PstReadError.invalidPropertySize(expected: 8, actual: column.cbData)
            }

            return try FILETIME(dataStream: &blockDataStream).date
        case .guid:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return nil
            }

            return try readData(hnid: hnid) { (dataStream, count) in try GUID(dataStream: &dataStream) }
        case .serverId:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return nil
            }

            return try readData(hnid: hnid) { (dataStream, count) in
                let _: UInt16 = try dataStream.read(endianess: .littleEndian)
                return try ServerId(dataStream: &dataStream)
            }
        case .restriction:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return nil
            }

            return try readData(hnid: hnid) { (dataStream, count) in try Restriction(dataStream: &dataStream, standard: true) }
        case .ruleAction:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return nil
            }

            // [MS-OXCDATA] 2.11.1: a PtypRuleAction value is one RuleAction structure ([MS-OXORULE] 2.2.5),
            // whose NoOfActions field counts the action blocks that follow.
            return try readData(hnid: hnid) { (dataStream, count) in try RuleAction(dataStream: &dataStream, standard: true) }
        case .binary:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            if hnid.rawValue == 0 {
                return Data()
            }
            
            return try readData(hnid: hnid) { try LTP.readBinary(&$0, count: $1) }
        case .multipleInteger16:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid) { try $0.read(endianess: .littleEndian) as Int16 }
        case .multipleInteger32:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid) { try $0.read(endianess: .littleEndian) as Int32 }
        case .multipleFloating32:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid) { try $0.readFloat(endianess: .littleEndian) }
        case .multipleFloating64:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid) { try $0.readDouble(endianess: .littleEndian) }
        case .multipleCurrency:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid, size: MemoryLayout<UInt64>.size) { Double(currency: try $0.read(endianess: .littleEndian)) }
        case .multipleFloatingTime:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid, size: MemoryLayout<Double>.size) { Date(floatingTime: try $0.readDouble(endianess: .littleEndian)) }
        case .multipleInteger64:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid) { try $0.read(endianess: .littleEndian) as Int64 }
        case .multipleString8:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithVariableSizeBaseType(hnid: hnid) { LTP.decodeString8(try $0.readBytes(count: $1), codePage: codePage) }
        case .multipleString:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }

            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithVariableSizeBaseType(hnid: hnid) { try LTP.decodeString(&$0, count: $1) }
        case .multipleTime:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid, size: MemoryLayout<FILETIME>.size) { try FILETIME(dataStream: &$0).date }
        case .multipleGuid:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithFixedSizeBaseType(hnid: hnid) { try GUID(dataStream: &$0) }
        case .multipleBinary:
            if column.cbData != 4 {
                throw PstReadError.invalidPropertySize(expected: 4, actual: column.cbData)
            }
            
            let hnid = try HNID(dataStream: &blockDataStream, type: ndb.type)
            return try readMultiValuedPropertiesWithVariableSizeBaseType(hnid: hnid) { try LTP.readBinary(&$0, count: $1) }
        case .unknown:
            return nil
        }
    }
    
    private func readTableData(dataBlocks: [RowDataBlock]) throws -> Rows {
        let rgCEBSize = Int((Float(tcInfo.cCols) / 8).rounded(.up))
        
        let rowsPerBlock = (ndb.type.blockSize - UInt32(ndb.type.blockTrailerSize)) / UInt32(tcInfo.rgib.bm)
        // A row wider than a block can't be stored.
        if rowsPerBlock == 0 {
            throw PstReadError.invalidRgib(b4: tcInfo.rgib.b4, b2: tcInfo.rgib.b2, b1: tcInfo.rgib.b1, bm: tcInfo.rgib.bm)
        }
        
        // [MS-PST] 2.3.4.4: rows don't span blocks, so each block but the last holds rowsPerBlock rows (and is
        // padded to the block's size), and the last holds the rest. MSPST32 refuses a table whose row matrix
        // doesn't have the blocks its row count needs.
        let rowSize = Int(tcInfo.rgib.bm)
        // Without the row index, each whole row in the matrix is a row.
        let index = bTreeOnHeap?.bthList ?? (0 ..< dataBlocks.reduce(0) { $0 + $1.count / rowSize }).map {
            TCROWID(dwRowID: NID(rawValue: 0), dwRowIndex: UInt32($0))
        }
        let rowCount = index.count
        let blockCapacity = Int(ndb.type.blockSize) - Int(ndb.type.blockTrailerSize)
        let expectedBlocks = max(1, (rowCount + Int(rowsPerBlock) - 1) / Int(rowsPerBlock))
        let lastRows = rowCount - (expectedBlocks - 1) * Int(rowsPerBlock)
        let blocksFit = dataBlocks.count == expectedBlocks && dataBlocks.enumerated().allSatisfy { index, block in
            let needed = index == expectedBlocks - 1 ? lastRows * rowSize : Int(rowsPerBlock) * rowSize
            return block.count >= needed && block.count <= blockCapacity
        }
        guard blocksFit else {
            throw PstReadError.invalidRowMatrixSize(expected: rowCount * rowSize, actual: dataBlocks.reduce(0) { $0 + $1.count })
        }
        // Each block but the last is a whole block, padded after its last row.
        for (index, block) in dataBlocks.enumerated().dropLast() where block.count != blockCapacity {
            try ndb.recover(.rowMatrixBlockNotFull(block: index, size: block.count), by: .ignored)
        }

        // [MS-PST] 2.3.4.4.1: iBit counts from the most significant bit of each CEB byte.
        func exists(_ column: TCOLDESC, in buffer: [UInt8], at cebOffset: Int) -> Bool {
            return buffer[cebOffset + Int(column.iBit) / 8] & (0x01 << (7 - (Int(column.iBit) % 8))) != 0
        }

        let codePageColumn = tcInfo.rgTCOLDESC.first(where: { $0.tag.id == LTP.messageCodepagePropertyId && $0.tag.type == .integer32 })
        let blocks = dataBlocks.map { DataStream($0.buffer) }
        let sources = dataBlocks.map(\.source)
        var entries: [Rows.Entry] = []
        entries.reserveCapacity(index.count)
        for index in index {
            let blockNum = Int(index.dwRowIndex / rowsPerBlock)
            if blockNum >= dataBlocks.count {
                throw PstReadError.invalidBlockNum(blockNum: blockNum)
            }
            
            let dataBlock = dataBlocks[blockNum]
            let rowOffset = dataBlock.offset + Int(index.dwRowIndex % rowsPerBlock) * Int(tcInfo.rgib.bm)
            let readPosition = rowOffset + Int(tcInfo.rgib.b1)
            if readPosition > dataBlock.offset + dataBlock.count {
                throw PstReadError.invalidRowOffset(rowOffset: rowOffset)
            }
            if readPosition + rgCEBSize > dataBlock.buffer.count {
                // Reading the CEB fails as reading past the block does.
                var blockDataStream = blocks[blockNum]
                try blockDataStream.seek(to: readPosition)
                _ = try blockDataStream.readBytes(count: rgCEBSize)
            }
            if entries.isEmpty {
                for column in tcInfo.rgTCOLDESC where Int(column.iBit) / 8 >= rgCEBSize {
                    throw PstReadError.invalidCEBBit(iBit: column.iBit)
                }
            }

            var codePage: UInt32? = nil
            if let column = codePageColumn, exists(column, in: dataBlock.buffer, at: readPosition) {
                var blockDataStream = blocks[blockNum]
                codePage = (try readValue(column: column, blockDataStream: &blockDataStream, rowOffset: rowOffset, codePage: nil) as? Int32).map(UInt32.init(bitPattern:))
            }

            // As with a dictionary built column by column, the last column with an ID that exists in the row
            // gives the ID's value.
            var columns: [TCOLDESC] = []
            columns.reserveCapacity(columnOrder.count)
            for position in columnOrder.indices {
                let column = tcInfo.rgTCOLDESC[columnOrder[position]]
                guard exists(column, in: dataBlock.buffer, at: readPosition) else {
                    continue
                }
                if let last = columns.last, last.tag.id == column.tag.id {
                    columns[columns.count - 1] = column
                } else {
                    columns.append(column)
                }
            }

            // [MS-PST] 2.3.4.1: every row has PidTagLtpRowId, which for an object's row is its NID.
            var rowID: NID? = nil
            if let column = columns.first(where: { $0.tag.id == LTP.ltpRowIdPropertyId && $0.tag.type == .integer32 }) {
                var blockDataStream = blocks[blockNum]
                rowID = (try readValue(column: column, blockDataStream: &blockDataStream, rowOffset: rowOffset, codePage: nil) as? Int32).map { NID(rawValue: UInt32(bitPattern: $0)) }
            }

            entries.append(Rows.Entry(nid: rowID ?? index.dwRowID, hasRowID: rowID != nil, rowIndex: index, block: blockNum, rowOffset: rowOffset, codePage: codePage, columns: columns))
        }
        
        return Rows(table: self, blocks: blocks, sources: sources, entries: entries)
    }

    /// The columns' indexes, in ascending order of property ID and, for the same ID, in their own order.
    private var columnOrder: [Int] {
        return tcInfo.rgTCOLDESC.indices.sorted {
            let left = tcInfo.rgTCOLDESC[$0].tag.id
            let right = tcInfo.rgTCOLDESC[$1].tag.id
            return left != right ? left < right : $0 < $1
        }
    }

    /// A table's rows. A row's values are decoded when they're read.
    public struct Rows: RandomAccessCollection, Sendable {
        struct Entry {
            /// The row's PidTagLtpRowId, or the row index's dwRowID for a row without one.
            let nid: NID
            let hasRowID: Bool
            let rowIndex: TCROWID
            let block: Int
            let rowOffset: Int
            let codePage: UInt32?
            /// The columns the row has, in ascending order of property ID.
            let columns: [TCOLDESC]
        }

        let table: TableContext
        let blocks: [DataStream]
        /// Where each of `blocks` starts in the file.
        let sources: [ByteSpan?]
        let entries: [Entry]

        init(table: TableContext, blocks: [DataStream], sources: [ByteSpan?] = [], entries: [Entry]) {
            self.table = table
            self.blocks = blocks
            self.sources = sources
            self.entries = entries
        }

        /// The rows that have a PidTagLtpRowId.
        func objects() -> Rows {
            return Rows(table: table, blocks: blocks, sources: sources, entries: entries.filter(\.hasRowID))
        }

        public var startIndex: Int { entries.startIndex }
        public var endIndex: Int { entries.endIndex }

        public subscript(position: Int) -> TableRow {
            let entry = entries[position]
            return TableRow(nid: entry.nid, rowIndex: entry.rowIndex, hasLtpRowId: entry.hasRowID, properties: PropertiesReader(source: RowValues(table: table, stream: blocks[entry.block], source: entry.block < sources.count ? sources[entry.block] : nil, entry: entry)))
        }
    }

    /// One row's values.
    final class RowValues: PropertySource {
        let table: TableContext
        let stream: DataStream
        /// Where the row matrix block holding the row is in the file.
        let source: ByteSpan?
        let entry: Rows.Entry
        let ids: [UInt16]

        init(table: TableContext, stream: DataStream, source: ByteSpan?, entry: Rows.Entry) {
            self.table = table
            self.stream = stream
            self.source = source
            self.entry = entry
            self.ids = entry.columns.map(\.tag.id)
        }

        private func column(id: UInt16) -> TCOLDESC? {
            var low = 0
            var high = entry.columns.count - 1
            while low <= high {
                let middle = (low + high) / 2
                let middleId = entry.columns[middle].tag.id
                if middleId == id {
                    return entry.columns[middle]
                } else if middleId < id {
                    low = middle + 1
                } else {
                    high = middle - 1
                }
            }

            return nil
        }

        func contains(id: UInt16) -> Bool {
            return column(id: id) != nil
        }

        func value(id: UInt16) throws -> Any? {
            guard let column = column(id: id) else {
                return nil
            }

            // Each read moves its own copy of the stream, so values can be read on several threads at once.
            var stream = self.stream
            return try table.readValue(column: column, blockDataStream: &stream, rowOffset: entry.rowOffset, codePage: entry.codePage)
        }

        /// [MS-PST] 2.3.4.4.2: a cell holds a value of 8 bytes or fewer itself; any other is in the heap allocation
        /// or subnode the cell's HNID names, and a PtypObject value in the subnode that allocation names.
        func location(id: UInt16) throws -> ValueLocation? {
            guard let column = column(id: id) else {
                return nil
            }
            let cell = source?.narrowed(from: entry.rowOffset + Int(column.ibData), count: Int(column.cbData))
            if column.tag.type.isInCell {
                return ValueLocation(storage: .inCell, holder: cell, spans: cell.map { [$0] } ?? [])
            }

            var stream = self.stream
            try stream.seek(to: entry.rowOffset + Int(column.ibData))
            let hnid = try HNID(dataStream: &stream, type: table.ndb.type)
            let heap = column.valuesNid.flatMap { table.valueHeaps[$0.rawValue] } ?? table.heapOnNode
            if column.tag.type == .objectOrEmbeddedTable, hnid.rawValue != 0, hnid.hidType == .hid {
                var objectStream = try heap.getDataStream(hid: try hnid.hid)
                let nid = try NID(dataStream: &objectStream)
                return try table.ndb.subnodeLocation(nid, in: table.subNodeTree, holder: cell)
            }
            return try heap.location(of: hnid, subnodes: table.subNodeTree, holder: cell)
        }
    }
    
    /// One row of a table.
    public struct TableRow: Sendable {
        /// The object the row is for: its PidTagLtpRowId, which for an object's row is its NID, or for a row without
        /// one, the row index's dwRowID.
        public var nid: NID
        /// The row's entry in the row index: its dwRowID, and its position in the row matrix.
        public var rowIndex: TCROWID
        /// Whether the row has a PidTagLtpRowId cell ([MS-PST] 2.3.4.1).
        public var hasLtpRowId: Bool
        /// The row's cells. Each is decoded when it's read.
        public var properties: PropertiesReader
    }
    
    private struct RowDataBlock {
        public let buffer: [UInt8]
        public let offset: Int
        public let count: Int
        /// Where `buffer` starts in the file.
        public let source: ByteSpan?

        public init(buffer: [UInt8], source: ByteSpan?) {
            self.buffer = buffer
            self.offset = 0
            self.count = buffer.count
            self.source = source
        }
    }
}
