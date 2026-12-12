//
//  PstReadError.swift
//  
//
//  Created by Hugh Bellamy on 16/09/2020.
//

import MAPI

public enum PstReadError: Error {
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
    case invalidBSig(bSig: UInt8)
    case invalidBClientSig(bClientSig: UInt8)
    case invalidFillLevel(fillLevel: UInt8)
    case invalidCbKey(cbKey: UInt8)
    case invalidCbEnt(cbEnt: UInt8)
    case invalidHidType(hidType: UInt16)
    case zlibNotSupported
    
    case invalidDeflateStreamSignature(signature: UInt16)
    
    case invalidBlockNum(blockNum: Int)
    case invalidRowOffset(rowOffset: Int)
    case invalidPropertySize(expected: UInt8, actual: UInt8)
    
    case missingProperty(property: PstPropertyId)
    
    case noSuchNode(nid: UInt32)
    case noSuchBlock(bid: UInt64)
    case corruptedHeapNode(dataBid: UInt64)
    case invalidContext(expected: UInt8, actual: UInt8)
    case offsetOutOfRange(offset: UInt64)
    case bTreeTooDeep
    case invalidLcbTotal(lcbTotal: UInt32, actual: Int)
    case invalidHid(hidBlockIndex: UInt16, hidIndex: UInt16)
    case invalidMultiValuedProperty
    case invalidCEBBit(iBit: UInt8)
    case invalidRgib(b4: UInt16, b2: UInt16, b1: UInt16, bm: UInt16)

    /// [MS-PST] 2.4.3.3: the file is password-protected and no password was given.
    case passwordRequired
    /// [MS-PST] 2.4.3.3: the given password isn't the file's password.
    case incorrectPassword
}
