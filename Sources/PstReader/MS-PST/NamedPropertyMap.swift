//
//  NamedPropertyMap.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import DataStream
import Foundation
import MAPI
import WindowsDataTypes

/// [MS-PST] 2.4.7 Named Property Lookup Map
/// The file's one Name-to-ID-Map: a PC at NID_NAME_TO_ID_MAP (0x61) whose properties aren't real properties but
/// the map's streams and hash buckets. It maps each named property's ID, 0x8000 and up, to its name: a GUID and
/// either a number or a string.
///
/// The Entry Stream decides both directions, as it does an ID's name in Outlook 97's MSPST32:
/// - An ID's name is the entry at its position in the Entry Stream: ID 0x8000 is the first entry. Each entry's
///   `wPropIdx` is meant to be its position ([MS-PST] 2.4.7.1), and `FileCheck` reports one that isn't.
/// - A name's ID is looked up in the hash table ([MS-PST] 2.4.7.5), and a record found there is used only if the
///   entry its `wPropIdx` names has that name. Otherwise the Entry Stream is searched. MSPST32 uses the hash
///   table alone, so it doesn't find a name whose record isn't in its bucket, and gives a record's `wPropIdx` even
///   when that's another entry. `FileCheck` reports both.
///
/// An entry whose name can't be read keeps its `NAMEID` and an error, and only that entry's name is lost, as only
/// that entry's lookups fail in MSPST32.
public struct NamedPropertyMap: Sendable {
    /// [MS-PST] 2.4.7.3: one record of the Entry Stream.
    public struct Entry: Sendable {
        /// The record as stored.
        public let nameid: NAMEID
        /// The property's ID: 0x8000 plus the entry's position in the Entry Stream.
        public let id: UInt16
        /// The property's name, or nil if it can't be read; `nameError` says why.
        public let name: NamedProperty?
        /// Why the name can't be read, a `PstReadError.invalidNamedProperty`, or a missing String Stream.
        public let nameError: Error?
        /// [MS-PST] 2.4.7.5: the record the hash table should hold for this entry: the entry itself, with the
        /// string's CRC32 in `dwPropertyID` for a string name. Nil if the string can't be read.
        public let hashRecord: NAMEID?
    }

    /// The Entry Stream's records, in order.
    public let entries: [Entry]
    /// [MS-PST] 2.4.7.2: the GUID Stream. `NAMEID.wGuid` 3 and up is an index into it, less 3.
    public let guids: [GUID]
    /// [MS-PST] 2.4.7.4: the String Stream, as stored, or nil if the file has none.
    public let stringStream: Data?
    /// The sizes of the Entry Stream and GUID Stream as stored, which MUST be whole numbers of records.
    public let entryStreamSize: Int
    public let guidStreamSize: Int
    /// [MS-PST] 2.4.7.5: PidTagNameidBucketCount. Nil if it isn't stored.
    public let bucketCount: Int32?
    /// [MS-PST] 2.4.7.5: each hash bucket's records as stored, by bucket number, if the bucket count is valid. A
    /// bucket the file doesn't store is empty.
    public let buckets: [[NAMEID]]

    /// The node the map is in.
    public static let nid = NID.SpecialInternal.nameToIdMap

    /// The bucket counts Outlook 2003's MSPST32 accepts.
    static let bucketCounts: ClosedRange<Int32> = 1 ... 0x1000

    private let byName: [NamedProperty: Int]

