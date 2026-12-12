//
//  PstFile.swift
//  
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import DataStream
import Foundation
import MAPI

public class PstFile {
    private var ndb: NDB
    
    /// How to treat a file's password ([MS-PST] 2.4.3.3).
    ///
    /// A PST password protects nothing: the file's contents aren't encrypted with it, and only its CRC-32
    /// is stored ([MS-PST] 4.2). MS-PST still requires readers to check it, so by default a
    /// password-protected file only opens with its password.
    public enum PasswordOption {
        /// Open the file if it has no password, or if this is its password.
        case password(String?)
        /// Open the file without checking its password, for example to recover or examine it.
        /// `isPasswordProtected` still says whether it has one.
        case ignoreProtection
    }

    /// Initialize from a file URL using memory-mapped I/O.
    /// The file is not loaded entirely into memory — the OS pages data in/out on demand,
    /// allowing large PST files (multi-GB) to be opened without consuming equivalent RAM.
    ///
    /// Throws `PstReadError.passwordRequired` or `.incorrectPassword` if the file is
    /// password-protected and `password` isn't its password.
    public convenience init(contentsOf url: URL, password: String? = nil) throws {
        try self.init(contentsOf: url, password: .password(password))
    }

    /// Initialize from a file URL using memory-mapped I/O, choosing how to treat the file's password.
    public convenience init(contentsOf url: URL, password: PasswordOption) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var dataStream = DataStream(data)
        try self.init(dataStream: &dataStream, password: password)
    }

    /// Initialize from in-memory Data.
    /// Note: For large PST files, prefer `init(contentsOf:)` which uses memory-mapped I/O.
    ///
    /// Throws `PstReadError.passwordRequired` or `.incorrectPassword` if the file is
    /// password-protected and `password` isn't its password.
    public convenience init(data: Data, password: String? = nil) throws {
        try self.init(data: data, password: .password(password))
    }

    /// Initialize from in-memory Data, choosing how to treat the file's password.
    public convenience init(data: Data, password: PasswordOption) throws {
        var dataStream = DataStream(data)
        try self.init(dataStream: &dataStream, password: password)
    }

    /// Throws `PstReadError.passwordRequired` or `.incorrectPassword` if the file is
    /// password-protected and `password` isn't its password.
    public convenience init(dataStream: inout DataStream, password: String? = nil) throws {
        try self.init(dataStream: &dataStream, password: .password(password))
    }

    public init(dataStream: inout DataStream, password: PasswordOption) throws {
        self.ndb = try NDB(dataStream: &dataStream)

        // [MS-PST] 2.4.3.3: "Implementations MUST enforce the PST Password check if a nonzero value for
        // PidTagPstPassword is set in the message store."
        if case let .password(password) = password, let stored = storedPasswordCRC {
            guard let password = password else {
                throw PstReadError.passwordRequired
            }
            guard PstFile.passwordCRCs(password).contains(stored) else {
                throw PstReadError.incorrectPassword
            }
        }
    }

    /// Whether the file has a password ([MS-PST] 2.4.3.3). A file opened with `.ignoreProtection` can be
    /// checked against a password later with `isPassword(_:)`.
    public var isPasswordProtected: Bool {
        return storedPasswordCRC != nil
    }

    /// Whether `password` is the file's password. Always true for a file without one.
    ///
    /// Only a CRC-32 of the password is stored, so other strings with the same CRC also match ([MS-PST] 4.2).
    public func isPassword(_ password: String) -> Bool {
        guard let stored = storedPasswordCRC else {
            return true
        }
        return PstFile.passwordCRCs(password).contains(stored)
    }

    /// The CRC-32 of the file's password, or nil if it has none.
    ///
    /// OST files are left out: MS-PST's password applies to PSTs, and the OSTs in the test files store
    /// 0xFFFFFFFF here although Outlook opens them without a password. A message store that can't be read
    /// also counts as having no password, so damaged files can still be examined.
    private var storedPasswordCRC: UInt32? {
        guard !ndb.isOst, let crc = (try? storeProperties?.getProperty(id: PstPropertyId.tagPstPassword.rawValue)) as? UInt32, crc != 0 else {
            return nil
        }
        return crc
    }

    /// [MS-PST] 2.4.3.3 and 5.3: the CRC-32 of the password text. Outlook hashes the password's ANSI bytes:
    /// every password in the test files is ASCII and matches its single-byte CRC. For other characters,
    /// both the Windows-1252 and the UTF-8 bytes are accepted, since the ANSI code page depends on the
    /// computer that set the password.
    internal static func passwordCRCs(_ password: String) -> [UInt32] {
        var crcs = [CRC32.compute(password.utf8)]
        if let ansi = password.data(using: .windowsCP1252) {
            crcs.append(CRC32.compute(ansi))
        }
        return crcs
    }

    internal lazy var namedProperties: NPMAP? = {
        return try? NPMAP(ndb: ndb)
    }()
    
    /// The root folder, or nil if it can't be read. Use `getRootFolder()` to see why.
    public lazy var rootFolder: Folder? = {
        return try? getRootFolder()
    }()

    /// Reads the root folder and the folders below it.
    public func getRootFolder() throws -> Folder {
        return try getFolder(nid: NID.SpecialInternal.rootFolder)
    }
    
    public lazy var messageStore: MessageStore? = {
        guard let storeProperties = storeProperties else {
            return nil
        }

        return MessageStore(properties: CalculatedProperties.messageStore(storeProperties, store: calculationStore), file: self)
    }()

    /// The message store PC's stored properties.
    private lazy var storeProperties: PropertiesReader? = {
        return (try? LTP.PropertyContext(ndb: ndb, nid: NID.SpecialInternal.messageStore))?.properties
    }()

    /// [MS-PST] 2.5: what calculated properties take from the message store and node tree.
    internal lazy var calculationStore: CalculatedProperties.Store = {
        return CalculatedProperties.Store(properties: storeProperties ?? PropertiesReader(propertyFactories: [:]), ndb: ndb)
    }()
    
    public func getFolder(nid: NID) throws -> Folder {
        let propertyContext = try LTP.PropertyContext(ndb: ndb, nid: nid)
        var folder = Folder(nid: nid, properties: CalculatedProperties.folder(propertyContext.properties, store: calculationStore, nid: nid), file: self)

        // [MS-PST] 2.4.8.6.1: a search folder has no hierarchy table.
        if folder.isSearchFolder {
            return folder
        }
        
        /// [MS-PST] 2.4.4.4: the hierarchy table lists the folder's sub-Folder objects, which are
        /// normal folders and search folders.
        let table = try LTP.TableContext(ndb: ndb, nid: NID(type: .hierachyTable, nid: nid))
        for tableRow in table.bTreeOnHeap.bthList {
            switch tableRow.dwRowID.type {
            case .normalFolder:
                folder.children.append(try getFolder(nid: tableRow.dwRowID))
            case .searchFolder:
                folder.searchFolders.append(try getFolder(nid: tableRow.dwRowID))
            default:
                continue
            }
        }
        
        folder.children.sort { ($0.displayName ?? "") < ($1.displayName ?? "") }
        folder.searchFolders.sort { ($0.displayName ?? "") < ($1.displayName ?? "") }
        return folder
    }
    
    public struct MessageStore: MessageStorageInternal, CustomStringConvertible {
        internal let properties: PropertiesReader
        internal let file: PstFile
        
        internal init(properties: PropertiesReader, file: PstFile) {
            self.properties = properties
            self.file = file
        }
        
        public var description: String {
            return propertiesDescription
        }
    }
    
    public struct Folder: MessageStorageInternal, CustomStringConvertible {
        internal let nid: NID
        internal let properties: PropertiesReader
        internal let file: PstFile
        
        public private(set) var hasDetails: Bool = false
        /// The normal folders below this one.
        public internal(set) var children: [Folder] = []
        /// The search folders below this one. Their messages live in other folders.
        public internal(set) var searchFolders: [Folder] = []

        /// Whether this is a search folder ([MS-PST] 2.4.8.6.1).
        public var isSearchFolder: Bool {
            return nid.type == .searchFolder
        }
        
        internal init(nid: NID, properties: PropertiesReader, file: PstFile) {
            self.nid = nid
            self.properties = properties
            self.file = file
        }
        
        /// The folder's messages, from its contents table (a search folder's search contents table).
        /// PidTagContentCount is a stored counter, so the table is read even when it is zero.
        public func getMessages() throws -> [Message] {
            let tableNid = NID(type: isSearchFolder ? .searchContentsTable : .contentsTable, nid: nid)
            guard try file.ndb.lookupNode(nid: tableNid) != nil else {
                if (contentCount ?? 0) == 0 {
                    return []
                }

                throw PstReadError.noSuchNode(nid: tableNid.rawValue)
            }

            let table = try LTP.TableContext(ndb: file.ndb, nid: tableNid)
            return try table.getRows()
                .map { Message(folder: self, nid: $0.nid, properties: CalculatedProperties.message($0.properties, store: file.calculationStore, nid: $0.nid, isEmbedded: false, messageStatus: nil)) }
        }
        
        /// The folder's associated (FAI) messages. Search folders have none.
        public func getAssociatedContents() throws -> [Message] {
            let tableNid = NID(type: .assocContentsTable, nid: nid)
            if isSearchFolder, try file.ndb.lookupNode(nid: tableNid) == nil {
                return []
            }

            let table = try LTP.TableContext(ndb: file.ndb, nid: tableNid)
            return try table.getRows()
                .map { Message(folder: self, nid: $0.nid, properties: CalculatedProperties.message($0.properties, store: file.calculationStore, nid: $0.nid, isEmbedded: false, messageStatus: nil)) }
        }
        
        public func getFolderDetails() throws -> Folder {
            if hasDetails {
                return self
            }

            let propertyContext = try LTP.PropertyContext(ndb: file.ndb, nid: nid)
            var folder = Folder(nid: nid, properties: CalculatedProperties.folder(propertyContext.properties, store: file.calculationStore, nid: nid), file: file)
            folder.hasDetails = true
            return folder
        }
        
        public subscript(child: String) -> Folder? {
            return children.first { $0.displayName == child }
        }

        /// The folder, its subfolders and their messages. Parts that can't be read are described
        /// by their error instead.
        public var description: String {
            var s = propertiesDescription + "\n"

            for child in children {
                s += child.description
            }

            for (name, readMessages) in [("messages", getMessages), ("associated contents", getAssociatedContents)] {
                let messages: [Message]
                do {
                    messages = try readMessages()
                } catch {
                    s += "<unreadable \(name): \(error)>\n"
                    continue
                }

                for message in messages {
                    do {
                        s += try message.getMessageDetails().description
                    } catch {
                        s += message.description + "<unreadable message: \(error)>\n"
                    }
                }
            }

            return s
        }
    }
    
    public struct Message: MessageStorageInternal, CustomStringConvertible {
        /// Where a message's node is.
        internal enum Location {
            /// A top-level node in the NBT.
            case node
            /// [MS-PST] 2.4.6.2.2: a subnode of an attachment, in the attachment's subnode tree.
            case embedded(parentSubNodeTree: BTree<Node>)
        }

        /// The folder the message is in. For an embedded message, which has no folder of its own,
        /// this is the folder of the top-level message it is attached to.
        public let folder: Folder
        internal let nid: NID
        internal let location: Location
        internal let properties: PropertiesReader
        internal var file: PstFile {
            return folder.file
        }
        
        public private(set) var hasDetails: Bool = false
        
        public private(set) var recipients: [Recipient] = []
        public private(set) var attachments: [Attachment] = []
        
        internal init(folder: Folder, nid: NID, location: Location = .node, properties: PropertiesReader) {
            self.folder = folder
            self.nid = nid
            self.location = location
            self.properties = properties
        }

        /// Whether this message is attached to another message rather than stored in a folder.
        public var isEmbedded: Bool {
            if case .embedded = location {
                return true
            }

            return false
        }
        
        public func getMessageDetails() throws -> Message {
            if hasDetails {
                return self
            }
            
            let propertyContext: LTP.PropertyContext
            switch location {
            case .node:
                propertyContext = try LTP.PropertyContext(ndb: file.ndb, nid: nid)
            case .embedded(let parentSubNodeTree):
                propertyContext = try LTP.PropertyContext(ndb: file.ndb, nid: nid, subNodeTree: parentSubNodeTree)
            }

            // SPGET_MSGSTATUS: PidTagMessageStatus comes from the contents table row, not the PC.
            let messageStatus = properties.factory(id: CalculatedProperties.messageStatus)
            var message = Message(folder: folder, nid: nid, location: location, properties: CalculatedProperties.message(propertyContext.properties, store: file.calculationStore, nid: nid, isEmbedded: isEmbedded, messageStatus: messageStatus))
            message.hasDetails = true

            guard let subNodeTree = propertyContext.subNodeTree else {
                return message
            }
            
            /// [MS-PST] 2.4.5.3 Recipient Table
            /// The Recipient Table is a standard Table Context structure that is identified with an NID_TYPE of
            /// NID_TYPE_RECIPIENT_TABLE. With the exception of the recipient table template a Recipient Table
            /// resides in the subnode of a Message object node. It contains the list of Recipients of the Message
            /// object (one row per Recipient). A Recipient Table MUST exist for any Message object.
            if let _ = subNodeTree.lookup(key: UInt64(NID.SpecialInternal.recipientTable.rawValue)) {
                /// [MS-PST] 2.4.5.3.2 Message Object Recipient Tables
                /// Recipient Tables in actual Message objects contain all the columns in the recipient table template,
                /// plus a number of extra properties about its Recipients. Recipient properties are specified in [MSOXPROPS].
                let recipientTableContext = try LTP.TableContext(ndb: file.ndb, nid: NID.SpecialInternal.recipientTable, subNodeTree: subNodeTree)
                let rows = try recipientTableContext.getRows()
                message.recipients.reserveCapacity(rows.count)
                for row in rows {
                    let recipient = Recipient(message: message, properties: row.properties)
                    message.recipients.append(recipient)
                }
            }
            
            /// [MS-PST] 2.4.6 Attachment Objects
            /// An Attachment object is an arbitrary binary object that can be associated with (that is, attached to)
            /// a Message object. As illustrated in the diagram in section 2.4.6.3, Attachment objects are stored in
            /// the subnode of a Message object node, and are therefore only accessible through the Message object
            /// node.
            /// A Message object keeps track of its Attachment objects using an optional Attachment Table in its
            /// subnode. The Attachment Table is said to be optional because it only exists if a Message object has at
            /// least one Attachment object. The presence of Attachment objects is indicated in
            /// PidTagMessageFlags property in the Message object. The presence of Attachment objects is
            /// indicated by the MSGFLAG_HASATTACH (0x10) bit set to "1" in PidTagMessageFlags. If Attachment
            /// objects are present, then the Attachment Table can be accessed by scanning the subnode BTree of the
            /// Message object subnode to locate a subnode whose NID is NID_ATTACHMENT_TABLE. Each Message
            /// object MUST have at most one Attachment Table.
            /// While the Attachment Table lists all the Attachment objects of a Message object, The actual
            /// Attachment objects are stored in separate subnodes in the Message object (see the diagram in section
            /// 2.4.6.3). Attachment object subnodes are easily identified by having an NID_TYPE of
            /// NID_TYPE_ATTACHMENT. Each Attachment object subnode contains a PC with all the properties of the
            /// Attachment object, including a property that contains the actual binary data of the Attachment object.
            /// The number of Attachment object subnodes MUST match the number of rows in the Attachment Table.
            // The table is read whenever it exists, rather than trusting MSGFLAG_HASATTACH.
            if let _ = subNodeTree.lookup(key: UInt64(NID.SpecialInternal.attachmentTable.rawValue)) {
                /// [MS-PST] 2.4.6.1 Attachment Table
                /// The Attachment Table is a standard TC structure where each of its rows maps to an Attachment
                /// object. Each row contains sufficient metadata to identify or display a representation of the
                /// Attachment object, but the full Attachment object data is stored in a separate subnode. The
                /// Attachment table is optional, and can be absent from Message objects that do not contain any
                /// Attachment objects.
                do {
                    let attachmentTableContext = try LTP.TableContext(ndb: file.ndb, nid: NID.SpecialInternal.attachmentTable, subNodeTree: subNodeTree)
                    let rows = try attachmentTableContext.getRows()
                    message.attachments.reserveCapacity(rows.count)
                    
                    /// [MS-PST] 2.4.6.1.2 Message Object Attachment Tables
                    /// Attachment Tables in actual Message objects contain all the columns in the attachment table
                    /// template, plus a number of extra properties about its Attachment object. Attachment object
                    /// properties are specified in [MS-OXCMSG] and [MS-OXPROPS].
                    for row in rows {
                        /// [MS-PST] 2.4.6.1.3 Locating Attachment Object Nodes from the Attachment Table
                        /// Each row in the Attachment Table maps to an Attachment object subnode in the same way that a
                        /// Folder object contents table maps its rows to Message object nodes (see section 2.4.4.5.2). The
                        /// Attachment Table uses the RowIndex in the TC to map rows to Attachment object subnodes. In
                        /// particular, each dwRowID value contains the subnode NID of the Attachment object subnode that
                        /// corresponds to the row specified by dwRowIndex.
                        let attachment = Attachment(message: message, nid: row.nid, subNodeTree: subNodeTree, properties: CalculatedProperties.attachment(row.properties, store: file.calculationStore, nid: row.nid))
                        message.attachments.append(attachment)
                    }
                }
            }

            return message
        }
        
        public var description: String {
            var s = "--- Message ---\n"
            s += propertiesDescription
            for (offset, recipient) in recipients.enumerated() {
                s += "\n--- Recipient[\(offset)] ---\n"
                s += recipient.description
            }
            
            for (offset, attachment) in attachments.enumerated() {
                s += "\n--- Attachment[\(offset)] ---\n"
                do {
                    s += try attachment.getAttachmentDetails().description
                } catch {
                    s += attachment.description + "\n<unreadable attachment: \(error)>"
                }
            }
            
            return s + "\n"
        }
    }
    
    public struct Recipient: MessageStorageInternal, CustomStringConvertible {
        public let message: Message
        internal let properties: PropertiesReader
        internal var file: PstFile {
            return message.folder.file
        }
        
        internal init(message: Message, properties: PropertiesReader) {
            self.message = message
            self.properties = properties
        }
        
        public var description: String {
            return propertiesDescription
        }
    }
    
    public struct Attachment: MessageStorageInternal, CustomStringConvertible {
        public let message: Message
        internal let nid: NID
        internal let subNodeTree: BTree<Node>
        internal let properties: PropertiesReader
        internal var file: PstFile {
            return message.folder.file
        }
        
        public private(set) var hasDetails: Bool = false
        /// The attachment's own subnode tree and PtypObject references, once its PC has been read.
        private var attachmentSubNodeTree: BTree<Node>? = nil
        private var objectNids: [UInt16: () throws -> NID?] = [:]
        
        internal init(message: Message, nid: NID, subNodeTree: BTree<Node>, properties: PropertiesReader) {
            self.message = message
            self.nid = nid
            self.subNodeTree = subNodeTree
            self.properties = properties
        }
        
        public func getAttachmentDetails() throws -> Attachment {
            if hasDetails {
                return self
            }

            /// [MS-PST] 2.4.6.2 Attachment Object PC
            /// An Attachment object PC is a subnode with an NID_TYPE of NID_TYPE_ATTACHMENT, which
            /// contains all the information about an Attachment object. Because of the size of most Attachment
            /// objects being quite large, the binary data of the Attachment objects are stored in the subnode of the
            /// Attachment object node (which is itself a subnode of the Message object node), and often, a data
            /// tree is used to store the binary content. The number of Attachment object subnodes in a Message
            /// object MUST equal the number of rows in the Attachment Table.
            let propertyContext = try LTP.PropertyContext(ndb: file.ndb, nid: nid, subNodeTree: subNodeTree)
            var attachment = Attachment(message: message, nid: nid, subNodeTree: subNodeTree, properties: CalculatedProperties.attachment(propertyContext.properties, store: file.calculationStore, nid: nid))
            attachment.hasDetails = true
            attachment.attachmentSubNodeTree = propertyContext.subNodeTree
            attachment.objectNids = propertyContext.objectNids
            return attachment
        }

        /// The attached message, with its details, recipients and attachments read, or nil if
        /// this attachment isn't a message.
        ///
        /// [MS-PST] 2.4.6.2.2: PidTagAttachDataObject refers to a subnode of the attachment that is
        /// a fully formed message.
        public func getEmbeddedMessage() throws -> Message? {
            let details = try getAttachmentDetails()
            // PidTagAttachDataObject also holds OLE objects, which aren't messages. It shares ID
            // 0x3701 with PidTagAttachDataBinary; only its type (PtypObject) differs.
            guard details.attachMethod == .embeddedMessage,
                  let objectNid = details.objectNids[PropertyId.tagAttachDataBinary.rawValue],
                  let nid = try objectNid() else {
                return nil
            }

            guard let attachmentSubNodeTree = details.attachmentSubNodeTree else {
                throw PstReadError.noSuchNode(nid: nid.rawValue)
            }

            let message = Message(folder: self.message.folder, nid: nid, location: .embedded(parentSubNodeTree: attachmentSubNodeTree), properties: PropertiesReader(propertyFactories: [:]))
            return try message.getMessageDetails()
        }
        
        public var description: String {
            return propertiesDescription
        }
    }
}
