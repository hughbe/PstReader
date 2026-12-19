//
//  StoredValue.swift
//
//
//  Created by Hugh Bellamy on 19/12/2026.
//

import DataStream
import Foundation
import MAPI

/// A property's value as the file stores it: its type and bytes, before PstReader decodes them.
///
/// Use it to copy a value without changing it, for example to write it to a .msg file. A decoded value can lose
/// detail: a `Date` can't hold every FILETIME exactly, a currency value is decoded to a `Double`, and a PtypString8
/// value is decoded to a `String` without its bytes.
public enum StoredValue: Hashable, Sendable {
    /// The value's bytes.
    ///
    /// - A fixed-length type's value has the type's size in bytes: 1 for PtypBoolean, 2 for PtypInteger16, 4 for
    ///   PtypInteger32, PtypFloating32 and PtypErrorCode, and 8 for PtypFloating64, PtypCurrency, PtypFloatingTime,
    ///   PtypInteger64 and PtypTime. A PtypGuid value is 16 bytes.
    /// - A PtypString value is UTF-16LE and a PtypString8 value is in the object's code page, as stored, usually
    ///   without a terminating NUL.
    /// - A fixed-length multiple-valued type's values are one after another.
    /// - A PtypObject value is the data of the subnode it refers to ([MS-PST] 2.3.3.5).
    case bytes(type: UInt16, Data)

    /// A variable-length multiple-valued property's values (PtypMultipleString, PtypMultipleString8 and
    /// PtypMultipleBinary), each as its bytes, from the packed form [MS-PST] 2.3.3.4.2 describes.
    case values(type: UInt16, [Data])

    /// The property type the file gives the value ([MS-OXCDATA] 2.11.1).
    public var type: UInt16 {
        switch self {
        case let .bytes(type, _), let .values(type, _):
            return type
        }
    }

    /// The value of a property of `type` whose stored bytes are `data`: split into its values for a variable-length
    /// multiple-valued type, and otherwise as it is.
    internal init(type: UInt16, data: Data) throws {
        switch PropertyType(rawValue: type) {
        case .multipleString8?, .multipleString?, .multipleBinary?:
            guard !data.isEmpty else {
                self = .values(type: type, [])
                return
            }

            var stream = DataStream(data)
            self = .values(type: type, try LTP.readMultiValued(dataStream: &stream, count: data.count) { stream, count in
                Data(try stream.readBytes(count: count))
            })
        default:
            self = .bytes(type: type, data)
        }
    }

    /// The bytes of a value that's stored in a PC record or TC cell: `raw`, the record's or cell's value as a
    /// little-endian integer, cut to `size` bytes.
    internal static func inline(type: UInt16, raw: UInt64, size: Int) -> StoredValue {
        var littleEndian = raw.littleEndian
        let data = withUnsafeBytes(of: &littleEndian) { Data($0.prefix(size)) }
        return .bytes(type: type, data)
    }
}

extension PropertyType {
    /// The size of a fixed-length type's value of 8 bytes or fewer, which a TC cell holds itself.
    internal var sizeInCell: Int? {
        switch self {
        case .boolean:
            return 1
        case .integer16:
            return 2
        case .integer32, .floating32, .errorCode:
            return 4
        case .floating64, .currency, .floatingTime, .integer64, .time:
            return 8
        default:
            return nil
        }
    }
}
