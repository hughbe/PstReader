//
//  RuleValueTests.swift
//
//
//  No test file has a rule condition or rule actions, so these build a property context holding
//  both in a synthetic heap.
//

import DataStream
import MAPI
import XCTest
@testable import PstReader

final class RuleValueTests: XCTestCase {
    func testRuleConditionAndActionsAreReadAsSwiftMAPIExpects() throws {
        var file = DataStream(try getData(name: "submessage"))
        let ndb = try NDB(dataStream: &file)
        let store = try XCTUnwrap(try ndb.lookupNode(nid: NID.SpecialInternal.messageStore))
        var heap = try LTP.HN(ndb: ndb, dataBid: store.dataBid)

        func hid(_ index: UInt16) throws -> HID {
            return try HID(wValue1: index << 5, wValue2: 0, type: ndb.type)
        }

        let buffer: [UInt8] = [
            // 1: BTHHEADER: bType 0xB5, cbKey 2, cbEnt 6, bIdxLevels 0, hidRoot 2
            0xB5, 0x02, 0x06, 0x00, 0x40, 0x00, 0x00, 0x00,
            // 2: leaf records: PidTagRuleCondition (PtypRestriction) -> HID 3,
            //    PidTagRuleActions (PtypRuleAction) -> HID 4
            0x79, 0x66, 0xFD, 0x00, 0x60, 0x00, 0x00, 0x00,
            0x80, 0x66, 0xFE, 0x00, 0x80, 0x00, 0x00, 0x00,
            // 3: RES_AND with a 16-bit RestrictCount of 1, holding RES_EXIST of PidTagSensitivity
            0x00, 0x01, 0x00, 0x08, 0x03, 0x00, 0x36, 0x00,
            // 4: a RuleAction: NoOfActions 2, then OP_DELETE and OP_MARK_AS_READ action blocks, each
            //    a 16-bit ActionLength of 9, ActionType, ActionFlavor 0 and ActionFlags 0
            0x02, 0x00,
            0x09, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x09, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        heap.blocks = [
            LTP.HN.HNDataBlock(index: 0, buffer: buffer, rgbidAlloc: [0, 8, 24, 32, 56], bClientSig: .pc, hidUserRoot: try hid(1))
        ]

        let context = try LTP.PropertyContext(ndb: ndb, subNodeTree: nil, heapOnNode: heap, dataBid: store.dataBid)

        // SwiftMAPI's ruleCondition and ruleActions accessors cast to exactly these types.
        let condition = try XCTUnwrap(try context.properties.getProperty(id: 0x6679) as? Restriction)
        XCTAssertEqual(.and, condition.restrictType)
        let and = try XCTUnwrap(condition.packet as? Restriction.AndRestriction)
        XCTAssertEqual(1, and.restrictCount)
        XCTAssertEqual(.exist, and.restricts.first?.restrictType)

        let actions = try XCTUnwrap(try context.properties.getProperty(id: 0x6680) as? RuleAction)
        XCTAssertEqual(2, actions.noOfActions)
        XCTAssertEqual([.delete, .markAsRead], actions.actionBlocks.map(\.actionType))
    }

    static var allTests = [
        ("testRuleConditionAndActionsAreReadAsSwiftMAPIExpects", testRuleConditionAndActionsAreReadAsSwiftMAPIExpects),
    ]
}
