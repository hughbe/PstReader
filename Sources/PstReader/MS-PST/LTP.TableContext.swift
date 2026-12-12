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

internal extension LTP {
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
    struct TableContext: LTPContext {
        public let ndb: NDB
        public let tcInfo: TCINFO
        public let heapOnNode: HN
        public let bTreeOnHeap: BTreeOnHeap<TCROWID>
        public let subNodeTree: BTree<Node>?
        /// The heaps that columns of an 0xAC table keep their variable-size values in, by subnode NID.
        private let valueHeaps: [UInt32: HN]
        
        init(ndb: NDB, subNodeTree: BTree<Node>?, dataBid: BID) throws {
            self.subNodeTree = subNodeTree
            self.ndb = ndb

            self.heapOnNode = try HN(ndb: ndb, dataBid: dataBid)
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
                    return Array(try ndb.readBlocks(dataBid: try subNode(nid).dataBid).joined())
                }
                var valueHeaps: [UInt32: HN] = [:]
                for nid in Set(tcInfo.rgTCOLDESC.compactMap { $0.valuesNid?.rawValue }) {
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
            self.bTreeOnHeap = try BTreeOnHeap<TCROWID>(heapOnNode: heapOnNode, hid: tcInfo.hidRowIndex, type: ndb.type)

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

        /// Reads the table's rows.
        public func getRows() throws -> [TableRow] {
            // The data rows may be held in line, or in a sub node
            if tcInfo.hnidRows.hidType == .hid {
                // Data is in line
                let data = try heapOnNode.getBytes(subNodeTree: subNodeTree, hnid: tcInfo.hnidRows) { (dataStream, count) in
                    return try dataStream.readBytes(count: count)
                }
                guard let dataForBlock = data else {
                    return []
                }
                
                let dataBlock = RowDataBlock(buffer: dataForBlock)
                return try readTableData(dataBlocks: [dataBlock])
            } else if tcInfo.hnidRows.nid.rawValue != 0 {
                guard let subNode = subNodeTree?.lookup(key: UInt64(tcInfo.hnidRows.nid.rawValue)) else {
                    throw PstReadError.noSuchNode(nid: tcInfo.hnidRows.nid.rawValue)
                }
                
                // The row matrix is the subnode's data at bidData; any bidSub it has holds nothing
                // the matrix needs.
                
                let dataBlocks = try ndb.readBlocks(dataBid: subNode.dataBid).map(RowDataBlock.init)
                return try readTableData(dataBlocks: dataBlocks)
            } else {
                return []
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
                        return nil
                    }

                    return Data(try ndb.readSubNodeBlock(subNodeTree: subNodeTree, nid: nid))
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

                return try readData(hnid: hnid) { try $0.readString(count: $1, encoding: .utf16LittleEndian) ?? "" }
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
                
                return try readData(hnid: hnid) { Data(try $0.readBytes(count: $1)) }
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
                return try readMultiValuedPropertiesWithVariableSizeBaseType(hnid: hnid) { try $0.readString(count: $1, encoding: .utf16LittleEndian) ?? "" }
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
                return try readMultiValuedPropertiesWithVariableSizeBaseType(hnid: hnid) { Data(try $0.readBytes(count: $1)) }
            case .unknown:
                return nil
            }
        }
        
        private func readTableData(dataBlocks: [RowDataBlock]) throws -> [TableRow] {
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
            let rowCount = bTreeOnHeap.bthList.count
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

            var rows: [TableRow] = []
            rows.reserveCapacity(bTreeOnHeap.bthList.count)
            for index in bTreeOnHeap.bthList {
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
                
                // Read the column existence data
                var blockDataStream = DataStream(dataBlock.buffer)
                try blockDataStream.seek(to: readPosition)
                
                let rgCEB = try blockDataStream.readBytes(count: rgCEBSize)
                // [MS-PST] 2.3.4.4.1: iBit counts from the most significant bit of each CEB byte.
                func exists(_ column: TCOLDESC) throws -> Bool {
                    guard Int(column.iBit) / 8 < rgCEB.count else {
                        throw PstReadError.invalidCEBBit(iBit: column.iBit)
                    }

                    return rgCEB[Int(column.iBit) / 8] & (0x01 << (7 - (Int(column.iBit) % 8))) != 0
                }

                var codePage: UInt32? = nil
                if let column = tcInfo.rgTCOLDESC.first(where: { $0.tag.id == LTP.messageCodepagePropertyId && $0.tag.type == .integer32 }), try exists(column) {
                    codePage = (try readValue(column: column, blockDataStream: &blockDataStream, rowOffset: rowOffset, codePage: nil) as? Int32).map(UInt32.init(bitPattern:))
                }

                var propertyFactories: [UInt16: () throws -> Any?] = [:]
                propertyFactories.reserveCapacity(tcInfo.rgTCOLDESC.count)

                for column in tcInfo.rgTCOLDESC {
                    if try !exists(column) {
                        continue
                    }
                    
                    let value = { try readValue(column: column, blockDataStream: &blockDataStream, rowOffset: rowOffset, codePage: codePage) }
                    propertyFactories[column.tag.id] = value
                }
                
                rows.append(TableRow(nid: index.dwRowID, properties: PropertiesReader(propertyFactories: propertyFactories)))
            }
            
            return rows
        }
        
        public struct TableRow {
            public var nid: NID
            public var properties: PropertiesReader
        }
        
        private struct RowDataBlock {
            public let buffer: [UInt8]
            public let offset: Int
            public let count: Int
            
            public init(buffer: [UInt8]) {
                self.buffer = buffer
                self.offset = 0
                self.count = buffer.count
            }
        }
    }
}
