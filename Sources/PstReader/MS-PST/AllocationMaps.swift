//
//  AllocationMaps.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import DataStream
import Foundation

/// A map page: an AMap, PMap or FMap ([MS-PST] 2.2.2.7.2, 2.2.2.7.3, 2.2.2.7.5), as it's stored. Its trailer's
/// fields are read as they are, so a damaged one can still be inspected.
public struct MapPage: Sendable {
    /// What the page should be, from where it is in the file.
    public let expectedType: PageType
    /// Where the page starts in the file.
    public let offset: UInt64
    /// The trailer's ptype and ptypeRepeat, which MUST both be `expectedType`.
    public let ptype: UInt8
    public let ptypeRepeat: UInt8
    /// The trailer's wSig, which MUST be 0 for a map page.
    public let wSig: UInt16
    /// The trailer's BID, which MUST be the page's offset.
    public let bid: UInt64
    /// The trailer's CRC, and whether it matches the page's data.
    public let dwCRC: UInt32
    public let crcMatches: Bool
    /// An ANSI page's dwPadding, which MUST be 0; nil in Unicode files.
    public let dwPadding: UInt32?
    /// The map's bytes: rgbAMapBits, rgbPMapBits or rgbFMapBits.
    public let bits: [UInt8]

    /// Whether the trailer is what MS-PST requires: the right page type, a zero signature, the page's offset as its
    /// BID, and a matching CRC.
    public var isValid: Bool {
        return ptype == expectedType.rawValue && ptypeRepeat == expectedType.rawValue && wSig == 0 && bid == offset && crcMatches
    }

    /// Whether bit `index` is set. Bit 0 is the most significant bit of the first byte.
    public func isSet(_ index: Int) -> Bool {
        return bits[index / 8] & (0x80 >> (index % 8)) != 0
    }
}

/// An AMap: which units of its data section are allocated ([MS-PST] 2.2.2.7.2).
public struct AllocationMap: Sendable {
    /// The AMap page itself.
    public let page: MapPage
    /// The data section the AMap maps, which starts with the AMap itself. The last AMap's section may run past the
    /// end of the file.
    public let section: Range<UInt64>
    /// How many bytes each bit maps: 64, or 512 in the 4 KiB layout.
    public let unitSize: Int

    /// Whether the unit holding `offset` is allocated. `offset` must be in `section`.
    public func isAllocated(_ offset: UInt64) -> Bool {
        return page.isSet(Int((offset - section.lowerBound) / UInt64(unitSize)))
    }

    /// How many of the section's units are free.
    public var freeUnits: Int {
        return page.bits.reduce(0) { $0 + 8 - $1.nonzeroBitCount }
    }
}

/// Whether a range of the file is marked as allocated.
public enum Allocation: Equatable, Sendable {
    /// Every unit the range touches is allocated.
    case allocated
    /// No unit it touches is allocated: the space is free, and could be reused at any time.
    case free
    /// Some of its units are allocated and some free.
    case partlyAllocated
    /// It's before the first AMap's section, or after the end of the file, or the AMaps that map it couldn't be
    /// read, or the header says the AMaps aren't valid.
    case unknown
}

/// The DList ([MS-PST] 2.2.2.7.4): AMaps with the most free space first. It's optional, may be stale, and MUST NOT
/// be used if its CRC is wrong.
public struct DensityList: Sendable {
    /// The page's offset: 0x4200.
    public let offset: UInt64
    public let bFlags: UInt8
    public let ulCurrentPage: UInt32
    /// Each entry's AMap number (dwPageNum) and its free 64-byte slots (dwFreeSlots).
    public let entries: [(pageNumber: UInt32, freeSlots: UInt16)]
    /// Whether the trailer says it's a DList and its CRC matches.
    public let isValid: Bool
}

