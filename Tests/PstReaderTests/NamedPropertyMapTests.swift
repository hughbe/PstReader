//
//  NamedPropertyMapTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI
import WindowsDataTypes
import XCTest
@testable import PstReader

/// [MS-PST] 2.4.7: the Name-to-ID-Map. Each damaged copy of outlook97_named_properties.pst has one change, made in
/// the map's decoded data, with its block's CRC recomputed, so only the map's own rules can find it.
final class NamedPropertyMapTests: XCTestCase {
    private static let common = GUID(0x00062008, 0x0000, 0x0000, 0xC000, 0x000000000046)
    private static let names: [NamedProperty] = [
        NamedProperty(guid: common, lid: 0x8503),
        NamedProperty(guid: common, lid: 0x8530),
        NamedProperty(set: .publicStrings, name: "Custom Field"),
        NamedProperty(set: .publicStrings, name: "Another"),
    ]

    func testOutlook97Map() throws {
        let pst = try PstFile(data: try getData(name: "outlook97_named_properties"))
        let map = try pst.namedPropertyMap()
        XCTAssertEqual(map.entries.map(\.id), [0x8000, 0x8001, 0x8002, 0x8003])
        XCTAssertEqual(map.entries.map(\.name), Self.names)
        XCTAssertTrue(map.entries.allSatisfy { $0.nameError == nil })
        XCTAssertEqual(map.guids, [Self.common])
        XCTAssertEqual(map.bucketCount, 251)
        XCTAssertEqual(map.buckets.count, 251)
        XCTAssertEqual(map.entryStreamSize, 32)
        XCTAssertEqual(map.guidStreamSize, 16)

        for (index, name) in Self.names.enumerated() {
            let id = UInt16(0x8000 + index)
            XCTAssertEqual(map.name(of: id), name)
            XCTAssertEqual(map.id(of: name), id)
            XCTAssertEqual(map.ids(of: name), [id])
            // Every name is found through the hash table, in the bucket its record hashes to.
            XCTAssertEqual(map.hashedId(of: name), id)
            let record = try XCTUnwrap(map.entries[index].hashRecord)
            XCTAssertTrue(map.buckets[NamedPropertyMap.bucket(of: record, count: 251)].contains(record))
        }
        // A string name's hash record has its string's CRC32 in place of its offset.
        XCTAssertEqual(map.entries[2].hashRecord?.dwPropertyID, CRC32.compute(Array("Custom Field".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }))
        XCTAssertNil(map.name(of: 0x8004))
        XCTAssertNil(map.name(of: 0x7FFF))
        XCTAssertNil(map.id(of: NamedProperty(set: .publicStrings, name: "Missing")))
        XCTAssertNil(map.id(of: NamedProperty(guid: GUID(0x12345678, 0, 0, 0, 0), lid: 0x8503)))

        let check = try FileCheck(data: try getData(name: "outlook97_named_properties"))
        XCTAssertTrue(check.isValid, "\(check.problems)")
    }

    /// In every sample, each ID's name gives the ID back, or, for a name stored twice, one of its IDs.
    func testEverySampleRoundTrips() throws {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let urls = FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
        var maps = 0
        for url in urls {
            guard let pst = try? PstFile(contentsOf: url, password: .ignoreProtection), let map = try? pst.namedPropertyMap() else {
                continue
            }
            maps += 1
            for entry in map.entries {
                guard let name = entry.name else {
                    continue
                }
                XCTAssertEqual(map.name(of: entry.id), name)
                let ids = map.ids(of: name)
                XCTAssertTrue(ids.contains(entry.id))
                let id = try XCTUnwrap(map.id(of: name), "\(url.lastPathComponent) \(name)")
                XCTAssertTrue(ids.contains(id), "\(url.lastPathComponent) \(name)")
                if ids.count == 1 {
                    XCTAssertEqual(id, entry.id)
                }
            }
        }
        XCTAssertGreaterThan(maps, 60)
    }

