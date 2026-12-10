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
    /// still at bidData, so PidTagAttachDataObject must not come back empty.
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
        let data = try XCTUnwrap(embedded.first?.attachDataObject)
        XCTAssertGreaterThan(data.count, 4)
        // The object data is a Message object PC: an HN with bSig 0xEC and bClientSig bTypePC (0xBC).
        XCTAssertEqual(0xEC, data[data.startIndex + 2])
        XCTAssertEqual(0xBC, data[data.startIndex + 3])
    }

    /// [MS-PST] 2.3.4.3.1: ANSI TCROWID records are 6 bytes. Every row must be returned.
    func testAnsiContentsTableReturnsEveryRow() throws {
        let pst = try PstFile(data: try getData(name: "97_outlook_pass12345"))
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

    /// [MS-PST] 5.2: the cyclic key's upper 16 bits feed the salt, so a BID above 0xFFFF must
    /// round-trip only with its full lower DWORD.
    func testCyclicEncodingUsesFullDword() throws {
        let plain: [UInt8] = Array("The quick brown fox".utf8)
        var buffer = plain
        try Crypto.decrypt(buffer: &buffer, method: .cyclic, key: 0x0001_0004, offset: 0, count: buffer.count)
        var truncated = buffer
        try Crypto.decrypt(buffer: &truncated, method: .cyclic, key: 0x0000_0004, offset: 0, count: truncated.count)
        XCTAssertNotEqual(plain, truncated)
        try Crypto.decrypt(buffer: &buffer, method: .cyclic, key: 0x0001_0004, offset: 0, count: buffer.count)
        XCTAssertEqual(plain, buffer)
    }
}
