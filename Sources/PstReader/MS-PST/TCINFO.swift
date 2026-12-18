//
//  TCINFO.swift
//
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import DataStream
import MAPI

/// [MS-PST] 2.3.4.1 TCINFO
/// TCINFO is the header structure for the TC. The TCINFO is accessed using the hidUserRoot field in the
/// HNHDR structure of the containing HN. The header contains the column definitions and other relevant
/// data.
public struct TCINFO: CustomDebugStringConvertible, Sendable {
    public let bType: ClientSignature
    public let cCols: UInt16
    public let rgib: (b4: UInt16, b2: UInt16, b1: UInt16, bm: UInt16)
    public let hidRowIndex: HID
    public let hnidRows: HNID
    /// The deprecated hidIndex, as stored. MSPST32 ignores it, so it isn't read as a HID.
    public let hidIndex: UInt32
    public let rgTCOLDESC: [TCOLDESC]

    init(dataStream: inout DataStream, type: PstFileType) throws {
        /// bType (1 byte): TC signature; MUST be set to bTypeTC.
        let bTypeRaw: UInt8 = try dataStream.read()
        guard let bType = ClientSignature(rawValue: bTypeRaw), bType == .tc else {
            throw PstReadError.invalidBtype(btype: bTypeRaw)
        }
        
        self.bType = bType
        
        /// cCols (1 byte): Column count. This specifies the number of columns in the TC.
        self.cCols = UInt16(try dataStream.read() as UInt8)
        
        /// rgib (8 bytes): This is an array of 4 16-bit values that specify the offsets of various groups of data in
        /// the actual row data. The application of this array is specified in section 2.3.4.4, which covers the
        /// data layout of the Row Matrix. The following table lists the meaning of each value:
        /// Index | Friendly name | Meaning of rgib[Index] value
        /// ---------------------------------------------------
        /// 0            | TCI_4b                      | Ending offset of 8- and 4-byte data value group.
        /// 1            | TCI_2b                      | Ending offset of 2-byte data value group.
        /// 2            | TCI_1b                      | Ending offset of 1-byte data value group.
        /// 3            | TCI_bm                     | Ending offset of the Cell Existence Block.
        self.rgib = (
            b4: try dataStream.read(endianess: .littleEndian),
            b2: try dataStream.read(endianess: .littleEndian),
            b1: try dataStream.read(endianess: .littleEndian),
            bm: try dataStream.read(endianess: .littleEndian)
        )

        // The groups are laid out in this order, so their ending offsets can't decrease, and TCI_bm is
        // the row size, which can't be zero.
        guard rgib.b4 <= rgib.b2, rgib.b2 <= rgib.b1, rgib.b1 <= rgib.bm, rgib.bm > 0 else {
            throw PstReadError.invalidRgib(b4: rgib.b4, b2: rgib.b2, b1: rgib.b1, bm: rgib.bm)
        }
        
        // hidRowIndex (4 bytes): HID to the Row ID BTH. The Row ID BTH contains (RowID, RowIndex)
        // value pairs that correspond to each row of the TC. The RowID is a value that is associated with the
        // row identified by the RowIndex, whose meaning depends on the higher level structure that
        // implements this TC. The RowIndex is the zero-based index to a particular row in the Row Matrix.
        self.hidRowIndex = try HID(dataStream: &dataStream, type: type)
        
        /// hnidRows (4 bytes): HNID to the Row Matrix (that is, actual table data). This value is set to zero if
        /// the TC contains no rows.
        self.hnidRows = try HNID(dataStream: &dataStream, type: type)
        
        /// hidIndex (4 bytes): Deprecated. Implementations SHOULD ignore this value, and creators of a new
        /// PST MUST set this value to zero.
        self.hidIndex = try dataStream.read(endianess: .littleEndian)
        
        /// rgTCOLDESC (variable): Array of Column Descriptors. This array contains cCol entries of type
        /// TCOLDESC structures that define each TC column. The entries in this array MUST be sorted by
        /// the tag field of TCOLDESC.
        var rgTCOLDESC: [TCOLDESC] = []
        rgTCOLDESC.reserveCapacity(Int(cCols))
        for _ in 0..<cCols {
            let coldesc = try TCOLDESC(dataStream: &dataStream)
            rgTCOLDESC.append(coldesc)
        }
        
        self.rgTCOLDESC = rgTCOLDESC
    }

