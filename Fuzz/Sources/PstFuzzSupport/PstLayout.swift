/// Where a PST file's BTree pages and blocks are, found from its header and its BTrees ([MS-PST] 2.2.2).
///
/// The mutator uses this to change a file inside one structure and then correct the CRCs, so that most changed
/// files get past the CRC checks to the code that reads the structure. It reads whatever bytes it's given, so
/// every offset and count is checked against the buffer.
public struct PstLayout: Sendable {
    public enum Format: Sendable {
        case ansi
        case unicode
        case unicode4K
    }

    /// A block, as the BBT gives it.
    public struct Block: Sendable, Equatable {
        public let offset: Int
        public let bid: UInt64
        public let size: Int
        /// The BID of an internal block (an XBLOCK, XXBLOCK, SLBLOCK or SIBLOCK) has bit 1 set ([MS-PST] 2.2.2.2).
        /// Internal blocks aren't encrypted.
        public var isInternal: Bool { bid & 2 != 0 }
    }

    public let format: Format
    /// bCryptMethod: 0 for none, 1 for permutation, 2 for cyclic ([MS-PST] 2.2.2.6).
    public let cryptMethod: UInt8
    /// The offsets of the NBT's and BBT's pages.
    public private(set) var pages: [Int] = []
    public private(set) var blocks: [Block] = []

    // MARK: - Sizes for each format ([MS-PST] 2.2.2.6, 2.2.2.7, 2.2.2.8)

    var bidSize: Int { format == .ansi ? 4 : 8 }
    var brefSize: Int { 2 * bidSize }
    public var pageSize: Int { format == .unicode4K ? 4096 : 512 }
    var pageTrailerSize: Int {
        switch format {
        case .ansi: return 12
        case .unicode: return 16
        case .unicode4K: return 24
        }
    }
    /// Where dwCRC is in a page or block trailer: ANSI puts the BID first.
    var trailerCRCOffset: Int { format == .ansi ? 8 : 4 }
    var blockTrailerSize: Int { pageTrailerSize }
    var blockAlignment: Int { format == .unicode4K ? 512 : 64 }
    /// The bytes of a page that hold its entries; cEnt, cEntMax, cbEnt and cLevel follow them.
    public var pageEntryBytes: Int {
        switch format {
        case .ansi: return 496
        case .unicode: return 488
        case .unicode4K: return 4056
        }
    }
    var headerSize: Int { format == .ansi ? 512 : 564 }
    var nbtRefOffset: Int { format == .ansi ? 184 : 216 }
    var bbtRefOffset: Int { format == .ansi ? 192 : 232 }

    /// Reads the layout of `bytes`, or returns nil if they don't start with a PST header.
    public init?(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard bytes.count >= 564, bytes[0] == 0x21, bytes[1] == 0x42, bytes[2] == 0x44, bytes[3] == 0x4E else {
            return nil
        }
        let wVer = Self.read(bytes, at: 10, size: 2)!
        switch wVer {
        case ..<23: format = .ansi
        case 36: format = .unicode4K
        default: format = .unicode
        }
        cryptMethod = bytes[format == .ansi ? 461 : 513]

        var visited = Set<Int>()
        for (refOffset, isBBT) in [(nbtRefOffset, false), (bbtRefOffset, true)] {
            guard let ib = Self.read(bytes, at: refOffset + bidSize, size: bidSize) else {
                continue
            }
            walk(bytes, ib: ib, isBBT: isBBT, depth: 0, visited: &visited)
        }
    }

    private mutating func walk(_ bytes: UnsafeBufferPointer<UInt8>, ib: UInt64, isBBT: Bool, depth: Int, visited: inout Set<Int>) {
        guard depth < 16, ib < UInt64(bytes.count), let page = Int(exactly: ib), page + pageSize <= bytes.count,
              visited.insert(page).inserted else {
            return
        }
        pages.append(page)

        let counts = page + pageEntryBytes
        let cEnt = format == .unicode4K ? Int(Self.read(bytes, at: counts, size: 2)!) : Int(bytes[counts])
        let cbEnt = Int(bytes[counts + (format == .unicode4K ? 4 : 2)])
        let cLevel = Int(bytes[counts + (format == .unicode4K ? 5 : 3)])
        let needed = cLevel > 0 ? bidSize + brefSize : (isBBT ? brefSize + 4 : 0)
        guard cbEnt > 0, cbEnt >= needed, cEnt * cbEnt <= pageEntryBytes else {
            return
        }
        for index in 0 ..< cEnt {
            let entry = page + index * cbEnt
            if cLevel > 0 {
                // BTENTRY: btkey, then the BREF of the page below.
                if let child = Self.read(bytes, at: entry + 2 * bidSize, size: bidSize) {
                    walk(bytes, ib: child, isBBT: isBBT, depth: depth + 1, visited: &visited)
                }
            } else if isBBT {
                // BBTENTRY: the block's BREF, then cb.
                guard let bid = Self.read(bytes, at: entry, size: bidSize),
                      let ib = Self.read(bytes, at: entry + bidSize, size: bidSize),
                      let cb = Self.read(bytes, at: entry + brefSize, size: 2),
                      let offset = Int(exactly: ib), offset < bytes.count,
                      let end = trailerEnd(offset: offset, size: Int(cb)), end <= bytes.count else {
                    continue
                }
                blocks.append(Block(offset: offset, bid: bid, size: Int(cb)))
            }
        }
    }

