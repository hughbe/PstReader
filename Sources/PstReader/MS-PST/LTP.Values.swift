//
//  LTP.Values.swift
//
//  Value decoding shared by property contexts and table contexts.
//

import DataStream
import Foundation

internal extension LTP {
    /// PidTagMessageCodepage: the code page of a message's PtypString8 values.
    static let messageCodepagePropertyId: UInt16 = 0x3FFD
    /// PidTagLtpRowId ([MS-PST] 2.3.4.1): a table row's ID, which for an object's row is the object's NID.
    static let ltpRowIdPropertyId: UInt16 = 0x67F2
    /// Reads `count` bytes as a binary value. A whole value that a stream shares with large `Data` isn't copied;
    /// anything else is copied into `Data` of its own that starts at index 0.
    static func readBinary(_ dataStream: inout DataStream, count: Int) throws -> Data {
        let data = try dataStream.readData(count: count)
        return data.startIndex == 0 ? data : Data(data)
    }


    /// Decodes a PtypString8 value. [MS-PST] 2.5: in an ANSI PST, string properties are stored in the
    /// ANSI code page. That is the message's PidTagMessageCodepage when it has one; otherwise the
    /// writer's system code page, which the file doesn't record, so Windows-1252 is assumed. Latin-1
    /// is the last resort because it accepts every byte, so text is never dropped.
    ///
    /// MAPI gives a string value as a NUL-terminated string, so the value ends at its first NUL, as MSPST32
    /// gives it. No ANSI code page has a 0 trail byte, so the first 0 is a NUL in each.
    static func decodeString8(_ bytes: [UInt8], codePage: UInt32?) -> String {
        let bytes = bytes.firstIndex(of: 0).map { Array(bytes[..<$0]) } ?? bytes
        if let codePage = codePage, let string = CodePage.decode(bytes, codePage: codePage) {
            return string
        }

        return CodePage.windows1252(bytes) ?? CodePage.latin1(bytes)
    }

    /// Decodes a PtypString value, in UTF-16LE. It ends at its first NUL, as MSPST32 gives it.
    static func decodeString(_ dataStream: inout DataStream, count: Int) throws -> String {
        let bytes = try dataStream.readBytes(count: count)
        var end = bytes.count
        for index in stride(from: 0, to: bytes.count - 1, by: 2) where bytes[index] == 0 && bytes[index + 1] == 0 {
            end = index
            break
        }
        return String(bytes: bytes[..<end], encoding: .utf16LittleEndian) ?? ""
    }

    /// [MS-PST] 2.3.3.4.2: a variable-size multi-valued property is a ulCount, ulCount offsets
    /// (from the start of the value) and the data items. Each item runs to the next offset, and the
    /// last one to the end of the value.
    static func readMultiValued<T>(dataStream: inout DataStream, count: Int, readFunc: (inout DataStream, Int) throws -> T) throws -> [T] {
        let position = dataStream.position
        let ulCount: UInt32 = try dataStream.read(endianess: .littleEndian)
        let headerSize = 4 + 4 * Int(ulCount)
        guard headerSize <= count else {
            throw PstReadError.invalidMultiValuedProperty
        }

        var dataOffsets: [Int] = []
        dataOffsets.reserveCapacity(Int(ulCount))
        for _ in 0..<ulCount {
            dataOffsets.append(Int(try dataStream.read(endianess: .littleEndian) as UInt32))
        }

        var items: [T] = []
        items.reserveCapacity(Int(ulCount))
        for (i, start) in dataOffsets.enumerated() {
            let end = i == dataOffsets.count - 1 ? count : dataOffsets[i + 1]
            guard start >= headerSize, start <= end, end <= count else {
                throw PstReadError.invalidMultiValuedProperty
            }

            try dataStream.seek(to: position + start)
            items.append(try readFunc(&dataStream, end - start))
        }

        return items
    }
}
