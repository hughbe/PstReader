//
//  FileCheck.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import DataStream
import Foundation
import MAPI

/// Everything wrong with a file, found by reading all of it, for people writing or testing code that writes PSTs.
///
/// Reading a file only reads what's used, and by default stops at the first problem in what it reads. A check reads
/// every page, block, node and subnode, every property and every table row, and lists every way the file breaks
/// [MS-PST], with where it is. It also checks rules the reader doesn't need: that BTree entries are in order, that
/// blocks don't overlap, that reference counts match the references, that each node's parent exists, that the
/// nodes and properties MS-PST requires are present, and that each row of a folder's tables matches the object it
/// lists.
///
/// A check never throws for damage, however bad: it lists it. Only a file whose header can't be read at all throws.
public struct FileCheck: Sendable {
    /// Where a problem is.
    public enum Location: Hashable, CustomStringConvertible, Sendable {
        /// The file's header ([MS-PST] 2.2.2.6).
        case header
        /// A page of the NBT or BBT, by where it starts in the file.
        case page(offset: UInt64)
        /// A block, by its BID.
        case block(BID)
        /// A node in the NBT.
        case node(NID)
        /// A subnode, and the node in the NBT whose subnode BTree holds it, directly or in a subnode's.
        case subnode(NID, of: NID)

        public var description: String {
            switch self {
            case .header:
                return "header"
            case let .page(offset):
                return "page at \(offset)"
            case let .block(bid):
                return "block 0x\(String(bid.rawValue, radix: 16, uppercase: true))"
            case let .node(nid):
                return "node 0x\(String(nid.rawValue, radix: 16, uppercase: true))"
            case let .subnode(nid, of: node):
                return "subnode 0x\(String(nid.rawValue, radix: 16, uppercase: true)) of node 0x\(String(node.rawValue, radix: 16, uppercase: true))"
            }
        }
    }

    /// What's wrong.
    public enum Kind: Hashable, Sendable {
        /// A structure breaks a rule of [MS-PST] that reading it checks, as the error says.
        case invalid(PstReadError)
        /// An AMap, PMap or FMap page's trailer isn't what MS-PST requires ([MS-PST] 2.2.2.7.1–2.2.2.7.5).
        case invalidMapPage(MapPageProblem)
        /// A header field that describes the allocation maps doesn't match them: `ibAMapLast`, the last AMap's
        /// offset, or `cbAMapFree`, the free space all the AMaps give ([MS-PST] 2.2.2.5, 2.6.1.1.1).
        case wrongHeaderValue(field: String, stored: UInt64, expected: UInt64)
        /// The header says a program has the file open: `dwReserved1` and `dwReserved2` aren't zero. MSPST32 sets
        /// them when it opens a file and sets them back to zero when it closes it, so the file was copied while it
        /// was open, or what had it open stopped without closing it. Outlook writes them on every open from
        /// Outlook 97 on, though [MS-PST] 2.2.2.6 says implementations SHOULD NOT modify them. MSPST32 opens such a
        /// file as any other and puts its own values there.
        case markedOpen(dwReserved1: UInt32, dwReserved2: UInt32)
        /// A page or block the BTrees use, or a map page, is in space its AMap marks as free, so the next write could
        /// overwrite it ([MS-PST] 2.2.2.7.2).
        case inFreeSpace
        /// An AMap marks space allocated that no page or block uses: `size` bytes in all, in `runs` separate runs,
        /// the first at `firstOffset`. Freeing a page or block MUST mark its space free ([MS-PST] 2.6.1.1.3), and an
        /// AMap rebuild marks only what the BTrees use (2.6.1.3.7), so this space was never freed. It's often a
        /// deleted or replaced object's old blocks, which carving recovers with `space` `.allocated`.
        case allocatedButUnused(size: UInt64, runs: Int, firstOffset: UInt64)
        /// Reading a structure failed with an error from outside PstReader, such as the data ending too soon.
        case unreadable(String)
        /// The Name-to-ID-Map breaks a rule of [MS-PST] 2.4.7. The problem's property is the named property's ID,
        /// or the map's own property: 0x0001 for the bucket count, 0x0002 or 0x0003 for a stream, and 0x1000 and up
        /// for a hash bucket.
        case namedPropertyMap(NamedPropertyProblem)
        /// A BTree entry's key isn't more than the one before it, or isn't in the range its parent gives it
        /// ([MS-PST] 2.2.2.7.7.1, 2.2.2.7.7.2). At a node or subnode, a key of a BTH: a PC's property ID, or a row
        /// index's row ID ([MS-PST] 2.3.2).
        case outOfOrder(key: UInt64)
        /// Two entries of a BTree, or of a BTH, have the same key ([MS-PST] 2.2.2.7.7.1, 2.3.2).
        case duplicate(key: UInt64)
        /// A BTree page is reached from more than one entry of the pages above it, so its entries are in its BTree
        /// more than once, and it's read only the first time ([MS-PST] 2.2.2.7.7.2). Or a subnode's subnode BTree
        /// is one of the subnode BTrees that hold it, so it holds itself, and isn't read again
        /// ([MS-PST] 2.2.2.8.3.3).
        case reachedTwice
        /// A BTree page's `cLevel` isn't one less than its parent's ([MS-PST] 2.2.2.7.7.1).
        case wrongLevel(level: UInt8, parentLevel: UInt8)
        /// A BTree page's trailer gives a different BID from the header or parent page entry that points to it
        /// ([MS-PST] 2.2.2.7.1). MSPST32 refuses the file. Aspose.Email writes files like this, and PstReader
        /// reads them.
        case pageBidDiffers(inTrailer: UInt64, inReference: UInt64)
        /// A block's BID has its reserved bit (bit 0) set where it's stored in `field`: an NBT entry, or the block's
        /// BBT entry or trailer. Writers must set the bit to zero ([MS-PST] 2.2.2.2). MSPST32 ignores it in an NBT
        /// entry, but can't find a block whose BBT key has it, and nor can PstReader. Outlook sets the bit in some
        /// of the BIDs that XBLOCKs, XXBLOCKs and SLBLOCKs hold, and in about half of its page BIDs (it counts page
        /// BIDs up one at a time), so those aren't checked.
        case reservedBitSet(field: String, bid: UInt64)
        /// A page or block ends after the end of the file the header gives, `ibFileEof` ([MS-PST] 2.2.2.5).
        case afterEndOfFile(end: UInt64)
        /// A page or block overlaps the page or block at `offset`.
        case overlaps(offset: UInt64)
        /// A block's reference count isn't one for its BBT entry plus one for each NBT entry, SLENTRY, SIENTRY
        /// and XBLOCK or XXBLOCK slot that refers to it ([MS-PST] 2.2.2.7.7.3.1).
        case wrongReferenceCount(stored: UInt16, expected: Int)
        /// Nothing refers to a block in the BBT. When nothing refers to a block, Outlook removes it from the BBT
        /// ([MS-PST] 2.2.2.7.7.3.1).
        case unreferenced
        /// A node, subnode or internal block refers to a block the BBT doesn't have.
        case missingBlock(BID)
        /// A data tree's `lcbTotal` isn't the size of the data in its data blocks ([MS-PST] 2.2.2.8.3.2.1).
        case wrongDataSize(lcbTotal: UInt32, actual: Int)
        /// A folder's or message's `nidParent` isn't a folder in the NBT ([MS-PST] 2.2.2.7.7.4.1, 2.4.4.1.2,
        /// 2.4.5.2).
        case missingParent(NID)
        /// A node MS-PST requires isn't in the NBT: one of the nodes every file must have ([MS-PST] 2.7.1), or one
        /// of a folder's tables ([MS-PST] 2.4.4).
        case missingNode(NID)
        /// A subnode MS-PST requires isn't there: a message's recipient table ([MS-PST] 2.4.5.3), or an attachment
        /// its attachment table lists ([MS-PST] 2.4.6.1.3).
        case missingSubnode(NID)
        /// A property MS-PST requires isn't stored ([MS-PST] 2.4.3.1, 2.4.4.1.1, 2.4.5.1.1, 2.4.6.2.1).
        case missingProperty
        /// A table lacks a column MS-PST requires for its kind of table: a hierarchy, contents, FAI contents,
        /// search contents, recipient or attachment table ([MS-PST] 2.4.4.4.1, 2.4.4.5.1, 2.4.4.6.1, 2.4.8.6.2.1,
        /// 2.4.5.3.1, 2.4.6.1.1). Those sections also list columns that Outlook 2000 and 2003 added, which files
        /// from earlier versions don't have, so the check requires only the columns every version writes. They're
        /// the columns Outlook 97's Inbox Repair Tool requires, plus the recipient, attachment and search contents
        /// ones. MSPST32 also requires two columns of the receive folder table: PidTagMessageClass and `0x6605`. The
        /// problem's `property` is the column.
        case missingColumn
        /// A table has a column MS-PST requires, with another type: `expected` is the type the section that
        /// requires it gives, with PtypString8 for a string in an ANSI file. The problem's `property` is the column.
        case wrongColumnType(expected: UInt16, actual: UInt16)
        /// A named property ID (0x8000 or more) that the named property map has no entry for ([MS-PST] 2.4.2.2,
        /// 2.4.7), in a property context or a table's columns. MsgReader's check reports the same in a .msg file.
        case unmappedNamedProperty
        /// An entry ID in the message store doesn't refer to a folder in this file, or its flags aren't zero
        /// ([MS-PST] 2.4.3.2). MSPST32 doesn't open the folder an entry ID like that names.
        case unresolvedEntryId
        /// A property [MS-PST] requires is stored with a type other than the one [MS-PST] or [MS-OXPROPS] gives it.
        /// Outlook 97's MSPST32 refuses a store whose folder entry IDs aren't binary. On a folder, message or
        /// attachment, MSPST32 gives such a property as `MAPI_E_NOT_FOUND`, and doesn't open a message whose
        /// PidTagMessageFlags has another type.
        case wrongPropertyType(expected: UInt16, actual: UInt16)
        /// An object isn't listed in its parent folder's table, `table` ([MS-PST] 2.4.4.3).
        case notInTable(table: NID)
        /// A table row lists an object that isn't there ([MS-PST] 2.4.4.4.2, 2.4.4.5.2, 2.4.6.1.3).
        case rowWithoutObject(NID)
        /// A table row's copy of a property doesn't match the object's own ([MS-PST] 2.4.4.3).
        case rowDiffers(inObject: String, inRow: String)
        /// A folder's count of its contents, unread contents or subfolders doesn't match its tables
        /// ([MS-PST] 2.4.4.1.1).
        case wrongCount(stored: Int, actual: Int)
        /// A field MS-PST says must be zero isn't: a node's `nidParent` when the node isn't a folder, message or
        /// search queue ([MS-PST] 2.2.2.7.7.4), the top four bytes of a Unicode NBT key (`btkey`) or NBT entry's
        /// NID (`NBTENTRY.dwNidExtended`), which extend a 4-byte NID to 8 bytes (2.2.2.7.7.4), a table's deprecated `hidIndex` ([MS-PST] 2.3.4.1), or an empty BTH's
        /// `bIdxLevels`, since it has no levels ([MS-PST] 2.3.2.1). MSPST32 refuses a message store whose table
        /// templates have an empty row index with levels.
        case notZero(field: String, value: UInt32)
        /// A heap page map's `cFree` isn't the number of its allocations that are freed, which are the ones of
        /// length 0 ([MS-PST] 2.3.1.5, 2.6.2.1.3). Every writer keeps it right, and Outlook's Inbox Repair Tool
        /// reports one that isn't ("free alloc count doesn't match"). MSPST32 reads such a heap, but refuses the
        /// message store as corrupt when it next allocates in it, which it does when it logs on to a store whose
        /// default folders are missing.
        case wrongFreeCount(cFree: UInt16, freed: Int)
        /// A heap page map's allocation `index` starts after the next one, so it has a negative size, or ends after
        /// the heap block ([MS-PST] 2.3.1.5).
        case invalidAllocation(index: Int)
        /// A heap block's page map doesn't start where its allocations end, rounded up to an even offset: `ibHnpm`
        /// isn't `rgibAlloc[cAlloc]` rounded up to a multiple of 2 ([MS-PST] 2.3.1.5, 2.6.2.1.3). Every writer
        /// puts it there, and Outlook 97's Inbox Repair Tool reports one that isn't. MSPST32 refuses only an
        /// allocation that runs into the page map, which PstReader doesn't read either.
        case misplacedPageMap(ibHnpm: UInt16, allocationsEnd: UInt16)
        /// A field that MUST be an HID isn't one: its `hidType` isn't 0 ([MS-PST] 2.3.1.1).
        case notAnHid(field: String, hidType: UInt16)
        /// A PC record's `wPropType` isn't a type [MS-OXCDATA] 2.11.1 defines ([MS-PST] 2.3.3.3). Outlook 97's
        /// MSPST32 leaves out a message with one.
        case invalidPropertyType(UInt16)
        /// A PC record's `wPropType` is PtypUnspecified (`0x0000`), PtypNull (`0x0001`) or PtypErrorCode (`0x000A`),
        /// which MS-PST doesn't mention. [MS-OXCDATA] 2.11.1 allows PtypUnspecified only in requests. Asked for every
        /// property, Outlook 2002's GetProps gives none of an object with a PtypNull or PtypErrorCode, so Outlook
        /// 2002 refuses a store whose root folder has one. Outlook 97's to 2000's give a stored PtypErrorCode as 0,
        /// and Outlook 2003's gives a stored PtypUnspecified as the value's raw 8 bytes.
        case unstoredPropertyType(UInt16)
        /// A property's value is in a heap allocation that isn't the size of its type ([MS-PST] 2.3.3.3).
        case wrongValueSize(expected: Int, actual: Int)
        /// A PC record's `dwValueHnid` is below `0x20` but isn't 0, so it's the NID of a subnode that can't exist
        /// ([MS-PST] 2.3.3.2). Outlook's MSPST32 reads it as an empty value, as it reads HID 0, and so does PstReader.
        case emptyValueHnid(UInt32)
        /// A table's column description breaks a rule of [MS-PST] 2.3.4.1, 2.3.4.2 or 2.3.4.4.1.
        case invalidColumn(ColumnProblem)
        /// The space a table's rows give their Cell Existence Block, `rgib[TCI_bm] − rgib[TCI_1b]`, isn't
        /// `CEIL(cCols / 8)` ([MS-PST] 2.3.4.4.1).
        case wrongCebSize(stored: Int, expected: Int)
        /// A row's `PidTagLtpRowId` isn't the `dwRowID` its row index entry gives it ([MS-PST] 2.3.4.4.1). The
        /// problem's `row` is the entry's place in the row index.
        case rowIdDiffers(inIndex: UInt32, inRow: UInt32)
        /// A search node's data isn't a whole number of its items: 20-byte SUDs in the Search Management Queue or a
        /// Search Update Queue ([MS-PST] 2.4.8.3), or 4-byte NIDs in the Search Activity List, Search Domain Object
        /// or Search Gatherer Folder Queue (2.4.8.4.2, 2.4.8.4.3, 2.4.8.5.3).
        case wrongSearchDataSize(cbData: Int, itemSize: Int)
        /// A queue's head, which its node's `nidParent` holds as a byte offset, isn't the start of one of its SUDs
        /// or the end of its data ([MS-PST] 2.4.8.3).
        case invalidQueueHead(head: UInt32, cbData: Int)
        /// A SUD's `wSUDType` is SUDT_NULL, which [MS-PST] 2.4.8.1.1 calls an invalid type. Outlook writes types
        /// that MS-PST doesn't list, such as 0x0012, so those aren't reported. The problem's `row` is the SUD's place
        /// in its queue.
        case invalidSudType(UInt16)
        /// A SUD that adds or changes a search folder names one that isn't in the NBT, and no later SUD of its queue
        /// deletes it ([MS-PST] 2.4.8.2.5). The problem's `row` is the SUD's place in its queue.
        case missingSearchObject(NID)
        /// A search folder isn't in the Search Activity List ([MS-PST] 2.4.8.4.2), in a file Outlook 2007 or later has
        /// opened, one with node 0x6B6, which they add, and has finished its search work in, as its search
        /// management queue has nothing waiting. They list every search folder there except All Messages (NID 0x723),
        /// which Outlook 2007 adds; Outlook 2003 doesn't list the Content.Filter folder it adds.
        case notInSearchActivityList
        /// The Search Activity List names something that isn't a search folder in the NBT ([MS-PST] 2.4.8.4.2), in a
        /// file checked as for `notInSearchActivityList`. Outlook's files from before Outlook 2007 name folders that
        /// aren't there. The problem's `row` is the NID's place in the list.
        case searchActivityListNamesNoFolder(NID)
        /// Two row index entries give the same row of the row matrix ([MS-PST] 2.3.4.3). The problem's `row` is the
        /// second entry's place in the row index.
        case rowReused(dwRowIndex: UInt32)
        /// A row index entry gives a row past the end of the row matrix ([MS-PST] 2.3.4.3). The problem's `row` is
        /// the entry's place in the row index.
        case rowPastMatrix(dwRowIndex: UInt32)
        /// A row of the row matrix has no row index entry ([MS-PST] 2.3.4.3). PstReader and Outlook 2007's MSPST32
        /// read the row; Outlook 97 to 2003 don't.
        case rowNotIndexed
    }

