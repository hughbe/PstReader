"""Writes PST files from a description of their folders, messages, recipients, attachments and named properties.

The writer follows [MS-PST] revision 11.2, and Outlook 97's and 98's Personal Folders provider where
SpecDifferences.md says Outlook differs: it writes the nodes, folders and table templates MSPST32 writes in a new
file, no recipient table for a message without recipients, and a message's PidTagMessageStatus only in its folder's
contents table.

A `Store` says what the file holds and a `Layout` says how it's laid out. The layout's defaults are what Outlook
writes. Its other values make shapes Outlook rarely or never writes, all of which MS-PST allows: BTrees with few
entries to a page, data blocks smaller than they need be, subnode trees with SIBLOCKs, heaps spread over many
blocks, BTHs with index levels, row matrices in subnodes, blocks in any order with free space between them, and
blocks shared between nodes. The one exception is `pad_row_blocks`, which can write row matrices MS-PST calls
corrupt.

`write(store, layout)` returns the file's bytes.
"""
import binascii
import random
import struct
from dataclasses import dataclass, field, replace
from typing import Optional

# -- Property types ([MS-OXCDATA] 2.11.1)

PT_SHORT, PT_LONG, PT_FLOAT, PT_DOUBLE, PT_CURRENCY, PT_APPTIME = 0x0002, 0x0003, 0x0004, 0x0005, 0x0006, 0x0007
PT_ERROR, PT_BOOLEAN, PT_OBJECT, PT_LONGLONG, PT_STRING8, PT_UNICODE = 0x000A, 0x000B, 0x000D, 0x0014, 0x001E, 0x001F
PT_SYSTIME, PT_CLSID, PT_BINARY = 0x0040, 0x0048, 0x0102
MV = 0x1000

# The size of each fixed-size type's value.
FIXED_SIZE = {PT_SHORT: 2, PT_LONG: 4, PT_FLOAT: 4, PT_ERROR: 4, PT_BOOLEAN: 1, PT_DOUBLE: 8, PT_CURRENCY: 8,
              PT_APPTIME: 8, PT_LONGLONG: 8, PT_SYSTIME: 8, PT_CLSID: 16}
VARIABLE = {PT_STRING8, PT_UNICODE, PT_BINARY}
SCALAR_TYPES = sorted(FIXED_SIZE) + sorted(VARIABLE)
MV_TYPES = [MV | t for t in (PT_SHORT, PT_LONG, PT_FLOAT, PT_DOUBLE, PT_CURRENCY, PT_APPTIME, PT_LONGLONG,
                              PT_SYSTIME, PT_CLSID, PT_STRING8, PT_UNICODE, PT_BINARY)]
ALL_TYPES = SCALAR_TYPES + MV_TYPES

PS_MAPI = bytes.fromhex("2803020000000000C000000000000046")
PS_PUBLIC_STRINGS = bytes.fromhex("2903020000000000C000000000000046")

# Node types ([MS-PST] 2.2.2.1).
NT_HID, NT_INTERNAL, NT_NORMAL_FOLDER, NT_SEARCH_FOLDER, NT_NORMAL_MESSAGE, NT_ATTACHMENT = 0x00, 0x01, 0x02, 0x03, 0x04, 0x05
NT_ASSOC_MESSAGE, NT_HIERARCHY_TABLE, NT_CONTENTS_TABLE, NT_ASSOC_CONTENTS_TABLE, NT_LTP = 0x08, 0x0D, 0x0E, 0x0F, 0x1F

NID_MESSAGE_STORE, NID_NAME_TO_ID_MAP, NID_ROOT_FOLDER = 0x21, 0x61, 0x122
NID_RECIPIENT_TABLE, NID_ATTACHMENT_TABLE = 0x692, 0x671


def nid(node_type, index):
    return index << 5 | node_type


# -- Checksums and encoding ([MS-PST] 5.1 to 5.5)

def crc(data):
    # [MS-PST] 5.3: CRC-32 with a 0 seed and no final XOR, which is zlib's CRC with both inverted.
    return binascii.crc32(bytes(data), 0xFFFFFFFF) ^ 0xFFFFFFFF


def signature(ib, bid):
    # [MS-PST] 5.5
    ib = (ib ^ bid) & 0xFFFFFFFF
    return ((ib >> 16) ^ ib) & 0xFFFF


# [MS-PST] 5.1 mpbbCrypt: the substitution tables R, S and I.
_R = bytes.fromhex(
    "41361362a8216ebbf416cc047f64e85d1ef2cb2a74c55e35d295479e962d9a884c7d843fdbac31b6485ff6c4d8398be7233b388ec8c1df25b1"
    "20a546604e9cfbaad35651457c550007c92b9d859b09a08fadb30f63ab894bd7a7155a716642bf264a6b98faea7753b270052cfd593a867e"
    "ce06eb827857c78d43afb41cd45bcde2e9274fc3087280cfb0eff5286dbe304d3492d50e3c2232e5e4f99fc2d10a8112e1ee918376e397e6"
    "618a1779a4b7dc907a5c8c02a6ca69de501a1193b9528758fced1d37491b6ae0293399bd6cd994f340546ff0c673b8d63e6518441fdd6710"
    "f10c19ecae03a1147ba90bfff8a3c0a201f72ebc2468750dfeba2fb5d0da3d")
_S = bytes.fromhex(
    "14530f56b3c87a9ceb65481716159f02cc547c83000d0c0ba262a876dbd9edc7c5a4dcac8574d6d0a79bae9a967166c36399b8dd73928e84"
    "7da55ed15d93b1575150808952944f4e0a6bbc8d7f6e47464140440111cb033ff7f4e1a98f3c3af9fbf0193082092ec99da08649ee6f4d6d"
    "c42d813425871b88aafc06a11238fd4c4272641337246a757743ffe6b44b365ce4d8353d45b92cecb7312b290768a30e697b189e2139be28"
    "1a5b78f523ca2ab0af3efe048ce7e5983295d3f64ae8a6eae9f3d52f7020f21f0567ad5510cecde3273bdabad7c226d4911dd21c2233f8fa"
    "f15aefcf90b68bb5bdc0bf08971e6ce261e0c6c159abbb58de5fdf60797eb28a")
_I = bytes(sorted(range(256), key=lambda c: _R[c]))
assert all(_I[_R[c]] == c for c in range(256))
# NDB_CRYPT_PERMUTE encodes with R and decodes with I.
_PERMUTE = _R


def encode_block(data, method, bid):
    """A data block's bytes as stored, under bCryptMethod `method` ([MS-PST] 5.1, 5.2)."""
    if method == 0:
        return bytes(data)
    if method == 1:
        return bytes(data).translate(_PERMUTE)
    # NDB_CRYPT_CYCLIC is its own inverse. Its key is the lower DWORD of the block's BID.
    w = (bid ^ (bid >> 16)) & 0xFFFF
    out = bytearray(len(data))
    for i, c in enumerate(data):
        lo, hi = w & 0xFF, w >> 8
        b = _R[(c + lo) & 0xFF]
        b = _S[(b + hi) & 0xFF]
        b = _I[(b - hi) & 0xFF]
        out[i] = (b - lo) & 0xFF
        w = (w + 1) & 0xFFFF
    return bytes(out)


# -- What a file holds

@dataclass
class NamedProperty:
    """A name in the Name-to-ID-Map ([MS-PST] 2.4.7): a property set GUID, and a number or a string."""
    guid: bytes
    lid: Optional[int] = None
    name: Optional[str] = None


