//
//  EmbeddedMessageTests.swift
//
//
//  Tests for [MS-PST] 2.4.6.2.2: a message attached to another message is a subnode of the
//  attachment, referenced by PidTagAttachDataObject.
//

import XCTest
import MAPI
@testable import PstReader

final class EmbeddedMessageTests: XCTestCase {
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

    /// Returns the first message's chain of embedded messages, outermost first.
    private func embeddedChain(_ message: PstFile.Message) throws -> [PstFile.Message] {
        var chain = [try message.getMessageDetails()]
        while let attachment = try chain.last!.attachments.first?.getAttachmentDetails(),
              let embedded = try attachment.getEmbeddedMessage() {
            chain.append(embedded)
        }

        return chain
    }

    func testEveryEmbeddedAttachmentInTheFixturesOpens() throws {
        var opened = 0
        var nested = 0
        var files = Set<String>()

        func walk(_ message: PstFile.Message, depth: Int, file: String) throws {
            for attachment in message.attachments {
                let details = try attachment.getAttachmentDetails()
                let embedded = try details.getEmbeddedMessage()
                guard details.attachMethod == .embeddedMessage else {
                    XCTAssertNil(embedded, "\(file): a \(String(describing: details.attachMethod)) attachment opened as a message")
                    continue
                }

                let message = try XCTUnwrap(embedded, "\(file): embedded attachment \(attachment.nid) didn't open")
                XCTAssertTrue(message.isEmbedded)
                XCTAssertTrue(message.hasDetails)
                XCTAssertNotNil(message.messageClass, file)
                opened += 1
                if depth > 0 {
                    nested += 1
                }

                files.insert(file)
                try walk(message, depth: depth + 1, file: file)
            }
        }

        for url in try fixtureURLs() {
            let file = url.lastPathComponent
            // Files that aren't PSTs, or are encrypted with a scheme PstReader doesn't support, are
            // covered elsewhere.
            guard let pst = try? PstFile(data: Data(contentsOf: url, options: .mappedIfSafe), password: .ignoreProtection),
                  let root = try? pst.getRootFolder() else {
                continue
            }

            for folder in allFolders(root) {
                for message in try folder.getMessages() {
                    XCTAssertFalse(message.isEmbedded)
                    try walk(try message.getMessageDetails(), depth: 0, file: file)
                }
            }
        }

        // Including each Outlook version's attachments sample and its damaged copy, zero_row_size: an embedded message
        // inside another.
        XCTAssertEqual(165, opened)
        XCTAssertEqual(21, nested)
        XCTAssertEqual(31, files.count)
    }

    func testEmbeddedMessage() throws {
        let pst = try PstFile(data: try getData(name: "submessage"))
        let folder = try XCTUnwrap(allFolders(try pst.getRootFolder()).first { $0.displayName == "submessage" })
        let messages = try folder.getMessages()
        XCTAssertEqual(1, messages.count)

        let chain = try embeddedChain(messages[0])
        XCTAssertEqual(2, chain.count)

        let embedded = chain[1]
        XCTAssertTrue(embedded.isEmbedded)
        XCTAssertEqual("This is an embedded message", embedded.subject)
        XCTAssertEqual("This is the body of an embedded message\r\n\r\n", embedded.body)
        XCTAssertEqual(["Terry Mahaffey"], embedded.recipients.map(\.displayName))
        XCTAssertEqual(0, embedded.attachments.count)
        XCTAssertFalse(embedded.hasAttachments ?? true)
        // An embedded message has no folder of its own; it reports the top-level message's.
        XCTAssertEqual("submessage", embedded.folder?.displayName)
    }

    func testNestedEmbeddedMessages() throws {
        let pst = try PstFile(data: try getData(name: "four_nesting_levels"))
        let folder = try XCTUnwrap(allFolders(try pst.getRootFolder()).first { $0.displayName == "Inbox" })
        let messages = try folder.getMessages()
        XCTAssertEqual(1, messages.count)

        let chain = try embeddedChain(messages[0])
        XCTAssertEqual(["Outermost message", "Middle message", "Innermost message"], chain.map(\.subject))
        XCTAssertEqual([false, true, true], chain.map(\.isEmbedded))
        XCTAssertEqual(["Jane Doe", "John Doe", "Jane Doe"], chain.map { $0.recipients.first?.displayName })
        XCTAssertEqual("This is the middle message layer.\r\n\r\n \r\n\r\n", chain[1].body)

        // The fourth level is a file attached to the innermost message.
        let file = try XCTUnwrap(chain[2].attachments.first).getAttachmentDetails()
        XCTAssertEqual(.byValue, file.attachMethod)
        XCTAssertNil(try file.getEmbeddedMessage())
        XCTAssertEqual("hello.txt", file.attachLongFilename)
        XCTAssertEqual(Data("Hello, world!\r\n".utf8), file.attachDataBinary)
    }
}