    /// Writers that break the hash table's rules: Aspose stores two bucket records with the wrong `wPropIdx`, and
    /// one Aspose file stores a name 22 times. The names are still found, by searching the Entry Stream.
    func testHashTableWriterBugsInRealFiles() throws {
        let contacts = try FileCheck(data: try getData(name: "SampleContacts"))
        let problems = contacts.problems.compactMap { problem -> NamedPropertyProblem? in
            guard case let .namedPropertyMap(p) = problem.kind else { return nil }
            return p
        }
        XCTAssertEqual(problems.filter { if case .notInHashTable = $0 { return true } else { return false } }.count, 2)
        XCTAssertEqual(problems.filter { if case .hashRecordWithoutEntry = $0 { return true } else { return false } }.count, 2)
        let map = try PstFile(data: try getData(name: "SampleContacts")).namedPropertyMap()
        for problem in contacts.problems {
            guard case .namedPropertyMap(.notInHashTable) = problem.kind, let id = problem.property else { continue }
            let name = try XCTUnwrap(map.name(of: id))
            XCTAssertNil(map.hashedId(of: name))
            XCTAssertEqual(map.id(of: name), id)
        }

        let outlook = try FileCheck(data: try getData(name: "aspose_Outlook"))
        let duplicates = outlook.problems.filter { if case .namedPropertyMap(.duplicateName) = $0.kind { return true } else { return false } }
        XCTAssertEqual(duplicates.count, 21)
    }

    // MARK: - Damage to the hash table

    /// A bucket record whose CRC is wrong isn't the record of any entry. MSPST32 then doesn't find the name.
    func testBucketRecordWithTheWrongCRC() throws {
        let (map, bucket, offset) = try bucketRecord(of: 2)
        let data = try damaged([(bucket, offset, le32(map.entries[2].hashRecord!.dwPropertyID ^ 0x10000))])
        let damagedMap = try PstFile(data: data).namedPropertyMap()
        XCTAssertNil(damagedMap.hashedId(of: Self.names[2]))
        XCTAssertEqual(damagedMap.id(of: Self.names[2]), 0x8002)

        let problems = try mapProblems(data)
        XCTAssertTrue(problems.contains(.init(.namedPropertyMap(.notInHashTable(bucket: NamedPropertyMap.bucket(of: map.entries[2].hashRecord!, count: 251), foundIn: nil)), at: .node(NamedPropertyMap.nid), property: 0x8002)), "\(problems)")
        XCTAssertTrue(problems.contains { if case .namedPropertyMap(.hashRecordWithoutEntry) = $0.kind { return $0.property == bucket } else { return false } }, "\(problems)")
    }

    /// A bucket record with another entry's `wPropIdx`. MSPST32 gives the name that entry's ID; PstReader ignores
    /// the record.
    func testBucketRecordWithTheWrongIndex() throws {
        let (_, bucket, offset) = try bucketRecord(of: 0)
        let data = try damaged([(bucket, offset + 6, le16(1))])
        let map = try PstFile(data: data).namedPropertyMap()
        XCTAssertEqual(map.id(of: Self.names[0]), 0x8000)
        XCTAssertEqual(map.id(of: Self.names[1]), 0x8001)

        let problems = try mapProblems(data)
        XCTAssertTrue(problems.contains { if case .namedPropertyMap(.notInHashTable) = $0.kind { return $0.property == 0x8000 } else { return false } }, "\(problems)")
        XCTAssertTrue(problems.contains { if case .namedPropertyMap(.hashRecordWithoutEntry) = $0.kind { return true } else { return false } }, "\(problems)")
    }

