//
//  CarvingTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI
import XCTest
import PstReader

/// Recovering deleted messages and earlier versions from blocks the BBT doesn't reference, through the public API
/// only. The expected values are what Tools/Outlook97/generate.py had Outlook 97's MSPST32 write.
final class CarvingTests: XCTestCase {
    private func open(_ name: String) throws -> PstFile {
        return try PstFile(data: try getData(name: name))
    }

    /// generate.py's `deleted_details_attachment(i)`.
    private func attachmentData(_ i: Int) -> Data {
        return Data((0..<(i == 3 ? 20_000 : 6_000 + i)).map { UInt8((i * 37 + $0) % 251) })
    }

    /// outlook97_deleted.pst: of the four messages deleted from the Inbox, 1, 3 and 7 survive whole; 5's blocks were
    /// reused. A separate MS-PST parser, in Python, finds the same 13 unreferenced blocks.
    func testDeletedMessages() throws {
        let file = try open("outlook97_deleted")
        let blocks = try file.nodeDatabase.unreferencedBlocks()
        XCTAssertEqual([23872, 24000, 24128, 25024, 26048, 30464, 37376, 37760, 37952, 43456, 48576, 49152, 72704], blocks.map(\.offset))
        XCTAssertEqual([0x24, 0x2C, 0x30, 0xC6, 0x106, 0x7C, 0x108, 0xC8, 0xC0, 0x186, 0x188, 0x100, 0x180], blocks.map(\.bid.rawValue))
        XCTAssertEqual([0xC6, 0x106, 0x186], blocks.filter(\.isInternal).map(\.bid.rawValue))
        XCTAssertTrue(blocks.allSatisfy { $0.listedElsewhere == nil })

        // The BBT doesn't list them, so reading the file as it is never finds them.
        for block in blocks {
            XCTAssertNil(try file.nodeDatabase.block(block.bid))
        }

        let items = try file.recoverDeletedItems()
        XCTAssertEqual(["Kept or deleted 3", "Kept or deleted 1", "Kept or deleted 7"], items.messages.map(\.message.subject))
        for recovered in items.messages {
            XCTAssertEqual(.deleted, recovered.status)
            XCTAssertTrue(recovered.message.isRecovered)
            XCTAssertTrue(recovered.message.hasDetails)
            XCTAssertNil(recovered.message.folder)
            XCTAssertEqual(String(repeating: "x", count: 5000), recovered.message.body)
            XCTAssertEqual(.onlyMatchingTree, recovered.recovered.subnodesFoundBy)
            XCTAssertNil(recovered.message.propertiesError)
        }
        // None of the six messages still in the Inbox is recovered as deleted.
        let inbox = try XCTUnwrap(try file.getRootFolder()["Top of Personal Folders"]?["Inbox"])
        XCTAssertEqual(["Kept or deleted 0", "Kept or deleted 2", "Kept or deleted 4", "Kept or deleted 6", "Kept or deleted 8", "Kept or deleted 9"], try inbox.getMessages().compactMap(\.subject).sorted())
    }

