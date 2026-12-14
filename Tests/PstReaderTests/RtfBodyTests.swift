//
//  RtfBodyTests.swift
//
//
//  Tests for RTF bodies: PidTagRtfCompressed, decompressed with [MS-OXRTFCP].
//

import XCTest
import MAPI
@testable import PstReader

/// A message read as if it had no PidTagBody, so SwiftMAPI's textBody reads the RTF body.
private struct WithoutPlainText: MessageStorage {
    let message: PstFile.Message

    func getProperty<T>(id: UInt16) -> T? {
        return id == PropertyId.tagBody.rawValue ? nil : message.getProperty(id: id)
    }

    func getProperty<T>(name: NamedProperty) -> T? {
        return message.getProperty(name: name)
    }
}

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
                        XCTAssertNil(message.rtfBody)
                        continue
                    }

                    // rtfBody is nil if the CRC doesn't match or the data is truncated.
                    let rtf = try XCTUnwrap(message.rtfBody, file)
                    XCTAssertEqual(Data("{\\rtf1".utf8), rtf.prefix(6), file)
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
        XCTAssertEqual("{\\rtf1\\ansi\\fbidis\\ansicpg1252\\deff0\\deftab720\\fromtext{\\fonttbl{\\f0\\fswiss\\fcharset0 Times New Roman;}{\\f1\\fswiss\\fcharset2\r\nSymbol;}}\r\n{\\colortbl;\\red192\\green192\\blue192;}\r\n{\\*\\generator Microsoft Exchange Server;}\r\n{\\*\\formatConverter converted from text;}\r\n\\viewkind5\\viewscale100\r\n{\\*\\bkmkstart BM_BEGIN}\\pard\\plain\\f0}\r\n", message.rtfBody.map { String(decoding: $0, as: UTF8.self) })
        // Made from plain text, which is empty: Exchange's body for a calendar item without notes.
        XCTAssertEqual(.text, message.rtfEncapsulation)
        XCTAssertEqual("", message.textBody)
        XCTAssertEqual(.rtf, message.bestBodyFormat)
        XCTAssertEqual(.text(""), message.bestBody)
    }

    func testUncompressedRtfBody() throws {
        // Stored with COMPTYPE "MELA" (uncompressed), in code page 936.
        let message = try message(file: "passwordprotectedPST", folder: "Deleted Items", subject: "采购成本为何居高不下呢？")
        let rtf = String(decoding: try XCTUnwrap(message.rtfBody), as: UTF8.self)
        XCTAssertTrue(rtf.hasPrefix("{\\rtf1\\ansi\\fbidis\\ansicpg936\\deff0"))
        // The Chinese text is escaped (\'hh), as RTF requires, and decoded with code page 936 when the text is extracted.
        XCTAssertTrue(rtf.contains("*\\'CF\\'EA*\\'CF\\'B8*"))
        XCTAssertEqual("*详*细*内*容*请*查*阅*附*件*", message.body?.split(separator: "\r\n")[1])
        XCTAssertEqual(.text, message.rtfEncapsulation)
        // The same text from the RTF body, when the message is read without PidTagBody.
        let fromRtf = try XCTUnwrap(WithoutPlainText(message: message).textBody)
        XCTAssertEqual("*详*细*内*容*请*查*阅*附*件*", fromRtf.split(separator: "\r\n")[1])
    }
}
