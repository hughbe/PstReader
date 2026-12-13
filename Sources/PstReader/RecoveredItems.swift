//
//  RecoveredItems.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI

public extension PstFile {
    /// Recovers the messages, folders and attachments whose data is still in the file although the file no longer
    /// refers to it: deleted ones, and earlier versions of ones that have since changed.
    ///
    /// [MS-PST] 2.6.1.3.1: the node database is never changed in place, so a deleted or changed object's old blocks
    /// stay in the file until their space is reused. This reads every block the BBT doesn't reference
    /// (`NodeDatabase.carve()`), and every heap among them that holds a PC. Whatever has been overwritten is gone:
    /// what's recovered is what survives.
    ///
    /// Recovered messages are ordinary `Message`s, with their recipients, attachments and attachment data, but only
    /// the properties their PC stores: none are calculated.
    func recoverDeletedItems() throws -> RecoveredItems {
        let carving = try nodeDatabase.carve()
        let view = PstFile(viewOf: self, nodeDatabase: carving.nodeDatabase)

        // A message's PidTagSearchKey stays the same when it changes, so it ties an earlier version to the message
        // as it is now.
        var liveSearchKeys: [Data: NID] = [:]
        var liveNids = Set<UInt32>()
        for node in try nodeDatabase.nodes() {
            liveNids.insert(node.nid.rawValue)
            guard node.nid.type == .normalMessage || node.nid.type == .assocMessage,
                  let context = try? PropertyContext.read(nodeDatabase, nid: node.nid),
                  let searchKey = (try? context.properties.getProperty(id: PropertyId.tagSearchKey.rawValue)) as? Data else {
                continue
            }
            liveSearchKeys[searchKey] = node.nid
        }

        func status(of nodeEntry: NBTENTRY?, searchKey: Data?) -> RecoveredItems.Status {
            if let searchKey = searchKey {
                if let nid = liveSearchKeys[searchKey] {
                    return .earlierVersion(of: nid)
                }
                return .deleted
            }
            guard let nodeEntry = nodeEntry else {
                return .unknown
            }
            return liveNids.contains(nodeEntry.nid.rawValue) ? .earlierVersion(of: nodeEntry.nid) : .deleted
        }

        // A PC in a recovered PC's subnodes, such as a recovered message's attachment, is read through that PC, so
        // it isn't listed again on its own.
        var inSubnodes = Set<UInt64>()
        for recovered in carving.propertyContexts {
            for entry in recovered.context.subnodes?.entries ?? [] {
                inSubnodes.insert(entry.dataBid.rawValue & ~1)
            }
        }

        var messages: [RecoveredItems.Message] = []
        var folders: [RecoveredItems.Object] = []
        var attachments: [RecoveredItems.Object] = []
        var others: [RecoveredItems.Object] = []
        for recovered in carving.propertyContexts where !inSubnodes.contains(recovered.block.bid.rawValue & ~1) {
            let properties = recovered.context.properties
            let has = { (id: PropertyId) in properties.propertyIds.contains(id.rawValue) }
            if has(.tagMessageClass) {
                let searchKey = (try? properties.getProperty(id: PropertyId.tagSearchKey.rawValue)) as? Data
                let folder = recovered.nodeEntry.flatMap { entry in
                    liveNids.contains(entry.nidParent.rawValue) ? try? view.getFolder(nid: entry.nidParent) : nil
                }
                let message = PstFile.Message.recovered(recovered.context, nid: recovered.nodeEntry?.nid ?? NID(rawValue: 0), folder: folder, file: view)
                messages.append(RecoveredItems.Message(message: message, recovered: recovered, status: status(of: recovered.nodeEntry, searchKey: searchKey)))
                continue
            }

            let object = RecoveredItems.Object(recovered: recovered, status: status(of: recovered.nodeEntry, searchKey: nil))
            if has(.tagContentCount) || has(.tagSubfolders) {
                folders.append(object)
            } else if has(.tagAttachMethod) {
                attachments.append(object)
            } else {
                others.append(object)
            }
        }

        return RecoveredItems(carving: carving, messages: messages, folders: folders, attachments: attachments, others: others)
    }
}

/// What `PstFile.recoverDeletedItems()` found.
public struct RecoveredItems: Sendable {
    /// The blocks the BBT doesn't reference, and the PCs and TCs read from them.
    public let carving: Carving
    /// The messages recovered, with their recipients and attachments, in the order their data is in the file. A
    /// message can be recovered more than once, once for each version of it that survives; versions have the same
    /// search key.
    public let messages: [Message]
    /// The folders recovered: their properties, but not their tables, which are separate nodes.
    public let folders: [Object]
    /// The attachments recovered on their own, apart from a message. An attachment of a recovered message is in
    /// that message's `attachments` instead.
    public let attachments: [Object]
    /// The other PCs recovered, such as earlier versions of the message store's and of the named property map's
    /// ([MS-PST] 2.4.7), which is written again whenever a named property is added.
    public let others: [Object]

    /// Whether a recovered object is gone from the file, or an earlier version of one that's still there.
    public enum Status: Equatable, Sendable {
        /// Nothing in the file is this object now. For a message, no message in the file has its search key; for
        /// anything else, the node it belonged to is gone.
        case deleted
        /// An earlier version of this node, which is still in the file. For a message, the message that has its
        /// search key; since copying a message keeps its search key, this can also be the earlier version of a
        /// message that was copied and then deleted.
        case earlierVersion(of: NID)
        /// Not known: the file no longer records which node this was.
        case unknown
    }

    /// A recovered message.
    public struct Message: Sendable {
        /// The message, as its PC and subnodes have it.
        public let message: PstFile.Message
        /// The PC it was read from.
        public let recovered: RecoveredPropertyContext
        /// Whether it was deleted, or is an earlier version of a message still in the file.
        public let status: Status
    }

    /// A recovered folder, attachment or other object.
    public struct Object: Sendable {
        /// The PC it was read from, with its properties.
        public let recovered: RecoveredPropertyContext
        /// Whether it was deleted, or is an earlier version of an object still in the file.
        public let status: Status

        /// The object's properties.
        public var properties: PropertiesReader {
            return recovered.context.properties
        }
    }
}
