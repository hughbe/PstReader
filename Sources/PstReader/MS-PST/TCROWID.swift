//
//  TCROWID.swift
//
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import DataStream
import MAPI

/// [MS-PST] 2.3.4.3 The RowIndex
/// The hidRowIndex member in TCINFO points to an embedded BTH that contains an array of
/// (dwRowID, dwRowIndex) value pairs, which provides a 32-bit primary index for searching the Row
/// Matrix. Simply put, the RowIndex maps dwRowID, a unique identifier, to the index of a particular
/// row in the Row Matrix.
/// The RowIndex itself is a generic mechanism to provide a 32-bit primary key and therefore it is up to
/// the implementation to decide what value to use for the primary key. However, an NID value is used as
/// the primary key because of its uniqueness within a PST.
/// The following is the layout of the BTH data record used in the RowIndex.
/// [MS-PST] 2.3.4.3.1 TCROWID
/// The TCROWID structure is a manifestation of the BTH data record (section 2.3.2.3). The size of the
/// TCROWID structure varies depending on the version of the PST. For the Unicode PST, each record in
/// the BTH are 8 bytes in size, where cbKey is set to 4 and cEnt is set to 4. For an ANSI PST, each
/// record is 6 bytes in size, where cbKey is set to 4 and cEnt is set to 2. The following is the binary
/// layout of the TCROWID structure.
public struct TCROWID: BTH, CustomDebugStringConvertible, Sendable {
    /// [MS-PST] 2.3.4.3: a row index's keys are 4 bytes, and its data 4 bytes in a Unicode PST or 2 in an ANSI one.
    static func sizes(type: PstFileType) -> (cbKey: UInt8, cbEnt: UInt8) {
        return (4, type == .ansi ? 2 : 4)
    }

    public let dwRowID: NID
    public let dwRowIndex: UInt32

    init(dwRowID: NID, dwRowIndex: UInt32) {
        self.dwRowID = dwRowID
        self.dwRowIndex = dwRowIndex
    }

    init(dataStream: inout DataStream, type: PstFileType) throws {
        /// dwRowID (4 bytes): This is the 32-bit primary key value that uniquely identifies a row in the Row Matrix.
        self.dwRowID = try NID(dataStream: &dataStream)
        
        /// dwRowIndex (Unicode: 4 bytes; ANSI: 2 bytes): The 0-based index to the corresponding row in the Row Matrix.
        /// Note that for ANSI PSTs, the maximum number of rows is 2^16.
        if type.isUnicode {
            self.dwRowIndex = try dataStream.read(endianess: .littleEndian)
        } else {
            self.dwRowIndex = UInt32(try dataStream.read(endianess: .littleEndian) as UInt16)
        }
    }
    
    public var debugDescription: String {
        var s = "TCROWID\n"
        s += "- dwRowID: \(dwRowID)\n"
        s += "- dwRowIndex: \(dwRowIndex)\n"
        return s
    }
}