/// The file's allocation maps.
public struct AllocationMaps: Sendable {
    /// The header's fAMapValid: whether the AMaps can be trusted ([MS-PST] 2.2.2.5, 2.6.1.3.7). When they can't,
    /// `allocation(of:)` is `.unknown` everywhere.
    public let areValid: Bool
    /// Every AMap, in file order: one at the start of each data section, from 0x4400 (0x22000 in the 4 KiB layout)
    /// to the end of the file.
    public let allocationMaps: [AllocationMap]
    /// Every PMap: the page after every eighth AMap. The 4 KiB layout has none.
    public let pageMaps: [MapPage]
    /// Every FMap: the page after the PMap of the 128th AMap and of every 496th after it. The header's rgbFM covers
    /// the first 128 AMaps. The 4 KiB layout has none.
    public let freeMaps: [MapPage]
    /// The DList, if the file has a page at 0x4200 whose trailer says it is one.
    public let densityList: DensityList?

    /// Whether `range` is marked as allocated.
    public func allocation(of range: Range<UInt64>) -> Allocation {
        guard areValid, !range.isEmpty, let first = allocationMaps.first, range.lowerBound >= first.section.lowerBound else {
            return .unknown
        }
        let unitSize = UInt64(first.unitSize)
        let sectionSize = first.section.count
        var allocated = 0
        var free = 0
        var unit = range.lowerBound / unitSize * unitSize
        while unit < range.upperBound {
            let index = Int((unit - first.section.lowerBound) / UInt64(sectionSize))
            guard index < allocationMaps.count else {
                return .unknown
            }
            if allocationMaps[index].isAllocated(unit) {
                allocated += 1
            } else {
                free += 1
            }
            unit += unitSize
        }
        return free == 0 ? .allocated : allocated == 0 ? .free : .partlyAllocated
    }
}

extension PstFileType {
    /// [MS-PST] 2.2.2.7.2: where the first AMap is. The 4 KiB layout's isn't in MS-PST: 0x22000 is where the OSTs
    /// Outlook 2013 writes have it, and where their headers' ibAMapLast points.
    var firstAllocationMapOffset: UInt64 {
        return self == .unicode4K ? 0x22000 : 0x4400
    }

    /// The bytes of a map page's map: the page less its trailer, and less dwPadding in ANSI files.
    var mapBytes: Int {
        return Int(pageSize) - Int(pageTrailerSize) - (self == .ansi ? 4 : 0)
    }

    /// How many bytes an AMap maps: 253,952, or 16,678,912 in the 4 KiB layout.
    var allocationMapSection: UInt64 {
        return UInt64(mapBytes * 8 * blockAlignment)
    }
}

public extension NodeDatabase {
    /// Reads the file's allocation maps ([MS-PST] 2.2.2.7.2–2.2.2.7.5).
    func allocationMaps() throws -> AllocationMaps {
        let length = UInt64(dataStream.count)
        let pageSize = UInt64(type.pageSize)
        let sectionSize = type.allocationMapSection

        var allocationMaps: [AllocationMap] = []
        var pageMaps: [MapPage] = []
        var freeMaps: [MapPage] = []
        var offset = type.firstAllocationMapOffset
        var index = 0
        while offset + pageSize <= length {
            let page = try mapPage(at: offset, expecting: .allocationMap)
            allocationMaps.append(AllocationMap(page: page, section: offset ..< offset + sectionSize, unitSize: type.blockAlignment))
            if type != .unicode4K && index % 8 == 0 && offset + 2 * pageSize <= length {
                pageMaps.append(try mapPage(at: offset + pageSize, expecting: .allocationPageMap))
                if index >= 128 && (index - 128) % 496 == 0 && offset + 3 * pageSize <= length {
                    freeMaps.append(try mapPage(at: offset + 2 * pageSize, expecting: .freeMap))
                }
            }
            offset += sectionSize
            index += 1
        }

        let valid = header.root.fAMapValid != .invalid
        return AllocationMaps(areValid: valid, allocationMaps: allocationMaps, pageMaps: pageMaps, freeMaps: freeMaps, densityList: type == .unicode4K ? nil : try densityList())
    }