    init(ndb: NDB) throws {
        let context = try LTP.PropertyContext(ndb: ndb, nid: Self.nid)
        let properties = context.properties

        /// [MS-PST] 2.4.7.2: the GUID Stream, a flat array of 16-byte GUIDs.
        guard let guidStream = try properties.getProperty(id: PstPropertyId.tagNameidStreamGuid.rawValue) as? Data else {
            throw PstReadError.missingProperty(property: .tagNameidStreamGuid)
        }
        var guids: [GUID] = []
        var guidDataStream = DataStream(guidStream)
        for _ in 0 ..< guidStream.count / 16 {
            guids.append(try GUID(dataStream: &guidDataStream))
        }

        /// [MS-PST] 2.4.7.3: the Entry Stream, a flat array of 8-byte NAMEID records.
        guard let entryStream = try properties.getProperty(id: PstPropertyId.tagNameidStreamEntry.rawValue) as? Data else {
            throw PstReadError.missingProperty(property: .tagNameidStreamEntry)
        }

        /// [MS-PST] 2.4.7.4: the String Stream. Technically required, but older files with no string names don't
        /// have it.
        let stringStream = try properties.getProperty(id: PstPropertyId.tagNameidStreamString.rawValue) as? Data

        /// [MS-PST] 2.4.7.5: implementations MUST consult PidTagNameidBucketCount. MSPST32 can't look up any name,
        /// either way, when it's 0, and Outlook 2003's refuses a file whose bucket count isn't from 1 to 0x1000.
        let bucketCount = try properties.getProperty(id: PstPropertyId.tagNameidBucketCount.rawValue) as? Int32
        let validCount = bucketCount.flatMap { NamedPropertyMap.bucketCounts.contains($0) ? Int($0) : nil }
        if validCount == nil {
            try ndb.recover(.invalidNamedProperty(.invalidBucketCount(bucketCount)), by: .ignored)
        }

        var entries: [Entry] = []
        var entryDataStream = DataStream(entryStream)
        entries.reserveCapacity(entryStream.count / 8)
        for position in 0 ..< entryStream.count / 8 {
            let nameid = try NAMEID(dataStream: &entryDataStream)
            let id = 0x8000 &+ UInt16(truncatingIfNeeded: position)
            do {
                let (name, crc) = try Self.name(of: nameid, guids: guids, strings: stringStream, ndb: ndb)
                var hashRecord = nameid
                if let crc = crc {
                    hashRecord.dwPropertyID = crc
                }
                entries.append(Entry(nameid: nameid, id: id, name: name, nameError: nil, hashRecord: hashRecord))
            } catch {
                entries.append(Entry(nameid: nameid, id: id, name: nil, nameError: error, hashRecord: nil))
            }
        }

        var buckets: [[NAMEID]] = []
        if let count = validCount {
            buckets = Array(repeating: [], count: count)
            for id in properties.propertyIds where id >= 0x1000 && Int(id) < 0x1000 + count {
                guard let data = try properties.getProperty(id: id) as? Data else {
                    continue
                }
                var stream = DataStream(data)
                for _ in 0 ..< data.count / 8 {
                    buckets[Int(id) - 0x1000].append(try NAMEID(dataStream: &stream))
                }
            }
        }

        // A name stored twice is found, by searching, as its first entry.
        var byName: [NamedProperty: Int] = [:]
        for (index, entry) in entries.enumerated() {
            if let name = entry.name, byName[name] == nil {
                byName[name] = index
            }
        }

        self.entries = entries
        self.guids = guids
        self.stringStream = stringStream
        self.entryStreamSize = entryStream.count
        self.guidStreamSize = guidStream.count
        self.bucketCount = bucketCount
        self.buckets = buckets
        self.byName = byName
    }

    /// The name of the property with this ID, 0x8000 and up: the entry at its position in the Entry Stream. Nil if
    /// there's no such entry, or its name can't be read.
    public func name(of id: UInt16) -> NamedProperty? {
        return entry(for: id)?.name
    }

    /// The entry for this ID, 0x8000 and up: the entry at its position in the Entry Stream.
    public func entry(for id: UInt16) -> Entry? {
        guard id >= 0x8000, Int(id - 0x8000) < entries.count else {
            return nil
        }
        return entries[Int(id - 0x8000)]
    }

    /// The ID of the property with this name, or nil if no entry has it. It's looked up in the hash table as
    /// [MS-PST] 2.4.7.5 describes, using a record only if the entry its `wPropIdx` names has this name. If
    /// the hash table doesn't have it, the Entry Stream is searched, and a name stored twice is its first entry.
    public func id(of name: NamedProperty) -> UInt16? {
        if let id = hashedId(of: name) {
            return id
        }
        return byName[name].map { entries[$0].id }
    }

    /// The IDs of every entry with this name, in Entry Stream order, without the hash table. A valid map has at
    /// most one.
    public func ids(of name: NamedProperty) -> [UInt16] {
        return entries.filter { $0.name == name }.map(\.id)
    }

