//
//  CalculatedProperties.swift
//
//  [MS-PST] 2.5: properties that are not stored as such, but derived from stored ones.
//

import Foundation
import MAPI

internal enum CalculatedProperties {
    static let subject: UInt16 = 0x0037
    static let subjectPrefix: UInt16 = 0x003D
    static let conversationTopic: UInt16 = 0x0070
    static let displayBcc: UInt16 = 0x0E02
    static let displayCc: UInt16 = 0x0E03
    static let displayTo: UInt16 = 0x0E04
    static let messageFlags: UInt16 = 0x0E07
    static let messageSize: UInt16 = 0x0E08
    static let parentEntryId: UInt16 = 0x0E09
    static let messageRecipients: UInt16 = 0x0E12
    static let messageAttachments: UInt16 = 0x0E13
    static let messageStatus: UInt16 = 0x0E17
    static let hasAttachments: UInt16 = 0x0E1B
    static let normalizedSubject: UInt16 = 0x0E1D
    static let rtfInSync: UInt16 = 0x0E1F
    static let attachNumber: UInt16 = 0x0E21
    static let instanceKey: UInt16 = 0x0FF6
    static let mappingSignature: UInt16 = 0x0FF8
    static let recordKey: UInt16 = 0x0FF9
    static let storeRecordKey: UInt16 = 0x0FFA
    static let storeEntryId: UInt16 = 0x0FFB
    static let objectType: UInt16 = 0x0FFE
    static let entryId: UInt16 = 0x0FFF
    static let body: UInt16 = 0x1000
    static let rtfCompressed: UInt16 = 0x1009
    static let html: UInt16 = 0x1013
    static let conversationIndex: UInt16 = 0x0071
    static let rowid: UInt16 = 0x3000
    static let attachData: UInt16 = 0x3701
    static let attachMethod: UInt16 = 0x3705
    static let attachSize: UInt16 = 0x0E20
    static let renderingPosition: UInt16 = 0x370B
    static let messageClass: UInt16 = 0x001A
    static let creationTime: UInt16 = 0x3007
    static let lastModificationTime: UInt16 = 0x3008
    static let searchKey: UInt16 = 0x300B
    static let conversationId: UInt16 = 0x3013
    static let conversationIndexTracking: UInt16 = 0x3016
    static let storeState: UInt16 = 0x340E
    static let storeProvider: UInt16 = 0x3414
    static let receiveFolderSettings: UInt16 = 0x3415
    static let ipmSubtreeEntryId: UInt16 = 0x35E0
    static let displayName: UInt16 = 0x3001
    static let folderType: UInt16 = 0x3601
    static let contentCount: UInt16 = 0x3602
    static let contentUnreadCount: UInt16 = 0x3603
    static let subfolders: UInt16 = 0x360A
    static let containerHierarchy: UInt16 = 0x360E
    static let containerContents: UInt16 = 0x360F
    static let folderAssociatedContent: UInt16 = 0x3610
    static let contentFilterSpamConfidenceLevel: UInt16 = 0x4076
    static let secureSubmitFlags: UInt16 = 0x65C6
    static let pstBestBodyProptag: UInt16 = 0x661D
    static let pstHiddenCount: UInt16 = 0x6635
    static let pstHiddenUnread: UInt16 = 0x6636
    static let pstIpmsubTreeDescendant: UInt16 = 0x6705
    static let ltpRowId: UInt16 = 0x67F2
    static let ltpRowVer: UInt16 = 0x67F3

    /// SPGET_UIDPROVIDER. MS-PST says it's the message store's PidTagRecordKey, but MSPST32 gives the Personal
    /// Folders provider's own MAPIUID, as MAPI defines PidTagStoreProvider ([MS-OXPROPS] 2.1037), in Unicode files
    /// as in ANSI ones.
    static let pstProviderUid = Data([0x4E, 0x49, 0x54, 0x41, 0xF9, 0xBF, 0xB8, 0x01, 0x00, 0xAA, 0x00, 0x37, 0xD9, 0x6E, 0x00, 0x00])
    /// PidTagAttachMethod's afEmbeddedMessage.
    static let afEmbeddedMessage: Int32 = 5

