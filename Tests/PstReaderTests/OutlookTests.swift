//
//  OutlookTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
import MAPI
@testable import PstReader
import WindowsDataTypes
import XCTest

/// Files written by each Outlook version's own Personal Folders provider, one feature each: MSPST32.DLL 5.0.1457.3
/// from Outlook 97, and 5.5.2175.1 from Outlook 98. Tools/Outlook/generate.py says how each was made; these tests check
/// PstReader reads back exactly what it wrote.
final class OutlookTests: XCTestCase {
    /// The versions whose samples are in Resources/outlook<version>. Outlook 2003's and later versions' are in two sets
    /// each: ANSI files, and Unicode files (2003unicode, 2007unicode and 2010unicode).
    static let versions = ["97", "98", "2000", "2002", "2003", "2003unicode", "2007", "2007unicode", "2010", "2010unicode"]

    /// The versions that have the unicode_values sample: those whose MSPST32 accepts PT_UNICODE values.
    static let unicodeValuesVersions = ["2002", "2003", "2003unicode", "2007", "2007unicode", "2010", "2010unicode"]

    /// 1 January 1997, 12:00 UTC.
    private static let noon1997 = Date(timeIntervalSince1970: 852_120_000)

    private func open(_ recipe: String, _ version: String, password: String? = nil) throws -> PstFile {
        return try PstFile(data: try getData(name: "outlook\(version)_\(recipe)"), password: password)
    }

    /// The folder at `path` below the IPM subtree.
    private func folder(_ pst: PstFile, _ path: String...) throws -> PstFile.Folder {
        var folder = try pst.getIpmSubtree()
        for name in path {
            folder = try XCTUnwrap(folder[name], name)
        }
        return folder
    }

    private func messages(_ folder: PstFile.Folder) throws -> [PstFile.Message] {
        return try folder.getMessages().map { try $0.getMessageDetails() }
    }

    // MARK: - The store

    func testEveryFileHasItsFormatAndMspst32sDefaultFolders() throws {
        for version in OutlookTests.versions {
            for recipe in ["empty", "encryption_none", "encryption_compressible", "encryption_high", "folders",
                           "property_types", "value_sizes", "many_messages", "recipients", "attachments",
                           "named_properties", "deleted", "deleted_details"] + (version == "97" ? ["huge_attachment"] : []) {
                let pst = try open(recipe, version)
                XCTAssertEqual(version.hasSuffix("unicode") ? .unicode : .ansi, pst.nodeDatabase.type, "Outlook \(version) \(recipe)")
                XCTAssertFalse(pst.isPasswordProtected, "Outlook \(version) \(recipe)")
                let top = try folder(pst)
                for name in ["Deleted Items", "Inbox", "Outbox", "Sent Items"] {
                    XCTAssertNotNil(top[name], "\(recipe): \(name)")
                }
                XCTAssertEqual("Personal Folders", pst.messageStore?.displayName, "Outlook \(version) \(recipe)")
            }
        }
    }

    /// The MSPST32 of Outlook 2002 and later accepts PT_UNICODE values in an ANSI file, which earlier versions
    /// refuse, and store them as PT_STRING8 in the system's code page, Windows-1252 here. A character the code page lacks
    /// becomes a similar one where Windows has one (Ω becomes O in the body), and otherwise "?".
    func testOutlook2002StoresUnicodeValuesAsAnsi() throws {
        for version in ["2002", "2003", "2007", "2010"] {
            let pst = try open("unicode_values", version)
            XCTAssertEqual(.ansi, pst.nodeDatabase.type, version)
            let message = try XCTUnwrap(try messages(try folder(pst, "Inbox")).first)
            XCTAssertEqual("Grüße ?? ?", message.subject, version)
            XCTAssertEqual("Body O", message.body, version)
            let records = try PropertyContext.read(pst.nodeDatabase, nid: message.nid).records
            XCTAssertEqual([.string8, .string8], records.filter { [0x0037, 0x1000].contains($0.wPropId) }.map(\.wPropType),
                           version)
        }
    }

