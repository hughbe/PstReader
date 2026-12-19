import Foundation
import MAPI
import PstReader

/// What the fuzzer does with each input: everything PstReader's public API can do with a file.
///
/// It opens the file strictly and with `.recover`, ignoring any password, and reads every folder, message,
/// recipient, attachment, embedded message and property value, the named property map and the node database's
/// entries. With `.recover` it also recovers deleted items. Then it checks the file with `FileCheck`. Errors are
/// expected, because most inputs are damaged; the fuzzer looks for crashes, hangs, leaks and memory errors.
public enum PstFuzzer {
    public static func read(_ data: Data) {
        for options in [PstFile.ReadingOptions(), .recover] {
            guard let pst = try? PstFile(data: data, password: .ignoreProtection, options: options) else {
                continue
            }
            _ = pst.isPasswordProtected
            _ = pst.isPassword("password")
            readNodeDatabase(pst.nodeDatabase)
            if let map = try? pst.namedPropertyMap() {
                _ = map.entries
            }
            if let store = pst.messageStore {
                readProperties(store.properties)
            }
            if let root = try? pst.getRootFolder() {
                var visited: Set<NID> = []
                read(root, visited: &visited)
            }
            if options.contains(.recover), let items = try? pst.recoverDeletedItems() {
                for message in items.messages {
                    read(message.message)
                }
                for object in items.folders + items.attachments + items.others {
                    readProperties(object.properties)
                }
            }
            _ = pst.problems
        }
        if let check = try? FileCheck(data: data) {
            _ = check.problems.map { "\($0)" }
        }
    }

    /// The NDB layer as `NodeDatabase`'s inspection functions give it: its nodes, its BTree pages, and every
    /// block's trailer and data.
    static func readNodeDatabase(_ database: NodeDatabase) {
        _ = try? database.nodes()
        _ = try? database.nodeBTreePages()
        _ = try? database.blockBTreePages()
        for block in (try? database.blocks()) ?? [] {
            _ = try? database.trailer(of: block)
            _ = try? database.checkTrailer(of: block)
            _ = try? database.data(of: block)
        }
    }

    /// Reads `folder` and the folders below it that aren't in `visited`. A hierarchy table can list one of the
    /// folder's ancestors, or a folder another table lists, so each folder is read once.
    static func read(_ folder: PstFile.Folder, visited: inout Set<NID>) {
        guard visited.insert(folder.nid).inserted else {
            return
        }
        readProperties(folder.properties)
        _ = folder.propertiesError
        _ = folder.subfoldersError
        _ = try? folder.getFolderDetails()
        if let messages = try? folder.messages() {
            for message in messages {
                read(message)
            }
        }
        if let messages = try? folder.associatedContents() {
            for message in messages {
                read(message)
            }
        }
        for child in folder.children + folder.searchFolders {
            read(child, visited: &visited)
        }
    }

    static func read(_ message: PstFile.Message) {
        guard let message = try? message.getMessageDetails() else {
            return
        }
        readProperties(message.properties)
        _ = message.bestBody
        _ = message.propertiesError
        _ = message.recipientsError
        _ = message.attachmentsError
        for recipient in message.recipients {
            readProperties(recipient.properties)
        }
        for attachment in message.attachments {
            guard let attachment = try? attachment.getAttachmentDetails() else {
                continue
            }
            readProperties(attachment.properties)
            _ = try? attachment.readData { _ in }
            if let embedded = try? attachment.getEmbeddedMessage() {
                read(embedded)
            }
        }
    }

    /// Reads every value.
    static func readProperties(_ properties: PropertiesReader) {
        var unreadable: [UInt16: Error] = [:]
        _ = properties.getAllProperties(unreadable: &unreadable)
    }
}