    /// What's wrong with a map page's trailer ([MS-PST] 2.2.2.7.1).
    public enum MapPageProblem: Hashable, Sendable {
        /// ptype or ptypeRepeat isn't the map's page type.
        case wrongType(ptype: UInt8, ptypeRepeat: UInt8)
        /// wSig isn't 0.
        case wrongSignature(wSig: UInt16)
        /// The BID isn't the page's offset.
        case wrongBid(bid: UInt64)
        /// The CRC doesn't match the page.
        case wrongCRC
        /// An ANSI page's dwPadding isn't 0.
        case nonzeroPadding(dwPadding: UInt32)
    }

    /// How a table's column description breaks [MS-PST].
    public enum ColumnProblem: Hashable, Sendable {
        /// It isn't in order of tag ([MS-PST] 2.3.4.1).
        case notSorted
        /// Its `cbData` isn't its type's size, or 4 for a value stored by HNID ([MS-PST] 2.3.4.2, 2.3.4.4.2).
        case wrongSize(cbData: UInt8, expected: UInt8)
        /// It isn't in the group of the row that `rgib` gives values of its size ([MS-PST] 2.3.4.4.1).
        case outsideGroup(ibData: UInt16, cbData: UInt8)
        /// It shares bytes of the row with another column ([MS-PST] 2.3.4.4.1).
        case overlaps(tag: UInt32)
        /// Its `iBit` is another column's, or isn't less than `cCols` ([MS-PST] 2.3.4.4.1).
        case invalidBit(iBit: UInt16)
        /// It's `PidTagLtpRowId` or `PidTagLtpRowVer`, which MUST be at a set place, and isn't
        /// ([MS-PST] 2.3.4.4.1).
        case misplaced(ibData: UInt16, iBit: UInt16)
        /// Its type isn't one [MS-OXCDATA] 2.11.1 defines, or it's `PidTagLtpRowId` or `PidTagLtpRowVer`, which
        /// are PtypInteger32 ([MS-PST] 2.4.4.4.1), with another type. MSPST32 can't read a table's rows when its
        /// `PidTagLtpRowId` column has another type.
        case wrongType(rawType: UInt16)
    }

    /// One way a file breaks [MS-PST].
    public struct Problem: Hashable, CustomStringConvertible, Sendable {
        /// What's wrong.
        public let kind: Kind
        /// Where it is.
        public let location: Location
        /// The property or table column it's in, if it's in one.
        public let property: UInt16?
        /// The table row it's in, by its place in the row matrix, or for a problem with a row index entry, the entry's
        /// place in the row index.
        public let row: Int?

        public init(_ kind: Kind, at location: Location, property: UInt16? = nil, row: Int? = nil) {
            self.kind = kind
            self.location = location
            self.property = property
            self.row = row
        }

        /// The section of [MS-PST] that gives the rule, if there's one.
        public var section: String? {
            switch kind {
            case .invalid, .unreadable, .unstoredPropertyType:
                return nil
            case let .namedPropertyMap(problem):
                switch problem {
                case .guidNotInStream, .numericNameWithoutGuid, .wPropIdxNotPosition:
                    return "2.4.7.1"
                case .stringNotInStream, .stringNotAligned, .oddStringLength:
                    return "2.4.7.4"
                case .partialRecord:
                    return "2.4.7.2, 2.4.7.3"
                case .invalidBucketCount, .duplicateName, .notInHashTable, .hashRecordWithoutEntry:
                    return "2.4.7.5"
                }
            case .invalidMapPage(.nonzeroPadding):
                return "2.2.2.7.2.1"
            case .invalidMapPage:
                return "2.2.2.7.1"
            case .wrongHeaderValue:
                return "2.2.2.5, 2.6.1.1.1"
            case .markedOpen:
                return "2.2.2.6"
            case .inFreeSpace:
                return "2.2.2.7.2"
            case .allocatedButUnused:
                return "2.6.1.1.3, 2.6.1.3.7"
            case .outOfOrder, .duplicate:
                if case .page = location {
                    return "2.2.2.7.7.1"
                }
                return "2.3.2"
            case .wrongLevel:
                return "2.2.2.7.7.1"
            case .pageBidDiffers:
                return "2.2.2.7.1"
            case .reservedBitSet:
                return "2.2.2.2"
            case .reachedTwice:
                return "2.2.2.7.7.2"
            case .afterEndOfFile:
                return "2.2.2.5"
            case .overlaps:
                return "2.2.2.7, 2.2.2.8"
            case .wrongReferenceCount, .unreferenced:
                return "2.2.2.7.7.3.1"
            case .missingBlock:
                return "2.2.2.7.7.3"
            case .wrongDataSize:
                return "2.2.2.8.3.2.1"
            case .missingParent:
                return "2.2.2.7.7.4.1"
            case .missingNode:
                return "2.7.1"
            case .missingSubnode:
                return "2.4.5.3, 2.4.6.1.3"
            case .unmappedNamedProperty:
                return "2.4.2.2, 2.4.7"
            case .missingProperty:
                return "2.4.3.1, 2.4.4.1.1, 2.4.5.1.1, 2.4.6.2.1"
            case .missingColumn, .wrongColumnType:
                if case let .node(nid) = location, nid.rawValue == 0x62B {
                    return nil
                }
                return "2.4.4.4.1, 2.4.4.5.1, 2.4.4.6.1, 2.4.8.6.2.1, 2.4.5.3.1, 2.4.6.1.1"
            case .unresolvedEntryId:
                return "2.4.3.2"
            case .wrongPropertyType:
                return "2.4.3.1, 2.4.4.1.1, 2.4.5.1.1, 2.4.6.2.1"
            case .notInTable, .rowWithoutObject, .rowDiffers:
                return "2.4.4.3"
            case .wrongCount:
                if case let .node(nid) = location, nid.type == .searchFolder {
                    return "2.4.4.1.1, 2.4.8.6.1"
                }
                return "2.4.4.1.1"
            case .wrongSearchDataSize, .invalidQueueHead:
                return "2.4.8.3, 2.4.8.4"
            case .invalidSudType:
                return "2.4.8.1.1"
            case .missingSearchObject:
                return "2.4.8.2.5"
            case .notInSearchActivityList, .searchActivityListNamesNoFolder:
                return "2.4.8.4.2"
            case let .notZero(field, _):
                switch field {
                case "nidParent":
                    return "2.2.2.7.7.4"
                case "bIdxLevels":
                    return "2.3.2.1"
                case "btkey", "NBTENTRY.dwNidExtended":
                    return "2.2.2.7.7.4"
                default:
                    return "2.3.4.1"
                }
            case .invalidPropertyType:
                return "2.3.3.3"
            case .wrongFreeCount, .invalidAllocation:
                return "2.3.1.5"
            case .misplacedPageMap:
                return "2.3.1.5, 2.6.2.1.3"
            case .notAnHid:
                return "2.3.1.1"
            case .wrongValueSize:
                return "2.3.3.3"
            case .emptyValueHnid:
                return "2.3.3.2"
            case let .invalidColumn(problem):
                switch problem {
                case .notSorted:
                    return "2.3.4.1"
                case .wrongType:
                    return "2.3.4.2, 2.4.4.4.1"
                case .wrongSize:
                    return "2.3.4.2, 2.3.4.4.2"
                default:
                    return "2.3.4.4.1"
                }
            case .wrongCebSize, .rowIdDiffers:
                return "2.3.4.4.1"
            case .rowReused, .rowPastMatrix, .rowNotIndexed:
                return "2.3.4.3"
            }
        }

