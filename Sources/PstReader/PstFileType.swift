//
//  PstFileType.swift
//  
//
//  Created by Hugh Bellamy on 20/10/2020.
//

public enum PstFileType: Sendable {
    case ansi
    case unicode
    case unicode4K
    
    public var isUnicode: Bool {
        switch self {
        case .ansi:
            return false
        case .unicode,
            .unicode4K:
            return true
        }
    }
    
    public var blockSize: UInt32 {
        switch self {
        case .ansi,
             .unicode:
            return 8192
        case .unicode4K:
            return 65536
        }
    }
    
    public var blockTrailerSize: UInt32 {
        switch self {
        case .ansi:
            return 12
        case .unicode:
            return 16
        case .unicode4K:
            // cb, wSig, dwCRC, bid, two unknown WORDs (one is cbInflated) and an unknown DWORD.
            // Full 4K-layout blocks inflate to 65512 bytes, which is 65536 minus this size.
            return 24
        }
    }

    /// [MS-PST] 2.2.2.8: blocks are allocated in multiples of 64 bytes; the 4 KiB layout uses 512.
    public var blockAlignment: Int {
        switch self {
        case .ansi,
             .unicode:
            return 64
        case .unicode4K:
            return 512
        }
    }

    /// [MS-PST] 2.2.2.7.1: ptype, ptypeRepeat, wSig, dwCRC and bid; the 4 KiB layout adds 8 unknown bytes.
    public var pageTrailerSize: UInt32 {
        switch self {
        case .ansi:
            return 12
        case .unicode:
            return 16
        case .unicode4K:
            return 24
        }
    }

    /// [MS-PST] 2.2.2.7: pages are 512 bytes; the 4 KiB layout uses 4096-byte pages.
    public var pageSize: UInt32 {
        switch self {
        case .ansi,
             .unicode:
            return 512
        case .unicode4K:
            return 4096
        }
    }
}
