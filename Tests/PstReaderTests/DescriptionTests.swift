//
//  DescriptionTests.swift
//
//
//  Describing damaged data must show what's wrong rather than trap.
//

import DataStream
import Foundation
import MAPI
import XCTest
@testable import PstReader

final class DescriptionTests: XCTestCase {
    private struct UnreadableProperty: Error {}

    /// SplitMix64, so the corrupted files are the same on every run.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    func testUnreadablePartsAreDescribedNotTrapped() throws {
        let pst = try PstFile(data: try getData(name: "Outlook98Backup.pst"))
        let properties = PropertiesReader(propertyFactories: [
            PropertyId.tagDisplayName.rawValue: { "Readable" },
            PropertyId.tagContentCount.rawValue: { throw UnreadableProperty() },
        ])

        // No such node: its associated contents table can't be read either.
        let folder = PstFile.Folder(nid: NID(rawValue: 0x7FFFFFE2), properties: properties, file: pst)
        let description = folder.description
        XCTAssertTrue(description.contains("Readable"), description)
        XCTAssertTrue(description.contains("<unreadable: UnreadableProperty()>"), description)
        XCTAssertTrue(description.contains("<unreadable associated contents: "), description)
    }

    /// Overwrites a few random bytes of each file many times and describes everything that still
    /// opens. Seeds 0..<300 of multiple_to_cc.pst included ones that trapped seeking past the end
    /// of a stream, and seed 1671 one that divided by a zero TCINFO row size.
    func testDescribingCorruptFilesDoesNotTrap() throws {
        for (name, seeds) in [("multiple_to_cc.pst", Array(0..<300) + [1671]), ("Outlook98Backup.pst", Array(0..<300))] {
            let original = try getData(name: name)
            var described = 0
            for seed in seeds {
                var generator = SeededGenerator(state: UInt64(seed))
                var data = original
                for _ in 0..<Int.random(in: 1...16, using: &generator) {
                    data[Int.random(in: 0x200..<data.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
                }

                guard let pst = try? PstFile(data: data, password: .ignoreProtection), let root = try? pst.getRootFolder() else {
                    continue
                }

                XCTAssertFalse(root.description.isEmpty)
                described += 1
            }

            XCTAssertGreaterThan(described, seeds.count / 2, name)
        }
    }

    /// [MS-PST] 2.3.4.1: rgib holds the ending offsets of the row's data groups, in order, and
    /// TCI_bm is the row size. A row size of 0 is refused, so nothing divides by it.
    func testTCINFORgibMustBeOrdered() throws {
        func tcInfo(_ rgib: [UInt16]) throws -> TCINFO {
            var bytes: [UInt8] = [0x7C, 0x00]
            for value in rgib {
                bytes += withUnsafeBytes(of: value.littleEndian) { [UInt8]($0) }
            }
            bytes += [UInt8](repeating: 0, count: 12)
            var stream = DataStream(bytes)
            return try TCINFO(dataStream: &stream, type: .unicode)
        }

        XCTAssertNoThrow(try tcInfo([8, 8, 8, 9]))
        XCTAssertThrowsError(try tcInfo([0, 0, 0, 0]))
        XCTAssertThrowsError(try tcInfo([8, 4, 8, 9]))
        XCTAssertThrowsError(try tcInfo([8, 8, 9, 8]))
    }
}
