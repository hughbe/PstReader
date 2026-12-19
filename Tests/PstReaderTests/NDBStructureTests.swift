//
//  NDBStructureTests.swift
//
//  Checks the NDB structures of every fixture against the values the file itself records:
//  page and block trailers, their CRCs, and the bits of each block's BID.
//

import DataStream
import Foundation
import XCTest
@testable import PstReader

final class NDBStructureTests: XCTestCase {
    /// [MS-PST] 5.3: the reflected CRC-32 table (polynomial 0xEDB88320), seeded with zero and with
    /// no final XOR.
    private static let crcTable: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1
        }
        return c
    }

    private static func computeCRC(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        var crc: UInt32 = 0
        for byte in bytes {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }

    /// Pages in destination.pst whose BREF (two in the HEADER ROOT, one in a BTENTRY) holds an older
    /// BID than the page's own trailer. Their CRCs are correct, and no other fixture has any.
    private static let staleBrefs: Set<String> = [
        "destination.pst \(0x1D6600.hexString)",
        "destination.pst \(0xD59000.hexString)",
        "destination.pst \(0xD58C00.hexString)",
    ]

    private struct Results {
        var pages = 0
        var blocks = 0
        var internalBlocks = 0
        var failures: [String] = []
    }

    private func fixtureURLs() throws -> [URL] {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }
            .filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.path < $1.path }
    }

    /// [MS-PST] 2.2.2.7.1 and 2.2.2.8.1: every page and block trailer records the page's or block's
    /// BID and a CRC of its data. Reading those fields in the wrong order, or decoding BID bits
    /// wrongly, makes them disagree with the BTree entries that point at them.
    ///
    /// The 4 KiB OST layout isn't part of MS-PST, so those files are skipped.
    func testPageAndBlockTrailersMatchTheirReferences() throws {
        var results: [PstFileType: Results] = [:]
        var files: [PstFileType: Int] = [:]

        for url in try fixtureURLs() {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.starts(with: Array("!BDN".utf8)) else {
                continue
            }

            var headerStream = DataStream(data)
            let header = try HEADER(dataStream: &headerStream)
            guard header.type != .unicode4K else {
                continue
            }

            files[header.type, default: 0] += 1
            try data.withUnsafeBytes { file in
                var fileResults = results[header.type, default: Results()]
                let name = url.lastPathComponent
                var blocks: [BBTENTRY] = []
                try walk(file: file, name: name, type: header.type, bref: header.root.BREFNBT, ptype: .nodeBTree, blocks: &blocks, results: &fileResults)
                try walk(file: file, name: name, type: header.type, bref: header.root.BREFBBT, ptype: .blockBTree, blocks: &blocks, results: &fileResults)
                try check(file: file, name: name, type: header.type, blocks: blocks, results: &fileResults)
                results[header.type] = fileResults
            }
        }

        for type in [PstFileType.ansi, .unicode] {
            let typeResults = try XCTUnwrap(results[type], "no \(type) fixtures")
            XCTAssertEqual([], Array(typeResults.failures.prefix(10)), "\(type): \(typeResults.failures.count) failures")
            XCTAssertGreaterThan(typeResults.pages, 0)
            XCTAssertGreaterThan(typeResults.blocks, 0)
            XCTAssertGreaterThan(typeResults.internalBlocks, 0, "\(type): no block has the i bit set")
        }

        // 15 of them written by Outlook 97, 14 each by Outlook 98 and 2000 and 15 each by Outlook 2002, 2003, 2007 and
        // 2010 (OutlookTests), and each version's zero_row_size, whose block CRCs are all right. 15 of the Unicode files
        // were written by each of Outlook 2003, 2007 and 2010, each with its Unicode zero_row_size.
        XCTAssertEqual(118, files[.ansi])
        XCTAssertEqual(95, files[.unicode])
    }

    private func walk(file: UnsafeRawBufferPointer, name: String, type: PstFileType, bref: BREF, ptype: PageType, blocks: inout [BBTENTRY], results: inout Results) throws {
        let pageSize = 512
        let trailerSize = type == .ansi ? 12 : 16
        let start = Int(bref.ib.rawValue)
        let page = UnsafeRawBufferPointer(rebasing: file[start..<start + pageSize])

        var pageStream = DataStream([UInt8](page))
        let btPage = try BTPAGE(dataStream: &pageStream, type: type)
        let trailer = btPage.pageTrailer
        results.pages += 1

        let location = "\(name) page at \(start.hexString)"
        if trailer.ptype != ptype || trailer.ptypeRepeat != ptype {
            results.failures.append("\(location): ptype \(trailer.ptype), expected \(ptype)")
        }
        let crc = Self.computeCRC(UnsafeRawBufferPointer(rebasing: page[0..<pageSize - trailerSize]))
        if trailer.dwCRC != crc {
            results.failures.append("\(location): dwCRC \(trailer.dwCRC.hexString), computed \(crc.hexString)")
        }
        if trailer.bid.rawValue != bref.bid.rawValue && !Self.staleBrefs.contains("\(name) \(start.hexString)") {
            results.failures.append("\(location): bid \(trailer.bid.rawValue.hexString), BREF has \(bref.bid.rawValue.hexString)")
        }

        var entries = DataStream(btPage.rgentries)
        for i in 0..<Int(btPage.cEnt) {
            entries.position = i * Int(btPage.cbEnt)
            if btPage.cLevel > 0 {
                let entry = try BTENTRY(dataStream: &entries, type: type)
                try walk(file: file, name: name, type: type, bref: entry.BREF, ptype: ptype, blocks: &blocks, results: &results)
            } else if ptype == .blockBTree {
                blocks.append(try BBTENTRY(dataStream: &entries, type: type))
            }
        }
    }

    private func check(file: UnsafeRawBufferPointer, name: String, type: PstFileType, blocks: [BBTENTRY], results: inout Results) throws {
        let trailerSize = Int(type.blockTrailerSize)
        for entry in blocks {
            results.blocks += 1
            let bid = entry.BREF.bid
            let start = Int(entry.BREF.ib.rawValue)
            let cb = Int(entry.cb)
            // [MS-PST] 2.2.2.8: blocks are 64-byte aligned, with the trailer in the last bytes.
            let size = (cb + trailerSize + 63) / 64 * 64
            let location = "\(name) block \(bid.rawValue.hexString) at \(start.hexString)"

            var trailerStream = DataStream([UInt8](UnsafeRawBufferPointer(rebasing: file[start + size - trailerSize..<start + size])))
            let trailer = try BLOCKTRAILER(dataStream: &trailerStream, type: type)
            if trailer.bb != entry.cb {
                results.failures.append("\(location): cb \(trailer.bb), BBTENTRY has \(entry.cb)")
            }
            if trailer.bid.rawValue != bid.rawValue {
                results.failures.append("\(location): bid \(trailer.bid.rawValue.hexString)")
            }
            let blockData = UnsafeRawBufferPointer(rebasing: file[start..<start + cb])
            let crc = Self.computeCRC(blockData)
            if trailer.dwCRC != crc {
                results.failures.append("\(location): dwCRC \(trailer.dwCRC.hexString), computed \(crc.hexString)")
            }

            // [MS-PST] 2.2.2.2: r is bit 0, i is bit 1 and bidIndex is the bits above.
            let rebuilt = (bid.bidIndex << 2) | (bid.internal ? 0b10 : 0) | (bid.reserved ? 0b01 : 0)
            if rebuilt != bid.rawValue {
                results.failures.append("\(location): BID fields rebuild as \(rebuilt.hexString)")
            }
            // Internal blocks are never encoded, and start with btype 0x01 (XBLOCK or XXBLOCK) or 0x02
            // (SLBLOCK or SIBLOCK).
            if bid.internal {
                results.internalBlocks += 1
                if cb == 0 || (blockData[0] != 0x01 && blockData[0] != 0x02) {
                    results.failures.append("\(location): internal block has btype \(cb == 0 ? "none" : blockData[0].hexString)")
                }
            }
        }
    }
}