        public var description: String {
            var s = location.description
            if let row = row {
                s += ", row \(row)"
            }
            if let property = property {
                s += ", property 0x\(String(property, radix: 16, uppercase: true).leftPad(4))"
            }
            s += ": \(kind)"
            if let section = section {
                s += " ([MS-PST] \(section))"
            }
            return s
        }
    }

    /// Every problem found, each once, in the order the check found them.
    public let problems: [Problem]

    /// Whether the check found nothing wrong.
    public var isValid: Bool {
        return problems.isEmpty
    }

    /// Checks the file at `url`. Throws only if its header can't be read.
    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        try self.init(data: data)
    }

    /// Checks a file. Throws only if its header can't be read.
    public init(data: Data) throws {
        var dataStream = DataStream(data)
        let nodeDatabase = try NodeDatabase(dataStream: &dataStream, checksIntegrity: true, recovers: true)
        self.init(nodeDatabase: nodeDatabase)
    }

    init(nodeDatabase: NodeDatabase) {
        let checker = Checker(nodeDatabase)
        checker.run()
        self.problems = checker.problems
    }
}

public extension PstFile {
    /// Checks the whole file: see `FileCheck`. The file is read again, in recovery, so that damage is listed
    /// rather than thrown.
    func check() -> FileCheck {
        var dataStream = nodeDatabase.dataStream
        guard (try? dataStream.seek(to: 0)) != nil, let recovering = try? NodeDatabase(dataStream: &dataStream, checksIntegrity: true, recovers: true) else {
            return FileCheck(problems: [FileCheck.Problem(.invalid(.offsetOutOfRange(offset: 0)), at: .header)])
        }
        return FileCheck(nodeDatabase: recovering)
    }
}

extension FileCheck {
    init(problems: [Problem]) {
        self.problems = problems
    }
}

private extension String {
    func leftPad(_ count: Int) -> String {
        return String(repeating: "0", count: max(0, count - self.count)) + self
    }
}

/// Reads a whole file and collects what's wrong with it.
private final class Checker {
    let ndb: NodeDatabase
    private(set) var problems: [FileCheck.Problem] = []
    private var seen = Set<FileCheck.Problem>()
    /// How many of the node database's recovery problems have been attributed to a location.
    private var attributed = 0

    /// Every NBT node, by NID.
    private var nodes: [UInt32: NodeEntry] = [:]
    /// Every BBT block, by BID without its reserved bit.
    private var blocks: [UInt64: BlockEntry] = [:]
    /// How many references to each block were found, by BID without its reserved bit.
    private var references: [UInt64: Int] = [:]
    /// The named property map, read once, or nil when it's missing or can't be read, which the map check reports.
    private lazy var namedPropertyMap: NamedPropertyMap? = nodes[NamedPropertyMap.nid.rawValue] == nil ? nil : try? NamedPropertyMap(ndb: ndb)

    init(_ ndb: NodeDatabase) {
        self.ndb = ndb
    }

    func run() {
        // What reading the header and the BTrees' root pages found.
        attribute(to: .header)
        checkHeader()
        checkBTrees()
        checkBlocks()
        checkAllocationMaps()
        checkNodes()
        checkReferenceCounts()
        checkMessaging()
    }

    // MARK: - Recording

    func add(_ kind: FileCheck.Kind, at location: FileCheck.Location, property: UInt16? = nil, row: Int? = nil) {
        let problem = FileCheck.Problem(kind, at: location, property: property, row: row)
        if seen.insert(problem).inserted {
            problems.append(problem)
        }
    }

    /// Lists the damage recovery has read past since last time, as being at `location`, unless the damage says
    /// where it is itself.
    func attribute(to location: FileCheck.Location, property: UInt16? = nil, row: Int? = nil) {
        let found = ndb.problems
        while attributed < found.count {
            let error = found[attributed].error
            if case .invalidPageMap = error {
                // checkAllocationMaps lists what's wrong with the page in detail.
                attributed += 1
                continue
            }
            if case .invalidNamedProperty = error {
                // checkNamedPropertyMap lists what's wrong with the map, entry by entry.
                attributed += 1
                continue
            }
            if let own = Checker.location(of: error, type: ndb.type) {
                add(.invalid(error), at: own)
            } else {
                add(.invalid(error), at: location, property: property, row: row)
            }
            attributed += 1
        }
    }

    /// Runs `body`, listing the damage it reads past, and what it throws, as being at `location`. Returns nil if
    /// it threw.
    @discardableResult
    func reading<T>(_ location: FileCheck.Location, property: UInt16? = nil, row: Int? = nil, _ body: () throws -> T) -> T? {
        defer { attribute(to: location, property: property, row: row) }
        do {
            return try body()
        } catch let error as PstReadError {
            attribute(to: location, property: property, row: row)
            add(.invalid(error), at: Checker.location(of: error, type: ndb.type) ?? location, property: property, row: row)
        } catch {
            attribute(to: location, property: property, row: row)
            add(.unreadable(String(describing: error)), at: location, property: property, row: row)
        }
        return nil
    }

    static func location(of error: PstReadError, type: PstFileType) -> FileCheck.Location? {
        switch error {
        case let .invalidPage(_, offset), let .invalidPageMap(offset):
            return .page(offset: offset)
        case let .invalidBlock(bid, _):
            return .block(BID(rawValue: bid, type: type))
        default:
            return nil
        }
    }

    func bid(_ raw: UInt64) -> BID {
        return BID(rawValue: raw, type: ndb.type)
    }

    // MARK: - BTrees

    /// Reads every page of the NBT and BBT, checking that keys are in order and within the range their parent
    /// gives them, and that no two entries have the same key ([MS-PST] 2.2.2.7.7.1).
    func checkHeader() {
        let header = ndb.header
        if header.dwReserved1 != 0 || header.dwReserved2 != 0 {
            add(.markedOpen(dwReserved1: header.dwReserved1, dwReserved2: header.dwReserved2), at: .header)
        }
    }

    func checkBTrees() {
        var pageRanges: [(offset: UInt64, end: UInt64)] = []
        for (root, ptype) in [(ndb.header.root.BREFNBT, PageType.nodeBTree), (ndb.header.root.BREFBBT, PageType.blockBTree)] {
            visitPage(root, ptype: ptype, lower: nil, upper: nil, parentLevel: nil, depth: 0, pageRanges: &pageRanges)
        }
        self.pageRanges = pageRanges
    }

    private var pageRanges: [(offset: UInt64, end: UInt64)] = []
    /// Every page's and block's space, by offset.
    private var usedRanges: [(offset: UInt64, end: UInt64)] = []

    private var visitedPages = Set<UInt64>()

    private func visitPage(_ ref: BREF, ptype: PageType, lower: UInt64?, upper: UInt64?, parentLevel: UInt8?, depth: Int, pageRanges: inout [(offset: UInt64, end: UInt64)]) {
        let location = FileCheck.Location.page(offset: ref.ib.rawValue)
        guard depth < 8 else {
            add(.invalid(.bTreeTooDeep), at: location)
            return
        }
        guard visitedPages.insert(ref.ib.rawValue).inserted else {
            add(.reachedTwice, at: location)
            return
        }
        // Offsets come from the file, so the arithmetic on them saturates rather than overflowing.
        let pageEnd = ref.ib.rawValue.addingReportingOverflow(UInt64(ndb.type.pageSize))
        let end = pageEnd.overflow ? UInt64.max : pageEnd.partialValue
        if end > ndb.header.root.ibFileEof.rawValue {
            add(.afterEndOfFile(end: end), at: location)
        }
        pageRanges.append((ref.ib.rawValue, end))
        guard let page = reading(location, { try ndb.page(offset: ref.ib, bid: ref.bid, ptype: ptype) }) else {
            return
        }
        if let parentLevel = parentLevel, Int(page.page.cLevel) + 1 != Int(parentLevel) {
            add(.wrongLevel(level: page.page.cLevel, parentLevel: parentLevel), at: location)
        }
        if page.page.pageTrailer.bid.rawValue != ref.bid.rawValue {
            add(.pageBidDiffers(inTrailer: page.page.pageTrailer.bid.rawValue, inReference: ref.bid.rawValue), at: location)
        }

        let keys: [UInt64]
        switch page.entries {
        case let .intermediate(entries):
            keys = entries.map(\.btkey)
        case let .nodes(entries):
            keys = entries.map { UInt64($0.nid.rawValue) }
        case let .blocks(entries):
            keys = entries.map { $0.BREF.bid.rawValue & ~1 }
        }
        var previous: UInt64? = nil
        for key in keys {
            if let previous = previous, key == previous {
                add(.duplicate(key: key), at: location)
            } else if let previous = previous, key < previous {
                add(.outOfOrder(key: key), at: location)
            } else if let lower = lower, key < lower {
                add(.outOfOrder(key: key), at: location)
            } else if let upper = upper, key >= upper {
                add(.outOfOrder(key: key), at: location)
            }
            previous = key
        }

        switch page.entries {
        case let .intermediate(entries):
            for (i, entry) in entries.enumerated() {
                // [MS-PST] 2.2.2.7.7.4: an NBT key is a 4-byte NID, extended to 8 bytes in a Unicode file.
                if ptype == .nodeBTree, entry.btkey >> 32 != 0 {
                    add(.notZero(field: "btkey", value: UInt32(truncatingIfNeeded: entry.btkey >> 32)), at: location)
                }
                let next = i + 1 < entries.count ? entries[i + 1].btkey : upper
                visitPage(entry.BREF, ptype: ptype, lower: entry.btkey, upper: next, parentLevel: page.page.cLevel, depth: depth + 1, pageRanges: &pageRanges)
            }
        case let .nodes(entries):
            for entry in entries {
                nodes[entry.nid.rawValue] = NodeEntry(Node(entry: entry))
                for (field, bid) in [("NBTENTRY.bidData", entry.bidData), ("NBTENTRY.bidSub", entry.bidSub)] where bid.rawValue & 1 != 0 {
                    add(.reservedBitSet(field: field, bid: bid.rawValue), at: .node(entry.nid))
                }
                // [MS-PST] 2.2.2.7.7.4: in a Unicode file the NID is extended to 8 bytes. MS-PST also says dwPadding
                // MUST be 0, but Outlook leaves other values there, in NBT and BBT entries, so it isn't checked.
                if let extended = entry.dwNidExtended, extended != 0 {
                    add(.notZero(field: "NBTENTRY.dwNidExtended", value: extended), at: location)
                }
            }
        case let .blocks(entries):
            for entry in entries {
                let block = BlockEntry(Block(entry: entry))
                blocks[entry.BREF.bid.rawValue & ~1] = block
                if entry.BREF.bid.rawValue & 1 != 0 {
                    add(.reservedBitSet(field: "BBTENTRY.bid", bid: entry.BREF.bid.rawValue), at: .block(block.bid))
                }
            }
        }
    }

    // MARK: - Blocks