    /// A bucket count of 0 can't hash any name. MSPST32 fails every lookup either way, so reading refuses the map;
    /// `.recover` reads it and finds names by searching.
    func testBucketCountOfZero() throws {
        let data = try damaged([(0x0001, 0, le32(0))])
        XCTAssertThrowsError(try PstFile(data: data).namedPropertyMap()) { error in
            XCTAssertEqual(error as? PstReadError, .invalidNamedProperty(.invalidBucketCount(0)))
        }
        let pst = try PstFile(data: data, options: .recover)
        let map = try pst.namedPropertyMap()
        XCTAssertEqual(map.buckets.count, 0)
        XCTAssertEqual(map.id(of: Self.names[3]), 0x8003)
        XCTAssertTrue(pst.problems.contains { $0.error == .invalidNamedProperty(.invalidBucketCount(0)) })

        let problems = try mapProblems(data)
        XCTAssertTrue(problems.contains(.init(.namedPropertyMap(.invalidBucketCount(0)), at: .node(NamedPropertyMap.nid), property: 0x0001)), "\(problems)")
    }

    // MARK: - Damage to the Entry Stream

    /// Each of these loses only its own entry's name, as only that entry's lookups fail in MSPST32.
    func testEntriesWhoseNameCantBeRead() throws {
        let stringOffset = try originalMap().entries[2].nameid.dwPropertyID
        let cases: [(String, [(UInt16, Int, [UInt8])], Int, NamedPropertyProblem)] = [
            ("wGuid past the GUID Stream", [(0x0003, 0 * 8 + 4, le16(0x7FFF << 1))], 0, .guidNotInStream(wGuid: 0x7FFF)),
            ("numeric name without a GUID", [(0x0003, 0 * 8 + 4, le16(0))], 0, .numericNameWithoutGuid),
            ("string past the String Stream", [(0x0003, 2 * 8, le32(0x10000))], 2, .stringNotInStream(offset: 0x10000)),
            ("unaligned string", [(0x0003, 2 * 8, le32(stringOffset + 2))], 2, .stringNotAligned(offset: stringOffset + 2)),
            ("string length past the String Stream", [(0x0004, Int(stringOffset), le32(0x7FFF_FFF0))], 2, .stringNotInStream(offset: stringOffset)),
        ]
        for (label, patches, index, expected) in cases {
            let data = try damaged(patches)
            let map = try PstFile(data: data).namedPropertyMap()
            XCTAssertEqual(map.entries[index].nameError as? PstReadError, .invalidNamedProperty(expected), label)
            XCTAssertNil(map.name(of: UInt16(0x8000 + index)), label)
            for other in map.entries.indices where other != index {
                XCTAssertEqual(map.name(of: UInt16(0x8000 + other)), Self.names[other], label)
            }
            let problems = try mapProblems(data)
            XCTAssertTrue(problems.contains(.init(.namedPropertyMap(expected), at: .node(NamedPropertyMap.nid), property: UInt16(0x8000 + index))), "\(label): \(problems)")
        }
    }

    /// An odd string length isn't UTF-16. Reading reports it; `.recover` reads it as MSPST32 does, with the next
    /// byte as the last character's high byte: length 3 of "Custom Field" gives "Cu".
    func testOddStringLength() throws {
        let stringOffset = try originalMap().entries[2].nameid.dwPropertyID
        let data = try damaged([(0x0004, Int(stringOffset), le32(3))])
        let map = try PstFile(data: data).namedPropertyMap()
        XCTAssertEqual(map.entries[2].nameError as? PstReadError, .invalidNamedProperty(.oddStringLength(offset: stringOffset, length: 3)))
        let recovered = try PstFile(data: data, options: .recover).namedPropertyMap()
        XCTAssertEqual(recovered.name(of: 0x8002), NamedProperty(set: .publicStrings, name: "Cu"))

        let problems = try mapProblems(data)
        XCTAssertTrue(problems.contains(.init(.namedPropertyMap(.oddStringLength(offset: stringOffset, length: 3)), at: .node(NamedPropertyMap.nid), property: 0x8002)), "\(problems)")
    }

