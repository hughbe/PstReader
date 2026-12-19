//
//  ReadmeExampleTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
import MAPI
import XCTest
// Not @testable: the README's examples must work with only the public API.
import PstReader

/// The README's examples, as written. They must compile against the public API, and the attachment example runs on a
/// sample file.
final class ReadmeExampleTests: XCTestCase {
    private func bodiesExample(listed: PstFile.Message) throws {
        let message = try listed.getMessageDetails()
        switch message.bestBody {
        case .html(let html)?:
            print(html)
        case .text(let text)?:
            print(text)
        case .rtf(let rtf)?:
            print(rtf.count, "bytes of RTF")
        case nil:
            print("No body")
        }
    }

    func testBodiesExampleRuns() throws {
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_many_messages"))
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] { [folder] + folder.children.flatMap(folders) }
        let message = try XCTUnwrap(folders(try pst.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.first)
        try bodiesExample(listed: message)
    }

    private func basicExample() throws {
        let file = try PstFile(contentsOf: URL(fileURLWithPath: "<path-to-file>.pst"))
        if let rootFolder = file.rootFolder {
            print(rootFolder)
        }
    }

    /// "Large files": saves every attachment of every message in the Inbox that has attachments.
    private func saveAttachments(file: PstFile, folderURL: URL) throws {
        guard let inbox = file.rootFolder?["Top of Personal Folders"]?["Inbox"] else {
            return
        }

        for message in try inbox.messages() where message.hasAttachments == true {
            for attachment in try message.getMessageDetails().attachments {
                try attachment.writeData(to: folderURL.appendingPathComponent(attachment.filename ?? "attachment"))
            }
        }
    }

    private static func tasksExample(file: PstFile) async throws -> [PstFile.Message] {
        func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + folder.children.flatMap(allFolders)
        }

        let messages = try await withThrowingTaskGroup(of: [PstFile.Message].self) { group in
            for folder in allFolders(try file.getRootFolder()) {
                group.addTask { try folder.messages().map { try $0.getMessageDetails() } }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        return messages
    }

    func testTasksExampleRuns() async throws {
        let file = try PstFile(contentsOf: try getURL(name: "outlook97_many_messages"))
        let messages = try await Self.tasksExample(file: file)
        func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + folder.children.flatMap(allFolders)
        }
        let expected = try allFolders(try file.getRootFolder()).map { try $0.messages().map { try $0.getMessageDetails().nid.rawValue } }.flatMap { $0 }
        XCTAssertGreaterThan(messages.count, 100)
        XCTAssertEqual(expected.sorted(), messages.map(\.nid.rawValue).sorted())
    }

    private func passwordAndDamageExamples(url: URL, input: String) throws {
        _ = try PstFile(contentsOf: url, password: "secret")
        let file = try PstFile(contentsOf: url, password: .ignoreProtection)
        if file.isPasswordProtected && !file.isPassword(input) {
            // Your app decides what to do.
        }
        let recovered = try PstFile(contentsOf: url, options: .recover)
        for problem in recovered.problems {
            print(problem.error, problem.recovery)
        }
    }

    /// "Recovering deleted items", as written.
    private func recoveryExample(file: PstFile, folderURL: URL) throws {
        let items = try file.recoverDeletedItems()
        for recovered in items.messages {
            let message = recovered.message
            print(message.subject ?? "", recovered.status)  // .deleted, or .earlierVersion(of:) a message still in the file
            for attachment in message.attachments {
                try attachment.getAttachmentDetails().writeData(to: folderURL.appendingPathComponent(attachment.filename ?? "attachment"))
            }
        }
    }

