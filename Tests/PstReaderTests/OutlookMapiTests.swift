//
//  OutlookMapiTests.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import Foundation
import MAPI
import WindowsDataTypes
import XCTest
@testable import PstReader

/// Checks that PstReader gives every object in each Outlook version's samples the properties that version's own
/// reader, MSPST32, gives it: each property it lists, with the same value, and no others.
///
/// Tools/Outlook/generate.py asked MSPST32 for each object's properties (IMAPIProp::GetProps with no tags), and wrote
/// them to Resources/outlook<version>/mapi: outlook<version>_<recipe>.<NID>.mspst32.json for each message, with its
/// recipients, attachments and embedded messages, and outlook<version>_<recipe>.folders.mspst32.json for the message
/// store and every folder. The properties below list where PstReader deliberately differs, each explained in the
/// README.
final class OutlookMapiTests: XCTestCase {
    /// What an object is, for the differences each kind is allowed.
    enum Kind: String {
        case store, folder, message, recipient, attachment
    }

    /// Properties MSPST32 lists that PstReader doesn't, by object kind.
    static let onlyMspst32: [Kind: Set<UInt16>] = [
        // PidTagAccess, PidTagAccessLevel, PidTagStoreSupportMask and Outlook 2003's PidTagStoreUnicodeMask describe
        // what the open session may do, not the file. Outlook 2007's MSPST32 lists the two masks on attachments too.
        // PidTagStoreEntryId and the store's PidTagEntryId hold the path MSPST32 opened the file from: PstReader gives
        // them only if the message store's PC stores its EntryID ([MS-PST] 2.5.3.1.1 SPGET_STOREEID).
        .store: [0x0FF7, 0x0FFB, 0x0FFF, 0x340D, 0x340F],
        .folder: [0x0FF4, 0x0FF7, 0x0FFB, 0x340D, 0x340F],
        .message: [0x0FF4, 0x0FF7, 0x0FFB, 0x340D, 0x340F],
        .attachment: [0x0FF7, 0x0FFB, 0x340D, 0x340F],
        .recipient: [],
    ]

    /// Stored properties MSPST32 hides that PstReader lists, as it lists every stored property: the store's
    /// PidTagPstPassword (0x67FF), PidTagPstLrNoRestrictions (0x6633, which Outlook 2003 writes) and
    /// PidTagLatestPstEnsure (0x66FA, which Outlook 2007 writes), a folder's or message's properties in the provider's
    /// own range (0x6600 to 0x67FF), such as the PidTagPstHiddenCount and PidTagPstHiddenUnread that Outlook 2007
    /// writes on folders, and the replication properties that Outlook 2007 writes on messages (PidTagReplItemid,
    /// PidTagReplChangenum and PidTagReplVersionHistory).
    static func isStoredOnlyInPstReader(_ kind: Kind, _ id: UInt16, _ properties: PropertiesReader) -> Bool {
        let hidden: Bool
        switch kind {
        case .store: hidden = [0x6633, 0x66FA, 0x67FF].contains(id)
        case .folder: hidden = (0x6600...0x67FF).contains(id)
        case .message: hidden = (0x6600...0x67FF).contains(id) || [0x0E30, 0x0E33, 0x0E34].contains(id)
        default: return false
        }
        return hidden && !properties.isCalculated(id: id) && properties.propertyIds.contains(id)
    }

    /// A property PstReader lists that an earlier version's MSPST32 doesn't, as later versions do
    /// (OutlookVersions.md): Outlook 97's to 2000's list PidTagStoreProvider only on the message store, and Outlook
    /// 2002's on folders and messages too; Outlook 97's to 2002's list PidTagRtfInSync only when a message stores it,
    /// and Outlook 2003's on every message.
    static func isListedOnlyByLaterVersions(_ version: String, _ kind: Kind, _ id: UInt16) -> Bool {
        switch (kind, id) {
        case (.folder, 0x3414), (.message, 0x3414): return ["97", "98", "2000"].contains(version)
        case (.message, 0x0E1F): return ["97", "98", "2000", "2002"].contains(version)
        default: return false
        }
    }