    /// An unpaired surrogate is read with U+FFFD in its place, as MSPST32 returns it.
    func testUnpairedSurrogate() throws {
        let stringOffset = try originalMap().entries[2].nameid.dwPropertyID
        let data = try damaged([(0x0004, Int(stringOffset) + 4, [0x00, 0xD8])])
        let map = try PstFile(data: data).namedPropertyMap()
        XCTAssertEqual(map.name(of: 0x8002), NamedProperty(set: .publicStrings, name: "\u{FFFD}ustom Field"))
    }

    /// An entry's `wPropIdx` MUST be its position. Its ID is still its position, as in MSPST32.
    func testWPropIdxThatIsntItsPosition() throws {
        let data = try damaged([(0x0003, 3 * 8 + 6, le16(0x0100))])
        let map = try PstFile(data: data).namedPropertyMap()
        XCTAssertEqual(map.name(of: 0x8003), Self.names[3])
        XCTAssertNil(map.name(of: 0x8100))

        let problems = try mapProblems(data)
        XCTAssertTrue(problems.contains(.init(.namedPropertyMap(.wPropIdxNotPosition(wPropIdx: 0x0100)), at: .node(NamedPropertyMap.nid), property: 0x8003)), "\(problems)")
    }

    /// A name stored twice: the hash table's record decides, as in MSPST32, and both IDs give the name.
    func testNameStoredTwice() throws {
        let first = try originalMap().entries[0].nameid
        let data = try damaged([(0x0003, 1 * 8, le32(first.dwPropertyID))])
        let map = try PstFile(data: data).namedPropertyMap()
        XCTAssertEqual(map.ids(of: Self.names[0]), [0x8000, 0x8001])
        XCTAssertEqual(map.id(of: Self.names[0]), 0x8000)

        let problems = try mapProblems(data)
        XCTAssertTrue(problems.contains(.init(.namedPropertyMap(.duplicateName(of: 0x8000)), at: .node(NamedPropertyMap.nid), property: 0x8001)), "\(problems)")
    }

    /// An Entry Stream that isn't a whole number of 8-byte records: its heap allocation is made 4 bytes shorter.
    func testPartialEntryRecord() throws {
        var bytes = [UInt8](try getData(name: "outlook97_named_properties"))
        let pst = try PstFile(data: Data(bytes))
        let context = try LTP.PropertyContext(ndb: pst.nodeDatabase, nid: NamedPropertyMap.nid)
        let location = try XCTUnwrap(try context.properties.location(id: 0x0003))
        guard case let .inHeap(hid) = location.storage else {
            return XCTFail("\(location)")
        }
        let bid = location.spans[0].bid
        let block = try decoded(bytes, pst.nodeDatabase, bid)
        // [MS-PST] 2.3.1.2, 2.3.1.5: the HNPAGEMAP is at ibHnpm: cAlloc, cFree, then rgibAlloc, where allocation i
        // ends at rgibAlloc[i].
        let ibHnpm = Int(block[0]) | Int(block[1]) << 8
        let end = ibHnpm + 4 + Int(hid.hidIndex) * 2
        let value = (Int(block[end]) | Int(block[end + 1]) << 8) - 4
        try patch(&bytes, pst.nodeDatabase, bid, at: end, le16(UInt16(value)))

        let map = try PstFile(data: Data(bytes)).namedPropertyMap()
        XCTAssertEqual(map.entryStreamSize, 28)
        XCTAssertEqual(map.entries.count, 3)
        let problems = try mapProblems(Data(bytes))
        XCTAssertTrue(problems.contains(.init(.namedPropertyMap(.partialRecord(stream: 0x0003, size: 28)), at: .node(NamedPropertyMap.nid), property: 0x0003)), "\(problems)")
    }

    // MARK: - Damaging the map

