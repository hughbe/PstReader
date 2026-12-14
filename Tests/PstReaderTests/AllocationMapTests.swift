//
//  AllocationMapTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI
import XCTest
@testable import PstReader

/// The allocation maps ([MS-PST] 2.2.2.7.2–2.2.2.7.5): reading them, what the check says about them, and what reading
/// a file does when they're damaged. Expected values come from parsing the samples separately.
final class AllocationMapTests: XCTestCase {
    // MARK: - Reading

    func testUnicodeMaps() throws {
        let pst = try PstFile(data: try getData(name: "aspose_Outlook"))
        let ndb = pst.nodeDatabase
        let maps = try ndb.allocationMaps()
        XCTAssertTrue(maps.areValid)
        XCTAssertEqual(13, maps.allocationMaps.count)
        XCTAssertEqual(0x4400, maps.allocationMaps[0].page.offset)
        XCTAssertEqual(0x4400 + 253_952, maps.allocationMaps[1].page.offset)
        XCTAssertEqual(ndb.header.root.ibAMapLast.rawValue, maps.allocationMaps.last?.page.offset)
        XCTAssertEqual([0x4600, 0x4600 + 8 * 253_952] as [UInt64], maps.pageMaps.map(\.offset))
        XCTAssertTrue(maps.freeMaps.isEmpty)
        XCTAssertTrue((maps.allocationMaps.map(\.page) + maps.pageMaps).allSatisfy(\.isValid))
        for map in maps.allocationMaps {
            XCTAssertEqual(64, map.unitSize)
            XCTAssertEqual(0xFF, map.page.bits[0], "an AMap marks itself allocated")
        }
        XCTAssertEqual(ndb.header.root.cbAMapFree, UInt64(maps.allocationMaps.reduce(0) { $0 + $1.freeUnits } * 64))

        let densityList = try XCTUnwrap(maps.densityList)
        XCTAssertTrue(densityList.isValid)
        XCTAssertEqual(11, densityList.entries.count)
        XCTAssertEqual(6, densityList.entries[0].pageNumber)
        XCTAssertEqual(3960, densityList.entries[0].freeSlots)

        let bbt = ndb.header.root.BREFBBT.ib.rawValue
        XCTAssertEqual(.allocated, maps.allocation(of: bbt ..< bbt + 512))
        XCTAssertEqual(.unknown, maps.allocation(of: 0 ..< 512), "the header isn't mapped")
    }

    func testAnsiMaps() throws {
        let maps = try PstFile(data: try getData(name: "outlook97_huge_attachment")).nodeDatabase.allocationMaps()
        XCTAssertEqual(70, maps.allocationMaps.count)
        XCTAssertEqual(9, maps.pageMaps.count)
        XCTAssertNil(maps.densityList, "Outlook 97 doesn't write a DList")
        XCTAssertTrue((maps.allocationMaps.map(\.page) + maps.pageMaps).allSatisfy(\.isValid))
        XCTAssertTrue(maps.allocationMaps.allSatisfy { $0.page.dwPadding == 0 && $0.page.bits.count == 496 })
    }

    func testFreeMap() throws {
        // 139 AMaps: the 129th is followed by its PMap and the file's only FMap.
        let maps = try PstFile(data: try getData(name: "albert_meyers_000_1_1")).nodeDatabase.allocationMaps()
        XCTAssertEqual(139, maps.allocationMaps.count)
        XCTAssertEqual(18, maps.pageMaps.count)
        XCTAssertEqual([0x1F04800], maps.freeMaps.map(\.offset))
        XCTAssertTrue(maps.freeMaps[0].isValid)
    }

    func testFourKilobyteMaps() throws {
        let pst = try PstFile(data: try getData(name: "example-2013"))
        let maps = try pst.nodeDatabase.allocationMaps()
        XCTAssertEqual([0x22000], maps.allocationMaps.map(\.page.offset))
        XCTAssertEqual(512, maps.allocationMaps[0].unitSize)
        XCTAssertEqual(4072, maps.allocationMaps[0].page.bits.count)
        XCTAssertTrue(maps.allocationMaps[0].page.isValid)
        XCTAssertTrue(maps.pageMaps.isEmpty)
        XCTAssertNil(maps.densityList)
        XCTAssertEqual(pst.nodeDatabase.header.root.cbAMapFree, UInt64(maps.allocationMaps[0].freeUnits * 512))
    }

    // MARK: - Carving