    /// mfHasAttach in PidTagMessageFlags.
    static let mfHasAttach: UInt32 = 0x10

    /// [MS-OXCSTOR] 2.2.1.5.2 STORE_HAS_SEARCHES.
    static let storeHasSearches: Int32 = 0x01000000

    /// PidTagObjectType values ([MS-OXCPRPT] 2.2.1.7).
    enum ObjectType: Int32 {
        case store = 0x00000001
        case folder = 0x00000003
        case message = 0x00000005
        case attachment = 0x00000007
    }

    /// PidTagFolderType values ([MS-OXCFOLD] 2.2.2.2.1.2).
    enum FolderType: Int32 {
        case root = 0
        case generic = 1
        case search = 2
    }

    /// What the calculated properties of every object take from the message store and node tree.
    ///
    /// Calculated properties are computed only where the file doesn't store the property: some
    /// files written by Exchange do store them, with values that differ from the computed ones (for
    /// example attachment numbers 0, 1, 2 rather than NIDs), and those values are kept.
    struct Store {
        /// The PST's provider UID: PidTagRecordKey of the message store PC (SPGET_UIDPROVIDER).
        let providerUid: Data?
        /// PidTagEntryId of the message store PC (SPGET_STOREEID), if the file stores one.
        let storeEntryId: Data?
        /// Whether the NID_SEARCH_ACTIVITY_LIST node exists (SPGET_STORESTATE).
        let hasSearches: Bool
        /// The IPM subtree folder, which the message store's PidTagIpmSubTreeEntryId names (`defaultFolders`).
        let ipmSubtree: NID?
        /// The folder each of the message store's default folder entry IDs names, as MSPST32 finds it when it logs
        /// on, or nil where it finds none (`DefaultFolder`).
        let defaultFolders: [UInt16: NID?]
        let isUnicode: Bool
        /// The node's parent NID from the node BTree, or nil if it isn't a node there.
        let parentOf: @Sendable (NID) -> NID?

        init(providerUid: Data?, storeEntryId: Data?, hasSearches: Bool, ipmSubtree: NID?, defaultFolders: [UInt16: NID?] = [:], isUnicode: Bool, parentOf: @escaping @Sendable (NID) -> NID?) {
            self.providerUid = providerUid
            self.storeEntryId = storeEntryId
            self.hasSearches = hasSearches
            self.ipmSubtree = ipmSubtree
            self.defaultFolders = defaultFolders
            self.isUnicode = isUnicode
            self.parentOf = parentOf
        }

        init(properties: PropertiesReader, ndb: NDB) {
            self.providerUid = (try? properties.getProperty(id: CalculatedProperties.recordKey)) as? Data
            self.storeEntryId = (try? properties.getProperty(id: CalculatedProperties.entryId)) as? Data
            self.hasSearches = (try? ndb.lookupNode(nid: NID.SpecialInternal.searchActivityList)) != nil
            let defaultFolders = DefaultFolder.find(properties: properties, providerUid: providerUid, ndb: ndb)
            self.defaultFolders = defaultFolders
            self.ipmSubtree = defaultFolders[CalculatedProperties.ipmSubtreeEntryId] ?? nil
            self.isUnicode = ndb.type.isUnicode
            self.parentOf = { nid in
                guard let node = try? ndb.lookupNode(nid: nid) else {
                    return nil
                }

                return node.parent
            }
        }

        /// [MS-PST] 2.4.3.2: the EntryID of a node is four zero flag bytes, the provider UID and
        /// the NID.
        func entryId(_ nid: NID) -> Data? {
            guard let providerUid = providerUid else {
                return nil
            }

            var data = Data(count: 4)
            data.append(providerUid)
            data.append(CalculatedProperties.littleEndian(nid.rawValue))
            return data
        }

