//
//  PstReadError.swift
//  
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import MAPI

/// Why a file, or part of one, couldn't be read. Most cases name the [MS-PST] structure field that is wrong.
public enum PstReadError: Error, Hashable {
    case invalidDwMagic(dwMagic: UInt32)
    case invalidWMagicClient(wMagicClient: UInt16)
    case invalidWVer(wVer: UInt16)
    case invalidBPlatformCreate(bPlatformCreate: UInt8)
    case invalidBPlatformAccess(bPlatformAccess: UInt8)
    case invalidFAMapValid(fAMapValid: UInt8)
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
    
    case invalidBlockNum(blockNum: Int)
    case invalidRowOffset(rowOffset: Int)
    case invalidPropertySize(expected: UInt8, actual: UInt8)
    
    case missingProperty(property: PstPropertyId)
    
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
    /// [MS-PST] 2.3.4.4: a table's row matrix isn't the size its rows need.
    case invalidRowMatrixSize(expected: Int, actual: Int)

    /// [MS-PST] 2.4.3.3: the file is password-protected and no password was given.
    /// [MS-PST] 2.2.2.6: the header's CRC doesn't match its contents.
    case invalidHeaderCRC(expected: UInt32, actual: UInt32)
    /// [MS-PST] 2.2.2.6: the file is shorter than the size its header gives.
    case fileTruncated(expectedSize: UInt64, actualSize: UInt64)
    /// [MS-PST] 2.2.2.7.1: a page's CRC doesn't match the page.
    case invalidPage(bid: UInt64, offset: UInt64)
    /// [MS-PST] 2.2.2.8.1: a block's trailer doesn't belong to the block that was looked for, or its CRC
    /// doesn't match the block.
    case invalidBlock(bid: UInt64, offset: UInt64)
    case passwordRequired
    /// [MS-PST] 2.4.3.3: the given password isn't the file's password.
    case incorrectPassword
}