    /// [MS-PST] 2.4.7.5: the hash bucket that holds a hash table record, given the bucket count.
    public static func bucket(of record: NAMEID, count: Int32) -> Int {
        let low = record.dwPropertyID
        let high = UInt32(record.wGuid) << 1 | (record.propertyKind == .stringNamed ? 1 : 0)
        return Int((low ^ high) % UInt32(bitPattern: count))
    }

    func hashedId(of name: NamedProperty) -> UInt16? {
        guard let count = bucketCount, !buckets.isEmpty else {
            return nil
        }
        let wGuid: UInt16
        if name.guid == CommonlyUsedPropertySet.PS_MAPI {
            wGuid = 1
        } else if name.guid == CommonlyUsedPropertySet.PS_PUBLIC_STRINGS {
            wGuid = 2
        } else if name.kind == .stringNamed && name.guid == GUID(0x00000000, 0x0000, 0x0000, 0x0000, 0x000000000000) {
            wGuid = 0
        } else if let index = guids.firstIndex(of: name.guid) {
            wGuid = UInt16(truncatingIfNeeded: index + 3)
        } else {
            return nil
        }
        let key: UInt32
        switch name.kind {
        case .numericalNamed:
            key = name.lid!
        case .stringNamed:
            key = CRC32.compute(Array(name.name!.utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        }
        let probe = NAMEID(dwPropertyID: key, wGuid: wGuid, propertyKind: name.kind, wPropIdx: 0)
        for record in buckets[Self.bucket(of: probe, count: count)] where record.dwPropertyID == key && record.wGuid == wGuid && record.propertyKind == name.kind {
            // The record MUST be its entry's, and a string's CRC only says it may match, so check the entry's name.
            guard Int(record.wPropIdx) < entries.count, entries[Int(record.wPropIdx)].name == name else {
                continue
            }
            return entries[Int(record.wPropIdx)].id
        }
        return nil
    }

    /// The name a record gives, and the CRC32 of its string for a string name.
    private static func name(of nameid: NAMEID, guids: [GUID], strings: Data?, ndb: NDB) throws -> (NamedProperty, UInt32?) {
        let guid: GUID
        switch nameid.wGuid {
        case 0:
            /// NAMEID_GUID_NONE: no GUID, which only a string name may have. MSPST32 fails to look up a numeric
            /// name without one.
            guard nameid.propertyKind == .stringNamed else {
                throw PstReadError.invalidNamedProperty(.numericNameWithoutGuid)
            }
            guid = GUID(0x00000000, 0x0000, 0x0000, 0x0000, 0x000000000000)
        case 1:
            /// NAMEID_GUID_MAPI: PS_MAPI.
            guid = CommonlyUsedPropertySet.PS_MAPI
        case 2:
            /// NAMEID_GUID_PUBLIC_STRINGS: PS_PUBLIC_STRINGS.
            guid = CommonlyUsedPropertySet.PS_PUBLIC_STRINGS
        default:
            let index = Int(nameid.wGuid) - 3
            guard index < guids.count else {
                throw PstReadError.invalidNamedProperty(.guidNotInStream(wGuid: nameid.wGuid))
            }
            guid = guids[index]
        }

        switch nameid.propertyKind {
        case .numericalNamed:
            return (NamedProperty(guid: guid, lid: nameid.dwPropertyID), nil)
        case .stringNamed:
            /// [MS-PST] 2.4.7.4: dwPropertyID is the offset of the name's length, a DWORD, followed by the name in
            /// UTF-16, even in an ANSI file. Each length MUST start on a 4-byte boundary.
            guard let strings = strings else {
                throw PstReadError.missingProperty(property: .tagNameidStreamString)
            }
            let offset = Int(nameid.dwPropertyID)
            guard offset % 4 == 0 else {
                throw PstReadError.invalidNamedProperty(.stringNotAligned(offset: nameid.dwPropertyID))
            }
            guard offset <= strings.count - 4 else {
                throw PstReadError.invalidNamedProperty(.stringNotInStream(offset: nameid.dwPropertyID))
            }
            let start = strings.startIndex + offset
            var length = Int(UInt32(strings[start]) | UInt32(strings[start + 1]) << 8 | UInt32(strings[start + 2]) << 16 | UInt32(strings[start + 3]) << 24)
            guard length <= strings.count - offset - 4 else {
                throw PstReadError.invalidNamedProperty(.stringNotInStream(offset: nameid.dwPropertyID))
            }
            if length % 2 != 0 {
                // MSPST32 reads the byte after it too, as the last character's high byte.
                try ndb.recover(.invalidNamedProperty(.oddStringLength(offset: nameid.dwPropertyID, length: UInt32(length))), by: .readAnyway)
                if length < strings.count - offset - 4 {
                    length += 1
                }
            }
            let bytes = strings[start + 4 ..< start + 4 + length]
            // MSPST32 returns a string that isn't valid UTF-16, such as one with an unpaired surrogate, as it is,
            // so it's read with U+FFFD in place of what isn't valid.
            let units = stride(from: bytes.startIndex, to: bytes.endIndex - 1, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
            let name = String(decoding: units, as: UTF16.self)
            return (NamedProperty(guid: guid, name: name), CRC32.compute(bytes))
        }
    }

    /// The names by `ID − 0x8000`, for descriptions.
    internal var namesByIndex: [UInt16: NamedProperty] {
        var names: [UInt16: NamedProperty] = [:]
        for entry in entries {
            names[entry.id &- 0x8000] = entry.name
        }
        return names
    }
}

/// What's wrong with the Name-to-ID-Map ([MS-PST] 2.4.7).
public enum NamedPropertyProblem: Error, Hashable, Sendable {
    /// `wGuid` is 3 or more, and past the GUID Stream's end ([MS-PST] 2.4.7.1).
    case guidNotInStream(wGuid: UInt16)
    /// A numeric name has `wGuid` 0, NAMEID_GUID_NONE, which only a string name may have ([MS-PST] 2.4.7.1).
    case numericNameWithoutGuid
    /// A string name's offset, or its length, runs past the String Stream's end ([MS-PST] 2.4.7.4).
    case stringNotInStream(offset: UInt32)
    /// A string name's offset isn't on a 4-byte boundary ([MS-PST] 2.4.7.4).
    case stringNotAligned(offset: UInt32)
    /// A string name's length is odd, so it isn't UTF-16 ([MS-PST] 2.4.7.4). Only `.recover` reads it, as MSPST32
    /// does, with the next byte as its last character's high byte.
    case oddStringLength(offset: UInt32, length: UInt32)
    /// PidTagNameidBucketCount isn't stored, or isn't from 1 to 0x1000, so names can't be hashed
    /// ([MS-PST] 2.4.7.5). MSPST32 can't look up any name, either way, when it's 0, and Outlook 2003's refuses the
    /// file. Only `.recover` opens it, and names are then found by searching the Entry Stream.
    case invalidBucketCount(Int32?)
    /// The Entry Stream or GUID Stream isn't a whole number of records ([MS-PST] 2.4.7.2, 2.4.7.3).
    case partialRecord(stream: UInt16, size: Int)
    /// An entry's `wPropIdx` isn't its position in the Entry Stream ([MS-PST] 2.4.7.1). MSPST32 gives it the ID of
    /// its position.
    case wPropIdxNotPosition(wPropIdx: UInt16)
    /// Another entry, with this ID, has the same name ([MS-PST] 2.4.7.5).
    case duplicateName(of: UInt16)
    /// An entry's record isn't in the hash bucket its name hashes to ([MS-PST] 2.4.7.5), so MSPST32 doesn't find
    /// the name, though PstReader does by searching the Entry Stream. `foundIn` is the bucket it's in instead, if
    /// any.
    case notInHashTable(bucket: Int, foundIn: Int?)
    /// A hash table record isn't any entry's record: its `wPropIdx`, number or CRC doesn't match the entry it
    /// should be ([MS-PST] 2.4.7.5). MSPST32 gives a name in it the record's `wPropIdx` as its ID, which may be
    /// another property's; PstReader ignores it.
    case hashRecordWithoutEntry(NAMEID)
}