        /// SPGET_IPMSUBTREE_DESC: whether the IPM subtree is an ancestor of the node.
        func isIpmSubtreeDescendant(_ nid: NID) -> Bool {
            guard let ipmSubtree = ipmSubtree else {
                return false
            }

            var current = parentOf(nid)
            var steps = 0
            while let node = current, steps < 256 {
                if node.rawValue == ipmSubtree.rawValue {
                    return true
                }
                // The root folder is its own parent.
                let parent = parentOf(node)
                if parent?.rawValue == node.rawValue {
                    return false
                }
                current = parent
                steps += 1
            }

            return false
        }
    }

    /// The message store's default folders. As MSPST32 logs on, it opens the folder each one's entry ID names. If
    /// the entry ID isn't stored, or doesn't name a folder in the file, it opens the folder with the default name in
    /// the parent folder's hierarchy table, creates one if there's none, and stores that folder's entry ID instead.
    /// An entry ID names a folder if it's PtypBinary, 24 bytes long, with zero flags, the store's provider UID and
    /// the NID of a folder's node. Outlook 97's to 2010's MSPST32 do this. The IPM subtree's default name is "Top of
    /// Personal Folders" in Outlook 97 to 2007, and "Top of Outlook data file" in Outlook 2010, so each creates a new
    /// IPM subtree in a file another wrote. PstReader looks for both names, Outlook 97's to 2007's first.
    enum DefaultFolder {
        /// Each property, its folder's default names, and whether its parent is the IPM subtree rather than the
        /// root folder. The IPM subtree comes first, as the others may need it.
        static let all: [(id: UInt16, names: [String], inIpmSubtree: Bool)] = [
            (0x35E0, ["Top of Personal Folders", "Top of Outlook data file"], false),
            (0x35E2, ["Outbox"], true),
            (0x35E3, ["Deleted Items"], true),
            (0x35E4, ["Sent Items"], true),
            (0x35E5, ["IPM_VIEWS"], false),
            (0x35E6, ["IPM_COMMON_VIEWS"], false),
            (0x35E7, ["Search Root"], false),
        ]

        static func find(properties: PropertiesReader, providerUid: Data?, ndb: NodeDatabase) -> [UInt16: NID?] {
            var found: [UInt16: NID?] = [:]
            for folder in all {
                if let nid = named(by: (try? properties.getProperty(id: folder.id)) ?? nil, providerUid: providerUid, ndb: ndb) {
                    found[folder.id] = nid
                    continue
                }
                let parent = folder.inIpmSubtree ? found[CalculatedProperties.ipmSubtreeEntryId] ?? nil : NID.SpecialInternal.rootFolder
                let named: NID? = parent.flatMap { parent in
                    folder.names.lazy.compactMap { subfolder(named: $0, of: parent, ndb: ndb) }.first
                }
                found[folder.id] = .some(named)
            }
            return found
        }

        /// The folder an entry ID names, if MSPST32 would open it.
        static func named(by value: Any?, providerUid: Data?, ndb: NodeDatabase) -> NID? {
            guard let data = value as? Data, data.count == 24, let providerUid = providerUid,
                  data.prefix(4).allSatisfy({ $0 == 0 }), data.dropFirst(4).prefix(16) == providerUid else {
                return nil
            }
            let nid = NID(rawValue: data.suffix(4).enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
            guard nid.type == .normalFolder || nid.type == .searchFolder, (try? ndb.lookupNode(nid: nid)) ?? nil != nil else {
                return nil
            }
            return nid
        }

        /// The folder a row of the parent's hierarchy table gives this display name, without regard to case.
        static func subfolder(named name: String, of parent: NID, ndb: NodeDatabase) -> NID? {
            guard let rows = try? TableContext(ndb, nid: NID(type: .hierarchyTable, nid: parent)).objectRows() else {
                return nil
            }
            for row in rows where row.nid.type == .normalFolder || row.nid.type == .searchFolder {
                if let displayName = (try? row.properties.getProperty(id: CalculatedProperties.displayName)) as? String,
                   displayName.caseInsensitiveCompare(name) == .orderedSame {
                    return row.nid
                }
            }
            return nil
        }
    }

