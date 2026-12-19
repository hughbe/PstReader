//
//  PstInspect.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import MAPI
import PstReader
import WindowsDataTypes

/// `pstinspect`: prints any level of a PST or OST, from its folders and messages down to its blocks, as text or
/// JSON, and checks, carves and extracts from it.
public enum PstInspect: Sendable {
    public static let usage = """
    Usage: pstinspect <command> <file> [arguments] [options]

    Messages and folders:
      info                      The file's type, encryption, header and size
      folders                   The folder tree
      messages <folder>         A folder's messages (--associated for its associated contents)
      message <message>         A message's properties, best body, recipients and attachments
      save-attachment <message> <attachment> --output <path>
                                Write an attachment's data to a file
      names                     The named-property map
      dump                      The message store, and every folder, message, recipient, attachment and
                                embedded message, with all of their properties

    Forensics:
      check                     Everything MS-PST says is wrong with the file; exits 1 if anything is
      carve                     Deleted messages, folders and attachments, and earlier versions of them

    Structures:
      nodes                     Every node in the NBT
      blocks                    Every block in the BBT
      pages                     Every page of the NBT and BBT
      maps                      The allocation maps
      node <node>               A node's entry, data tree and subnodes
      block <bid>               A block's entry, trailer and data (--stored for the bytes as stored)
      properties <node>         A node's property context, with where each value is in the file
      table <node>              A node's table context: its columns and rows
      heap <node>               A node's heap and its allocations

    A node, folder, message or attachment is a NID, in hex (0x200024) or decimal. A subnode is its node's NID
    then the subnode's, with a slash between: 0x200024/0x8025.

    Options:
      --json                    Write JSON instead of text
      --password <password>     The file's password, if it has one
      --ignore-password         Open a password-protected file without its password
      --recover                 Read past damage, and list what was read past
      --full                    Don't shorten long strings and binary values in text
      --limit <n>               List at most n items
      --stored                  For block: the bytes as stored, still encoded or compressed
      --associated              For messages: the folder's associated contents
      --output <path>           For save-attachment: where to write the data
    """

    /// Exit statuses.
    public enum Status: Int32, Sendable {
        case success = 0
        /// `check` found problems.
        case problemsFound = 1
        /// The arguments weren't understood.
        case usage = 2
        /// The file, or what was asked for, couldn't be read.
        case failure = 3
    }

    /// Runs `pstinspect` with `arguments`, not including the program's name. Writes the report to `output` and
    /// anything else, such as an error, to `error`.
    public static func run(_ arguments: [String], output: (String) -> Void, error: (String) -> Void) -> Status {
        let options: Options
        do {
            options = try Options(arguments)
        } catch let usageError as UsageError {
            error("pstinspect: \(usageError.message)\n\n\(usage)\n")
            return .usage
        } catch {
            return .usage
        }
        if options.help {
            output(usage + "\n")
            return .success
        }

        do {
            var inspector = Inspector(options: options)
            let (report, status) = try inspector.run()
            output(options.json ? report.json : report.text)
            return status
        } catch let usageError as UsageError {
            error("pstinspect: \(usageError.message)\n\n\(usage)\n")
            return .usage
        } catch let failure as Failure {
            error("pstinspect: \(failure.message)\n")
            return .failure
        } catch PstReadError.passwordRequired {
            error("pstinspect: the file has a password: give it with --password, or open it anyway with --ignore-password\n")
            return .failure
        } catch PstReadError.invalidDwMagic {
            error("pstinspect: the file isn't a PST or OST: it doesn't start with !BDN\n")
            return .failure
        } catch PstReadError.incorrectPassword {
            error("pstinspect: that isn't the file's password\n")
            return .failure
        } catch let readError {
            error("pstinspect: \(readError)\n")
            return .failure
        }
    }
}

struct UsageError: Error {
    let message: String
}

struct Failure: Error {
    let message: String
}

struct Options {
    var command = ""
    var path = ""
    var arguments: [String] = []
    var json = false
    var password: String?
    var ignorePassword = false
    var recover = false
    var full = false
    var limit: Int?
    var stored = false
    var associated = false
    var outputPath: String?
    var help = false

    init(_ arguments: [String]) throws {
        var positional: [String] = []
        var iterator = arguments.makeIterator()
        func value(for option: String) throws -> String {
            guard let value = iterator.next() else {
                throw UsageError(message: "\(option) needs a value")
            }
            return value
        }
        while let argument = iterator.next() {
            switch argument {
            case "--json": json = true
            case "--password": password = try value(for: argument)
            case "--ignore-password": ignorePassword = true
            case "--recover": recover = true
            case "--full": full = true
            case "--stored": stored = true
            case "--associated": associated = true
            case "--output", "-o": outputPath = try value(for: argument)
            case "--limit":
                let text = try value(for: argument)
                guard let limit = Int(text), limit >= 0 else {
                    throw UsageError(message: "--limit needs a number, not \(text)")
                }
                self.limit = limit
            case "--help", "-h", "help":
                help = true
            case _ where argument.hasPrefix("-") && argument.count > 1:
                throw UsageError(message: "unknown option \(argument)")
            default:
                positional.append(argument)
            }
        }
        if help {
            return
        }
        guard positional.count >= 2 else {
            throw UsageError(message: positional.isEmpty ? "no command" : "no file")
        }
        command = positional[0]
        path = positional[1]
        self.arguments = Array(positional.dropFirst(2))
    }
}

