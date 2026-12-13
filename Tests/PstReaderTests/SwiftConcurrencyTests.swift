//
//  SwiftConcurrencyTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI
import PstInspectCore
import PstReader
import XCTest

/// PstReader from Swift 6 code: one file shared between tasks and an actor. The tests are built in Swift 6 language
/// mode, so they only compile if every type they pass between tasks is `Sendable`. CI runs them with the thread
/// sanitizer.
final class SwiftConcurrencyTests: XCTestCase {
    /// Every public type an app might hold or pass between tasks. This compiles only if each is `Sendable`.
    func testPublicTypesAreSendable() {
        func sendable<T: Sendable>(_: T.Type) {}
        sendable(PstFile.self)
        sendable(PstFile.ReadingOptions.self)
        sendable(PstFile.PasswordOption.self)
        sendable(PstFile.Folder.self)
        sendable(PstFile.Messages.self)
        sendable(PstFile.Message.self)
        sendable(PstFile.Recipient.self)
        sendable(PstFile.Attachment.self)
        sendable(PstFile.MessageStore.self)
        sendable(PropertiesReader.self)
        sendable(PstReadError.self)
        sendable(ReadProblem.self)
        sendable(ValueLocation.self)
        sendable(ByteSpan.self)
        sendable(NamedPropertyMap.self)
        sendable(NamedPropertyMap.Entry.self)
        sendable(FileCheck.self)
        sendable(FileCheck.Problem.self)
        sendable(RecoveredItems.self)
        sendable(RecoveredItems.Message.self)
        sendable(Carving.self)
        sendable(CarvedBlock.self)
        sendable(NodeDatabase.self)
        sendable(NodeEntry.self)
        sendable(BlockEntry.self)
        sendable(BTreePage.self)
        sendable(DataTree.self)
        sendable(SubnodeTree.self)
        sendable(AllocationMaps.self)
        sendable(Heap.self)
        sendable(PropertyContext.self)
        sendable(TableContext.self)
        sendable(TableContext.Rows.self)
        sendable(TableContext.TableRow.self)
        sendable(HEADER.self)
        sendable(BID.self)
        sendable(Report.self)
        sendable(PstInspect.Status.self)
    }

    private static func messageKey(_ message: PstFile.Message) -> String {
        return "\(message.nid.rawValue) \(message.subject ?? "") \(message.recipients.count) \(message.attachments.count) \(message.body?.count ?? -1)"
    }

    private static func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        return [folder] + folder.children.flatMap(allFolders)
    }

    /// Every folder's messages read in full from tasks in a task group, sharing one `PstFile`, match those read
    /// one after another.
    func testTaskGroupSharingOneFile() async throws {
        let pst = try PstFile(contentsOf: try getURL(name: "outlook97_many_messages"))
        let folders = Self.allFolders(try pst.getRootFolder())

        var expected: [String] = []
        for folder in folders {
            for message in try folder.messages() {
                expected.append(Self.messageKey(try message.getMessageDetails()))
            }
        }
        XCTAssertGreaterThan(expected.count, 100)

        // Each message from its own task, given the folder's listing made in another task.
        let read = try await withThrowingTaskGroup(of: [String].self) { group in
            for folder in folders {
                group.addTask {
                    let messages = try folder.messages()
                    return try await withThrowingTaskGroup(of: (Int, String).self) { inner in
                        for (index, message) in messages.enumerated() {
                            inner.addTask { (index, Self.messageKey(try message.getMessageDetails())) }
                        }
                        var keys = [String](repeating: "", count: messages.count)
                        for try await (index, key) in inner {
                            keys[index] = key
                        }
                        return keys
                    }
                }
            }
            var all: [String] = []
            for try await keys in group {
                all += keys
            }
            return all
        }
        XCTAssertEqual(expected.sorted(), read.sorted())
    }

    /// An actor that keeps a file, as an app's model might, read from several tasks at once.
    private actor Library {
        let file: PstFile

        init(_ file: PstFile) {
            self.file = file
        }

        func inbox() throws -> PstFile.Folder? {
            return try file.getRootFolder().children.first { $0.displayName == "Top of Personal Folders" }?
                .children.first { $0.displayName == "Inbox" }
        }
    }

    func testActorHoldingAFile() async throws {
        let library = Library(try PstFile(contentsOf: try getURL(name: "outlook97_deleted_details")))
        let inbox = try await XCTUnwrapAsync(try await library.inbox())
        // The folder leaves the actor, and its messages are read in tasks of their own.
        let subjects = try await withThrowingTaskGroup(of: String?.self) { group in
            for message in try inbox.messages() {
                group.addTask { try message.getMessageDetails().subject }
            }
            var subjects: [String?] = []
            for try await subject in group {
                subjects.append(subject)
            }
            return subjects
        }
        XCTAssertEqual(["After the change", "Details 0", "Details 2", "Details 4"], subjects.compactMap { $0 }.sorted())

        // Values cross between tasks too.
        let file = library.file
        let check = try await Task.detached { try FileCheck(contentsOf: try getURL(name: "outlook97_deleted_details")) }.value
        XCTAssertTrue(check.isValid)
        let recovered = try await Task.detached { try file.recoverDeletedItems() }.value
        XCTAssertEqual(4, recovered.messages.count)
    }

    private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        return try XCTUnwrap(value, file: file, line: line)
    }
}