    /// outlook97_deleted_details.pst: messages 1, 3 and 5 deleted, each with its own body, eight recipients and an
    /// attachment. 1 and 3 survive whole, 3's attachment in a data tree of carved blocks. 5's subnode BTree was
    /// reused, so only the values in its PC survive, and it says so.
    func testDeletedMessagesWithRecipientsAndAttachments() throws {
        let items = try open("outlook97_deleted_details").recoverDeletedItems()
        XCTAssertEqual(["Details 1", "Details 3", "Details 5", "Details 5"], items.messages.map(\.message.subject))

        for (recovered, i) in zip(items.messages.prefix(2), [1, 3]) {
            let message = recovered.message
            XCTAssertEqual(.deleted, recovered.status)
            XCTAssertEqual(String(repeating: "Body of message \(i). ", count: 300 + i), message.body)
            XCTAssertNil(message.propertiesError)
            XCTAssertNil(message.recipientsError)
            XCTAssertNil(message.attachmentsError)
            XCTAssertEqual((0..<8).map { "Person \(i).\($0) " + String(repeating: "x", count: 400) }, message.recipients.map(\.displayName))
            XCTAssertEqual((0..<8).map { "person\(i).\($0)@example.com" }, message.recipients.map(\.emailAddress))

            XCTAssertEqual(1, message.attachments.count)
            let attachment = try XCTUnwrap(message.attachments.first).getAttachmentDetails()
            XCTAssertEqual("file\(i).bin", attachment.filename)
            XCTAssertEqual(attachmentData(i), attachment.attachDataBinary)
            var streamed = Data()
            XCTAssertTrue(try attachment.readData { streamed += Data($0) })
            XCTAssertEqual(attachmentData(i), streamed)
        }

        // Message 3's attachment data is a data tree made of carved blocks.
        let carving = items.carving
        let third = try XCTUnwrap(items.messages.dropFirst().first)
        let attachmentNode = try XCTUnwrap(third.recovered.context.subnodes?.entries.first { $0.nid.type == .attachment })
        let attachmentContext = try PropertyContext.read(carving.nodeDatabase, nid: attachmentNode.nid, in: third.recovered.context.subnodes)
        let dataNode = try XCTUnwrap(attachmentContext.subnodes?.entries.first)
        let tree = try carving.nodeDatabase.dataTree(dataNode.dataBid)
        XCTAssertEqual(20_000, tree.lcbTotal)
        XCTAssertGreaterThan(tree.dataBlocks.count, 1)
        XCTAssertTrue((tree.internalBlocks + tree.dataBlocks).allSatisfy { block in carving.blocks.contains { $0.bid == block.bid } })

        for recovered in items.messages.suffix(2) {
            XCTAssertEqual(.deleted, recovered.status)
            XCTAssertNil(recovered.recovered.subnodeBid)
            XCTAssertNil(recovered.message.body)
            XCTAssertEqual(.subnodeTreeNotFound, recovered.message.propertiesError as? PstReadError)
            XCTAssertEqual(.subnodeTreeNotFound, recovered.message.recipientsError as? PstReadError)
            XCTAssertEqual(.subnodeTreeNotFound, recovered.message.attachmentsError as? PstReadError)
            XCTAssertTrue(recovered.message.recipients.isEmpty)
        }
        // Both are versions of the same message.
        let searchKeys = items.messages.suffix(2).map { try? $0.message.properties.getProperty(id: PropertyId.tagSearchKey.rawValue) as? Data }
        XCTAssertNotNil(searchKeys[0])
        XCTAssertEqual(searchKeys[0], searchKeys[1])

        // Message 5's attachment survives, but not the subnode BTree that tied it to the message, so it's recovered
        // on its own. 1's and 3's are read through their messages, and not listed again.
        XCTAssertEqual(1, items.attachments.count)
        let attachment = try XCTUnwrap(items.attachments.first)
        XCTAssertEqual("file5.bin", try attachment.properties.getProperty(id: PropertyId.tagAttachFilename.rawValue) as? String)
        XCTAssertEqual(.unknown, attachment.status)
    }

    /// outlook97_attachments.pst: an earlier version of the Inbox's PC is left behind, and the NBT entry still in an
    /// unused slot says whose it was.
    func testEarlierVersionOfAFolder() throws {
        let items = try open("outlook97_attachments").recoverDeletedItems()
        XCTAssertTrue(items.messages.isEmpty)
        let inbox = try XCTUnwrap(items.folders.first { (try? $0.properties.getProperty(id: PropertyId.tagDisplayName.rawValue)) as? String == "Inbox" })
        XCTAssertEqual(.earlierVersion(of: NID(rawValue: 0x8082)), inbox.status)
        XCTAssertEqual(NID(rawValue: 0x8082), inbox.recovered.nodeEntry?.nid)
    }

    /// Carving every sample: it never fails, finds only blocks the BBT doesn't list, and each block it finds is whole.
    func testEverySample() throws {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil))
        let urls = enumerator.compactMap { $0 as? URL }.filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
        var files = 0
        var blocks = 0
        var messages = 0
        for url in urls {
            guard let file = try? PstFile(data: Data(contentsOf: url, options: .mappedIfSafe), password: .ignoreProtection) else {
                continue
            }
            files += 1
            let listed = Set(try file.nodeDatabase.blocks().map(\.offset))
            let items = try file.recoverDeletedItems()
            for block in items.carving.blocks {
                XCTAssertFalse(listed.contains(block.offset), "\(url.lastPathComponent) \(block)")
                XCTAssertEqual(Int(block.trailer.bb), block.size)
                XCTAssertEqual(block.inflatedSize, try items.carving.nodeDatabase.data(of: block).count, "\(url.lastPathComponent) \(block)")
            }
            blocks += items.carving.blocks.count
            messages += items.messages.count
        }
        XCTAssertGreaterThan(files, 60)
        print("Carved \(blocks) blocks and recovered \(messages) messages in \(files) files")
    }
}
