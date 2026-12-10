//
//  CalculatedProperties.swift
//
//  [MS-PST] 2.5: properties that are not stored as such, but derived from stored ones.
//

import Foundation

internal enum CalculatedProperties {
    static let subject: UInt16 = 0x0037
    static let subjectPrefix: UInt16 = 0x003D
    static let normalizedSubject: UInt16 = 0x0E1D
    static let messageFlags: UInt16 = 0x0E07
    static let hasAttachments: UInt16 = 0x0E1B
    static let messageStatus: UInt16 = 0x0E17

    /// mfHasAttach in PidTagMessageFlags.
    static let mfHasAttach: UInt32 = 0x10

    /// [MS-PST] 2.5.2.3: adds the Message object's calculated properties to `properties`.
    /// - messageStatus: PidTagMessageStatus from the row of the parent folder's contents table
    ///   (SPGET_MSGSTATUS), when the message came from one.
    static func message(_ properties: PropertiesReader, messageStatus: (() throws -> Any?)?) -> PropertiesReader {
        var overrides: [UInt16: () throws -> Any?] = [:]

        // SPGET_SUBJECT, SPGET_SUBJECTPREFIX and SPGET_NORMALIZESUBJECT are all derived from
        // PidTagSubject.
        if properties.hasProperty(id: subject) {
            let parts = { () throws -> SubjectParts? in
                guard let stored = try properties.getProperty(id: subject) as? String else {
                    return nil
                }

                return SubjectParts(stored: stored)
            }
            overrides[subject] = { try parts()?.subject }
            overrides[subjectPrefix] = { try parts()?.prefix }
            overrides[normalizedSubject] = { try parts()?.normalizedSubject }
        }

        // SPGET_HASATTACH: true if PidTagMessageFlags contains mfHasAttach.
        if properties.hasProperty(id: messageFlags) {
            overrides[hasAttachments] = {
                guard let flags = try properties.getProperty(id: messageFlags) as? UInt32 else {
                    return nil
                }

                return flags & mfHasAttach != 0
            }
        }

        if let messageStatus = messageStatus {
            overrides[CalculatedProperties.messageStatus] = messageStatus
        }

        return properties.adding(overrides)
    }

    /// [MS-PST] 2.5.3.1.1: the subject, its prefix (such as "RE: ") and the normalized subject.
    struct SubjectParts: Equatable {
        let prefix: String
        let normalizedSubject: String

        var subject: String {
            return prefix + normalizedSubject
        }

        init(prefix: String, normalizedSubject: String) {
            self.prefix = prefix
            self.normalizedSubject = normalizedSubject
        }

        init(stored: String) {
            let scalars = Array(stored.unicodeScalars)

            // 2.5.3.1.1.1: a first character of 1 means the second is the prefix length plus one,
            // and the prefix and normalized subject follow.
            if scalars.count >= 2 && scalars[0].value == 1 {
                let prefixLength = min(max(Int(scalars[1].value) - 1, 0), scalars.count - 2)
                self.init(prefix: String(String.UnicodeScalarView(scalars[2..<2 + prefixLength])),
                          normalizedSubject: String(String.UnicodeScalarView(scalars[(2 + prefixLength)...])))
                return
            }

            // 2.5.3.1.1.2: otherwise the prefix is one to three non-space, non-numeric characters
            // followed by a colon and zero or more spaces.
            var index = 0
            while index < scalars.count && index < 3 && scalars[index] != " " && scalars[index] != ":" && !("0"..."9").contains(scalars[index]) {
                index += 1
            }

            if index >= 1 && index < scalars.count && scalars[index] == ":" {
                var end = index + 1
                while end < scalars.count && scalars[end] == " " {
                    end += 1
                }

                self.init(prefix: String(String.UnicodeScalarView(scalars[..<end])),
                          normalizedSubject: String(String.UnicodeScalarView(scalars[end...])))
                return
            }

            self.init(prefix: "", normalizedSubject: stored)
        }
    }
}
