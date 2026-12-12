import Foundation
@testable import PstReader

/// Prints each file's message store properties, and compares stored values of calculated properties
/// with what [MS-PST] 2.5 computes from the node.
func storeCheck(urls: [URL], files: [Data]) {
    var tally: [String: Int] = [:]
    func count(_ key: String) { tally[key, default: 0] += 1 }
    func hex(_ d: Data) -> String { d.map { String(format: "%02X", $0) }.joined() }
    for (url, data) in zip(urls, files) {
        guard let pst = try? PstFile(data: data) else { print(url.lastPathComponent, "can't open"); continue }
        print("==", url.lastPathComponent)
        guard let store = pst.messageStore else { print("  no store"); continue }
        let all = (try? store.properties.getAllProperties()) ?? [:]
        for id in all.keys.sorted() {
            let v = all[id]!
            let s = (v as? Data).map(hex) ?? String(describing: v ?? "nil")
            print(String(format: "  0x%04X", id), s.prefix(120))
        }
        let uid = (all[0x0FF9] as? Data)
        guard let rootFolder = try? pst.getRootFolder() else { continue }
        func entryId(_ nid: UInt32) -> Data? {
            guard let uid = uid else { return nil }
            var d = Data([0, 0, 0, 0]) + uid
            withUnsafeBytes(of: nid.littleEndian) { d.append(contentsOf: $0) }
            return d
        }
        func check(_ kind: String, _ props: PropertiesReader, nid: UInt32, objectType: UInt32) {
            if let stored = try? props.getProperty(id: 0x0FFF) as? Data {
                count("\(kind) EntryId stored"); if stored == entryId(nid) { count("\(kind) EntryId matches") } else if tally["\(kind) EntryId mismatch shown", default: 0] < 3 { count("\(kind) EntryId mismatch shown"); print("  \(kind) EntryId", hex(stored), "computed", entryId(nid).map(hex) ?? "-") }
            }
            if let stored = try? props.getProperty(id: 0x0FF9) as? Data {
                count("\(kind) RecordKey stored"); var n = Data(); withUnsafeBytes(of: nid.littleEndian) { n.append(contentsOf: $0) }
                if stored == n { count("\(kind) RecordKey == nid") } else if stored == entryId(nid) { count("\(kind) RecordKey == EntryId") } else if tally["\(kind) RecordKey other shown", default: 0] < 3 { count("\(kind) RecordKey other shown"); print("  \(kind) RecordKey", hex(stored), "nid", String(format: "%08X", nid)) }
            }
            if let stored = try? props.getProperty(id: 0x0FFE) as? UInt32 {
                count("\(kind) ObjectType stored"); if stored == objectType { count("\(kind) ObjectType matches") } else { count("\(kind) ObjectType = \(stored)") }
            }
        }
        for folder in allFolders(rootFolder) {
            check("folder", folder.properties, nid: folder.nid.rawValue, objectType: 3)
            for list in [(try? folder.getMessages()) ?? [], (try? folder.getAssociatedContents()) ?? []] {
                for m in list {
                    guard let d = try? m.getMessageDetails() else { continue }
                    check(m.isEmbedded ? "embedded" : "message", d.properties, nid: d.nid.rawValue, objectType: 5)
                    for a in d.attachments {
                        guard let ad = try? a.getAttachmentDetails() else { continue }
                        check("attachment", ad.properties, nid: ad.nid.rawValue, objectType: 7)
                        if let n = try? ad.properties.getProperty(id: 0x0E21) as? UInt32 {
                            count("attachment AttachNumber stored"); if n == ad.nid.rawValue { count("attachment AttachNumber == nid") } else if tally["an shown", default: 0] < 3 { count("an shown"); print("  AttachNumber", n, "nid", ad.nid.rawValue) }
                        }
                    }
                }
            }
        }
    }
    for (k, v) in tally.sorted(by: { $0.key < $1.key }) { print(k, v) }
}