    private func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
    private func le16(_ v: UInt16) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }

    private func originalMap() throws -> NamedPropertyMap {
        return try PstFile(data: try getData(name: "outlook97_named_properties")).namedPropertyMap()
    }

    /// The hash bucket property holding an entry's record, and the record's offset in it.
    private func bucketRecord(of entry: Int) throws -> (NamedPropertyMap, UInt16, Int) {
        let map = try originalMap()
        let record = try XCTUnwrap(map.entries[entry].hashRecord)
        let bucket = try XCTUnwrap(map.buckets.firstIndex { $0.contains(record) })
        return (map, UInt16(0x1000 + bucket), try XCTUnwrap(map.buckets[bucket].firstIndex(of: record)) * 8)
    }

    /// The problems FileCheck lists in the Name-to-ID-Map.
    private func mapProblems(_ data: Data) throws -> [FileCheck.Problem] {
        return try FileCheck(data: data).problems.filter { $0.location == .node(NamedPropertyMap.nid) }
    }

    /// outlook97_named_properties.pst with bytes written into properties of the map, by property ID and offset in
    /// the value as decoded.
    private func damaged(_ patches: [(id: UInt16, offset: Int, bytes: [UInt8])]) throws -> Data {
        var bytes = [UInt8](try getData(name: "outlook97_named_properties"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let context = try LTP.PropertyContext(ndb: ndb, nid: NamedPropertyMap.nid)
        for (id, offset, new) in patches {
            let location = try XCTUnwrap(try context.properties.location(id: id), "0x\(String(id, radix: 16))")
            var remaining = offset
            var written = 0
            for span in location.spans where written < new.count {
                if remaining >= span.range.count {
                    remaining -= span.range.count
                    continue
                }
                let count = min(new.count - written, span.range.count - remaining)
                try patch(&bytes, ndb, span.bid, at: span.range.lowerBound + remaining, Array(new[written ..< written + count]))
                written += count
                remaining = 0
            }
            XCTAssertEqual(written, new.count)
        }
        return Data(bytes)
    }

    /// A block's data as decoded.
    private func decoded(_ bytes: [UInt8], _ ndb: NodeDatabase, _ bid: BID) throws -> [UInt8] {
        let block = try XCTUnwrap(try ndb.block(bid))
        var data = Array(bytes[Int(block.offset) ..< Int(block.offset) + block.size])
        if ndb.header.bCryptMethod == .permute {
            try Crypto.decrypt(buffer: &data, method: .permute, key: 0, offset: 0, count: data.count)
        }
        return data
    }

    /// Writes `new` into a block's decoded data at `offset`, encoding it as the file does, and recomputes the
    /// block's CRC. An ANSI BLOCKTRAILER is cb (2), wSig (2), bid (4), dwCRC (4), at the end of the block's
    /// 64-byte units.
    private func patch(_ bytes: inout [UInt8], _ ndb: NodeDatabase, _ bid: BID, at offset: Int, _ new: [UInt8]) throws {
        XCTAssertEqual(ndb.type, .ansi)
        var encode = (0 ..< 256).map(UInt8.init)
        if ndb.header.bCryptMethod == .permute {
            var all = (0 ..< 256).map(UInt8.init)
            try Crypto.decrypt(buffer: &all, method: .permute, key: 0, offset: 0, count: 256)
            for (stored, decoded) in all.enumerated() {
                encode[Int(decoded)] = UInt8(stored)
            }
        } else {
            XCTAssertEqual(ndb.header.bCryptMethod, .none)
        }
        let block = try XCTUnwrap(try ndb.block(bid))
        let start = Int(block.offset)
        for (i, byte) in new.enumerated() {
            bytes[start + offset + i] = encode[Int(byte)]
        }
        let trailer = start + (block.size + 12 + 63) / 64 * 64 - 12
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        bytes.replaceSubrange(trailer + 8 ..< trailer + 12, with: le32(crc))
    }
}