@dataclass
class Recipient:
    """A recipient: a row of its message's recipient table. `props` maps a property ID to (type, value)."""
    props: dict


@dataclass
class Attachment:
    props: dict
    # An embedded message, stored as the attachment's PidTagAttachDataObject.
    embedded: Optional["Message"] = None


@dataclass
class Message:
    props: dict
    recipients: list = field(default_factory=list)
    attachments: list = field(default_factory=list)
    # PidTagMessageStatus, which Outlook keeps only in the folder's contents table.
    status: Optional[int] = None


@dataclass
class Folder:
    name: str
    props: dict = field(default_factory=dict)
    subfolders: list = field(default_factory=list)
    messages: list = field(default_factory=list)
    associated: list = field(default_factory=list)


@dataclass
class Store:
    """A file's contents. `folders` are the subfolders of Top of Personal Folders, beside Outlook's own. Named
    property IDs are 0x8000 and up, in the order of `named`."""
    display_name: str = "Personal Folders"
    folders: list = field(default_factory=list)
    named: list = field(default_factory=list)
    props: dict = field(default_factory=dict)
    record_key: bytes = bytes.fromhex("07000000000000408000484152484E53")


@dataclass
class Layout:
    """How a file is laid out. The defaults are what Outlook 97 writes."""
    unicode: bool = False
    crypt: int = 1
    # Entries in each BTree page, at most: a leaf page, then a branch page. None fills each page.
    nbt_leaf: Optional[int] = None
    bbt_leaf: Optional[int] = None
    branch: Optional[int] = None
    page_bid_step: int = 1
    # The most data a data tree's block holds, and the most entries an XBLOCK or XXBLOCK holds.
    block_size: Optional[int] = None
    xblock_entries: Optional[int] = None
    # The most entries an SLBLOCK holds. More entries than that make an SIBLOCK.
    slblock_entries: Optional[int] = None
    # The most bytes a heap block holds, and the most allocations in each.
    heap_block_size: Optional[int] = None
    heap_allocations: Optional[int] = None
    # The most records a BTH's leaf allocation holds, and the most an index allocation holds.
    bth_leaf: Optional[int] = None
    bth_index: Optional[int] = None
    # Whether a table's rows are in a subnode even when they'd fit in its heap.
    rows_in_subnode: bool = False
    # Whether each block of a heap but the last is the size of a whole block, with free space after its page
    # map, as Outlook writes them.
    pad_heap_blocks: bool = True
    # Whether each block of a row matrix in a subnode but the last is padded to the block's size. MS-PST 2.3.4.4
    # requires it, so a file written without it is corrupt.
    pad_row_blocks: bool = True
    # Whether an empty multi-valued string or binary value is stored as a count of 0, rather than as HNID 0.
    empty_mv_counted: bool = False
    # The name-to-ID map's bucket count.
    buckets: int = 251
    # Whether identical data blocks, such as empty tables, are stored once and shared, as Outlook does.
    share_blocks: bool = True
    # Each node index is this much more than the last one of its type. Outlook counts up by 1.
    nid_step: int = 1
    # Shuffles the order of blocks in the file, heap allocations, table columns' places in a row, and rows in a
    # row matrix, and leaves free space between blocks. 0 keeps Outlook's order.
    seed: int = 0
    # Free space between blocks, at most this many 64-byte units, when `seed` isn't 0.
    gaps: int = 0


class LayoutError(Exception):
    """The layout can't hold the description, for example a table row wider than a block."""


# -- The node database ([MS-PST] 2.2)

class Format:
    def __init__(self, unicode):
        self.unicode = unicode
        self.bid = 8 if unicode else 4
        self.page_trailer = 16 if unicode else 12
        self.block_trailer = 16 if unicode else 12
        self.max_block = 8192 - self.block_trailer
        self.entries_bytes = 488 if unicode else 496
        self.nbt_entry = 32 if unicode else 16
        self.bbt_entry = 24 if unicode else 12
        self.bt_entry = 24 if unicode else 12
        self.sl_header = 8 if unicode else 4
        self.sl_entry = 24 if unicode else 12
        self.si_entry = 16 if unicode else 8
        self.xblock_max = (self.max_block - 8) // self.bid
        self.slblock_max = (self.max_block - self.sl_header) // self.sl_entry
        self.siblock_max = (self.max_block - self.sl_header) // self.si_entry

    def pack_bid(self, bid):
        return struct.pack("<Q" if self.unicode else "<I", bid)

    def pack_nid(self, nid_):
        # Unicode files pad a NID in an NBT entry or subnode entry to 8 bytes.
        return struct.pack("<Q" if self.unicode else "<I", nid_)


AMAP_SPAN = 496 * 8 * 64          # bytes each AMap covers
PMAP_SPAN = 8 * AMAP_SPAN         # bytes each PMap covers
FIRST_AMAP, FIRST_PMAP = 0x4400, 0x4600


class Block:
    __slots__ = ("bid", "data", "refs", "ib")

    def __init__(self, bid, data):
        self.bid, self.data, self.refs, self.ib = bid, bytes(data), 1, None

    @property
    def internal(self):
        return bool(self.bid & 2)


