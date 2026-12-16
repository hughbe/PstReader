/// Changes a PST file the way libFuzzer's custom mutator does, but inside one of the file's structures.
///
/// libFuzzer changes bytes anywhere in its input. In a PST file nearly every such change breaks a page's or a
/// block's CRC, so PstReader rejects the file before it reads the structure that changed. This mutator picks a
/// structure (a block, a heap allocation inside a block, a BTree page or the header), lets libFuzzer change only
/// those bytes, decoded if the block is encrypted, and then corrects the CRCs. Some of the time it changes bytes
/// anywhere, as libFuzzer would, and corrects the CRCs only half of those times, so damaged CRCs are fuzzed too.
public struct PstMutator {
    /// libFuzzer's own mutation, `LLVMFuzzerMutate`: it changes the `size` bytes at `data`, and returns the new size,
    /// which is at most `maxSize`.
    public typealias Mutate = (_ data: UnsafeMutablePointer<UInt8>, _ size: Int, _ maxSize: Int) -> Int

    let mutate: Mutate

    public init(mutate: @escaping Mutate) {
        self.mutate = mutate
    }

    /// What a mutation changes.
    public enum Strategy: Equatable, Sendable {
        /// Bytes anywhere, as libFuzzer would, with the CRCs corrected half of the time.
        case anywhere
        /// One block's decoded data, or one allocation of the heap it holds.
        case block(PstLayout.Block)
        /// A BTree page's entries and counts.
        case page(Int)
        /// The header after its CRC: its version, ROOT, BREFs, free space maps and encryption method.
        case header
        /// One block's decoded data copied over another's.
        case copy(from: PstLayout.Block, to: PstLayout.Block)
    }

    /// Chooses what to change: usually one structure, and a tenth of the time, or if the input isn't a PST file,
    /// bytes anywhere.
    static func strategy(for layout: PstLayout?, random: inout SplitMix64) -> Strategy {
        guard let layout, random.next(100) >= 10 else {
            return .anywhere
        }
        let choice = random.next(100)
        if choice < 60, !layout.blocks.isEmpty {
            return .block(layout.blocks[random.next(layout.blocks.count)])
        } else if choice < 80, !layout.pages.isEmpty {
            return .page(layout.pages[random.next(layout.pages.count)])
        } else if choice < 90 {
            return .header
        } else if choice < 95, layout.blocks.count > 1 {
            let source = layout.blocks[random.next(layout.blocks.count)]
            let target = layout.blocks[random.next(layout.blocks.count)]
            return source == target ? .anywhere : .copy(from: source, to: target)
        }
        return .anywhere
    }

    /// Changes the `size` bytes at `data`, and returns the new size, at most `maxSize`.
    public func mutate(_ data: UnsafeMutablePointer<UInt8>, size: Int, maxSize: Int, seed: UInt32) -> Int {
        var random = SplitMix64(seed: UInt64(seed))
        let bytes = UnsafeMutableBufferPointer(start: data, count: size)
        let layout = PstLayout(UnsafeBufferPointer(bytes))
        switch Self.strategy(for: layout, random: &random) {
        case .anywhere:
            let newSize = mutate(data, size, maxSize)
            if random.next(2) == 0 {
                let bytes = UnsafeMutableBufferPointer(start: data, count: newSize)
                PstLayout(UnsafeBufferPointer(bytes))?.fixAll(bytes)
            }
            return newSize
        case let .block(block):
            mutateBlock(block, in: bytes, layout: layout!, random: &random)
        case let .page(page):
            // The trailer is left as it is.
            mutateRange(bytes, page ..< page + layout!.pageEntryBytes + 6)
            layout!.fixPage(bytes, at: page)
        case .header:
            mutateRange(bytes, 8 ..< layout!.headerSize)
            layout!.fixHeader(bytes)
        case let .copy(source, target):
            copyBlock(from: source, to: target, in: bytes, layout: layout!)
        }
        return size
    }

    /// Changes a block's decoded data, or, if it holds a heap ([MS-PST] 2.3.1), usually one of the heap's
    /// allocations or its page map.
    private func mutateBlock(_ block: PstLayout.Block, in bytes: UnsafeMutableBufferPointer<UInt8>, layout: PstLayout, random: inout SplitMix64) {
        let data = UnsafeMutableBufferPointer(rebasing: bytes[block.offset ..< block.offset + block.size])
        layout.decode(data, block)
        if random.next(4) != 0, let range = Self.heapRange(in: UnsafeBufferPointer(data), random: &random) {
            mutateRange(data, range)
        } else {
            mutateRange(data, 0 ..< data.count)
        }
        layout.encode(data, block)
        layout.fixBlock(bytes, block)
    }

    /// Copies one block's decoded data into another block, as far as it fits, so that a structure turns up where
    /// another was expected.
    private func copyBlock(from source: PstLayout.Block, to target: PstLayout.Block, in bytes: UnsafeMutableBufferPointer<UInt8>, layout: PstLayout) {
        let count = min(source.size, target.size)
        var copied = Array(bytes[source.offset ..< source.offset + source.size])
        copied.withUnsafeMutableBufferPointer { layout.decode($0, source) }
        let data = UnsafeMutableBufferPointer(rebasing: bytes[target.offset ..< target.offset + target.size])
        layout.decode(data, target)
        for index in 0 ..< count {
            data[index] = copied[index]
        }
        layout.encode(data, target)
        layout.fixBlock(bytes, target)
    }

    /// Lets libFuzzer change the bytes in `range`, keeping their count: if it returns fewer, the rest are left
    /// as they were.
    private func mutateRange(_ bytes: UnsafeMutableBufferPointer<UInt8>, _ range: Range<Int>) {
        let range = range.clamped(to: 0 ..< bytes.count)
        guard !range.isEmpty else {
            return
        }
        var scratch = Array(bytes[range])
        let newCount = scratch.withUnsafeMutableBufferPointer { mutate($0.baseAddress!, $0.count, $0.count) }
        for index in 0 ..< min(newCount, range.count) {
            bytes[range.lowerBound + index] = scratch[index]
        }
    }

    /// [MS-PST] 2.3.1.2, 2.3.1.5: a heap's first block starts with an HNHDR, whose ibHnpm points to the page map
    /// and whose bSig is 0xEC. The page map's rgibAlloc gives where each allocation starts, and where the last
    /// one ends. Returns one allocation, or a quarter of the time the page map itself.
    static func heapRange(in data: UnsafeBufferPointer<UInt8>, random: inout SplitMix64) -> Range<Int>? {
        guard data.count >= 12, data[2] == 0xEC,
              let ibHnpm = PstLayout.read(data, at: 0, size: 2).map(Int.init),
              let cAlloc = PstLayout.read(data, at: ibHnpm, size: 2).map(Int.init),
              cAlloc > 0, ibHnpm + 4 + 2 * (cAlloc + 1) <= data.count else {
            return nil
        }
        if random.next(4) == 0 {
            return ibHnpm ..< ibHnpm + 4 + 2 * (cAlloc + 1)
        }
        let index = random.next(cAlloc)
        let start = Int(PstLayout.read(data, at: ibHnpm + 4 + 2 * index, size: 2)!)
        let end = Int(PstLayout.read(data, at: ibHnpm + 6 + 2 * index, size: 2)!)
        guard start < end, end <= data.count else {
            return nil
        }
        return start ..< end
    }
}

/// A small, seeded random number generator, so that a seed always makes the same change.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    /// A number from 0 to `bound` - 1.
    mutating func next(_ bound: Int) -> Int {
        return Int(next() % UInt64(bound))
    }
}
