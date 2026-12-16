import Foundation
import XCTest
@testable import PstFuzzSupport

final class PstMutatorTests: XCTestCase {
    /// PstReader's sample files.
    static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Tests/PstReaderTests/Resources")

    static func samples(in folder: String) throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(at: resources.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        return urls.filter { $0.pathExtension == "pst" }.sorted { $0.path < $1.path }
    }

    func testPermutationTablesAreInverses() {
        for byte in 0 ... 255 {
            XCTAssertEqual(UInt8(byte), PermutationTables.decode[Int(PermutationTables.encode[byte])])
        }
    }

    func testCyclicIsItsOwnInverse() {
        var data = (0 ..< 1000).map { UInt8(truncatingIfNeeded: $0 * 7) }
        let original = data
        data.withUnsafeMutableBufferPointer { PermutationTables.cyclic($0, key: 0x12345678) }
        XCTAssertNotEqual(original, data)
        data.withUnsafeMutableBufferPointer { PermutationTables.cyclic($0, key: 0x12345678) }
        XCTAssertEqual(original, data)
    }

    /// Outlook writes every CRC correctly, so finding every page and block and correcting their CRCs changes nothing.
    func testCorrectingTheCRCsOfOutlooksFilesChangesNothing() throws {
        var formats: [PstLayout.Format: Int] = [:]
        for folder in ["outlook97", "outlook98", "outlook2000", "hughbe"] {
            for url in try Self.samples(in: folder) {
                var bytes = [UInt8](try Data(contentsOf: url))
                let original = bytes
                try bytes.withUnsafeMutableBufferPointer { bytes in
                    let layout = try XCTUnwrap(PstLayout(UnsafeBufferPointer(bytes)), url.lastPathComponent)
                    XCTAssertFalse(layout.blocks.isEmpty, url.lastPathComponent)
                    XCTAssertGreaterThanOrEqual(layout.pages.count, 2, url.lastPathComponent)
                    formats[layout.format, default: 0] += 1
                    layout.fixAll(bytes)
                }
                XCTAssertTrue(original == bytes, url.lastPathComponent)
            }
        }
        XCTAssertNotNil(formats[.ansi])
        XCTAssertNotNil(formats[.unicode])
    }

    /// With a libFuzzer mutation that changes nothing, decoding and encoding the bytes it's given and correcting
    /// their CRCs changes nothing either, except when a block is copied over another.
    func testUnchangedBytesAreWrittenBackAsTheyWere() throws {
        for url in try Self.samples(in: "outlook97") + Self.samples(in: "hughbe") {
            let original = [UInt8](try Data(contentsOf: url))
            let mutator = PstMutator { _, size, _ in size }
            let layout = original.withUnsafeBufferPointer { PstLayout($0) }
            var copies = 0
            for seed in UInt32(0) ..< 50 {
                var random = SplitMix64(seed: UInt64(seed))
                if case .copy = PstMutator.strategy(for: layout, random: &random) {
                    copies += 1
                    continue
                }
                var bytes = original
                let size = bytes.withUnsafeMutableBufferPointer {
                    mutator.mutate($0.baseAddress!, size: $0.count, maxSize: $0.count, seed: seed)
                }
                XCTAssertEqual(original.count, size)
                XCTAssertTrue(original == bytes, "\(url.lastPathComponent), seed \(seed)")
            }
            XCTAssertLessThan(copies, 10)
        }
    }

    /// A change inside a block leaves the block's CRC correct: the trailer is changed only where the CRC is.
    func testAChangedBlockGetsItsCRCCorrected() throws {
        let url = try XCTUnwrap(Self.samples(in: "outlook97").first)
        let original = [UInt8](try Data(contentsOf: url))
        let layout = try XCTUnwrap(original.withUnsafeBufferPointer { PstLayout($0) })
        // Inverting every byte libFuzzer is given changes whatever range is chosen.
        let mutator = PstMutator { data, size, _ in
            for index in 0 ..< size {
                data[index] = ~data[index]
            }
            return size
        }
        var changed = 0
        for seed in UInt32(0) ..< 200 {
            var bytes = original
            _ = bytes.withUnsafeMutableBufferPointer { mutator.mutate($0.baseAddress!, size: $0.count, maxSize: $0.count, seed: seed) }
            // The CRCs of the original layout's blocks and pages are all correct afterwards, unless the change was
            // made anywhere and left uncorrected, or changed the BTrees.
            var corrected = bytes
            corrected.withUnsafeMutableBufferPointer { layout.fixAll($0) }
            if corrected == bytes && bytes != original {
                changed += 1
            }
        }
        XCTAssertGreaterThan(changed, 100)
    }

    func testHeapAllocationsAreFound() throws {
        // An HNHDR with ibHnpm 12 and bSig 0xEC, then 4 bytes of an allocation, and a page map with one allocation
        // from 8 to 12.
        let block: [UInt8] = [12, 0, 0xEC, 0xBC, 0x20, 0, 0, 0, 1, 2, 3, 4, 1, 0, 0, 0, 8, 0, 12, 0]
        var random = SplitMix64(seed: 1)
        var ranges = Set<Range<Int>>()
        for _ in 0 ..< 100 {
            if let range = block.withUnsafeBufferPointer({ PstMutator.heapRange(in: $0, random: &random) }) {
                ranges.insert(range)
            }
        }
        XCTAssertEqual([8 ..< 12, 12 ..< 20], ranges)
    }
}
