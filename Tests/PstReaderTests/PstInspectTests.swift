//
//  PstInspectTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import XCTest
import MAPI
import PstInspectCore
import PstReader
@testable import PstReader

/// `pstinspect`, run as a library: each command's text and JSON on Outlook 97's samples, whose contents are known,
/// checked against PstReader's own API.
final class PstInspectTests: XCTestCase {
    private struct Run {
        let status: PstInspect.Status
        let output: String
        let error: String

        func json() throws -> [String: Any] {
            let object = try JSONSerialization.jsonObject(with: Data(output.utf8))
            return try XCTUnwrap(object as? [String: Any], output)
        }
    }

    private func run(_ arguments: String...) -> Run {
        var output = ""
        var error = ""
        let status = PstInspect.run(arguments, output: { output += $0 }, error: { error += $0 })
        return Run(status: status, output: output, error: error)
    }

    private func path(_ name: String) throws -> String {
        return try getURL(name: name).path
    }

    /// A copy of a sample with one byte changed, and its CRCs left as they were.
    private func damaged(_ name: String, at offset: Int) throws -> String {
        // A mapped Data can't be changed in place, so change a copy of its bytes.
        var bytes = [UInt8](try getData(name: name))
        bytes[offset] ^= 0xFF
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pstinspect-\(UUID().uuidString).pst")
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    /// A copy of the sample `name` with `new` written into block `bid`'s data at `offset`, and the block's CRC
    /// recomputed. The file must be an unencrypted ANSI one.
    private func patched(_ name: String, block bid: UInt64, at offset: Int, _ new: [UInt8]) throws -> String {
        var bytes = [UInt8](try getData(name: name))
        let pst = try PstFile(data: Data(bytes))
        XCTAssertEqual(pst.nodeDatabase.type, .ansi)
        let block = try XCTUnwrap(try pst.nodeDatabase.block(BID(rawValue: bid, type: .ansi)))
        let start = Int(block.offset)
        bytes.replaceSubrange(start + offset ..< start + offset + new.count, with: new)
        // An ANSI BLOCKTRAILER is cb (2), wSig (2), bid (4), dwCRC (4), at the end of the block's 64-byte units.
        let trailer = start + (block.size + 12 + 63) / 64 * 64 - 12
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        bytes.replaceSubrange(trailer + 8 ..< trailer + 12, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pstinspect-\(UUID().uuidString).pst")
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    private var details: String {
        return (try? path("outlook97_deleted_details")) ?? ""
    }

    func testArgumentsItDoesntUnderstand() throws {
        for arguments in [[], ["info"], ["frobnicate", details], ["info", details, "--frobnicate"], ["messages", details],
                          ["message", details, "0xZZ"], ["nodes", details, "--limit"], ["nodes", details, "--limit", "-1"]] {
            var error = ""
            XCTAssertEqual(.usage, PstInspect.run(arguments, output: { _ in }, error: { error += $0 }), "\(arguments)")
            XCTAssertTrue(error.contains("Usage: pstinspect"), "\(arguments)")
        }
        let help = run("--help")
        XCTAssertEqual(.success, help.status)
        XCTAssertTrue(help.output.hasPrefix("Usage: pstinspect"))
    }

    func testMissingFileAndNode() throws {
        let missing = run("info", "/no/such/file.pst")
        XCTAssertEqual(.failure, missing.status)
        XCTAssertEqual("pstinspect: there's no file at /no/such/file.pst\n", missing.error)
        XCTAssertEqual("", missing.output)

        // A web page saved with a .pst name, as albert_meyers_000.pst was until the real file replaced it.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pstinspect-\(UUID().uuidString).pst")
        try Data("<!DOCTYPE HTML PUBLIC \"-//IETF//DTD HTML 2.0//EN\">\n".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let notPst = url.path
        for command in ["info", "check"] {
            let result = run(command, notPst)
            XCTAssertEqual(.failure, result.status)
            XCTAssertEqual("pstinspect: the file isn't a PST or OST: it doesn't start with !BDN\n", result.error)
        }

        let node = run("properties", details, "0x7FFFFFE1")
        XCTAssertEqual(.failure, node.status)
        XCTAssertEqual("pstinspect: there's no node 0x7FFFFFE1 in the NBT\n", node.error)

        let subnode = run("properties", details, "0x200024/0x7FE1")
        XCTAssertEqual("pstinspect: node 0x200024 has no subnode 0x7FE1\n", subnode.error)

        // The folder's own node is a property context, not a table.
        let table = run("table", details, "0x8082")
        XCTAssertEqual(.failure, table.status)
        XCTAssertTrue(table.error.hasPrefix("pstinspect: node 0x8082 has no table context that can be read: "), table.error)
    }

    func testInfo() throws {
        let text = run("info", details)
        XCTAssertEqual(.success, text.status)
        XCTAssertTrue(text.output.hasPrefix("""
        type: ansi
        ost: false
        encryption: none
        passwordProtected: false
        displayName: Personal Folders
        fileSize: 196608
        nodes: 53
        blocks: 80
        header:
          wVer: 14

        """), text.output)

        let json = try run("info", details, "--json").json()
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_deleted_details"))
        XCTAssertEqual(try pst.nodeDatabase.nodes().count, json["nodes"] as? Int)
        XCTAssertEqual(try pst.nodeDatabase.blocks().count, json["blocks"] as? Int)
        let header = try XCTUnwrap(json["header"] as? [String: Any])
        XCTAssertEqual("0x\(String(pst.nodeDatabase.header.root.BREFNBT.bid.rawValue, radix: 16, uppercase: true))",
                       (header["nbtRoot"] as? [String: Any])?["bid"] as? String)
    }

    func testPassword() throws {
        let file = try path("outlook97_password")
        let required = run("info", file)
        XCTAssertEqual(.failure, required.status)
        XCTAssertEqual("pstinspect: the file has a password: give it with --password, or open it anyway with --ignore-password\n", required.error)
        XCTAssertEqual("pstinspect: that isn't the file's password\n", run("info", file, "--password", "cafe").error)

        for arguments in [["--password", "café"], ["--ignore-password"]] {
            let json = try run(["info", file, "--json"] + arguments).json()
            XCTAssertEqual(true, json["passwordProtected"] as? Bool)
        }
    }

    private func run(_ arguments: [String]) -> Run {
        var output = ""
        var error = ""
        let status = PstInspect.run(arguments, output: { output += $0 }, error: { error += $0 })
        return Run(status: status, output: output, error: error)
    }

    func testFoldersAndMessages() throws {
        let folders = try run("folders", details, "--json").json()
        let top = try XCTUnwrap((folders["subfolders"] as? [[String: Any]])?.first { $0["name"] as? String == "Top of Personal Folders" })
        let inbox = try XCTUnwrap((top["subfolders"] as? [[String: Any]])?.first { $0["name"] as? String == "Inbox" })
        XCTAssertEqual("0x8082", inbox["nid"] as? String)
        XCTAssertEqual(4, inbox["messages"] as? Int)

        let messages = try run("messages", details, "0x8082", "--json").json()
        XCTAssertEqual(4, messages["count"] as? Int)
        let listed = try XCTUnwrap(messages["messages"] as? [[String: Any]])
        XCTAssertEqual(["Details 0", "Details 2", "Details 4", "After the change"], listed.map { $0["subject"] as? String })
        XCTAssertEqual(["0x200024", "0x200064", "0x2000A4", "0x2000E4"], listed.map { $0["nid"] as? String })

        let limited = try run("messages", details, "0x8082", "--json", "--limit", "1").json()
        XCTAssertEqual(4, limited["count"] as? Int)
        XCTAssertEqual(1, (limited["messages"] as? [Any])?.count)
        XCTAssertEqual(0, (try run("messages", details, "0x8082", "--json", "--associated").json()["count"] as? Int))
    }

    func testMessage() throws {
        let message = try run("message", details, "0x200024", "--json").json()
        XCTAssertEqual("0x8082", message["folder"] as? String)
        let properties = try XCTUnwrap(message["properties"] as? [[String: Any]])
        let subject = try XCTUnwrap(properties.first { $0["id"] as? String == "0x37" })
        XCTAssertEqual("tagSubject", subject["name"] as? String)
        XCTAssertEqual("Details 0", subject["value"] as? String)
        XCTAssertEqual(true, properties.first { $0["name"] as? String == "tagHasAttachments" }?["value"] as? Bool)

        // The best body, as SwiftMAPI's bestBody gives it.
        let body = try XCTUnwrap(message["body"] as? [String: Any])
        let pst = try PstFile(contentsOf: URL(fileURLWithPath: details), password: .ignoreProtection)
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] { [folder] + folder.children.flatMap(folders) }
        let listed = try XCTUnwrap(folders(try pst.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.first { $0.nid.rawValue == 0x200024 })
        let expected = try XCTUnwrap(try listed.getMessageDetails().bestBody)
        switch expected {
        case .html(let html):
            XCTAssertEqual("html", body["format"] as? String)
            XCTAssertEqual(html, body["content"] as? String)
        case .text(let text):
            XCTAssertEqual("text", body["format"] as? String)
            XCTAssertEqual(text, body["content"] as? String)
        case .rtf:
            XCTAssertEqual("rtf", body["format"] as? String)
        }

        let recipients = try XCTUnwrap(message["recipients"] as? [[String: Any]])
        XCTAssertEqual(8, recipients.count)
        XCTAssertEqual("person0.0@example.com", recipients.first?["address"] as? String)
        XCTAssertEqual("SMTP", recipients.first?["addressType"] as? String)

        let attachments = try XCTUnwrap(message["attachments"] as? [[String: Any]])
        XCTAssertEqual(1, attachments.count)
        XCTAssertEqual("0x8025", attachments.first?["nid"] as? String)
        XCTAssertEqual("file0.bin", attachments.first?["filename"] as? String)
        XCTAssertEqual(6030, attachments.first?["size"] as? Int)

        // In text, a long value is shortened unless --full is given; JSON always has it whole.
        let displayTo = try XCTUnwrap(properties.first { $0["name"] as? String == "tagDisplayTo" }?["value"] as? String)
        XCTAssertGreaterThan(displayTo.count, 300)
        let text = run("message", details, "0x200024").output
        XCTAssertTrue(text.contains("    value: " + displayTo.prefix(300) + "… (\(displayTo.count) characters)\n"))
        XCTAssertTrue(run("message", details, "0x200024", "--full").output.contains("    value: " + displayTo + "\n"))

        let notMessage = run("message", details, "0x8082")
        XCTAssertEqual(.failure, notMessage.status)
        XCTAssertEqual("pstinspect: node 0x8082 is a normalFolder node, not a message\n", notMessage.error)
    }

    func testSaveAttachment() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pstinspect-\(UUID().uuidString).bin")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let saved = try run("save-attachment", details, "0x200024", "0x8025", "--output", url.path, "--json").json()
        XCTAssertEqual(6000, saved["bytes"] as? Int)

        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_deleted_details"))
        let inbox = try pst.getFolder(nid: NID(rawValue: 0x8082))
        let message = try XCTUnwrap(try inbox.messages().first { $0.nid.rawValue == 0x200024 }).getMessageDetails()
        let attachment = try message.attachments[0].getAttachmentDetails()
        XCTAssertEqual(attachment.attachDataBinary, try Data(contentsOf: url))

        XCTAssertEqual(.usage, run("save-attachment", details, "0x200024", "0x8025").status)
        XCTAssertEqual("pstinspect: message 0x200024 has no attachment 0x8045\n",
                       run("save-attachment", details, "0x200024", "0x8045", "--output", url.path).error)
    }

    func testCarve() throws {
        let carve = try run("carve", details, "--json").json()
        let messages = try XCTUnwrap(carve["messages"] as? [[String: Any]])
        XCTAssertEqual(["Details 1", "Details 3", "Details 5", "Details 5"], messages.map { $0["subject"] as? String })
        XCTAssertEqual(["deleted"], Set(messages.map { $0["status"] as? String ?? "" }).sorted())
        XCTAssertEqual(["free"], Set(messages.map { $0["space"] as? String ?? "" }).sorted())
        XCTAssertEqual([8, 8, 0, 0], messages.map { $0["recipients"] as? Int })

        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_deleted_details"))
        let items = try pst.recoverDeletedItems()
        XCTAssertEqual(items.messages.map { "0x" + String($0.recovered.block.bid.rawValue, radix: 16, uppercase: true) },
                       messages.map { $0["block"] as? String })
        XCTAssertEqual(items.carving.blocks.count, carve["carvedBlocks"] as? Int)
        let attachments = try XCTUnwrap(carve["attachments"] as? [[String: Any]])
        XCTAssertEqual(["file5.bin"], attachments.map { $0["name"] as? String })
    }

    func testCheck() throws {
        let valid = run("check", details)
        XCTAssertEqual(.success, valid.status)
        XCTAssertEqual("valid: true\ncount: 0\nproblems: []\n", valid.output)

        // Change a byte of the attachment's PC (block 0xEC, at 40256) without its CRC.
        let file = try damaged("outlook97_deleted_details", at: 40256 + 10)
        let damaged = run("check", file, "--json")
        XCTAssertEqual(.problemsFound, damaged.status)
        let json = try damaged.json()
        XCTAssertEqual(false, json["valid"] as? Bool)
        let problems = try XCTUnwrap(json["problems"] as? [[String: Any]])
        XCTAssertEqual(try FileCheck(contentsOf: URL(fileURLWithPath: file)).problems.count, problems.count)
        XCTAssertTrue(problems.contains { $0["location"] as? String == "block 0xEC" }, "\(problems)")
    }

    func testRecoverListsWhatItReadPast() throws {
        // Change a byte of message 0x200024's PC (block 0xFC) without its CRC: reading the message fails, and in
        // recovery it's read anyway, and the report says so.
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_deleted_details"))
        let block = try XCTUnwrap(try pst.nodeDatabase.block(BID(rawValue: 0xFC, type: .ansi)))
        let file = try damaged("outlook97_deleted_details", at: Int(block.offset) + 40)

        let strict = run("message", file, "0x200024")
        XCTAssertEqual(.failure, strict.status)
        let recovered = try run("message", file, "0x200024", "--recover", "--json").json()
        let problems = try XCTUnwrap(recovered["readProblems"] as? [String])
        XCTAssertFalse(problems.isEmpty)
        XCTAssertNil(try run("message", details, "0x200024", "--recover", "--json").json()["readProblems"])
    }

    func testProperties() throws {
        let json = try run("properties", details, "0x200024/0x8025", "--json").json()
        let properties = try XCTUnwrap(json["properties"] as? [[String: Any]])

        let size = try XCTUnwrap(properties.first { $0["id"] as? String == "0xE20" })
        XCTAssertEqual("tagAttachSize", size["name"] as? String)
        XCTAssertEqual("integer32", size["type"] as? String)
        XCTAssertEqual(6030, size["value"] as? Int)
        let sizeLocation = try XCTUnwrap(size["location"] as? [String: Any])
        XCTAssertEqual("in the record", sizeLocation["storage"] as? String)
        XCTAssertEqual(["block 0xEC bytes 24..<28 (file 40280..<40284)"], sizeLocation["bytes"] as? [String])

        let data = try XCTUnwrap(properties.first { $0["id"] as? String == "0x3701" })
        let dataLocation = try XCTUnwrap(data["location"] as? [String: Any])
        XCTAssertEqual("subnode 0x815F", dataLocation["storage"] as? String)
        XCTAssertEqual(6000, dataLocation["size"] as? Int)
        XCTAssertEqual(12000, (data["value"] as? String)?.count)

        let filename = try XCTUnwrap(properties.first { $0["id"] as? String == "0x3704" })
        XCTAssertEqual("file0.bin", filename["value"] as? String)
        XCTAssertEqual("heap allocation 0x60", (filename["location"] as? [String: Any])?["storage"] as? String)
    }

    func testTableHeapAndNode() throws {
        let table = try run("table", details, "0x200024/0x692", "--json").json()
        XCTAssertEqual(8, table["rowCount"] as? Int)
        let columns = try XCTUnwrap(table["columns"] as? [[String: Any]])
        XCTAssertTrue(columns.contains { $0["name"] as? String == "tagEmailAddress" })
        let rows = try XCTUnwrap(table["rows"] as? [[String: Any]])
        XCTAssertEqual("person0.0@example.com", (rows.first?["cells"] as? [String: Any])?["tagEmailAddress"] as? String)

        let heap = try run("heap", details, "0x200024", "--json").json()
        XCTAssertEqual("pc", heap["clientSignature"] as? String)
        XCTAssertEqual("0x20", heap["userRoot"] as? String)

        let node = try run("node", details, "0x200024", "--json").json()
        let entry = try XCTUnwrap(node["entry"] as? [String: Any])
        XCTAssertEqual("normalMessage", entry["type"] as? String)
        XCTAssertEqual("0x8082", entry["parent"] as? String)
        let subnodes = try XCTUnwrap(node["subnodes"] as? [[String: Any]])
        XCTAssertEqual(["0x671", "0x692", "0x8025", "0x803F", "0x817F"], subnodes.map { $0["nid"] as? String })
    }

    func testBlock() throws {
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_encryption_compressible"))
        let nodeDatabase = pst.nodeDatabase
        // A data block of an encoded file, so the bytes as stored aren't the decoded data.
        let block = try XCTUnwrap(try nodeDatabase.blocks().first { !$0.isInternal && $0.size > 32 })
        let file = try path("outlook97_encryption_compressible")
        let bid = "0x" + String(block.bid.rawValue, radix: 16, uppercase: true)

        let json = try run("block", file, bid, "--json").json()
        XCTAssertEqual(true, json["trailerMatches"] as? Bool)
        XCTAssertEqual(block.size, json["size"] as? Int)
        let decoded = try nodeDatabase.data(of: block)
        let stored = try nodeDatabase.storedData(of: block)
        XCTAssertNotEqual(decoded, stored)
        XCTAssertEqual(hex(decoded), json["data"] as? String)
        XCTAssertEqual(hex(stored), try run("block", file, bid, "--stored", "--json").json()["storedData"] as? String)

        let text = run("block", file, bid).output
        let firstLine = decoded.prefix(16).map { String(format: "%02x", $0) }
        XCTAssertTrue(text.contains("  00000000  " + firstLine[0..<8].joined(separator: " ") + "  " + firstLine[8..<16].joined(separator: " ") + " |"), text)

        XCTAssertEqual("pstinspect: there's no block 0xFFFF0 in the BBT\n", run("block", file, "0xFFFF0").error)
    }

    private func hex(_ data: Data) -> String {
        return data.map { String(format: "%02X", $0) }.joined()
    }

    func testListings() throws {
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_deleted_details"))
        let nodeDatabase = pst.nodeDatabase

        let nodes = try run("nodes", details, "--json").json()
        XCTAssertEqual(try nodeDatabase.nodes().map { "0x" + String($0.nid.rawValue, radix: 16, uppercase: true) },
                       (nodes["nodes"] as? [[String: Any]])?.map { $0["nid"] as? String })

        let blocks = try run("blocks", details, "--json", "--limit", "5").json()
        XCTAssertEqual(try nodeDatabase.blocks().count, blocks["count"] as? Int)
        XCTAssertEqual(try nodeDatabase.blocks().prefix(5).map { Int($0.offset) },
                       (blocks["blocks"] as? [[String: Any]])?.map { $0["offset"] as? Int })

        let pages = try run("pages", details, "--json").json()
        XCTAssertEqual(try nodeDatabase.nodeBTreePages().map { Int($0.offset) },
                       (pages["nbt"] as? [[String: Any]])?.map { $0["offset"] as? Int })
        XCTAssertEqual(try nodeDatabase.blockBTreePages().map { Int($0.offset) },
                       (pages["bbt"] as? [[String: Any]])?.map { $0["offset"] as? Int })

        let maps = try run("maps", details, "--json").json()
        XCTAssertEqual(true, maps["valid"] as? Bool)
        let amaps = try XCTUnwrap(maps["amaps"] as? [[String: Any]])
        XCTAssertEqual(try nodeDatabase.allocationMaps().allocationMaps.map(\.freeUnits), amaps.map { $0["freeUnits"] as? Int })
    }

    func testNames() throws {
        let file = try path("outlook97_named_properties")
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_named_properties"))
        let map = try pst.namedPropertyMap()
        XCTAssertFalse(map.entries.isEmpty)

        let json = try run("names", file, "--json").json()
        let entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        XCTAssertEqual(map.entries.count, entries.count)
        for (entry, reported) in zip(map.entries, entries) {
            XCTAssertEqual("0x" + String(entry.id, radix: 16, uppercase: true), reported["id"] as? String)
            XCTAssertEqual(entry.name?.guid.description, reported["guid"] as? String)
            XCTAssertEqual(entry.name?.name, reported["name"] as? String)
            XCTAssertEqual(entry.name?.lid.map { "0x" + String($0, radix: 16, uppercase: true) }, reported["lid"] as? String)
        }

        // A named property's name is its GUID and name or LID, in every listing of properties.
        let id = try XCTUnwrap(map.entries.first { $0.name?.name != nil }?.id)
        let named = map.name(of: id)?.description
        XCTAssertNotNil(named)
    }

    /// The whole file: the message store, the folder tree, and each message with its recipients, attachments and
    /// embedded messages, each with all of its properties.
    func testDump() throws {
        let dump = try run("dump", try path("outlook97_attachments"), "--json").json()
        let store = try XCTUnwrap(dump["store"] as? [[String: Any]])
        XCTAssertEqual(nil, store.first { $0["id"] as? String == "0xFF9" }?["calculated"] as? Bool)
        XCTAssertEqual(true, store.first { $0["id"] as? String == "0xFF8" }?["calculated"] as? Bool)

        let root = try XCTUnwrap(dump["root"] as? [String: Any])
        XCTAssertEqual("0x122", root["nid"] as? String)
        func subfolder(_ folder: [String: Any], _ nid: String) throws -> [String: Any] {
            return try XCTUnwrap((folder["subfolders"] as? [[String: Any]])?.first { $0["nid"] as? String == nid })
        }
        let inbox = try subfolder(try subfolder(root, "0x8022"), "0x8082")
        let message = try XCTUnwrap((inbox["messages"] as? [[String: Any]])?.first { $0["nid"] as? String == "0x200024" })
        let attachments = try XCTUnwrap(message["attachments"] as? [[String: Any]])
        XCTAssertEqual(["0x8025", "0x8045", "0x8065"], attachments.map { $0["nid"] as? String })

        let embedded = try XCTUnwrap(attachments.last?["embedded"] as? [String: Any])
        XCTAssertEqual("0x200044", embedded["nid"] as? String)
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_attachments"))
        let top = try XCTUnwrap(try pst.getRootFolder().children.first { $0.nid.rawValue == 0x8022 })
        let listed = try XCTUnwrap(try top.children.first { $0.nid.rawValue == 0x8082 }?.getMessages().first { $0.nid.rawValue == 0x200024 })
        let expected = try XCTUnwrap(try listed.getMessageDetails().attachments.last?.getAttachmentDetails().getEmbeddedMessage())
        let subject = try XCTUnwrap((embedded["properties"] as? [[String: Any]])?.first { $0["id"] as? String == "0x37" })
        XCTAssertNotNil(subject["value"] as? String)
        XCTAssertEqual(try expected.properties.getProperty(id: 0x0037) as? String, subject["value"] as? String)
    }

    /// Top of Personal Folders' hierarchy table (block 0x1AC in outlook97_attachments) has 22-byte rows from 114
    /// bytes in, each starting with its dwRowID. With the Inbox row's (the second) set to 0x8022, the folder
    /// lists itself, so its tree has no end. The folder reports and the dump stop at a folder already on the path.
    func testFolderThatListsItself() throws {
        let file = try patched("outlook97_attachments", block: 0x1AC, at: 136, [0x22, 0x80, 0x00, 0x00])
        let pst = try PstFile(contentsOf: URL(fileURLWithPath: file))
        let folder = try XCTUnwrap(try pst.getRootFolder().children.first { $0.nid.rawValue == 0x8022 })
        XCTAssertTrue(folder.children.contains { $0.nid.rawValue == 0x8022 })

        func top(_ root: [String: Any]) throws -> [String: Any] {
            return try XCTUnwrap((root["subfolders"] as? [[String: Any]])?.first { $0["nid"] as? String == "0x8022" })
        }
        for json in [try run("folders", file, "--json").json(), try XCTUnwrap(try run("dump", file, "--json").json()["root"] as? [String: Any])] {
            let listed = try top(json)
            let again = try top(listed)
            XCTAssertEqual(true, again["ancestor"] as? Bool)
            XCTAssertEqual(2, again.count)
            XCTAssertNil(listed["ancestor"])
        }
    }

    func testReportOutput() throws {
        let report = Report.object([
            ("string", .string("a \"quoted\"\nline\twith\u{1} controls")),
            ("empty", .string("")),
            ("numbers", .array([.int(-1), .uint(UInt64.max), .double(1.5), .double(.nan)])),
            ("nested", .array([.object([("a", .bool(true)), ("b", .null)]), .array([.int(1)]), .object([]), .array([])])),
            ("block", .block("line 1\nline 2")),
            ("none", .object([])),
        ])
        XCTAssertEqual("""
        string: a "quoted"\\nline\\twith\\u{1} controls
        empty: ""
        numbers:
          - -1
          - 18446744073709551615
          - 1.5
          - nan
        nested:
          - a: true
            b: null
          -
            - 1
          - {}
          - []
        block:
          line 1
          line 2
        none: {}

        """, report.text)
        XCTAssertEqual("""
        {
          "string": "a \\"quoted\\"\\nline\\twith\\u0001 controls",
          "empty": "",
          "numbers": [
            -1,
            18446744073709551615,
            1.5,
            null
          ],
          "nested": [
            {
              "a": true,
              "b": null
            },
            [
              1
            ],
            {},
            []
          ],
          "block": "line 1\\nline 2",
          "none": {}
        }

        """, report.json)
        // What JSONSerialization reads back is what was written.
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
        XCTAssertEqual("a \"quoted\"\nline\twith\u{1} controls", parsed["string"] as? String)
    }
}
