// Benchmarks and checks PstReader against every PST and OST in a folder.
//
//     cd Benchmarks
//     swift build -c release -Xswiftc -enable-testing
//     .build/release/pstbench ../Tests/PstReaderTests/Resources [runs] [mode]
//
// With no mode it times opening every file, reading the folder tree, reading every property, and describing
// everything. `values` and `dump` print every value and every description, to compare two builds byte for byte;
// `fuzz`, `parsers`, `accessors`, `describe`, `calc` and `store` are narrower checks and timings.
//
//     .build/release/pstbench oracle IN.pst OUT.json [password]
//
// writes everything PstReader reads from one file as JSON, to compare with Outlook 97's MSPST32 (Tools/Outlook97).

import Foundation
import MAPI
@testable import PstReader

if CommandLine.arguments.count > 3 && CommandLine.arguments[1] == "oracle" {
    // pstbench oracle IN.pst OUT.json [password]
    try runOracle(input: CommandLine.arguments[2], output: CommandLine.arguments[3], password: CommandLine.arguments.count > 4 ? CommandLine.arguments[4] : nil)
    exit(0)
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let runs = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 5
let urls = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
    .compactMap { $0 as? URL }
    .filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
    .sorted { $0.path < $1.path }
let files = urls.map { try! Data(contentsOf: $0) }

func allFolders(_ f: PstFile.Folder) -> [PstFile.Folder] { [f] + (f.children + f.searchFolders).flatMap(allFolders) }

/// Opens every file and reads every property of every folder, message, recipient and attachment.
func readEverything() -> (messages: Int, properties: Int) {
    var messages = 0, properties = 0
    for data in files {
        guard let pst = try? PstFile(data: data, password: .ignoreProtection, options: ProcessInfo.processInfo.environment["PSTBENCH_SKIP"] != nil ? .skipIntegrityChecks : []), let rootFolder = try? pst.getRootFolder() else { continue }
        for folder in allFolders(rootFolder) {
            properties += (try? folder.properties.getAllProperties().count) ?? 0
            for list in [(try? folder.getMessages()) ?? [], (try? folder.getAssociatedContents()) ?? []] {
                for m in list {
                    guard let d = try? m.getMessageDetails() else { continue }
                    messages += 1
                    properties += (try? d.properties.getAllProperties().count) ?? 0
                    for r in d.recipients { properties += (try? r.properties.getAllProperties().count) ?? 0 }
                    for a in d.attachments {
                        guard let ad = try? a.getAttachmentDetails() else { continue }
                        properties += (try? ad.properties.getAllProperties().count) ?? 0
                    }
                }
            }
        }
    }
    return (messages, properties)
}

/// Every message's MessageDetails, loaded once so the accessor benchmark measures only accessors.
func loadDetails() -> [PstFile.Message] {
    var all: [PstFile.Message] = []
    for data in files {
        guard let pst = try? PstFile(data: data, password: .ignoreProtection, options: ProcessInfo.processInfo.environment["PSTBENCH_SKIP"] != nil ? .skipIntegrityChecks : []), let rootFolder = try? pst.getRootFolder() else { continue }
        for folder in allFolders(rootFolder) {
            for m in (try? folder.getMessages()) ?? [] {
                if let d = try? m.getMessageDetails() { all.append(d) }
            }
        }
    }
    return all
}

/// 20 typed accessors per message, read twice: the first read parses, the second hits the cache.
func readAccessors(_ details: [PstFile.Message]) -> Int {
    var n = 0
    for d in details {
        for _ in 0..<2 {
            n &+= d.subject?.utf8.count ?? 0
            n &+= d.messageClass?.utf8.count ?? 0
            n &+= d.senderName?.utf8.count ?? 0
            n &+= d.senderEmailAddress?.utf8.count ?? 0
            n &+= d.displayTo?.utf8.count ?? 0
            n &+= d.displayCc?.utf8.count ?? 0
            n &+= d.conversationTopic?.utf8.count ?? 0
            n &+= d.internetMessageId?.utf8.count ?? 0
            n &+= d.sentRepresentingName?.utf8.count ?? 0
            n &+= d.normalizedSubject?.utf8.count ?? 0
            n &+= Int(d.messageFlags?.rawValue ?? 0)
            n &+= Int(d.messageSize ?? 0)
            n &+= Int(d.iconIndex ?? 0)
            n &+= Int(d.internetCodepage ?? 0)
            n &+= d.hasAttachments == true ? 1 : 0
            n &+= d.readReceiptRequested == true ? 1 : 0
            n &+= Int(d.messageDeliveryTime?.timeIntervalSince1970 ?? 0)
            n &+= Int(d.clientSubmitTime?.timeIntervalSince1970 ?? 0)
            n &+= Int(d.creationTime?.timeIntervalSince1970 ?? 0)
            n &+= d.searchKey?.count ?? 0
        }
    }
    return n
}

func describeEverything() -> Int {
    var chars = 0
    for data in files {
        guard let pst = try? PstFile(data: data, password: .ignoreProtection, options: ProcessInfo.processInfo.environment["PSTBENCH_SKIP"] != nil ? .skipIntegrityChecks : []), let rootFolder = try? pst.getRootFolder() else { continue }
        chars += rootFolder.description.utf8.count
    }
    return chars
}

func time<T>(_ name: String, _ body: () -> T) {
    var best = Double.infinity
    var result: T? = nil
    for _ in 0..<runs {
        let start = DispatchTime.now().uptimeNanoseconds
        result = body()
        best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }
    print(String(format: "%-18@ best %8.1f ms  %@", name as NSString, best, "\(result!)" as NSString))
}

print("\(files.count) files, \(files.reduce(0) { $0 + $1.count } / 1_000_000) MB")
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "describe" {
    time("describe all") { describeEverything() }
    exit(0)
}
if CommandLine.arguments.count < 4 {
    time("open only") { files.reduce(0) { n, data in n + ((try? PstFile(data: data, password: .ignoreProtection)) != nil ? 1 : 0) } }
    time("folder tree") { files.reduce(0) { n, data in n + ((try? PstFile(data: data, password: .ignoreProtection).getRootFolder()).map { allFolders($0).count } ?? 0) } }
    time("read everything") { readEverything() }
}
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "calc" {
    calcCheck(files: files)
    exit(0)
}
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "store" {
    storeCheck(urls: urls, files: files)
    exit(0)
}
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "values" {
    // A fingerprint of every value of every object, in full: binary values byte for byte.
    func fingerprint(_ value: Any) -> String {
        if let data = value as? Data {
            var h: UInt64 = 0xcbf29ce484222325
            for b in data { h = (h ^ UInt64(b)) &* 0x100000001b3 }
            return "data(\(data.count)) \(String(h, radix: 16))"
        }
        if let list = value as? [Data] { return "[" + list.map(fingerprint).joined(separator: ",") + "]" }
        return "\(value)"
    }
    func line(_ name: String, _ storage: PropertiesReader?) -> String {
        guard let storage = storage else { return name + " -\n" }
        var unreadable: [UInt16: Error] = [:]
        let all = storage.getAllProperties(unreadable: &unreadable)
        var out = name + "\n"
        for (id, value) in all.sorted(by: { $0.key < $1.key }) { out += "  \(String(id, radix: 16)) \(fingerprint(value))\n" }
        for (id, error) in unreadable.sorted(by: { $0.key < $1.key }) { out += "  \(String(id, radix: 16)) ERROR \(error)\n" }
        return out
    }
    var out = ""
    for (url, data) in zip(urls, files) {
        out += "FILE \(url.lastPathComponent)\n"
        guard let pst = try? PstFile(data: data, password: .ignoreProtection), let rootFolder = try? pst.getRootFolder() else { out += "unopened\n"; continue }
        for folder in allFolders(rootFolder) {
            out += line("folder \(folder.nid.rawValue)", folder.properties)
            for list in [(try? folder.getMessages()) ?? [], (try? folder.getAssociatedContents()) ?? []] {
                for m in list {
                    out += line("row \(m.nid.rawValue)", m.properties)
                    guard let d = try? m.getMessageDetails() else { out += "message unread\n"; continue }
                    out += line("message \(d.nid.rawValue)", d.properties)
                    for r in d.recipients { out += line("recipient", r.properties) }
                    for a in d.attachments {
                        out += line("attachment row", a.properties)
                        guard let ad = try? a.getAttachmentDetails() else { out += "attachment unread\n"; continue }
                        out += line("attachment", ad.properties)
                        if let e = try? ad.getEmbeddedMessage() { out += line("embedded", e.properties) }
                    }
                }
            }
        }
    }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
    exit(0)
}
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "dump" {
    // Writes every file's description, for comparing output between builds.
    var out = ""
    for data in files {
        guard let pst = try? PstFile(data: data, password: .ignoreProtection, options: ProcessInfo.processInfo.environment["PSTBENCH_SKIP"] != nil ? .skipIntegrityChecks : []), let rootFolder = try? pst.getRootFolder() else { continue }
        out += rootFolder.description + "\n"
    }
    FileHandle.standardOutput.write(out.data(using: .utf8)!)
    exit(0)
}
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "fuzz" {
    var objects: [MessageStorage] = []
    for data in files {
        guard let pst = try? PstFile(data: data, password: .ignoreProtection, options: ProcessInfo.processInfo.environment["PSTBENCH_SKIP"] != nil ? .skipIntegrityChecks : []), let rootFolder = try? pst.getRootFolder() else { continue }
        for folder in allFolders(rootFolder) {
            objects.append(folder)
            for list in [(try? folder.getMessages()) ?? [], (try? folder.getAssociatedContents()) ?? []] {
                for m in list {
                    guard let d = try? m.getMessageDetails() else { continue }
                    objects.append(d)
                    objects += d.recipients as [MessageStorage]
                    for a in d.attachments { if let ad = try? a.getAttachmentDetails() { objects.append(ad) } }
                }
            }
        }
    }
    print("\(objects.count) objects")
    runFuzz(objects: objects, perTarget: runs)
    exit(0)
}
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "parsers" {
    var present: [String: Int] = [:], failed: [String: Int] = [:]
    var objects = 0
    for data in files {
        guard let pst = try? PstFile(data: data, password: .ignoreProtection, options: ProcessInfo.processInfo.environment["PSTBENCH_SKIP"] != nil ? .skipIntegrityChecks : []), let rootFolder = try? pst.getRootFolder() else { continue }
        for folder in allFolders(rootFolder) {
            objects += 1
            checkParsers(folder, &present, &failed)
            for list in [(try? folder.getMessages()) ?? [], (try? folder.getAssociatedContents()) ?? []] {
                for m in list {
                    guard let d = try? m.getMessageDetails() else { continue }
                    objects += 1
                    checkParsers(d, &present, &failed)
                    for r in d.recipients { objects += 1; checkParsers(r, &present, &failed) }
                    for a in d.attachments {
                        guard let ad = try? a.getAttachmentDetails() else { continue }
                        objects += 1
                        checkParsers(ad, &present, &failed)
                    }
                }
            }
        }
    }
    print("\(objects) objects, \(present.count) parsing accessors had data")
    for (name, count) in present.sorted(by: { $0.key < $1.key }) {
        let bad = failed[name] ?? 0
        print(String(format: "%@ %-45@ %6d present %6d failed", bad > 0 ? "FAIL" : "ok  ", name as NSString, count, bad))
        for sample in samples[name] ?? [] { print("     ", sample) }
    }
    exit(0)
}
if CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "accessors" {
    let details = loadDetails()
    print("\(details.count) messages")
    time("accessors") { readAccessors(loadDetails()) }
    time("details only") { loadDetails().count }
} else {
    time("describe all") { describeEverything() }
}