    /// In a Unicode file, Outlook 2003 and later store PT_UNICODE values as they are.
    func testOutlook2003StoresUnicodeValuesInAUnicodeFile() throws {
        for version in ["2003unicode", "2007unicode", "2010unicode"] {
            let pst = try open("unicode_values", version)
            XCTAssertEqual(.unicode, pst.nodeDatabase.type, version)
            let message = try XCTUnwrap(try messages(try folder(pst, "Inbox")).first)
            XCTAssertEqual("Grüße 日本 ✓", message.subject, version)
            XCTAssertEqual("Body Ω", message.body, version)
            let records = try PropertyContext.read(pst.nodeDatabase, nid: message.nid).records
            XCTAssertEqual([.string, .string], records.filter { [0x0037, 0x1000].contains($0.wPropId) }.map(\.wPropType),
                           version)
        }
    }

    /// The IPM subtree is the folder PidTagIpmSubtreeEntryId names, 0x8022 in every file Outlook writes. Outlook 2010
    /// names it "Top of Outlook data file".
    func testIpmSubtree() throws {
        for version in OutlookTests.versions {
            let top = try open("empty", version).getIpmSubtree()
            XCTAssertEqual(0x8022, top.nid.rawValue, version)
            XCTAssertEqual(version.hasPrefix("2010") ? "Top of Outlook data file" : "Top of Personal Folders", top.displayName,
                           version)
        }
    }

    func testEmptyStore() throws {
        for version in OutlookTests.versions {
            let pst = try open("empty", version)
            let root = try pst.getRootFolder()
            let top = version.hasPrefix("2010") ? "Top of Outlook data file" : "Top of Personal Folders"
            XCTAssertEqual(["IPM_COMMON_VIEWS", "IPM_VIEWS", "Search Root", top], root.children.compactMap(\.displayName).sorted())
            for folder in try folder(pst).children {
                XCTAssertEqual(0, folder.contentCount, folder.displayName ?? "")
                XCTAssertEqual([], try folder.getMessages().map(\.nid.rawValue))
            }
        }
    }

    // MARK: - Encryption

    /// [MS-PST] 2.2.2.6 bCryptMethod and 5.1–5.2: the same content under each encoding Outlook offers.
    func testEachEncryption() throws {
        for version in OutlookTests.versions {
            for (recipe, method) in [("encryption_none", 0), ("encryption_compressible", 1), ("encryption_high", 2)] {
                let data = try getData(name: "outlook\(version)_\(recipe)")
                // bCryptMethod is at 0x1CD in an ANSI header and 0x201 in a Unicode one.
                XCTAssertEqual(UInt8(method), data[version.hasSuffix("unicode") ? 0x201 : 0x1CD], "Outlook \(version) \(recipe)")

                let pst = try PstFile(data: data)
                let encrypted = try folder(pst, "Encrypted")
                XCTAssertEqual("Folder comment", encrypted.comment, "Outlook \(version) \(recipe)")
                let message = try XCTUnwrap(try messages(encrypted).first, recipe)
                XCTAssertEqual("Same in every encryption", message.subject, "Outlook \(version) \(recipe)")
                XCTAssertEqual("The body is the same in every file.", message.body, "Outlook \(version) \(recipe)")
                XCTAssertEqual(OutlookTests.noon1997, message.clientSubmitTime, "Outlook \(version) \(recipe)")
            }
        }
    }

    // MARK: - Folders

    func testFolderTree() throws {
        for version in OutlookTests.versions {
            let pst = try open("folders", version)
            var level = try folder(pst)
            for depth in 1...6 {
                level = try XCTUnwrap(level["Level \(depth)"], "Level \(depth)")
                XCTAssertEqual(depth < 6, level.subfolders)
            }
            XCTAssertEqual(["At the bottom"], try messages(level).map(\.subject))
            XCTAssertEqual(1, level.contentCount)

            let wide = try folder(pst, "Wide")
            XCTAssertEqual((0..<40).map { String(format: "Child %02d", $0) }, wide.children.compactMap(\.displayName).sorted())

            for (name, containerClass) in [("Calendar", "IPF.Appointment"), ("Contacts", "IPF.Contact"), ("Tasks", "IPF.Task")] {
                XCTAssertEqual(containerClass, try folder(pst, name).containerClass)
            }
        }
    }

    // MARK: - Values

