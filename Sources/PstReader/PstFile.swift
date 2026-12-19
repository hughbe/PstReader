//
//  PstFile.swift
//  
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import DataStream
import Foundation
import MAPI

/// An Outlook Personal Folders (.pst) or Offline Folders (.ost) file, ANSI or Unicode ([MS-PST]).
///
/// Opening a file reads its header and checks its password; folders, messages and values are read the first time
/// they're used, so opening a large file is quick. A `PstFile`, and the objects read from it, can be used from
/// several threads at once.
public final class PstFile: Sendable {
    /// The file's node database: its nodes, blocks and BTree pages, which everything else is read from.
    public let nodeDatabase: NodeDatabase
    private var ndb: NodeDatabase {
        return nodeDatabase
    }
    
    /// How to treat a file's password ([MS-PST] 2.4.3.3).
    ///
    /// A PST password protects nothing: the file's contents aren't encrypted with it, and only its CRC-32
    /// is stored ([MS-PST] 4.2). MS-PST still requires readers to check it, so by default a
    /// password-protected file only opens with its password.
    public enum PasswordOption: Sendable {
        /// Open the file if it has no password, or if this is its password.
        case password(String?)
        /// Open the file without checking its password, for example to recover or examine it.
        /// `isPasswordProtected` still says whether it has one.
        case ignoreProtection
    }

    /// How a file is read.
    public struct ReadingOptions: OptionSet, Sendable {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        /// Read as much of a damaged file as possible, for forensics and recovery.
        ///
        /// By default PstReader is strict: it rejects what MS-PST says is invalid, checks a file as Outlook
        /// does, and loses what a damaged part holds; see "Damaged files" in the README. A file that fails the
        /// checks Outlook makes when it opens one throws, and other damage throws from whatever needs it, or sets
        /// the `propertiesError`, `subfoldersError`, `recipientsError` or `attachmentsError` of the object it
        /// belongs to.
        ///
        /// With this option PstReader reads past that damage wherever it can: pages and blocks whose CRCs are
        /// wrong are read as they are, entries out of order are still found, wrong sizes and counts are replaced
        /// by what MS-PST requires, and a file is opened even if Outlook would refuse it. Each piece of damage it
        /// reads past is listed in `PstFile.problems`. Values read from damaged parts may be wrong.
        public static let recover = ReadingOptions(rawValue: 1 << 1)

        /// Reads damaged pages and blocks as they are, without checking their CRCs, but otherwise as strictly as
        /// by default. Tests use it to put damage inside a structure without recomputing its block's CRC.
        static let skipIntegrityChecks = ReadingOptions(rawValue: 1 << 0)
    }

    /// Initialize from a file URL using memory-mapped I/O.
    /// The file is not loaded entirely into memory — the OS pages data in/out on demand,
    /// allowing large PST files (multi-GB) to be opened without consuming equivalent RAM.
    ///
    /// Throws `PstReadError.passwordRequired` or `.incorrectPassword` if the file is
    /// password-protected and `password` isn't its password.
    public convenience init(contentsOf url: URL, password: String? = nil, options: ReadingOptions = []) throws {
        try self.init(contentsOf: url, password: .password(password), options: options)
    }

