//
//  LTP.PropertyContext.swift
//  
//
//  Created by Hugh Bellamy on 09/10/2020.
//

import DataStream
import Foundation
import MAPI
import WindowsDataTypes

/// [MS-PST] 2.3.3 Property Context (PC)
/// The Property Context is built directly on top of a BTH. The existence of a PC is indicated at the HN level, where bClientSig is set to bTypePC.
/// Implementation-wise, the PC is simply a BTH with cbKey set to 2 and cbEnt set to 6 (see section 2.3.3.3). The following section explains the layout of a PC
/// BTH record.
/// Each property is stored as an entry in the BTH. Accessing a specific property is just a matter of searching the BTH for a key that matches the property
/// identifier of the desired property, as the following data structure illustrates.
///
/// `PropertyContext.read(_:nid:in:)` reads a node's or subnode's PC.
public struct PropertyContext: LTPContext, Sendable {
    /// The stored properties. Each value is decoded when it's read.
    public let properties: PropertiesReader
    let subNodeTree: BTree<Node>?
    /// The heap the PC is stored in.
    public let heap: Heap
    /// The PC's records ([MS-PST] 2.3.3.3), in ascending order of property ID: each property's ID, type, and its
    /// value or where its value is. In a damaged PC whose records are out of order, those a binary search
    /// wouldn't find are left out, except in recovery.
    public var records: [PCBTH] {
        return values.records
    }
    /// The node's subnode BTree, which holds the values too large for the heap, and a message's recipient and
    /// attachment tables. Nil if the node has none, or if it couldn't be read: `subnodesError` then says why.
    public var subnodes: SubnodeTree? {
        return subNodeTree.map(SubnodeTree.init)
    }
    /// Why the node's subnode BTree couldn't be read, if it couldn't.
    public var subnodesError: Error? {
        return subNodeTreeError
    }

    /// Reads the PC of a node, or of one of the subnodes in `subnodes`. As Outlook's MSPST32 does, a damaged
    /// subnode BTree only loses what its subnodes hold: the properties in the node's own data are still read.
    public static func read(_ nodeDatabase: NodeDatabase, nid: NID, in subnodes: SubnodeTree? = nil) throws -> PropertyContext {
        return try read(ndb: nodeDatabase, nid: nid, parentSubNodeTree: subnodes?.tree)
    }
    /// The stored properties, decoded when they're read.
    let values: Values
    /// Every record's property ID, in the order the BTH stores them, including records `records` leaves out.
    let storedKeys: [UInt16]
    /// Why the node's subnode BTree couldn't be read, if it couldn't. Values stored in subnodes are then
    /// missing, and so are the recipient and attachment tables of a message.
    var subNodeTreeError: Error? = nil

    /// Reads the PC of a node, or of a subnode of `parentSubNodeTree`. As Outlook's MSPST32 does, a damaged
    /// subnode BTree only loses what its subnodes hold: the properties in the node's own data are still read.
    static func read(ndb: NDB, nid: NID, parentSubNodeTree: BTree<Node>? = nil) throws -> PropertyContext {
        let node: Node
        if let parentSubNodeTree = parentSubNodeTree {
            guard let subnode = parentSubNodeTree.lookup(key: UInt64(nid.rawValue)) else {
                throw PstReadError.noSuchNode(nid: nid.rawValue)
            }
            node = subnode
        } else {
            guard let topLevelNode = try ndb.lookupNode(nid: nid) else {
                throw PstReadError.noSuchNode(nid: nid.rawValue)
            }
            node = topLevelNode
        }

        let subNodeTree: BTree<Node>?
        var subNodeTreeError: Error? = nil
        do {
            subNodeTree = try ndb.readSubNodeBTree(bid: node.subDataBid)
        } catch {
            subNodeTree = nil
            subNodeTreeError = error
        }

        var context = try PropertyContext(ndb: ndb, subNodeTree: subNodeTree, dataBid: node.dataBid)
        context.subNodeTreeError = subNodeTreeError
        return context
    }
    
    init(ndb: NDB, subNodeTree: BTree<Node>?, dataBid: BID) throws {
        try self.init(ndb: ndb, subNodeTree: subNodeTree, heapOnNode: try HN(ndb: ndb, dataBid: dataBid), dataBid: dataBid)
    }