    func testCarvedBlocksSayWhereTheyAre() throws {
        // Every block Outlook 97 dropped when it deleted these messages is in space it freed.
        let carving = try PstFile(data: try getData(name: "outlook97_deleted")).nodeDatabase.carve()
        XCTAssertFalse(carving.blocks.isEmpty)
        XCTAssertTrue(carving.blocks.allSatisfy { $0.space == .free })

        // enron.pst's unreferenced blocks are mostly in space still marked allocated: exactly the space the check
        // says nothing uses.
        let data = try getData(name: "enron")
        let pst = try PstFile(data: data, password: .ignoreProtection)
        let allocated = try pst.nodeDatabase.carve().blocks.filter { $0.space == .allocated }
        XCTAssertEqual(396, allocated.count)
        let stored = allocated.reduce(UInt64(0)) { $0 + UInt64(($1.size + 16 + 63) / 64 * 64) }
        let unused = try FileCheck(data: data).problems.reduce(UInt64(0)) {
            guard case let .allocatedButUnused(size, _, _) = $1.kind else { return $0 }
            return $0 + size
        }
        XCTAssertEqual(736_384, unused)
        XCTAssertEqual(unused, stored)
    }

    // MARK: - The check

    /// No sample breaks an allocation map rule except the three known for it: enron.pst and albert_meyers's leaked
    /// space, and destination.pst, which is damaged in other ways too.
    func testSamplesFollowTheRules() throws {
        for name in ["aspose_Outlook", "outlook97_huge_attachment", "example-2013", "Personal Folders", "sample2", "backup_with_rules"] {
            let problems = try FileCheck(data: try getData(name: name)).problems.filter(\.isAboutAllocation)
            XCTAssertEqual([], problems, name)
        }
    }

    func testDamagedAMapTrailers() throws {
        let cases: [(offset: Int, value: [UInt8], problem: FileCheck.MapPageProblem)] = [
            (500, [0x80, 0x80], .wrongType(ptype: 0x80, ptypeRepeat: 0x80)),
            (502, [0x34, 0x12], .wrongSignature(wSig: 0x1234)),
            (504, [0x01, 0x44, 0, 0], .wrongBid(bid: 0x4401)),
            (0, [7, 0, 0, 0], .nonzeroPadding(dwPadding: 7)),
        ]
        for (offset, value, problem) in cases {
            var bytes = [UInt8](try getData(name: "outlook97_attachments"))
            patchPage(&bytes, pageOffset: 0x4400, at: offset, value)
            // Reading doesn't use the AMaps, so the file still opens.
            XCTAssertNoThrow(try PstFile(data: Data(bytes)))
            XCTAssertEqual([FileCheck.Problem(.invalidMapPage(problem), at: .page(offset: 0x4400))], try check(bytes))
        }

        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        bytes[0x4400 + 508] ^= 1
        XCTAssertEqual([FileCheck.Problem(.invalidMapPage(.wrongCRC), at: .page(offset: 0x4400))], try check(bytes))
    }

    func testWrongHeaderValues() throws {
        // outlook97_huge_attachment has 70 AMaps; ROOT's ibAMapLast and cbAMapFree are at 0xAC and 0xB0.
        var bytes = [UInt8](try getData(name: "outlook97_huge_attachment"))
        let last = UInt64(0x4400 + 69 * 253_952)
        patchHeader(&bytes, at: 0xAC, UInt32(0x4400))
        patchHeader(&bytes, at: 0xB0, UInt32(524_992 + 64))
        XCTAssertEqual([
            FileCheck.Problem(.wrongHeaderValue(field: "ibAMapLast", stored: 0x4400, expected: last), at: .header),
            FileCheck.Problem(.wrongHeaderValue(field: "cbAMapFree", stored: 524_992 + 64, expected: 524_992), at: .header),
        ], try check(bytes))
    }

    func testPageInFreeSpace() throws {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let bbt = Int(ndb.header.root.BREFBBT.ib.rawValue)
        // Mark the BBT's root page's 8 units free.
        var bits = Array(bytes[0x4404 ..< 0x4404 + 496])
        for unit in (bbt - 0x4400) / 64 ..< (bbt - 0x4400) / 64 + 8 {
            bits[unit / 8] &= ~(0x80 >> UInt8(unit % 8))
        }
        patchPage(&bytes, pageOffset: 0x4400, at: 4, bits)
        XCTAssertEqual([
            FileCheck.Problem(.wrongHeaderValue(field: "cbAMapFree", stored: ndb.header.root.cbAMapFree, expected: ndb.header.root.cbAMapFree + 512), at: .header),
            FileCheck.Problem(.inFreeSpace, at: .page(offset: UInt64(bbt))),
        ], try check(bytes))

        // With fAMapValid 0 the AMaps aren't trusted, so only their trailers are checked.
        patchHeader(&bytes, at: 0xC8, UInt8(0))
        XCTAssertEqual([], try check(bytes))
    }

