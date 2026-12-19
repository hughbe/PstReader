import Foundation
import MAPI
@testable import PstReader
import XCTest

/// The message store's default folder entry IDs, as Outlook's MSPST32 gives them. As it logs on it keeps a stored
/// entry ID that names a folder, and otherwise opens the folder with the default name in the parent's hierarchy
/// table. Each case was run with Outlook 97's, 2002's and 2003's MSPST32 on the same file, and all three gave these
/// values.
final class DefaultFolderTests: XCTestCase {
    private let outbox: UInt16 = 0x35E2
    private let ipmSubtree: UInt16 = 0x35E0

    func testStoredEntryIdsAreKept() throws {
        let file = try PstFile(data: try getData(name: "outlook2003_encryption_none"))
        let store = try XCTUnwrap(file.messageStore)
        let ids: [UInt16: UInt32] = [0x35E0: 0x8022, 0x35E2: 0x80A2, 0x35E3: 0x8042, 0x35E4: 0x80C2, 0x35E5: 0x80E2, 0x35E6: 0x8102, 0x35E7: 0x8062]
        for (id, nid) in ids {
            XCTAssertEqual(try store.properties.getProperty(id: id) as? Data, entryId(file, nid), "0x\(String(id, radix: 16))")
        }
    }

    /// An entry ID naming another folder is kept, even one MS-PST wouldn't expect there.
    func testAnEntryIdNamingAnotherFolderIsKept() throws {
        for nid: UInt32 in [0x8042, 0x122, 0x2223] {
            let file = try patched(outbox, at: 20, littleEndian(nid))
            XCTAssertEqual(try file.messageStore?.properties.getProperty(id: outbox) as? Data, entryId(file, nid))
        }
    }

    /// An entry ID with flags, another provider UID, or the NID of a node that isn't a folder or isn't in the file
    /// names no folder, so the one named Outbox in the IPM subtree's hierarchy table is given.
    func testAnEntryIdNamingNoFolderGivesTheFolderOfItsName() throws {
        for (offset, bytes) in [(0, littleEndian(1)), (4, [0xFF, 0xFF, 0xFF, 0xFF]), (20, littleEndian(0x61)), (20, littleEndian(0x21)), (20, littleEndian(0xFFE2))] {
            let file = try patched(outbox, at: offset, bytes)
            XCTAssertEqual(try file.messageStore?.properties.getProperty(id: outbox) as? Data, entryId(file, 0x80A2), "\(offset): \(bytes)")
        }
    }