    static func littleEndian(_ value: UInt32) -> Data {
        return Data([UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 24)])
    }

    static let stringTypes: Set<UInt16> = [0x001E, 0x001F]

    /// MSPST32 reads the properties [MS-PST] 2.4.4.1.1, 2.4.5.1.1 and 2.4.6.2.1 require, and some others it
    /// calculates from, with one type. Outlook 97's to 2003's give `MAPI_E_NOT_FOUND` for such a property
    /// stored with any other type, and PstReader gives no value. Returns the properties it removed.
    private static func removeWrongTypes(_ types: [UInt16: Set<UInt16>], _ builder: inout Builder) -> Set<UInt16> {
        var removed: Set<UInt16> = []
        for (id, expected) in types {
            if let type = builder.properties.storedType(id: id), !expected.contains(type) {
                builder.remove(id)
                removed.insert(id)
            }
        }
        return removed
    }

    /// Collects calculated properties, keeping any the file stores.
    private struct Builder {
        let properties: PropertiesReader
        var listed: [UInt16: @Sendable () throws -> Any?] = [:]
        var unlisted: [UInt16: @Sendable () throws -> Any?] = [:]

        init(_ properties: PropertiesReader) {
            self.properties = properties
        }

        /// Adds a property listed in enumerations (List behavior ALWAYS), unless it's stored.
        mutating func always(_ id: UInt16, _ value: @escaping @Sendable () throws -> Any?) {
            if !properties.hasProperty(id: id) {
                listed[id] = value
            }
        }

        /// Adds a property that can be read but isn't listed (List behavior NEVER, or ALLOW for a
        /// property that isn't stored), unless it's stored.
        mutating func never(_ id: UInt16, _ value: @escaping @Sendable () throws -> Any?) {
            if !properties.hasProperty(id: id) {
                unlisted[id] = value
            }
        }

        /// Keeps a stored property readable, but leaves it out of enumerations.
        mutating func hide(_ id: UInt16) {
            if properties.hasProperty(id: id) {
                let properties = self.properties
                unlisted[id] = { try properties.getProperty(id: id) }
            }
        }

        /// Gives a stored property no value, and leaves it out of enumerations.
        mutating func remove(_ id: UInt16) {
            unlisted[id] = { nil }
        }

        /// Replaces a stored property with a value calculated from it.
        mutating func replace(_ id: UInt16, _ value: @escaping @Sendable () throws -> Any?) {
            listed[id] = value
        }

        func build() -> PropertiesReader {
            return properties.adding(listed, unlisted: unlisted)
        }

        func get(_ id: UInt16) throws -> Any? {
            return try properties.getProperty(id: id)
        }
    }

    /// The properties every object has: SPGET_MAPSIG, SPGET_UIDRESOURCE, SPGET_STOREEID,
    /// SPGET_OBJECTTYPE and, given its node, SPGET_RECORDKEY, SPGET_EID and SPGET_PARENTEID.
    ///
    /// - hasEntryId: whether the object is a node that can be opened by EntryID. MS-PST lists
    ///   PidTagEntryId for embedded messages too, but their NID is a subnode's, so an EntryID made
    ///   from it would name a different node, or none; MSPST32 gives none, and lists no record key.
    private static func addCommon(_ builder: inout Builder, store: Store, objectType: ObjectType, nid: NID?, parent: NID?, hasEntryId: Bool) {
        if let providerUid = store.providerUid {
            builder.always(mappingSignature) { providerUid }
            // MS-PST's SPGET_UIDRESOURCE gives the store's EntryID, but MSPST32 gives its record key,
            // as MAPI defines PidTagStoreRecordKey ([MS-OXPROPS] 2.1034).
            builder.always(storeRecordKey) { providerUid }
        }
        if let storeEntryId = store.storeEntryId {
            builder.always(CalculatedProperties.storeEntryId) { storeEntryId }
        }
        builder.always(CalculatedProperties.objectType) { objectType.rawValue }
        if let nid = nid {
            let recordKey = littleEndian(nid.rawValue)
            if hasEntryId {
                builder.always(CalculatedProperties.recordKey) { recordKey }
                if let entryId = store.entryId(nid) {
                    builder.always(CalculatedProperties.entryId) { entryId }
                }
            } else {
                builder.never(CalculatedProperties.recordKey) { recordKey }
            }
        }
        if let parent = parent, let entryId = store.entryId(parent) {
            builder.always(parentEntryId) { entryId }
        }
    }