    /// Every property type an ANSI PST holds, read back as written. Outlook 97 and 98 refuse Unicode strings
    /// (MAPI_E_BAD_CHARWIDTH), so there are none.
    func testEveryPropertyType() throws {
        for version in OutlookTests.versions {
            let pst = try open("property_types", version)
            let message = try XCTUnwrap(try messages(try folder(pst, "Inbox")).first)
            XCTAssertEqual("Every property type", message.subject)

            func value<T>(_ id: UInt16) -> T? { message.getProperty(id: id) }
            // PtypInteger16 is signed in MS-OXCDATA; PstReader returns its bits unsigned.
            XCTAssertEqual(-2, value(0x7C00) as Int16?)
            XCTAssertEqual(0x12345678, value(0x7C01) as Int32?)
            XCTAssertEqual(1.5, value(0x7C02) as Float?)
            XCTAssertEqual(2.25, value(0x7C03) as Double?)
            XCTAssertEqual(12345.6789, value(0x7C04) as Double?)
            XCTAssertEqual(OutlookTests.noon1997, value(0x7C05) as Date?)
            XCTAssertEqual(true, value(0x7C06) as Bool?)
            XCTAssertEqual(0x0123456789ABCDEF, value(0x7C07) as Int64?)
            XCTAssertEqual("ANSI text: café", value(0x7C08) as String?)
            XCTAssertEqual(OutlookTests.noon1997, value(0x7C09) as Date?)
            XCTAssertEqual(GUID(0x03020100, 0x0504, 0x0706, [0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F]), value(0x7C0A) as GUID?)
            XCTAssertEqual(Data([1, 2, 3]), value(0x7C0B) as Data?)
            XCTAssertEqual([1, -1], value(0x7C0C) as [Int16]?)
            XCTAssertEqual([1, 2, 3], value(0x7C0D) as [Int32]?)
            XCTAssertEqual([0.5, 1.5], value(0x7C0E) as [Double]?)
            XCTAssertEqual([1, 2], value(0x7C0F) as [Int64]?)
            XCTAssertEqual(["one", "twé"], value(0x7C10) as [String]?)
            XCTAssertEqual([OutlookTests.noon1997, OutlookTests.noon1997 + 86_400], value(0x7C11) as [Date]?)
            XCTAssertEqual([GUID(0x03020100, 0x0504, 0x0706, [0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F]),
                            GUID(0x13121110, 0x1514, 0x1716, [0x18, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F])],
                           value(0x7C12) as [GUID]?)
            XCTAssertEqual([Data([1]), Data([2, 3])], value(0x7C13) as [Data]?)
            XCTAssertEqual(false, value(0x7C14) as Bool?)
            XCTAssertEqual("", value(0x7C15) as String?)
            XCTAssertEqual(Data(), value(0x7C16) as Data?)
        }
    }

    /// [MS-PST] 2.3.1.1 and 2.2.2.8.3.2: a value in the heap, one big enough for a subnode, and bodies big enough for
    /// a data tree.
    func testValueSizes() throws {
        for version in OutlookTests.versions {
            let pst = try open("value_sizes", version)
            let bySubject = Dictionary(uniqueKeysWithValues: try messages(try folder(pst, "Inbox")).map { ($0.subject ?? "", $0) })
            XCTAssertEqual(String(repeating: "h", count: 3500), bySubject["Heap"]?.body)
            XCTAssertEqual(String(repeating: "s", count: 3700), bySubject["Subnode"]?.body)

            let line = "The quick brown fox jumps over the lazy dog. 0123456789\r\n"
            // By bytes: "\r\n" is one Character in Swift.
            let text = String(decoding: String(repeating: line, count: 100_000 / line.utf8.count + 1).utf8.prefix(100_000), as: UTF8.self)
            XCTAssertEqual(text, bySubject["Data tree"]?.body)

            let binary = Data((0..<40_000).map { UInt8($0 % 251) })
            XCTAssertEqual(binary, bySubject["Big binary"]?.getProperty(id: 0x7C00) as Data?)
        }
    }