    /// Without a folder of that name, MSPST32 creates one, which isn't in the file: there's no value.
    func testNoFolderOfTheNameGivesNoValue() throws {
        var bytes = [UInt8](try getData(name: "outlook2003_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let rows = try TableContext(ndb, nid: NID(type: .hierarchyTable, nid: NID(rawValue: 0x8022))).rows()
        let row = try XCTUnwrap(rows.first { $0.nid.rawValue == 0x80A2 })
        let name = try XCTUnwrap(try row.properties.location(id: 0x3001)?.spans.first)
        try patch(&bytes, ndb, name.bid, at: name.range.lowerBound, Array("Outbix".utf8))
        let renamed = try PstFile(data: Data(bytes))
        try patch(&bytes, renamed.nodeDatabase, try storeSpan(renamed, outbox).bid, at: try storeSpan(renamed, outbox).range.lowerBound, littleEndian(1))

        let store = try XCTUnwrap(try PstFile(data: Data(bytes)).messageStore)
        XCTAssertNil(try store.properties.getProperty(id: outbox))
        XCTAssertFalse(try store.properties.getAllProperties().keys.contains(outbox))
    }

    /// The IPM subtree is found the same way, by its name in the root folder's hierarchy table, and the folders
    /// below it are still its descendants.
    func testTheIpmSubtreeIsFoundByName() throws {
        let file = try patched(ipmSubtree, at: 0, littleEndian(1))
        XCTAssertEqual(try file.messageStore?.properties.getProperty(id: ipmSubtree) as? Data, entryId(file, 0x8022))
        XCTAssertEqual(try file.messageStore?.properties.getProperty(id: outbox) as? Data, entryId(file, 0x80A2))
        let inbox = try file.getFolder(nid: NID(rawValue: 0x8082))
        XCTAssertEqual(try inbox.properties.getProperty(id: 0x6705) as? Bool, true)  // PidTagPstIpmsubTreeDescendant
        XCTAssertEqual(0x8022, try file.getIpmSubtree().nid.rawValue)
    }

    /// Outlook 2010's MSPST32 looks for the IPM subtree by its own default name, "Top of Outlook data file", and
    /// Outlook 97's to 2007's by "Top of Personal Folders". PstReader looks for both.
    func testOutlook2010sIpmSubtreeIsFoundByName() throws {
        let file = try patched(ipmSubtree, at: 0, littleEndian(1), in: "outlook2010_encryption_none")
        let top = try file.getIpmSubtree()
        XCTAssertEqual("Top of Outlook data file", top.displayName)
        XCTAssertEqual(try file.messageStore?.properties.getProperty(id: ipmSubtree) as? Data, entryId(file, top.nid.rawValue))
    }

    /// With no entry ID naming a folder and no folder of the name, the file has no IPM subtree.
    func testNoIpmSubtree() throws {
        var bytes = [UInt8](try getData(name: "outlook2003_encryption_none"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let rows = try TableContext(ndb, nid: NID(type: .hierarchyTable, nid: NID.SpecialInternal.rootFolder)).rows()
        let row = try XCTUnwrap(rows.first { $0.nid.rawValue == 0x8022 })
        let name = try XCTUnwrap(try row.properties.location(id: 0x3001)?.spans.first)
        try patch(&bytes, ndb, name.bid, at: name.range.lowerBound, Array("Pot".utf8))
        let renamed = try PstFile(data: Data(bytes))
        let span = try storeSpan(renamed, ipmSubtree)
        try patch(&bytes, renamed.nodeDatabase, span.bid, at: span.range.lowerBound, littleEndian(1))

        let file = try PstFile(data: Data(bytes))
        XCTAssertNil(file.ipmSubtree)
        XCTAssertThrowsError(try file.getIpmSubtree()) {
            guard case PstReadError.missingIpmSubtree = $0 else {
                return XCTFail("\($0)")
            }
        }
    }

    private func entryId(_ file: PstFile, _ nid: UInt32) -> Data? {
        return file.calculationStore.entryId(NID(rawValue: nid))
    }

    private func littleEndian(_ value: UInt32) -> [UInt8] {
        return withUnsafeBytes(of: value.littleEndian, Array.init)
    }

    /// Where the message store PC holds a property's value.
    private func storeSpan(_ file: PstFile, _ id: UInt16) throws -> ByteSpan {
        let store = try XCTUnwrap(file.messageStore)
        return try XCTUnwrap(try store.properties.location(id: id)?.spans.first)
    }

    /// The sample with bytes of a message store property's value changed.
    private func patched(_ id: UInt16, at offset: Int, _ new: [UInt8], in name: String = "outlook2003_encryption_none") throws -> PstFile {
        var bytes = [UInt8](try getData(name: name))
        let file = try PstFile(data: Data(bytes))
        let span = try storeSpan(file, id)
        try patch(&bytes, file.nodeDatabase, span.bid, at: span.range.lowerBound + offset, new)
        return try PstFile(data: Data(bytes))
    }

    /// Writes `new` into an unencrypted ANSI block and recomputes its CRC. An ANSI BLOCKTRAILER is cb (2), wSig (2),
    /// bid (4), dwCRC (4), at the end of the block's 64-byte units.
    private func patch(_ bytes: inout [UInt8], _ ndb: NodeDatabase, _ bid: BID, at offset: Int, _ new: [UInt8]) throws {
        let block = try XCTUnwrap(try ndb.block(bid))
        let start = Int(block.offset)
        bytes.replaceSubrange(start + offset ..< start + offset + new.count, with: new)
        let trailer = start + (block.size + 12 + 63) / 64 * 64 - 12
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        bytes.replaceSubrange(trailer + 8 ..< trailer + 12, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }
}
