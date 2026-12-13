//
//  LazyAndConcurrentReadingTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
import XCTest
@testable import PstReader

/// Reading on demand, streamed attachment data, and reading one file from several threads at once.
/// What the threads of a `concurrentPerform` give, each in its own slot.
private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String?]

    init(count: Int) {
        values = [String?](repeating: nil, count: count)
    }

    var count: Int { values.count }

    subscript(index: Int) -> String? {
        get { lock.withLock { values[index] } }
        set { lock.withLock { values[index] = newValue } }
    }

    var all: [String?] { lock.withLock { values } }
}

final class LazyAndConcurrentReadingTests: XCTestCase {
    private static func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        [folder] + folder.children.flatMap(Self.allFolders) + folder.searchFolders
    }

    private func fixtureURLs() throws -> [URL] {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }
            .filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.path < $1.path }
    }

    private func open(_ url: URL) throws -> PstFile {
        return try PstFile(data: Data(contentsOf: url, options: .mappedIfSafe), password: .ignoreProtection)
    }

    /// Every message a folder lists, with its details read where they can be.
    private func detailedMessages(_ folder: PstFile.Folder) -> [PstFile.Message] {
        return ((try? folder.getMessages()) ?? []).map { (try? $0.getMessageDetails()) ?? $0 }
    }

    /// The pieces `readData` gives, joined, are the attachment's data, for every attachment in the fixtures, and no
    /// piece is empty or longer than a block.
    func testStreamedAttachmentDataMatchesTheValue() throws {
        var attachments = 0
        var bytes = 0
        var pieces = 0
        for url in try fixtureURLs() {
            guard let pst = try? open(url), let root = try? pst.getRootFolder() else {
                continue
            }

            for folder in Self.allFolders(root) {
                for message in detailedMessages(folder) {
                    for attachment in message.attachments {
                        guard let details = try? attachment.getAttachmentDetails() else {
                            continue
                        }

                        var streamed = Data()
                        let hasData: Bool
                        do {
                            hasData = try details.readData { piece in
                                XCTAssertGreaterThan(piece.count, 0)
                                XCTAssertLessThanOrEqual(piece.count, 65536)
                                streamed.append(contentsOf: piece)
                                pieces += 1
                            }
                        } catch {
                            // A value that can't be read can't be streamed either.
                            XCTAssertThrowsError(try details.properties.getProperty(id: 0x3701), url.lastPathComponent)
                            continue
                        }

                        let value = details.attachDataBinary
                        XCTAssertEqual(hasData, value != nil, url.lastPathComponent)
                        XCTAssertEqual(streamed, value ?? Data(), url.lastPathComponent)
                        attachments += 1
                        bytes += streamed.count
                    }
                }
            }
        }

        XCTAssertGreaterThan(attachments, 1000)
        XCTAssertGreaterThan(bytes, 10_000_000)
        XCTAssertGreaterThan(pieces, attachments)
    }

    /// `writeData(to:)` writes the attachment's data, here a 16 MB attachment, a block at a time.
    func testWriteDataToAFile() throws {
        let pst = try PstFile(data: try getData(name: "outlook97_huge_attachment"))
        let root = try pst.getRootFolder()
        let attachment = try XCTUnwrap(Self.allFolders(root).flatMap(detailedMessages).flatMap(\.attachments).first).getAttachmentDetails()
        let value = try XCTUnwrap(attachment.attachDataBinary)
        XCTAssertGreaterThan(value.count, 10_000_000)

        var pieces = 0
        XCTAssertTrue(try attachment.readData { _ in pieces += 1 })
        XCTAssertGreaterThan(pieces, 1000)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PstReader-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(try attachment.writeData(to: url))
        XCTAssertEqual(try Data(contentsOf: url), value)
    }

    /// A folder's message collection gives the same messages as `getMessages()`, in the same order, and a message
    /// can be read without reading the others.
    func testMessageCollectionMatchesGetMessages() throws {
        var folders = 0
        for url in try fixtureURLs() {
            guard let pst = try? open(url), let root = try? pst.getRootFolder() else {
                continue
            }

            for folder in Self.allFolders(root) {
                guard let collection = try? folder.messages(), let array = try? folder.getMessages() else {
                    continue
                }

                XCTAssertEqual(collection.count, array.count)
                if let last = collection.last {
                    XCTAssertEqual(last.description, array.last?.description)
                }
                XCTAssertEqual(collection.map(\.description), array.map(\.description))
                folders += 1
            }
        }

        XCTAssertGreaterThan(folders, 500)
    }

    /// The listed property IDs are the ones `getAllProperties` returns, in order, and listing them reads nothing.
    func testPropertyIdsMatchGetAllProperties() throws {
        let pst = try PstFile(data: try getData(name: "outlook97_attachments"))
        for folder in Self.allFolders(try pst.getRootFolder()) {
            for message in detailedMessages(folder) {
                for properties in [folder.properties, message.properties] + message.attachments.map(\.properties) + message.recipients.map(\.properties) {
                    XCTAssertEqual(properties.propertyIds, try properties.getAllProperties().keys.sorted())
                }
            }
        }
    }

    /// Describing every folder of a file from several threads at once gives what describing them one at a time
    /// does. With the thread sanitizer (`swift test --sanitize=thread`), this also finds any data race.
    func testReadingFromSeveralThreadsMatchesReadingFromOne() throws {
        for name in ["outlook97_attachments", "outlook97_named_properties", "outlook", "sample", "aspose_Outlook"] {
            let data = try getData(name: name)
            let serial = try PstFile(data: data, password: .ignoreProtection)
            let expected = Self.allFolders(try serial.getRootFolder()).map(\.description)

            // A fresh file, so every cache is filled by the threads racing for it.
            let pst = try PstFile(data: data, password: .ignoreProtection)
            let root = try pst.getRootFolder()
            let results = Results(count: expected.count * 4)
            DispatchQueue.concurrentPerform(iterations: results.count) { iteration in
                // Every thread walks the tree itself, so the same folders' subfolders are read on several at once.
                let folders = Self.allFolders(root)
                results[iteration] = folders[iteration % folders.count].description
            }

            for (iteration, result) in results.all.enumerated() {
                XCTAssertEqual(result, expected[iteration % expected.count], "\(name) folder \(iteration % expected.count)")
            }
        }
    }

    /// Many threads reading the same message's properties at once all get the same values.
    func testOneMessageFromManyThreads() throws {
        @Sendable func read(_ message: PstFile.Message) -> String {
            // Each value through getProperty, which keeps what it reads, and the subject's calculated parts, which
            // share one split of the subject.
            let ids = message.properties.propertyIds + [0x0037, 0x003D, 0x0E1D]
            let values = ids.map { "\($0): \(String(describing: try? message.properties.getProperty(id: $0)))" }
            return values.joined(separator: "\n") + message.description
        }

        let data = try getData(name: "outlook97_named_properties")
        let serial = try PstFile(data: data)
        let expected = read(try XCTUnwrap(Self.allFolders(try serial.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.first).getMessageDetails())

        let pst = try PstFile(data: data)
        let message = try XCTUnwrap(Self.allFolders(try pst.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }.first).getMessageDetails()
        let results = Results(count: 64)
        DispatchQueue.concurrentPerform(iterations: results.count) { iteration in
            results[iteration] = read(message)
        }

        XCTAssertEqual(Set(results.all.compactMap { $0 }), [expected])
    }
}