    /// [MS-PST] 2.5.2.1: the message store's calculated properties.
    static func messageStore(_ properties: PropertiesReader, store: Store) -> PropertiesReader {
        var builder = Builder(properties)
        addCommon(&builder, store: store, objectType: .store, nid: nil, parent: nil, hasEntryId: false)
        if let storeEntryId = store.storeEntryId {
            builder.always(entryId) { storeEntryId }
        }
        let hasSearches = store.hasSearches
        builder.always(storeState) { hasSearches ? storeHasSearches : Int32(0) }
        builder.always(storeProvider) { pstProviderUid }
        builder.never(receiveFolderSettings) { true }
        // The default folders' entry IDs, as MSPST32 gives them (DefaultFolder). Where it would create a folder,
        // there's no value.
        for folder in DefaultFolder.all {
            guard let found = store.defaultFolders[folder.id] else {
                continue
            }
            if let nid = found, let entryId = store.entryId(nid) {
                builder.replace(folder.id) { entryId }
            } else {
                builder.remove(folder.id)
            }
        }
        return builder.build()
    }

    // The properties MS-PST gives SPGET_TRUE are PtypObject ones, which MAPI opens rather than reads, such as
    // PidTagMessageRecipients, the recipient table. MS-PST and MSPST32 list them; PstReader doesn't, as it doesn't
    // list an embedded message's PidTagAttachDataObject, but getProperty gives MS-PST's value, true.

    /// [MS-PST] 2.5.2.2: a Folder object's calculated properties.
    static func folder(_ properties: PropertiesReader, store: Store, nid: NID) -> PropertiesReader {
        var builder = Builder(properties)
        addCommon(&builder, store: store, objectType: .folder, nid: nid, parent: store.parentOf(nid), hasEntryId: true)
        // MS-PST lists PidTagStoreProvider on every object. Outlook 2002's MSPST32 lists it on folders and
        // messages, and Outlook 97's to 2000's only on the message store.
        builder.always(storeProvider) { pstProviderUid }
        // SPGET_TRUE.
        for id in [containerHierarchy, containerContents, folderAssociatedContent] {
            builder.never(id) { true }
        }

        let folderType: FolderType = nid == NID.SpecialInternal.rootFolder ? .root : nid.type == .searchFolder ? .search : .generic
        builder.always(CalculatedProperties.folderType) { folderType.rawValue }

        let wrongType = removeWrongTypes([displayName: stringTypes, contentCount: [0x0003], contentUnreadCount: [0x0003], subfolders: [0x000B]], &builder)

        // SPGET_CONTENT_COUNT and SPGET_UNREAD_COUNT: the stored count less PidTagPstHiddenCount
        // or PidTagPstHiddenUnread.
        for (count, hidden) in [(contentCount, pstHiddenCount), (contentUnreadCount, pstHiddenUnread)] where !wrongType.contains(count) && properties.hasProperty(id: count) && properties.hasProperty(id: hidden) {
            builder.replace(count) {
                guard let total = try properties.getProperty(id: count) as? Int32 else {
                    return try properties.getProperty(id: count)
                }
                guard let hiddenCount = try properties.getProperty(id: hidden) as? Int32, hiddenCount > 0 else {
                    return total
                }

                return total - min(total, hiddenCount)
            }
        }

        let isDescendant: @Sendable () -> Bool = { store.isIpmSubtreeDescendant(nid) }
        builder.never(pstIpmsubTreeDescendant) { isDescendant() }
        return builder.build()
    }