    /// The header of an 0xAC table, which later versions of Outlook write for tables, such as some search
    /// folders' contents tables, with more columns than a TCINFO can describe. MS-PST reserves 0xAC and
    /// doesn't describe it; this layout is libpff's ("The ac table" in its PFF format notes), checked against
    /// the test files. The header is 40 bytes:
    /// Offset | Size | Field
    /// 0      | 1    | bType, 0xAC
    /// 1      | 1    | unknown, zero
    /// 2      | 8    | rgib, as in TCINFO
    /// 10     | 4    | hidRowIndex, as in TCINFO
    /// 14     | 4    | hnidRows, as in TCINFO
    /// 18     | 4    | unknown, zero (hidIndex in TCINFO)
    /// 22     | 2    | column count
    /// 24     | 4    | NID of the subnode holding the column definitions
    /// 28     | 12   | unknown
    /// Each column definition is 16 bytes: the property tag (4), ibData (2), cbData (2), iBit (2), 2 unknown
    /// bytes, and the NID of a subnode whose heap holds the column's variable-size values, or zero. A value too
    /// large for that heap is in a subnode of that subnode, as Outlook 2007 writes a long PidTagDisplayTo.
    /// - Parameter columnDefinitions: reads the data of a subnode of the table's node.
    init(acDataStream dataStream: inout DataStream, type: PstFileType, columnDefinitions: (NID) throws -> [UInt8]) throws {
        let bTypeRaw: UInt8 = try dataStream.read()
        guard let bType = ClientSignature(rawValue: bTypeRaw), bType == .ac else {
            throw PstReadError.invalidBtype(btype: bTypeRaw)
        }

        self.bType = bType
        _ = try dataStream.read() as UInt8
        self.rgib = (
            b4: try dataStream.read(endianess: .littleEndian),
            b2: try dataStream.read(endianess: .littleEndian),
            b1: try dataStream.read(endianess: .littleEndian),
            bm: try dataStream.read(endianess: .littleEndian)
        )
        guard rgib.b4 <= rgib.b2, rgib.b2 <= rgib.b1, rgib.b1 <= rgib.bm, rgib.bm > 0 else {
            throw PstReadError.invalidRgib(b4: rgib.b4, b2: rgib.b2, b1: rgib.b1, bm: rgib.bm)
        }

        self.hidRowIndex = try HID(dataStream: &dataStream, type: type)
        self.hnidRows = try HNID(dataStream: &dataStream, type: type)
        self.hidIndex = try dataStream.read(endianess: .littleEndian)
        self.cCols = try dataStream.read(endianess: .littleEndian)
        let columnsNid = NID(rawValue: try dataStream.read(endianess: .littleEndian))

        var rgTCOLDESC: [TCOLDESC] = []
        if cCols > 0 {
            let data = try columnDefinitions(columnsNid)
            guard data.count >= Int(cCols) * 16 else {
                throw PstReadError.invalidColumnDefinitions(nid: columnsNid.rawValue, count: data.count)
            }

            var columnStream = DataStream(data)
            rgTCOLDESC.reserveCapacity(Int(cCols))
            for _ in 0..<cCols {
                let tag = try PropertyTag(dataStream: &columnStream)
                let ibData: UInt16 = try columnStream.read(endianess: .littleEndian)
                let cbData: UInt16 = try columnStream.read(endianess: .littleEndian)
                let iBit: UInt16 = try columnStream.read(endianess: .littleEndian)
                _ = try columnStream.read(endianess: .littleEndian) as UInt16
                let valuesNid: UInt32 = try columnStream.read(endianess: .littleEndian)
                // Values are at most 8 bytes wide in a row; wider ones are stored by reference.
                guard cbData <= 8 else {
                    throw PstReadError.invalidPropertySize(expected: 8, actual: UInt8(truncatingIfNeeded: cbData))
                }

                rgTCOLDESC.append(TCOLDESC(tag: tag, ibData: ibData, cbData: UInt8(cbData), iBit: iBit, valuesNid: valuesNid == 0 ? nil : NID(rawValue: valuesNid)))
            }
        }

        self.rgTCOLDESC = rgTCOLDESC
    }
    
    public var debugDescription: String {
        var s = "TCINFO\n"
        s += "- bType: \(bType)\n"
        s += "- rgib: (\(rgib.b4.hexString), \(rgib.b2.hexString), \(rgib.b1.hexString), \(rgib.bm.hexString))\n"
        s += "- hidRowIndex: \(hidRowIndex)\n"
        s += "- hnidRows: \(hnidRows)\n"
        s += "- hidIndex: \(hidIndex)\n"
        for entry in rgTCOLDESC.enumerated() {
            s += "- rgTCOLDESC[\(entry.offset)] \(entry.element)\n"
        }
        return s
    }
}