    /// [MS-PST] 2.2.2.8.3.2.2: 17,000,000 bytes need more blocks than one XBLOCK lists, so the data tree has an
    /// XXBLOCK at its top.
    func testHugeAttachment() throws {
        for version in ["97"] {
            let pst = try open("huge_attachment", version)
            let message = try XCTUnwrap(try messages(try folder(pst, "Inbox")).first)
            let attachment = try XCTUnwrap(message.attachments.first).getAttachmentDetails()
            XCTAssertEqual("huge.bin", attachment.filename)
            let data = try XCTUnwrap(attachment.fileData)
            XCTAssertEqual(17_000_000, data.count)
            data.withUnsafeBytes { bytes in
                for offset in stride(from: 0, to: 17_000_000, by: 4) where bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) != UInt32(offset) {
                    return XCTFail("word at \(offset)")
                }
            }
        }
    }

    // MARK: - Messages

    /// 600 messages: the folder's contents table and the file's B-trees span many pages.
    func testManyMessages() throws {
        for version in OutlookTests.versions {
            let pst = try open("many_messages", version)
            let inbox = try folder(pst, "Inbox")
            XCTAssertEqual(600, inbox.contentCount)
            let rows = try inbox.getMessages()
            XCTAssertEqual((0..<600).map { String(format: "Message %03d", $0) }, rows.compactMap(\.subject).sorted())
            for row in rows {
                let message = try row.getMessageDetails()
                let i = try XCTUnwrap(Int(try XCTUnwrap(message.subject).dropFirst("Message ".count)))
                XCTAssertEqual("Body \(i)", message.body)
                XCTAssertEqual(Int32(i % 3), message.getProperty(id: 0x0017) as Int32?)
                XCTAssertEqual(OutlookTests.noon1997 + Double(i) * 3600, message.messageDeliveryTime)
            }
        }
    }

    func testRecipients() throws {
        for version in OutlookTests.versions {
            let pst = try open("recipients", version)
            let message = try XCTUnwrap(try messages(try folder(pst, "Sent Items")).first)
            XCTAssertEqual("Me", message.senderName)
            XCTAssertEqual("me@example.com", message.senderEmailAddress)
            XCTAssertEqual("Ann To; Bob To", message.displayTo)
            XCTAssertEqual("Cat Cc", message.displayCc)
            XCTAssertEqual("Dan Bcc", message.displayBcc)
            XCTAssertEqual(["Ann To", "Bob To", "Cat Cc", "Dan Bcc"], message.recipients.compactMap(\.displayName))
            XCTAssertEqual(["ann@example.com", "bob@example.com", "cat@example.com", "dan@example.com"],
                           message.recipients.compactMap(\.emailAddress))
            XCTAssertEqual([.primaryRecipient, .primaryRecipient, .ccRecipient, .bccRecipient], message.recipients.compactMap(\.recipientType))
            XCTAssertEqual(["SMTP", "SMTP", "SMTP", "SMTP"], message.recipients.compactMap(\.addressType))
        }
    }

    /// Attachments by value and embedded messages, one inside another.
    func testAttachments() throws {
        for version in OutlookTests.versions {
            let pst = try open("attachments", version)
            let message = try XCTUnwrap(try messages(try folder(pst, "Inbox")).first)
            XCTAssertEqual(true, message.hasAttachments)
            let attachments = try message.attachments.map { try $0.getAttachmentDetails() }
            XCTAssertEqual(3, attachments.count)

            let hello = attachments[0]
            XCTAssertEqual("hello.txt", hello.filename)
            XCTAssertEqual(".txt", hello.attachExtension)
            XCTAssertEqual("text/plain", hello.mimeType)
            XCTAssertEqual(Data("Hello, world!\r\n".utf8), hello.fileData)
            XCTAssertEqual(0, hello.renderingPosition)

            XCTAssertEqual("big.bin", attachments[1].filename)
            XCTAssertEqual(Data((0..<50_000).map { UInt8($0 % 253) }), attachments[1].fileData)

            XCTAssertEqual("Embedded", attachments[2].displayName)
            XCTAssertNil(try attachments[0].getEmbeddedMessage())
            let embedded = try XCTUnwrap(try attachments[2].getEmbeddedMessage())
            XCTAssertTrue(embedded.isEmbedded)
            XCTAssertEqual("Embedded", embedded.subject)
            XCTAssertEqual("Inside one message", embedded.body)
            XCTAssertEqual(["Eve"], embedded.recipients.compactMap(\.displayName))

            let innerAttachment = try XCTUnwrap(embedded.attachments.first).getAttachmentDetails()
            let innermost = try XCTUnwrap(try innerAttachment.getEmbeddedMessage())
            XCTAssertEqual("Innermost", innermost.subject)
            XCTAssertEqual("Inside two messages", innermost.body)
            let deep = try XCTUnwrap(innermost.attachments.first).getAttachmentDetails()
            XCTAssertEqual("deep.txt", deep.filename)
            XCTAssertEqual(Data("deep".utf8), deep.fileData)
        }
    }

    /// [MS-PST] 2.4.7: named properties by number and by name, in two property sets.
    func testNamedProperties() throws {
        for version in OutlookTests.versions {
            let pst = try open("named_properties", version)
            let bySubject = Dictionary(uniqueKeysWithValues: try messages(try folder(pst, "Inbox")).map { ($0.subject ?? "", $0) })
            let one = try XCTUnwrap(bySubject["Named one"])
            XCTAssertEqual(true, one.getProperty(name: NamedProperty(set: .common, lid: 0x8503)) as Bool?)
            XCTAssertEqual("Follow up", one.getProperty(name: NamedProperty(set: .common, lid: 0x8530)) as String?)
            XCTAssertEqual(42, one.getProperty(name: NamedProperty(set: .publicStrings, name: "Custom Field")) as Int32?)
            XCTAssertNil(one.getProperty(name: NamedProperty(set: .publicStrings, name: "Another")) as String?)

            let two = try XCTUnwrap(bySubject["Named two"])
            XCTAssertEqual("Second", two.getProperty(name: NamedProperty(set: .publicStrings, name: "Another")) as String?)
            XCTAssertNil(two.getProperty(name: NamedProperty(set: .common, lid: 0x8503)) as Bool?)
        }
    }

    /// Deleted messages and folders are gone from the tables and the node tree, and the counts follow.
    func testDeletedItems() throws {
        for version in OutlookTests.versions {
            let pst = try open("deleted", version)
            let inbox = try folder(pst, "Inbox")
            XCTAssertEqual(6, inbox.contentCount)
            XCTAssertEqual([0, 2, 4, 6, 8, 9].map { "Kept or deleted \($0)" }, try inbox.getMessages().compactMap(\.subject).sorted())
            for message in try messages(inbox) {
                XCTAssertEqual(String(repeating: "x", count: 5000), message.body)
            }
            XCTAssertNil(try folder(pst)["Gone"])
        }
    }

    /// The messages left after deleting 1, 3 and 5, each with its own body, recipients and attachment, and the
    /// changed message as it is now. CarvingTests recovers the deleted ones.
    func testDeletedDetails() throws {
        for version in OutlookTests.versions {
            let pst = try open("deleted_details", version)
            let inbox = try folder(pst, "Inbox")
            XCTAssertEqual(4, inbox.contentCount)
            let bySubject = Dictionary(uniqueKeysWithValues: try messages(inbox).map { ($0.subject ?? "", $0) })
            XCTAssertEqual(["After the change", "Details 0", "Details 2", "Details 4"], bySubject.keys.sorted())
            XCTAssertEqual(String(repeating: "Second version. ", count: 400), bySubject["After the change"]?.body)
            for i in [0, 2, 4] {
                let message = try XCTUnwrap(bySubject["Details \(i)"])
                XCTAssertEqual(String(repeating: "Body of message \(i). ", count: 300 + i), message.body)
                XCTAssertEqual((0..<8).map { "person\(i).\($0)@example.com" }, message.recipients.map(\.emailAddress))
                let attachment = try XCTUnwrap(message.attachments.first).getAttachmentDetails()
                XCTAssertEqual("file\(i).bin", attachment.filename)
                XCTAssertEqual(Data((0..<(6_000 + i)).map { UInt8((i * 37 + $0) % 251) }), attachment.attachDataBinary)
            }
        }
    }

    // MARK: - Password

    /// [MS-PST] 2.4.3.3: Outlook 97 and 98 store the CRC-32 of the password's Windows-1252 bytes as typed: "café" is
    /// 63 61 66 E9.
    func testPasswordSetByOutlook() throws {
        for version in OutlookTests.versions {
            let data = try getData(name: "outlook\(version)_password")
            XCTAssertThrowsError(try PstFile(data: data)) { error in
                guard case PstReadError.passwordRequired = error else { return XCTFail("\(error)") }
            }
            XCTAssertThrowsError(try PstFile(data: data, password: "CAFÉ"))
            XCTAssertThrowsError(try PstFile(data: data, password: "cafe"))

            let pst = try PstFile(data: data, password: "café")
            XCTAssertEqual(Int32(bitPattern: CRC32.compute([0x63, 0x61, 0x66, 0xE9])), pst.messageStore?.pstPassword)
            XCTAssertEqual("Unlocked", try messages(try folder(pst, "Inbox")).first?.body)
        }
    }
}
