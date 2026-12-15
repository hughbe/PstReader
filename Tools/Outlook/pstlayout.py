"""ANSI PST layout, as typed fields a mutator can change.

Parses the header root, the node and block BTrees, every block, and the structures inside them: heaps (HN header,
page map), BTH headers and records, property contexts, table contexts (TCINFO, column descriptions, row index, row
matrix), data trees (XBLOCK, XXBLOCK) and subnode trees (SLBLOCK, SIBLOCK). Each field says where it is and what
kind of value it holds, so a mutation can pick values that make sense for it, and the right CRC can be recomputed.

Only ANSI files ([MS-PST] wVer 14 and 15), with no encryption or compressible encryption, are handled.
"""
import binascii, struct

# [MS-PST] 5.1 mpbbCrypt's third part, the inverse permutation, which decodes compressible encryption.
MPBB_I = bytes.fromhex(
    "47f1b4e60b6a7248854e9eebe2f89453e0bba002e85a09abdbe3bac67cc310dd39059630f53760828cc9134a6b1df3fb8f2697ca911701c4"
    "322d6e3195ffd923d1005e79dc443b1a28c5615720903d83b943be67d2464276c06d5b7eb20f16293ca903540dda5ddff6b7c762cd8d06d3"
    "695c86d614f7a56675acb1e94521700c879f74a4224c6fbf1f56aa2eb3783350b0a392bccf191ca763cb1e4d3e4b1b9b4fe7f0eead3ab559"
    "04ea40552551e57a893868527bfc27aed7bdfa07f4cc8e5fef359c842b15d5773449b6120a7f7188fd9d18417d93d8582ccefe24afdeb836"
    "c8a180a69998a82f0e816573e4c2a28ad4e111d0088b2af2ed9a643fc16cf9ec")

DECODE = MPBB_I
ENCODE = bytes(sorted(range(256), key=lambda c: MPBB_I[c]))
assert all(DECODE[ENCODE[i]] == i for i in range(256))

def crc(data):
    # [MS-PST] 5.3: CRC-32 with a 0 seed and no final XOR, which is zlib's CRC with both inverted.
    return binascii.crc32(bytes(data), 0xFFFFFFFF) ^ 0xFFFFFFFF

ROOT = 0xA4
PAGE, BLOCK_TRAILER = 512, 12


class Field:
    """A value at `offset` in a block's plain data (or in a page, when `page` is set), `width` bytes long.
    `kind` says what it holds: 'hid', 'hnid', 'nid', 'bid', 'count', 'offset', 'size', 'type', 'tag', 'level',
    'sig', 'flags', 'value', 'byte'."""
    __slots__ = ("region", "where", "offset", "width", "kind")

    def __init__(self, region, where, offset, width, kind):
        self.region, self.where, self.offset, self.width, self.kind = region, where, offset, width, kind

    def __repr__(self):
        return f"{self.region}@{self.where}+{self.offset}:{self.width}{self.kind}"


