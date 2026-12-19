//
//  FileLayoutTests.swift
//
//
//  Created by Hugh Bellamy on 19/12/2026.
//

import Foundation
import MAPI
import XCTest
@testable import PstReader

final class FileLayoutTests: XCTestCase {
    /// ANSI, Unicode and the 4 KiB layout, with attachments, embedded messages and large values.
    static let samples = ProvenanceTests.samples

    /// The regions cover the file from start to end, each byte once, and every block the BBT lists is in one.
    func testRegionsCoverTheFile() throws {
        for name in Self.samples {
            let pst = try PstFile(data: try getData(name: name), password: .ignoreProtection)
            let layout = try pst.layout()
            XCTAssertEqual(layout.fileSize, UInt64(pst.nodeDatabase.dataStream.count), name)
            var end: UInt64 = 0
            for region in layout.regions {
                XCTAssertEqual(region.range.lowerBound, end, "\(name): \(region.kind) at \(region.range)")
                XCTAssertFalse(region.range.isEmpty, "\(name): \(region.kind)")
                end = region.range.upperBound
            }
            XCTAssertEqual(end, layout.fileSize, name)

            let blocks = try pst.nodeDatabase.blocks()
            let blockRegions = layout.regions.compactMap(\.block)
            XCTAssertEqual(Set(blocks.map(\.bid)), Set(blockRegions.map(\.bid)), name)
            XCTAssertEqual(blocks.count, blockRegions.count, name)
            XCTAssertEqual([], layout.unreadableNodes, name)

            // Every node's data block is used by that node.
            for node in try pst.nodeDatabase.nodes() where node.dataBid.rawValue != 0 {
                let tree = try pst.nodeDatabase.dataTree(node.dataBid)
                let region = try XCTUnwrap(layout.regions.first { $0.block?.bid == tree.root.bid }, "\(name): \(node)")
                XCTAssertTrue(region.uses.contains { $0.node == node.nid && $0.subnodes.isEmpty && !$0.inSubnodeBTree }, "\(name): \(node)")
                XCTAssertNotEqual(region.kind, .unreferencedBlock, "\(name): \(node)")
            }

            // Lookup by offset finds the region holding each block's first byte.
            for region in layout.regions.prefix(200) {
                let found = layout.regions(overlapping: region.range.lowerBound ..< region.range.lowerBound + 1)
                XCTAssertEqual(found.map(\.range), [region.range], name)
            }
        }
    }

    /// A large attachment's data is in a subnode, and its blocks are used by that subnode of the message.
    func testSubnodeBlocksBelongToTheirSubnode() throws {
        let pst = try PstFile(data: try getData(name: "outlook97_huge_attachment"))
        let layout = try pst.layout()
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + folder.children.flatMap(folders)
        }
        let message = try XCTUnwrap(folders(try pst.getRootFolder()).flatMap { (try? $0.getMessages()) ?? [] }
            .first { (try? $0.getMessageDetails().attachments.isEmpty) == false }).getMessageDetails()
        let attachment = try XCTUnwrap(message.attachments.first).getAttachmentDetails()
        let location = try XCTUnwrap(attachment.properties.location(id: 0x3701))
        guard case let .inSubnode(nid) = location.storage else { return XCTFail("\(location)") }
        XCTAssertGreaterThan(location.spans.count, 1)
        for span in location.spans {
            let region = try XCTUnwrap(layout.regions.first { $0.block?.bid == span.bid })
            XCTAssertEqual(region.kind, .dataBlock)
            let use = try XCTUnwrap(region.uses.first)
            XCTAssertEqual(use.node, message.nid)
            XCTAssertEqual(use.owner, nid)
            XCTAssertEqual(use.subnodes.first, attachment.nid)
        }
        // The data tree's XBLOCK is an internal block of the same subnode.
        XCTAssertTrue(layout.regions.contains { $0.kind == .internalBlock && $0.uses.contains { $0.owner == nid } })
        // The file has BTree pages, allocation maps and a header.
        let kinds = Set(layout.regions.map(\.kind))
        XCTAssertTrue(kinds.contains(.header))
        XCTAssertTrue(kinds.contains(.nodeBTree))
        XCTAssertTrue(kinds.contains(.blockBTree))
        XCTAssertTrue(kinds.contains(.allocationMap(.allocationMap)))
    }
}