    /// [MS-PST] 2.5.2.3 and 2.5.2.4: a Message object's calculated properties.
    /// - nid: the message's NID, which for an embedded message is a subnode.
    /// - isEmbedded: an embedded message has no node in the node BTree, so no parent EntryID.
    /// - messageStatus: PidTagMessageStatus from the row of the parent folder's contents table
    ///   (SPGET_MSGSTATUS), when the message came from one.
    static func message(_ properties: PropertiesReader, store: Store, nid: NID, isEmbedded: Bool, messageStatus: (@Sendable () throws -> Any?)?) -> PropertiesReader {
        var builder = Builder(properties)
        addCommon(&builder, store: store, objectType: .message, nid: nid, parent: isEmbedded ? nil : store.parentOf(nid), hasEntryId: !isEmbedded)
        // As for a folder. Outlook 2002's MSPST32 doesn't list it on an embedded message.
        if isEmbedded {
            builder.never(storeProvider) { pstProviderUid }
        } else {
            builder.always(storeProvider) { pstProviderUid }
        }
        // SPGET_TRUE.
        for id in [messageRecipients, messageAttachments] {
            builder.never(id) { true }
        }

        // Besides the required properties, MSPST32 reads PidTagSubject, the display recipients and the bodies with
        // one type. Outlook 97's to 2002's give a body stored with another type as stored; Outlook 2003's gives
        // it as MAPI_E_NOT_FOUND, as PstReader does. Outlook 2003's reads PidTagHtml stored as PtypString8, an
        // older form of the property, as binary; PstReader gives it as stored, as the earlier versions do.
        let wrongType = removeWrongTypes([
            messageClass: stringTypes, subject: stringTypes, messageFlags: [0x0003], messageSize: [0x0003],
            creationTime: [0x0040], lastModificationTime: [0x0040], searchKey: [0x0102],
            displayBcc: stringTypes, displayCc: stringTypes, displayTo: stringTypes,
            body: stringTypes, rtfCompressed: [0x0102], html: [0x0102, 0x001E],
        ], &builder)
        let has: (UInt16) -> Bool = { properties.hasProperty(id: $0) && !wrongType.contains($0) }

        // SPGET_SUBJECT, SPGET_SUBJECTPREFIX and SPGET_NORMALIZESUBJECT are all derived from
        // PidTagSubject.
        if has(subject) {
            // Split once, for all three.
            let split = Cached<SubjectParts?>()
            let parts: @Sendable () throws -> SubjectParts? = {
                try split.get { (try properties.getProperty(id: subject) as? String).map(SubjectParts.init(stored:)) }
            }
            builder.replace(subject) { try parts()?.subject }
            builder.replace(subjectPrefix) { try parts()?.prefix }
            builder.replace(normalizedSubject) { try parts()?.normalizedSubject }
        }

        // SPGET_DISPLAY: the stored value, or an empty string.
        for id in [displayBcc, displayCc, displayTo] {
            if wrongType.contains(id) {
                builder.replace(id) { "" }
            } else {
                builder.always(id) { "" }
            }
        }

        // SPGET_HASATTACH: true if PidTagMessageFlags contains mfHasAttach.
        if has(messageFlags) {
            builder.replace(hasAttachments) {
                guard let flags = try properties.getProperty(id: messageFlags) as? Int32 else {
                    return nil
                }

                return UInt32(bitPattern: flags) & mfHasAttach != 0
            }
        }

        // SPGET_MSGSTATUS, List behavior ALLOW: the contents table's value, listed only if the
        // message's PC stores the property too.
        if let messageStatus = messageStatus {
            if properties.hasProperty(id: CalculatedProperties.messageStatus) {
                builder.replace(CalculatedProperties.messageStatus, messageStatus)
            } else {
                builder.unlisted[CalculatedProperties.messageStatus] = messageStatus
            }
        }

        // SPGET_RTF_IN_SYNC. MS-PST gives true only if there is an RTF body and a stored PidTagRtfInSync is true.
        // Outlook 97's to 2002's MSPST32 give a stored value as it is, and list it only then. Outlook 2003's and
        // 2007's never store it and list it on every message. Outlook 2003's ignores a stored value and gives true
        // if the message has an RTF body, or has no body at all: no plain text and no HTML. Outlook 2007's gives a
        // stored value as stored, and otherwise Outlook 2003's value. When the RTF body can't be read, Outlook
        // 2003's still gives true, and Outlook 2007's gives the RTF body's error, whether the value is stored or
        // not. PstReader gives Outlook 2007's.
        let hasRtf = has(rtfCompressed)
        let hasHtml = has(html)
        let hasBody = has(body)
        if properties.hasProperty(id: rtfInSync) {
            if hasRtf {
                builder.replace(rtfInSync) {
                    _ = try properties.getProperty(id: rtfCompressed)
                    return try properties.getProperty(id: rtfInSync)
                }
            }
        } else {
            builder.always(rtfInSync) {
                if hasRtf {
                    _ = try properties.getProperty(id: rtfCompressed)
                    return true
                }
                return !hasBody && !hasHtml
            }
        }

        // SPGET_CONVERSATION_ID ([MS-PST] 5.4). Its List behavior is ALLOW, and it's never stored.
        builder.never(conversationId) {
            return computeConversationId(index: try properties.getProperty(id: conversationIndex) as? Data,
                                         topic: try properties.getProperty(id: conversationTopic) as? String,
                                         tracking: try properties.getProperty(id: conversationIndexTracking) as? Bool ?? false)
        }

        // SPGET_CONTENT_FILTER_SCL and SPGET_SECURE_SUBMIT_FLAGS return zero.
        builder.never(contentFilterSpamConfidenceLevel) { Int32(0) }
        builder.never(secureSubmitFlags) { Int32(0) }

        // SPGET_BB_PROPTAG: the tag of the best body, RTF (if in sync), then HTML, then plain text.
        let bodyType: UInt32 = store.isUnicode ? 0x001F : 0x001E
        builder.never(pstBestBodyProptag) { () -> Any? in
            let tag: UInt32
            if hasRtf, (try? properties.getProperty(id: rtfInSync)) as? Bool == true {
                tag = UInt32(rtfCompressed) << 16 | 0x0102
            } else if hasHtml {
                tag = UInt32(html) << 16 | 0x0102
            } else if hasBody {
                tag = UInt32(body) << 16 | bodyType
            } else if hasRtf {
                tag = UInt32(rtfCompressed) << 16 | 0x0102
            } else {
                return nil
            }

            // PidTagPstBestBodyProptag is a PtypInteger32: the tag's bits, signed.
            return Int32(bitPattern: tag)
        }

        return builder.build()
    }