    init(ndb: NDB, subNodeTree: BTree<Node>?, heapOnNode: HN, dataBid: BID) throws {
        guard let firstBlock = heapOnNode.blocks.first else {
            throw PstReadError.corruptedHeapNode(dataBid: dataBid.rawValue)
        }
        
        guard firstBlock.bClientSig! == .pc else {
            throw PstReadError.invalidContext(expected: ClientSignature.pc.rawValue, actual: firstBlock.bClientSig!.rawValue)
        }

        /// [MS-PST] 2.3.3.1 Accessing the PC BTHHEADER
        /// The BTHHEADER structure of a PC is accessed through the hidUserRoot of the HNHDR structure of the containing HN.
        let btreeOnHeap = try BTreeOnHeap<PCBTH>(heapOnNode: heapOnNode, hid: firstBlock.hidUserRoot!, type: ndb.type)
        let codePage = btreeOnHeap.bthList.first { $0.wPropId == LTP.messageCodepagePropertyId && $0.wPropType == .integer32 }?.dwValueHnid.rawValue
        // [MS-PST] 2.3.2: a BTH's records are sorted by key, and MSPST32 finds them by binary search, so a record
        // out of order in a damaged one is left out when such a search wouldn't find it, unless recovering.
        let found = try ndb.searchable(Array(zip(btreeOnHeap.bthList, btreeOnHeap.positions)), key: { UInt64($0.0.wPropId) })
        let values = Values(ndb: ndb, heapOnNode: heapOnNode, subNodeTree: subNodeTree, codePage: codePage, records: found.map(\.0), positions: found.map(\.1), recordSize: btreeOnHeap.recordSize)
        self.values = values
        self.storedKeys = btreeOnHeap.bthList.map(\.wPropId)
        self.heap = heapOnNode
        self.subNodeTree = subNodeTree
        self.properties = PropertiesReader(source: values)
    }

    /// A PC's stored properties. Each record is decoded when its value is read.
    final class Values: PropertySource {
        let ndb: NDB
        let heapOnNode: HN
        let subNodeTree: BTree<Node>?
        let codePage: UInt32?
        /// The records a binary search finds, in ascending order of property ID.
        let records: [PCBTH]
        /// Where each of `records` is in the heap.
        let positions: [(hid: HID, offset: Int)]
        let recordSize: Int
        let ids: [UInt16]

        init(ndb: NDB, heapOnNode: HN, subNodeTree: BTree<Node>?, codePage: UInt32?, records: [PCBTH], positions: [(hid: HID, offset: Int)], recordSize: Int) {
            self.ndb = ndb
            self.heapOnNode = heapOnNode
            self.subNodeTree = subNodeTree
            self.codePage = codePage
            self.records = records
            self.positions = positions
            self.recordSize = recordSize
            self.ids = records.map(\.wPropId)
        }

        private func record(id: UInt16) -> PCBTH? {
            return index(id: id).map { records[$0] }
        }

        private func index(id: UInt16) -> Int? {
            var low = 0
            var high = records.count - 1
            while low <= high {
                let middle = (low + high) / 2
                let middleId = records[middle].wPropId
                if middleId == id {
                    return middle
                } else if middleId < id {
                    low = middle + 1
                } else {
                    high = middle - 1
                }
            }

            return nil
        }

        func contains(id: UInt16) -> Bool {
            return record(id: id) != nil
        }

        func storedType(id: UInt16) -> UInt16? {
            return record(id: id)?.rawPropType
        }

        /// [MS-PST] 2.3.3.3: a value of 4 bytes or fewer is in its record's dwValueHnid, and any other is in the heap
        /// allocation or subnode it names. A PtypObject value is the data of the subnode its allocation names
        /// (2.3.3.5).
        func storedValue(id: UInt16) throws -> StoredValue? {
            guard let record = record(id: id) else {
                return nil
            }

            let type = record.rawPropType
            if let size = record.wPropType.sizeInRecord {
                return StoredValue.inline(type: type, raw: UInt64(record.dwValueHnid.rawValue), size: size)
            }
            if record.wPropType == .objectOrEmbeddedTable {
                return .bytes(type: type, try readValue(property: record) as? Data ?? Data())
            }

            let data = try heapOnNode.getBytes(subNodeTree: subNodeTree, hnid: record.dwValueHnid) { stream, count in
                Data(try stream.readBytes(count: count))
            } ?? Data()
            return try StoredValue(type: type, data: data)
        }