    /// The first PMap, which MSPST32 checks as it opens a file: nil in the 4 KiB layout, which has none, in a file too
    /// short to have one, and when fAMapValid says the maps aren't valid.
    func firstPageMap() throws -> MapPage? {
        let offset = type.firstAllocationMapOffset + UInt64(type.pageSize)
        guard type != .unicode4K, header.root.fAMapValid != .invalid, offset + UInt64(type.pageSize) <= UInt64(dataStream.count) else {
            return nil
        }
        return try mapPage(at: offset, expecting: .allocationPageMap)
    }

    private func mapPage(at offset: UInt64, expecting expectedType: PageType) throws -> MapPage {
        let bytes = [UInt8](try pageBytes(at: offset))
        let trailerStart = Int(type.pageSize) - Int(type.pageTrailerSize)
        var trailer = DataStream(bytes)
        try trailer.seek(to: trailerStart)
        let ptype: UInt8 = try trailer.read()
        let ptypeRepeat: UInt8 = try trailer.read()
        let wSig: UInt16 = try trailer.read(endianess: .littleEndian)
        let bid: UInt64
        let dwCRC: UInt32
        if type == .ansi {
            bid = UInt64(try trailer.read(endianess: .littleEndian) as UInt32)
            dwCRC = try trailer.read(endianess: .littleEndian)
        } else {
            dwCRC = try trailer.read(endianess: .littleEndian)
            bid = try trailer.read(endianess: .littleEndian)
        }
        let padding = type == .ansi ? 4 : 0
        let dwPadding = type == .ansi ? UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24 : nil
        return MapPage(
            expectedType: expectedType,
            offset: offset,
            ptype: ptype,
            ptypeRepeat: ptypeRepeat,
            wSig: wSig,
            bid: bid,
            dwCRC: dwCRC,
            crcMatches: CRC32.compute(bytes[0 ..< trailerStart]) == dwCRC,
            dwPadding: dwPadding,
            bits: Array(bytes[padding ..< padding + type.mapBytes])
        )
    }

    private func pageBytes(at offset: UInt64) throws -> Data {
        var stream = dataStream
        try seek(dataStream: &stream, offset: IB(rawValue: offset, type: type), count: Int(type.pageSize))
        return Data(try stream.readData(count: Int(type.pageSize)))
    }

    /// [MS-PST] 2.2.2.7.4.2: the DList at 0x4200, if the page there says it's one.
    private func densityList() throws -> DensityList? {
        let offset: UInt64 = 0x4200
        guard offset + UInt64(type.pageSize) <= UInt64(dataStream.count) else {
            return nil
        }
        let bytes = [UInt8](try pageBytes(at: offset))
        let trailerStart = Int(type.pageSize) - Int(type.pageTrailerSize)
        guard bytes[trailerStart] == PageType.densityList.rawValue else {
            return nil
        }
        var trailer = DataStream(bytes)
        try trailer.seek(to: trailerStart + 4 + (type == .ansi ? 4 : 0))
        let dwCRC: UInt32 = try trailer.read(endianess: .littleEndian)
        let valid = bytes[trailerStart + 1] == PageType.densityList.rawValue && CRC32.compute(bytes[0 ..< trailerStart]) == dwCRC

        var stream = DataStream(bytes)
        let bFlags: UInt8 = try stream.read()
        let cEntDList: UInt8 = try stream.read()
        let _: UInt16 = try stream.read(endianess: .littleEndian)
        let ulCurrentPage: UInt32 = try stream.read(endianess: .littleEndian)
        // rgDListPageEnt holds 476 bytes (Unicode) or 480 (ANSI) of 4-byte entries: dwPageNum in the low 20 bits,
        // dwFreeSlots in the high 12.
        let capacity = (type == .ansi ? 480 : 476) / 4
        var entries: [(pageNumber: UInt32, freeSlots: UInt16)] = []
        for _ in 0 ..< min(Int(cEntDList), capacity) {
            let entry: UInt32 = try stream.read(endianess: .littleEndian)
            entries.append((entry & 0xFFFFF, UInt16(entry >> 20)))
        }
        return DensityList(offset: offset, bFlags: bFlags, ulCurrentPage: ulCurrentPage, entries: entries, isValid: valid)
    }
}