    /// Initialize from a file URL using memory-mapped I/O, choosing how to treat the file's password.
    public convenience init(contentsOf url: URL, password: PasswordOption, options: ReadingOptions = []) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var dataStream = DataStream(data)
        try self.init(dataStream: &dataStream, password: password, options: options)
    }

    /// Initialize from in-memory Data.
    /// Note: For large PST files, prefer `init(contentsOf:)` which uses memory-mapped I/O.
    ///
    /// Throws `PstReadError.passwordRequired` or `.incorrectPassword` if the file is
    /// password-protected and `password` isn't its password.
    public convenience init(data: Data, password: String? = nil, options: ReadingOptions = []) throws {
        try self.init(data: data, password: .password(password), options: options)
    }

    /// Initialize from in-memory Data, choosing how to treat the file's password.
    public convenience init(data: Data, password: PasswordOption, options: ReadingOptions = []) throws {
        var dataStream = DataStream(data)
        try self.init(dataStream: &dataStream, password: password, options: options)
    }

    /// Throws `PstReadError.passwordRequired` or `.incorrectPassword` if the file is
    /// password-protected and `password` isn't its password.
    public convenience init(dataStream: inout DataStream, password: String? = nil, options: ReadingOptions = []) throws {
        try self.init(dataStream: &dataStream, password: .password(password), options: options)
    }

    /// Reads a file from a stream.
    ///
    /// Throws `PstReadError.passwordRequired` or `.incorrectPassword` if the file is password-protected and
    /// `password` isn't `.ignoreProtection` or its password.
    /// A view of `original` that reads through `nodeDatabase` instead: a carving view, which also finds blocks the
    /// BBT doesn't reference.
    internal init(viewOf original: PstFile, nodeDatabase: NodeDatabase) {
        self.nodeDatabase = nodeDatabase
    }

    public init(dataStream: inout DataStream, password: PasswordOption, options: ReadingOptions = []) throws {
        self.nodeDatabase = try NodeDatabase(dataStream: &dataStream, checksIntegrity: !options.contains(.skipIntegrityChecks), recovers: options.contains(.recover))

        // Outlook's MSPST32 reads the message store and the receive folder table (NID 0x62B, [MS-PST] 2.4.1) when
        // it logs on, so it rejects a file in which either is damaged: not only their blocks, but also their
        // heaps, BTHs, table headers and values. It reads the receive folder table's rows in row matrix order,
        // without its row index. It also checks the root folder's data blocks. It doesn't read the three nodes'
        // subnode BTrees unless it needs a value in a subnode.
        if !options.contains(.skipIntegrityChecks) && !options.contains(.recover) {
            for nid in [NID.SpecialInternal.messageStore, NID.SpecialInternal.rootFolder, PstFile.receiveFolderTableNid] {
                try nodeDatabase.checkBlocks(nid: nid)
            }
            let store = try PropertyContext.read(nodeDatabase, nid: NID.SpecialInternal.messageStore).properties
            _ = try store.getAllProperties()
            let table = try TableContext.receiveFolderTable(nodeDatabase, nid: PstFile.receiveFolderTableNid)
            let receiveFolders = try table.getRows()
            for row in receiveFolders {
                _ = try row.properties.getAllProperties()
            }

            // MSPST32 refuses a PST whose message store doesn't store PidTagPstPassword as a PtypInteger32, with
            // MAPI_E_LOGON_FAILED, and one whose receive folder table doesn't have these columns, with these types,
            // with MAPI_E_EXTENDED_ERROR. Other columns, such as PidTagLtpRowId, may have any type.
            if !nodeDatabase.isOst {
                if store.storedType(id: PstPropertyId.tagPstPassword.rawValue) != 0x0003 {
                    throw PstReadError.missingProperty(property: .tagPstPassword)
                }
                let messageClass: UInt32 = nodeDatabase.type == .ansi ? 0x001A001E : 0x001A001F
                let tags = Set(table.tcInfo.rgTCOLDESC.map { UInt32($0.tag.id) << 16 | UInt32($0.tag.rawType) })
                for tag in [messageClass, 0x66050003] where !tags.contains(tag) {
                    throw PstReadError.missingColumn(nid: PstFile.receiveFolderTableNid.rawValue, tag: tag)
                }
                // It also refuses a file with a receive folder table row without a message class, with
                // MAPI_E_NOT_FOUND. The row's other cells may be missing.
                if let row = receiveFolders.first(where: { !$0.properties.hasProperty(id: 0x001A) }) {
                    throw PstReadError.missingCell(nid: PstFile.receiveFolderTableNid.rawValue, row: row.position, tag: messageClass)
                }
            }

            // Outlook 2003's MSPST32 reads the Name-to-ID-Map as it logs on ([MS-PST] 2.4.7). It refuses a file whose
            // map doesn't store PidTagNameidBucketCount as a PtypInteger32 from 1 to 0x1000, or its GUID, entry and
            // string streams as PtypBinary values it can read. It doesn't read the hash buckets.
            let names = try PropertyContext.read(nodeDatabase, nid: NamedPropertyMap.nid).properties
            if names.storedType(id: PstPropertyId.tagNameidBucketCount.rawValue) != 0x0003 {
                throw PstReadError.missingProperty(property: .tagNameidBucketCount)
            }
            let bucketCount = try names.getProperty(id: PstPropertyId.tagNameidBucketCount.rawValue) as? Int32
            guard let count = bucketCount, NamedPropertyMap.bucketCounts.contains(count) else {
                throw PstReadError.invalidNamedProperty(.invalidBucketCount(bucketCount))
            }
            for id in [PstPropertyId.tagNameidStreamGuid, .tagNameidStreamEntry, .tagNameidStreamString] {
                guard names.storedType(id: id.rawValue) == 0x0102 else {
                    throw PstReadError.missingProperty(property: id)
                }
                _ = try names.getProperty(id: id.rawValue)
            }
        }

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

    /// The damage a file opened with `.recover` has read past so far, each once, in the order it was found.
    /// PstReader reads only what's used, so this grows as more of the file is read; read everything first to
    /// list everything. Always empty without `.recover`.
    public var problems: [ReadProblem] {
        return ndb.problems
    }

    /// The receive folder table's NID ([MS-PST] 2.4.1).
    static let receiveFolderTableNid = NID(rawValue: 0x62B)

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
        guard !ndb.isOst, let value = (try? storeProperties?.getProperty(id: PstPropertyId.tagPstPassword.rawValue)) as? Int32, value != 0 else {
            return nil
        }
        // PidTagPstPassword is a PtypInteger32; the CRC is its bits.
        return UInt32(bitPattern: value)
    }

    /// [MS-PST] 2.4.3.3 and 5.3: the CRC-32 of the password text. Outlook hashes the password's ANSI bytes:
    /// every password in the test files is ASCII and matches its single-byte CRC. For other characters,
    /// both the Windows-1252 and the UTF-8 bytes are accepted, since the ANSI code page depends on the
    /// computer that set the password.
    internal static func passwordCRCs(_ password: String) -> [UInt32] {
        var crcs = [CRC32.compute(password.utf8)]
        if let ansi = CodePage.windows1252Bytes(password) {
            crcs.append(CRC32.compute(ansi))
        }
        return crcs
    }

    // The caches hold nothing that refers to the file, because the file's folders, messages and message store
    // keep it alive: a folder or message store held here would keep the file from ever being freed.
    private let namedPropertiesCache = Cached<Result<NamedPropertyMap, Error>>()
    private let messageStorePropertiesCache = Cached<PropertiesReader?>()
    private let storePropertiesCache = Cached<PropertiesReader?>()
    private let calculationStoreCache = Cached<CalculatedProperties.Store>()

    /// [MS-PST] 2.4.7: the Name-to-ID-Map, which gives each named property's name. Throws if the map's node, or
    /// its GUID or Entry Stream, can't be read.
    public func namedPropertyMap() throws -> NamedPropertyMap {
        return try namedPropertiesCache.get { Result { try NamedPropertyMap(ndb: ndb) } }.get()
    }

    /// The map, or nil if it can't be read, for descriptions and lookups by name.
    internal var namedProperties: NamedPropertyMap? {
        return try? namedPropertyMap()
    }
    
    /// Reads the root folder, or returns nil if it can't be read. Use `getRootFolder()` to see why.
    public var rootFolder: Folder? {
        return try? getRootFolder()
    }

    /// Reads the root folder. The folders below it are read when they're first needed.
    public func getRootFolder() throws -> Folder {
        return try getFolder(nid: NID.SpecialInternal.rootFolder)
    }

    /// Reads the IPM subtree, or returns nil if it can't be read. Use `getIpmSubtree()` to see why.
    public var ipmSubtree: Folder? {
        return try? getIpmSubtree()
    }

    /// Reads the IPM subtree: the folder that holds the folders a user sees, such as the Inbox. Outlook names it "Top
    /// of Personal Folders", and Outlook 2010 and later "Top of Outlook data file". It's the folder the message
    /// store's PidTagIpmSubtreeEntryId names, or, as Outlook 97's to 2003's MSPST32 find it when that entry ID names
    /// no folder in the file, the root folder's subfolder named "Top of Personal Folders".
    public func getIpmSubtree() throws -> Folder {
        guard let nid = calculationStore.ipmSubtree else {
            throw PstReadError.missingIpmSubtree
        }
        return try getFolder(nid: nid)
    }
    
    /// The message store: the file's own properties, such as its display name and the entry IDs of its special
    /// folders ([MS-PST] 2.4.3). Nil if they can't be read.
    public var messageStore: MessageStore? {
        let properties = messageStorePropertiesCache.get {
            storeProperties.map { CalculatedProperties.messageStore($0, store: calculationStore) }
        }
        return properties.map { MessageStore(properties: $0, file: self) }
    }

    /// The message store PC's stored properties.
    private var storeProperties: PropertiesReader? {
        return storePropertiesCache.get { (try? PropertyContext(ndb: ndb, nid: NID.SpecialInternal.messageStore))?.properties }
    }

    /// [MS-PST] 2.5: what calculated properties take from the message store and node tree.
    internal var calculationStore: CalculatedProperties.Store {
        return calculationStoreCache.get { CalculatedProperties.Store(properties: storeProperties ?? PropertiesReader(propertyFactories: [:]), ndb: ndb) }
    }
    
    /// Reads a folder. Its subfolders are read when they're first needed.
    public func getFolder(nid: NID) throws -> Folder {
        guard try nodeDatabase.node(nid) != nil else {
            throw PstReadError.noSuchNode(nid: nid.rawValue)
        }

        // As Outlook's MSPST32 does, a folder whose PC is damaged is still read, without its stored properties.
        let stored: PropertiesReader
        var propertiesError: Error? = nil
        var hasDetails = false
        do {
            let propertyContext = try PropertyContext.read(nodeDatabase, nid: nid)
            stored = propertyContext.properties
            propertiesError = propertyContext.subnodesError
            hasDetails = true
        } catch {
            stored = PropertiesReader(propertyFactories: [:])
            propertiesError = error
        }

        return Folder(nid: nid, properties: CalculatedProperties.folder(stored, store: calculationStore, nid: nid), file: self, hasDetails: hasDetails, propertiesError: propertiesError)
    }

    /// [MS-PST] 2.4.4.4: the hierarchy table lists a folder's sub-Folder objects, which are normal folders and
    /// search folders.
    fileprivate func readSubfolders(of folder: Folder) -> Folder.Subfolders {
        // [MS-PST] 2.4.8.6.1: a search folder has no hierarchy table.
        if folder.isSearchFolder {
            return Folder.Subfolders(children: [], searchFolders: [], error: nil)
        }
        
        // [MS-PST] 2.4.4.4: each row's PidTagLtpRowId is a subfolder's NID.
        let rows: LTP.TableContext.Rows
        do {
            rows = try TableContext(nodeDatabase, nid: NID(type: .hierarchyTable, nid: folder.nid)).objectRows()
        } catch {
            return Folder.Subfolders(children: [], searchFolders: [], error: error)
        }

        var children: [Folder] = []
        var searchFolders: [Folder] = []
        for tableRow in rows {
            let type = tableRow.nid.type
            guard type == .normalFolder || type == .searchFolder else {
                continue
            }

            // A subfolder that can't be found at all (its node, or the node BTree page holding it, is damaged)
            // is still listed, without properties or subfolders, so the rest of the tree is still read.
            let child: Folder
            do {
                child = try getFolder(nid: tableRow.nid)
            } catch {
                child = Folder(nid: tableRow.nid, properties: CalculatedProperties.folder(PropertiesReader(propertyFactories: [:]), store: calculationStore, nid: tableRow.nid), file: self, propertiesError: error, subfolders: Folder.Subfolders(children: [], searchFolders: [], error: error))
            }
            if type == .normalFolder {
                children.append(child)
            } else {
                searchFolders.append(child)
            }
        }
        
        children.sort { ($0.displayName ?? "") < ($1.displayName ?? "") }
        searchFolders.sort { ($0.displayName ?? "") < ($1.displayName ?? "") }
        return Folder.Subfolders(children: children, searchFolders: searchFolders, error: nil)
    }
    
    /// The message store's properties ([MS-PST] 2.4.3), including the ones MS-PST says a reader calculates.
    public struct MessageStore: MessageStorageInternal, CustomStringConvertible, Sendable {
        /// The object's properties: `propertyIds` lists them without reading any value, and `getAllProperties(unreadable:)`
        /// reads every value that can be read and says which couldn't.
        public let properties: PropertiesReader
        /// The file the object is in, whose `nodeDatabase` gives the blocks and nodes that store it.
        public let file: PstFile
        
        internal init(properties: PropertiesReader, file: PstFile) {
            self.properties = properties
            self.file = file
        }
        
        public var description: String {
            return propertiesDescription
        }
    }
    
    /// A folder. Its subfolders and messages are read when they're first needed, and a folder can be used from
    /// several threads at once.
    public final class Folder: MessageStorageInternal, CustomStringConvertible, Sendable {
        /// The folder's node in the node database.
        public let nid: NID
        /// The object's properties: `propertyIds` lists them without reading any value, and `getAllProperties(unreadable:)`
        /// reads every value that can be read and says which couldn't.
        public let properties: PropertiesReader
        /// The file the object is in, whose `nodeDatabase` gives the blocks and nodes that store it.
        public let file: PstFile
        
        /// Whether the folder's properties have been read. They have for every folder PstReader returns, unless
        /// they couldn't be read, when `propertiesError` says why.
        public let hasDetails: Bool
        /// Why the folder's properties couldn't all be read, if they couldn't. The folder is still listed, and its
        /// subfolders and messages are still read, as Outlook's MSPST32 does; its stored properties are missing.
        public let propertiesError: Error?

        /// A folder's subfolders, once its hierarchy table has been read.
        struct Subfolders {
            let children: [Folder]
            let searchFolders: [Folder]
            let error: Error?
        }
        private let subfolders = Cached<Subfolders>()

        /// The normal folders below this one, in order of display name. They're read the first time they're needed.
        /// They're the folders the hierarchy table lists, as Outlook's MSPST32 gives them, so in a damaged file one
        /// can be this folder or one above it. Code that walks the tree should skip a folder it has already read.
        public var children: [Folder] {
            return readSubfolders().children
        }
        /// The search folders below this one. Their messages live in other folders.
        public var searchFolders: [Folder] {
            return readSubfolders().searchFolders
        }
        /// Why the folder's hierarchy table couldn't be read, if it couldn't. The folder is still read,
        /// but `children` and `searchFolders` are then empty.
        public var subfoldersError: Error? {
            return readSubfolders().error
        }

        private func readSubfolders() -> Subfolders {
            return subfolders.get { file.readSubfolders(of: self) }
        }

        /// Whether this is a search folder ([MS-PST] 2.4.8.6.1).
        public var isSearchFolder: Bool {
            return nid.type == .searchFolder
        }
        
        internal init(nid: NID, properties: PropertiesReader, file: PstFile, hasDetails: Bool = false, propertiesError: Error? = nil, subfolders: Subfolders? = nil) {
            self.nid = nid
            self.properties = properties
            self.file = file
            self.hasDetails = hasDetails
            self.propertiesError = propertiesError
            if let subfolders = subfolders {
                _ = self.subfolders.get { subfolders }
            }
        }
        
        /// The folder's messages, from its contents table (a search folder's search contents table).
        /// PidTagContentCount is a stored counter, so the table is read even when it is zero.
        public func getMessages() throws -> [Message] {
            return Array(try messages())
        }

        /// The folder's messages, each read when it's used, from its contents table (a search folder's search
        /// contents table). PidTagContentCount is a stored counter, so the table is read even when it is zero.
        public func messages() throws -> Messages {
            let tableNid = NID(type: isSearchFolder ? .searchContentsTable : .contentsTable, nid: nid)
            guard try file.nodeDatabase.node(tableNid) != nil else {
                if (contentCount ?? 0) == 0 {
                    return Messages(folder: self, rows: nil)
                }

                throw PstReadError.noSuchNode(nid: tableNid.rawValue)
            }

            return try readTable(nid: tableNid)
        }

        private func readTable(nid tableNid: NID) throws -> Messages {
            return Messages(folder: self, rows: try TableContext(file.nodeDatabase, nid: tableNid).objectRows())
        }

        /// The folder's associated (FAI) messages. Search folders have none.
        public func getAssociatedContents() throws -> [Message] {
            return Array(try associatedContents())
        }

        /// The folder's associated (FAI) messages, each read when it's used. Search folders have none.
        public func associatedContents() throws -> Messages {
            let tableNid = NID(type: .assocContentsTable, nid: nid)
            if isSearchFolder, try file.nodeDatabase.node(tableNid) == nil {
                return Messages(folder: self, rows: nil)
            }

            return try readTable(nid: tableNid)
        }

        /// The folder with its properties read: the folder itself if `hasDetails` is true. Throws if they can't be
        /// read.
        public func getFolderDetails() throws -> Folder {
            if hasDetails {
                return self
            }

            let propertyContext = try PropertyContext.read(file.nodeDatabase, nid: nid)
            return Folder(nid: nid, properties: CalculatedProperties.folder(propertyContext.properties, store: file.calculationStore, nid: nid), file: file, hasDetails: true, propertiesError: propertyContext.subnodesError)
        }
        
        /// The first subfolder with this display name, or nil if there's none.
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
    
    /// A folder's messages, from one of its contents tables. Each message's properties are read when they're used.
    public struct Messages: RandomAccessCollection, Sendable {
        public let folder: Folder
        private let rows: LTP.TableContext.Rows?

        fileprivate init(folder: Folder, rows: LTP.TableContext.Rows?) {
            self.folder = folder
            self.rows = rows
        }

        public var startIndex: Int { 0 }
        public var endIndex: Int { rows?.count ?? 0 }

        public subscript(position: Int) -> Message {
            guard let rows = rows else {
                preconditionFailure("Index out of range")
            }

            let row = rows[position]
            return Message(folder: folder, nid: row.nid, properties: CalculatedProperties.message(row.properties, store: folder.file.calculationStore, nid: row.nid, isEmbedded: false, messageStatus: nil))
        }
    }
    
    /// A message, or another item in a folder, such as a contact or appointment ([MS-PST] 2.4.5).
    ///
    /// A message listed by a folder has only the values in the folder's contents table: its subject, sender,
    /// dates, size and so on. `getMessageDetails()` reads all of its properties, recipients and attachments.
    public struct Message: MessageStorageInternal, CustomStringConvertible, Sendable {
        /// Where a message's node is.
        internal enum Location {
            /// A top-level node in the NBT.
            case node
            /// Read from blocks the BBT doesn't reference, by `PstFile.recoverDeletedItems()`.
            case recovered
            /// [MS-PST] 2.4.6.2.2: a subnode of an attachment, in the attachment's subnode tree.
            case embedded(parentSubNodeTree: SubnodeTree)
        }

        /// The folder the message is in. For an embedded message, which has no folder of its own,
        /// this is the folder of the top-level message it is attached to. A recovered message has a folder only if
        /// the file still records which folder it was in, and that folder still exists.
        public let folder: Folder?
        /// The message's node: a node in the node database or, for an embedded message, a subnode of the
        /// attachment it's embedded in. A recovered message's node is known only if the NBT still has an entry for
        /// it; otherwise this is 0.
        public let nid: NID
        internal let location: Location
        /// The object's properties: `propertyIds` lists them without reading any value, and `getAllProperties(unreadable:)`
        /// reads every value that can be read and says which couldn't.
        public let properties: PropertiesReader
        /// The file the object is in, whose `nodeDatabase` gives the blocks and nodes that store it.
        public let file: PstFile

        /// Whether the message was read from blocks the BBT doesn't reference, by `PstFile.recoverDeletedItems()`.
        public var isRecovered: Bool {
            if case .recovered = location {
                return true
            }
            return false
        }
        
        /// Whether all of the message's properties, recipients and attachments have been read, by
        /// `getMessageDetails()`.
        public private(set) var hasDetails: Bool = false
        
        /// The message's recipients, once `getMessageDetails()` has read them.
        public private(set) var recipients: [Recipient] = []
        /// The message's attachments, once `getMessageDetails()` has read them. Each has only the values in the
        /// message's attachment table until `getAttachmentDetails()` reads the rest.
        public private(set) var attachments: [Attachment] = []
        /// Why some of the message's properties couldn't be read, if they couldn't: values stored in its
        /// subnodes are then missing. As Outlook's MSPST32 does, the rest of the message is still read.
        public private(set) var propertiesError: Error? = nil
        /// Why the message's recipient table couldn't be read, if it couldn't. `recipients` is then empty.
        public private(set) var recipientsError: Error? = nil
        /// Why the message's attachment table couldn't be read, if it couldn't. `attachments` is then empty.
        public private(set) var attachmentsError: Error? = nil
        
        internal init(folder: Folder, nid: NID, location: Location = .node, properties: PropertiesReader) {
            self.init(folder: folder, file: folder.file, nid: nid, location: location, properties: properties)
        }

        internal init(folder: Folder?, file: PstFile, nid: NID, location: Location, properties: PropertiesReader) {
            self.folder = folder
            self.file = file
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
        
        /// The message with all of its properties, recipients and attachments read: the message itself if
        /// `hasDetails` is true. Throws if its properties can't be read. A recipient or attachment table that
        /// can't be read sets `recipientsError` or `attachmentsError` instead.
        public func getMessageDetails() throws -> Message {
            if hasDetails {
                return self
            }
            
            let propertyContext: PropertyContext
            switch location {
            case .node, .recovered:
                propertyContext = try PropertyContext.read(file.nodeDatabase, nid: nid)
            case .embedded(let parentSubNodeTree):
                propertyContext = try PropertyContext.read(file.nodeDatabase, nid: nid, in: parentSubNodeTree)
            }

            // SPGET_MSGSTATUS: PidTagMessageStatus comes from the contents table row, not the PC.
            let messageStatus = properties.factory(id: CalculatedProperties.messageStatus)
            let message = Message(folder: folder, file: file, nid: nid, location: location, properties: CalculatedProperties.message(propertyContext.properties, store: file.calculationStore, nid: nid, isEmbedded: isEmbedded, messageStatus: messageStatus))
            return message.withDetails(from: propertyContext)
        }

        /// A recovered message, with its recipients and attachments: only the properties its PC stores, with none
        /// calculated, since a deleted message has no place in the file to calculate them from.
        internal static func recovered(_ propertyContext: PropertyContext, nid: NID, folder: Folder?, file: PstFile) -> Message {
            return Message(folder: folder, file: file, nid: nid, location: .recovered, properties: propertyContext.properties).withDetails(from: propertyContext)
        }

        /// This message, with its recipients and attachments read from `propertyContext`'s subnodes.
        private func withDetails(from propertyContext: PropertyContext) -> Message {
            var message = self
            message.hasDetails = true

            guard let subNodeTree = propertyContext.subnodes else {
                if let error = propertyContext.subnodesError {
                    message.propertiesError = error
                    message.recipientsError = error
                    message.attachmentsError = error
                }
                return message
            }
            
            /// [MS-PST] 2.4.5.3 Recipient Table
            /// The Recipient Table is a standard Table Context structure that is identified with an NID_TYPE of
            /// NID_TYPE_RECIPIENT_TABLE. With the exception of the recipient table template a Recipient Table
            /// resides in the subnode of a Message object node. It contains the list of Recipients of the Message
            /// object (one row per Recipient). A Recipient Table MUST exist for any Message object.
            if let _ = subNodeTree.node(NID.SpecialInternal.recipientTable) {
                /// [MS-PST] 2.4.5.3.2 Message Object Recipient Tables
                /// Recipient Tables in actual Message objects contain all the columns in the recipient table template,
                /// plus a number of extra properties about its Recipients. Recipient properties are specified in [MSOXPROPS].
                do {
                    let recipientTableContext = try TableContext(file.nodeDatabase, nid: NID.SpecialInternal.recipientTable, in: subNodeTree)
                    let rows = try recipientTableContext.getRows()
                    message.recipients.reserveCapacity(rows.count)
                    for row in rows {
                        let recipient = Recipient(message: message, properties: CalculatedProperties.recipient(row.properties))
                        message.recipients.append(recipient)
                    }
                } catch {
                    message.recipients = []
                    message.recipientsError = error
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
            if let _ = subNodeTree.node(NID.SpecialInternal.attachmentTable) {
                /// [MS-PST] 2.4.6.1 Attachment Table
                /// The Attachment Table is a standard TC structure where each of its rows maps to an Attachment
                /// object. Each row contains sufficient metadata to identify or display a representation of the
                /// Attachment object, but the full Attachment object data is stored in a separate subnode. The
                /// Attachment table is optional, and can be absent from Message objects that do not contain any
                /// Attachment objects.
                do {
                    let attachmentTableContext = try TableContext(file.nodeDatabase, nid: NID.SpecialInternal.attachmentTable, in: subNodeTree)
                    let rows = try attachmentTableContext.objectRows()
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
                        ///
                        /// The row's own PidTagLtpRowId holds the same NID ([MS-PST] 2.3.4.4.1). Where a damaged
                        /// file has them differ, this follows Outlook's MSPST32, which uses the row's own.
                        let attachment = Attachment(message: message, nid: row.nid, subNodeTree: subNodeTree, properties: CalculatedProperties.attachment(row.properties, store: file.calculationStore, nid: row.nid))
                        message.attachments.append(attachment)
                    }
                } catch {
                    message.attachments = []
                    message.attachmentsError = error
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
    
    /// A recipient of a message, from the message's recipient table ([MS-PST] 2.4.5.3).
    public struct Recipient: MessageStorageInternal, CustomStringConvertible, Sendable {
        /// The message the recipient belongs to.
        public let message: Message
        /// The object's properties: `propertyIds` lists them without reading any value, and `getAllProperties(unreadable:)`
        /// reads every value that can be read and says which couldn't.
        public let properties: PropertiesReader
        /// The file the object is in, whose `nodeDatabase` gives the blocks and nodes that store it.
        public var file: PstFile {
            return message.file
        }
        
        internal init(message: Message, properties: PropertiesReader) {
            self.message = message
            self.properties = properties
        }
        
        public var description: String {
            return propertiesDescription
        }
    }
    
    /// An attachment of a message ([MS-PST] 2.4.6).
    ///
    /// An attachment listed by a message has only the values in the message's attachment table: its size, file
    /// name, method and so on. `getAttachmentDetails()` reads the rest; `readData(_:)` and `writeData(to:)` read
    /// its data a piece at a time.
    public struct Attachment: MessageStorageInternal, CustomStringConvertible, Sendable {
        /// The message the attachment belongs to.
        public let message: Message
        /// The attachment's subnode, in its message's subnode BTree.
        public let nid: NID
        internal let subNodeTree: SubnodeTree
        /// The object's properties: `propertyIds` lists them without reading any value, and `getAllProperties(unreadable:)`
        /// reads every value that can be read and says which couldn't.
        public let properties: PropertiesReader
        /// The file the object is in, whose `nodeDatabase` gives the blocks and nodes that store it.
        public var file: PstFile {
            return message.file
        }
        
        /// Whether all of the attachment's properties have been read, by `getAttachmentDetails()`.
        public private(set) var hasDetails: Bool = false
        /// The attachment's own subnode tree and PtypObject references, once its PC has been read.
        private var attachmentSubNodeTree: SubnodeTree? = nil
        private var storedValues: LTP.PropertyContext.Values? = nil
        /// Why some of the attachment's properties couldn't be read, once its details have been read: values
        /// stored in its subnodes, such as its data or embedded message, are then missing.
        public private(set) var propertiesError: Error? = nil

        internal init(message: Message, nid: NID, subNodeTree: SubnodeTree, properties: PropertiesReader) {
            self.message = message
            self.nid = nid
            self.subNodeTree = subNodeTree
            self.properties = properties
        }
        
        /// The attachment with all of its properties read: the attachment itself if `hasDetails` is true. Throws if
        /// its properties can't be read.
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
            let propertyContext = try PropertyContext.read(file.nodeDatabase, nid: nid, in: subNodeTree)
            var attachment = Attachment(message: message, nid: nid, subNodeTree: subNodeTree, properties: CalculatedProperties.attachment(propertyContext.properties, store: file.calculationStore, nid: nid))
            attachment.hasDetails = true
            attachment.propertiesError = propertyContext.subnodesError
            attachment.attachmentSubNodeTree = propertyContext.subnodes
            attachment.storedValues = propertyContext.values
            return attachment
        }

        /// Reads the attachment's data (PidTagAttachDataBinary) a piece at a time, in order, without holding all
        /// of it in memory: each piece is at most one block, and is valid only during the call to `body`. The pieces
        /// together are `attachDataBinary`. Returns false, without calling `body`, if the attachment has no data.
        @discardableResult
        public func readData(_ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
            let details = try getAttachmentDetails()
            let id = PropertyId.tagAttachDataBinary.rawValue
            if let storedValues = details.storedValues, details.properties.isStored(id: id) {
                return try storedValues.readBinary(id: id, body)
            }

            // Not stored in the PC: whatever reading the property gives.
            guard let data = details.attachDataBinary else {
                return false
            }

            if !data.isEmpty {
                try data.withUnsafeBytes(body)
            }
            return true
        }

        /// Writes the attachment's data (PidTagAttachDataBinary) to a file, a piece at a time, without holding all
        /// of it in memory. Returns false, without creating the file, if the attachment has no data.
        @discardableResult
        public func writeData(to url: URL) throws -> Bool {
            // C's file functions, since FileHandle's throwing ones need macOS 10.15.
            func error() -> CocoaError {
                return CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
            }

            var file: UnsafeMutablePointer<FILE>? = nil
            func open() throws -> UnsafeMutablePointer<FILE> {
                if let file = file {
                    return file
                }
                guard let opened = fopen(url.path, "wb") else {
                    throw error()
                }

                file = opened
                return opened
            }

            do {
                let hasData = try readData { piece in
                    guard fwrite(piece.baseAddress!, 1, piece.count, try open()) == piece.count else {
                        throw error()
                    }
                }
                if hasData {
                    // An empty value is still a file.
                    _ = try open()
                }
                if let opened = file {
                    file = nil
                    guard fclose(opened) == 0 else {
                        throw error()
                    }
                }
                return hasData
            } catch {
                if let opened = file {
                    fclose(opened)
                }
                throw error
            }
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
                  let nid = try details.storedValues?.objectNid(id: PropertyId.tagAttachDataBinary.rawValue) else {
                return nil
            }

            guard let attachmentSubNodeTree = details.attachmentSubNodeTree else {
                throw PstReadError.noSuchNode(nid: nid.rawValue)
            }

            let message = Message(folder: self.message.folder, file: file, nid: nid, location: .embedded(parentSubNodeTree: attachmentSubNodeTree), properties: PropertiesReader(propertyFactories: [:]))
            return try message.getMessageDetails()
        }
        
        public var description: String {
            return propertiesDescription
        }
    }
}
