//
//  BestBodyTests.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import Foundation
import MAPI
import PstReader
import XCTest

/// SwiftMAPI's bestBody ([MS-OXBBODY]) on every message in the sample files.
final class BestBodyTests: XCTestCase {
    private static func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
        return [folder] + folder.children.flatMap(allFolders)
    }

    private func fixtureURLs() throws -> [URL] {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }
            .filter { ["pst", "ost"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.path < $1.path }
    }

    func testEveryMessage() throws {
        var formats: [String: Int] = [:]
        for url in try fixtureURLs() {
            let file = url.lastPathComponent
            guard let pst = try? PstFile(data: Data(contentsOf: url, options: .mappedIfSafe), password: .ignoreProtection),
                  let root = try? pst.getRootFolder() else {
                continue
            }

            for folder in Self.allFolders(root) {
                for listed in try folder.getMessages() {
                    let message = try listed.getMessageDetails()
                    let hasHtml = message.bodyHtml != nil || (message.getProperty(id: PropertyId.tagBodyHtml.rawValue) as String?) != nil
                    let stored = message.body != nil || message.rtfCompressed != nil || hasHtml
                    let body = message.bestBody

                    // A message has a best body exactly when it stores one.
                    XCTAssertEqual(stored, body != nil, "\(file) \(message.nid)")
                    switch body {
                    case .html(let html)?:
                        XCTAssertEqual(message.htmlBody, html, "\(file) \(message.nid)")
                        formats["html", default: 0] += 1
                    case .text(let text)?:
                        // PidTagBody, or the plain text the RTF body was made from when the RTF is the best body. That
                        // can leave out PidTagBody's final line break.
                        if message.bestBodyFormat == .rtf {
                            XCTAssertEqual(message.rtfEncapsulation, .text, "\(file) \(message.nid)")
                        } else {
                            XCTAssertEqual(message.textBody, text, "\(file) \(message.nid)")
                        }
                        formats["text", default: 0] += 1
                    case .rtf(let rtf)?:
                        // Only RTF that wasn't made from HTML or text is RTF.
                        XCTAssertNil(message.rtfEncapsulation, "\(file) \(message.nid)")
                        XCTAssertEqual(message.rtfBody, rtf, "\(file) \(message.nid)")
                        formats["rtf", default: 0] += 1
                    case nil:
                        formats["none", default: 0] += 1
                    }

                    // Outlook stores HTML messages as plain text and HTML, without RTF: they are HTML.
                    if message.body != nil && hasHtml && message.rtfCompressed == nil && message.nativeBody == nil {
                        XCTAssertEqual(.html, message.bestBodyFormat, "\(file) \(message.nid)")
                    }
                    // HTML wrapped in RTF is found, where the stored HTML property alone is nil.
                    if message.rtfEncapsulation == .html && !hasHtml {
                        XCTAssertNotNil(message.htmlBody, "\(file) \(message.nid)")
                    }
                }
            }
        }

        // 1,722 HTML includes the 1,334 messages with plain text and HTML but no RTF, and the 377 whose HTML is only in their
        // RTF. 553 are RTF written as RTF: plain text and RTF, with PidTagRtfInSync TRUE (MS-OXBBODY row 8), or RTF alone.
        // A message that doesn't store PidTagRtfInSync has it TRUE if it has an RTF body, as in Outlook 2003.
        XCTAssertEqual(["html": 1722, "text": 7813, "rtf": 553, "none": 468], formats)
    }

    /// An HTML message Outlook stored only as RTF, with plain text: PidTagHtml is missing, and the HTML is in the RTF.
    func testHtmlInRtf() throws {
        var found: PstFile.Message?
        for url in try fixtureURLs() where found == nil {
            guard let pst = try? PstFile(data: Data(contentsOf: url, options: .mappedIfSafe), password: .ignoreProtection),
                  let root = try? pst.getRootFolder() else {
                continue
            }
            for folder in Self.allFolders(root) where found == nil {
                found = try folder.getMessages().map { try $0.getMessageDetails() }.first {
                    $0.bodyHtml == nil && $0.rtfEncapsulation == .html && $0.rtfInSync == true
                }
            }
        }

        let message = try XCTUnwrap(found)
        XCTAssertEqual(.rtf, message.bestBodyFormat)
        guard case .html(let html)? = message.bestBody else {
            return XCTFail("\(String(describing: message.bestBody))")
        }
        XCTAssertTrue(html.lowercased().contains("<html") || html.lowercased().contains("<div") || html.lowercased().contains("<p"), String(html.prefix(80)))
    }
}