        /// [MS-PST] 2.3.3.3: a value of 4 bytes or fewer is in its record's dwValueHnid; any other is in the heap
        /// allocation or subnode dwValueHnid names. A PtypObject value's allocation names the subnode that holds it
        /// (2.3.3.5).
        func location(id: UInt16) throws -> ValueLocation? {
            guard let index = index(id: id) else {
                return nil
            }
            let record = records[index]
            let position = positions[index]
            let holder = try heapOnNode.span(of: position.hid)?.narrowed(from: position.offset, count: recordSize)
            if let size = record.wPropType.sizeInRecord {
                return ValueLocation(storage: .inRecord, holder: holder, spans: holder.map { [$0.narrowed(from: 4, count: size)] } ?? [])
            }
            if record.wPropType == .objectOrEmbeddedTable, !record.dwValueHnid.isEmpty, let nid = try objectNid(id: id) {
                return try ndb.subnodeLocation(nid, in: subNodeTree, holder: holder)
            }
            return try heapOnNode.location(of: record.dwValueHnid, subnodes: subNodeTree, holder: holder)
        }

        func value(id: UInt16) throws -> Any? {
            guard let record = record(id: id) else {
                return nil
            }

            return try readValue(property: record)
        }

        /// [MS-PST] 2.3.3.5: the subnode NID a PtypObject property's value refers to.
        func objectNid(id: UInt16) throws -> NID? {
            guard let property = record(id: id), property.wPropType == .objectOrEmbeddedTable else {
                return nil
            }
            if property.dwValueHnid.isEmpty {
                return nil
            }

            // The value is a HNID to {Nid, ulSize}.
            return try heapOnNode.getBytes(subNodeTree: subNodeTree, hnid: property.dwValueHnid) { (dataStream, _) in
                try NID(dataStream: &dataStream)
            }
        }

        /// Calls `body` with a PtypBinary or PtypObject property's value a piece at a time, in order, never with
        /// an empty piece. Returns false, without calling `body`, when the property isn't stored with one of those
        /// types or its value is nil, as reading it would give.
        func readBinary(id: UInt16, _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
            guard let property = record(id: id) else {
                return false
            }

            if property.wPropType == .objectOrEmbeddedTable {
                // As readValue reads a PtypObject value.
                guard !property.dwValueHnid.isEmpty, let nid = try objectNid(id: id) else {
                    return false
                }
                if nid.rawValue == 0 {
                    return true
                }
                guard let node = subNodeTree?.lookup(key: UInt64(nid.rawValue)) else {
                    try ndb.missingSubnode(nid)
                    return false
                }

                try ndb.readData(dataBid: node.dataBid, body)
                return true
            }

            guard property.wPropType == .binary else {
                return false
            }

            let hnid = property.dwValueHnid
            if hnid.isEmpty {
                return true
            }
            if hnid.hidType == .hid {
                // A zero-length value is stored as a zero HID; the property still exists.
                if try hnid.hid.isEmpty {
                    return true
                }

                guard let data = try heapOnNode.getBytes(subNodeTree: subNodeTree, hnid: hnid, readFunc: { try LTP.readBinary(&$0, count: $1) }) else {
                    return false
                }

                if !data.isEmpty {
                    try data.withUnsafeBytes(body)
                }
                return true
            }

            // As LTP.HN.getBytes and NDB.readSubNodeData read a value in a subnode.
            guard let node = subNodeTree?.lookup(key: UInt64(hnid.nid.rawValue)) else {
                try ndb.missingSubnode(hnid.nid)
                return false
            }

            try ndb.readData(dataBid: node.dataBid, body)
            return true
        }

