//
//  TCOLDESC.swift
//
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import DataStream
import MAPI

/// [MS-PST] 2.3.4.2 TCOLDESC
/// The TCOLDESC structure describes a single column in the TC, which includes metadata about the size
/// of the data associated with this column, as well as whether a column exists, and how to locate the
/// column data from the Row Matrix.
public struct TCOLDESC: CustomDebugStringConvertible, Sendable {
    public let tag: PropertyTag
    public let ibData: UInt16
    public let cbData: UInt8
    public let iBit: UInt16
    /// The subnode holding the heap this column's variable-size values point into, for a column of an
    /// 0xAC table that has one (libpff's "a5 table"). Otherwise they point into the table's own heap.
    public let valuesNid: NID?

    init(tag: PropertyTag, ibData: UInt16, cbData: UInt8, iBit: UInt16, valuesNid: NID?) {
        self.tag = tag
        self.ibData = ibData
        self.cbData = cbData
        self.iBit = iBit
        self.valuesNid = valuesNid
    }

    init(dataStream: inout DataStream) throws {
        /// tag (4 bytes): This field specifies that 32-bit tag that is associated with the column.
        self.tag = try PropertyTag(dataStream: &dataStream)
        
        /// ibData (2 bytes): Data Offset. This field indicates the offset from the beginning of the row data (in
        /// the Row Matrix) where the data for this column can be retrieved. Because each data row is laid
        /// out the same way in the Row Matrix, the Column data for each row can be found at the same
        /// offset.
        self.ibData = try dataStream.read(endianess: .littleEndian)
        
        /// cbData (1 byte): Data size. This field specifies the size of the data associated with this column (that
        /// is, "width" of the column), in bytes per row. However, in the case of variable-sized data, this value
        /// is set to the size of an HNID instead. This is explained further in section 2.3.4.4.
        self.cbData = try dataStream.read()
        
        /// iBit (1 byte): Cell Existence Bitmap Index. This value is the 0-based index into the CEB bit that
        /// corresponds to this Column. A detailed explanation of the mapping mechanism will be discussed in
        /// section 2.3.4.4.1.
        self.iBit = UInt16(try dataStream.read() as UInt8)
        self.valuesNid = nil
    }
    
    public var debugDescription: String {
        var s = "TCOLDESC\n"
        s += "- tag: \(tag)\n"
        s += "- ibData: \(ibData.hexString)\n"
        s += "- cbData: \(cbData.hexString)\n"
        s += "- iBit: \(iBit)\n"
        return s
    }
}