    /// [MS-PST] 2.5.2.5: an Attachment object's calculated properties.
    static func attachment(_ properties: PropertiesReader, store: Store, nid: NID) -> PropertiesReader {
        var builder = Builder(properties)
        // MS-PST and MSPST32 give an attachment no EntryID: it can't be opened by one.
        addCommon(&builder, store: store, objectType: .attachment, nid: nil, parent: nil, hasEntryId: false)
        builder.always(recordKey) { littleEndian(nid.rawValue) }
        // SPGET_LONGNID
        builder.always(attachNumber) { Int32(bitPattern: nid.rawValue) }
        builder.never(secureSubmitFlags) { Int32(0) }
        _ = removeWrongTypes([attachSize: [0x0003], attachMethod: [0x0003], renderingPosition: [0x0003]], &builder)
        // An embedded message's PidTagAttachDataObject is the message, read with getEmbeddedMessage,
        // not a value: as in MsgReader, reading it gives nil, rather than the bytes of its PC.
        if properties.hasProperty(id: attachData), (try? properties.getProperty(id: attachMethod)) as? Int32 == afEmbeddedMessage {
            builder.remove(attachData)
        }
        return builder.build()
    }

    /// A recipient's properties, as MSPST32 gives them: PidTagRowid and PidTagInstanceKey from the
    /// row's PidTagLtpRowId, which with PidTagLtpRowVer is the recipient table's own bookkeeping
    /// ([MS-PST] 2.4.5.3.1), so readable but not listed.
    static func recipient(_ properties: PropertiesReader) -> PropertiesReader {
        var builder = Builder(properties)
        if let rowId = (try? properties.getProperty(id: ltpRowId)) as? Int32 {
            builder.always(rowid) { rowId }
            let key = UInt32(bitPattern: rowId)
            builder.always(instanceKey) { Data([UInt8(truncatingIfNeeded: key >> 24), UInt8(truncatingIfNeeded: key >> 16), UInt8(truncatingIfNeeded: key >> 8), UInt8(truncatingIfNeeded: key)]) }
        }
        builder.hide(ltpRowId)
        builder.hide(ltpRowVer)
        return builder.build()
    }

