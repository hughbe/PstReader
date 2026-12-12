import Foundation
@testable import PstReader

/// Checks calculated properties against values the files store elsewhere.
func calcCheck(files: [Data]) {
    var tally: [String: Int] = [:]
    func count(_ key: String) { tally[key, default: 0] += 1 }
    for data in files {
        guard let pst = try? PstFile(data: data), let root = try? pst.getRootFolder(), let store = pst.messageStore else { continue }
        let storeProps = (try? store.properties.getAllProperties()) ?? [:]
        var folderEntryIds: [Data: String] = [:]
        for folder in allFolders(root) {
            if let e = try? folder.properties.getProperty(id: 0x0FFF) as? Data { folderEntryIds[e] = folder.displayName ?? "?" }
            let p = folder.properties
            if let hidden = try? p.getProperty(id: 0x6635) as? UInt32, let shown = try? p.getProperty(id: 0x3602) as? UInt32 {
                let actual = ((try? folder.getMessages()) ?? []).count
                count("hidden-count folders"); if hidden > 0 { count("hidden > 0"); if Int(shown) == actual { count("hidden > 0 and count less hidden == found") } }
                if Int(shown) == actual { count("count less hidden == messages found") }
                else if Int(shown + hidden) == actual { count("stored count (with hidden) == messages found") }
                else { count("neither matches"); if tally["nm shown", default: 0] < 5 { count("nm shown"); print("  count", shown, "hidden", hidden, "found", actual, folder.displayName ?? "") } }
            }
        }
        for id in [0x35E0, 0x35E2, 0x35E3, 0x35E4, 0x35E5, 0x35E6, 0x35E7] as [UInt16] {
            guard let e = storeProps[id] as? Data else { continue }
            count("store special-folder entry IDs")
            if let name = folderEntryIds[e] { count("…equal a computed folder entry ID"); _ = name } else { count("…match no folder"); if tally["mn shown", default: 0] < 6 { count("mn shown"); print(String(format: "  0x%04X", id), e.suffix(4).map { String(format: "%02X", $0) }.joined()) } }
        }
    }
    for (k, v) in tally.sorted(by: { $0.key < $1.key }) where !k.hasSuffix("shown") { print(k, v) }
}
