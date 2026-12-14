//
//  SpecConformanceTests.swift
//
//  Regression tests for MS-PST conformance fixes.
//

import DataStream
import MAPI
import XCTest
@testable import PstReader

final class SpecConformanceTests: XCTestCase {
    private func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        return [folder] + folder.children.flatMap(allFolders)
    }

    /// [MS-PST] 2.4.6.2.2: an embedded message is a subnode with its own subnodes. Its data is
    /// still at bidData: getEmbeddedMessage reads it, and the value's location gives its bytes, a
    /// Message object PC. As in MsgReader, PidTagAttachDataObject itself has no value.
    func testEmbeddedMessageAttachmentDataIsRead() throws {
        let pst = try PstFile(data: try getData(name: "submessage"))
        let root = try XCTUnwrap(pst.rootFolder)

        var embedded: [PstFile.Attachment] = []
        for folder in allFolders(root) {
            for message in try folder.getMessages() {
                for attachment in try message.getMessageDetails().attachments {
                    let details = try attachment.getAttachmentDetails()
                    if details.attachMethod == .embeddedMessage {
                        embedded.append(details)
                    }
                }
            }
        }

        XCTAssertEqual(1, embedded.count)
        let attachment = try XCTUnwrap(embedded.first)
        XCTAssertNil(attachment.attachDataObject)
        XCTAssertFalse(attachment.properties.propertyIds.contains(PropertyId.tagAttachDataBinary.rawValue))
        XCTAssertNotNil(try attachment.getEmbeddedMessage())

        let location = try XCTUnwrap(try attachment.properties.location(id: PropertyId.tagAttachDataBinary.rawValue))
        var data = Data()
        for span in location.spans {
            data += try pst.nodeDatabase.data(span.bid).subdata(in: span.range)
        }
        XCTAssertGreaterThan(data.count, 4)
        // The object data is a Message object PC: an HN with bSig 0xEC and bClientSig bTypePC (0xBC).
        XCTAssertEqual(0xEC, data[data.startIndex + 2])
        XCTAssertEqual(0xBC, data[data.startIndex + 3])
    }

    /// [MS-PST] 2.3.4.3.1: ANSI TCROWID records are 6 bytes. Every row must be returned.
    func testAnsiContentsTableReturnsEveryRow() throws {
        let pst = try PstFile(data: try getData(name: "97_outlook_pass12345"), password: "pass12345")
        let root = try XCTUnwrap(pst.rootFolder)

        var checked = 0
        for folder in allFolders(root) {
            guard let contentCount = folder.contentCount, contentCount > 0 else {
                continue
            }

            XCTAssertEqual(Int(contentCount), try folder.getMessages().count, folder.displayName ?? "")
            checked += 1
        }

        XCTAssertEqual(4, checked)
    }

    /// [MS-PST] 2.2.2.2: r is bit 0, i is bit 1 and bidIndex is the remaining high bits.
    func testBIDBitLayout() throws {
        var unicode = DataStream([0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let unicodeBid = try BID(dataStream: &unicode, type: .unicode)
        XCTAssertTrue(unicodeBid.internal)
        XCTAssertFalse(unicodeBid.reserved)
        XCTAssertEqual(1, unicodeBid.bidIndex)

        var ansi = DataStream([0x09, 0x00, 0x00, 0x00])
        let ansiBid = try BID(dataStream: &ansi, type: .ansi)
        XCTAssertFalse(ansiBid.internal)
        XCTAssertTrue(ansiBid.reserved)
        XCTAssertEqual(2, ansiBid.bidIndex)
    }

    /// [MS-PST] 2.2.2.7.1: the ANSI PAGETRAILER stores bid before dwCRC.
    func testAnsiPageTrailerFieldOrder() throws {
        var dataStream = DataStream([
            0x80, 0x80, 0x34, 0x12,
            0x04, 0x00, 0x00, 0x00,
            0xEF, 0xBE, 0xAD, 0xDE
        ])
        let trailer = try PAGETRAILER(dataStream: &dataStream, type: .ansi)
        XCTAssertEqual(0x04, trailer.bid.rawValue)
        XCTAssertEqual(0xDEADBEEF, trailer.dwCRC)
    }

    /// [MS-PST] 2.2.2.7.1: ptypeRepeat MUST equal ptype.
    func testPageTrailerRejectsMismatchedPtypeRepeat() {
        var dataStream = DataStream([UInt8](arrayLiteral: 0x80, 0x81) + [UInt8](repeating: 0, count: 14))
        XCTAssertThrowsError(try PAGETRAILER(dataStream: &dataStream, type: .unicode))
    }

    /// [MS-PST] 5.2: the cipher's only use of the key is w = (WORD)(dwKey ^ (dwKey >> 16)), so a key
    /// above 0xFFFF must give the same output as the key equal to its w. Keys up to 0xFFFF are
    /// checked against real data by the cyclic fixtures (2003_high-encryption_*), whose BIDs are
    /// all below 0x10000.
    func testCyclicEncodingUsesFullDword() throws {
        let plain: [UInt8] = Array("The quick brown fox".utf8)
        func cyclic(_ key: UInt32) throws -> [UInt8] {
            var buffer = plain
            try Crypto.decrypt(buffer: &buffer, method: .cyclic, key: key, offset: 0, count: buffer.count)
            return buffer
        }

        XCTAssertEqual(try cyclic(0x0000_0005), try cyclic(0x0001_0004))
        XCTAssertNotEqual(try cyclic(0x0000_0004), try cyclic(0x0001_0004))
        XCTAssertEqual(try cyclic(0x0000_B9F9), try cyclic(0xABCD_1234))

        var buffer = try cyclic(0x0001_0004)
        try Crypto.decrypt(buffer: &buffer, method: .cyclic, key: 0x0001_0004, offset: 0, count: buffer.count)
        XCTAssertEqual(plain, buffer)
    }

    /// Builds an ANSI NBT leaf page whose entries are padded from 16 to `cbEnt` bytes. Its trailer has
    /// BID 0 and the page's CRC ([MS-PST] 2.2.2.7.1).
    private func ansiNodePage(nids: [UInt32], cEnt: UInt8? = nil, cbEnt: UInt8) -> [UInt8] {
        var page = [UInt8](repeating: 0, count: 512)
        for (i, nid) in nids.enumerated() {
            let start = i * Int(cbEnt)
            let fields: [UInt32] = [nid, 0x100 + 4 * UInt32(i), 0, 0]
            for (j, field) in fields.enumerated() {
                withUnsafeBytes(of: field.littleEndian) { page.replaceSubrange(start + 4 * j..<start + 4 * j + 4, with: $0) }
            }
            for padding in start + 16..<start + Int(cbEnt) {
                page[padding] = 0xEE
            }
        }
        page[496] = cEnt ?? UInt8(nids.count)
        page[497] = UInt8(496 / Int(cbEnt))
        page[498] = cbEnt
        page[499] = 0
        page[500] = PageType.nodeBTree.rawValue
        page[501] = PageType.nodeBTree.rawValue
        withUnsafeBytes(of: CRC32.compute(page[0..<500]).littleEndian) { page.replaceSubrange(508..<512, with: $0) }
        return page
    }

    /// [MS-PST] 2.2.2.7.7.1: entries can be padded, so implementations MUST advance by cbEnt. Every
    /// fixture's BT pages have cbEnt equal to the entry size, so this uses a synthetic page.
    func testBTPageEntriesAreSteppedByCbEnt() throws {
        var file = DataStream(try getData(name: "test_ansi"))
        let ndb = try NDB(dataStream: &file)
        XCTAssertEqual(.ansi, ndb.type)
        var zero = DataStream([UInt8](repeating: 0, count: 4))
        let offset = try IB(dataStream: &zero, type: .ansi)
        var zeroBid = DataStream([UInt8](repeating: 0, count: 4))

        let nids: [UInt32] = [0x21, 0x61, 0x122]
        var page = DataStream(ansiNodePage(nids: nids, cbEnt: 20))
        let parent = TreeIntermediate(key: 0)
        try ndb.readBTPage(dataStream: &page, offset: offset, bid: try BID(dataStream: &zeroBid, type: .ansi), ptype: .nodeBTree, parent: parent)

        let nodes = parent.children.compactMap { $0 as? Node }
        XCTAssertEqual(nids.map(UInt64.init), nodes.map(\.key))
        XCTAssertEqual([0x100, 0x104, 0x108], nodes.map(\.dataBid.rawValue))

        // 25 entries of 20 bytes need 500 bytes, but an ANSI page has 496 bytes of rgentries.
        var overflowing = DataStream(ansiNodePage(nids: [], cEnt: 25, cbEnt: 20))
        zeroBid = DataStream([UInt8](repeating: 0, count: 4))
        XCTAssertThrowsError(try ndb.readBTPage(dataStream: &overflowing, offset: offset, bid: try BID(dataStream: &zeroBid, type: .ansi), ptype: .nodeBTree, parent: TreeIntermediate(key: 0)))
    }

    /// [MS-PST] 2.3.2.2: intermediate BTH records are a cbKey-byte key and a 4-byte HID. The only
    /// multi-level BTHs in the fixtures have cbKey 4, so this builds a two-level property context BTH
    /// (cbKey 2) in a synthetic heap.
    func testIntermediateBTHRecordsUseCbKeyByteKeys() throws {
        var file = DataStream(try getData(name: "submessage"))
        let ndb = try NDB(dataStream: &file)
        let store = try XCTUnwrap(try ndb.lookupNode(nid: NID.SpecialInternal.messageStore))
        var heap = try LTP.HN(ndb: ndb, dataBid: store.dataBid)

        func hid(_ index: UInt16) throws -> HID {
            return try HID(wValue1: index << 5, wValue2: 0, type: ndb.type)
        }

        let buffer: [UInt8] = [
            // 1: BTHHEADER: bType 0xB5, cbKey 2, cbEnt 6, bIdxLevels 1, hidRoot 2
            0xB5, 0x02, 0x06, 0x01, 0x40, 0x00, 0x00, 0x00,
            // 2: intermediate records: key 0x0E17 -> HID 3, key 0x3FDE -> HID 4
            0x17, 0x0E, 0x60, 0x00, 0x00, 0x00,
            0xDE, 0x3F, 0x80, 0x00, 0x00, 0x00,
            // 3: leaf records (wPropId, wPropType, dwValueHnid)
            0x17, 0x0E, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x1F, 0x0E, 0x0B, 0x00, 0x01, 0x00, 0x00, 0x00,
            // 4: leaf records
            0xDE, 0x3F, 0x03, 0x00, 0xE9, 0xFD, 0x00, 0x00,
            0xF1, 0x3F, 0x03, 0x00, 0x09, 0x04, 0x00, 0x00,
        ]
        heap.blocks = [
            LTP.HN.HNDataBlock(index: 0, buffer: buffer, rgbidAlloc: [0, 8, 20, 36, 52], bClientSig: .pc, hidUserRoot: try hid(1))
        ]

        let bth = try LTP.BTreeOnHeap<PCBTH>(heapOnNode: heap, hid: try hid(1), type: ndb.type)
        XCTAssertEqual([0x0E17, 0x0E1F, 0x3FDE, 0x3FF1], bth.bthList.map(\.wPropId))
        XCTAssertEqual([1, 1, 65001, 1033], bth.bthList.map(\.dwValueHnid.rawValue))
    }
}