    /// Checks every block's trailer and place in the file, and counts the references internal blocks make.
    func checkBlocks() {
        let alignment = UInt64(ndb.type.blockAlignment)
        let trailerSize = UInt64(ndb.type.blockTrailerSize)
        let endOfFile = ndb.header.root.ibFileEof.rawValue
        var ranges = pageRanges.map { (offset: $0.offset, end: $0.end) }

        for block in blocks.values.sorted(by: { $0.offset < $1.offset }) {
            let location = FileCheck.Location.block(block.bid)
            let stored = (UInt64(block.size) + trailerSize + alignment - 1) / alignment * alignment
            let sum = block.offset.addingReportingOverflow(stored)
            let end = sum.overflow ? UInt64.max : sum.partialValue
            ranges.append((block.offset, end))
            if end > endOfFile {
                add(.afterEndOfFile(end: end), at: location)
                continue
            }
            reading(location) { try ndb.checkTrailer(of: block) }
            if let trailer = try? ndb.trailer(of: block), trailer.bid.rawValue & 1 != 0 {
                add(.reservedBitSet(field: "BLOCKTRAILER.bid", bid: trailer.bid.rawValue), at: location)
            }
            guard block.isInternal else {
                continue
            }

            // [MS-PST] 2.2.2.7.7.3.1: XBLOCKs, XXBLOCKs, SLBLOCKs and SIBLOCKs hold references to the blocks they
            // list.
            guard let data = reading(location, { Data(try ndb.data(of: block)) }), data.count >= 2 else {
                continue
            }
            var stream = DataStream(data)
            let referred: [BID]? = reading(location) {
                switch (data[0], data[1]) {
                case (0x01, 0x01):
                    return try XBLOCK(dataStream: &stream, type: ndb.type).rgbid
                case (0x01, _):
                    return try XXBLOCK(dataStream: &stream, type: ndb.type).rgbid
                case (0x02, 0x00):
                    return try SLBLOCK(dataStream: &stream, type: ndb.type).rgentries.flatMap { [$0.bidData, $0.bidSub] }
                case (0x02, _):
                    return try SIBLOCK(dataStream: &stream, type: ndb.type).rgentries.map(\.bid)
                default:
                    throw PstReadError.invalidBtype(btype: data[0])
                }
            }
            for bid in referred ?? [] {
                refer(to: bid, from: location)
            }
        }

        // Pages and blocks mustn't overlap one another.
        ranges.sort { $0.offset < $1.offset }
        usedRanges = ranges
        var furthest: (offset: UInt64, end: UInt64)? = nil
        for range in ranges {
            if let furthest = furthest, range.offset < furthest.end {
                add(.overlaps(offset: furthest.offset), at: locationOfRange(at: range.offset))
            }
            if furthest == nil || range.end > furthest!.end {
                furthest = range
            }
        }
    }

    // MARK: - Allocation maps

    /// [MS-PST] 2.2.2.7.1–2.2.2.7.5: each map page's trailer; that the header's ibAMapLast and cbAMapFree describe the
    /// AMaps; and, when the header says the AMaps are valid, that they mark every page and block allocated and nothing
    /// else. A file Outlook closed in the middle of a write says its AMaps aren't valid, and read-only readers MAY
    /// ignore them ([MS-PST] 2.6.1.3.7), so their contents aren't checked then.
    func checkAllocationMaps() {
        guard let maps = reading(.header, { try ndb.allocationMaps() }) else {
            return
        }
        let mapPages = maps.allocationMaps.map(\.page) + maps.pageMaps + maps.freeMaps
        for page in mapPages {
            let location = FileCheck.Location.page(offset: page.offset)
            if page.ptype != page.expectedType.rawValue || page.ptypeRepeat != page.expectedType.rawValue {
                add(.invalidMapPage(.wrongType(ptype: page.ptype, ptypeRepeat: page.ptypeRepeat)), at: location)
            }
            if page.wSig != 0 {
                add(.invalidMapPage(.wrongSignature(wSig: page.wSig)), at: location)
            }
            if page.bid != page.offset {
                add(.invalidMapPage(.wrongBid(bid: page.bid)), at: location)
            }
            if !page.crcMatches {
                add(.invalidMapPage(.wrongCRC), at: location)
            }
            if let dwPadding = page.dwPadding, dwPadding != 0 {
                add(.invalidMapPage(.nonzeroPadding(dwPadding: dwPadding)), at: location)
            }
        }

        let root = ndb.header.root
        if let last = maps.allocationMaps.last, root.ibAMapLast.rawValue != last.page.offset {
            add(.wrongHeaderValue(field: "ibAMapLast", stored: root.ibAMapLast.rawValue, expected: last.page.offset), at: .header)
        }
        guard maps.areValid, let first = maps.allocationMaps.first else {
            return
        }
        let unitSize = UInt64(first.unitSize)
        let free = maps.allocationMaps.reduce(0) { $0 + UInt64($1.freeUnits) } * unitSize
        if root.cbAMapFree != free {
            add(.wrongHeaderValue(field: "cbAMapFree", stored: root.cbAMapFree, expected: free), at: .header)
        }

        // Everything that uses space: pages, blocks and the map pages themselves.
        let pageSize = UInt64(ndb.type.pageSize)
        var used = usedRanges
        used += mapPages.map { (offset: $0.offset, end: $0.offset + pageSize) }
        for range in used where range.offset >= first.section.lowerBound && range.end <= root.ibFileEof.rawValue {
            let allocation = maps.allocation(of: range.offset ..< range.end)
            if allocation == .free || allocation == .partlyAllocated {
                add(.inFreeSpace, at: mapPages.contains { $0.offset == range.offset } ? .page(offset: range.offset) : locationOfRange(at: range.offset))
            }
        }

        // Allocated units nothing uses, in runs.
        used.sort { $0.offset < $1.offset }
        let endOfFile = min(root.ibFileEof.rawValue, UInt64(ndb.dataStream.count))
        var next = 0
        var unit = first.section.lowerBound
        // [MS-PST] 2.2.2.7.3: pages are reserved from the AMap eight at a time, and the PMap marks the ones not yet
        // used with a 0 bit. Those are allocated in the AMap but unused, as they should be.
        let pageMapSpan = 8 * UInt64(first.section.count)
        func isReservedPage(_ offset: UInt64) -> Bool {
            let index = Int((offset - first.section.lowerBound) / pageMapSpan)
            guard index < maps.pageMaps.count else {
                return false
            }
            let pageMap = maps.pageMaps[index]
            let start = first.section.lowerBound + UInt64(index) * pageMapSpan
            return !pageMap.isSet(Int((offset - start) / pageSize))
        }
        for map in maps.allocationMaps {
            var unused: UInt64 = 0
            var runs = 0
            var firstOffset: UInt64? = nil
            var inRun = false
            unit = map.section.lowerBound
            while unit < min(map.section.upperBound, endOfFile) {
                while next < used.count && used[next].end <= unit {
                    next += 1
                }
                let isUsed = next < used.count && used[next].offset <= unit
                if map.isAllocated(unit) && !isUsed && !isReservedPage(unit) {
                    unused += unitSize
                    if !inRun {
                        runs += 1
                        firstOffset = firstOffset ?? unit
                    }
                    inRun = true
                } else {
                    inRun = false
                }
                unit += unitSize
            }
            if let firstOffset = firstOffset {
                add(.allocatedButUnused(size: unused, runs: runs, firstOffset: firstOffset), at: .page(offset: map.page.offset))
            }
        }
    }

    private func locationOfRange(at offset: UInt64) -> FileCheck.Location {
        if let block = blocks.values.first(where: { $0.offset == offset }) {
            return .block(block.bid)
        }
        return .page(offset: offset)
    }

    func refer(to bid: BID, from location: FileCheck.Location) {
        guard bid.rawValue != 0 else {
            return
        }
        let key = bid.rawValue & ~1
        references[key, default: 0] += 1
        if blocks[key] == nil {
            add(.missingBlock(bid), at: location)
        }
    }

    /// [MS-PST] 2.2.2.7.7.3.1: a block's reference count is one for its BBT entry and one for each reference.
    func checkReferenceCounts() {
        for block in blocks.values.sorted(by: { $0.bid.rawValue < $1.bid.rawValue }) {
            let count = references[block.bid.rawValue & ~1] ?? 0
            if count == 0 {
                add(.unreferenced, at: .block(block.bid))
            } else if Int(block.referenceCount) != 1 + count {
                add(.wrongReferenceCount(stored: block.referenceCount, expected: 1 + count), at: .block(block.bid))
            }
        }
    }

    // MARK: - Nodes

    /// Checks every node's data tree and subnodes, and reads every PC and TC.
    func checkNodes() {
        for node in nodes.values.sorted(by: { $0.nid.rawValue < $1.nid.rawValue }) {
            let location = FileCheck.Location.node(node.nid)
            refer(to: node.dataBid, from: location)
            if let subnodeBid = node.subnodeBid {
                refer(to: subnodeBid, from: location)
            }
            checkDataTree(node.dataBid, at: location)

            // A folder's or message's parent must be a folder ([MS-PST] 2.2.2.7.7.4.1).
            switch node.nid.type {
            case .normalFolder, .searchFolder, .normalMessage, .assocMessage:
                let parent = node.parentNid ?? NID(rawValue: 0)
                if let parentNode = nodes[parent.rawValue], parentNode.nid.type == .normalFolder {
                    break
                }
                add(.missingParent(parent), at: location)
            default:
                // A queue's nidParent is the byte offset of its head, which checkSearchNodes checks
                // ([MS-PST] 2.4.8.3).
                if let parent = node.parentNid, parent.rawValue != 0, !Checker.isQueue(node.nid) {
                    add(.notZero(field: "nidParent", value: parent.rawValue), at: location)
                }
            }

            var subnodes: SubnodeTree? = nil
            if node.subnodeBid != nil {
                subnodes = reading(location) { try ndb.subnodes(of: node) }.flatMap { $0 }
            }
            readContext(node.nid, kind: contextKind(of: node.nid, dataBid: node.dataBid), in: nil, at: location)
            if let subnodes = subnodes, let subnodeBid = node.subnodeBid {
                checkSubnodes(subnodes, of: node.nid, inMessage: node.nid.type == .normalMessage || node.nid.type == .assocMessage, path: [subnodeBid.rawValue & ~1])
            }
        }
    }

    /// Checks each subnode's data tree and subnodes. In a message's subnode tree, and its attachments' and
    /// embedded messages', subnodes' NID types say which are PCs and TCs ([MS-PST] 2.4.5, 2.4.6), and those are
    /// read. Elsewhere, such as in a contents table index, they don't, so subnodes are only checked as data.
    ///
    /// `path` is the root blocks of the subnode BTrees above, so that a subnode BTree that holds itself, directly or
    /// further down, is listed rather than read forever.
    func checkSubnodes(_ subnodes: SubnodeTree, of owner: NID, inMessage: Bool, path: Set<UInt64>) {
        for subnode in subnodes.entries {
            let location = FileCheck.Location.subnode(subnode.nid, of: owner)
            checkDataTree(subnode.dataBid, at: location)
            if inMessage {
                readContext(subnode.nid, kind: contextKind(of: subnode.nid, dataBid: subnode.dataBid), in: subnodes, at: location)
            }
            guard let subnodeBid = subnode.subnodeBid else {
                continue
            }
            guard !path.contains(subnodeBid.rawValue & ~1) else {
                add(.reachedTwice, at: location)
                continue
            }
            if let nested = reading(location, { try ndb.subnodes(of: subnode) }).flatMap({ $0 }) {
                checkSubnodes(nested, of: owner, inMessage: inMessage, path: path.union([subnodeBid.rawValue & ~1]))
            }
        }
    }

    /// Checks a data tree's blocks are there and that its `lcbTotal` is the size of its data.
    func checkDataTree(_ bid: BID, at location: FileCheck.Location) {
        guard bid.rawValue != 0, blocks[bid.rawValue & ~1] != nil else {
            return
        }
        guard let tree = reading(location, { try ndb.dataTree(bid) }) else {
            return
        }
        if let lcbTotal = tree.lcbTotal {
            let actual = tree.dataBlocks.reduce(0) { $0 + $1.inflatedSize }
            if Int(lcbTotal) != actual {
                add(.wrongDataSize(lcbTotal: lcbTotal, actual: actual), at: location)
            }
        }
    }

    enum ContextKind {
        case propertyContext
        case tableContext
        /// A heap whose client signature MS-PST reserves ([MS-PST] 2.3.1.2), such as Outlook 2007's at NID 0xC01.
        case heap(BID)
        case none
    }

