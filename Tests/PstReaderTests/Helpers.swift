//
//  Helpers.swift
//  
//
//  Created by Hugh Bellamy on 19/10/2020.
//

import Foundation
@testable import PstReader

public func getURL(name: String) throws -> URL {
    var name = name
    let fileExtension: String
    if name.hasSuffix(".pst") {
        name = String(name.prefix(name.count - 4))
        fileExtension = "pst"
    } else if name.hasSuffix(".ost") {
        name = String(name.prefix(name.count - 4))
        fileExtension = "ost"
    } else {
        fileExtension = "pst"
    }

    let otherExtension = fileExtension == "pst" ? "ost" : "pst"

    if let url = Bundle.module.url(forResource: name, withExtension: fileExtension) {
        return url
    }

    if let url = Bundle.module.url(forResource: name, withExtension: otherExtension) {
        return url
    }

    throw CocoaError(.fileNoSuchFile, userInfo: [
        NSLocalizedDescriptionKey: "Test resource '\(name)' not found with .pst or .ost extension"
    ])
}

public func getData(name: String) throws -> Data {
    var name = name
    let fileExtension: String
    if name.hasSuffix(".pst") {
        name = String(name.prefix(name.count - 4))
        fileExtension = "pst"
    } else if name.hasSuffix(".ost") {
        name = String(name.prefix(name.count - 4))
        fileExtension = "ost"
    } else {
        fileExtension = "pst"
    }

    let otherExtension = fileExtension == "pst" ? "ost" : "pst"

    if let url = Bundle.module.url(forResource: name, withExtension: fileExtension) {
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    if let url = Bundle.module.url(forResource: name, withExtension: otherExtension) {
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    throw CocoaError(.fileNoSuchFile, userInfo: [
        NSLocalizedDescriptionKey: "Test resource '\(name)' not found with .pst or .ost extension"
    ])
}

/// Updates a Unicode header's dwCRCPartial and dwCRCFull ([MS-PST] 2.2.2.6) after a test changes it.
func fixingUnicodeHeaderCRCs(_ data: [UInt8]) -> [UInt8] {
    var data = data
    withUnsafeBytes(of: CRC32.compute(data[8..<479]).littleEndian) { data.replaceSubrange(4..<8, with: $0) }
    withUnsafeBytes(of: CRC32.compute(data[8..<524]).littleEndian) { data.replaceSubrange(524..<528, with: $0) }
    return data
}