    /// [MS-PST] 5.4 HrComputeConvID: with tracking on, the GUID in a conversation index;
    /// otherwise the MD5 hash of the upper-cased conversation topic in UTF-16LE.
    static func computeConversationId(index: Data?, topic: String?, tracking: Bool) -> Data? {
        if tracking, let index = index, index.count >= 6 + 16, index.first == 0x01 {
            return Data(index.dropFirst(6).prefix(16))
        }

        guard let topic = topic else {
            return nil
        }

        // towupper maps each UTF-16 code unit on its own; a code unit with no single-unit upper
        // case form is kept.
        let units = Array(topic.utf16)
        guard units.count < 256 else {
            return nil
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(units.count * 2)
        for unit in units {
            var upper = unit
            if let scalar = Unicode.Scalar(unit) {
                let mapped = Array(scalar.properties.uppercaseMapping.utf16)
                if mapped.count == 1 {
                    upper = mapped[0]
                }
            }
            bytes.append(UInt8(truncatingIfNeeded: upper))
            bytes.append(UInt8(truncatingIfNeeded: upper >> 8))
        }

        return Data(MD5.digest(bytes))
    }

    /// [MS-PST] 2.5.3.1.1: the subject, its prefix (such as "RE: ") and the normalized subject.
    struct SubjectParts: Equatable {
        let prefix: String
        let normalizedSubject: String

        var subject: String {
            return prefix + normalizedSubject
        }

        init(prefix: String, normalizedSubject: String) {
            self.prefix = prefix
            self.normalizedSubject = normalizedSubject
        }

        init(stored: String) {
            let scalars = stored.unicodeScalars
            let end = scalars.endIndex

            // 2.5.3.1.1.1: a first character of 1 means the second is the prefix length plus one,
            // and the prefix and normalized subject follow.
            if let first = scalars.first, first.value == 1, scalars.index(after: scalars.startIndex) != end {
                let lengthIndex = scalars.index(after: scalars.startIndex)
                let prefixStart = scalars.index(after: lengthIndex)
                let prefixLength = max(Int(scalars[lengthIndex].value) - 1, 0)
                let prefixEnd = scalars.index(prefixStart, offsetBy: prefixLength, limitedBy: end) ?? end
                self.init(prefix: String(scalars[prefixStart..<prefixEnd]), normalizedSubject: String(scalars[prefixEnd...]))
                return
            }

            // 2.5.3.1.1.2: otherwise the prefix is one to three non-space, non-numeric characters
            // followed by a colon and zero or more spaces.
            var index = scalars.startIndex
            var count = 0
            while index != end && count < 3 && scalars[index] != " " && scalars[index] != ":" && !("0"..."9").contains(scalars[index]) {
                index = scalars.index(after: index)
                count += 1
            }

            if count >= 1 && index != end && scalars[index] == ":" {
                var prefixEnd = scalars.index(after: index)
                while prefixEnd != end && scalars[prefixEnd] == " " {
                    prefixEnd = scalars.index(after: prefixEnd)
                }

                self.init(prefix: String(scalars[..<prefixEnd]), normalizedSubject: String(scalars[prefixEnd...]))
                return
            }

            self.init(prefix: "", normalizedSubject: stored)
        }
    }
}