    /// Whether a node holds a PC or a TC: from its NID's type, or for internal nodes, from its heap's signature.
    func contextKind(of nid: NID, dataBid: BID) -> ContextKind {
        switch nid.type {
        case .normalFolder, .searchFolder, .normalMessage, .assocMessage, .attachment, .searchCriteriaObject:
            // [MS-PST] 2.4.8.6.4: a search criteria object is a PC.
            return .propertyContext
        case .hierarchyTable, .contentsTable, .assocContentsTable, .searchContentsTable, .receiveFolderTable,
             .outgoingQueueTable, .attachmentTable, .recipientTable:
            return .tableContext
        case .internal where nid.rawValue == NID.SpecialInternal.messageStore.rawValue || nid.rawValue == 0x61:
            // [MS-PST] 2.4.1: the message store and the named property map are PCs.
            return .propertyContext
        case .unknown where Checker.outlookTableColumns[nid.rawValue] != nil && dataBid.rawValue != 0:
            // The tables Outlook 2007's and later MSPST32 write in nodes of NID types MS-PST doesn't define are read
            // as tables, so that a heap whose header can't be read is reported.
            return .tableContext
        case .internal where nid.rawValue == 0xC01 && dataBid.rawValue != 0:
            // Node 0xC01 is the heap Outlook 2007's and later MSPST32 write, checked by checkNode0xC01.
            return .heap(dataBid)
        case .internal, .unknown:
            // An internal node, or one of a type MS-PST 2.2.2.1 doesn't define, such as the ones Outlook 2007 writes
            // with types 0x16, 0x17 and 0x18, is read as the context its heap's bClientSig names. Outlook 2007's
            // MSPST32 reads those nodes as it logs on, and refuses the file when they can't be read.
            guard dataBid.rawValue != 0 else {
                return .none
            }
            guard let heap = try? Heap(ndb, dataBid: dataBid) else {
                // [MS-PST] 2.3.1.2: a heap's first block starts with bSig 0xEC. A heap whose header can't be read is
                // checked as a heap, so that the error is reported.
                let first = try? ndb.readBlocksWithSources(dataBid: dataBid).first?.bytes
                return first.flatMap { $0.count > 2 && $0[2] == 0xEC ? ContextKind.heap(dataBid) : nil } ?? .none
            }
            switch heap.clientSignature {
            case .some(.pc):
                return .propertyContext
            case .some(.tc), .some(.ac):
                return .tableContext
            default:
                return .heap(dataBid)
            }
        default:
            return .none
        }
    }

    /// Reads a PC and every one of its properties, or a TC and every cell of every row, or checks another heap.
    func readContext(_ nid: NID, kind: ContextKind, in subnodes: SubnodeTree?, at location: FileCheck.Location) {
        switch kind {
        case let .heap(dataBid):
            guard let heap = reading(location, { try Heap(ndb, dataBid: dataBid) }) else {
                return
            }
            checkHeap(heap, at: location)
            if nid.rawValue == 0xC01 {
                checkNode0xC01(heap, at: location)
            }
        case .propertyContext:
            guard let context = reading(location, { try PropertyContext.read(ndb, nid: nid, in: subnodes) }) else {
                return
            }
            if let error = context.subnodesError as? PstReadError {
                add(.invalid(error), at: Checker.location(of: error, type: ndb.type) ?? location)
            }
            checkHeap(context.heap, at: location)
            if let userRoot = context.heap.userRoot {
                checkBTH(header: userRoot, keys: context.storedKeys.map { UInt32($0) }, in: context.heap, at: location)
            }
            checkValueSizes(context, at: location)
            checkNamedPropertyIds(context.records.map(\.wPropId), at: location)
            readProperties(context.properties, at: location)
        case .tableContext:
            guard let table = reading(location, { try TableContext(ndb, nid: nid, in: subnodes) }) else {
                return
            }
            checkHeap(table.heap, at: location)
            checkColumns(table.tcInfo, at: location)
            checkRequiredColumns(table.columns.map(\.tag), of: nid, at: location)
            if subnodes == nil, let required = Checker.outlookTableColumns[nid.rawValue] {
                checkColumns(table.columns.map(\.tag), required, at: location)
            }
            if nid == NID(rawValue: 0x62B) && subnodes == nil {
                checkReceiveFolderTableColumns(table.columns.map(\.tag), at: location)
            }
            let rowIndex = reading(location, { try table.rowIndex() })
            if let rowIndex = rowIndex {
                checkBTH(header: table.tcInfo.hidRowIndex, keys: rowIndex.map(\.dwRowID.rawValue), in: table.heap, at: location)
            }
            guard let rows = reading(location, { try table.rows() }) else {
                return
            }
            if let rowIndex = rowIndex {
                checkRowIndex(rowIndex, of: rows, at: location)
            }
            let hasRowIdColumn = table.columns.contains { $0.tag.id == 0x67F2 }
            if nid == NID(rawValue: 0x62B) && subnodes == nil && !ndb.isOst {
                // MSPST32 refuses a PST whose receive folder table has a row without a message class.
                let messageClass: UInt32 = ndb.type == .ansi ? 0x001A001E : 0x001A001F
                for row in rows where !row.properties.hasProperty(id: 0x001A) {
                    add(.invalid(.missingCell(nid: nid.rawValue, row: row.position, tag: messageClass)), at: location, row: row.position)
                }
            }
            var valued = Set<UInt16>()
            for row in rows {
                valued.formUnion(row.properties.propertyIds)
                if !row.hasLtpRowId, hasRowIdColumn {
                    // [MS-PST] 2.3.4.4.1: the row names its object in its PidTagLtpRowId cell. Without it, MSPST32
                    // leaves the row out, as PstReader does unless it's recovering.
                    add(.invalid(.missingRowID(dwRowID: row.nid.rawValue)), at: location, row: row.position)
                }
                readProperties(row.properties, at: location, row: row.position)
            }
            // Outlook leaves a contents table column for a named property ID its map doesn't have, with no value in
            // any row, as in Outlook98Backup.pst and the EDRM Enron sample. So a column is checked only if a row has a
            // value in it.
            checkNamedPropertyIds(table.columns.map(\.tag.id).filter(valued.contains), at: location)
        case .none:
            break
        }
    }

    /// The columns a table must have, by the NID type of its node, with their types: those its section of
    /// [MS-PST] lists that every version of Outlook writes. A string's type is PtypString, which stands for the
    /// file's string type. Hierarchy tables from Outlook 97 to 2002 lack PidTagContainerClass (0x3613),
    /// PidTagPstHiddenCount and PidTagPstHiddenUnread (0x6635, 0x6636) and the replication columns (0x0E30, 0x0E33,
    /// 0x0E34, 0x0E38); their contents tables lack 0x0039, 0x0070, 0x0071, 0x1097, 0x3008, 0x65C6 and the
    /// replication columns 0x0E30, 0x0E33, 0x0E34, 0x0E38, 0x0E3C and 0x0E3D. Search contents tables from Outlook 97
    /// to 2003 lack PidTagExchangeRemoteHeader (0x0E2A) and PidTagLastModificationTime (0x3008).
    /// The columns of the tables Outlook 2007's and later MSPST32 write in nodes 0x6B6, 0x6D7 and 0x6F8, whose NID
    /// types MS-PST 2.2.2.1 doesn't define. Every file Outlook writes has them, and Outlook 2010's Inbox Repair Tool
    /// reports a missing one. A string's type is PtypString, which stands for the file's string type.
    static let outlookTableColumns: [UInt32: KeyValuePairs<UInt16, UInt16>] = [
        0x6B6: [0x0E33: 0x0014, 0x0E37: 0x0102, 0x0E38: 0x0003, 0x67F2: 0x0003, 0x67F3: 0x0003],
        0x6D7: [0x001A: 0x001F, 0x0E30: 0x0102, 0x0E31: 0x0102, 0x0E33: 0x0014, 0x0E34: 0x0102, 0x0E38: 0x0003,
                0x0E3E: 0x0102, 0x67F2: 0x0003, 0x67F3: 0x0003],
        0x6F8: [0x0E33: 0x0014, 0x3007: 0x0040, 0x67F2: 0x0003, 0x67F3: 0x0003],
    ]

    static let requiredColumns: [NIDType: KeyValuePairs<UInt16, UInt16>] = {
        let int32: UInt16 = 0x0003, boolean: UInt16 = 0x000B, string: UInt16 = 0x001F, time: UInt16 = 0x0040, binary: UInt16 = 0x0102
        return [
            // [MS-PST] 2.4.4.4.1
            .hierarchyTable: [0x3001: string, 0x3602: int32, 0x3603: int32, 0x360A: boolean, 0x67F2: int32, 0x67F3: int32],
            // [MS-PST] 2.4.4.5.1
            .contentsTable: [0x0017: int32, 0x001A: string, 0x0036: int32, 0x0037: string, 0x0042: string, 0x0057: boolean,
                             0x0058: boolean, 0x0E03: string, 0x0E04: string, 0x0E06: time, 0x0E07: int32, 0x0E08: int32,
                             0x0E17: int32, 0x67F2: int32, 0x67F3: int32],
            // [MS-PST] 2.4.4.6.1
            .assocContentsTable: [0x001A: string, 0x0E07: int32, 0x0E17: int32, 0x3001: string, 0x67F2: int32, 0x67F3: int32,
                                  0x6800: string, 0x6803: boolean, 0x6805: 0x1003, 0x7003: int32, 0x7004: binary,
                                  0x7005: binary, 0x7006: string, 0x7007: int32],
            // [MS-PST] 2.4.8.6.2.1
            .searchContentsTable: [0x0017: int32, 0x001A: string, 0x0036: int32, 0x0037: string, 0x0042: string,
                                   0x0057: boolean, 0x0E03: string, 0x0E04: string, 0x0E05: string, 0x0E06: time,
                                   0x0E07: int32, 0x0E08: int32, 0x0E17: int32, 0x67F1: int32, 0x67F2: int32, 0x67F3: int32],
            // [MS-PST] 2.4.5.3.1
            .recipientTable: [0x0E0F: boolean, 0x0FF9: binary, 0x0FFE: int32, 0x0FFF: binary, 0x3001: string, 0x3002: string,
                              0x3003: string, 0x300B: binary, 0x3900: int32, 0x39FF: string, 0x3A40: boolean, 0x67F2: int32,
                              0x67F3: int32],
            // [MS-PST] 2.4.6.1.1
            .attachmentTable: [0x0E20: int32, 0x3704: string, 0x3705: int32, 0x370B: int32, 0x67F2: int32, 0x67F3: int32],
        ]
    }()

    /// MSPST32 refuses a PST whose receive folder table (NID 0x62B) doesn't have PidTagMessageClass, as the file's
    /// string type, and the column 0x66050003. MS-PST lists the columns of the receive folder table, but doesn't
    /// require them.
    func checkReceiveFolderTableColumns(_ tags: [PropertyTag], at location: FileCheck.Location) {
        guard !ndb.isOst else {
            return
        }
        checkColumns(tags, [0x001A: 0x001F, 0x6605: 0x0003], at: location)
    }

    func checkRequiredColumns(_ tags: [PropertyTag], of nid: NID, at location: FileCheck.Location) {
        guard let required = Checker.requiredColumns[nid.type] else {
            return
        }
        checkColumns(tags, required, at: location)
    }

    /// Reports each of `required`'s columns that `tags` lacks, or has with another type. PtypString stands for
    /// the file's string type.
    func checkColumns(_ tags: [PropertyTag], _ required: KeyValuePairs<UInt16, UInt16>, at location: FileCheck.Location) {
        for (id, type) in required {
            let expected = type == 0x001F && ndb.type == .ansi ? 0x001E : type
            guard let column = tags.first(where: { $0.id == id }) else {
                add(.missingColumn, at: location, property: id)
                continue
            }
            if column.rawType != expected {
                add(.wrongColumnType(expected: expected, actual: column.rawType), at: location, property: id)
            }
        }
    }

    /// [MS-PST] 2.4.2.2, 2.4.7: a property ID of 0x8000 or more is a named property's, which the named property map
    /// names by the entry at its index from 0x8000. MsgReader checks the same in a .msg file's named property mapping.
    func checkNamedPropertyIds(_ ids: [UInt16], at location: FileCheck.Location) {
        guard let map = namedPropertyMap else {
            return
        }
        for id in ids where id >= 0x8000 && map.entry(for: id) == nil {
            add(.unmappedNamedProperty, at: location, property: id)
        }
    }

