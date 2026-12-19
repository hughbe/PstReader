//
//  PstReadError.swift
//  
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import MAPI

/// Why a file, or part of one, couldn't be read. Most cases name the [MS-PST] structure field that is wrong.
public enum PstReadError: Error, Hashable, Sendable {
    case invalidDwMagic(dwMagic: UInt32)
    case invalidWMagicClient(wMagicClient: UInt16)
    case invalidWVer(wVer: UInt16)
    case invalidBPlatformCreate(bPlatformCreate: UInt8)
    case invalidBPlatformAccess(bPlatformAccess: UInt8)
    case invalidFAMapValid(fAMapValid: UInt8)
    /// [MS-PST] 2.2.2.7.3: the first PMap, at 0x4600, doesn't have a valid trailer: its ptype isn't 0x83, its wSig
    /// isn't 0, its BID isn't its offset, or its CRC doesn't match. Its contents are deprecated, but MS-PST requires
    /// it to be present and valid, and MSPST32 refuses the file without it.
    case invalidPageMap(offset: UInt64)
    case invalidBSentinel(bSentinel: UInt8)
    case invalidBCryptMethod(bCryptMethod: UInt8)
    case unsupportedWindowsInformationProtection
    case invalidRgbReserved(rgbReserved: UInt16)
    case invalidPtype(ptype: UInt8)
    case invalidPtypeRepeat(ptype: UInt8, ptypeRepeat: UInt8)
    case invalidPageEntryType(pageEntryType: UInt8)
    case invalidBtype(btype: UInt8)
    case invalidCLevel(cLevel: UInt8)
    case invalidCEnt(cEnt: UInt16)
    /// A BTree page's cEntMax isn't how many entries fit in it ([MS-PST] 2.2.2.7.7.1).
    case invalidCEntMax(cEntMax: UInt16)
    /// A data tree's lcbTotal is more than its blocks could hold ([MS-PST] 2.2.2.8.3.1, 2.2.2.8.3.2).
    case invalidLcbTotal(lcbTotal: UInt32, capacity: Int)
    case invalidBSig(bSig: UInt8)
    case invalidBClientSig(bClientSig: UInt8)
    case invalidFillLevel(fillLevel: UInt8)
    case invalidCbKey(cbKey: UInt8)
    case invalidCbEnt(cbEnt: UInt8)
    case invalidHidType(hidType: UInt16)
    case zlibNotSupported
    
    case invalidDeflateStreamSignature(signature: UInt16)
    /// A compressed block of the 4 KiB layout isn't valid deflate data, or holds less than its `cbInflated` bytes.
    case invalidDeflateStream(bid: UInt64)
    /// Memory for a value of this many bytes couldn't be allocated.
    case outOfMemory(count: Int)
    
    case invalidPropertySize(expected: UInt8, actual: UInt8)
    
    /// A property is missing, or stored with a type other than the one Outlook's MSPST32 requires, such as the
    /// message store's PidTagPstPassword, which must be a PtypInteger32, or the Name-to-ID-Map's bucket count and
    /// streams, which Outlook 2003's requires.
    case missingProperty(property: PstPropertyId)
    /// A table doesn't have a column Outlook's MSPST32 requires, with the type it requires: the receive folder
    /// table's PidTagMessageClass, as the file's string type, and its column `0x66050003`.
    case missingColumn(nid: UInt32, tag: UInt32)
    /// A table's row has no value in a column Outlook's MSPST32 requires a value in: each row of the receive folder
    /// table must have a PidTagMessageClass, which may be empty. `row` is the row's place in the row matrix.
    case missingCell(nid: UInt32, row: Int, tag: UInt32)
    /// A named property's name can't be read from the Name-to-ID-Map ([MS-PST] 2.4.7).
    case invalidNamedProperty(NamedPropertyProblem)
    /// The file has no IPM subtree folder: the message store's PidTagIpmSubtreeEntryId names no folder in the file,
    /// and the root folder has no subfolder named "Top of Personal Folders".
    case missingIpmSubtree
    