        private func readValue(property: PCBTH) throws -> Any? {
            let heapOnNode = self.heapOnNode
            let subNodeTree = self.subNodeTree
            let ndb = self.ndb
            let codePage = self.codePage
        func readData<T>(readFunc: (inout DataStream, Int) throws -> T) throws -> T? {
            return try heapOnNode.getBytes(subNodeTree: subNodeTree, hnid: property.dwValueHnid, readFunc: readFunc)
        }
        
        /// [MS-PST] 2.3.3.4 Multi-Valued Properties
        /// Multi-valued (MV) properties are properties that contain an array of values. A Multi-Valued property
        /// can be derived from any basic property type, for example: PtypInteger32, PtypGuid, PtypString,
        /// PtypBinary ([MS-OXCDATA] section 2.11.1). The value of an MV property is stored using an HNID,
        /// and is encoded in a packed binary format. The following explains the data format for Multi-valued
        /// properties:
        /// [MS-PST] 2.3.3.4.1 MV Properties with Fixed-size Base Type
        /// When an MV property contains elements of fixed size, such as PtypInteger32 or PtypGuid, the data
        /// layout is very straightforward. The number of elements present is determined by dividing the size of
        /// the heap or node data size by the size of the data type. Each data element is aligned with respect to
        /// its own data type, which results in a tightly-packed array of elements.
        /// For example, if the HID points to an allocation of 64 bytes, and the Fixed-size type is a
        /// PtypInteger64 (8 bytes), then the number of items in the MV property is 64 / 8 = 8 items. The size
        /// of the heap or node data MUST be an integer multiple of the data type size.
        func readMultiValuedPropertiesWithFixedSizeBaseType<T>(size: Int = MemoryLayout<T>.size, readFunc: (inout DataStream) throws -> T) throws -> [T]? {
            if property.dwValueHnid.isEmpty {
                return []
            }
            
            return try readData { (dataStream, count) in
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

        /// [MS-PST] 2.3.3.4 Multi-Valued Properties
        /// Multi-valued (MV) properties are properties that contain an array of values. A Multi-Valued property
        /// can be derived from any basic property type, for example: PtypInteger32, PtypGuid, PtypString,
        /// PtypBinary ([MS-OXCDATA] section 2.11.1). The value of an MV property is stored using an HNID,
        /// and is encoded in a packed binary format. The following explains the data format for Multi-valued
        /// properties:
        /// [MS-PST] 2.3.3.4.2 MV Properties with Variable-size Base Type
        /// When the MV property contains variable-size elements, such as PtypBinary, PtypString, or PtypString8),
        /// the data layout is more complex. The following is the data format of a multi-valued property with
        /// variable-size base type.
        func readMultiValuedPropertiesWithVariableSizeBaseType<T>(readFunc: (inout DataStream, Int) throws-> T) throws -> [T]? {
            if property.dwValueHnid.isEmpty {
                return []
            }

            return try readData { (dataStream, count) in
                try LTP.readMultiValued(dataStream: &dataStream, count: count, readFunc: readFunc)
            }
        }

        switch property.wPropType {
        case .unspecified:
            return nil
        case .null:
            return nil
        case .integer16:
            // [MS-PST] 2.3.3.3: values of 4 bytes or fewer are stored in dwValueHnid; the
            // unused high bytes are not always zero.
            // [MS-OXCDATA] 2.11.1: PtypInteger16, PtypInteger32 and PtypInteger64 are signed.
            return Int16(truncatingIfNeeded: property.dwValueHnid.rawValue)
        case .integer32:
            return Int32(bitPattern: property.dwValueHnid.rawValue)
        case .floating32:
            return Float(bitPattern: property.dwValueHnid.rawValue)
        case .floating64:
            if property.dwValueHnid.isEmpty {
                return 0.0
            }
            
            return try readData { (dataStream, count) in try dataStream.readDouble() }
        case .currency:
            if property.dwValueHnid.isEmpty {
                return 0.0
            }
            
            return try readData { (dataStream, count) in try Double(currency: dataStream.read(endianess: .littleEndian)) }
        case .floatingTime:
            return try readData { (dataStream, count) in
                guard let date = try Date(floatingTime: dataStream.readDouble()) else {
                    throw MAPIError.corrupted
                }
                
                return date
            }
        case .errorCode:
            return property.dwValueHnid.rawValue
        case .boolean:
            return UInt8(truncatingIfNeeded: property.dwValueHnid.rawValue) != 0x00
        case .objectOrEmbeddedTable:
            /// [MS-PST] 2.3.3.5 PtypObject Properties
            /// When a property of type PtypObject is stored in a PC, the dwValueHnid value described in section 2.3.3.3
            /// points to a heap allocation that contains a structure that defines the size and location of the object data.
            if property.dwValueHnid.isEmpty {
                return nil
            }
            
            return try readData { (dataStream, count) -> Data? in
                /// Nid (4 bytes): The subnode identifier that contains the object data.
                let nid: NID = try NID(dataStream: &dataStream)
                
                /// ulSize (4 bytes): The total size of the object.
                let _: UInt32 = try dataStream.read(endianess: .littleEndian)
                
                guard let subNodeTree = subNodeTree else {
                    if nid.rawValue != 0 {
                        try ndb.missingSubnode(nid)
                    }
                    return nil
                }
                
                return try ndb.readSubNodeData(subNodeTree: subNodeTree, nid: nid)
            }
        case .integer64:
            return try readData { (dataStream, count) in try dataStream.read(endianess: .littleEndian) as Int64 }
        case .string8:
            if property.dwValueHnid.isEmpty {
                return ""
            }
            
            return try readData { LTP.decodeString8(try $0.readBytes(count: $1), codePage: codePage) }
        case .string:
            if property.dwValueHnid.isEmpty {
                return ""
            }

            return try readData { try LTP.decodeString(&$0, count: $1) }
        case .time:
            return try readData { (dataStream, count) in try FILETIME(dataStream: &dataStream).date }
        case .guid:
            // [MS-OXCDATA] 2.11.1: a PtypGuid is 16 bytes. MSPST32 returns a GUID pointer made of the first
            // bytes of a value of another size, which crashes whoever reads it (OutlookBugs.md).
            return try readData { (dataStream, count) in
                guard count == 16 else {
                    throw PstReadError.invalidPropertySize(expected: 16, actual: UInt8(clamping: count))
                }
                return try GUID(dataStream: &dataStream)
            }
        case .serverId:
            return try readData { (dataStream, count) in
                let _: UInt16 = try dataStream.read(endianess: .littleEndian)
                return try ServerId(dataStream: &dataStream)
            }
        case .restriction:
            return try readData { (dataStream, count) in try Restriction(dataStream: &dataStream, standard: true) }
        case .ruleAction:
            // [MS-OXCDATA] 2.11.1: a PtypRuleAction value is one RuleAction structure ([MS-OXORULE] 2.2.5),
            // whose NoOfActions field counts the action blocks that follow.
            return try readData { (dataStream, count) in try RuleAction(dataStream: &dataStream, standard: true) }
        case .binary:
            // A zero-length value is stored as a zero HID; the property still exists.
            if try property.dwValueHnid.isEmpty || property.dwValueHnid.hidType == .hid && property.dwValueHnid.hid.isEmpty {
                return Data()
            }

            return try readData { try LTP.readBinary(&$0, count: $1) }
        case .multipleInteger16:
            return try readMultiValuedPropertiesWithFixedSizeBaseType { try $0.read(endianess: .littleEndian) as Int16 }
        case .multipleInteger32:
            return try readMultiValuedPropertiesWithFixedSizeBaseType { try $0.read(endianess: .littleEndian) as Int32 }
        case .multipleFloating32:
            return try readMultiValuedPropertiesWithFixedSizeBaseType { try $0.readFloat(endianess: .littleEndian) }
        case .multipleFloating64:
            return try readMultiValuedPropertiesWithFixedSizeBaseType { try $0.readDouble(endianess: .littleEndian) }
        case .multipleCurrency:
            return try readMultiValuedPropertiesWithFixedSizeBaseType(size: MemoryLayout<UInt64>.size) { Double(currency: try $0.read(endianess: .littleEndian)) }
        case .multipleFloatingTime:
            return try readMultiValuedPropertiesWithFixedSizeBaseType(size: MemoryLayout<Double>.size) { Date(floatingTime: try $0.readDouble(endianess: .littleEndian)) }
        case .multipleInteger64:
            return try readMultiValuedPropertiesWithFixedSizeBaseType { try $0.read(endianess: .littleEndian) as Int64 }
        case .multipleString8:
            return try readMultiValuedPropertiesWithVariableSizeBaseType { LTP.decodeString8(try $0.readBytes(count: $1), codePage: codePage) }
        case .multipleString:
            return try readMultiValuedPropertiesWithVariableSizeBaseType { try LTP.decodeString(&$0, count: $1) }
        case .multipleTime:
            return try readMultiValuedPropertiesWithFixedSizeBaseType(size: MemoryLayout<FILETIME>.size) { try FILETIME(dataStream: &$0).date }
        case .multipleGuid:
            return try readMultiValuedPropertiesWithFixedSizeBaseType { try GUID(dataStream: &$0) }
        case .multipleBinary:
            return try readMultiValuedPropertiesWithVariableSizeBaseType { try LTP.readBinary(&$0, count: $1) }
        case .unknown:
            return nil
        }
        }
    }
}