    func testRecoveryExampleRuns() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "outlook97_deleted_details", withExtension: "pst", subdirectory: "outlook97") ?? Bundle.module.url(forResource: "outlook97_deleted_details", withExtension: "pst"))
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        try recoveryExample(file: try PstFile(contentsOf: url), folderURL: folderURL)
        XCTAssertEqual(Data((0..<20_000).map { UInt8((3 * 37 + $0) % 251) }), try Data(contentsOf: folderURL.appendingPathComponent("file3.bin")))
        XCTAssertEqual(6_001, try Data(contentsOf: folderURL.appendingPathComponent("file1.bin")).count)
    }

    /// "Checking a file", as written.
    private func checkExample(url: URL) throws -> [FileCheck.Problem] {
        let check = try FileCheck(contentsOf: url)  // or try file.check()
        for problem in check.problems {
            print(problem)  // node 0x12D, property 0x3001: invalidColumn(wrongSize(cbData: 8, expected: 4)) ([MS-PST] 2.3.4.2, 2.3.4.4.2)
        }
        return check.problems
    }

    func testCheckExampleRuns() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "outlook97_zero_row_size", withExtension: "pst", subdirectory: "outlook97") ?? Bundle.module.url(forResource: "outlook97_zero_row_size", withExtension: "pst"))
        let problems = try checkExample(url: url)
        XCTAssertEqual(problems.count, 8)
        XCTAssertEqual(problems.first?.section, nil)
        XCTAssertEqual(try PstFile(contentsOf: url).check().problems, problems)
    }

    /// "Reading the file's structure", as written.
    private func locationExample(message: PstFile.Message) throws -> Int {
        var spans = 0
        if let location = try message.properties.location(id: 0x0037) {  // PidTagSubject
            print(location.storage)  // .inRecord, .inCell, .inHeap(hid), .inSubnode(nid) or .empty
            print(location.holder as Any)   // the PC record or table cell
            for span in location.spans {
                // The bytes are span.range of the block's decoded data, and in the file at span.fileRange, encoded with
                // the file's cipher, unless the block is compressed.
                print(span.bid, span.range, span.fileRange ?? "compressed")
                spans += 1
            }
        }
        return spans
    }

    func testLocationExampleRuns() throws {
        let file = try PstFile(data: try getData(name: "outlook97_attachments"))
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] { [folder] + folder.children.flatMap(folders) }
        let messages = folders(try file.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.compactMap { try? $0.getMessageDetails() }
        let message = try XCTUnwrap(messages.first { ((try? $0.properties.getProperty(id: 0x0037)) as? String)?.isEmpty == false })
        XCTAssertEqual(1, try locationExample(message: message))
    }

    /// "Stored values", as written. Returns the delivery time's type and size.
    private func storedValueExample(message: PstFile.Message) throws -> (UInt16, Int)? {
        switch try message.properties.storedValue(id: 0x0E06) {  // PidTagMessageDeliveryTime
        case let .bytes(type, data)?:
            print(type, data.count)  // 64 (PtypTime) 8
            return (type, data.count)
        case let .values(type, values)?:
            print(type, values.count)  // a PtypMultipleString, PtypMultipleString8 or PtypMultipleBinary, value by value
            return nil
        case nil:
            return nil  // not stored
        }
    }

    func testStoredValueExampleRuns() throws {
        let file = try PstFile(data: try getData(name: "DFRWS2009-Outlook-Email"))
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] { [folder] + folder.children.flatMap(folders) }
        let messages = folders(try file.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.compactMap { try? $0.getMessageDetails() }
        let message = try XCTUnwrap(messages.first { $0.properties.hasProperty(id: 0x0E06) })
        let result = try XCTUnwrap(try storedValueExample(message: message))
        XCTAssertEqual(0x0040, result.0)
        XCTAssertEqual(8, result.1)
    }

    /// "Named properties", as written.
    private func namedPropertiesExample(file: PstFile, message: PstFile.Message) throws -> UInt16? {
        let map = try file.namedPropertyMap()
        for id in message.properties.propertyIds where id >= 0x8000 {
            print(String(id, radix: 16), map.name(of: id) as Any)
        }
        let keywords = map.id(of: NamedProperty(set: .publicStrings, name: "Keywords"))
        for entry in map.entries {
            print(entry.id, entry.nameid, entry.name as Any, entry.nameError as Any)
        }
        return keywords
    }

    func testNamedPropertiesExampleRuns() throws {
        let file = try PstFile(data: try getData(name: "sample2"))
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] { [folder] + folder.children.flatMap(folders) }
        let messages = folders(try file.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.compactMap { try? $0.getMessageDetails() }
        let message = try XCTUnwrap(messages.first { $0.properties.propertyIds.contains { $0 >= 0x8000 } })
        XCTAssertNotNil(try namedPropertiesExample(file: file, message: message))
    }

    private func structureExample(url: URL) throws {
        let file = try PstFile(contentsOf: url)
        let nodeDatabase = file.nodeDatabase

        // Every node, and where its data is.
        for node in try nodeDatabase.nodes() {
            print(node)
        }
        let store = try nodeDatabase.node(NID.SpecialInternal.messageStore)!
        let block = try nodeDatabase.block(store.dataBid)!
        print(block.offset, block.size, block.referenceCount)
        let stored = try nodeDatabase.storedData(of: block)  // as it is in the file
        let decoded = try nodeDatabase.data(store.dataBid)   // decoded

        // Entries left in the unused slots of the NBT's pages: they can name nodes that have since been removed.
        for page in try nodeDatabase.nodeBTreePages() {
            if case let .nodes(entries) = page.unusedEntries {
                for entry in entries {
                    print(entry.nid, entry.bidData)
                }
            }
        }

        // A node's property context: each record's property ID, type, and value or where its value is.
        let storeProperties = try PropertyContext.read(nodeDatabase, nid: store.nid)
        for record in storeProperties.records {
            print(record.wPropId, record.wPropType, record.dwValueHnid)
        }

        // A folder's hierarchy table: one row for each subfolder.
        let root = try file.getRootFolder()
        let hierarchy = try TableContext(nodeDatabase, nid: NID(type: .hierarchyTable, nid: root.nid))
        for row in try hierarchy.rows() {
            print(row.nid, try row.properties.getProperty(id: 0x3001) ?? "")
        }
        _ = (stored, decoded)
    }

    func testStructureExampleRuns() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "outlook97_attachments", withExtension: "pst", subdirectory: "outlook97") ?? Bundle.module.url(forResource: "outlook97_attachments", withExtension: "pst"))
        try structureExample(url: url)
    }

    /// The other APIs the README names, by the names it gives them.
    private func namedInProse(file: PstFile, folder: PstFile.Folder, message: PstFile.Message, attachment: PstFile.Attachment) throws {
        _ = try file.getRootFolder()
        _ = (folder.children, folder.searchFolders, folder.subfoldersError, folder.propertiesError)
        _ = try folder.messages().count
        _ = try folder.messages()[0]
        _ = try folder.getMessages()
        _ = try folder.getAssociatedContents()
        _ = (message.propertiesError, message.recipientsError, message.attachmentsError)
        _ = try attachment.getAttachmentDetails()
        _ = try attachment.readData { _ in }
        _ = attachment.attachDataBinary
        let counts: (Int32?, Int32?, Int32?) = (folder.emailCount, folder.unreadCount, message.sizeInBytes)
        _ = counts
        var unreadable: [UInt16: Error] = [:]
        for properties in [folder.properties, message.properties, attachment.properties] {
            _ = properties.propertyIds
            _ = try properties.getAllProperties()
            _ = properties.getAllProperties(unreadable: &unreadable)
        }
    }

    func testSavingAttachmentsExample() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "outlook97_attachments", withExtension: "pst", subdirectory: "outlook97")
            ?? Bundle.module.url(forResource: "outlook97_attachments", withExtension: "pst"))
        let file = try PstFile(contentsOf: url)
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }

        XCTAssertNotNil(file.rootFolder?["Top of Personal Folders"]?["Inbox"])
        try saveAttachments(file: file, folderURL: folderURL)

        let saved = try FileManager.default.contentsOfDirectory(atPath: folderURL.path)
        XCTAssertFalse(saved.isEmpty)
        for name in saved {
            let data = try Data(contentsOf: folderURL.appendingPathComponent(name))
            XCTAssertFalse(data.isEmpty, name)
        }

        // Public properties, as the README describes them.
        let inbox = try XCTUnwrap(file.rootFolder?["Top of Personal Folders"]?["Inbox"])
        let message = try XCTUnwrap(try inbox.messages().first)
        var unreadable: [UInt16: Error] = [:]
        let values = message.properties.getAllProperties(unreadable: &unreadable)
        XCTAssertEqual(Set(values.keys), Set(message.properties.propertyIds))
        XCTAssertTrue(unreadable.isEmpty)
    }
}