    case noSuchNode(nid: UInt32)
    /// A B-tree, subnode tree or property context's entry, with this key, is out of order, so a binary search
    /// doesn't find it ([MS-PST] 2.2.2.7.7, 2.3.2). Only `.recover` reports it, after finding the entry anyway.
    case entryOutOfOrder(key: UInt64)
    /// A table row has no PidTagLtpRowId cell ([MS-PST] 2.3.4.4.1), so it names no object. Only `.recover`
    /// reports it, after taking the object from the row index's key, dwRowID.
    case missingRowID(dwRowID: UInt32)
    case noSuchBlock(bid: UInt64)
    /// A recovered PC's values are in subnodes, but no surviving subnode BTree holds them
    /// (`NodeDatabase.carve()`): the blocks they were in have been reused.
    case subnodeTreeNotFound
    case corruptedHeapNode(dataBid: UInt64)
    case invalidContext(expected: UInt8, actual: UInt8)
    case offsetOutOfRange(offset: UInt64)
    case bTreeTooDeep
    case invalidHid(hidBlockIndex: UInt16, hidIndex: UInt16)
    case invalidMultiValuedProperty
    case invalidCEBBit(iBit: UInt16)
    case invalidRgib(b4: UInt16, b2: UInt16, b1: UInt16, bm: UInt16)
    /// An 0xAC table's column definitions subnode is shorter than its column count needs.
    case invalidColumnDefinitions(nid: UInt32, count: Int)
    /// [MS-PST] 2.3.4.1: a table has no columns, though every table has at least PidTagLtpRowId and
    /// PidTagLtpRowVer.
    case invalidColumnCount(cCols: Int)
    /// [MS-PST] 2.3.4.4: "Each block except the last one MUST have a size of 8192 bytes", so a row matrix's
    /// blocks but its last are padded after their last row. Block `block` of this one has `size` bytes of data.
    /// Outlook 97's MSPST32 refuses the table. With `.recover`, its rows are read.
    case rowMatrixBlockNotFull(block: Int, size: Int)
    /// [MS-PST] 2.3.2.2, 2.3.2.3: a BTH's records are packed with no gaps, so its allocation is a whole number of
    /// records; this one has `size` bytes, which isn't. Outlook 97's MSPST32 refuses a store whose receive folder
    /// table has one. With `.recover`, the whole records are read.
    case invalidBthAllocation(size: Int, recordSize: Int)
    /// [MS-PST] 2.3.4.4: a row matrix is an array of rows, so a row matrix held in a heap allocation, and the last
    /// block of one held in a subnode, are a whole number of rows. MSPST32 can't read a table whose row matrix
    /// isn't, and refuses a store whose receive folder table has one. With `.recover`, the whole rows are read.
    case invalidRowMatrixRemainder(size: Int, rowSize: Int)
    /// [MS-PST] 2.2.2.8.3.2: an XXBLOCK's entries are XBLOCKs, but this one names a data block. Outlook 97's
    /// MSPST32 can't read the data. With `.recover`, the block's data is read as it is.
    case dataBlockInXXBlock(bid: UInt64)
    /// [MS-PST] 2.3.2.2: an intermediate BTH record points to the next level, so its `hidNextLevel` can't be
    /// zero. Only `hidRoot` is zero, in an empty BTH. With `.recover`, the record is left out.
    case emptyIndexRecord

    /// [MS-PST] 2.4.3.3: the file is password-protected and no password was given.
    /// [MS-PST] 2.2.2.6: the header's CRC doesn't match its contents.
    case invalidHeaderCRC(expected: UInt32, actual: UInt32)
    /// [MS-PST] 2.2.2.6: the file is shorter than the size its header gives.
    case fileTruncated(expectedSize: UInt64, actualSize: UInt64)
    /// [MS-PST] 2.2.2.7.1: a page's CRC doesn't match the page, or its signature doesn't match its offset and BID.
    case invalidPage(bid: UInt64, offset: UInt64)
    /// [MS-PST] 2.2.2.8.1: a block's trailer doesn't belong to the block that was looked for, its CRC doesn't
    /// match the block, or its signature doesn't match its offset and BID.
    case invalidBlock(bid: UInt64, offset: UInt64)
    case passwordRequired
    /// [MS-PST] 2.4.3.3: the given password isn't the file's password.
    case incorrectPassword
}