    /// [MS-PST] 2.3.1.5: cFree counts the freed allocations, which keep their slot in rgibAlloc with length 0
    /// ([MS-PST] 2.6.2.1.3).
    func checkHeap(_ heap: Heap, at location: FileCheck.Location) {
        for block in heap.blocks {
            let pageMap = block.pageMap
            let freed = zip(pageMap.rgibAlloc, pageMap.rgibAlloc.dropFirst()).filter { $0 == $1 }.count
            if Int(pageMap.cFree) != freed {
                add(.wrongFreeCount(cFree: pageMap.cFree, freed: freed), at: location)
            }
            // [MS-PST] 2.3.1.5: allocation n runs from rgibAlloc[n] to rgibAlloc[n + 1].
            for index in 0..<max(pageMap.rgibAlloc.count - 1, 0) {
                if pageMap.rgibAlloc[index] > pageMap.rgibAlloc[index + 1] || Int(pageMap.rgibAlloc[index + 1]) > block.buffer.count {
                    add(.invalidAllocation(index: index + 1), at: location)
                    break
                }
            }
            // [MS-PST] 2.6.2.1.3: the allocations are tightly packed, with the page map after them at an even offset.
            if let end = pageMap.rgibAlloc.last, (UInt32(end) + 1) & ~1 != block.ibHnpm {
                add(.misplacedPageMap(ibHnpm: block.ibHnpm, allocationsEnd: end), at: location)
            }
        }
        // [MS-PST] 2.3.1.2: hidUserRoot is an HID that points to the heap's user root. [MS-PST] 2.3.1.1: an HID's
        // hidIndex is 1-based, so only an HID of 0, which names nothing, has a hidIndex of 0.
        if let userRoot = heap.userRoot {
            requireHid(userRoot, "hidUserRoot", at: location)
            if userRoot.hidType == .hid, userRoot.hidIndex != 0 || userRoot.hidBlockIndex != 0 {
                do {
                    _ = try heap.data(userRoot)
                } catch {
                    add(.invalid(error as? PstReadError ?? .invalidHid(hidBlockIndex: userRoot.hidBlockIndex, hidIndex: userRoot.hidIndex)), at: location)
                }
            }
        }
    }

    /// Node 0xC01, which Outlook 2007's and later MSPST32 add to every file, is a heap with the client signature 0x9C,
    /// which MS-PST 2.3.1.2 reserves. Its user root is a 4-byte HID that names a BTH with 16-byte keys and 4-byte
    /// data, empty in a file Outlook 2010 wrote. Every file Outlook writes has it so. Outlook 2007's MSPST32 refuses
    /// a file whose node 0xC01 has no user root, and Outlook 2010's Inbox Repair Tool stops its scan when the HID or
    /// the BTH is damaged.
    func checkNode0xC01(_ heap: Heap, at location: FileCheck.Location) {
        if let signature = heap.blocks.first?.bClientSig, signature != .reserved3 {
            add(.wrongHeaderValue(field: "bClientSig", stored: UInt64(signature.rawValue), expected: 0x9C), at: location)
            return
        }
        guard let userRoot = heap.userRoot, userRoot.hidType == .hid else {
            return
        }
        if userRoot.hidIndex == 0 && userRoot.hidBlockIndex == 0 {
            add(.invalid(.invalidHid(hidBlockIndex: 0, hidIndex: 0)), at: location)
            return
        }
        // checkHeap reports a user root that names no allocation.
        guard let root = try? heap.data(userRoot) else {
            return
        }
        guard root.count == 4 else {
            add(.wrongValueSize(expected: 4, actual: root.count), at: location)
            return
        }
        var stream = DataStream(root)
        guard let wValue1: UInt16 = try? stream.read(endianess: .littleEndian),
              let wValue2: UInt16 = try? stream.read(endianess: .littleEndian),
              let header = reading(location, { try HID(wValue1: wValue1, wValue2: wValue2, type: ndb.type) }) else {
            return
        }
        requireHid(header, "BTH header", at: location)
        guard header.hidType == .hid,
              reading(location, { try BTreeOnHeap<Node0xC01Record>(heapOnNode: heap, hid: header, type: ndb.type) }) != nil else {
            return
        }
        checkBTH(header: header, keys: [], in: heap, at: location)
    }

    /// [MS-PST] 2.3.1.1: an HID's hidType MUST be 0.
    func requireHid(_ hid: HID, _ field: String, at location: FileCheck.Location) {
        if hid.hidType != .hid {
            add(.notAnHid(field: field, hidType: hid.hidType.rawValue), at: location)
        }
    }

    /// [MS-PST] 2.3.2: a BTH's hidRoot is an HID, or zero when it's empty, and its records are in ascending order
    /// of key, as a B-tree's are.
    /// [MS-PST] 2.3.4.3 and 2.3.4.4.1: each row of the row matrix has one row index entry, whose dwRowID is the row's
    /// PidTagLtpRowId. A problem with an entry is reported with the entry's place in the row index as its row.
    func checkRowIndex(_ rowIndex: [TCROWID], of rows: TableContext.Rows, at location: FileCheck.Location) {
        var byPosition: [Int: TableContext.TableRow] = [:]
        for row in rows {
            byPosition[row.position] = row
        }
        var indexed = Set<Int>()
        for (place, entry) in rowIndex.enumerated() {
            let position = Int(entry.dwRowIndex)
            guard let row = byPosition[position] else {
                add(.rowPastMatrix(dwRowIndex: entry.dwRowIndex), at: location, row: place)
                continue
            }
            if !indexed.insert(position).inserted {
                add(.rowReused(dwRowIndex: entry.dwRowIndex), at: location, row: place)
            }
            if row.hasLtpRowId, row.nid.rawValue != entry.dwRowID.rawValue {
                add(.rowIdDiffers(inIndex: entry.dwRowID.rawValue, inRow: row.nid.rawValue), at: location, row: place)
            }
        }
        for row in rows where !indexed.contains(row.position) {
            add(.rowNotIndexed, at: location, row: row.position)
        }
    }

    func checkBTH(header hid: HID, keys: [UInt32], in heap: Heap, at location: FileCheck.Location) {
        if let data = try? heap.data(hid) {
            var stream = DataStream(data)
            if let header = try? BTHHEADER(dataStream: &stream, type: ndb.type) {
                if header.hidRoot.wValue1 != 0 || header.hidRoot.wValue2 != 0 {
                    requireHid(header.hidRoot, "hidRoot", at: location)
                } else if header.bIdxLevels != 0 {
                    add(.notZero(field: "bIdxLevels", value: UInt32(header.bIdxLevels)), at: location)
                }
            }
        }
        for index in keys.indices.dropFirst() where keys[index] <= keys[index - 1] {
            add(keys[index] == keys[index - 1] ? .duplicate(key: UInt64(keys[index])) : .outOfOrder(key: UInt64(keys[index])), at: location)
        }
    }

    /// The size of a fixed-size property type's values, or nil for a variable-size type.
    static func fixedSize(of type: PropertyType) -> Int? {
        switch type {
        case .boolean:
            return 1
        case .integer16:
            return 2
        case .integer32, .floating32, .errorCode:
            return 4
        case .integer64, .floating64, .currency, .floatingTime, .time:
            return 8
        case .guid:
            return 16
        default:
            return nil
        }
    }

    /// [MS-PST] 2.3.3.3: a PC stores a fixed-size value of more than 4 bytes in a heap allocation of its size.
    func checkValueSizes(_ context: PropertyContext, at location: FileCheck.Location) {
        for record in context.records where record.wPropType == .unknown {
            add(.invalidPropertyType(record.rawPropType), at: location, property: record.wPropId)
        }
        for record in context.records where record.wPropType == .unspecified || record.wPropType == .null || record.wPropType == .errorCode {
            add(.unstoredPropertyType(record.rawPropType), at: location, property: record.wPropId)
        }
        for record in context.records where record.dwValueHnid.rawValue != 0 && record.dwValueHnid.isEmpty
            && ![.unknown, .unspecified, .null].contains(record.wPropType) && Checker.fixedSize(of: record.wPropType) ?? 5 > 4 {
            add(.emptyValueHnid(record.dwValueHnid.rawValue), at: location, property: record.wPropId)
        }
        for record in context.records {
            guard let size = Checker.fixedSize(of: record.wPropType), size > 4,
                  record.dwValueHnid.hidType == .hid,
                  let range = try? context.heap.range(of: record.dwValueHnid.hid) else {
                continue
            }
            if range.bytes.count != size {
                add(.wrongValueSize(expected: size, actual: range.bytes.count), at: location, property: record.wPropId)
            }
        }
    }

    /// The rules for a table's columns ([MS-PST] 2.3.4.1, 2.3.4.2, 2.3.4.4.1).
    func checkColumns(_ info: TCINFO, at location: FileCheck.Location) {
        if info.hidIndex != 0 {
            add(.notZero(field: "hidIndex", value: info.hidIndex), at: location)
        }
        requireHid(info.hidRowIndex, "hidRowIndex", at: location)
        let cebSize = (Int(info.cCols) + 7) / 8
        if Int(info.rgib.bm) - Int(info.rgib.b1) != cebSize {
            add(.wrongCebSize(stored: Int(info.rgib.bm) - Int(info.rgib.b1), expected: cebSize), at: location)
        }
        func tag(_ column: TCOLDESC) -> UInt32 {
            return UInt32(column.tag.id) << 16 | UInt32(column.tag.type.rawValue)
        }
        var bits = Set<UInt16>()
        var placed: [(start: Int, end: Int, tag: UInt32)] = []
        for (index, column) in info.rgTCOLDESC.enumerated() {
            func report(_ problem: FileCheck.ColumnProblem) {
                add(.invalidColumn(problem), at: location, property: column.tag.id)
            }
            if index > 0, tag(info.rgTCOLDESC[index - 1]) >= tag(column) {
                report(.notSorted)
            }
            let expected = UInt8(Checker.fixedSize(of: column.tag.type).flatMap { $0 <= 8 ? $0 : nil } ?? 4)
            if column.cbData != expected {
                report(.wrongSize(cbData: column.cbData, expected: expected))
            }
            // Values of 4 and 8 bytes come first, after dwRowID, then 2-byte values, then 1-byte ones.
            let start = Int(column.ibData), end = start + Int(column.cbData)
            let group: Range<Int>
            switch column.cbData {
            case 1:
                group = Int(info.rgib.b2)..<Int(info.rgib.b1)
            case 2:
                group = Int(info.rgib.b4)..<Int(info.rgib.b2)
            default:
                group = 0..<Int(info.rgib.b4)
            }
            if start < group.lowerBound || end > group.upperBound {
                report(.outsideGroup(ibData: column.ibData, cbData: column.cbData))
            }
            for other in placed where other.start < end && start < other.end {
                report(.overlaps(tag: other.tag))
            }
            placed.append((start, end, tag(column)))
            if column.iBit >= UInt16(info.cCols) || !bits.insert(column.iBit).inserted {
                report(.invalidBit(iBit: column.iBit))
            }
            if column.tag.type == .unknown || ((column.tag.id == 0x67F2 || column.tag.id == 0x67F3) && column.tag.type != .integer32) {
                report(.wrongType(rawType: column.tag.rawType))
            }
            if (column.tag.id == 0x67F2 && (column.ibData != 0 || column.iBit != 0))
                || (column.tag.id == 0x67F3 && (column.ibData != 4 || column.iBit != 1)) {
                report(.misplaced(ibData: column.ibData, iBit: column.iBit))
            }
        }
    }

    func readProperties(_ properties: PropertiesReader, at location: FileCheck.Location, row: Int? = nil) {
        for id in properties.propertyIds {
            reading(location, property: id, row: row) { _ = try properties.getProperty(id: id) }
        }
    }

    // MARK: - Messaging

