//
//  PstFile+Convenience.swift
//
//
//  Convenience extensions for common email-viewer use cases.
//  These wrap the underlying MAPI properties from SwiftMAPI's MessageStorage protocol
//  into a discoverable, grouped API.
//

import CompressedRtf
import Foundation
import MAPI

// MARK: - Message Convenience

extension PstFile.Message {
    /// The email subject line.
    public var subjectText: String? { subject }

    /// Sender's display name (e.g. "John Doe").
    /// Falls back to `sentRepresentingName` which is available in
    /// the folder contents table without calling `getMessageDetails()`.
    public var senderDisplayName: String? { senderName ?? sentRepresentingName }

    /// Sender's email address (e.g. "john@example.com").
    /// Falls back to `sentRepresentingEmailAddress`.
    public var senderAddress: String? { senderEmailAddress ?? sentRepresentingEmailAddress }

    /// Combined sender string: "Name <email>" or just the available part.
    /// Falls back to `sentRepresenting*` properties.
    public var senderDisplayString: String? {
        let name = senderName ?? sentRepresentingName
        let email = senderEmailAddress ?? sentRepresentingEmailAddress
        if let name, let email {
            return "\(name) <\(email)>"
        }
        return name ?? email
    }

    /// When the message was delivered.
    public var date: Date? { messageDeliveryTime }

    /// Plain text body content.
    public var bodyText: String? { body }

    /// HTML body content as a string, decoded with the message's PidTagInternetCodepage, the code
    /// page of PidTagHtml. Without one, UTF-8 is tried, then Windows-1252, then Latin-1 (which
    /// accepts any bytes).
    public var bodyHtmlString: String? {
        guard let data = bodyHtml else { return nil }
        if let codePage = internetCodepage, let encoding = LTP.encoding(codePage: UInt32(bitPattern: codePage)),
           let string = String(data: data, encoding: encoding) {
            return string
        }

        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1)
    }

    /// The RTF body, decompressed from PidTagRtfCompressed ([MS-OXRTFCP]), or nil if the message
    /// has no RTF body. Throws if the compressed data is malformed.
    ///
    /// Many messages store their body only as RTF, with no PidTagBody or PidTagHtml.
    public func getBodyRtf() throws -> Data? {
        guard let compressed = rtfCompressed else {
            return nil
        }

        return Data(try CompressedRtf.decompressBytes(data: compressed))
    }

    /// The RTF body as a string, or nil if there's no RTF body or it can't be decompressed.
    ///
    /// This is the RTF markup itself, not the text it formats. It's decoded with the document's
    /// `\ansicpg` code page, falling back to Windows-1252, RTF's default.
    public var bodyRtfString: String? {
        guard let data = try? getBodyRtf() else {
            return nil
        }

        return RtfBody.string([UInt8](data))
    }

    /// Whether this message has file attachments.
    public var hasFileAttachments: Bool { hasAttachments ?? false }

    /// Number of attachments currently loaded into this message
    /// (requires `getMessageDetails()` to have been called).
    public var loadedAttachmentCount: Int { attachments.count }

    /// To recipients display string.
    public var toRecipients: String? { displayTo }

    /// CC recipients display string.
    public var ccRecipients: String? { displayCc }

    /// BCC recipients display string.
    public var bccRecipients: String? { displayBcc }

    /// Message size in bytes.
    public var sizeInBytes: Int32? { messageSize }
}

// MARK: - Folder Convenience

extension PstFile.Folder {
    /// The folder's display name.
    public var name: String? { displayName }

    /// Number of emails in this folder.
    public var emailCount: Int32? { contentCount }

    /// Number of unread emails.
    public var unreadCount: Int32? { contentUnreadCount }

    /// Whether this folder has subfolders.
    public var hasSubfolders: Bool { subfolders ?? false }
}

// MARK: - Attachment Convenience

extension PstFile.Attachment {
    /// The filename (prefers long filename, falls back to short 8.3 name).
    public var filename: String? { attachLongFilename ?? attachFilename }

    /// The attachment's binary data (requires `getAttachmentDetails()` to have been called).
    public var fileData: Data? { attachDataBinary }

    /// The attachment size in bytes.
    public var sizeInBytes: Int32? { attachSize }

    /// The MIME type of the attachment (e.g. "application/pdf").
    public var mimeType: String? { attachMimeTag }
}

// MARK: - Recipient Convenience

extension PstFile.Recipient {
    /// The recipient's display name.
    public var name: String? { displayName }

    /// The recipient's email address.
    public var address: String? { emailAddress }

    /// The recipient type (To, CC, BCC).
    public var type: RecipientType? { recipientType }
}

/// Decoding of decompressed RTF.
internal enum RtfBody {
    /// Decodes RTF markup with the code page in its `\ansicpgN` control word, or Windows-1252, RTF's
    /// default, if there isn't one.
    static func string(_ bytes: [UInt8]) -> String {
        LTP.decodeString8(bytes, codePage: ansiCodePage(bytes) ?? 1252)
    }

    /// The code page in an RTF header's `\ansicpgN` control word, if any.
    static func ansiCodePage(_ bytes: [UInt8]) -> UInt32? {
        // The control word belongs in the header, before the font table.
        let header = String(decoding: bytes.prefix(1024), as: UTF8.self)
        guard let range = header.range(of: #"\\ansicpg[0-9]+"#, options: .regularExpression) else {
            return nil
        }

        return UInt32(header[range].dropFirst("\\ansicpg".count))
    }
}