    /// A property whose value PstReader deliberately calculates differently from MSPST32.
    static func differsOnPurpose(_ version: String, _ kind: Kind, _ id: UInt16) -> Bool {
        // PidTagStoreState: MS-PST gives STORE_HAS_SEARCHES when the file has a search activity list, which every
        // file Outlook writes has. Outlook 97's to 2003's MSPST32 give 0, and Outlook 2007's and 2010's give
        // STORE_HAS_SEARCHES.
        return kind == .store && id == 0x340E && !version.hasPrefix("2007") && !version.hasPrefix("2010")
    }

    private var failures: [String] = []
    /// The version whose sample is being compared.
    private var version = ""

    private func json(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"), name)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], name)
    }

    /// A sample, by its name: outlook<version>_<recipe>.
    private func open(_ sample: String) throws -> PstFile {
        let data = try getData(name: sample)
        return try PstFile(data: data, password: sample.hasSuffix("_password") ? "café" : nil)
    }

    /// The JSON files for each sample: "outlook<version>_<recipe>.<NID>.mspst32" names, by sample.
    private func views() throws -> [String: [String]] {
        let folder = try XCTUnwrap(Bundle.module.resourceURL)
        var names: [String: [String]] = [:]
        for case let url as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)! where url.lastPathComponent.hasSuffix(".mspst32.json") {
            let name = String(url.lastPathComponent.dropLast(".json".count))
            let recipe = String(name.prefix(while: { $0 != "." }))
            names[recipe, default: []].append(name)
        }
        return names
    }

    func testEveryObjectHasMspst32sProperties() throws {
        let views = try views()
        // Fourteen recipes for each version, and unicode_values for the versions that have it.
        XCTAssertEqual(14 * OutlookTests.versions.count + OutlookTests.unicodeValuesVersions.count, views.count,
                       "a recipe's views are missing")
        var messageCount = 0
        for (recipe, names) in views.sorted(by: { $0.key < $1.key }) {
            version = String(recipe.dropFirst("outlook".count).prefix(while: { $0 != "_" }))
            let pst = try open(recipe)
            var messages: [UInt32: PstFile.Message] = [:]
            var folders: [UInt32: PstFile.Folder] = [:]
            func walk(_ folder: PstFile.Folder) throws {
                folders[folder.nid.rawValue] = try folder.getFolderDetails()
                for message in try folder.getMessages() {
                    messages[message.nid.rawValue] = message
                }
                // Outlook 2003's MSPST32 makes a search folder, Content.Filter, under the root, and Outlook 2007's
                // makes another, All Messages.
                for child in folder.children + folder.searchFolders {
                    try walk(child)
                }
            }
            try walk(try pst.getRootFolder())

            for name in names.sorted() {
                let view = try json(name)
                if name.hasSuffix(".folders.mspst32") {
                    compare("\(recipe) store", .store, try XCTUnwrap(view["store"] as? [String: Any]), try XCTUnwrap(pst.messageStore).properties)
                    let expected = try XCTUnwrap(view["folders"] as? [String: [String: Any]])
                    XCTAssertEqual(Set(expected.keys.compactMap { UInt32($0, radix: 16) }), Set(folders.keys), "\(recipe) folders")
                    for (nid, properties) in expected {
                        guard let folder = folders[UInt32(nid, radix: 16)!] else {
                            continue
                        }

                        compare("\(recipe) folder \(nid)", .folder, properties, folder.properties)
                    }
                } else {
                    let nid = UInt32(name.split(separator: ".")[1], radix: 16)!
                    let message = try XCTUnwrap(messages[nid], name)
                    try compareMessage(name, view, try message.getMessageDetails())
                    messageCount += 1
                }
            }
        }

        XCTAssertEqual(27 * OutlookTests.versions.count + OutlookTests.unicodeValuesVersions.count, messageCount)
        XCTAssert(failures.isEmpty, "\(failures.count) differences from MSPST32:\n" + failures.prefix(40).joined(separator: "\n"))
    }

    /// Outlook 97's, 98's and 2000's MSPST32 report the same properties, with the same values, for each object of
    /// their samples, apart from the times (PT_SYSTIME) at which the samples were made. Outlook 2002's adds
    /// STORE_ANSI_OK to every object's PidTagStoreSupportMask, and lists PidTagStoreProvider on folders and messages
    /// that aren't embedded (OutlookVersions.md).
    func testEveryVersionsMspst32ReadsItsSamplesAlike() throws {
        let storeAnsiOk = 0x0002_0000
        let provider = CalculatedProperties.pstProviderUid.map { String(format: "%02x", $0) }.joined()
        func asOutlook2002(_ value: Any, listsProvider: Bool) -> Any {
            if var object = value as? [String: Any] {
                for (key, child) in object {
                    if key == "340D0003", let mask = child as? Int {
                        object[key] = mask | storeAnsiOk
                    } else if key == "properties" {
                        object[key] = asOutlook2002(child, listsProvider: listsProvider)
                    } else if key == "folders", let folders = child as? [String: Any] {
                        object[key] = folders.mapValues { asOutlook2002($0, listsProvider: true) }
                    } else {
                        object[key] = asOutlook2002(child, listsProvider: false)
                    }
                }
                if listsProvider && object["340D0003"] != nil {
                    object["34140102"] = provider
                }
                return object
            }
            if let array = value as? [Any] {
                return array.map { asOutlook2002($0, listsProvider: false) }
            }
            return value
        }

        func withoutTimes(_ value: Any) -> Any {
            if let object = value as? [String: Any] {
                return object.filter { !$0.key.hasSuffix("0040") }.mapValues(withoutTimes)
            }
            if let array = value as? [Any] {
                return array.map(withoutTimes)
            }
            return value
        }
        func normalized(_ value: Any) throws -> Data {
            return try JSONSerialization.data(withJSONObject: withoutTimes(value), options: .sortedKeys)
        }

        let names = try views().filter { $0.key.hasPrefix("outlook97_") }.values.joined().sorted()
        XCTAssertEqual(41, names.count)
        for name in names {
            let recipe = name.dropFirst("outlook97".count)
            let record = try json(name)
            let expected = try normalized(record)
            for version in ["98", "2000"] {
                XCTAssertEqual(expected, try normalized(try json("outlook\(version)\(recipe)")), "outlook\(version)\(recipe)")
            }
            let topLevelMessage = !name.hasSuffix(".folders.mspst32")
            XCTAssertEqual(try normalized(asOutlook2002(record, listsProvider: topLevelMessage)),
                           try normalized(try json("outlook2002\(recipe)")), "outlook2002\(recipe)")
        }

        // Outlook 2003 numbers nodes, named properties and recipient rows differently, so the entry IDs, record keys,
        // instance keys and row IDs made from them differ, and so do named properties' IDs. Of what it reads, its
        // PidTagStoreSupportMask adds STORE_RTF_OK and STORE_HTML_OK, PidTagStoreUnicodeMask is the same mask, a
        // message's PidTagAccess adds MAPI_ACCESS_DELETE, every message lists PidTagRtfInSync, a message with a plain
        // text body lists PidTagRtfCompressed and PidTagHtml as MAPI_E_NOT_FOUND, and there's a search folder,
        // Content.Filter.
        let numbered = ["0FF8", "0FFA", "0E09", "0FFF", "0FF9", "35E", "300B", "0FF6", "3000", "8"]
        func comparable(_ value: Any, outlook2003: Bool) -> Any {
            if let array = value as? [Any] {
                return array.map { comparable($0, outlook2003: outlook2003) }
            }
            guard var object = value as? [String: Any] else {
                return value
            }
            if outlook2003, let mask = object["340D0003"] as? Int {
                XCTAssertEqual(mask, object["340F0003"] as? Int)
            }
            object = object.filter { key, child in
                if key.hasSuffix("0040") || (key.count == 8 && numbered.contains { key.hasPrefix($0) }) {
                    return false
                }
                if outlook2003 && ["340F0003", "0E1F000B", "00002223"].contains(key) {
                    return false
                }
                let notFound = (child as? [String: Any])?["error"] as? String == "8004010F"
                return !(outlook2003 && ["1009000A", "1013000A"].contains(key) && notFound)
            }.mapValues { comparable($0, outlook2003: outlook2003) }
            if !outlook2003 {
                if let mask = object["340D0003"] as? Int {
                    object["340D0003"] = mask | 0x0001_0800
                }
                if object["0FF40003"] as? Int == 3 {
                    object["0FF40003"] = 7
                }
            }
            return object
        }
        let names2002 = try views().filter { $0.key.hasPrefix("outlook2002_") }.values.joined().sorted()
        XCTAssertEqual(43, names2002.count)
        for name in names2002 {
            let recipe = name.dropFirst("outlook2002".count)
            let expected = try JSONSerialization.data(withJSONObject: comparable(try json(name), outlook2003: false),
                                                      options: .sortedKeys)
            let actual = try JSONSerialization.data(withJSONObject: comparable(try json("outlook2003\(recipe)"),
                                                                              outlook2003: true), options: .sortedKeys)
            XCTAssertEqual(expected, actual, "outlook2003\(recipe)")
        }

        // Outlook 2007 numbers folders differently as well, so they're compared by display name, and an empty comment
        // counts as none. Of what it reads, PidTagStoreSupportMask adds STORE_ITEMPROC, STORE_PUSHER_OK,
        // STORE_FULLTEXT_QUERY_OK and STORE_FILTER_SEARCH_OK (0x06A00000), and attachments list it. The store lists
        // PidTagReplVersionHistory and PidTagReplFlags, and its PidTagStoreState is STORE_HAS_SEARCHES. There's a
        // search folder, All Messages, under Search Root. Top of Personal Folders and Search Root have no comment, where
        // Outlook 2003's are empty, and one message in deleted_details has a PidTagMessageSize 48 bytes more.
        let searchFeatures = 0x06A0_0000
        func byName(_ value: Any) -> Any {
            guard var object = value as? [String: Any], let folders = object["folders"] as? [String: Any] else {
                return value
            }
            var named: [String: Any] = [:]
            for (nid, folder) in folders {
                guard var properties = folder as? [String: Any] else {
                    continue
                }
                for tag in ["3004001E", "3004001F"] where properties[tag] as? String == "" {
                    properties[tag] = nil
                }
                named[(properties["3001001E"] ?? properties["3001001F"]) as? String ?? nid] = properties
            }
            object["folders"] = named
            return object
        }
        func asOutlook2003(_ value: Any, key: String = "") -> Any {
            if let array = value as? [Any] {
                return array.map { asOutlook2003($0, key: key) }
            }
            guard var object = value as? [String: Any] else {
                return value
            }
            if let mask = object["340D0003"] as? Int {
                XCTAssertEqual(searchFeatures, mask & searchFeatures)
                object["340D0003"] = key == "attachments" ? nil : mask & ~searchFeatures
            }
            if key == "attachments", var properties = object["properties"] as? [String: Any] {
                XCTAssertNotNil(properties.removeValue(forKey: "340D0003"))
                object["properties"] = properties
            }
            if key == "store" {
                XCTAssertEqual(0x0100_0000, object["340E0003"] as? Int)
                object["340E0003"] = 0
                XCTAssertNotNil(object.removeValue(forKey: "0E340102"))
                XCTAssertNotNil(object.removeValue(forKey: "0E380003"))
            }
            if key == "folders" {
                XCTAssertNotNil(object.removeValue(forKey: "All Messages"))
                if var searchRoot = object["Search Root"] as? [String: Any] {
                    XCTAssertEqual(true, searchRoot["360A000B"] as? Bool)
                    searchRoot["360A000B"] = false
                    object["Search Root"] = searchRoot
                }
            }
            return Dictionary(uniqueKeysWithValues: object.map { ($0.key, asOutlook2003($0.value, key: $0.key)) })
        }
        for prefix in ["outlook2003_", "outlook2003unicode_"] {
            let names2003 = try views().filter { $0.key.hasPrefix(prefix) }.values.joined().sorted()
            XCTAssertEqual(43, names2003.count, prefix)
            for name in names2003 {
                let name2007 = name.replacingOccurrences(of: "outlook2003", with: "outlook2007")
                var reading = try json(name2007)
                if name.hasSuffix("_deleted_details.002000E4.mspst32"), var properties = reading["properties"] as? [String: Any] {
                    properties["0E080003"] = (properties["0E080003"] as? Int ?? 0) - 48
                    reading["properties"] = properties
                }
                let expected = try JSONSerialization.data(withJSONObject: byName(comparable(try json(name), outlook2003: true)),
                                                          options: .sortedKeys)
                let actual = try JSONSerialization.data(withJSONObject: asOutlook2003(byName(comparable(reading, outlook2003: true))),
                                                        options: .sortedKeys)
                XCTAssertEqual(expected, actual, name2007)
            }
        }

        // Outlook 2010 names the IPM subtree "Top of Outlook data file" and doesn't add All Messages, so Search Root has
        // no subfolders. Of what it reads, PidTagStoreSupportMask adds 0x08000000, which MS-OXCSTOR doesn't define,
        // the store's PidTagReplVersionHistory has version 11 rather than 10, and its PidTagReplFlags is 0 rather than
        // 3. It writes sizes differently: a message's PidTagMessageSize is the size of its node's data and subnodes,
        // where Outlook 2007's is the size of its values, an embedded message's PidTagAttachSize grows with it, and the
        // size in an embedded message's PtypObject value is 0.
        func asOutlook2010(_ value: Any, key: String = "", outlook2010: Bool) -> Any {
            if let array = value as? [Any] {
                return array.map { asOutlook2010($0, key: key, outlook2010: outlook2010) }
            }
            guard var object = value as? [String: Any] else {
                return value
            }
            object["0E080003"] = nil
            object["0E200003"] = nil
            if key == "3701000D", let raw = object["raw"] as? String {
                XCTAssertEqual(!outlook2010, !raw.hasSuffix("00000000"), raw)
                object["raw"] = String(raw.dropLast(8))
            }
            if outlook2010, let mask = object["340D0003"] as? Int {
                XCTAssertEqual(0x0800_0000, mask & 0x0800_0000)
                object["340D0003"] = mask & ~0x0800_0000
            }
            if key == "store" {
                XCTAssertEqual(outlook2010 ? "0b" : "0a", (object.removeValue(forKey: "0E340102") as? String)?.dropFirst(8).prefix(2))
                XCTAssertEqual(outlook2010 ? 0 : 3, object.removeValue(forKey: "0E380003") as? Int)
            }
            if key == "folders" {
                if outlook2010 {
                    var top = object.removeValue(forKey: "Top of Outlook data file") as? [String: Any]
                    for tag in ["3001001E", "3001001F"] where top?[tag] != nil {
                        top?[tag] = "Top of Personal Folders"
                    }
                    object["Top of Personal Folders"] = top
                } else {
                    XCTAssertNotNil(object.removeValue(forKey: "All Messages"))
                    if var searchRoot = object["Search Root"] as? [String: Any] {
                        XCTAssertEqual(true, searchRoot["360A000B"] as? Bool)
                        searchRoot["360A000B"] = false
                        object["Search Root"] = searchRoot
                    }
                }
            }
            return Dictionary(uniqueKeysWithValues: object.map { ($0.key, asOutlook2010($0.value, key: $0.key, outlook2010: outlook2010)) })
        }
        for prefix in ["outlook2007_", "outlook2007unicode_"] {
            let names2007 = try views().filter { $0.key.hasPrefix(prefix) }.values.joined().sorted()
            XCTAssertEqual(43, names2007.count, prefix)
            for name in names2007 {
                let name2010 = name.replacingOccurrences(of: "outlook2007", with: "outlook2010")
                let expected = try JSONSerialization.data(withJSONObject: asOutlook2010(byName(comparable(try json(name), outlook2003: true)),
                                                                                       outlook2010: false), options: .sortedKeys)
                let actual = try JSONSerialization.data(withJSONObject: asOutlook2010(byName(comparable(try json(name2010), outlook2003: true)),
                                                                                     outlook2010: true), options: .sortedKeys)
                XCTAssertEqual(expected, actual, name2010)
            }
        }
    }

    private func compareMessage(_ where: String, _ view: [String: Any], _ message: PstFile.Message) throws {
        compare(`where`, .message, try XCTUnwrap(view["properties"] as? [String: Any]), message.properties)
        let recipients = try XCTUnwrap(view["recipients"] as? [[String: Any]])
        XCTAssertEqual(recipients.count, message.recipients.count, "\(`where`) recipients")
        for (index, (expected, recipient)) in zip(recipients, message.recipients).enumerated() {
            compare("\(`where`) recipient \(index)", .recipient, expected, recipient.properties)
        }

        let attachments = try XCTUnwrap(view["attachments"] as? [[String: Any]])
        XCTAssertEqual(attachments.count, message.attachments.count, "\(`where`) attachments")
        for (index, (expected, attachment)) in zip(attachments, message.attachments).enumerated() {
            let attachment = try attachment.getAttachmentDetails()
            compare("\(`where`) attachment \(index)", .attachment, try XCTUnwrap(expected["properties"] as? [String: Any]), attachment.properties)
            let embedded = try attachment.getEmbeddedMessage()
            XCTAssertEqual(expected["embedded"] != nil, embedded != nil, "\(`where`) attachment \(index) embedded")
            if let view = expected["embedded"] as? [String: Any], let embedded = embedded {
                try compareMessage("\(`where`) attachment \(index) embedded", view, embedded)
            }
        }
    }

    /// Compares MSPST32's properties, keyed by "XXXXTTTT" tag, with PstReader's.
    private func compare(_ where: String, _ kind: Kind, _ expected: [String: Any], _ properties: PropertiesReader) {
        var unreadable: [UInt16: Error] = [:]
        let actual = properties.getAllProperties(unreadable: &unreadable)
        for (id, error) in unreadable {
            failures.append("\(`where`) 0x\(String(format: "%04X", id)): unreadable: \(error)")
        }

        var seen: Set<UInt16> = []
        for (tag, value) in expected {
            let id = UInt16(tag.prefix(4), radix: 16)!
            let type = UInt16(tag.suffix(4), radix: 16)!
            seen.insert(id)
            let label = "\(`where`) \(tag)"
            if let error = value as? [String: Any], let code = error["error"] {
                // MSPST32 lists the property but has no value for it.
                if actual[id] != nil {
                    failures.append("\(label): MSPST32 gives error \(code), PstReader \(String(describing: actual[id]!))")
                }
                continue
            }
            if type == 0x000D {
                // A PtypObject property, which MAPI opens rather than reads, such as PidTagMessageRecipients or an
                // embedded message's PidTagAttachDataObject: PstReader doesn't list it.
                if actual[id] != nil {
                    failures.append("\(label): MSPST32 gives an object, PstReader \(String(describing: actual[id] ?? nil))")
                }
                continue
            }
            guard let found = actual[id] else {
                if !(Self.onlyMspst32[kind]?.contains(id) ?? false) {
                    failures.append("\(label): only MSPST32 lists it")
                }
                continue
            }
            if !same(type, value, found) && !Self.differsOnPurpose(version, kind, id) {
                failures.append("\(label): MSPST32 \(value), PstReader \(String(describing: found ?? nil))")
            }
        }

        for (id, value) in actual where !seen.contains(id) {
            if !Self.isStoredOnlyInPstReader(kind, id, properties) && !Self.isListedOnlyByLaterVersions(version, kind, id) {
                failures.append("\(`where`) 0x\(String(format: "%04X", id)): only PstReader lists it, \(String(describing: value ?? nil))")
            }
        }
    }

    /// Whether PstReader's value is the one MSPST32 gave, in mspst.py's JSON form.
    private func same(_ type: UInt16, _ expected: Any, _ actual: Any?) -> Bool {
        guard let actual = actual else {
            return false
        }

        func hex(_ data: Data) -> Any {
            // Values over 4,096 bytes are given as their size and SHA-256, which the test checks by size alone.
            return data.count > 4096 ? ["bytes": data.count] : data.map { String(format: "%02x", $0) }.joined()
        }
        func number(_ value: Any) -> Double? {
            switch value {
            case let v as Int: return Double(v)
            case let v as Int16: return Double(v)
            case let v as Int32: return Double(v)
            case let v as Int64: return Double(v)
            case let v as UInt32: return Double(v)
            case let v as Float: return Double(v)
            case let v as Double: return v
            case let v as NSNumber: return v.doubleValue
            default: return nil
            }
        }
        func date(_ value: Any) -> Date? {
            if let date = value as? Date {
                return date
            }
            return nil
        }
        func filetime(_ value: Any) -> Date? {
            guard let ticks = (value as? NSNumber)?.uint64Value else {
                return nil
            }
            return Date(timeIntervalSince1970: (Double(ticks) - 116_444_736_000_000_000) / 10_000_000)
        }
        func oleDate(_ value: Any) -> Date? {
            guard let days = number(value) else {
                return nil
            }
            return Date(timeIntervalSince1970: days * 86_400 - 2_209_161_600)
        }
        func guid(_ value: Any) -> String? {
            guard let v = value as? GUID else {
                return nil
            }
            var data = Data()
            withUnsafeBytes(of: v.data1.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: v.data2.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: v.data3.littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: v.data4)
            return data.map { String(format: "%02x", $0) }.joined()
        }
        func one(_ type: UInt16, _ expected: Any, _ actual: Any) -> Bool {
            switch type {
            case 0x0040:
                guard let a = filetime(expected), let b = date(actual) else { return false }
                return abs(a.timeIntervalSince(b)) < 0.002
            case 0x0007:
                guard let a = oleDate(expected), let b = date(actual) else { return false }
                return abs(a.timeIntervalSince(b)) < 0.002
            case 0x0006:
                guard let a = number(expected), let b = number(actual) else { return false }
                return abs(a / 10_000 - b) < 1e-9
            case 0x0002, 0x0003, 0x0014:
                guard let a = (expected as? NSNumber)?.int64Value, let b = number(actual) else { return false }
                return Double(a) == b
            case 0x0004, 0x0005:
                guard let a = number(expected), let b = number(actual) else { return false }
                return abs(a - b) <= 1e-6 * max(1, abs(a))
            case 0x000B:
                return (expected as? Bool) == (actual as? Bool)
            case 0x001E, 0x001F:
                if let big = expected as? [String: Any] {
                    // Its size in Windows-1252, which has one byte for each character, or in UTF-16. Not with
                    // Foundation's encoder, which Swift 6.0's Foundation on Linux doesn't have.
                    guard let text = actual as? String else { return false }
                    return (big["bytes"] as? Int) == (type == 0x001F ? 2 * text.utf16.count : text.unicodeScalars.count)
                }
                return (expected as? String) == (actual as? String)
            case 0x0048:
                return (expected as? String) == guid(actual)
            case 0x0102:
                guard let data = actual as? Data else { return false }
                if let big = expected as? [String: Any] {
                    return (big["bytes"] as? Int) == data.count
                }
                return (expected as? String) == hex(data) as? String
            default:
                return false
            }
        }

        if type & 0x1000 != 0 {
            guard let expected = expected as? [Any], let actual = actual as? [Any], expected.count == actual.count else {
                return false
            }
            return zip(expected, actual).allSatisfy { one(type & 0x0FFF, $0, $1) }
        }
        return one(type, expected, actual)
    }
}