class Pst:
    def __init__(self, data):
        self.data = bytes(data)
        b = self.data
        assert b[:4] == b"!BDN" and struct.unpack_from("<H", b, 10)[0] in (14, 15), "not an ANSI PST"
        self.crypt = b[461]
        self.fields = []
        self.pages = []          # (offset, ptype, level)
        self.blocks = {}         # bid -> (ib, cb)
        self.nodes = {}          # nid -> (bidData, bidSub, nidParent)
        self.block_role = {}     # bid -> what the block holds
        self.hids, self.nids = set(), set()
        nbt, bbt = struct.unpack_from("<I", b, ROOT + 24)[0], struct.unpack_from("<I", b, ROOT + 32)[0]
        self._walk(bbt, "bbt", set())
        self._walk(nbt, "nbt", set())
        self.bids = sorted(self.blocks)
        self.nids = set(self.nodes)
        for nid, (bid_data, bid_sub, _) in self.nodes.items():
            self._node(nid, bid_data, bid_sub)

    # -- BTrees

    def _walk(self, ib, kind, seen):
        b = self.data
        if ib in seen or ib + PAGE > len(b):
            return
        seen.add(ib)
        c_ent, c_max, cb_ent, level = b[ib + 496:ib + 500]
        ptype = b[ib + 500]
        self.pages.append((ib, kind, level))
        where = f"{kind}page{ib:X}"
        for name, off, kind_ in (("cEnt", 496, "count"), ("cEntMax", 497, "count"), ("cbEnt", 498, "size"), ("cLevel", 499, "level")):
            self.fields.append(Field(f"page.{name}", where, off, 1, kind_))
        if cb_ent == 0 or c_ent * cb_ent > 496:
            return
        for i in range(c_ent):
            e = ib + i * cb_ent
            if level > 0:
                key, bid, child = struct.unpack_from("<3I", b, e)
                self.fields += [Field(f"{kind}.branch.key", where, i * cb_ent, 4, "nid" if kind == "nbt" else "bid"),
                                Field(f"{kind}.branch.ib", where, i * cb_ent + 8, 4, "offset")]
                self._walk(child, kind, seen)
            elif kind == "bbt":
                bid, bib, cb, cref = struct.unpack_from("<IIHH", b, e)
                self.blocks[bid & ~1] = (bib, cb)
                self.fields += [Field("bbt.bid", where, i * cb_ent, 4, "bid"),
                                Field("bbt.ib", where, i * cb_ent + 4, 4, "offset"),
                                Field("bbt.cb", where, i * cb_ent + 8, 2, "size"),
                                Field("bbt.cRef", where, i * cb_ent + 10, 2, "count")]
            else:
                nid, bid_data, bid_sub, parent = struct.unpack_from("<4I", b, e)
                self.nodes[nid] = (bid_data & ~1, bid_sub & ~1, parent)
                self.fields += [Field("nbt.nid", where, i * cb_ent, 4, "nid"),
                                Field("nbt.bidData", where, i * cb_ent + 4, 4, "bid"),
                                Field("nbt.bidSub", where, i * cb_ent + 8, 4, "bid"),
                                Field("nbt.nidParent", where, i * cb_ent + 12, 4, "nid")]

    # -- blocks

    def block(self, bid):
        """A block's plain data, or None."""
        if bid not in self.blocks:
            return None
        ib, cb = self.blocks[bid]
        raw = self.data[ib:ib + cb]
        if len(raw) != cb:
            return None
        if self.crypt == 1 and not bid & 2:
            return raw.translate(DECODE)
        if self.crypt not in (0, 1) and not bid & 2:
            return None
        return raw

    def _node(self, nid, bid_data, bid_sub):
        node_type = nid & 0x1F
        if bid_data:
            self._data(bid_data, f"node{nid:X}.t{node_type:X}", heap=node_type not in (0x1F,))
        if bid_sub:
            self._subnodes(bid_sub, f"node{nid:X}.sub", 0)

    def _data(self, bid, role, heap, depth=0):
        """A node's data: a data tree, or a single block that may be a heap."""
        data = self.block(bid)
        if data is None or depth > 3 or bid in self.block_role:
            return
        if bid & 2:
            self.block_role[bid] = role + ".xblock"
            where = f"block{bid:X}"
            if len(data) < 8 or data[0] != 1:
                return
            level, c_ent, lcb = data[1], struct.unpack_from("<H", data, 2)[0], struct.unpack_from("<I", data, 4)[0]
            self.fields += [Field("xblock.btype", where, 0, 1, "sig"), Field("xblock.cLevel", where, 1, 1, "level"),
                            Field("xblock.cEnt", where, 2, 2, "count"), Field("xblock.lcbTotal", where, 4, 4, "size")]
            children = []
            for i in range(min(c_ent, (len(data) - 8) // 4)):
                self.fields.append(Field("xblock.rgbid", where, 8 + 4 * i, 4, "bid"))
                children.append(struct.unpack_from("<I", data, 8 + 4 * i)[0] & ~1)
            for i, child in enumerate(children):
                self._data(child, role, heap and i == 0 and level == 1, depth + 1) if level == 1 else self._data(child, role, heap, depth + 1)
            return
        self.block_role[bid] = role
        if heap and len(data) >= 12 and data[2] == 0xEC:
            self._heap(bid, data, role)
        elif heap and len(data) >= 2:
            # A later block of a heap: HNPAGEHDR, or HNBITMAPHDR, starting with ibHnpm.
            ibhnpm = struct.unpack_from("<H", data, 0)[0]
            if ibhnpm + 4 <= len(data):
                self._pagemap(bid, data, ibhnpm, role)
        else:
            self.fields.append(Field("data.byte", f"block{bid:X}", 0, 1, "byte"))

    def _pagemap(self, bid, data, ibhnpm, role):
        where = f"block{bid:X}"
        self.fields += [Field("hn.ibHnpm", where, 0, 2, "offset"),
                        Field("hn.cAlloc", where, ibhnpm, 2, "count"), Field("hn.cFree", where, ibhnpm + 2, 2, "count")]
        c_alloc = struct.unpack_from("<H", data, ibhnpm)[0]
        allocs = []
        for i in range(c_alloc + 1):
            if ibhnpm + 4 + 2 * i + 2 > len(data):
                break
            self.fields.append(Field("hn.rgibAlloc", where, ibhnpm + 4 + 2 * i, 2, "offset"))
            allocs.append(struct.unpack_from("<H", data, ibhnpm + 4 + 2 * i)[0])
        return allocs

    def _heap(self, bid, data, role):
        where = f"block{bid:X}"
        ibhnpm, sig, client, root = struct.unpack_from("<HBBI", data, 0)
        self.fields += [Field("hn.bSig", where, 2, 1, "sig"), Field("hn.bClientSig", where, 3, 1, "sig"),
                        Field("hn.hidUserRoot", where, 4, 4, "hid")]
        if ibhnpm + 4 > len(data):
            self.fields.append(Field("hn.ibHnpm", where, 0, 2, "offset"))
            return
        allocs = self._pagemap(bid, data, ibhnpm, role)
        for i in range(1, len(allocs)):
            self.hids.add(i << 5)

        def item(hid):
            k = (hid >> 5) & 0x7FF
            if hid & 0x1F or hid >> 16 or not 1 <= k < len(allocs) or allocs[k - 1] > allocs[k] or allocs[k] > len(data):
                return None
            return allocs[k - 1], allocs[k]

        def bth(hid, name, record=None):
            span = item(hid)
            if not span or span[1] - span[0] < 8:
                return
            s = span[0]
            btype, cb_key, cb_ent, levels, hid_root = struct.unpack_from("<BBBBI", data, s)
            self.fields += [Field(f"{name}.bth.bType", where, s, 1, "sig"), Field(f"{name}.bth.cbKey", where, s + 1, 1, "size"),
                            Field(f"{name}.bth.cbEnt", where, s + 2, 1, "size"), Field(f"{name}.bth.bIdxLevels", where, s + 3, 1, "level"),
                            Field(f"{name}.bth.hidRoot", where, s + 4, 4, "hid")]
            records = item(hid_root)
            if not records or cb_key + cb_ent == 0 or levels:
                return
            size = cb_key + cb_ent
            for r in range((records[1] - records[0]) // size):
                o = records[0] + r * size
                self.fields.append(Field(f"{name}.key", where, o, cb_key, "tag" if name == "pc" else "nid"))
                if record:
                    record(o, cb_key)
                else:
                    self.fields.append(Field(f"{name}.data", where, o + cb_key, cb_ent, "value"))

        if client == 0xBC:
            def pc_record(o, cb_key):
                self.fields += [Field("pc.wPropType", where, o + 2, 2, "type"), Field("pc.dwValueHnid", where, o + 4, 4, "hnid")]
                ptype, hnid = struct.unpack_from("<HI", data, o + 2)
                span = item(hnid) if ptype not in (0x2, 0x3, 0xA, 0xB, 0x4) else None
                if span and span[1] > span[0]:
                    w = min(4, span[1] - span[0])
                    self.fields.append(Field("pc.value", where, span[0], w, "count" if ptype & 0x1000 else "value"))
            bth(root, "pc", pc_record)
        elif client == 0x7C:
            span = item(root)
            if not span or span[1] - span[0] < 22:
                return
            s = span[0]
            c_cols = data[s + 1]
            self.fields += [Field("tc.bType", where, s, 1, "sig"), Field("tc.cCols", where, s + 1, 1, "count")]
            for i, name in enumerate(("TCI_4b", "TCI_2b", "TCI_1b", "TCI_bm")):
                self.fields.append(Field(f"tc.rgib.{name}", where, s + 2 + 2 * i, 2, "offset"))
            self.fields += [Field("tc.hidRowIndex", where, s + 10, 4, "hid"), Field("tc.hnidRows", where, s + 14, 4, "hnid"),
                            Field("tc.hidIndex", where, s + 18, 4, "hid")]
            for c in range(c_cols):
                o = s + 22 + 8 * c
                if o + 8 > span[1]:
                    break
                self.fields += [Field("tc.col.tag", where, o, 4, "tag"), Field("tc.col.ibData", where, o + 4, 2, "offset"),
                                Field("tc.col.cbData", where, o + 6, 1, "size"), Field("tc.col.iBit", where, o + 7, 1, "offset")]
            hid_row_index, hnid_rows = struct.unpack_from("<II", data, s + 10)
            bth(hid_row_index, "rowindex")
            rows = item(hnid_rows)
            if rows and rows[1] > rows[0]:
                for o in range(rows[0], rows[1], 4):
                    self.fields.append(Field("tc.row.cell", where, o, min(4, rows[1] - o), "value"))
        elif client == 0xB5:
            bth(root, "bth")
        else:
            self.fields.append(Field("hn.unknown", where, 4, 4, "hid"))

    def _subnodes(self, bid, role, depth):
        data = self.block(bid)
        if data is None or depth > 3 or len(data) < 4 or bid in self.block_role:
            return
        self.block_role[bid] = role
        where = f"block{bid:X}"
        btype, level, c_ent = data[0], data[1], struct.unpack_from("<H", data, 2)[0]
        self.fields += [Field("sl.btype", where, 0, 1, "sig"), Field("sl.cLevel", where, 1, 1, "level"), Field("sl.cEnt", where, 2, 2, "count")]
        size = 12 if level == 0 else 8
        for i in range(min(c_ent, (len(data) - 4) // size)):
            o = 4 + i * size
            if level == 0:
                nid, bid_data, bid_sub = struct.unpack_from("<3I", data, o)
                self.fields += [Field("sl.nid", where, o, 4, "nid"), Field("sl.bidData", where, o + 4, 4, "bid"),
                                Field("sl.bidSub", where, o + 8, 4, "bid")]
                self.nids.add(nid)
                self._data(bid_data & ~1, f"{role}.{nid:X}", heap=True, depth=depth + 1)
                if bid_sub & ~1:
                    self._subnodes(bid_sub & ~1, f"{role}.{nid:X}.sub", depth + 1)
            else:
                nid, child = struct.unpack_from("<2I", data, o)
                self.fields += [Field("si.nid", where, o, 4, "nid"), Field("si.bid", where, o + 4, 4, "bid")]
                self._subnodes(child & ~1, role, depth + 1)

    # -- writing

    def apply(self, edits):
        """A copy of the file with `edits` made: (where, offset, new bytes) each, in plain data. Re-encrypts each
        changed block and recomputes its CRC, and recomputes each changed page's CRC."""
        b = bytearray(self.data)
        blocks = {}
        for where, offset, new in edits:
            if where.startswith("block"):
                bid = int(where[5:], 16)
                plain = blocks.setdefault(bid, bytearray(self.block(bid)))
                plain[offset:offset + len(new)] = new
            else:
                ib = int(where.split("page")[1], 16)
                b[ib + offset:ib + offset + len(new)] = new
                struct.pack_into("<I", b, ib + 508, crc(b[ib:ib + 500]))
        for bid, plain in blocks.items():
            ib, cb = self.blocks[bid]
            raw = bytes(plain).translate(ENCODE) if self.crypt == 1 and not bid & 2 else bytes(plain)
            b[ib:ib + cb] = raw
            trailer = ib + (cb + BLOCK_TRAILER + 63) // 64 * 64 - BLOCK_TRAILER
            struct.pack_into("<I", b, trailer + 8, crc(raw))
        return bytes(b)

    def read(self, where, offset, width):
        if where.startswith("block"):
            return bytes(self.block(int(where[5:], 16))[offset:offset + width])
        ib = int(where.split("page")[1], 16)
        return self.data[ib + offset:ib + offset + width]