class NodeDatabase:
    def __init__(self, layout):
        self.layout = layout
        self.fmt = Format(layout.unicode)
        self.blocks = {}
        self.shared = {}
        self.nodes = {}
        self.next_bid = 4
        self.block_size = min(layout.block_size or self.fmt.max_block, self.fmt.max_block)
        self.xblock_entries = min(layout.xblock_entries or self.fmt.xblock_max, self.fmt.xblock_max)
        self.slblock_entries = min(layout.slblock_entries or self.fmt.slblock_max, self.fmt.slblock_max)

    def ref(self, bid):
        if bid:
            self.blocks[bid].refs += 1
        return bid

    def block(self, data, internal=False):
        """A new block holding `data`, or the block already holding it when blocks are shared. Returns its BID,
        which the caller then refers to once."""
        if len(data) > self.fmt.max_block:
            raise LayoutError(f"a block of {len(data)} bytes")
        if not internal and self.layout.share_blocks and bytes(data) in self.shared:
            return self.ref(self.shared[bytes(data)])
        bid = self.next_bid | (2 if internal else 0)
        self.next_bid += 4
        self.blocks[bid] = Block(bid, data)
        if not internal and self.layout.share_blocks:
            self.shared[bytes(data)] = bid
        return self.ref(bid)

    def data_tree(self, pieces):
        """A data tree whose data blocks hold `pieces`, in order: a data block, or an XBLOCK or XXBLOCK over them
        ([MS-PST] 2.2.2.8.3). Returns the root's BID."""
        if len(pieces) == 1:
            return self.block(pieces[0])
        # An XXBLOCK holds at most as many XBLOCKs as an XBLOCK holds blocks, so a tree too large for the
        # layout's fanout gets a larger one.
        fanout = self.xblock_entries
        while fanout * fanout < len(pieces):
            fanout += 1
        if fanout > self.fmt.xblock_max:
            raise LayoutError(f"a data tree of {len(pieces)} blocks")
        leaves = [(self.block(p), len(p)) for p in pieces]
        if len(leaves) <= fanout:
            return self._xblock(1, leaves)
        xblocks = [(self._xblock(1, leaves[i:i + fanout]), sum(n for _, n in leaves[i:i + fanout]))
                   for i in range(0, len(leaves), fanout)]
        return self._xblock(2, xblocks)

    def _xblock(self, level, children):
        total = sum(n for _, n in children)
        data = struct.pack("<BBHI", 1, level, len(children), total) + b"".join(self.fmt.pack_bid(b) for b, _ in children)
        return self.block(data, internal=True)

    def value_tree(self, data):
        """A data tree holding `data`, split into blocks of the layout's block size."""
        size = self.block_size
        pieces = [data[i:i + size] for i in range(0, len(data), size)] or [b""]
        return self.data_tree(pieces)

    def subnode_tree(self, entries):
        """An SLBLOCK, or an SIBLOCK over SLBLOCKs, holding (nid, bidData, bidSub) entries ([MS-PST] 2.2.2.8.3.3).
        Returns its BID, or 0 if there are no entries."""
        if not entries:
            return 0
        entries = sorted(entries)
        fmt = self.fmt
        fanout = self.slblock_entries
        chunks = [entries[i:i + fanout] for i in range(0, len(entries), fanout)]
        if len(chunks) > fmt.siblock_max:
            raise LayoutError(f"a subnode tree of {len(chunks)} SLBLOCKs")
        slblocks = []
        for chunk in chunks:
            data = struct.pack("<BBH", 2, 0, len(chunk)) + (b"\0" * 4 if fmt.unicode else b"")
            for nid_, data_bid, sub_bid in chunk:
                data += fmt.pack_nid(nid_) + fmt.pack_bid(data_bid) + fmt.pack_bid(sub_bid)
            slblocks.append((chunk[0][0], self.block(data, internal=True)))
        if len(slblocks) == 1:
            return slblocks[0][1]
        data = struct.pack("<BBH", 2, 1, len(slblocks)) + (b"\0" * 4 if fmt.unicode else b"")
        for nid_, bid in slblocks:
            data += fmt.pack_nid(nid_) + fmt.pack_bid(bid)
        return self.block(data, internal=True)

    def node(self, nid_, data_bid, sub_bid=0, parent=0):
        assert nid_ not in self.nodes, hex(nid_)
        self.nodes[nid_] = (data_bid, sub_bid, parent)

    # -- Writing the file

    def write(self, header_fields):
        layout, fmt = self.layout, self.fmt
        rng = random.Random(layout.seed)

        # The BTrees' shapes: each level's pages, as lists of entry indices.
        nbt_keys = sorted(self.nodes)
        bbt_keys = sorted(self.blocks)
        nbt_leaf = max(1, min(layout.nbt_leaf or 999, fmt.entries_bytes // fmt.nbt_entry))
        bbt_leaf = max(1, min(layout.bbt_leaf or 999, fmt.entries_bytes // fmt.bbt_entry))
        branch = max(2, min(layout.branch or 999, fmt.entries_bytes // fmt.bt_entry))

        def shape(count, leaf):
            levels = [[(i, min(i + leaf, count)) for i in range(0, max(count, 1), leaf)]]
            while len(levels[-1]) > 1:
                below = len(levels[-1])
                levels.append([(i, min(i + branch, below)) for i in range(0, below, branch)])
            return levels

        # MSPST32 reads a BTree of at most 8 levels, the leaves and 7 levels above them, so a tree the layout's
        # fanout would make deeper gets a larger fanout.
        def bounded(count, leaf):
            nonlocal branch
            while len(shape(count, leaf)) > 8:
                branch += 1
            return shape(count, leaf)

        nbt_shape, bbt_shape = bounded(len(nbt_keys), nbt_leaf), bounded(len(bbt_keys), bbt_leaf)
        pages = []
        for kind, levels in (("bbt", bbt_shape), ("nbt", nbt_shape)):
            for level, ranges in enumerate(levels):
                for r in ranges:
                    pages.append({"kind": kind, "level": level, "range": r, "ib": None, "bid": None})
        next_page_bid = layout.page_bid_step if layout.page_bid_step % 4 else 4
        for page in pages:
            page["bid"] = next_page_bid
            next_page_bid += layout.page_bid_step

        # Place pages and blocks. Outlook's order is blocks in the order they were made, then pages.
        items = [("block", b) for b in sorted(self.blocks.values(), key=lambda b: b.bid)] + [("page", p) for p in pages]
        if layout.seed:
            rng.shuffle(items)
        cursor = FIRST_PMAP + 512
        for kind, item in items:
            if layout.seed and layout.gaps:
                cursor += 64 * rng.randrange(layout.gaps + 1)
            if kind == "block":
                size, align = (len(item.data) + fmt.block_trailer + 63) // 64 * 64, 64
            else:
                size, align = 512, 512
            cursor = _place(cursor, size, align)
            if kind == "block":
                item.ib = cursor
            else:
                item["ib"] = cursor
            cursor += size
        eof = (cursor + 511) // 512 * 512
        sections = (eof - FIRST_AMAP + AMAP_SPAN - 1) // AMAP_SPAN
        if sections > 128:
            raise LayoutError("a file needing an FMap")

        out = bytearray(eof)

        # Blocks.
        for block in self.blocks.values():
            stored = block.data if block.internal else encode_block(block.data, layout.crypt, block.bid & 0xFFFFFFFF)
            ib = block.ib
            out[ib:ib + len(stored)] = stored
            trailer = ib + (len(stored) + fmt.block_trailer + 63) // 64 * 64 - fmt.block_trailer
            sig = signature(ib, block.bid)
            if fmt.unicode:
                struct.pack_into("<HHIQ", out, trailer, len(stored), sig, crc(stored), block.bid)
            else:
                struct.pack_into("<HHII", out, trailer, len(stored), sig, block.bid, crc(stored))

        # BTree pages.
        def fill(levels, kind, keys, entry_bytes):
            ptype = 0x81 if kind == "nbt" else 0x80
            mine = [p for p in pages if p["kind"] == kind]
            by_level = [[p for p in mine if p["level"] == level] for level in range(len(levels))]
            for level, level_pages in enumerate(by_level):
                for page in level_pages:
                    lo, hi = page["range"]
                    body = bytearray(fmt.entries_bytes)
                    if level == 0:
                        size = entry_bytes
                        for i, key in enumerate(keys[lo:hi]):
                            body[i * size:(i + 1) * size] = self._leaf_entry(kind, key)
                    else:
                        size = fmt.bt_entry
                        for i, child in enumerate(by_level[level - 1][lo:hi]):
                            first = keys[child["first"]] if keys else 0
                            body[i * size:(i + 1) * size] = fmt.pack_bid(first) + fmt.pack_bid(child["bid"]) + fmt.pack_bid(child["ib"])
                    page["first"] = lo if level == 0 else by_level[level - 1][lo]["first"]
                    count = hi - lo if keys or level else 0
                    meta = struct.pack("<BBBB", count, fmt.entries_bytes // size, size, level)
                    self._page(out, page["ib"], page["bid"], ptype, bytes(body) + meta + (b"\0" * 4 if fmt.unicode else b""))
            return by_level[-1][0]

        bbt_root = fill(bbt_shape, "bbt", bbt_keys, fmt.bbt_entry)
        nbt_root = fill(nbt_shape, "nbt", nbt_keys, fmt.nbt_entry)

        # Allocation maps. Space past the end of the file is marked allocated, as Outlook does.
        used = bytearray(eof // 64 + 1)

        def mark(ib, size):
            for unit in range(ib // 64, (ib + size + 63) // 64):
                used[unit] = 1

        for block in self.blocks.values():
            mark(block.ib, (len(block.data) + fmt.block_trailer + 63) // 64 * 64)
        for page in pages:
            mark(page["ib"], 512)
        free = 0
        for section in range(sections):
            amap = FIRST_AMAP + section * AMAP_SPAN
            mark(amap, 512)
            if section % 8 == 0:
                mark(amap + 512, 512)
        for section in range(sections):
            amap = FIRST_AMAP + section * AMAP_SPAN
            bits = bytearray(496)
            for i in range(496 * 8):
                unit = amap // 64 + i
                if unit >= eof // 64 or used[unit]:
                    bits[i // 8] |= 0x80 >> (i % 8)
                else:
                    free += 64
            body = bytes(bits) if fmt.unicode else b"\0" * 4 + bytes(bits)
            self._page(out, amap, amap, 0x84, body, sig=0)
            if section % 8 == 0:
                body = b"\xff" * 496 if fmt.unicode else b"\0" * 4 + b"\xff" * 496
                self._page(out, amap + 512, amap + 512, 0x83, body, sig=0)

        root = {
            "ibFileEof": eof, "ibAMapLast": FIRST_AMAP + (sections - 1) * AMAP_SPAN, "cbAMapFree": free,
            "cbPMapFree": 0, "nbt": (nbt_root["bid"], nbt_root["ib"]), "bbt": (bbt_root["bid"], bbt_root["ib"]),
        }
        header = _header(fmt, layout, root, self.next_bid, next_page_bid, header_fields)
        out[:len(header)] = header
        return bytes(out)

    def _leaf_entry(self, kind, key):
        fmt = self.fmt
        if kind == "nbt":
            data_bid, sub_bid, parent = self.nodes[key]
            entry = fmt.pack_nid(key) + fmt.pack_bid(data_bid) + fmt.pack_bid(sub_bid) + struct.pack("<I", parent)
            return entry + (b"\0" * 4 if fmt.unicode else b"")
        block = self.blocks[key]
        entry = fmt.pack_bid(block.bid) + fmt.pack_bid(block.ib) + struct.pack("<HH", len(block.data), block.refs)
        return entry + (b"\0" * 4 if fmt.unicode else b"")

    def _page(self, out, ib, bid, ptype, body, sig=None):
        fmt = self.fmt
        assert len(body) == 512 - fmt.page_trailer
        wsig = signature(ib, bid) if sig is None else sig
        out[ib:ib + len(body)] = body
        if fmt.unicode:
            struct.pack_into("<BBHIQ", out, ib + 496, ptype, ptype, wsig, crc(body), bid)
        else:
            struct.pack_into("<BBHII", out, ib + 500, ptype, ptype, wsig, bid, crc(body))


def _map_pages(lo, hi):
    """The AMap and PMap pages that overlap [lo, hi)."""
    section = max(0, (lo - FIRST_AMAP) // AMAP_SPAN)
    while FIRST_AMAP + section * AMAP_SPAN < hi:
        amap = FIRST_AMAP + section * AMAP_SPAN
        end = amap + (1024 if section % 8 == 0 else 512)
        if end > lo:
            yield amap, end
        section += 1


def _place(cursor, size, align):
    pos = (cursor + align - 1) // align * align
    while True:
        clash = next(_map_pages(pos, pos + size), None)
        if clash is None:
            return pos
        pos = (clash[1] + align - 1) // align * align


def _header(fmt, layout, root, next_bid, next_page_bid, fields):
    h = bytearray(564 if fmt.unicode else 512)
    h[0:4] = b"!BDN"
    struct.pack_into("<HHHBB", h, 8, 0x4D53, 23 if fmt.unicode else 14, 19, 1, 1)
    rgnid = struct.pack("<32I", *fields["rgnid"])
    if fmt.unicode:
        struct.pack_into("<QQI", h, 24, 0, next_page_bid, fields["dwUnique"])
        h[44:172] = rgnid
        struct.pack_into("<IQQQQQQQQBBH", h, 180, 0, root["ibFileEof"], root["ibAMapLast"], root["cbAMapFree"],
                         root["cbPMapFree"], root["nbt"][0], root["nbt"][1], root["bbt"][0], root["bbt"][1], 1, 0, 0)
        h[256:512] = b"\xff" * 256
        h[512], h[513] = 0x80, layout.crypt
        struct.pack_into("<Q", h, 516, next_bid)
        struct.pack_into("<I", h, 4, crc(h[8:8 + 471]))
        struct.pack_into("<I", h, 524, crc(h[8:8 + 516]))
    else:
        struct.pack_into("<III", h, 24, next_bid, next_page_bid, fields["dwUnique"])
        h[36:164] = rgnid
        struct.pack_into("<IIIIIIIIIBBH", h, 164, 0, root["ibFileEof"], root["ibAMapLast"], root["cbAMapFree"],
                         root["cbPMapFree"], root["nbt"][0], root["nbt"][1], root["bbt"][0], root["bbt"][1], 1, 0, 0)
        h[204:460] = b"\xff" * 256
        h[460], h[461] = 0x80, layout.crypt
        struct.pack_into("<I", h, 4, crc(h[8:8 + 471]))
    return bytes(h)


# -- Heaps, BTHs, property contexts and table contexts ([MS-PST] 2.3)

MAX_ALLOCATION = 3580


def _fill_level(free):
    for level, bound in enumerate((3584, 2560, 2048, 1792, 1536, 1280, 1024, 768, 512, 256, 128, 64, 32, 16, 8)):
        if free >= bound:
            return level
    return 15


class Heap:
    """A heap on a node ([MS-PST] 2.3.1). Allocations are reserved with their sizes, placed, and then filled, so
    that an allocation can hold the HIDs of others."""

    def __init__(self, ndb, client_sig, rng):
        self.ndb, self.client_sig, self.rng = ndb, client_sig, rng
        self.sizes, self.data, self.hids = [], [], None
        self.root = None

    def reserve(self, size):
        assert 0 < size <= MAX_ALLOCATION, size
        self.sizes.append(size)
        self.data.append(None)
        return len(self.sizes) - 1

    def hid(self, handle):
        return self.hids[handle]

    def place(self):
        layout, fmt = self.ndb.layout, self.ndb.fmt
        capacity = min(layout.heap_block_size or fmt.max_block, fmt.max_block)
        capacity = max(capacity, 66 + MAX_ALLOCATION + 6 + 4)
        per_block = layout.heap_allocations or 0xFFFF
        order = list(range(len(self.sizes)))
        if layout.seed:
            self.rng.shuffle(order)
        self.layout_blocks = [[]]
        self.hids = [None] * len(self.sizes)
        for handle in order:
            block = self.layout_blocks[-1]
            index = len(self.layout_blocks) - 1
            used = _heap_header_size(index) + sum(self.sizes[h] for h in block) + self.sizes[handle]
            map_size = 4 + 2 * (len(block) + 2)
            if block and (len(block) >= per_block or used + 1 + map_size > capacity):
                self.layout_blocks.append([])
                block = self.layout_blocks[-1]
                index += 1
            block.append(handle)
            self.hids[handle] = index << 16 | len(block) << 5

    def fill(self, handle, data):
        assert len(data) == self.sizes[handle], (len(data), self.sizes[handle])
        self.data[handle] = bytes(data)

    def blocks(self):
        built = []
        for index, block in enumerate(self.layout_blocks):
            body = bytearray(_heap_header_size(index))
            offsets = [len(body)]
            for handle in block:
                body += self.data[handle]
                offsets.append(len(body))
            if len(body) % 2:
                body += b"\0"
            ib_hnpm = len(body)
            body += struct.pack("<HH", len(block), 0) + b"".join(struct.pack("<H", o) for o in offsets)
            struct.pack_into("<H", body, 0, ib_hnpm)
            built.append(body)
        free = [self.ndb.fmt.max_block - len(b) for b in built]
        levels = [_fill_level(f) for f in free]
        if self.ndb.layout.pad_heap_blocks:
            built = [b.ljust(self.ndb.fmt.max_block, b"\0") if i < len(built) - 1 else b for i, b in enumerate(built)]
        first = built[0]
        struct.pack_into("<BBI", first, 2, 0xEC, self.client_sig, self.hid(self.root) if self.root is not None else 0)
        first[8:12] = _fill_bytes(levels[0:8], 4)
        for index in range(8, len(built), 128):
            built[index][2:66] = _fill_bytes(levels[index:index + 128], 64)
        return [bytes(b) for b in built]

    def write(self):
        """Writes the heap's blocks, and returns the BID of its data tree."""
        return self.ndb.data_tree(self.blocks())


def _heap_header_size(index):
    if index == 0:
        return 12
    if index == 8 or (index >= 136 and (index - 8) % 128 == 0):
        return 66
    return 2


def _fill_bytes(levels, size):
    levels = levels + [0] * (size * 2 - len(levels))
    return bytes(levels[2 * i] | levels[2 * i + 1] << 4 for i in range(size))


def _key(record):
    return int.from_bytes(record[0], "little")


class BTreeOnHeap:
    """A BTH's allocations ([MS-PST] 2.3.2): reserved in its heap, then filled once the heap is placed."""

    def __init__(self, heap, cb_key, cb_ent, records):
        layout = heap.ndb.layout
        self.heap, self.cb_key, self.cb_ent = heap, cb_key, cb_ent
        self.records = sorted(records, key=_key)
        self.header = heap.reserve(8)
        leaf = max(1, min(layout.bth_leaf or 9999, MAX_ALLOCATION // (cb_key + cb_ent)))
        index = max(2, min(layout.bth_index or 9999, MAX_ALLOCATION // (cb_key + 4)))
        self.levels = []
        if not self.records:
            return
        groups = [self.records[i:i + leaf] for i in range(0, len(self.records), leaf)]
        self.levels.append([(g, heap.reserve(len(g) * (cb_key + cb_ent))) for g in groups])
        while len(self.levels[-1]) > 1:
            below = self.levels[-1]
            groups = [below[i:i + index] for i in range(0, len(below), index)]
            self.levels.append([(g, heap.reserve(len(g) * (cb_key + 4))) for g in groups])

    def fill(self):
        heap = self.heap
        for level, nodes in enumerate(self.levels):
            for group, handle in nodes:
                if level == 0:
                    data = b"".join(k + v for k, v in group)
                else:
                    data = b"".join(self._first(child) + struct.pack("<I", heap.hid(h)) for child, h in group)
                heap.fill(handle, data)
        root = heap.hid(self.levels[-1][0][1]) if self.levels else 0
        heap.fill(self.header, struct.pack("<BBBBI", 0xB5, self.cb_key, self.cb_ent, max(0, len(self.levels) - 1), root))

    def _first(self, group):
        item = group[0]
        while isinstance(item, tuple) and isinstance(item[0], list):
            item = item[0][0]
        return item[0]


def encode_value(ptype, value, unicode, empty_mv_counted=False):
    """A value's bytes as a heap allocation or subnode holds them ([MS-PST] 2.3.3.4, [MS-OXCDATA] 2.11.1)."""
    if ptype & MV:
        base = ptype & ~MV
        if base in VARIABLE:
            if not value and not empty_mv_counted:
                return b""
            items = [encode_value(base, v, unicode) for v in value]
            offset = 4 + 4 * len(items)
            out = struct.pack("<I", len(items))
            for item in items:
                out += struct.pack("<I", offset)
                offset += len(item)
            return out + b"".join(items)
        return b"".join(encode_value(base, v, unicode) for v in value)
    if ptype == PT_SHORT:
        return struct.pack("<h", value)
    if ptype == PT_LONG:
        return struct.pack("<i", value)
    if ptype == PT_ERROR:
        return struct.pack("<I", value)
    if ptype == PT_FLOAT:
        return struct.pack("<f", value)
    if ptype in (PT_DOUBLE, PT_APPTIME):
        return struct.pack("<d", value)
    if ptype in (PT_CURRENCY, PT_LONGLONG):
        return struct.pack("<q", value)
    if ptype == PT_SYSTIME:
        return struct.pack("<Q", value)
    if ptype == PT_BOOLEAN:
        return struct.pack("<B", 1 if value else 0)
    if ptype == PT_CLSID:
        assert len(value) == 16
        return bytes(value)
    if ptype == PT_STRING8:
        return bytes(value)
    if ptype == PT_UNICODE:
        return value.encode("utf-16-le")
    if ptype == PT_BINARY:
        return bytes(value)
    raise ValueError(f"type {ptype:#x}")


class Subnodes:
    """The subnodes of one node: its large values, tables and attachments ([MS-PST] 2.2.2.8.3.3)."""

    def __init__(self, ndb, counters):
        self.ndb, self.counters = ndb, counters
        self.entries = []

    def add(self, nid_, data_bid, sub_bid=0):
        self.entries.append((nid_, data_bid, sub_bid))
        return nid_

    def value(self, data):
        """A subnode holding a value too large for a heap."""
        return self.add(self.counters.next(NT_LTP), self.ndb.value_tree(data))

    def write(self):
        return self.ndb.subnode_tree(self.entries)


class Counters:
    """The next node index of each type, as the header's rgnid keeps them."""

    def __init__(self, step):
        self.step = step
        self.rgnid = [0x400] * 32
        self.rgnid[NT_SEARCH_FOLDER] = 0x4000
        self.rgnid[NT_NORMAL_MESSAGE] = 0x10000
        self.rgnid[NT_ASSOC_MESSAGE] = 0x8000

    def next(self, node_type):
        self.rgnid[node_type] += self.step
        return nid(node_type, self.rgnid[node_type])


def _stored(ptype, value, unicode, empty_mv_counted):
    """How a value is stored: ('inline', int) for one that fits in a PC record, or ('bytes', data)."""
    if ptype in (PT_SHORT, PT_LONG, PT_FLOAT, PT_ERROR, PT_BOOLEAN):
        raw = encode_value(ptype, value, unicode)
        return "inline", int.from_bytes(raw.ljust(4, b"\0"), "little")
    return "bytes", encode_value(ptype, value, unicode, empty_mv_counted)


def property_context(ndb, props, subnodes, rng, objects=None):
    """Writes a PC ([MS-PST] 2.3.3) holding `props`, {id: (type, value)}, and returns its BID. `objects` gives
    PtypObject values as (nid, size)."""
    layout = ndb.layout
    heap = Heap(ndb, 0xBC, rng)
    records = []
    pending = []
    # The BTH's allocations come first, as in Outlook's files.
    stored = {}
    for pid, (ptype, value) in sorted(props.items()):
        if ptype == PT_OBJECT:
            stored[pid] = ("bytes", struct.pack("<II", *objects[pid]))
        else:
            stored[pid] = _stored(ptype, value, layout.unicode, layout.empty_mv_counted)
    placeholder = [(struct.pack("<H", pid), b"\0" * 6) for pid in sorted(props)]
    bth = BTreeOnHeap(heap, 2, 6, placeholder)
    heap.root = bth.header
    for pid in sorted(props):
        kind, data = stored[pid]
        if kind == "bytes" and 0 < len(data) <= MAX_ALLOCATION:
            pending.append((pid, heap.reserve(len(data)), data))
        elif kind == "bytes" and data:
            stored[pid] = ("hnid", subnodes.value(data))
        elif kind == "bytes":
            stored[pid] = ("hnid", 0)
    heap.place()
    for pid, handle, data in pending:
        heap.fill(handle, data)
        stored[pid] = ("hnid", heap.hid(handle))
    for pid in sorted(props):
        _, hnid = stored[pid]
        records.append((struct.pack("<H", pid), struct.pack("<HI", props[pid][0], hnid)))
    bth.records = sorted(records, key=_key)
    _refill_leaves(bth)
    bth.fill()
    return heap.write()


def _refill_leaves(bth):
    """Puts the BTH's real records in the leaf groups it reserved."""
    records = iter(bth.records)
    if bth.levels:
        bth.levels[0] = [([next(records) for _ in group], handle) for group, handle in bth.levels[0]]
        for level in range(1, len(bth.levels)):
            below = bth.levels[level - 1]
            position = 0
            rebuilt = []
            for group, handle in bth.levels[level]:
                rebuilt.append((below[position:position + len(group)], handle))
                position += len(group)
            bth.levels[level] = rebuilt


def cell_size(ptype):
    if ptype == PT_BOOLEAN:
        return 1
    if ptype == PT_SHORT:
        return 2
    if ptype in (PT_LONG, PT_FLOAT, PT_ERROR):
        return 4
    if ptype in (PT_DOUBLE, PT_CURRENCY, PT_APPTIME, PT_LONGLONG, PT_SYSTIME):
        return 8
    return 4


def table_context(ndb, columns, rows, subnodes, rng):
    """Writes a TC ([MS-PST] 2.3.4) and returns its BID. `columns` is {id: type}, without PidTagLtpRowId and
    PidTagLtpRowVer. `rows` is a list of (row ID, row version, {id: (type, value)}): a cell is written only where the
    row has a value of the column's type."""
    layout, fmt = ndb.layout, ndb.fmt
    columns = dict(columns)
    columns[0x67F2] = PT_LONG
    columns[0x67F3] = PT_LONG
    tags = sorted((pid << 16 | ptype) for pid, ptype in columns.items())
    # Each column's place in the row: PidTagLtpRowId then PidTagLtpRowVer, the other 8- and 4-byte columns, then
    # the 2-byte ones, then the 1-byte ones, then the Cell Existence Block.
    others = [t for t in tags if t >> 16 not in (0x67F2, 0x67F3)]
    if layout.seed:
        rng.shuffle(others)
    placed = {}
    offset = 8
    ordered = [t for t in others if cell_size(t & 0xFFFF) >= 4] + [t for t in others if cell_size(t & 0xFFFF) == 2] + \
              [t for t in others if cell_size(t & 0xFFFF) == 1]
    placed[0x67F20003] = 0
    placed[0x67F30003] = 4
    ends = []
    for group in ((4, 8), (2,), (1,)):
        for tag in ordered:
            if cell_size(tag & 0xFFFF) in group:
                placed[tag] = offset
                offset += cell_size(tag & 0xFFFF)
        ends.append(offset)
    ceb = (len(tags) + 7) // 8
    row_size = offset + ceb
    rgib = ends + [row_size]
    bits = list(range(2, len(tags)))
    if layout.seed:
        rng.shuffle(bits)
    ibit = {0x67F20003: 0, 0x67F30003: 1}
    for tag, bit in zip(others, bits):
        ibit[tag] = bit
    rows_per_block = fmt.max_block // row_size
    if rows_per_block == 0:
        raise LayoutError(f"a table row of {row_size} bytes")

    heap = Heap(ndb, 0x7C, rng)
    tcinfo = heap.reserve(22 + 8 * len(tags))
    heap.root = tcinfo
    index_size = 4 if fmt.unicode else 2
    order = list(range(len(rows)))
    if layout.seed:
        rng.shuffle(order)
    position = {row: i for i, row in enumerate(order)}
    index = BTreeOnHeap(heap, 4, index_size, [(struct.pack("<I", rows[i][0]), struct.pack("<I" if fmt.unicode else "<H", position[i]))
                                              for i in range(len(rows))])
    matrix_bytes = len(rows) * row_size
    in_heap = rows and matrix_bytes <= MAX_ALLOCATION and not layout.rows_in_subnode
    matrix = heap.reserve(matrix_bytes) if in_heap else None

    # Cells that don't fit in the row are in heap allocations, or subnodes.
    cells = []
    for i in order:
        row_id, version, values = rows[i]
        cell = {}
        for tag in tags:
            pid, ptype = tag >> 16, tag & 0xFFFF
            if pid == 0x67F2:
                cell[tag] = ("inline", struct.pack("<I", row_id))
            elif pid == 0x67F3:
                cell[tag] = ("inline", struct.pack("<I", version))
            elif pid in values and values[pid][0] == ptype:
                value = values[pid][1]
                size = cell_size(ptype)
                if ptype in (PT_BOOLEAN, PT_SHORT, PT_LONG, PT_FLOAT, PT_ERROR, PT_DOUBLE, PT_CURRENCY, PT_APPTIME, PT_LONGLONG, PT_SYSTIME):
                    cell[tag] = ("inline", encode_value(ptype, value, fmt.unicode)[:size].ljust(size, b"\0"))
                else:
                    data = encode_value(ptype, value, fmt.unicode, layout.empty_mv_counted)
                    if not data:
                        cell[tag] = ("inline", b"\0" * 4)
                    elif len(data) <= MAX_ALLOCATION:
                        cell[tag] = ("heap", heap.reserve(len(data)), data)
                    else:
                        cell[tag] = ("inline", struct.pack("<I", subnodes.value(data)))
        cells.append(cell)
    heap.place()
    matrix_data = bytearray()
    for cell in cells:
        row = bytearray(row_size)
        for tag, item in cell.items():
            if item[0] == "heap":
                heap.fill(item[1], item[2])
                raw = struct.pack("<I", heap.hid(item[1]))
            else:
                raw = item[1]
            row[placed[tag]:placed[tag] + len(raw)] = raw
            bit = ibit[tag]
            row[rgib[2] + bit // 8] |= 0x80 >> (bit % 8)
        matrix_data += row
    if not rows:
        hnid_rows = 0
    elif in_heap:
        heap.fill(matrix, bytes(matrix_data))
        hnid_rows = heap.hid(matrix)
    else:
        per = rows_per_block * row_size
        pieces = [bytes(matrix_data[i:i + per]) for i in range(0, len(matrix_data), per)]
        if layout.pad_row_blocks:
            pieces = [p.ljust(fmt.max_block, b"\0") if i < len(pieces) - 1 else p for i, p in enumerate(pieces)]
        hnid_rows = subnodes.add(subnodes.counters.next(NT_LTP), ndb.data_tree(pieces))
    index.fill()
    info = struct.pack("<BB4HIII", 0x7C, len(tags), *rgib, heap.hid(index.header), hnid_rows, 0)
    for tag in tags:
        info += struct.pack("<IHBB", tag, placed[tag], cell_size(tag & 0xFFFF), ibit[tag])
    heap.fill(tcinfo, info)
    return heap.write()


# -- The messaging layer ([MS-PST] 2.4)

def _string_type(unicode):
    return PT_UNICODE if unicode else PT_STRING8


def _text(value, unicode):
    return value if unicode else value.encode("cp1252")


HIERARCHY_COLUMNS = {0x3001: None, 0x3602: PT_LONG, 0x3603: PT_LONG, 0x360A: PT_BOOLEAN}
CONTENTS_COLUMNS = {0x0017: PT_LONG, 0x001A: None, 0x0036: PT_LONG, 0x0037: None, 0x0042: None, 0x0057: PT_BOOLEAN,
                    0x0058: PT_BOOLEAN, 0x0E03: None, 0x0E04: None, 0x0E06: PT_SYSTIME, 0x0E07: PT_LONG,
                    0x0E08: PT_LONG, 0x0E17: PT_LONG}
SEARCH_CONTENTS_COLUMNS = {**CONTENTS_COLUMNS, 0x0E05: None, 0x67F1: PT_LONG}
ASSOC_COLUMNS = {0x001A: None, 0x0E07: PT_LONG, 0x0E17: PT_LONG, 0x3001: None, 0x6800: None, 0x6803: PT_BOOLEAN,
                 0x6805: MV | PT_LONG, 0x682F: None, 0x7003: PT_LONG, 0x7004: PT_BINARY, 0x7005: PT_BINARY,
                 0x7006: None, 0x7007: PT_LONG}
RECIPIENT_COLUMNS = {0x0C15: PT_LONG, 0x0E0F: PT_BOOLEAN, 0x0FF9: PT_BINARY, 0x0FFE: PT_LONG, 0x0FFF: PT_BINARY,
                     0x3001: None, 0x3002: None, 0x3003: None, 0x300B: PT_BINARY, 0x3900: PT_LONG, 0x39FF: None,
                     0x3A40: PT_BOOLEAN}
ATTACHMENT_COLUMNS = {0x0E20: PT_LONG, 0x3704: None, 0x3705: PT_LONG, 0x370B: PT_LONG}


def _columns(template, unicode):
    return {pid: (ptype or _string_type(unicode)) for pid, ptype in template.items()}


def complete(store, unicode):
    """The description with the properties every object needs added, as the writer stores them: the message
    store's, each folder's counts, and each message's and attachment's required properties."""
    s = _string_type(unicode)

    def message(m, embedded=False):
        props = dict(m.props)
        props.setdefault(0x001A, (s, _text("IPM.Note", unicode)))
        props.setdefault(0x0E07, (PT_LONG, 0))
        props.setdefault(0x0E08, (PT_LONG, 0))
        props.setdefault(0x3007, (PT_SYSTIME, 0x01BAB4A57A3B8000))
        props.setdefault(0x3008, (PT_SYSTIME, 0x01BAB4A57A3B8000))
        props.setdefault(0x300B, (PT_BINARY, bytes(16)))
        attachments = []
        for position, a in enumerate(m.attachments):
            aprops = dict(a.props)
            inner = message(a.embedded, embedded=True) if a.embedded else None
            aprops.setdefault(0x3705, (PT_LONG, 5 if inner else 1))
            aprops.setdefault(0x0E20, (PT_LONG, 0))
            aprops.setdefault(0x370B, (PT_LONG, -1))
            if inner:
                aprops[0x3701] = (PT_OBJECT, None)
            attachments.append(Attachment(aprops, inner))
        recipients = [Recipient(dict(r.props)) for r in m.recipients]
        # An embedded message has no contents table row to keep PidTagMessageStatus in.
        return Message(props, recipients, attachments, None if embedded else m.status)

    def folder(f):
        messages = [message(m) for m in f.messages]
        associated = [message(m) for m in f.associated]
        subfolders = [folder(sf) for sf in f.subfolders]
        props = dict(f.props)
        props[0x3001] = (s, _text(f.name, unicode))
        props[0x3602] = (PT_LONG, len(messages))
        props[0x3603] = (PT_LONG, sum(1 for m in messages if not m.props[0x0E07][1] & 1))
        props[0x360A] = (PT_BOOLEAN, bool(subfolders))
        return Folder(f.name, props, subfolders, messages, associated)

    return replace(store, folders=[folder(f) for f in store.folders])


class Writer:
    def __init__(self, store, layout):
        self.layout = layout
        self.unicode = layout.unicode
        self.ndb = NodeDatabase(layout)
        self.counters = Counters(layout.nid_step)
        self.rng = random.Random(layout.seed)
        self.row_version = 0
        self.store = complete(store, layout.unicode)

    def version(self):
        self.row_version += 1
        return self.row_version

    def text(self, value):
        return (_string_type(self.unicode), _text(value, self.unicode))

    def write(self):
        ndb, store, u = self.ndb, self.store, self.unicode
        rng = self.rng
        uid = store.record_key

        # Outlook's folders: the root, Top of Personal Folders and its default folders, Search Root, and the two
        # views folders, with NIDs in the order MSPST32 makes them.
        top = Folder("Top of Personal Folders", {0x3004: self.text("")})
        deleted = Folder("Deleted Items", {0x3004: self.text("Deleted Items folder")})
        search = Folder("Search Root", {0x3004: self.text("")})
        inbox = Folder("Inbox", {0x3004: self.text("")})
        outbox = Folder("Outbox", {0x3004: self.text("")})
        sent = Folder("Sent Items", {0x3004: self.text("")})
        views = Folder("IPM_VIEWS", {0x3004: self.text("")})
        common = Folder("IPM_COMMON_VIEWS", {0x3004: self.text("")})
        nids = {}
        for f in (top, deleted, search, inbox, outbox, sent, views, common):
            nids[id(f)] = self.counters.next(NT_NORMAL_FOLDER)
        defaults = complete(Store(folders=[top, deleted, search, inbox, outbox, sent, views, common]), u).folders
        top, deleted, search, inbox, outbox, sent, views, common = defaults
        for f, n in zip(defaults, sorted(nids.values())):
            nids[id(f)] = n
        top.subfolders = [deleted, inbox, outbox, sent] + store.folders
        top.props[0x360A] = (PT_BOOLEAN, True)
        root = Folder("", {}, [top, search, views, common])
        root = complete(Store(folders=[root]), u).folders[0]
        root.subfolders = [top, search, views, common]
        root.props[0x360A] = (PT_BOOLEAN, True)
        nids[id(root)] = NID_ROOT_FOLDER
        self.nids = nids
        self.expected_root = root

        # The message store.
        def entry_id(f):
            return (PT_BINARY, bytes(4) + uid + struct.pack("<I", nids[id(f)]))

        props = dict(store.props)
        props.update({0x0FF9: (PT_BINARY, uid), 0x3001: self.text(store.display_name), 0x35DF: (PT_LONG, 255),
                      0x35E0: entry_id(top), 0x35E2: entry_id(outbox), 0x35E3: entry_id(deleted),
                      0x35E4: entry_id(sent), 0x35E5: entry_id(views), 0x35E6: entry_id(common),
                      0x35E7: entry_id(search), 0x67FF: (PT_LONG, 0)})
        self.store_props = props
        subnodes = Subnodes(ndb, self.counters)
        data = property_context(ndb, props, subnodes, rng)
        ndb.node(NID_MESSAGE_STORE, data, subnodes.write())

        self.named_properties()

        # Folders, depth first, after the default folders' NIDs.
        self.folder(root, NID_ROOT_FOLDER)

        # Outlook's other nodes: the search management queue, search activity list and search domain, which are
        # empty, the table templates, and the receive folder table.
        for n in (0x1E1, 0x201, 0x261):
            ndb.node(n, 0)
        for n, template in ((0x60D, HIERARCHY_COLUMNS), (0x60E, CONTENTS_COLUMNS), (0x60F, ASSOC_COLUMNS),
                            (0x610, SEARCH_CONTENTS_COLUMNS), (0x671, ATTACHMENT_COLUMNS), (0x692, RECIPIENT_COLUMNS)):
            ndb.node(n, *self.table(_columns(template, u), []))
        receive = [(1, ""), (2, "IPM"), (3, "Report.IPM"), (4, "IPC")]
        rows = [(rid, self.version(), {0x001A: self.text(cls), 0x6605: (PT_LONG, nids[id(inbox)] if rid < 4 else NID_ROOT_FOLDER)})
                for rid, cls in receive]
        ndb.node(0x62B, *self.table({0x001A: _string_type(u), 0x6605: PT_LONG}, rows))
        ndb.node(0x64C, *self.table({0x0039: PT_SYSTIME, 0x0E10: PT_LONG, 0x0E14: PT_LONG}, []))

        rgnid = list(self.counters.rgnid)
        return ndb.write({"rgnid": rgnid, "dwUnique": self.row_version + 1})

    def named_properties(self):
        """The Name-to-ID-Map ([MS-PST] 2.4.7)."""
        guids, entries, strings = [], b"", b""
        buckets = {}
        count = self.layout.buckets
        for index, named in enumerate(self.store.named):
            if named.guid == PS_MAPI:
                wguid = 1
            elif named.guid == PS_PUBLIC_STRINGS:
                wguid = 2
            else:
                if named.guid not in guids:
                    guids.append(named.guid)
                wguid = 3 + guids.index(named.guid)
            if named.name is not None:
                encoded = named.name.encode("utf-16-le")
                key, hashed, kind = len(strings), crc(encoded), 1
                strings += struct.pack("<I", len(encoded)) + encoded
                strings += b"\0" * (-len(strings) % 4)
            else:
                key = hashed = named.lid
                kind = 0
            entries += struct.pack("<IHH", key, wguid << 1 | kind, index)
            record = struct.pack("<IHH", hashed, wguid << 1 | kind, index)
            buckets.setdefault(((wguid << 1 | kind) ^ hashed) % count, b"")
            buckets[((wguid << 1 | kind) ^ hashed) % count] += record
        props = {0x0001: (PT_LONG, count), 0x0002: (PT_BINARY, b"".join(guids)), 0x0003: (PT_BINARY, entries),
                 0x0004: (PT_BINARY, strings)}
        for bucket, records in buckets.items():
            props[0x1000 + bucket] = (PT_BINARY, records)
        subnodes = Subnodes(self.ndb, self.counters)
        data = property_context(self.ndb, props, subnodes, self.rng)
        self.ndb.node(NID_NAME_TO_ID_MAP, data, subnodes.write())

    def folder(self, f, folder_nid, parent=None):
        ndb, u = self.ndb, self.unicode
        index = folder_nid >> 5
        children = []
        for sub in f.subfolders:
            if id(sub) not in self.nids:
                self.nids[id(sub)] = self.counters.next(NT_NORMAL_FOLDER)
            children.append((self.nids[id(sub)], sub))
        subnodes = Subnodes(ndb, self.counters)
        data = property_context(ndb, f.props, subnodes, self.rng)
        ndb.node(folder_nid, data, subnodes.write(), parent or folder_nid)

        # The hierarchy table.
        columns = _columns(HIERARCHY_COLUMNS, u)
        rows = [(n, self.version(), sub.props) for n, sub in children]
        ndb.node(nid(NT_HIERARCHY_TABLE, index), *self.table(columns, rows))

        # The contents and associated contents tables, and their messages.
        for kind, messages, template, table_type in ((NT_NORMAL_MESSAGE, f.messages, CONTENTS_COLUMNS, NT_CONTENTS_TABLE),
                                                      (NT_ASSOC_MESSAGE, f.associated, ASSOC_COLUMNS, NT_ASSOC_CONTENTS_TABLE)):
            rows = []
            for m in messages:
                message_nid = self.counters.next(kind)
                m.nid = message_nid
                data, sub = self.message(m)
                ndb.node(message_nid, data, sub, folder_nid)
                values = dict(m.props)
                if m.status is not None:
                    values[0x0E17] = (PT_LONG, m.status)
                rows.append((message_nid, self.version(), values))
            ndb.node(nid(table_type, index), *self.table(_columns(template, u), rows))
        f.nid = folder_nid

        for n, sub in children:
            self.folder(sub, n, folder_nid)

    def table(self, columns, rows):
        subnodes = Subnodes(self.ndb, self.counters)
        data = table_context(self.ndb, columns, rows, subnodes, self.rng)
        return data, subnodes.write()

    def message(self, m):
        """Writes a message's PC and subnodes, and returns (bidData, bidSub)."""
        ndb, u = self.ndb, self.unicode
        subnodes = Subnodes(ndb, self.counters)
        if m.recipients:
            columns = _columns(RECIPIENT_COLUMNS, u)
            for r in m.recipients:
                for pid, (ptype, _) in r.props.items():
                    columns.setdefault(pid, ptype)
            rows = [(i, self.version(), r.props) for i, r in enumerate(m.recipients)]
            sub = Subnodes(ndb, self.counters)
            data = table_context(ndb, columns, rows, sub, self.rng)
            subnodes.add(NID_RECIPIENT_TABLE, data, sub.write())
        if m.attachments:
            rows = []
            for a in m.attachments:
                attachment_nid = self.counters.next(NT_ATTACHMENT)
                a.nid = attachment_nid
                sub = Subnodes(ndb, self.counters)
                objects = {}
                if a.embedded:
                    embedded_nid = self.counters.next(NT_NORMAL_MESSAGE)
                    a.embedded.nid = embedded_nid
                    data, embedded_sub = self.message(a.embedded)
                    sub.add(embedded_nid, data, embedded_sub)
                    objects[0x3701] = (embedded_nid, len(ndb.blocks[data].data) if data in ndb.blocks else 0)
                data = property_context(ndb, a.props, sub, self.rng, objects)
                subnodes.add(attachment_nid, data, sub.write())
                rows.append((attachment_nid, self.version(), a.props))
            sub = Subnodes(ndb, self.counters)
            data = table_context(ndb, _columns(ATTACHMENT_COLUMNS, u), rows, sub, self.rng)
            subnodes.add(NID_ATTACHMENT_TABLE, data, sub.write())
        data = property_context(ndb, m.props, subnodes, self.rng)
        return data, subnodes.write()


def write(store, layout=None):
    """The bytes of a PST holding `store`, laid out as `layout` says."""
    writer = Writer(store, layout or Layout())
    return writer.write()


def written(store, layout=None):
    """The bytes of a PST holding `store`, and the writer, whose `expected_root` is the folder tree as written,
    with each object's `nid`."""
    writer = Writer(store, layout or Layout())
    data = writer.write()
    return data, writer