    func testAllocatedButUnusedSpace() throws {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        let ndb = try PstFile(data: Data(bytes)).nodeDatabase
        let maps = try ndb.allocationMaps()
        // Mark the file's last two adjacent free units allocated.
        let map = maps.allocationMaps[0]
        let units = (0 ..< 496 * 8 - 1).filter { 0x4400 + ($0 + 2) * 64 <= bytes.count && !map.page.isSet($0) && !map.page.isSet($0 + 1) }
        let unit = try XCTUnwrap(units.last)
        var bits = map.page.bits
        bits[unit / 8] |= 0x80 >> UInt8(unit % 8)
        bits[(unit + 1) / 8] |= 0x80 >> UInt8((unit + 1) % 8)
        patchPage(&bytes, pageOffset: 0x4400, at: 4, bits)
        patchHeader(&bytes, at: 0xB0, UInt32(ndb.header.root.cbAMapFree - 128))
        XCTAssertEqual([
            FileCheck.Problem(.allocatedButUnused(size: 128, runs: 1, firstOffset: UInt64(0x4400 + unit * 64)), at: .page(offset: 0x4400)),
        ], try check(bytes))
    }

    // MARK: - Reading damaged maps

    /// MSPST32 refuses a file whose first PMap's trailer is damaged, unless fAMapValid says the maps are invalid.
    /// MS-PST requires every PMap to be valid. Reading checks only the first, as MSPST32 does; the check, all.
    func testDamagedFirstPageMap() throws {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        bytes[0x4600 + 508] ^= 1
        XCTAssertThrowsError(try PstFile(data: Data(bytes))) {
            guard case PstReadError.invalidPageMap(offset: 0x4600) = $0 else { return XCTFail("\($0)") }
        }
        let recovered = try PstFile(data: Data(bytes), options: .recover)
        XCTAssertEqual([.invalidPageMap(offset: 0x4600)], recovered.problems.map(\.error))
        XCTAssertNotNil(recovered.rootFolder)
        // The check lists the damage once, in detail.
        XCTAssertEqual([FileCheck.Problem(.invalidMapPage(.wrongCRC), at: .page(offset: 0x4600))], try check(bytes))

        patchHeader(&bytes, at: 0xC8, UInt8(0))
        XCTAssertNoThrow(try PstFile(data: Data(bytes)))
    }

    /// MS-PST defines three values of fAMapValid. MSPST32 opens a file with any other; reading with `.recover` does
    /// too, taking the AMaps as invalid.
    func testUndefinedFAMapValid() throws {
        var bytes = [UInt8](try getData(name: "outlook97_attachments"))
        patchHeader(&bytes, at: 0xC8, UInt8(9))
        XCTAssertThrowsError(try PstFile(data: Data(bytes))) {
            guard case PstReadError.invalidFAMapValid(fAMapValid: 9) = $0 else { return XCTFail("\($0)") }
        }
        let pst = try PstFile(data: Data(bytes), options: .recover)
        XCTAssertEqual(.invalid, pst.nodeDatabase.header.root.fAMapValid)
        XCTAssertEqual(9, pst.nodeDatabase.header.root.fAMapValidRawValue)
        XCTAssertEqual([FileCheck.Problem(.invalid(.invalidFAMapValid(fAMapValid: 9)), at: .header)], try check(bytes))
    }

    // MARK: - Helpers

    private func check(_ bytes: [UInt8]) throws -> [FileCheck.Problem] {
        return try FileCheck(data: Data(bytes)).problems
    }

    /// Writes `value` into an ANSI page and recomputes its CRC.
    private func patchPage(_ bytes: inout [UInt8], pageOffset: Int, at offset: Int, _ new: [UInt8]) {
        bytes.replaceSubrange(pageOffset + offset ..< pageOffset + offset + new.count, with: new)
        let crc = CRC32.compute(bytes[pageOffset ..< pageOffset + 500])
        bytes.replaceSubrange(pageOffset + 508 ..< pageOffset + 512, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }

    /// Writes `value` into an ANSI header and recomputes dwCRCPartial.
    private func patchHeader<T: FixedWidthInteger>(_ bytes: inout [UInt8], at offset: Int, _ value: T) {
        bytes.replaceSubrange(offset ..< offset + MemoryLayout<T>.size, with: withUnsafeBytes(of: value.littleEndian, Array.init))
        let crc = CRC32.compute(bytes[8 ..< 8 + 471])
        bytes.replaceSubrange(4 ..< 8, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }
}

private extension FileCheck.Problem {
    var isAboutAllocation: Bool {
        switch kind {
        case .invalidMapPage, .wrongHeaderValue, .inFreeSpace, .allocatedButUnused:
            return true
        default:
            return false
        }
    }
}
