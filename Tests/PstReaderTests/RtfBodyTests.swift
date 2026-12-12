//
//  RtfBodyTests.swift
//
//
//  Tests for RTF bodies: PidTagRtfCompressed, decompressed with [MS-OXRTFCP].
//

import XCTest
import MAPI
@testable import PstReader

final class RtfBodyTests: XCTestCase {
    private func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        [folder] + folder.children.flatMap(allFolders)
    }

    private func fixtureURLs() throws -> [URL] {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }
            .filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.path < $1.path }
    }

    private func message(file: String, folder: String, subject: String) throws -> PstFile.Message {
        let pst = try PstFile(data: try getData(name: file), password: .ignoreProtection)
        let folder = try XCTUnwrap(allFolders(try pst.getRootFolder()).first { $0.displayName == folder })
        return try XCTUnwrap(try folder.getMessages().first { $0.subject == subject }).getMessageDetails()
    }

    func testEveryRtfBodyInTheFixturesDecompresses() throws {
        var bodies = 0
        var rtfOnly = 0
        var files = Set<String>()
        for url in try fixtureURLs() {
            let file = url.lastPathComponent
            guard let pst = try? PstFile(data: Data(contentsOf: url, options: .mappedIfSafe), password: .ignoreProtection),
                  let root = try? pst.getRootFolder() else {
                continue
            }

            for folder in allFolders(root) {
                for message in try folder.getMessages() {
                    let message = try message.getMessageDetails()
                    guard message.rtfCompressed != nil else {
                        XCTAssertNil(try message.getBodyRtf())
                        XCTAssertNil(message.bodyRtfString)
                        continue
                    }

                    // This throws if the CRC doesn't match or the data is truncated.
                    let rtf = try XCTUnwrap(try message.getBodyRtf(), file)
                    XCTAssertEqual(Data("{\\rtf1".utf8), rtf.prefix(6), file)
                    // What bodyRtfString returns, without decompressing the body a second time.
                    XCTAssertNotNil(RtfBody.string([UInt8](rtf)), file)
                    bodies += 1
                    files.insert(file)
                    if message.body == nil && message.bodyHtml == nil {
                        rtfOnly += 1
                    }
                }
            }
        }

        XCTAssertEqual(1282, bodies)
        XCTAssertEqual(27, files.count)
        // Messages with no plain text or HTML body: RTF is the only body they have.
        XCTAssertEqual(182, rtfOnly)
    }

    func testCompressedRtfOnlyBody() throws {
        let message = try message(file: "pstreadertests@outlook.com.ost", folder: "United States holidays", subject: "Labor Day")
        XCTAssertNil(message.body)
        XCTAssertNil(message.bodyHtml)
        XCTAssertEqual("{\\rtf1\\ansi\\fbidis\\ansicpg1252\\deff0\\deftab720\\fromtext{\\fonttbl{\\f0\\fswiss\\fcharset0 Times New Roman;}{\\f1\\fswiss\\fcharset2\r\nSymbol;}}\r\n{\\colortbl;\\red192\\green192\\blue192;}\r\n{\\*\\generator Microsoft Exchange Server;}\r\n{\\*\\formatConverter converted from text;}\r\n\\viewkind5\\viewscale100\r\n{\\*\\bkmkstart BM_BEGIN}\\pard\\plain\\f0}\r\n", message.bodyRtfString)
    }

    func testUncompressedRtfBody() throws {
        // Stored with COMPTYPE "MELA" (uncompressed), in code page 936.
        let message = try message(file: "passwordprotectedPST", folder: "Deleted Items", subject: "采购成本为何居高不下呢？")
        let rtf = try XCTUnwrap(message.bodyRtfString)
        XCTAssertTrue(rtf.hasPrefix("{\\rtf1\\ansi\\fbidis\\ansicpg936\\deff0"))
        // The Chinese text is escaped (\'hh), as RTF requires; turning it into text is up to an RTF reader.
        XCTAssertTrue(rtf.contains("*\\'CF\\'EA*\\'CF\\'B8*"))
        XCTAssertEqual("*详*细*内*容*请*查*阅*附*件*", message.body?.split(separator: "\r\n")[1])
    }

    func testRtfCodePage() {
        func bytes(_ s: String, _ extra: [UInt8]) -> [UInt8] { Array(s.utf8) + extra }
        XCTAssertEqual(1251, RtfBody.ansiCodePage(bytes("{\\rtf1\\ANSI\\ansicpg1251\\fromhtml1 ", [])))
        XCTAssertNil(RtfBody.ansiCodePage(bytes("{\\rtf1\\ansi\\deff0 ", [])))

        // Raw 8-bit bytes are decoded with the document's code page, or Windows-1252 if it has none.
        XCTAssertEqual("{\\rtf1\\ansi\\ansicpg1251 \u{430}}", RtfBody.string(bytes("{\\rtf1\\ansi\\ansicpg1251 ", [0xE0, 0x7D])))
        XCTAssertEqual("{\\rtf1\\ansi \u{E0}}", RtfBody.string(bytes("{\\rtf1\\ansi ", [0xE0, 0x7D])))
    }
}
