//
//  MessageWithAttachmentsTests.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import Foundation
import MAPI
import PstReader
import XCTest

/// SwiftMAPI's `attachment(contentId:)`, `attachment(url:baseURL:)` and `security`, which PstReader's messages share with
/// MsgReader's, on real PSTs. SwiftMAPI tests the rules themselves.
final class MessageWithAttachmentsTests: XCTestCase {
    private func messages(_ name: String) throws -> [PstFile.Message] {
        let pst = try PstFile(data: try getData(name: name))
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + folder.children.flatMap(folders)
        }

        return try folders(try pst.getRootFolder()).flatMap { try $0.getMessages() }
    }

    /// Every attachment with a Content-ID is the one its "cid:" URL finds, and its Content-ID in any form finds it too.
    func testEveryContentIdFindsItsAttachment() throws {
        var checked = 0
        for message in try messages("test") where message.hasAttachments == true {
            for attachment in message.readableAttachments {
                guard let contentId = attachment.attachContentId, let number = attachment.attachNumber else {
                    continue
                }

                XCTAssertEqual(number, message.attachment(contentId: "cid:\(contentId)")?.attachNumber, contentId)
                XCTAssertEqual(number, message.attachment(contentId: "<\(contentId)>")?.attachNumber, contentId)
                XCTAssertEqual(number, message.attachment(url: "CID:\(contentId.uppercased())")?.attachNumber, contentId)
                checked += 1
            }
        }
        XCTAssertEqual(73, checked)
    }

    /// An HTML body's inline images are its attachments, except those that the file does not store: Outlook keeps only
    /// the images that are new in the message, not those in the replies it quotes.
    func testInlineImagesInHtmlBody() throws {
        let messages = try messages("test").filter { $0.subject == "HTML body" && $0.hasAttachments == true }
        XCTAssertFalse(messages.isEmpty)
        for message in messages {
            let html = try XCTUnwrap(try message.getMessageDetails().htmlBody)
            XCTAssertTrue(html.contains("cid:image001.png@01CC3097.BF0BAC70"))
            XCTAssertTrue(html.contains("cid:image009.png@01CC3097.BF0BAC70"))

            let image = try XCTUnwrap(message.attachment(url: "cid:image001.png@01CC3097.BF0BAC70"))
            XCTAssertEqual("image001.png", image.attachLongFilename)
            XCTAssertEqual(Data([0x89, 0x50, 0x4E, 0x47]), image.attachDataBinary?.prefix(4))
            XCTAssertNil(message.attachment(url: "cid:image009.png@01CC3097.BF0BAC70"))
            XCTAssertNil(message.security)
        }
    }

    /// A message read from a contents table has no attachments until its details are read; `readableAttachments` reads
    /// them, so the lookups work on either.
    func testMessageFromContentsTable() throws {
        let message = try XCTUnwrap(try messages("test").first { $0.subject == "HTML body" && $0.hasAttachments == true })
        XCTAssertFalse(message.hasDetails)
        XCTAssertEqual(3, message.readableAttachments.count)
        XCTAssertEqual(3, try message.getMessageDetails().readableAttachments.count)
        XCTAssertNotNil(message.attachment(contentId: "image002.png@01CC3097.BF0BAC70"))
    }
}
