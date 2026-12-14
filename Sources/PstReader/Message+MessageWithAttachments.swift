//
//  Message+MessageWithAttachments.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import MAPI

/// SwiftMAPI's `MessageWithAttachments` gives a message `attachment(contentId:)`, `attachment(url:baseURL:)` and
/// `security`, which MsgReader's messages have too, so both find the same attachment in the same message.
extension PstFile.Message: MessageWithAttachments {
    /// The attachments `attachment(contentId:)`, `attachment(url:baseURL:)` and `security` look through: each of
    /// `attachments` with its details, which hold the properties they read, such as PidTagAttachContentId. An
    /// attachment whose details can't be read is left out. For a message from a contents table, this reads its details
    /// first.
    public var readableAttachments: [PstFile.Attachment] {
        guard let message = hasDetails ? self : try? getMessageDetails() else {
            return []
        }

        return message.attachments.compactMap { try? $0.getAttachmentDetails() }
    }
}
