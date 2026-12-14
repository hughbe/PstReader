//
//  ItemTypeTests.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import Foundation
import MAPI
import PstReader
import XCTest

/// Appointments, meeting requests, contacts, distribution lists, tasks, journal entries and sticky notes, as MsgReader's
/// item tests read them from .msg files. Where it can, each test checks that an item's own fields agree with each other,
/// such as an appointment's duration with its start and end, rather than only what PstReader reads.
final class ItemTypeTests: XCTestCase {
    private func messages(_ name: String) throws -> [PstFile.Message] {
        let pst = try PstFile(data: try getData(name: name))
        func folders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
            return [folder] + folder.children.flatMap(folders)
        }

        return try folders(try pst.getRootFolder()).flatMap { try $0.getMessages().map { try $0.getMessageDetails() } }
    }

    private func message(_ name: String, _ messageClass: String, _ subject: String) throws -> PstFile.Message {
        return try XCTUnwrap(try messages(name).first { $0.messageClass == messageClass && $0.subject == subject })
    }

    private func date(_ string: String) -> Date {
        return ISO8601DateFormatter().date(from: string)!
    }

    private func minutes(_ start: Date?, _ end: Date?) throws -> Int32 {
        return Int32(try XCTUnwrap(end).timeIntervalSince(try XCTUnwrap(start)) / 60)
    }

    func testAppointment() throws {
        let appointment = try message("hughbe_Outlook", "IPM.Appointment", "Appointment")
        XCTAssertEqual(date("2021-02-04T11:00:00Z"), appointment.appointmentStartWhole)
        XCTAssertEqual(date("2021-02-04T11:30:00Z"), appointment.appointmentEndWhole)
        XCTAssertEqual(try minutes(appointment.appointmentStartWhole, appointment.appointmentEndWhole), appointment.appointmentDuration)
        XCTAssertEqual(30, appointment.appointmentDuration)
        XCTAssertEqual(.busy, appointment.busyStatus)
        XCTAssertEqual(false, appointment.recurring)
        XCTAssertNil(appointment.appointmentRecur)
        XCTAssertEqual(false, appointment.appointmentSubType)
        XCTAssertEqual(false, appointment.reminderSet)
        XCTAssertEqual(15, appointment.reminderDelta)
        XCTAssertEqual("(UTC) Coordinated Universal Time", appointment.timeZoneDescription)
        XCTAssertNotNil(appointment.globalObjectId)
    }

    /// A weekly appointment on Sundays and Thursdays: its stored number of occurrences is the number of those days from its
    /// first date to its last.
    func testRecurringAppointment() throws {
        let appointment = try message("pstreadertests@outlook.com.pst", "IPM.Appointment", "Appointment Name")
        XCTAssertEqual(true, appointment.recurring)
        XCTAssertEqual(.weekly, appointment.recurrenceType)
        XCTAssertEqual("every Sunday and Thursday from 8:00 AM to 8:30 AM", appointment.recurrencePattern)

        let recurrence = try XCTUnwrap(appointment.appointmentRecur)
        let pattern = recurrence.recurrencePattern
        XCTAssertEqual(.weekly, pattern.recurFrequency)
        XCTAssertEqual(.week, pattern.patternType)
        XCTAssertEqual(1, pattern.period)
        XCTAssertEqual(.endAfterNOccurences, pattern.endType)
        guard case let .week(days)? = pattern.patternTypeSpecific else {
            return XCTFail("Expected a weekly pattern, got \(String(describing: pattern.patternTypeSpecific))")
        }
        XCTAssertEqual(PatternTypeSpecificWeek(rawValue: 0x01 | 0x10), days)    // Sunday and Thursday.
        XCTAssertEqual(date("2020-10-22T00:00:00Z"), pattern.startDate)
        XCTAssertEqual(date("2021-04-08T00:00:00Z"), pattern.endDate)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var occurrences: UInt32 = 0
        var day = pattern.startDate
        while day <= pattern.endDate {
            // Calendar's weekday is 1 for Sunday; the pattern's bit 0 is Sunday.
            if days.rawValue & (1 << UInt32(calendar.component(.weekday, from: day) - 1)) != 0 {
                occurrences += 1
            }
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        XCTAssertEqual(49, occurrences)
        XCTAssertEqual(occurrences, pattern.occurrenceCount)

        // 8:00 to 8:30 local time, which is 07:00 to 07:30 UTC on 22 October 2020 (British Summer Time).
        XCTAssertEqual(480, recurrence.startTimeOffset)
        XCTAssertEqual(510, recurrence.endTimeOffset)
        XCTAssertEqual(Int32(recurrence.endTimeOffset - recurrence.startTimeOffset), appointment.appointmentDuration)
        XCTAssertEqual(date("2020-10-22T07:00:00Z"), appointment.appointmentStartWhole)
        XCTAssertEqual(pattern.startDate, appointment.clipStart)
        XCTAssertEqual(pattern.endDate, appointment.clipEnd)
        XCTAssertEqual(0, recurrence.exceptionCount)
    }

    /// A contact's birthday, which Outlook keeps as an all-day appointment repeating every year without end.
    func testYearlyAllDayAppointment() throws {
        let appointment = try XCTUnwrap(try messages("goran_fazer@hotmail.com").first { $0.appointmentRecur != nil })
        XCTAssertEqual("Rođendan kontakta Martina Šestak", appointment.subject)
        let recurrence = try XCTUnwrap(appointment.appointmentRecur)
        XCTAssertEqual(.yearly, recurrence.recurrencePattern.recurFrequency)
        XCTAssertEqual(12, recurrence.recurrencePattern.period)
        XCTAssertEqual(.neverEnd, recurrence.recurrencePattern.endType)
        XCTAssertEqual(0, recurrence.startTimeOffset)
        XCTAssertEqual(24 * 60, recurrence.endTimeOffset)
        XCTAssertEqual(24 * 60, try minutes(appointment.appointmentStartWhole, appointment.appointmentEndWhole))
    }

    /// The organizer's copy of a meeting request and the attendee's copy are the same meeting.
    func testMeetingRequest() throws {
        let copies = try messages("pstreadertests@outlook.com.pst").filter {
            $0.messageClass == "IPM.Schedule.Meeting.Request" && $0.subject == "Meeting Subject"
        }
        XCTAssertEqual(2, copies.count)
        let sent = try XCTUnwrap(copies.first { $0.meetingType == .request })
        let received = try XCTUnwrap(copies.first { $0.meetingType == .info })

        for request in copies {
            XCTAssertEqual(date("2020-11-02T08:00:00Z"), request.appointmentStartWhole)
            XCTAssertEqual(date("2020-11-02T08:30:00Z"), request.appointmentEndWhole)
            XCTAssertEqual(request.appointmentStartWhole, request.startDate)
            XCTAssertEqual(request.appointmentEndWhole, request.endDate)
            XCTAssertEqual("pstreadertests@outlook.com", request.eventLocation)
            XCTAssertEqual(.tentative, request.busyStatus)
            XCTAssertEqual(AppointmentStateFlags(rawValue: 3), request.appointmentStateFlags)    // A meeting, received.
            XCTAssertEqual(true, request.responseRequested)
            XCTAssertEqual(true, request.reminderSet)
        }
        XCTAssertEqual(try minutes(sent.appointmentStartWhole, sent.appointmentEndWhole), sent.appointmentDuration)
        XCTAssertEqual(
            try XCTUnwrap(sent.cleanGlobalObjectId).data,
            try XCTUnwrap(received.cleanGlobalObjectId).data
        )
    }

    /// A contact's display name is made from its name's parts.
    func testContact() throws {
        let contact = try message("pstreadertests@outlook.com.pst", "IPM.Contact", "First Middle Last I")
        XCTAssertEqual("Mr.", contact.displayNamePrefix)
        XCTAssertEqual("First", contact.givenName)
        XCTAssertEqual("Middle", contact.middleName)
        XCTAssertEqual("Last", contact.surname)
        XCTAssertEqual("I", contact.generation)
        XCTAssertEqual(
            [contact.displayNamePrefix, contact.givenName, contact.middleName, contact.surname, contact.generation]
                .compactMap { $0 }.joined(separator: " "),
            contact.displayName
        )
        XCTAssertEqual("FileAs", contact.fileUnder)
        XCTAssertEqual("DisplayAs", contact.email1DisplayName)
        XCTAssertEqual("Company", contact.companyName)
    }

    /// Each member of a distribution list is in PidLidDistributionListOneOffMembers as a one-off entry, and in
    /// PidLidDistributionListMembers either as the same one-off entry or as a link to the contact in the same file.
    /// PidLidDistributionListChecksum is a CRC-32 of the members ([MS-OXOCNTC]), computed as [MS-OXRTFCP]'s CRC is: from 0,
    /// without a final inversion.
    func testDistributionLists() throws {
        for (name, subject, expected) in [
            ("hughbe_Outlook", "Distribution List", [("Distribution List Member", "email@gmail.com")]),
            ("dist-list", "test dist list", [
                ("contact name 1", "contact1@rjohnson.id.au"),
                ("dist name 1", "dist1@rjohnson.id.au"),
                ("dist name 2", "dist2@rjohnson.id.au"),
            ]),
        ] {
            let items = try messages(name)
            let list = try XCTUnwrap(items.first { $0.messageClass == "IPM.DistList" && $0.subject == subject }, name)
            XCTAssertEqual(subject, list.distributionListName)

            let oneOffs = try XCTUnwrap(list.distributionListOneOffMembers).map { try XCTUnwrap($0 as? OneOffEntryID) }
            XCTAssertEqual(expected.map { $0.0 }, oneOffs.map { $0.displayName }, name)
            XCTAssertEqual(expected.map { $0.1 }, oneOffs.map { $0.emailAddress }, name)

            let members = try XCTUnwrap(list.distributionListMembers)
            XCTAssertEqual(oneOffs.count, members.count, name)
            var linked = 0
            for (member, oneOff) in zip(members, oneOffs) {
                if let member = member as? OneOffEntryID {
                    XCTAssertEqual(oneOff.displayName, member.displayName, name)
                    XCTAssertEqual(oneOff.emailAddress, member.emailAddress, name)
                } else {
                    // A link to a contact: its entry ID holds the contact's NID.
                    let wrapped = try XCTUnwrap(member as? WrappedEntryId, name)
                    let nidBytes = try XCTUnwrap(wrapped.embeddedEntryID as? GeneralEntryID, name).providerData
                    let nid = nidBytes.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    let contact = try XCTUnwrap(items.first { $0.nid.rawValue == nid }, name)
                    XCTAssertEqual("IPM.Contact", contact.messageClass, name)
                    XCTAssertEqual(oneOff.displayName, contact.subject, name)
                    linked += 1
                }
            }
            XCTAssertEqual(1, linked, name)

            let raw: [Data] = try XCTUnwrap(list.getProperty(name: .lidDistributionListMembers))
            var crc: UInt32 = 0
            for byte in raw.joined() {
                crc ^= UInt32(byte)
                for _ in 0..<8 {
                    crc = (crc >> 1) ^ (crc & 1 != 0 ? 0xEDB8_8320 : 0)
                }
            }
            XCTAssertEqual(crc, UInt32(bitPattern: try XCTUnwrap(list.distributionListChecksum)), name)
        }
    }

    /// A completed task is 100% done and has a completion date.
    func testTask() throws {
        let task = try message("hughbe_Outlook", "IPM.Task", "Task")
        XCTAssertEqual(.complete, task.taskStatus)
        XCTAssertEqual(1.0, task.percentComplete)
        XCTAssertEqual(true, task.taskComplete)
        XCTAssertEqual(date("2021-02-04T00:00:00Z"), task.taskDateCompleted)
        XCTAssertEqual(.notAssigned, task.taskMode)
        XCTAssertEqual(.notAssigned, task.taskState)
        XCTAssertEqual(.notAssigned, task.taskOwnership)
        XCTAssertEqual(false, task.taskFRecurring)
        XCTAssertNil(task.taskStartDate)
        XCTAssertNil(task.taskDueDate)
    }

    func testJournalEntry() throws {
        let entry = try message("hughbe_Outlook", "IPM.Activity", "Journal Entry")
        XCTAssertEqual("Phone Call", entry.logType)
        XCTAssertEqual("Phone call", entry.logTypeDesc)
        XCTAssertEqual(date("2021-02-04T12:01:00Z"), entry.logStart)
        XCTAssertEqual(try minutes(entry.logStart, entry.logEnd), entry.logDuration)
        XCTAssertEqual(.noAssociatedAttachment, entry.logFlags)
    }

    /// The sample's three notes all say "Blue color note", but two of them are pink.
    func testStickyNotes() throws {
        let notes = try messages("MapiNoteToPST_out").filter { $0.messageClass == "IPM.StickyNote" }
        XCTAssertEqual(3, notes.count)
        XCTAssertEqual([.blue, .pink, .pink], notes.compactMap { $0.noteColor }.sorted { $0.rawValue < $1.rawValue })
        for note in notes {
            XCTAssertEqual("Blue color note", note.subject)
            XCTAssertEqual("This is a blue color note", note.body?.trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertEqual(500, note.noteWidth)
            XCTAssertEqual(500, note.noteHeight)
            XCTAssertEqual(500, note.noteX)
            XCTAssertEqual(300, note.noteY)
        }
    }

    /// The same mailbox as a .pst and as an .ost: each appointment and contact in both, matched by PidTagSearchKey and
    /// subject, has the same fields. Their bodies may differ: the .ost keeps only the RTF body of some items that the .pst
    /// also keeps as text.
    func testSameItemsInPstAndOst() throws {
        func fields(_ item: PstFile.Message) -> [String?] {
            return [
                item.messageClass, item.subject,
                item.appointmentStartWhole.map { "\($0)" }, item.appointmentEndWhole.map { "\($0)" },
                item.appointmentDuration.map { "\($0)" }, item.eventLocation, item.busyStatus.map { "\($0)" },
                item.recurrencePattern, item.appointmentRecur.map { "\($0.recurrencePattern.occurrenceCount) \($0.recurrencePattern.endDate)" },
                item.reminderSet.map { "\($0)" },
                item.displayName, item.givenName, item.surname, item.email1EmailAddress, item.fileUnder, item.companyName,
            ]
        }

        // Outlook copies a contact's search key to its entry in the Recipient Cache, so items match by search key and subject,
        // and only if that pair is unique in each file.
        struct Key: Hashable {
            let searchKey: Data
            let subject: String?
        }
        func byUniqueSearchKey(_ name: String) throws -> [Key: PstFile.Message] {
            let keyed = try messages(name).compactMap { item in
                (item.getProperty(id: .tagSearchKey) as Data?).map { (Key(searchKey: $0, subject: item.subject), [item]) }
            }
            return Dictionary(keyed, uniquingKeysWith: +).compactMapValues { $0.count == 1 ? $0[0] : nil }
        }

        let ost = try byUniqueSearchKey("pstreadertests@outlook.com.ost")
        var compared: [String: Int] = [:]
        var subjects: Set<String> = []
        for (key, item) in try byUniqueSearchKey("pstreadertests@outlook.com.pst") {
            guard let messageClass = item.messageClass,
                  messageClass.hasPrefix("IPM.Appointment") || messageClass.hasPrefix("IPM.Contact"),
                  let other = ost[key] else {
                continue
            }

            XCTAssertEqual(fields(item), fields(other), item.subject ?? "-")
            if messageClass.hasPrefix("IPM.Appointment") {
                XCTAssertNotNil(item.appointmentStartWhole, item.subject ?? "-")
            }
            compared[messageClass, default: 0] += 1
            subjects.insert(item.subject ?? "")
        }
        XCTAssertEqual(["IPM.Appointment": 172, "IPM.Contact": 4], compared)
        XCTAssertTrue(subjects.isSuperset(of: ["Thanksgiving Day", ""]))
        // The two files are copies from different times: the contact "First Middle Last I" was still "Person" when the .ost was
        // made, so it is in neither's matches.
        XCTAssertFalse(subjects.contains("First Middle Last I"))
    }
}
