//
//  ReadProblem.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

/// Damage that a file opened with `.recover` read past, and how it did. `PstFile.problems` lists them.
///
/// Each problem is something that, without `.recover`, would have been an error: `error` is that error, and
/// `recovery` is what was done instead.
public struct ReadProblem: Hashable, CustomStringConvertible, Sendable {
    /// What was done to read past the damage.
    public enum Recovery: Hashable, Sendable {
        /// A page, block or header whose CRC or trailer is wrong was read as it is. Values read from it may be wrong.
        case readAnyway
        /// A size in a structure's header was wrong, so the size MS-PST requires for that structure was used.
        case usedRequiredSize
        /// A count was more than the structure holds, so only the entries that fit were read.
        case readWhatFits
        /// A count or signature that isn't needed to read the structure was wrong, and was ignored.
        case ignored
        /// An entry wasn't where a binary search would find it, because its keys are out of order, so every entry
        /// was searched.
        case searchedEveryEntry
        /// A table row has no `PidTagLtpRowId` cell, so the row index's key was used as its object's NID.
        case usedRowIndexKey
        /// A data tree's `lcbTotal` doesn't match its blocks, so all of their data was read, as it is.
        case readEveryBlock
        /// Something a structure refers to isn't there, such as a subnode a value is in or the next level of a
        /// BTH, so it was left out.
        case leftOut
    }

    /// The error reading without `.recover` would have thrown.
    public let error: PstReadError
    /// What was done instead.
    public let recovery: Recovery

    public init(error: PstReadError, recovery: Recovery) {
        self.error = error
        self.recovery = recovery
    }

    public var description: String {
        return "\(error): \(recovery)"
    }
}