    /// Where a block's allocation ends: its data and trailer rounded up to the alignment.
    func trailerEnd(offset: Int, size: Int) -> Int? {
        let allocation = (size + blockTrailerSize + blockAlignment - 1) / blockAlignment * blockAlignment
        let (end, overflow) = offset.addingReportingOverflow(allocation)
        return overflow ? nil : end
    }

    static func read(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int, size: Int) -> UInt64? {
        guard offset >= 0, offset <= bytes.count - size else {
            return nil
        }
        var value: UInt64 = 0
        for index in (0 ..< size).reversed() {
            value = value << 8 | UInt64(bytes[offset + index])
        }
        return value
    }

    static func write(_ value: UInt32, to bytes: UnsafeMutableBufferPointer<UInt8>, at offset: Int) {
        guard offset >= 0, offset <= bytes.count - 4 else {
            return
        }
        for index in 0 ..< 4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
        }
    }

    // MARK: - CRCs

    /// [MS-PST] 2.2.2.6: dwCRCPartial covers the 471 bytes from wMagicClient, and dwCRCFull, in Unicode files, the
    /// 516 bytes from wMagicClient.
    public func fixHeader(_ bytes: UnsafeMutableBufferPointer<UInt8>) {
        Self.write(CRC.compute(bytes, from: 8, count: 471), to: bytes, at: 4)
        if format != .ansi {
            Self.write(CRC.compute(bytes, from: 8, count: 516), to: bytes, at: 524)
        }
    }

    /// [MS-PST] 2.2.2.7.1: a page's dwCRC covers everything before its trailer.
    public func fixPage(_ bytes: UnsafeMutableBufferPointer<UInt8>, at page: Int) {
        guard page >= 0, page <= bytes.count - pageSize else {
            return
        }
        let trailer = page + pageSize - pageTrailerSize
        Self.write(CRC.compute(bytes, from: page, count: trailer - page), to: bytes, at: trailer + trailerCRCOffset)
    }

    /// [MS-PST] 2.2.2.8.1: a block's dwCRC covers its cb bytes of stored data.
    public func fixBlock(_ bytes: UnsafeMutableBufferPointer<UInt8>, _ block: Block) {
        guard let end = trailerEnd(offset: block.offset, size: block.size), end <= bytes.count else {
            return
        }
        let trailer = end - blockTrailerSize
        Self.write(CRC.compute(bytes, from: block.offset, count: block.size), to: bytes, at: trailer + trailerCRCOffset)
    }

    /// Corrects every CRC this layout knows of.
    public func fixAll(_ bytes: UnsafeMutableBufferPointer<UInt8>) {
        fixHeader(bytes)
        for page in pages {
            fixPage(bytes, at: page)
        }
        for block in blocks {
            fixBlock(bytes, block)
        }
    }

    // MARK: - Encryption ([MS-PST] 5.1, 5.2)

    /// Whether a block's data is stored encrypted. In the 4 KiB layout a block may also be compressed, so its data
    /// is left as it's stored.
    public func isEncoded(_ block: Block) -> Bool {
        return cryptMethod != 0 && !block.isInternal
    }

    /// Decodes a block's data in place.
    public func decode(_ data: UnsafeMutableBufferPointer<UInt8>, _ block: Block) {
        guard isEncoded(block) else {
            return
        }
        switch cryptMethod {
        case 1: PermutationTables.apply(PermutationTables.decode, to: data)
        case 2: PermutationTables.cyclic(data, key: UInt32(truncatingIfNeeded: block.bid))
        default: break
        }
    }

    /// Encodes a block's data in place: the inverse of `decode`.
    public func encode(_ data: UnsafeMutableBufferPointer<UInt8>, _ block: Block) {
        guard isEncoded(block) else {
            return
        }
        switch cryptMethod {
        case 1: PermutationTables.apply(PermutationTables.encode, to: data)
        // The cyclic method is its own inverse.
        case 2: PermutationTables.cyclic(data, key: UInt32(truncatingIfNeeded: block.bid))
        default: break
        }
    }
}

/// [MS-PST] 5.3: CRC-32 with the reflected polynomial 0xEDB88320, starting from zero and not inverted at the end.
enum CRC {
    static let table: [UInt32] = (0 ..< 256).map { n in
        var c = UInt32(n)
        for _ in 0 ..< 8 {
            c = c & 1 != 0 ? (c >> 1) ^ 0xEDB88320 : c >> 1
        }
        return c
    }

    static func compute(_ bytes: UnsafeMutableBufferPointer<UInt8>, from start: Int, count: Int) -> UInt32 {
        guard start >= 0, count >= 0, start <= bytes.count - count else {
            return 0
        }
        var crc: UInt32 = 0
        for index in start ..< start + count {
            crc = table[Int((crc ^ UInt32(bytes[index])) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }
}
