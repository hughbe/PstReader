//
//  ReadmeExampleTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
import XCTest
// Not @testable: the README's examples must work with only the public API.
import PstReader

/// The README's examples, as written. They must compile against the public API, and the attachment example runs on a
/// sample file.
final class ReadmeExampleTests: XCTestCase {
    private func process(_ folder: PstFile.Folder) {}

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

    private func threadsExample(rootFolder: PstFile.Folder) {
        let folders = rootFolder.children
        DispatchQueue.concurrentPerform(iterations: folders.count) { index in
            process(folders[index])
        }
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