    /// Checks the nodes and properties MS-PST requires, and that folders' tables match what they list.
    func checkMessaging() {
        // [MS-PST] 2.7.1: nodes every file must have.
        for raw: UInt32 in [0x21, 0x61, 0x122, 0x12D, 0x12E, 0x12F, 0x1E1, 0x201, 0x60D, 0x60E, 0x60F, 0x610, 0x671, 0x692] where nodes[raw] == nil {
            add(.missingNode(NID(rawValue: raw)), at: .header)
        }

        checkMessageStore()
        checkNamedPropertyMap()
        checkSearchNodes()

        for node in nodes.values.sorted(by: { $0.nid.rawValue < $1.nid.rawValue }) {
            switch node.nid.type {
            case .normalFolder:
                checkFolder(node)
            case .searchFolder:
                checkSearchFolder(node)
            case .normalMessage, .assocMessage:
                checkMessage(node)
            default:
                break
            }
        }
    }

    /// Whether a node is a queue of SUDs, whose `nidParent` is its head: the Search Management Queue, the Search
    /// Gatherer Queue, or a search folder's Search Update Queue ([MS-PST] 2.4.8.3, 2.4.8.4.1, 2.4.8.5.1,
    /// 2.4.8.6.3).
    static func isQueue(_ nid: NID) -> Bool {
        return nid.rawValue == 0x1E1 || nid.rawValue == 0x281 || nid.type == .searchUpdateQueue
    }

    /// [MS-PST] 2.4.8: the queues of SUDs, and the lists of folders' NIDs. The search criteria objects are PCs,
    /// which were read with every node; the properties they hold are out of MS-PST's scope (2.4.8.6.4). So is
    /// content indexing (2.4.8.5), and Outlook's Search Gatherer Queue holds items that aren't 20 bytes, so it
    /// isn't checked. Outlook's Search Domain Objects name folders that aren't in the NBT, and so do the Search
    /// Activity Lists of files from before Outlook 2007, so only their sizes are checked. In a file Outlook 2007 or
    /// later has opened, which has node 0x6B6, the Search Activity List names every search folder but All Messages
    /// (NID 0x723), and nothing else, once the search management queue (NID 0x1E1) has nothing waiting. Outlook
    /// does its search work in idle time, and a file it closes before then can have an incomplete list.
    func checkSearchNodes() {
        for node in nodes.values.sorted(by: { $0.nid.rawValue < $1.nid.rawValue }) {
            let location = FileCheck.Location.node(node.nid)
            let isList = [0x201, 0x261, 0x321].contains(node.nid.rawValue)
            guard (Checker.isQueue(node.nid) && node.nid.rawValue != 0x281) || isList else {
                continue
            }
            // Problems reading the data were listed when every node was read.
            guard let data = node.dataBid.rawValue == 0 ? Data() : try? ndb.readData(dataBid: node.dataBid) else {
                continue
            }
            let bytes = [UInt8](data)
            func uint32(_ offset: Int) -> UInt32 {
                return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
            }
            let itemSize = isList ? 4 : 20
            guard bytes.count % itemSize == 0 else {
                // [MS-PST] 2.4.8.3: implementations MUST NOT process such a queue.
                add(.wrongSearchDataSize(cbData: bytes.count, itemSize: itemSize), at: location)
                continue
            }
            if isList {
                if node.nid.rawValue == 0x201, nodes[0x6B6] != nil, !searchWorkWaiting() {
                    checkSearchActivityList((0 ..< bytes.count / 4).map { uint32($0 * 4) }, at: location)
                }
                continue
            }
            let head = node.parentNid?.rawValue ?? 0
            if head > bytes.count || head % 20 != 0 {
                add(.invalidQueueHead(head: head, cbData: bytes.count), at: location)
            }
            // A SUD is wFlags (2 bytes), wSUDType (2) and SUDData (16) ([MS-PST] 2.4.8.1.1). A search folder's
            // SUD_SRCH_ADD, SUD_SRCH_MOD and SUD_SRCH_DEL start with its NID (2.4.8.2.5, 2.4.8.2.6).
            let suds = (0 ..< bytes.count / 20).map { (type: UInt16(bytes[$0 * 20 + 2]) | UInt16(bytes[$0 * 20 + 3]) << 8, nid: uint32($0 * 20 + 4)) }
            for (index, sud) in suds.enumerated() {
                guard sud.type != 0x0000 else {
                    add(.invalidSudType(sud.type), at: location, row: index)
                    continue
                }
                guard sud.type == 0x0009 || sud.type == 0x000A else {
                    continue
                }
                if let folder = nodes[sud.nid], folder.nid.type == .searchFolder {
                    continue
                }
                if suds[(index + 1)...].contains(where: { $0.type == 0x000B && $0.nid == sud.nid }) {
                    continue
                }
                add(.missingSearchObject(NID(rawValue: sud.nid)), at: location, row: index)
            }
        }
    }

    /// Whether the search management queue holds SUDs past its head ([MS-PST] 2.4.8.3), which Outlook hasn't
    /// processed yet.
    func searchWorkWaiting() -> Bool {
        guard let queue = nodes[0x1E1], queue.dataBid.rawValue != 0, let data = try? ndb.readData(dataBid: queue.dataBid) else {
            return false
        }
        return Int(queue.parentNid?.rawValue ?? 0) < data.count
    }

    /// [MS-PST] 2.4.8.4.2: the Search Activity List names each search folder. All Messages isn't listed.
    func checkSearchActivityList(_ listed: [UInt32], at location: FileCheck.Location) {
        for (index, nid) in listed.enumerated() where nodes[nid]?.nid.type != .searchFolder {
            add(.searchActivityListNamesNoFolder(NID(rawValue: nid)), at: location, row: index)
        }
        let names = Set(listed)
        for node in nodes.values.sorted(by: { $0.nid.rawValue < $1.nid.rawValue })
        where node.nid.type == .searchFolder && node.nid.rawValue != 0x723 && !names.contains(node.nid.rawValue) {
            add(.notInSearchActivityList, at: .node(node.nid))
        }
    }

    /// [MS-PST] 2.4.8.6.1: a search folder's PC has a folder's required properties, and its search contents table
    /// lists messages. MS-PST doesn't say how a search folder is kept up to date (2.4.8.6), and Outlook leaves the
    /// table's rows and the folder's counts of its contents out of date, so those aren't compared.
    func checkSearchFolder(_ folder: NodeEntry) {
        let location = FileCheck.Location.node(folder.nid)
        guard let properties = storedProperties(folder.nid) else {
            return
        }
        require([0x3001: [0x001E, 0x001F], 0x3602: [0x0003], 0x3603: [0x0003], 0x360A: [0x000B]], in: properties, at: location)

        let tableNid = NID(type: .searchContentsTable, nid: folder.nid)
        if nodes[tableNid.rawValue] != nil, let rows = try? TableContext(ndb, nid: tableNid).rows() {
            for (index, row) in rows.enumerated() where nodes[row.nid.rawValue]?.nid.type != .normalMessage {
                add(.rowWithoutObject(row.nid), at: .node(tableNid), row: index)
            }
        }
        checkCounts(properties, messages: nil, subfolders: (children[folder.nid.rawValue] ?? []).count, at: location)
    }

    /// The stored properties of a node's PC, or nil if it can't be read. Problems reading it were listed when
    /// every node was read.
    func storedProperties(_ nid: NID, in subnodes: SubnodeTree? = nil) -> PropertiesReader? {
        return (try? PropertyContext.read(ndb, nid: nid, in: subnodes))?.properties
    }

    func require(_ ids: [UInt16], in properties: PropertiesReader, at location: FileCheck.Location) {
        let present = Set(properties.propertyIds)
        for id in ids where !present.contains(id) {
            add(.missingProperty, at: location, property: id)
        }
    }

    /// The properties [MS-PST] 2.4.4.1.1, 2.4.5.1.1 and 2.4.6.2.1 require, each with the types it gives them, and
    /// reports any that's missing or stored with another type.
    func require(_ types: KeyValuePairs<UInt16, Set<UInt16>>, in properties: PropertiesReader, at location: FileCheck.Location) {
        require(types.map(\.key), in: properties, at: location)
        for (id, expected) in types {
            if let type = properties.storedType(id: id), !expected.contains(type) {
                add(.wrongPropertyType(expected: expected.min()!, actual: type), at: location, property: id)
            }
        }
    }

    /// [MS-PST] 2.4.7: the Name-to-ID-Map's streams, each entry, and the hash table.
    func checkNamedPropertyMap() {
        let location = FileCheck.Location.node(NamedPropertyMap.nid)
        guard nodes[NamedPropertyMap.nid.rawValue] != nil else {
            return
        }
        // [MS-PST] 2.4.7.5, 2.4.7.2 to 2.4.7.4: the bucket count and the three streams, which Outlook 2003's MSPST32
        // requires as it logs on.
        if let properties = storedProperties(NamedPropertyMap.nid) {
            require([0x0001: [0x0003], 0x0002: [0x0102], 0x0003: [0x0102], 0x0004: [0x0102]], in: properties, at: location)
        }
        guard let map = reading(location, { try NamedPropertyMap(ndb: ndb) }) else {
            return
        }
        if map.entryStreamSize % 8 != 0 {
            add(.namedPropertyMap(.partialRecord(stream: 0x0003, size: map.entryStreamSize)), at: location, property: 0x0003)
        }
        if map.guidStreamSize % 16 != 0 {
            add(.namedPropertyMap(.partialRecord(stream: 0x0002, size: map.guidStreamSize)), at: location, property: 0x0002)
        }
        if map.buckets.isEmpty {
            add(.namedPropertyMap(.invalidBucketCount(map.bucketCount)), at: location, property: 0x0001)
        }

        var first: [NamedProperty: UInt16] = [:]
        var expected = Set<NAMEID>()
        for (position, entry) in map.entries.enumerated() {
            if case let .invalidNamedProperty(problem)? = entry.nameError as? PstReadError {
                add(.namedPropertyMap(problem), at: location, property: entry.id)
            } else if let error = entry.nameError as? PstReadError {
                add(.invalid(error), at: location, property: entry.id)
            }
            // Reading with recovery reads an odd-length string, so look for one.
            if entry.nameid.propertyKind == .stringNamed, entry.name != nil, let strings = map.stringStream {
                let offset = Int(entry.nameid.dwPropertyID)
                let start = strings.startIndex + offset
                let length = UInt32(strings[start]) | UInt32(strings[start + 1]) << 8 | UInt32(strings[start + 2]) << 16 | UInt32(strings[start + 3]) << 24
                if length % 2 != 0 {
                    add(.namedPropertyMap(.oddStringLength(offset: entry.nameid.dwPropertyID, length: length)), at: location, property: entry.id)
                }
            }
            if Int(entry.nameid.wPropIdx) != position {
                add(.namedPropertyMap(.wPropIdxNotPosition(wPropIdx: entry.nameid.wPropIdx)), at: location, property: entry.id)
            }
            if let name = entry.name {
                if let other = first[name] {
                    add(.namedPropertyMap(.duplicateName(of: other)), at: location, property: entry.id)
                } else {
                    first[name] = entry.id
                }
            }
            if let record = entry.hashRecord, let count = map.bucketCount, !map.buckets.isEmpty {
                expected.insert(record)
                let bucket = NamedPropertyMap.bucket(of: record, count: count)
                if !map.buckets[bucket].contains(record) {
                    add(.namedPropertyMap(.notInHashTable(bucket: bucket, foundIn: map.buckets.firstIndex { $0.contains(record) })), at: location, property: entry.id)
                }
            }
        }
        for (bucket, records) in map.buckets.enumerated() {
            for record in records where !expected.contains(record) {
                add(.namedPropertyMap(.hashRecordWithoutEntry(record)), at: location, property: UInt16(0x1000 + bucket))
            }
        }
    }

