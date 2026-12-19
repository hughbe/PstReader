//
//  Oracle.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import Foundation
import WindowsDataTypes
@testable import PstReader

// `pstbench oracle IN.pst OUT.json` writes every object PstReader reads from a file, and every value, as JSON in
// the shape Tools' MSPST32 dump writes, so the two can be compared: objects keyed by node ID in hex, values by
// property ID, dates as FILETIME ticks, binary values in hex, and values that can't be read as {"error": …}. It
// opens the file as PstReader does by default, so a file with a password, opened without it, is refused, as
// MSPST32 refuses it.

/// A Double for JSON, which has no NaN or infinity: those are written "nan", "inf" and "-inf".
private func number(_ value: Double) -> Any {
    if value.isNaN {
        return "nan"
    }
    if value.isInfinite {
        return value < 0 ? "-inf" : "inf"
    }
    return value
}

private func encode(_ value: Any?) -> Any {
    guard let value = value else { return NSNull() }
    switch value {
    case let v as Int16: return Int(v)
    case let v as Int32: return Int(v)
    case let v as Int64: return v
    case let v as UInt32: return ["error": Int(v)]
    case let v as Bool: return v
    case let v as Float: return number(Double(v))
    case let v as Double: return number(v)
    case let v as String: return v
    case let v as Data: return v.map { String(format: "%02x", $0) }.joined()
    case let v as Date:
        // A damaged time can be past Int64's range, or not a number: those are given as Doubles.
        let ticks: Double = ((v.timeIntervalSince1970 + 11_644_473_600) * 10_000_000).rounded()
        if ticks.isFinite && abs(ticks) < 9.2e18 {
            return ["date": Int64(ticks)]
        }
        return ["date": number(ticks)]
    case let v as GUID:
        var d = Data()
        withUnsafeBytes(of: v.data1.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: v.data2.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: v.data3.littleEndian) { d.append(contentsOf: $0) }
        d.append(contentsOf: v.data4)
        return d.map { String(format: "%02x", $0) }.joined()
    case let v as [Any]: return v.map { encode($0) }
    default: return ["swift": "\(type(of: value))", "value": "\(value)"]
    }
}

private func props(_ reader: PropertiesReader) -> [String: Any] {
    var out: [String: Any] = [:]
    var unreadable: [UInt16: Error] = [:]
    for (id, value) in reader.getAllProperties(unreadable: &unreadable) {
        out[String(format: "%04X", id)] = encode(value)
    }
    for (id, error) in unreadable {
        out[String(format: "%04X", id)] = ["error": "\(error)"]
    }
    return out
}

func runOracle(input: String, output: String, password: String?) throws {
    let pst: PstFile
    do {
        // PSTBENCH_RECOVER reads with `.recover`, to compare recovery with the default.
        let options: PstFile.ReadingOptions = ProcessInfo.processInfo.environment["PSTBENCH_RECOVER"] != nil ? .recover : []
        pst = try PstFile(contentsOf: URL(fileURLWithPath: input), password: .password(password), options: options)
    } catch {
        let data = try JSONSerialization.data(withJSONObject: ["openError": "\(error)"], options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: output))
        return
    }

    var objects: [String: Any] = [:]
    var errors: [String] = []
    var seen = Set<UInt32>()

    func message(_ m: PstFile.Message) {
        do {
            let d = try m.getMessageDetails()
            let key = String(format: "%X", d.nid.rawValue)
            var record: [String: Any] = ["kind": "message", "props": props(d.properties)]
            record["recipients"] = d.recipients.map { props($0.properties) }
            record["attachments"] = d.attachments.map { a -> [String: Any] in
                do {
                    return ["props": props(try a.getAttachmentDetails().properties)]
                } catch {
                    return ["error": "\(error)"]
                }
            }
            objects[key] = record
            if let e = d.recipientsError { errors.append("recipients \(key): \(e)") }
            if let e = d.attachmentsError { errors.append("attachments \(key): \(e)") }
        } catch {
            errors.append("message \(String(format: "%X", m.nid.rawValue)): \(error)")
        }
    }

    func folder(_ f: PstFile.Folder, depth: Int) {
        // A folder listed twice, as a damaged hierarchy can, is read once, as MSPST32's recursion would loop.
        guard depth < 64, seen.insert(f.nid.rawValue).inserted else { return }
        let key = String(format: "%X", f.nid.rawValue)
        // A folder that couldn't be found at all is like one MSPST32 can't open: it isn't an object.
        if !(f.propertiesError != nil && f.subfoldersError != nil) {
            var record: [String: Any] = ["kind": "folder", "props": props(f.properties)]
            // The stored properties couldn't be read, as when MSPST32's GetProps fails.
            if let e = f.propertiesError { record["propertiesError"] = "\(e)" }
            objects[key] = record
            if let e = f.subfoldersError { errors.append("hierarchy \(key): \(e)") }
        }
        do { for m in try f.getMessages() { message(m) } } catch { errors.append("contents \(key): \(error)") }
        do { for m in try f.getAssociatedContents() { message(m) } } catch { errors.append("assoc \(key): \(error)") }
        for c in f.children + f.searchFolders { folder(c, depth: depth + 1) }
    }

    var result: [String: Any] = [:]
    if let store = pst.messageStore { result["store"] = props(store.properties) }
    do {
        folder(try pst.getRootFolder(), depth: 0)
    } catch {
        result["rootError"] = "\(error)"
    }
    result["objects"] = objects
    result["errors"] = errors
    let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: output))
}
