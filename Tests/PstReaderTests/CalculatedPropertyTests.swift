//
//  CalculatedPropertyTests.swift
//
//  [MS-PST] 2.5 calculated properties.
//

import Foundation
import MAPI
import XCTest
@testable import PstReader

final class CalculatedPropertyTests: XCTestCase {
    private func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        return [folder] + (folder.children + folder.searchFolders).flatMap(allFolders)
    }

    private func hex(_ data: Data?) -> String? {
        return data.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    // MARK: - Real file

    /// [MS-PST] 2.4.3.2: an EntryID is four zero bytes, the store's PidTagRecordKey and the NID. The
    /// store's own entries for its special folders (PidTagIpmSubTreeEntryId and so on) are the
    /// computed EntryIDs of those folders.
    func testFolderEntryIdsAndTypes() throws {
        let pst = try PstFile(data: try getData(name: "DFRWS2009-Outlook-Email"))
        let store = try XCTUnwrap(pst.messageStore)
        let uid = try XCTUnwrap(try store.properties.getProperty(id: 0x0FF9) as? Data)
        XCTAssertEqual(16, uid.count)
        XCTAssertEqual(1, try store.properties.getProperty(id: 0x0FFE) as? Int32)
        XCTAssertEqual(uid, try store.properties.getProperty(id: 0x0FF8) as? Data)
        XCTAssertEqual(CalculatedProperties.pstProviderUid, try store.properties.getProperty(id: 0x3414) as? Data)

        let root = try pst.getRootFolder()
        let folders = allFolders(root)
        var entryIds: [Data: NID] = [:]
        for folder in folders {
            let entryId = try XCTUnwrap(try folder.properties.getProperty(id: 0x0FFF) as? Data)
            XCTAssertEqual(Data(count: 4) + uid + CalculatedProperties.littleEndian(folder.nid.rawValue), entryId)
            XCTAssertEqual(CalculatedProperties.littleEndian(folder.nid.rawValue), try folder.properties.getProperty(id: 0x0FF9) as? Data)
            XCTAssertEqual(3, try folder.properties.getProperty(id: 0x0FFE) as? Int32)
            XCTAssertEqual(uid, try folder.properties.getProperty(id: 0x0FF8) as? Data)
            entryIds[entryId] = folder.nid
        }

        let ipmSubtree = try XCTUnwrap(try store.properties.getProperty(id: 0x35E0) as? Data)
        let ipmSubtreeNid = try XCTUnwrap(entryIds[ipmSubtree])

        XCTAssertEqual(0, try root.properties.getProperty(id: 0x3601) as? Int32)
        XCTAssertEqual(false, try root.properties.getProperty(id: 0x6705) as? Bool)
        for folder in folders where folder.nid.rawValue != root.nid.rawValue {
            XCTAssertEqual(folder.isSearchFolder ? 2 : 1, try folder.properties.getProperty(id: 0x3601) as? Int32)
        }

        for child in root.children {
            XCTAssertEqual(try root.properties.getProperty(id: 0x0FFF) as? Data, try child.properties.getProperty(id: 0x0E09) as? Data)
        }

        // Folders below the IPM subtree, such as the Inbox, are its descendants; the subtree
        // itself isn't.
        let ipmFolder = try XCTUnwrap(folders.first { $0.nid.rawValue == ipmSubtreeNid.rawValue })
        XCTAssertEqual(false, try ipmFolder.properties.getProperty(id: 0x6705) as? Bool)
        XCTAssertFalse(ipmFolder.children.isEmpty)
        for child in ipmFolder.children {
            XCTAssertEqual(true, try child.properties.getProperty(id: 0x6705) as? Bool)
        }

        // List behavior NEVER: readable, but not listed.
        XCTAssertNil(try root.properties.getAllProperties()[0x6705] as Any?)
    }

    func testMessageAndAttachmentProperties() throws {
        let pst = try PstFile(data: try getData(name: "DFRWS2009-Outlook-Email"))
        let uid = try XCTUnwrap(try pst.messageStore?.properties.getProperty(id: 0x0FF9) as? Data)
        var messages = 0
        var attachments = 0
        for folder in allFolders(try pst.getRootFolder()) {
            let folderEntryId = try folder.properties.getProperty(id: 0x0FFF) as? Data
            for message in try folder.getMessages() {
                let details = try message.getMessageDetails()
                messages += 1
                let properties = details.properties
                XCTAssertEqual(5, try properties.getProperty(id: 0x0FFE) as? Int32)
                XCTAssertEqual(Data(count: 4) + uid + CalculatedProperties.littleEndian(details.nid.rawValue), try properties.getProperty(id: 0x0FFF) as? Data)
                XCTAssertEqual(folderEntryId, try properties.getProperty(id: 0x0E09) as? Data)
                XCTAssertNotNil(try properties.getProperty(id: 0x0E04) as? String)
                XCTAssertNotNil(try properties.getProperty(id: 0x0E1F) as? Bool)
                XCTAssertEqual(0, try properties.getProperty(id: 0x65C6) as? Int32)

                // The conversation ID can be read, but isn't stored, so it isn't listed.
                let all = try properties.getAllProperties()
                XCTAssertNotNil(all[0x0FFF] as Any?)
                XCTAssertNil(all[0x3013] as Any?)
                XCTAssertNil(all[0x65C6] as Any?)
                if properties.hasProperty(id: 0x0070) {
                    XCTAssertEqual(16, (try properties.getProperty(id: 0x3013) as? Data)?.count)
                }

                for attachment in details.attachments {
                    let attachmentDetails = try attachment.getAttachmentDetails()
                    attachments += 1
                    XCTAssertEqual(7, try attachmentDetails.properties.getProperty(id: 0x0FFE) as? Int32)
                    XCTAssertEqual(Int32(bitPattern: attachmentDetails.nid.rawValue), try attachmentDetails.properties.getProperty(id: 0x0E21) as? Int32)
                    XCTAssertNil(try attachmentDetails.properties.getProperty(id: 0x0E09))
                }
            }
        }

        XCTAssertGreaterThan(messages, 0)
        XCTAssertGreaterThan(attachments, 0)
    }

    // MARK: - Synthetic

    private func store(parents: [UInt32: UInt32] = [:]) -> CalculatedProperties.Store {
        return CalculatedProperties.Store(providerUid: Data(repeating: 0xAB, count: 16), storeEntryId: nil, hasSearches: true, ipmSubtree: NID(rawValue: 0x8022), isUnicode: true) { nid in
            return parents[nid.rawValue].map { NID(rawValue: $0) }
        }
    }

    private func reader(_ values: [UInt16: any Sendable]) -> PropertiesReader {
        return PropertiesReader(propertyFactories: values.mapValues { value in { value } })
    }

    /// SPGET_CONTENT_COUNT and SPGET_UNREAD_COUNT subtract the hidden counts. No test file has any
    /// hidden messages.
    func testHiddenCountsAreSubtracted() throws {
        let folder = CalculatedProperties.folder(reader([0x3602: Int32(10), 0x3603: Int32(4), 0x6635: Int32(3), 0x6636: Int32(5)]), store: store(), nid: NID(rawValue: 0x8042))
        XCTAssertEqual(7, try folder.getProperty(id: 0x3602) as? Int32)
        XCTAssertEqual(0, try folder.getProperty(id: 0x3603) as? Int32)

        let unhidden = CalculatedProperties.folder(reader([0x3602: Int32(10)]), store: store(), nid: NID(rawValue: 0x8042))
        XCTAssertEqual(10, try unhidden.getProperty(id: 0x3602) as? Int32)
    }

    // MARK: - Properties stored with another type

    /// Writes `new` into a block's data at `offset` and recomputes the block's CRC, in an unencrypted ANSI file.
    private func patchBlock(_ bytes: inout [UInt8], _ ndb: NodeDatabase, _ bid: BID, at offset: Int, _ new: [UInt8]) throws {
        XCTAssertEqual(ndb.type, .ansi)
        let block = try XCTUnwrap(try ndb.block(bid))
        let start = Int(block.offset)
        bytes.replaceSubrange(start + offset ..< start + offset + new.count, with: new)
        // An ANSI BLOCKTRAILER is cb (2), wSig (2), bid (4), dwCRC (4), at the end of the block's 64-byte units.
        let trailer = start + (block.size + 12 + 63) / 64 * 64 - 12
        let crc = CRC32.compute(bytes[start ..< start + block.size])
        bytes.replaceSubrange(trailer + 8 ..< trailer + 12, with: withUnsafeBytes(of: crc.littleEndian, Array.init))
    }

    /// The sample with property `id` of an object retyped to `type`, and the same object read from it again. The
    /// object is the one `object` picks: the property's PC record is at the start of its value's location's holder.
    private func retyped(_ name: String, _ id: UInt16, _ type: UInt16, _ object: (PstFile) throws -> PropertiesReader) throws -> PropertiesReader {
        var bytes = [UInt8](try getData(name: name))
        let file = try PstFile(data: Data(bytes))
        let holder = try XCTUnwrap(try object(file).location(id: id)?.holder, "0x\(String(id, radix: 16))")
        // A PC record is wPropId (2), wPropType (2) and dwValueHnid (4).
        try patchBlock(&bytes, file.nodeDatabase, holder.bid, at: holder.range.lowerBound + 2, [UInt8(type & 0xFF), UInt8(type >> 8)])
        return try object(try PstFile(data: Data(bytes)))
    }

    private func inbox(_ file: PstFile) throws -> PropertiesReader {
        return try file.getFolder(nid: NID(rawValue: 0x8082)).properties
    }

    private func message(_ file: PstFile) throws -> PstFile.Message {
        let folders = allFolders(try file.getRootFolder())
        let messages = try folders.flatMap { try $0.getMessages() }
        return try XCTUnwrap(messages.first { $0.nid.rawValue == 0x200024 }).getMessageDetails()
    }

    /// Outlook 97's to 2003's MSPST32 read the properties [MS-PST] 2.4.4.1.1, 2.4.5.1.1 and 2.4.6.2.1
    /// require with the types MS-PST gives them, and give one stored with another type as `MAPI_E_NOT_FOUND`.
    func testRequiredPropertyOfAnotherTypeHasNoValue() throws {
        let name = "outlook2003_attachments"
        let folderCases: [(UInt16, UInt16)] = [(0x3001, 0x0102), (0x3602, 0x000B), (0x3603, 0x000B), (0x360A, 0x0003)]
        for (id, type) in folderCases {
            let folder = try retyped(name, id, type, inbox)
            XCTAssertNil(try folder.getProperty(id: id), "0x\(String(id, radix: 16))")
            XCTAssertFalse(try folder.getAllProperties().keys.contains(id), "0x\(String(id, radix: 16))")
        }

        let messageCases: [(UInt16, UInt16)] = [(0x001A, 0x0102), (0x0037, 0x0102), (0x0E07, 0x000B), (0x0E08, 0x000B),
                                                (0x3007, 0x0014), (0x3008, 0x0014), (0x300B, 0x001E)]
        for (id, type) in messageCases {
            let message = try retyped(name, id, type) { try self.message($0).properties }
            XCTAssertNil(try message.getProperty(id: id), "0x\(String(id, radix: 16))")
            XCTAssertFalse(try message.getAllProperties().keys.contains(id), "0x\(String(id, radix: 16))")
        }

        for id: UInt16 in [0x0E20, 0x3705, 0x370B] {
            let attachment = try retyped(name, id, 0x000B) { try XCTUnwrap(try self.message($0).attachments.first).getAttachmentDetails().properties }
            XCTAssertNil(try attachment.getProperty(id: id), "0x\(String(id, radix: 16))")
            XCTAssertFalse(try attachment.getAllProperties().keys.contains(id), "0x\(String(id, radix: 16))")
        }

        // Others keep their stored type: the attachment's PidTagAttachExtension, as binary.
        let attachment = try retyped(name, 0x3703, 0x0102) { try XCTUnwrap(try self.message($0).attachments.first).getAttachmentDetails().properties }
        XCTAssertNotNil(try attachment.getProperty(id: 0x3703) as? Data)
    }

    /// MSPST32 gives a display name stored with another type as an empty string. Outlook 2003's gives a body stored
    /// with another type as `MAPI_E_NOT_FOUND`, and a message whose only body is so has no body for PidTagRtfInSync.
    func testDisplayNamesAndBodiesOfAnotherType() throws {
        for id: UInt16 in [0x0E02, 0x0E03, 0x0E04] {
            let message = try retyped("outlook2003_recipients", id, 0x0102) { file in
                let messages = try self.allFolders(try file.getRootFolder()).flatMap { try $0.getMessages() }
                return try XCTUnwrap(messages.first { (try? $0.properties.getProperty(id: 0x0037) as? String) == "To, Cc and Bcc" }).getMessageDetails().properties
            }
            XCTAssertEqual("", try message.getProperty(id: id) as? String, "0x\(String(id, radix: 16))")
        }

        let message = try retyped("outlook2003_attachments", 0x1000, 0x0102) { try self.message($0).properties }
        XCTAssertNil(try message.getProperty(id: 0x1000))
        XCTAssertEqual(true, try message.getProperty(id: 0x0E1F) as? Bool)
    }

    /// Values a file stores are kept: Exchange-written files store attachment numbers 0, 1, 2…
    func testStoredValuesAreKept() throws {
        let attachment = CalculatedProperties.attachment(reader([0x0E21: Int32(1), 0x0FFE: Int32(7)]), store: store(), nid: NID(rawValue: 0x8045))
        XCTAssertEqual(1, try attachment.getProperty(id: 0x0E21) as? Int32)

        let message = CalculatedProperties.message(reader([0x0E04: "Bob"]), store: store(parents: [0x200024: 0x8062]), nid: NID(rawValue: 0x200024), isEmbedded: false, messageStatus: nil)
        XCTAssertEqual("Bob", try message.getProperty(id: 0x0E04) as? String)
        XCTAssertEqual("", try message.getProperty(id: 0x0E03) as? String)
        XCTAssertEqual(Data(count: 4) + Data(repeating: 0xAB, count: 16) + Data([0x62, 0x80, 0x00, 0x00]), try message.getProperty(id: 0x0E09) as? Data)

        let embedded = CalculatedProperties.message(reader([:]), store: store(parents: [0x200024: 0x8062]), nid: NID(rawValue: 0x200024), isEmbedded: true, messageStatus: nil)
        XCTAssertNil(try embedded.getProperty(id: 0x0E09))
    }

    /// SPGET_MSGSTATUS comes from the contents table, and its List behavior is ALLOW: it's listed only
    /// if the message's PC stores it too. Outlook 97's MSPST32 lists it the same way.
    func testMessageStatusIsListedOnlyIfStored() throws {
        let status: @Sendable () throws -> Any? = { Int32(0x2000) }
        let unstored = CalculatedProperties.message(reader([0x0037: "Hi"]), store: store(), nid: NID(rawValue: 0x200024), isEmbedded: false, messageStatus: status)
        XCTAssertEqual(0x2000, try unstored.getProperty(id: 0x0E17) as? Int32)
        XCTAssertFalse(try unstored.getAllProperties().keys.contains(0x0E17))

        let stored = CalculatedProperties.message(reader([0x0E17: Int32(0)]), store: store(), nid: NID(rawValue: 0x200024), isEmbedded: false, messageStatus: status)
        XCTAssertEqual(0x2000, try stored.getProperty(id: 0x0E17) as? Int32)
        XCTAssertTrue(try stored.getAllProperties().keys.contains(0x0E17))
    }

    /// SPGET_STORESTATE: STORE_HAS_SEARCHES if NID_SEARCH_ACTIVITY_LIST exists, otherwise zero.
    func testStoreState() throws {
        let searches = CalculatedProperties.messageStore(reader([:]), store: store())
        XCTAssertEqual(0x0100_0000, try searches.getProperty(id: 0x340E) as? Int32)
        let none = CalculatedProperties.Store(providerUid: nil, storeEntryId: nil, hasSearches: false, ipmSubtree: nil, isUnicode: false) { _ in nil }
        XCTAssertEqual(0, try CalculatedProperties.messageStore(reader([:]), store: none).getProperty(id: 0x340E) as? Int32)
        XCTAssertEqual(1, try CalculatedProperties.messageStore(reader([:]), store: none).getProperty(id: 0x0FFE) as? Int32)
    }

    func testRtfInSyncAndBestBody() throws {
        let synced = CalculatedProperties.message(reader([0x1009: Data([1]), 0x0E1F: true, 0x1000: "text"]), store: store(), nid: NID(rawValue: 0x24), isEmbedded: false, messageStatus: nil)
        XCTAssertEqual(true, try synced.getProperty(id: 0x0E1F) as? Bool)
        XCTAssertEqual(0x1009_0102, try synced.getProperty(id: 0x661D) as? Int32)

        // A stored PidTagRtfInSync is given as stored, as Outlook 97 to 2002 give it, even without an RTF body. The
        // best body is still the plain text.
        let noRtf = CalculatedProperties.message(reader([0x0E1F: true, 0x1000: "text"]), store: store(), nid: NID(rawValue: 0x24), isEmbedded: false, messageStatus: nil)
        XCTAssertEqual(true, try noRtf.getProperty(id: 0x0E1F) as? Bool)
        XCTAssertEqual(0x1000_001F, try noRtf.getProperty(id: 0x661D) as? Int32)
        let notSynced = CalculatedProperties.message(reader([0x1009: Data([1]), 0x0E1F: false]), store: store(), nid: NID(rawValue: 0x24), isEmbedded: false, messageStatus: nil)
        XCTAssertEqual(false, try notSynced.getProperty(id: 0x0E1F) as? Bool)

        // Not stored: Outlook 2003's value, which it lists on every message. True with an RTF body, or with no body.
        for (stored, inSync) in [([0x1009: Data([1]), 0x1000: "text"] as [UInt16: any Sendable], true),
                                 ([0x1009: Data([1]), 0x1013: Data([1])], true),
                                 ([:], true),
                                 ([0x1000: "text"], false),
                                 ([0x1013: Data([1])], false),
                                 ([0x1000: "text", 0x1013: Data([1])], false)] {
            let message = CalculatedProperties.message(reader(stored), store: store(), nid: NID(rawValue: 0x24), isEmbedded: false, messageStatus: nil)
            XCTAssertEqual(inSync, try message.getProperty(id: 0x0E1F) as? Bool, "\(stored.keys.sorted())")
            XCTAssertNotNil(try message.getAllProperties()[0x0E1F] as Any?, "\(stored.keys.sorted())")
        }

        let html = CalculatedProperties.message(reader([0x1009: Data([1]), 0x1013: Data([1]), 0x1000: "text"]), store: store(), nid: NID(rawValue: 0x24), isEmbedded: false, messageStatus: nil)
        XCTAssertEqual(0x1013_0102, try html.getProperty(id: 0x661D) as? Int32)
    }

    // MARK: - [MS-PST] 5.4 Conversation ID

    func testConversationIdFromTrackedIndex() {
        let index = Data([0x01, 0x01, 0xD6, 0x8C, 0x49, 0x8C, 0xEA, 0xED, 0xEE, 0xF7, 0x80, 0xF0, 0x74, 0x40, 0xA4, 0x55, 0xE1, 0x6F, 0x5E, 0x84, 0xEE, 0x2A])
        XCTAssertEqual("eaedeef780f07440a455e16f5e84ee2a", hex(CalculatedProperties.computeConversationId(index: index, topic: "Hello", tracking: true)))
        // Without tracking, the topic is used.
        XCTAssertEqual("88d02997c7cf2fbca9e5ed72d848ff05", hex(CalculatedProperties.computeConversationId(index: index, topic: "Hello", tracking: false)))
        // An index that doesn't start with 0x01 isn't used.
        var other = index
        other[0] = 0x02
        XCTAssertEqual("88d02997c7cf2fbca9e5ed72d848ff05", hex(CalculatedProperties.computeConversationId(index: other, topic: "Hello", tracking: true)))
    }

    /// The topic is upper-cased one UTF-16 code unit at a time, like towupper: "ß" has no
    /// single-unit upper case, so it's kept.
    func testConversationIdFromTopic() {
        XCTAssertEqual("88d02997c7cf2fbca9e5ed72d848ff05", hex(CalculatedProperties.computeConversationId(index: nil, topic: "hello", tracking: false)))
        XCTAssertEqual("64b5de54554b60a42e37fa91a3e7a2a6", hex(CalculatedProperties.computeConversationId(index: nil, topic: "Re: Café ß", tracking: false)))
        XCTAssertNil(CalculatedProperties.computeConversationId(index: nil, topic: nil, tracking: false))
        XCTAssertNil(CalculatedProperties.computeConversationId(index: nil, topic: String(repeating: "a", count: 256), tracking: false))
        XCTAssertNotNil(CalculatedProperties.computeConversationId(index: nil, topic: String(repeating: "a", count: 255), tracking: false))
    }

    /// [RFC1321] A.5 test suite.
    func testMD5() {
        let vectors = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
            (String(repeating: "1234567890", count: 8), "57edf4a22be3c955ac49da2e2107b67a"),
        ]
        for (input, expected) in vectors {
            XCTAssertEqual(expected, hex(Data(MD5.digest(Array(input.utf8)))), input)
        }
    }
}