    /// [MS-PST] 2.4.3.1, 2.4.3.2: the message store's required properties, and the folders its entry IDs name.
    func checkMessageStore() {
        let location = FileCheck.Location.node(NID.SpecialInternal.messageStore)
        guard nodes[NID.SpecialInternal.messageStore.rawValue] != nil, let store = storedProperties(NID.SpecialInternal.messageStore) else {
            return
        }
        require([0x0FF9, 0x3001, 0x35E0, 0x35E3, 0x35E7], in: store, at: location)
        // MSPST32 refuses a PST whose message store doesn't store PidTagPstPassword as a PtypInteger32, though MS-PST
        // doesn't require it. An OST is opened by another provider.
        if !ndb.isOst {
            require([0x67FF], in: store, at: location)
        }

        // [MS-PST] 2.4.3.1 gives the required properties' types, and [MS-OXPROPS] the optional folder entry IDs':
        // PidTagIpmOutboxEntryId (35E2), PidTagIpmSentMailEntryId (35E4), PidTagViewsEntryId (35E5) and
        // PidTagCommonViewsEntryId (35E6).
        let entryIds: [UInt16] = [0x35E0, 0x35E2, 0x35E3, 0x35E4, 0x35E5, 0x35E6, 0x35E7]
        var types: [UInt16: Set<UInt16>] = [0x0FF9: [0x0102], 0x3001: [0x001E, 0x001F], 0x67FF: [0x0003]]
        for id in entryIds {
            types[id] = [0x0102]
        }
        if let context = try? PropertyContext.read(ndb, nid: NID.SpecialInternal.messageStore) {
            for record in context.records {
                if let expected = types[record.wPropId], !expected.contains(record.rawPropType) {
                    add(.wrongPropertyType(expected: expected.min()!, actual: record.rawPropType), at: location, property: record.wPropId)
                }
            }
        }

        let recordKey = (try? store.getProperty(id: 0x0FF9)) as? Data
        let present = Set(store.propertyIds)
        for id in entryIds where present.contains(id) {
            guard let entryId = (try? store.getProperty(id: id)) as? Data else {
                continue
            }
            // rgbFlags (4 bytes), uid (16 bytes), nid (4 bytes).
            let bytes = [UInt8](entryId)
            guard bytes.count == 24 else {
                add(.unresolvedEntryId, at: location, property: id)
                continue
            }
            let uid = Data(bytes[4..<20])
            let nid = UInt32(bytes[20]) | UInt32(bytes[21]) << 8 | UInt32(bytes[22]) << 16 | UInt32(bytes[23]) << 24
            let folderType = NID(rawValue: nid).type
            if bytes[0..<4] != [0, 0, 0, 0] || (recordKey != nil && uid != recordKey) || nodes[nid] == nil
                || (folderType != .normalFolder && folderType != .searchFolder) {
                add(.unresolvedEntryId, at: location, property: id)
            }
        }
    }

    /// [MS-PST] 2.4.4: a folder's required properties and tables, and that its tables match its subfolders and
    /// messages, row by row.
    func checkFolder(_ folder: NodeEntry) {
        let location = FileCheck.Location.node(folder.nid)
        guard let properties = storedProperties(folder.nid) else {
            return
        }
        require([0x3001: [0x001E, 0x001F], 0x3602: [0x0003], 0x3603: [0x0003], 0x360A: [0x000B]], in: properties, at: location)

        var subfolders: [UInt32] = []
        var messages: [UInt32] = []
        var assocMessages: [UInt32] = []
        for node in children[folder.nid.rawValue] ?? [] {
            switch node.nid.type {
            case .normalFolder, .searchFolder:
                subfolders.append(node.nid.rawValue)
            case .normalMessage:
                messages.append(node.nid.rawValue)
            case .assocMessage:
                assocMessages.append(node.nid.rawValue)
            default:
                break
            }
        }

        let hierarchy = checkTable(NID(type: .hierarchyTable, nid: folder.nid), of: folder.nid, listing: subfolders)
        let contents = checkTable(NID(type: .contentsTable, nid: folder.nid), of: folder.nid, listing: messages)
        _ = checkTable(NID(type: .assocContentsTable, nid: folder.nid), of: folder.nid, listing: assocMessages)

        if let contents = contents {
            checkCounts(properties, messages: contents, subfolders: hierarchy?.count, at: location)
        } else if let hierarchy = hierarchy {
            checkCounts(properties, messages: nil, subfolders: hierarchy.count, at: location)
        }
    }

    /// [MS-PST] 2.4.4.1.1: a folder's counts of its contents and unread contents, and whether it has subfolders.
    func checkCounts(_ properties: PropertiesReader, messages: [UInt32]?, subfolders: Int?, at location: FileCheck.Location) {
        if let messages = messages, let count = (try? properties.getProperty(id: 0x3602)) as? Int32, Int(count) != messages.count {
            add(.wrongCount(stored: Int(count), actual: messages.count), at: location, property: 0x3602)
        }
        if let messages = messages, let unread = (try? properties.getProperty(id: 0x3603)) as? Int32 {
            let actual = messages.filter { nid in
                guard let flags = storedProperties(NID(rawValue: nid)).flatMap({ (try? $0.getProperty(id: 0x0E07)) as? Int32 }) else {
                    return false
                }
                return flags & 0x1 == 0
            }.count
            if Int(unread) != actual {
                add(.wrongCount(stored: Int(unread), actual: actual), at: location, property: 0x3603)
            }
        }
        if let subfolders = subfolders, let hasSubfolders = (try? properties.getProperty(id: 0x360A)) as? Bool, hasSubfolders != (subfolders > 0) {
            add(.wrongCount(stored: hasSubfolders ? 1 : 0, actual: subfolders), at: location, property: 0x360A)
        }
    }

    /// Children of each folder, by the folder's NID, from the NBT's `nidParent`s. The root folder is its own
    /// parent, so isn't its own child.
    private lazy var children: [UInt32: [NodeEntry]] = {
        var children: [UInt32: [NodeEntry]] = [:]
        for node in nodes.values.sorted(by: { $0.nid.rawValue < $1.nid.rawValue }) {
            guard let parent = node.parentNid, parent != node.nid else {
                continue
            }
            children[parent.rawValue, default: []].append(node)
        }
        return children
    }()

    /// Checks that a folder's table lists exactly the objects whose parent the folder is, and that each row's
    /// copies of their properties match. Returns the NIDs the table lists, or nil if it can't be read.
    func checkTable(_ tableNid: NID, of folder: NID, listing objects: [UInt32]) -> [UInt32]? {
        let location = FileCheck.Location.node(tableNid)
        guard nodes[tableNid.rawValue] != nil else {
            add(.missingNode(tableNid), at: .node(folder))
            return nil
        }
        guard let table = try? TableContext(ndb, nid: tableNid), let rows = try? table.rows() else {
            return nil
        }
        var listed: [UInt32] = []
        for (index, row) in rows.enumerated() {
            let nid = row.nid
            listed.append(nid.rawValue)
            guard nodes[nid.rawValue] != nil, let object = storedProperties(nid) else {
                add(.rowWithoutObject(nid), at: location, row: index)
                continue
            }
            compare(row: row.properties, index: index, with: object, at: location)
        }
        let listedSet = Set(listed)
        for nid in objects where !listedSet.contains(nid) {
            add(.notInTable(table: tableNid), at: .node(NID(rawValue: nid)))
        }
        return listed
    }

    /// [MS-PST] 2.4.4.3: each property a row copies must match the object's own.
    /// Properties a table's row copies from its object, which the object stores: MS-PST requires them of the
    /// object, or Outlook always stores them there. Other columns can be calculated, or kept only in the table.
    static let copiedProperties: Set<UInt16> = [0x001A, 0x0037, 0x0E07, 0x0E08, 0x3001, 0x3602, 0x3603, 0x360A, 0x0E20, 0x3704,
                                                0x3705, 0x370B]

    func compare(row: PropertiesReader, index: Int, with object: PropertiesReader, at location: FileCheck.Location) {
        let objectIds = Set(object.propertyIds)
        for id in row.propertyIds where Checker.copiedProperties.contains(id) && !objectIds.contains(id) {
            if let inRow = try? row.getProperty(id: id) {
                add(.rowDiffers(inObject: Checker.text(nil), inRow: Checker.text(inRow)), at: location, property: id, row: index)
            }
        }
        // [MS-PST] 2.4.4.5.1: PidTagLtpRowId and PidTagLtpRowVer belong to the row, not to the object.
        for id in row.propertyIds where objectIds.contains(id) && id != 0x67F2 && id != 0x67F3 {
            guard var inRow = try? row.getProperty(id: id), var inObject = try? object.getProperty(id: id) else {
                continue
            }
            // [MS-PST] 2.5.3.1.1.1: a message's PidTagSubject can start with 0x01 and the length of its prefix.
            // Some tables keep that marker and some leave it out, so subjects are compared without it.
            if id == 0x0037 {
                inRow = Checker.withoutPrefixMarker(inRow)
                inObject = Checker.withoutPrefixMarker(inObject)
            }
            if !Checker.same(inRow, inObject) {
                add(.rowDiffers(inObject: Checker.text(inObject), inRow: Checker.text(inRow)), at: location, property: id, row: index)
            }
        }
    }

    static func withoutPrefixMarker(_ value: Any) -> Any {
        guard let subject = value as? String, subject.unicodeScalars.first == "\u{01}" else {
            return value
        }
        return String(subject.unicodeScalars.dropFirst(2))
    }

    static func same(_ a: Any?, _ b: Any?) -> Bool {
        if let a = a as? Data, let b = b as? Data {
            return a == b
        }
        return text(a) == text(b)
    }

    static func text(_ value: Any?) -> String {
        guard let value = value else {
            return "nil"
        }
        if let data = value as? Data {
            return data.map { String(format: "%02X", $0) }.joined()
        }
        return String(describing: value)
    }

    /// [MS-PST] 2.4.5, 2.4.6: a message's required properties, its recipient table, and its attachments'.
    func checkMessage(_ message: NodeEntry) {
        let location = FileCheck.Location.node(message.nid)
        guard let properties = storedProperties(message.nid) else {
            return
        }
        // [MS-PST] 2.4.5.1.1 also lists PidTagMessageStatus, but 2.5.2.3 and 2.5.3.1 say it MUST be read from the parent folder's
        // contents table (SPGET_MSGSTATUS), and Outlook stores it only there.
        require([0x001A: [0x001E, 0x001F], 0x0E07: [0x0003], 0x0E08: [0x0003], 0x3007: [0x0040], 0x3008: [0x0040],
                 0x300B: [0x0102]], in: properties, at: location)

        // [MS-PST] 2.4.5.3 says "A Recipient Table MUST exist for any Message object", but Outlook, Outlook 97's
        // MSPST32 included, doesn't write one for a message without recipients, so its absence isn't listed.
        let subnodes = (try? ndb.subnodes(of: message)).flatMap { $0 }

        // [MS-PST] 2.4.6.1.3: each row of the attachment table names an attachment subnode, which must have the
        // properties MS-PST requires.
        guard let subnodes = subnodes, subnodes.node(NID.SpecialInternal.attachmentTable) != nil,
              let table = try? TableContext(ndb, nid: NID.SpecialInternal.attachmentTable, in: subnodes),
              let rows = try? table.rows() else {
            return
        }
        let tableLocation = FileCheck.Location.subnode(NID.SpecialInternal.attachmentTable, of: message.nid)
        var listed = Set<UInt32>()
        for (index, row) in rows.enumerated() {
            listed.insert(row.nid.rawValue)
            guard subnodes.node(row.nid) != nil, let attachment = storedProperties(row.nid, in: subnodes) else {
                add(.rowWithoutObject(row.nid), at: tableLocation, row: index)
                continue
            }
            require([0x0E20: [0x0003], 0x3705: [0x0003], 0x370B: [0x0003]], in: attachment, at: .subnode(row.nid, of: message.nid))
            compare(row: row.properties, index: index, with: attachment, at: tableLocation)
        }
        for subnode in subnodes.entries where subnode.nid.type == .attachment && !listed.contains(subnode.nid.rawValue) {
            add(.notInTable(table: NID.SpecialInternal.attachmentTable), at: .subnode(subnode.nid, of: message.nid))
        }
    }
}

/// A record of the BTH that node 0xC01's user root names: a 16-byte key and 4 bytes of data.
struct Node0xC01Record: BTH {
    static func sizes(type: PstFileType) -> (cbKey: UInt8, cbEnt: UInt8) {
        return (16, 4)
    }

    let key: [UInt8]
    let data: UInt32

    init(dataStream: inout DataStream, type: PstFileType) throws {
        self.key = try dataStream.readBytes(count: 16)
        self.data = try dataStream.read(endianess: .littleEndian)
    }
}