struct Inspector {
    let options: Options
    private var file: PstFile?

    init(options: Options) {
        self.options = options
    }

    mutating func run() throws -> (Report, PstInspect.Status) {
        let commands: [String: (inout Inspector) throws -> Report] = [
            "info": { try $0.info() },
            "folders": { try $0.folders() },
            "messages": { try $0.messages() },
            "message": { try $0.message() },
            "save-attachment": { try $0.saveAttachment() },
            "names": { try $0.names() },
            "dump": { try $0.dump() },
            "carve": { try $0.carve() },
            "nodes": { try $0.nodes() },
            "blocks": { try $0.blocks() },
            "pages": { try $0.pages() },
            "maps": { try $0.maps() },
            "node": { try $0.node() },
            "block": { try $0.block() },
            "properties": { try $0.properties() },
            "table": { try $0.table() },
            "heap": { try $0.heap() },
        ]
        if options.command == "check" {
            return try check()
        }
        guard let command = commands[options.command] else {
            throw UsageError(message: "unknown command \(options.command)")
        }
        var report = try command(&self)
        // In recovery, say what was read past to produce the report.
        if options.recover, let file = file, !file.problems.isEmpty, case let .object(fields) = report {
            report = .object(fields + [("readProblems", .array(file.problems.map { .string($0.description) }))])
        }
        return (report, .success)
    }

    // MARK: - Opening the file and naming things

    private var url: URL {
        return URL(fileURLWithPath: options.path)
    }

