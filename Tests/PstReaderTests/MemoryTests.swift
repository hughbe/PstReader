import Foundation
import MAPI
import XCTest
import PstReader

/// A file's folders, messages and message store keep the file alive, so the file mustn't keep them: it would never
/// be freed.
final class MemoryTests: XCTestCase {
    /// Reads everything the file has, without keeping any of it.
    private func readEverything(_ pst: PstFile) throws {
        _ = try pst.messageStore?.properties.getAllProperties()
        _ = try? pst.namedPropertyMap()
        _ = pst.rootFolder?.children
        func visit(_ folder: PstFile.Folder) throws {
            _ = try folder.properties.getAllProperties()
            for message in try folder.messages() {
                let message = try message.getMessageDetails()
                _ = message.bestBody
                _ = try message.recipients.map { try $0.properties.getAllProperties() }
                for attachment in message.attachments {
                    let attachment = try attachment.getAttachmentDetails()
                    _ = try attachment.getEmbeddedMessage()?.getMessageDetails()
                }
            }
            for child in folder.children + folder.searchFolders {
                try visit(child)
            }
        }
        try visit(try pst.getRootFolder())
        _ = try pst.recoverDeletedItems()
    }

    func testFileIsFreedOnceNothingRefersToIt() throws {
        for name in ["outlook97_attachments", "outlook97_deleted", "outlook97_named_properties", "outlook2000_many_messages"] {
            weak var weakFile: PstFile?
            try {
                let pst = try PstFile(data: try getData(name: name), options: .recover)
                weakFile = pst
                try readEverything(pst)
            }()
            XCTAssertNil(weakFile, name)
        }
    }

    func testFolderKeepsItsFileAlive() throws {
        weak var weakFile: PstFile?
        try {
            let root = try {
                let pst = try PstFile(data: try getData(name: "outlook97_attachments"))
                weakFile = pst
                return try pst.getRootFolder()
            }()
            withExtendedLifetime(root) {
                XCTAssertNotNil(weakFile)
                XCTAssertFalse(root.children.isEmpty)
            }
        }()
        XCTAssertNil(weakFile)
    }
}
