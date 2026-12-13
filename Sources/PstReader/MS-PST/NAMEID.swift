//
//  NAMEID.swift
//
//
//  Created by Hugh Bellamy on 25/09/2020.
//

import DataStream
import MAPI

/// [MS-PST] 2.4.7.1 NAMEID
/// Each NAMEID record corresponds to a named property. The contents of the NAMEID record can be
/// interpreted in two ways, depending on the value of the N bit.
public struct NAMEID: Hashable, CustomDebugStringConvertible, Sendable {
    public internal(set) var dwPropertyID: UInt32
    public internal(set) var wGuid: UInt16
    public internal(set) var propertyKind: NamedProperty.Kind
    public internal(set) var wPropIdx: UInt16
    
    /// A record with these fields.
    public init(dwPropertyID: UInt32, wGuid: UInt16, propertyKind: NamedProperty.Kind, wPropIdx: UInt16) {
        self.dwPropertyID = dwPropertyID
        self.wGuid = wGuid
        self.propertyKind = propertyKind
        self.wPropIdx = wPropIdx
    }

    init(dataStream: inout DataStream) throws {
        /// dwPropertyID (4 bytes): If the N field is 1, this value is the byte offset into the String stream in which the string name of the
        /// property is stored. If the N field is 0, this value contains the value of numerical name.
        self.dwPropertyID = try dataStream.read(endianess: .littleEndian)
        
        /// N is the low bit. It is set for a string name and clear for a numeric name.
        /// wGuid occupies the upper 15 bits. Values from 3 onward index the GUID Stream at wGuid - 3.
        let guidAndKind: UInt16 = try dataStream.read(endianess: .littleEndian)
        self.wGuid = guidAndKind >> 1
        self.propertyKind = (guidAndKind & 1) == 1 ? .stringNamed : .numericalNamed

        /// wPropIdx (2 bytes): Property index. This is the ordinal number of the named property, which is
        /// used to calculate the NPID of this named property. The NPID of this named property is calculated by
        /// adding 0x8000 to wPropIdx.
        self.wPropIdx = try dataStream.read(endianess: .littleEndian)
    }

    public var debugDescription: String {
        return "NAMEID(dwPropertyID: \(dwPropertyID.hexString), N: \(propertyKind == .stringNamed ? 1 : 0), wGuid: \(wGuid), wPropIdx: \(wPropIdx))"
    }
}