    private func checkFileExists() throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: options.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw Failure(message: "there's no file at \(options.path)")
        }
    }

    /// Reads a structure, saying which node it was read from if it can't be.
    private func read<T>(_ what: String, of nid: NID, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw Failure(message: "node \(Self.hex(nid.rawValue)) has no \(what) that can be read: \(error)")
        }
    }

    private mutating func open() throws -> PstFile {
        if let file = file {
            return file
        }
        try checkFileExists()
        let password: PstFile.PasswordOption = options.ignorePassword ? .ignoreProtection : .password(options.password)
        let opened = try PstFile(contentsOf: url, password: password, options: options.recover ? .recover : [])
        file = opened
        return opened
    }

    private func argument(_ index: Int, _ name: String) throws -> String {
        guard index < options.arguments.count else {
            throw UsageError(message: "\(options.command) needs a \(name)")
        }
        return options.arguments[index]
    }

    private func number(_ text: String, _ name: String) throws -> UInt64 {
        let lowercased = text.lowercased()
        let value = lowercased.hasPrefix("0x") ? UInt64(lowercased.dropFirst(2), radix: 16) : UInt64(lowercased)
        guard let number = value else {
            throw UsageError(message: "\(text) isn't a \(name): give it in hex, like 0x21, or decimal")
        }
        return number
    }

    private func nid(_ text: String) throws -> NID {
        let value = try number(text, "NID")
        guard value <= UInt64(UInt32.max) else {
            throw UsageError(message: "\(text) is too large for a NID")
        }
        return NID(rawValue: UInt32(value))
    }

    /// A node, or a subnode by its path from a node in the NBT: the node, and the subnode BTree that holds it.
    private mutating func resolve(_ path: String) throws -> (nid: NID, entry: NodeEntry, subnodes: SubnodeTree?) {
        let nids = try path.split(separator: "/", omittingEmptySubsequences: false).map { try nid(String($0)) }
        let nodeDatabase = try open().nodeDatabase
        guard let first = nids.first, var entry = try nodeDatabase.node(first) else {
            throw Failure(message: "there's no node \(path) in the NBT")
        }
        var subnodes: SubnodeTree?
        for subnode in nids.dropFirst() {
            guard let tree = try nodeDatabase.subnodes(of: entry), let child = tree.node(subnode) else {
                throw Failure(message: "node \(Self.hex(entry.nid.rawValue)) has no subnode \(Self.hex(subnode.rawValue))")
            }
            entry = child
            subnodes = tree
        }
        return (entry.nid, entry, subnodes)
    }

    static func hex<T: BinaryInteger>(_ value: T) -> String {
        return "0x" + String(value, radix: 16, uppercase: true)
    }

    private static func hex(_ nid: NID) -> Report {
        return .string(hex(nid.rawValue))
    }

    private static func hex(_ bid: BID) -> Report {
        return .string(hex(bid.rawValue))
    }

    private static func describe(_ value: Any) -> Report {
        return .string(String(describing: value))
    }

    private mutating func namedProperties() -> NamedPropertyMap? {
        return try? open().namedPropertyMap()
    }

    /// A property's name: its PidTag or PidLid name, or for a named property, its GUID and name or LID.
    private func name(of id: UInt16, names: NamedPropertyMap?) -> String? {
        if id >= 0x8000 {
            return names?.name(of: id)?.description
        }
        if let property = PropertyId(rawValue: id) {
            return String(describing: property)
        }
        if let property = PstPropertyId(rawValue: id) {
            return String(describing: property)
        }
        return nil
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter
    }()

    /// A property value as a report. In text, without `--full`, long strings and binary values are shortened.
    func value(_ value: Any?) -> Report {
        guard let value = value else {
            return .null
        }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            return self.value(mirror.children.first?.value)
        }
        let shorten = !options.full && !options.json
        switch value {
        case let string as String:
            guard shorten, string.count > 300 else {
                return .string(string)
            }
            return .string(String(string.prefix(300)) + "… (\(string.count) characters)")
        case let bool as Bool:
            return .bool(bool)
        case let int as Int: return .int(Int64(int))
        case let int as Int8: return .int(Int64(int))
        case let int as Int16: return .int(Int64(int))
        case let int as Int32: return .int(Int64(int))
        case let int as Int64: return .int(int)
        case let int as UInt: return .uint(UInt64(int))
        case let int as UInt8: return .uint(UInt64(int))
        case let int as UInt16: return .uint(UInt64(int))
        case let int as UInt32: return .uint(UInt64(int))
        case let int as UInt64: return .uint(int)
        case let float as Float: return .double(Double(float))
        case let double as Double: return .double(double)
        case let date as Date:
            return .string(Self.dateFormatter.string(from: date))
        case let data as Data:
            return bytes(data, shorten: shorten)
        // An empty array of any type casts to [UInt8], so an empty multi-valued property is an array.
        case let data as [UInt8] where type(of: value) == [UInt8].self:
            return bytes(Data(data), shorten: shorten)
        case let guid as GUID:
            return .string(guid.description)
        case let array as [Any]:
            return .array(array.map { self.value($0) })
        default:
            return .string(String(describing: value))
        }
    }

    private func bytes(_ data: Data, shorten: Bool) -> Report {
        guard shorten, data.count > 64 else {
            return .string(Self.hexString(data))
        }
        return .string(Self.hexString(data.prefix(64)) + "… (\(data.count) bytes)")
    }

    static func hexString<D: Collection>(_ bytes: D) -> String where D.Element == UInt8 {
        let digits = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0xF)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// 16 bytes to a line: the offset, the bytes in hex, and the printable ones as ASCII.
    static func hexDump(_ data: Data) -> String {
        let bytes = [UInt8](data)
        var lines: [String] = []
        var offset = 0
        while offset < bytes.count {
            let line = bytes[offset..<min(offset + 16, bytes.count)]
            let address = String(offset, radix: 16)
            var text = String(repeating: "0", count: max(0, 8 - address.count)) + address + "  "
            for (index, byte) in line.enumerated() {
                text += hexString([byte]).lowercased() + (index == 7 ? "  " : " ")
            }
            text += String(repeating: "   ", count: 16 - line.count) + (line.count <= 8 ? " " : "")
            text += "|" + String(line.map { (0x20..<0x7F).contains($0) ? Character(UnicodeScalar($0)) : "." }) + "|"
            lines.append(text)
            offset += 16
        }
        return lines.joined(separator: "\n")
    }

    private func limited<T>(_ items: [T]) -> [T] {
        guard let limit = options.limit else {
            return items
        }
        return Array(items.prefix(limit))
    }

    /// Every property an object has, by ID, with its name and value, or the error reading it.
    private func propertyList(_ properties: PropertiesReader, names: NamedPropertyMap?) -> Report {
        var unreadable: [UInt16: Error] = [:]
        let values = properties.getAllProperties(unreadable: &unreadable)
        let ids = Set(values.keys).union(unreadable.keys).sorted()
        return .array(ids.map { id in
            var fields: [(String, Report)] = [("id", .string(Self.hex(id)))]
            fields.append(("name", name(of: id, names: names).map(Report.string) ?? .null))
            if let error = unreadable[id] {
                fields.append(("error", Self.describe(error)))
            } else {
                fields.append(("value", value(values[id] ?? nil)))
            }
            return .object(fields)
        })
    }

    private func property(_ properties: PropertiesReader, _ id: PropertyId) -> Report {
        return value((try? properties.getProperty(id: id.rawValue)) ?? nil)
    }

    // MARK: - Messages and folders

    private mutating func info() throws -> Report {
        let file = try open()
        let nodeDatabase = file.nodeDatabase
        let header = nodeDatabase.header
        let root = header.root
        var fields: [(String, Report)] = [
            ("type", Self.describe(nodeDatabase.type)),
            ("ost", .bool(nodeDatabase.isOst)),
            ("encryption", Self.describe(header.bCryptMethod)),
            ("passwordProtected", .bool(file.isPasswordProtected)),
        ]
        if let store = file.messageStore {
            fields.append(("displayName", property(store.properties, .tagDisplayName)))
        }
        fields.append(("fileSize", .uint(root.ibFileEof.rawValue)))
        fields.append(("nodes", .int(Int64(try nodeDatabase.nodes().count))))
        fields.append(("blocks", .int(Int64(try nodeDatabase.blocks().count))))
        fields.append(("header", .object([
            ("wVer", .uint(UInt64(header.wVer))),
            ("wVerClient", .uint(UInt64(header.wVerClient))),
            ("bidNextB", Self.hex(header.bidNextB)),
            ("bidNextP", Self.hex(header.bidNextP)),
            ("dwUnique", .uint(UInt64(header.dwUnique))),
            ("ibFileEof", .uint(root.ibFileEof.rawValue)),
            ("ibAMapLast", .uint(root.ibAMapLast.rawValue)),
            ("cbAMapFree", .uint(root.cbAMapFree)),
            ("cbPMapFree", .uint(root.cbPMapFree)),
            ("fAMapValid", Self.describe(root.fAMapValid)),
            ("nbtRoot", .object([("bid", Self.hex(root.BREFNBT.bid)), ("offset", .uint(root.BREFNBT.ib.rawValue))])),
            ("bbtRoot", .object([("bid", Self.hex(root.BREFBBT.bid)), ("offset", .uint(root.BREFBBT.ib.rawValue))])),
        ])))
        return .object(fields)
    }

    private mutating func folders() throws -> Report {
        let root = try open().getRootFolder()
        // A hierarchy table can list one of the folder's own ancestors, which would make the tree endless. Such a
        // folder is reported by its NID alone.
        var path: Set<NID> = []
        func report(_ folder: PstFile.Folder) -> Report {
            guard path.insert(folder.nid).inserted else {
                return .object([("nid", Self.hex(folder.nid)), ("ancestor", .bool(true))])
            }
            defer { path.remove(folder.nid) }
            var fields: [(String, Report)] = [
                ("nid", Self.hex(folder.nid)),
                ("name", property(folder.properties, .tagDisplayName)),
                ("messages", property(folder.properties, .tagContentCount)),
                ("unread", property(folder.properties, .tagContentUnreadCount)),
            ]
            if folder.isSearchFolder {
                fields.append(("searchFolder", .bool(true)))
            }
            if let error = folder.propertiesError {
                fields.append(("propertiesError", Self.describe(error)))
            }
            if let error = folder.subfoldersError {
                fields.append(("subfoldersError", Self.describe(error)))
            }
            if !folder.children.isEmpty {
                fields.append(("subfolders", .array(folder.children.map(report))))
            }
            if !folder.searchFolders.isEmpty {
                fields.append(("searchFolders", .array(folder.searchFolders.map(report))))
            }
            return .object(fields)
        }
        return report(root)
    }

    private func summary(of message: PstFile.Message) -> Report {
        return .object([
            ("nid", Self.hex(message.nid)),
            ("class", property(message.properties, .tagMessageClass)),
            ("subject", property(message.properties, .tagSubject)),
            ("from", property(message.properties, .tagSenderName)),
            ("received", property(message.properties, .tagMessageDeliveryTime)),
            ("size", property(message.properties, .tagMessageSize)),
        ])
    }

    private mutating func messages() throws -> Report {
        let folder = try open().getFolder(nid: try nid(argument(0, "folder")))
        let messages = options.associated ? try folder.associatedContents() : try folder.messages()
        return .object([
            ("folder", Self.hex(folder.nid)),
            ("name", property(folder.properties, .tagDisplayName)),
            ("count", .int(Int64(messages.count))),
            ("messages", .array(limited(Array(messages)).map(summary))),
        ])
    }

    /// A message, with all its properties, recipients and attachments, found through the folder that holds it.
    private mutating func findMessage(_ text: String) throws -> PstFile.Message {
        let target = try nid(text)
        let file = try open()
        guard let entry = try file.nodeDatabase.node(target) else {
            throw Failure(message: "there's no node \(text) in the NBT")
        }
        guard target.type == .normalMessage || target.type == .assocMessage else {
            throw Failure(message: "node \(text) is a \(target.type) node, not a message")
        }
        guard let parent = entry.parentNid else {
            throw Failure(message: "node \(text) has no parent folder, so it isn't a message")
        }
        let folder = try file.getFolder(nid: parent)
        for messages in [try folder.messages(), try folder.associatedContents()] {
            if let message = messages.first(where: { $0.nid == target }) {
                return try message.getMessageDetails()
            }
        }
        throw Failure(message: "folder \(Self.hex(parent.rawValue)) doesn't list message \(text)")
    }

    private mutating func message() throws -> Report {
        let message = try findMessage(argument(0, "message"))
        let names = namedProperties()
        var fields: [(String, Report)] = [
            ("nid", Self.hex(message.nid)),
            ("folder", message.folder.map { Self.hex($0.nid) } ?? .null),
            ("properties", propertyList(message.properties, names: names)),
        ]
        if let error = message.propertiesError {
            fields.append(("propertiesError", Self.describe(error)))
        }
        // [MS-OXBBODY] The body most like the original, with HTML or text that RTF was made from read out of it.
        switch message.bestBody {
        case .html(let html)?:
            fields.append(("body", .object([("format", .string("html")), ("content", value(html))])))
        case .text(let text)?:
            fields.append(("body", .object([("format", .string("text")), ("content", value(text))])))
        case .rtf(let rtf)?:
            fields.append(("body", .object([("format", .string("rtf")), ("content", value(rtf))])))
        case nil:
            fields.append(("body", .null))
        }
        fields.append(("recipients", .array(message.recipients.map { recipient in
            .object([
                ("name", property(recipient.properties, .tagDisplayName)),
                ("address", property(recipient.properties, .tagEmailAddress)),
                ("addressType", property(recipient.properties, .tagAddressType)),
                ("type", property(recipient.properties, .tagRecipientType)),
            ])
        })))
        if let error = message.recipientsError {
            fields.append(("recipientsError", Self.describe(error)))
        }
        fields.append(("attachments", .array(message.attachments.map { attachment in
            let longName = property(attachment.properties, .tagAttachLongFilename)
            let name: Report
            if case .null = longName {
                name = property(attachment.properties, .tagAttachFilename)
            } else {
                name = longName
            }
            return .object([
                ("nid", Self.hex(attachment.nid)),
                ("filename", name),
                ("size", property(attachment.properties, .tagAttachSize)),
                ("method", property(attachment.properties, .tagAttachMethod)),
            ])
        })))
        if let error = message.attachmentsError {
            fields.append(("attachmentsError", Self.describe(error)))
        }
        return .object(fields)
    }

    private mutating func saveAttachment() throws -> Report {
        let message = try findMessage(argument(0, "message"))
        let target = try nid(argument(1, "attachment"))
        guard let outputPath = options.outputPath else {
            throw UsageError(message: "save-attachment needs --output <path>")
        }
        guard let attachment = message.attachments.first(where: { $0.nid == target }) else {
            throw Failure(message: "message \(Self.hex(message.nid.rawValue)) has no attachment \(Self.hex(target.rawValue))")
        }
        let output = URL(fileURLWithPath: outputPath)
        guard try attachment.getAttachmentDetails().writeData(to: output) else {
            throw Failure(message: "attachment \(Self.hex(target.rawValue)) has no data: it may be an embedded message or a link")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? NSNumber)?.uint64Value
        return .object([
            ("attachment", Self.hex(target)),
            ("written", .string(outputPath)),
            ("bytes", size.map(Report.uint) ?? .null),
        ])
    }

    private mutating func names() throws -> Report {
        let map = try open().namedPropertyMap()
        return .object([
            ("bucketCount", map.bucketCount.map { .int(Int64($0)) } ?? .null),
            ("count", .int(Int64(map.entries.count))),
            ("entries", .array(limited(map.entries).map { entry in
                var fields: [(String, Report)] = [("id", .string(Self.hex(entry.id)))]
                if let name = entry.name {
                    fields.append(("guid", .string(name.guid.description)))
                    if let lid = name.lid {
                        fields.append(("lid", .string(Self.hex(lid))))
                    }
                    if let string = name.name {
                        fields.append(("name", .string(string)))
                    }
                }
                if let error = entry.nameError {
                    fields.append(("error", Self.describe(error)))
                }
                return .object(fields)
            })),
        ])
    }

    /// Every property an object lists, by ID, with its value or the error reading it. `calculated` marks a value
    /// PstReader calculates rather than reads as stored ([MS-PST] 2.5).
    private func allProperties(_ properties: PropertiesReader) -> Report {
        return .array(properties.propertyIds.map { id in
            var fields: [(String, Report)] = [("id", .string(Self.hex(id)))]
            do {
                fields.append(("value", value(try properties.getProperty(id: id))))
            } catch {
                fields.append(("error", Self.describe(error)))
            }
            if properties.isCalculated(id: id) {
                fields.append(("calculated", .bool(true)))
            }
            return .object(fields)
        })
    }

    /// A message with all of its properties, recipients and attachments, and each attachment's embedded message.
    private func dump(_ listed: PstFile.Message) -> Report {
        var fields: [(String, Report)] = [("nid", Self.hex(listed.nid))]
        let message: PstFile.Message
        do {
            message = try listed.getMessageDetails()
        } catch {
            return .object(fields + [("error", Self.describe(error))])
        }
        fields.append(("properties", allProperties(message.properties)))
        // [MS-PST] 2.5.3.1: PidTagMessageStatus is read from the folder's contents table, and isn't listed.
        fields.append(("status", property(message.properties, .tagMessageStatus)))
        if let error = message.propertiesError {
            fields.append(("propertiesError", Self.describe(error)))
        }
        fields.append(("recipients", .array(message.recipients.map { .object([("properties", allProperties($0.properties))]) })))
        if let error = message.recipientsError {
            fields.append(("recipientsError", Self.describe(error)))
        }
        fields.append(("attachments", .array(message.attachments.map { listed in
            var fields: [(String, Report)] = [("nid", Self.hex(listed.nid))]
            do {
                let attachment = try listed.getAttachmentDetails()
                fields.append(("properties", allProperties(attachment.properties)))
                if let error = attachment.propertiesError {
                    fields.append(("propertiesError", Self.describe(error)))
                }
                if let embedded = try attachment.getEmbeddedMessage() {
                    fields.append(("embedded", dump(embedded)))
                }
            } catch {
                fields.append(("error", Self.describe(error)))
            }
            return .object(fields)
        })))
        if let error = message.attachmentsError {
            fields.append(("attachmentsError", Self.describe(error)))
        }
        return .object(fields)
    }

    private mutating func dump() throws -> Report {
        let file = try open()
        // A hierarchy table can list one of the folder's own ancestors, which would make the tree endless. Such a
        // folder is reported by its NID alone.
        var path: Set<NID> = []
        func report(_ folder: PstFile.Folder) -> Report {
            guard path.insert(folder.nid).inserted else {
                return .object([("nid", Self.hex(folder.nid)), ("ancestor", .bool(true))])
            }
            defer { path.remove(folder.nid) }
            var fields: [(String, Report)] = [("nid", Self.hex(folder.nid)), ("properties", allProperties(folder.properties))]
            if let error = folder.propertiesError {
                fields.append(("propertiesError", Self.describe(error)))
            }
            for (key, messages) in [("messages", { try folder.messages() }), ("associated", { try folder.associatedContents() })] as [(String, () throws -> PstFile.Messages)] {
                do {
                    fields.append((key, .array(try messages().map(dump))))
                } catch {
                    fields.append((key + "Error", Self.describe(error)))
                }
            }
            if let error = folder.subfoldersError {
                fields.append(("subfoldersError", Self.describe(error)))
            }
            fields.append(("subfolders", .array(folder.children.map(report))))
            if !folder.searchFolders.isEmpty {
                fields.append(("searchFolders", .array(folder.searchFolders.map(report))))
            }
            return .object(fields)
        }
        var fields: [(String, Report)] = []
        if let store = file.messageStore {
            fields.append(("store", allProperties(store.properties)))
        }
        do {
            fields.append(("root", report(try file.getRootFolder())))
        } catch {
            fields.append(("rootError", Self.describe(error)))
        }
        return .object(fields)
    }

    // MARK: - Forensics

    private func check() throws -> (Report, PstInspect.Status) {
        try checkFileExists()
        let check = try FileCheck(contentsOf: url)
        let report = Report.object([
            ("valid", .bool(check.isValid)),
            ("count", .int(Int64(check.problems.count))),
            ("problems", .array(limited(check.problems).map { problem in
                .object([
                    ("location", .string(problem.location.description)),
                    ("row", problem.row.map { .int(Int64($0)) } ?? .null),
                    ("property", problem.property.map { .string(Self.hex($0)) } ?? .null),
                    ("problem", Self.describe(problem.kind)),
                    ("section", problem.section.map(Report.string) ?? .null),
                ])
            })),
        ])
        return (report, check.isValid ? .success : .problemsFound)
    }

    private static func status(_ status: RecoveredItems.Status) -> Report {
        switch status {
        case .deleted:
            return .string("deleted")
        case let .earlierVersion(of: nid):
            return .string("earlier version of \(hex(nid.rawValue))")
        case .unknown:
            return .string("unknown")
        }
    }

    private static func source(_ recovered: RecoveredPropertyContext) -> [(String, Report)] {
        return [
            ("nid", recovered.nodeEntry.map { hex($0.nid) } ?? .null),
            ("block", hex(recovered.block.bid)),
            ("offset", .uint(recovered.block.offset)),
            ("space", describe(recovered.block.space)),
        ]
    }

    private mutating func carve() throws -> Report {
        let items = try open().recoverDeletedItems()
        func objects(_ objects: [RecoveredItems.Object], _ id: PropertyId) -> Report {
            return .array(limited(objects).map { object in
                .object([("status", Self.status(object.status)), ("name", property(object.properties, id))] + Self.source(object.recovered))
            })
        }
        return .object([
            ("carvedBlocks", .int(Int64(items.carving.blocks.count))),
            ("unreadable", .int(Int64(items.carving.unreadable.count))),
            ("messages", .array(limited(items.messages).map { recovered in
                let message = recovered.message
                return .object([
                    ("status", Self.status(recovered.status)),
                    ("subject", property(message.properties, .tagSubject)),
                    ("from", property(message.properties, .tagSenderName)),
                    ("received", property(message.properties, .tagMessageDeliveryTime)),
                    ("recipients", .int(Int64(message.recipients.count))),
                    ("attachments", .int(Int64(message.attachments.count))),
                ] + Self.source(recovered.recovered))
            })),
            ("folders", objects(items.folders, .tagDisplayName)),
            ("attachments", objects(items.attachments, .tagAttachLongFilename)),
            ("others", .int(Int64(items.others.count))),
        ])
    }

    // MARK: - Structures

    private static func report(_ entry: NodeEntry) -> Report {
        return .object([
            ("nid", hex(entry.nid)),
            ("type", describe(entry.nid.type)),
            ("data", hex(entry.dataBid)),
            ("subnodes", entry.subnodeBid.map(hex) ?? .null),
            ("parent", entry.parentNid.map(hex) ?? .null),
        ])
    }

    private static func report(_ block: BlockEntry) -> [(String, Report)] {
        return [
            ("bid", hex(block.bid)),
            ("offset", .uint(block.offset)),
            ("size", .int(Int64(block.size))),
            ("inflatedSize", .int(Int64(block.inflatedSize))),
            ("references", .uint(UInt64(block.referenceCount))),
            ("internal", .bool(block.isInternal)),
        ]
    }

    private mutating func nodes() throws -> Report {
        let nodes = try open().nodeDatabase.nodes()
        return .object([("count", .int(Int64(nodes.count))), ("nodes", .array(limited(nodes).map(Self.report)))])
    }

    private mutating func blocks() throws -> Report {
        let blocks = try open().nodeDatabase.blocks()
        return .object([("count", .int(Int64(blocks.count))), ("blocks", .array(limited(blocks).map { .object(Self.report($0)) }))])
    }

    private mutating func pages() throws -> Report {
        let nodeDatabase = try open().nodeDatabase
        func report(_ pages: [BTreePage]) -> Report {
            return .array(limited(pages).map { page in
                .object([
                    ("offset", .uint(page.offset)),
                    ("bid", Self.hex(page.bid)),
                    ("level", .uint(UInt64(page.page.cLevel))),
                    ("entries", .uint(UInt64(page.page.cEnt))),
                    ("maxEntries", .uint(UInt64(page.page.cEntMax))),
                    ("entrySize", .uint(UInt64(page.page.cbEnt))),
                    ("crcMatches", .bool(page.crcMatches)),
                    ("unusedEntries", .int(Int64(page.unusedEntries.count))),
                ])
            })
        }
        return .object([("nbt", report(try nodeDatabase.nodeBTreePages())), ("bbt", report(try nodeDatabase.blockBTreePages()))])
    }

    private mutating func maps() throws -> Report {
        let maps = try open().nodeDatabase.allocationMaps()
        func pages(_ pages: [MapPage]) -> Report {
            return .array(limited(pages).map { .object([("offset", .uint($0.offset)), ("valid", .bool($0.isValid))]) })
        }
        var fields: [(String, Report)] = [
            ("valid", .bool(maps.areValid)),
            ("amaps", .array(limited(maps.allocationMaps).map { map in
                .object([
                    ("offset", .uint(map.page.offset)),
                    ("valid", .bool(map.page.isValid)),
                    ("maps", .string("\(map.section.lowerBound)..<\(map.section.upperBound)")),
                    ("unitSize", .int(Int64(map.unitSize))),
                    ("freeUnits", .int(Int64(map.freeUnits))),
                ])
            })),
            ("pmaps", pages(maps.pageMaps)),
            ("fmaps", pages(maps.freeMaps)),
        ]
        if let list = maps.densityList {
            fields.append(("dlist", .object([
                ("offset", .uint(list.offset)),
                ("valid", .bool(list.isValid)),
                ("currentPage", .uint(UInt64(list.ulCurrentPage))),
                ("entries", .int(Int64(list.entries.count))),
            ])))
        }
        return .object(fields)
    }

    private mutating func node() throws -> Report {
        let path = try argument(0, "node")
        let (_, entry, _) = try resolve(path)
        let nodeDatabase = try open().nodeDatabase
        var fields: [(String, Report)] = [("entry", Self.report(entry))]
        do {
            let tree = try nodeDatabase.dataTree(entry.dataBid)
            fields.append(("data", .object([
                ("size", .uint(tree.lcbTotal.map(UInt64.init) ?? UInt64(tree.dataBlocks.reduce(0) { $0 + $1.inflatedSize }))),
                ("internalBlocks", .array(tree.internalBlocks.map { Self.hex($0.bid) })),
                ("dataBlocks", .array(limited(tree.dataBlocks).map { .object([("bid", Self.hex($0.bid)), ("size", .int(Int64($0.inflatedSize)))]) })),
            ])))
        } catch {
            fields.append(("dataError", Self.describe(error)))
        }
        do {
            let subnodes = try nodeDatabase.subnodes(of: entry)?.entries ?? []
            fields.append(("subnodes", .array(limited(subnodes).map(Self.report))))
        } catch {
            fields.append(("subnodesError", Self.describe(error)))
        }
        return .object(fields)
    }

    private mutating func block() throws -> Report {
        let nodeDatabase = try open().nodeDatabase
        let bid = BID(rawValue: try number(argument(0, "BID"), "BID"), type: nodeDatabase.type)
        guard let entry = try nodeDatabase.block(bid) else {
            throw Failure(message: "there's no block \(Self.hex(bid.rawValue)) in the BBT")
        }
        var fields = Self.report(entry)
        do {
            let trailer = try nodeDatabase.trailer(of: entry)
            fields.append(("trailer", .object([
                ("cb", .uint(UInt64(trailer.bb))),
                ("wSig", .string(Self.hex(trailer.wSig))),
                ("dwCRC", .string(Self.hex(trailer.dwCRC))),
                ("bid", Self.hex(trailer.bid)),
            ])))
            try nodeDatabase.checkTrailer(of: entry)
            fields.append(("trailerMatches", .bool(true)))
        } catch {
            fields.append(("trailerError", Self.describe(error)))
        }
        let data = options.stored ? try nodeDatabase.storedData(of: entry) : try nodeDatabase.data(of: entry)
        fields.append((options.stored ? "storedData" : "data", options.json ? .string(Self.hexString(data)) : .block(Self.hexDump(data))))
        return .object(fields)
    }

    private mutating func properties() throws -> Report {
        let (nid, _, subnodes) = try resolve(argument(0, "node"))
        let nodeDatabase = try open().nodeDatabase
        let names = namedProperties()
        let context = try read("property context", of: nid) { try PropertyContext.read(nodeDatabase, nid: nid, in: subnodes) }
        return .object([
            ("nid", Self.hex(nid)),
            ("properties", .array(context.records.map { record in
                let id = record.wPropId
                var fields: [(String, Report)] = [
                    ("id", .string(Self.hex(id))),
                    ("name", name(of: id, names: names).map(Report.string) ?? .null),
                    ("type", Self.describe(record.wPropType)),
                    ("hnid", .string(Self.hex(record.dwValueHnid.rawValue))),
                ]
                do {
                    fields.append(("value", value(try context.properties.getProperty(id: id))))
                } catch {
                    fields.append(("error", Self.describe(error)))
                }
                if let location = try? context.properties.location(id: id) {
                    fields.append(("location", Self.report(location)))
                }
                return .object(fields)
            })),
        ])
    }

    private static func hid(_ hid: HID) -> String {
        return hex(UInt32(hid.wValue2) << 16 | UInt32(hid.wValue1))
    }

    /// Where a value is: how it's stored, the record or cell that holds or names it, and the bytes it's made of.
    private static func report(_ location: ValueLocation) -> Report {
        let storage: String
        switch location.storage {
        case .inRecord: storage = "in the record"
        case .inCell: storage = "in the cell"
        case let .inHeap(hid): storage = "heap allocation \(Self.hid(hid))"
        case let .inSubnode(nid): storage = "subnode \(hex(nid.rawValue))"
        case .empty: storage = "empty"
        }
        var fields: [(String, Report)] = [("storage", .string(storage)), ("size", .int(Int64(location.count)))]
        if let holder = location.holder {
            fields.append(("holder", .string(holder.description)))
        }
        fields.append(("bytes", .array(location.spans.map { .string($0.description) })))
        if !location.zeros.isEmpty {
            fields.append(("zeros", .array(location.zeros.map { .string("\($0.lowerBound)..<\($0.upperBound)") })))
        }
        return .object(fields)
    }

    private mutating func table() throws -> Report {
        let (nid, _, subnodes) = try resolve(argument(0, "node"))
        let nodeDatabase = try open().nodeDatabase
        let names = namedProperties()
        let (table, rows) = try read("table context", of: nid) { () -> (TableContext, TableContext.Rows) in
            let table = try TableContext(nodeDatabase, nid: nid, in: subnodes)
            return (table, try table.rows())
        }
        return .object([
            ("nid", Self.hex(nid)),
            ("columns", .array(table.columns.map { column in
                .object([
                    ("id", .string(Self.hex(column.tag.id))),
                    ("name", name(of: column.tag.id, names: names).map(Report.string) ?? .null),
                    ("type", Self.describe(column.tag.type)),
                    ("ibData", .uint(UInt64(column.ibData))),
                    ("cbData", .uint(UInt64(column.cbData))),
                    ("iBit", .uint(UInt64(column.iBit))),
                ])
            })),
            ("rowCount", .int(Int64(rows.count))),
            ("rows", .array(limited(Array(rows)).map { row in
                var cells: [(String, Report)] = []
                for column in table.columns where row.properties.hasProperty(id: column.tag.id) {
                    let key = name(of: column.tag.id, names: names) ?? Self.hex(column.tag.id)
                    do {
                        cells.append((key, value(try row.properties.getProperty(id: column.tag.id))))
                    } catch {
                        cells.append((key, .string("error: \(error)")))
                    }
                }
                return .object([
                    ("rowId", Self.hex(row.nid)),
                    ("position", .uint(UInt64(row.position))),
                    ("cells", .object(cells)),
                ])
            })),
        ])
    }

    private mutating func heap() throws -> Report {
        let (nid, entry, _) = try resolve(argument(0, "node"))
        let nodeDatabase = try open().nodeDatabase
        let heap = try read("heap", of: nid) { try Heap(nodeDatabase, dataBid: entry.dataBid) }
        return .object([
            ("nid", Self.hex(nid)),
            ("clientSignature", heap.clientSignature.map(Self.describe) ?? .null),
            ("userRoot", heap.userRoot.map { .string(Self.hid($0)) } ?? .null),
            ("blocks", .array(heap.blocks.map { block in
                .object([("index", .int(Int64(block.index))), ("allocations", .int(Int64(max(0, block.rgbidAlloc.count - 1))))])
            })),
            ("allocations", .array(limited(heap.allocations).map { hid in
                var fields: [(String, Report)] = [
                    ("hid", .string(Self.hid(hid))),
                    ("block", .uint(UInt64(hid.hidBlockIndex))),
                    ("index", .uint(UInt64(hid.hidIndex))),
                ]
                do {
                    fields.append(("size", .int(Int64(try heap.data(hid).count))))
                } catch {
                    fields.append(("error", Self.describe(error)))
                }
                return .object(fields)
            })),
        ])
    }
}
