"""Checks what OutlookVersions.md says each Outlook version's MSPST32 does with a damaged file.

    ../../../WindowsHarness/.venv/bin/python -I versions.py [--outlook 97|98|2000|2002|2003|2007 ...] [--keep DIR]

Each case is a sample file with one structure changed, and its CRCs recomputed (pstlayout.py), so that the change gets
past the first checks. Each version's MSPST32 opens it and reads everything (mspst.Store.dump_all), in a copy of one
emulated machine forked for each file. What it did is summarised as one line: the call that refused the file and its
HRESULT, the module and offset of a crash, a stack buffer overrun that Outlook 2003's checks caught, or how many
folders it read, and for some cases a value it read. The script prints each case's line for each version, and exits with 1 if any differs from the line
the case expects. With --keep, the damaged files and MSPST32's readings are left in DIR.

It needs what generate.py needs for each version: WindowsHarness, and the version's CD image.
"""
import argparse
import json
import os
import re
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pstlayout  # noqa: E402

RESOURCES = os.path.join(HERE, "..", "..", "Tests", "PstReaderTests", "Resources")
VERSIONS = ("97", "98", "2000", "2002", "2003", "2007", "2010")


def load(path):
    with open(os.path.join(RESOURCES, path), "rb") as f:
        return pstlayout.Pst(f.read())


def leaf_entry(pst, kind, key):
    """The page and offset of the entry for `key` (a NID or BID) in a leaf page of the NBT or BBT."""
    for ib, page_kind, level in pst.pages:
        if page_kind == kind and level == 0:
            c_ent, _, cb_ent = pst.data[ib + pst.format.page_meta:ib + pst.format.page_meta + 3]
            for i in range(c_ent):
                found = struct.unpack_from("<Q" if pst.format.unicode else "<I", pst.data, ib + i * cb_ent)[0]
                # A BID's lowest bit is reserved ([MS-PST] 2.2.2.2), so it's left out when comparing.
                if (found & ~1 if kind == "bbt" else found) == key:
                    return f"{kind}page{ib:X}", i * cb_ent
    raise KeyError(f"{key:#x} isn't in the {kind}")


def heap_item(pst, bid, hid):
    """Where the heap item `hid` starts and ends in a block, a heap on one block ([MS-PST] 2.3.1)."""
    data = pst.block(bid)
    ib_hnpm = struct.unpack_from("<H", data, 0)[0]
    return struct.unpack_from("<2H", data, ib_hnpm + 4 + 2 * ((hid >> 5) - 1))


def tcinfo(pst, nid):
    """The block and the offset of the TCINFO of the table context in node `nid`'s data block."""
    bid = pst.nodes[nid][0]
    offset = heap_item(pst, bid, struct.unpack_from("<I", pst.block(bid), 4)[0])[0]
    assert pst.block(bid)[offset] == 0x7C, f"{nid:#x} isn't a table context"
    return f"block{bid:X}", offset


def property_record(pst, nid, tag_id):
    """The block and the offset of the BTH record for property `tag_id` in node `nid`'s property context."""
    bid = pst.nodes[nid][0]
    data = pst.block(bid)
    bth = heap_item(pst, bid, struct.unpack_from("<I", data, 4)[0])[0]
    # The BTHHEADER: bType, cbKey, cbEnt, bIdxLevels, hidRoot ([MS-PST] 2.3.2.1).
    assert data[bth] == 0xB5 and data[bth + 3] == 0, "a BTH whose records are all in one heap item"
    start, end = heap_item(pst, bid, struct.unpack_from("<I", data, bth + 4)[0])
    for offset in range(start, end, 8):
        if struct.unpack_from("<H", data, offset)[0] == tag_id:
            return f"block{bid:X}", offset
    raise KeyError(f"{tag_id:#06x} isn't in {nid:#x}'s properties")


u16 = lambda value: struct.pack("<H", value)
u32 = lambda value: struct.pack("<I", value)


def search_activity_list_missing():
    """The search activity list (NID 0x201) has a data block that isn't in the BBT."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = leaf_entry(pst, "nbt", 0x201)
    assert 0x1000 not in pst.blocks
    return pst.apply([(where, offset + 4, u32(0x1000))])


def search_activity_list_unreadable():
    """The search activity list's data block is in the BBT, at an offset that doesn't hold it."""
    pst = load("farnulfo/pst-exp/sample2.pst")
    where, offset = leaf_entry(pst, "bbt", pst.nodes[0x201][0])
    return pst.apply([(where, offset + 4, u32(0xFF))])


def search_folder_tables():
    """The contents table the file's two search folders share (NIDs 0x2230 and 0x80030) has an hnidRows (0x8082)
    that isn't one of its subnodes."""
    pst = load("hughbe/Personal Folders.pst")
    where, offset = tcinfo(pst, 0x2230)
    return pst.apply([(where, offset + 14, u32(0x8082))])


def cell_existence_block(value):
    """Top of Personal Folders' hierarchy table (NID 0x802D), whose rows are 22 bytes, with rgib[TCI_1b], where each
    row's cell existence block starts, set to `value`."""
    def build():
        pst = load("outlook97/outlook97_attachments.pst")
        where, offset = tcinfo(pst, 0x802D)
        assert struct.unpack_from("<4H", pst.block(int(where[5:], 16)), offset + 2) == (20, 20, 21, 22)
        return pst.apply([(where, offset + 6, u16(value))])
    build.__doc__ = cell_existence_block.__doc__.replace("`value`", str(value))
    return build


def undefined_type():
    """Deleted Items' (NID 0x8042) comment, PidTagComment, has the type 0xFFFF."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = property_record(pst, 0x8042, 0x3004)
    return pst.apply([(where, offset + 2, u16(0xFFFF))])


def unicode_in_ansi():
    """Deleted Items' (NID 0x8042) comment, PidTagComment, has the type PT_UNICODE (0x001F), in an ANSI file."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = property_record(pst, 0x8042, 0x3004)
    return pst.apply([(where, offset + 2, u16(0x001F))])


def html_unreadable():
    """The value_sizes sample's first message (NID 0x200024) has its 3,500-byte body stored as PidTagHtml (0x1013)
    instead, in a subnode whose data block isn't in the file."""
    pst = load("outlook97/outlook97_value_sizes.pst")
    where, offset = property_record(pst, 0x200024, 0x1000)
    subnode = struct.unpack_from("<I", pst.block(int(where[5:], 16)), offset + 4)[0]
    sl = pst.nodes[0x200024][1]
    data = pst.block(sl)
    # An ANSI SLBLOCK: btype, cLevel, cEnt, then 12-byte SLENTRYs of nid, bidData and bidSub ([MS-PST] 2.2.2.8.3.3.1).
    entry = next(4 + 12 * i for i in range(struct.unpack_from("<H", data, 2)[0])
                 if struct.unpack_from("<I", data, 4 + 12 * i)[0] == subnode)
    return pst.apply([(where, offset, u16(0x1013)), (f"block{sl:X}", entry + 4, u32(max(pst.blocks) + 0x100))])


def body_unreadable():
    """The value_sizes sample's first message (NID 0x200024) has its 3,500-byte PidTagBody in a subnode whose data
    block isn't in the file."""
    pst = load("outlook97/outlook97_value_sizes.pst")
    where, offset = property_record(pst, 0x200024, 0x1000)
    subnode = struct.unpack_from("<I", pst.block(int(where[5:], 16)), offset + 4)[0]
    sl = pst.nodes[0x200024][1]
    data = pst.block(sl)
    entry = next(4 + 12 * i for i in range(struct.unpack_from("<H", data, 2)[0])
                 if struct.unpack_from("<I", data, 4 + 12 * i)[0] == subnode)
    return pst.apply([(f"block{sl:X}", entry + 4, u32(max(pst.blocks) + 0x100))])


def rtf_unreadable():
    """The value_sizes sample's first message (NID 0x200024) has its 3,500-byte body stored as PidTagRtfCompressed
    (0x10090102) instead, in a subnode whose data block isn't in the file."""
    pst = load("outlook97/outlook97_value_sizes.pst")
    where, offset = property_record(pst, 0x200024, 0x1000)
    subnode = struct.unpack_from("<I", pst.block(int(where[5:], 16)), offset + 4)[0]
    sl = pst.nodes[0x200024][1]
    data = pst.block(sl)
    entry = next(4 + 12 * i for i in range(struct.unpack_from("<H", data, 2)[0])
                 if struct.unpack_from("<I", data, 4 + 12 * i)[0] == subnode)
    return pst.apply([(where, offset, u16(0x1009) + u16(0x0102)),
                      (f"block{sl:X}", entry + 4, u32(max(pst.blocks) + 0x100))])


def comment_hnid_1():
    """Deleted Items' (NID 0x8042) comment, PidTagComment, has the HNID 0x1, which MS-PST makes the NID of a subnode
    that can't exist."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = property_record(pst, 0x8042, 0x3004)
    return pst.apply([(where, offset + 4, u32(0x1))])


def enron_message(edit):
    """The Enron sample's message (NID 0x200024) stores PidTagRtfInSync, true, with RTF and HTML bodies."""
    pst = load("EDRM Enron Email Data Set/sample.pst")
    return pst.apply([edit(pst)])


def stored_rtf_in_sync_false():
    """The Enron sample's message stores PidTagRtfInSync as false."""
    def edit(pst):
        where, offset = property_record(pst, 0x200024, 0x0E1F)
        return (where, offset + 4, u32(0))
    return enron_message(edit)


def stored_rtf_in_sync_rtf_unreadable():
    """The Enron sample's message stores PidTagRtfInSync, true, and its RTF body's subnode names a data block that
    isn't in the file."""
    def edit(pst):
        where, offset = property_record(pst, 0x200024, 0x1009)
        subnode = struct.unpack_from("<I", pst.block(int(where[5:], 16)), offset + 4)[0]
        sl = pst.nodes[0x200024][1]
        data = pst.block(sl)
        entry = next(4 + 12 * i for i in range(struct.unpack_from("<H", data, 2)[0])
                     if struct.unpack_from("<I", data, 4 + 12 * i)[0] == subnode)
        return (f"block{sl:X}", entry + 4, u32(max(pst.blocks) + 0x100))
    return enron_message(edit)


def property_id_zero():
    """Deleted Items' (NID 0x8042) PidTagSubfolders, 0x360A000B, has the property ID 0x0000."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = property_record(pst, 0x8042, 0x360A)
    return pst.apply([(where, offset, u16(0x0000))])


def guid_wrong_size():
    """Deleted Items' (NID 0x8042) comment, a 20-character string, has the type PT_CLSID (0x0048), whose values are 16
    bytes."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = property_record(pst, 0x8042, 0x3004)
    return pst.apply([(where, offset + 2, u16(0x0048))])


def lcb_total():
    """The value_sizes sample's 100,000-byte body, in a data tree, has an XBLOCK whose lcbTotal is 100 bytes more."""
    pst = load("outlook97/outlook97_value_sizes.pst")
    bid = next(bid for bid in pst.blocks if (pst.block(bid) or b"")[:2] == b"\x01\x01"
               and struct.unpack_from("<I", pst.block(bid), 4)[0] == 100_000)
    return pst.apply([(f"block{bid:X}", 4, u32(100_100))])


def error_code():
    """The property_types sample's message has its PT_LONG, 0x7C010003, stored as a PtypErrorCode (0x000A), with
    the value 0x80040108."""
    pst = load("outlook97/outlook97_property_types.pst")
    where, offset = property_record(pst, 0x200024, 0x7C01)
    return pst.apply([(where, offset + 2, u16(0x000A)), (where, offset + 4, u32(0x80040108))])


def unreadable_properties(nid, path="outlook97/outlook97_attachments.pst"):
    """The attachments sample with the property context of folder `nid` given a BTH header whose bType is 0xB6."""
    pst = load(path)
    bid = pst.nodes[nid][0]
    bth = heap_item(pst, bid, struct.unpack_from("<I", pst.block(bid), 4)[0])[0]
    assert pst.block(bid)[bth] == 0xB5
    return pst.apply([(f"block{bid:X}", bth, bytes([0xB6]))])


def folder_properties_unreadable():
    """Deleted Items' (NID 0x8042) property context has a BTH header whose bType is 0xB6 instead of 0xB5, so its
    properties can't be read."""
    return unreadable_properties(0x8042)


def top_folder_properties_unreadable():
    """Top of Personal Folders' (NID 0x8022) property context has a BTH header whose bType is 0xB6 instead of 0xB5,
    so its properties can't be read, in Outlook 2007's sample. Outlook 2007 refuses Outlook 97's sample with either
    folder's properties damaged this way, and opens its own, so this case shows its MAPI asking for every property of
    the folder."""
    return unreadable_properties(0x8022, "outlook2007/outlook2007_attachments.pst")


def table_bid_reserved_bit():
    """Sent Items' (NID 0x80C2) associated contents table (NID 0x80CE) has its NBT entry's bidData with the reserved
    bit (bit 0) set, in Outlook 2007's sample."""
    pst = load("outlook2007/outlook2007_named_properties.pst")
    where, offset = leaf_entry(pst, "nbt", 0x80CE)
    bid = pst.nodes[0x80CE][0]
    return pst.apply([(where, offset + 4, u32(bid | 1))])


def search_gatherer_descriptor_missing():
    """The search gatherer descriptor (NID 0x2A1) has a data block that isn't in the BBT, in Outlook 2007's sample."""
    pst = load("outlook2007/outlook2007_empty.pst")
    where, offset = leaf_entry(pst, "nbt", 0x2A1)
    missing = max(pst.blocks) + 0x100
    return pst.apply([(where, offset + 4, u32(missing))])


def search_folder_property_context_unreadable():
    """The property context of the search folder under the root folder (NID 0x2223) has a BTH header whose cbEnt is
    0x7F, in Outlook 2007's sample."""
    pst = load("outlook2007/outlook2007_named_properties.pst")
    bid = pst.nodes[0x2223][0]
    bth = heap_item(pst, bid, struct.unpack_from("<I", pst.block(bid), 4)[0])[0]
    assert pst.block(bid)[bth] == 0xB5, "not a BTH header"
    return pst.apply([(f"block{bid:X}", bth + 2, bytes([0x7F]))])


def reserved_heap_user_root():
    """The heap of node 0xC01 in farnulfo/pst-exp/sample2.pst, whose client signature 0x9C MS-PST reserves, has a
    hidUserRoot of 0xE00, which names no allocation."""
    pst = load("farnulfo/pst-exp/sample2.pst")
    return pst.apply([(f"block{pst.nodes[0xC01][0]:X}", 4, u32(0xE00))])


def heap_free_count():
    """Deleted Items' (NID 0x8042) property context has a heap page map whose cFree is 1, though none of its
    allocations is freed ([MS-PST] 2.3.1.5)."""
    pst = load("outlook97/outlook97_attachments.pst")
    bid = pst.nodes[0x8042][0]
    ib_hnpm = struct.unpack_from("<H", pst.block(bid), 0)[0]
    assert struct.unpack_from("<H", pst.block(bid), ib_hnpm + 2)[0] == 0
    return pst.apply([(f"block{bid:X}", ib_hnpm + 2, u16(1))])


def ipm_subtree_entry_id_flags(path):
    """A case: the message store's PidTagIpmSubtreeEntryId in `path`, with nonzero rgbFlags."""
    def build():
        pst = load(path)
        where, offset = property_record(pst, 0x21, 0x35E0)
        bid = pst.nodes[0x21][0]
        start, end = heap_item(pst, bid, struct.unpack_from("<I", pst.block(bid), offset + 4)[0])
        assert end - start == 24 and pst.block(bid)[start:start + 4] == bytes(4)
        return pst.apply([(where, start, u32(0xFFFFFFFE))])
    build.__doc__ = (f"The message store's PidTagIpmSubtreeEntryId in {path} has the rgbFlags 0xFFFFFFFE. [MS-PST] "
                     "2.4.3.2 says they're zero, and MSPST32 doesn't open the folder an entry ID like that names.")
    return build


def subnode_block_is_a_heap():
    """Top of Personal Folders' contents table (NID 0x802E) in Outlook 2003's Unicode encryption_none sample, with a
    bidSub naming block 0x9C, a heap, in place of an SLBLOCK or SIBLOCK. Read as an SLBLOCK, the heap's first bytes
    give a btype of 0x4E, a cLevel of 0 and a cEnt of 48,364, far more entries than its 90 bytes hold. Outlook 2010's
    MSPST32 looks for subnode 0x881 there by binary search, with neither checked, and its first probe reads about
    580 KB past the block."""
    pst = load("outlook2003unicode/outlook2003unicode_encryption_none.pst")
    raw = pst.data[pst.blocks[0x9C][0]:][:4]
    assert raw == bytes.fromhex("4e00ecbc") and pst.nodes[0x802E][1] == 0
    where, offset = leaf_entry(pst, "nbt", 0x802E)
    # A Unicode NBTENTRY: nid (8 bytes), bidData (8), bidSub (8), nidParent (4).
    return pst.apply([(where, offset + 16, struct.pack("<Q", 0x9C))])


def column_out_of_order_undefined_type():
    """The root folder's hierarchy table (NID 0x12D) has its column 0x66360003 retagged 0x000000EC, which puts it out
    of order and gives it a type MS-OXCDATA doesn't define, in Outlook 2007's sample."""
    pst = load("outlook2007/outlook2007_named_properties.pst")
    where, offset = tcinfo(pst, 0x12D)
    data = pst.block(int(where[5:], 16))
    column = next(offset + 22 + 8 * i for i in range(data[offset + 1])
                  if struct.unpack_from("<I", data, offset + 22 + 8 * i)[0] == 0x66360003)
    return pst.apply([(where, column, u32(0x000000EC))])


def column_ibit_past_ceb():
    """The Enron sample's root folder hierarchy table (NID 0x12D) has the column whose iBit is 2 given an iBit of
    0x80, past the end of each row's cell existence block."""
    pst = load("EDRM Enron Email Data Set/sample.pst")
    where, offset = tcinfo(pst, 0x12D)
    data = pst.block(int(where[5:], 16))
    column = next(offset + 22 + 8 * i for i in range(data[offset + 1]) if data[offset + 22 + 8 * i + 7] == 2)
    return pst.apply([(where, column + 7, bytes([0x80]))])


def unicode_row_index_past_rows():
    """The root folder's hierarchy table (NID 0x12D) in Outlook 2003's empty Unicode sample, with its first row index
    record's dwRowIndex set to 0x707D2F33, past the table's rows."""
    pst = load("outlook2003unicode/outlook2003unicode_empty.pst")
    bid = pst.nodes[0x12D][0]
    where, offset = tcinfo(pst, 0x12D)
    data = pst.block(bid)
    bth = heap_item(pst, bid, struct.unpack_from("<I", data, offset + 10)[0])[0]
    assert data[bth] == 0xB5 and data[bth + 1] == 4 and data[bth + 2] == 4 and data[bth + 3] == 0
    records = heap_item(pst, bid, struct.unpack_from("<I", data, bth + 4)[0])[0]
    return pst.apply([(where, records + 4, u32(0x707D2F33))])


def receive_folder_row_without_class():
    """Outlook 2007's receive folder table (NID 0x62B), whose first row's cell existence block doesn't have the bit for
    PidTagMessageClass."""
    pst = load("outlook2007/outlook2007_deleted.pst")
    where, offset = tcinfo(pst, 0x62B)
    data = pst.block(int(where[5:], 16))
    rgib = struct.unpack_from("<4H", data, offset + 2)
    column = next(offset + 22 + 8 * i for i in range(data[offset + 1])
                  if struct.unpack_from("<I", data, offset + 22 + 8 * i)[0] == 0x001A001E)
    ibit = data[column + 7]
    rows = heap_item(pst, int(where[5:], 16), struct.unpack_from("<I", data, offset + 14)[0])[0]
    ceb = rows + rgib[2] + ibit // 8
    return pst.apply([(where, ceb, bytes([data[ceb] & ~(0x80 >> (ibit % 8))]))])


def renamed_root_hierarchy_column(tag, new_tag):
    """Outlook 2007's root folder hierarchy table (NID 0x12D), whose 13 columns a binary search compares with the
    seventh first, with the column `tag` renamed `new_tag`."""
    def build():
        pst = load("outlook2007/outlook2007_named_properties.pst")
        where, offset = tcinfo(pst, 0x12D)
        data = pst.block(int(where[5:], 16))
        tags = [struct.unpack_from("<I", data, offset + 22 + 8 * i)[0] for i in range(data[offset + 1])]
        assert len(tags) == 13
        return pst.apply([(where, offset + 22 + 8 * tags.index(tag), u32(new_tag))])
    build.__doc__ = renamed_root_hierarchy_column.__doc__.replace("`tag`", f"{tag:08X}").replace("`new_tag`", f"{new_tag:08X}")
    return build


def root_row_index(change):
    """Outlook 2007's root folder hierarchy table (NID 0x12D), whose row index (an ANSI BTH of 6-byte records) has
    `change`."""
    def build():
        pst = load("outlook2007/outlook2007_named_properties.pst")
        bid = pst.nodes[0x12D][0]
        where, offset = tcinfo(pst, 0x12D)
        data = pst.block(bid)
        hid_header = struct.unpack_from("<I", data, offset + 10)[0]
        bth = heap_item(pst, bid, hid_header)[0]
        assert data[bth] == 0xB5 and data[bth + 1] == 4 and data[bth + 2] == 2 and data[bth + 3] == 0
        records = heap_item(pst, bid, struct.unpack_from("<I", data, bth + 4)[0])[0]
        if change == "the first record's dwRowIndex set to the second's":
            return pst.apply([(where, records + 4, data[records + 10:records + 12])])
        if change == "hidRoot 0":
            return pst.apply([(where, bth + 4, u32(0))])
        if change == "bType 0":
            return pst.apply([(where, bth, bytes([0]))])
        if change == "cbEnt 4":
            return pst.apply([(where, bth + 2, bytes([4]))])
        if change == "hidRoot naming no heap item":
            return pst.apply([(where, bth + 4, u32(0x7FE0))])
        raise ValueError(change)
    build.__doc__ = root_row_index.__doc__.replace("`change`", change)
    return build


def root_row_matrix_shortened(by):
    """Outlook 2007's root folder hierarchy table (NID 0x12D), whose row matrix, a heap item of five 55-byte rows, is
    `by` bytes shorter, with the heap items after it moved back and the page map changed to match."""
    def build():
        pst = load("outlook2007/outlook2007_named_properties.pst")
        bid = pst.nodes[0x12D][0]
        where, offset = tcinfo(pst, 0x12D)
        data = pst.block(bid)
        hid = struct.unpack_from("<I", data, offset + 14)[0]
        ib_hnpm = struct.unpack_from("<H", data, 0)[0]
        c_alloc = struct.unpack_from("<H", data, ib_hnpm)[0]
        rgib = list(struct.unpack_from(f"<{c_alloc + 1}H", data, ib_hnpm + 4))
        item = (hid >> 5) - 1
        start, end = rgib[item], rgib[item + 1]
        assert end - start == 5 * 55 and rgib[-1] <= ib_hnpm
        moved = data[end:rgib[-1]] + bytes(by)
        rgib[item + 1:] = [ib - by for ib in rgib[item + 1:]]
        return pst.apply([(where, end - by, moved), (where, ib_hnpm + 4, struct.pack(f"<{c_alloc + 1}H", *rgib))])
    build.__doc__ = root_row_matrix_shortened.__doc__.replace("`by`", str(by))
    return build


def row_matrix_lcb_total_too_big(by):
    """Outlook 97's many_messages sample, whose Inbox (NID 0x8082) has 600 rows of 60 bytes in an XBLOCK of five
    blocks, four of 136 rows and one of 56, with the XBLOCK's lcbTotal `by` bytes too big."""
    def build():
        pst = load("outlook97/outlook97_many_messages.pst")
        bid = next(bid for bid, (ib, cb) in pst.blocks.items() if ib == 31424)
        lcb_total = struct.unpack_from("<I", pst.block(bid), 4)[0]
        assert lcb_total == 36080
        return pst.apply([(f"block{bid:X}", 4, u32(lcb_total + by))])
    build.__doc__ = row_matrix_lcb_total_too_big.__doc__.replace("`by`", f"{by:,}")
    return build


def inbox_messages(reading):
    """How many messages the reading has, and the errors it had reading the Inbox's contents table."""
    messages = sum(1 for o in reading["objects"].values() if o.get("kind") == "message")
    errors = [e for e in reading.get("errors", []) if "8082" in e or "808E" in e.upper()]
    return f"{messages} messages" + (f", {errors[0][:80]}" if errors else "")


# The names of the folders in Outlook 2007's root folder, in its hierarchy table's order.
ROOT_FOLDER_NAMES = "['SPAM Search Folder 2', 'Top of Personal Folders', 'Search Root', 'IPM_VIEWS', 'IPM_COMMON_VIEWS']"


def root_hierarchy_cells(*tags):
    """The values the root folder's hierarchy table gives for `tags`, the same in every row, or each row's."""
    def detail(reading):
        rows = reading.get("root_hierarchy", [])
        parts = []
        for tag in tags:
            values = [row.get(f"{tag:08X}", row.get(f"{tag & 0xFFFF0000 | 0x000A:08X}", "none")) for row in rows]
            values = [v["error"] if isinstance(v, dict) else v for v in values]
            parts.append(f"{tag:08X} " + (str(values[0]) if len(set(map(str, values))) == 1 else str(values)))
        return ", ".join(parts)
    return detail


def zero_row_size():
    """The committed sample whose shared hierarchy table has a row size of 0 (OutlookBugs.md)."""
    with open(os.path.join(RESOURCES, "outlook97", "outlook97_zero_row_size.pst"), "rb") as f:
        return f.read()


def root_folder_properties():
    """The root folder's (NID 0x122) heap has a client signature of 0xEC, which no heap type has, in the Enron
    sample (OutlookBugs.md). In Outlook's own samples, the same damage makes GetProps fail instead."""
    pst = load("EDRM Enron Email Data Set/sample.pst")
    return pst.apply([(f"block{pst.nodes[0x122][0]:X}", 3, bytes([0xEC]))])


def string_column_cb_data():
    """The receive folder table's (NID 0x62B) first column, PidTagMessageClass, has a cbData of 0x84 (OutlookBugs.md)."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = tcinfo(pst, 0x62B)
    # The column descriptions follow the 22-byte TCINFO header: tag, ibData, cbData and iBit ([MS-PST] 2.3.4.2).
    assert struct.unpack_from("<IHB", pst.block(int(where[5:], 16)), offset + 22) == (0x001A001E, 12, 4)
    return pst.apply([(where, offset + 22 + 6, bytes([0x84]))])


def no_password():
    """The message store (NID 0x21) stores PidTagPstPassword as property 0x67FE, so it has none."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = property_record(pst, 0x21, 0x67FF)
    return pst.apply([(where, offset, u16(0x67FE))])


def name_to_id_map(tag_id, new_id=None, new_type=None, new_value=None):
    """Changes property `tag_id` of the Name-to-ID-Map (NID 0x61): its ID, its type, or its value or HNID."""
    def build():
        pst = load("outlook97/outlook97_named_properties.pst")
        where, offset = property_record(pst, 0x61, tag_id)
        edits = []
        if new_id is not None:
            edits.append((where, offset, u16(new_id)))
        if new_type is not None:
            edits.append((where, offset + 2, u16(new_type)))
        if new_value is not None:
            edits.append((where, offset + 4, u32(new_value)))
        return pst.apply(edits)
    changes = [f"its ID to {new_id:#06x}" if new_id is not None else "",
               f"its type to {new_type:#06x}" if new_type is not None else "",
               f"its value or HNID to {new_value:#x}" if new_value is not None else ""]
    build.__doc__ = f"The Name-to-ID-Map's property {tag_id:#06x}, with " + " and ".join(c for c in changes if c) + "."
    return build


def receive_folder_column():
    """The receive folder table's (NID 0x62B) column 0x66050003 has the type PT_SHORT (0x0002)."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = tcinfo(pst, 0x62B)
    # The column descriptions follow the 22-byte TCINFO header, each starting with its tag's type.
    assert struct.unpack_from("<I", pst.block(int(where[5:], 16)), offset + 22 + 8)[0] == 0x66050003
    return pst.apply([(where, offset + 22 + 8, u16(0x0002))])


def retyped(tag_id, new_type, new_id=None):
    """The attachments sample's message (NID 0x200024) with its property `tag_id` stored as `new_type`, and as
    property `new_id` if given."""
    def build():
        pst = load("outlook97/outlook97_attachments.pst")
        where, offset = property_record(pst, 0x200024, tag_id)
        return pst.apply([(where, offset, u16(new_id or tag_id) + u16(new_type))])
    build.__doc__ = (f"The attachments sample's message (NID 0x200024) has its property {tag_id:#06x} stored with the type "
                     f"{new_type:#06x}" + (f", as property {new_id:#06x}." if new_id else "."))
    return build


def message_properties(*ids):
    """What MSPST32 gave for these properties of the message (NID 0x200024)."""
    def detail(reading):
        props = reading["objects"]["200024"]["props"]
        if "hresult" in props:
            return f"the message's GetProps failed: {props['hresult']}"
        found = [tag + (f" with {value['error']}" if isinstance(value, dict) and "error" in value else "")
                 for tag, value in sorted(props.items()) if int(tag[:4], 16) in ids]
        return f"the message's {', '.join(found) or 'nothing'}"
    return detail


def store_state(reading):
    return f"store state {reading['store'].get('340E0003', 0):#x}"


def data_tree_body(reading):
    body = next(o["props"]["1000001E"] for o in reading["objects"].values()
                if len(o.get("props", {}).get("1000001E", "")) > 50_000)
    line = "The quick brown fox jumps over the lazy dog. 0123456789\r\n"
    stored = (line * (100_000 // len(line) + 1))[:100_000]
    return f"a body of {len(body):,} characters" + (", the file's first" if body.startswith(stored) else "")


def error_code_value(reading):
    props = reading["objects"]["200024"]["props"]
    if "hresult" in props:
        return f"the message's GetProps failed: {props['hresult']}"
    found = [f"{tag} with {value['error']}" for tag, value in sorted(props.items()) if tag.startswith("7C01")]
    return f"the message's 0x7C01 as {', '.join(found) or 'nothing'}"


def ipm_subtree_name(reading):
    """The display name of the folder the message store's PidTagIpmSubtreeEntryId names, after MSPST32 logs on."""
    entry_id = reading["store"].get("35E00102", "")
    folder = reading["objects"].get(f"{struct.unpack('<I', bytes.fromhex(entry_id[-8:]))[0]:X}" if entry_id else "")
    props = (folder or {}).get("props", {})
    return f"IPM subtree {props.get('3001001E') or props.get('3001001F')!r}"


def deleted_items_properties(reading):
    props = reading["objects"]["8042"]["props"]
    return f"Deleted Items' GetProps failed: {props['hresult']}" if "hresult" in props else "Deleted Items read"


def deleted_items_comment(reading):
    props = reading["objects"]["8042"]["props"]
    if "hresult" in props:
        return f"Deleted Items' GetProps failed: {props['hresult']}"
    return f"Deleted Items' comment as {', '.join(sorted(tag for tag in props if tag.startswith('3004'))) or 'nothing'}"


def first_message_html(reading):
    props = reading["objects"]["200024"]["props"]
    if "hresult" in props:
        return f"the message's GetProps failed: {props['hresult']}"
    return f"the message's PidTagHtml as {', '.join(f'{t} with {v}' for t, v in props.items() if t.startswith('1013'))}"


def first_message_rtf(reading):
    props = reading["objects"]["200024"]["props"]
    if "hresult" in props:
        return f"the message's GetProps failed: {props['hresult']}"
    return f"the message's {', '.join(f'{t} with {v}' for t, v in sorted(props.items()) if t[:4] in ('1009', '0E1F'))}"


def enron_rtf_in_sync(reading):
    props = reading["objects"]["200024"]["props"]
    if "hresult" in props:
        return f"the message's GetProps failed: {props['hresult']}"
    sync = next((f"{t} with {v}" for t, v in props.items() if t[:4] == "0E1F"), "no 0E1F")
    rtf = next(((t, v) for t, v in props.items() if t[:4] == "1009"), None)
    if rtf is None:
        rtf = "no RTF"
    elif isinstance(rtf[1], dict):
        rtf = f"RTF {rtf[1]}"
    else:
        rtf = "the RTF as stored" if rtf[1].startswith("3d010000") else "the RTF rebuilt"
    return f"the message's {sync}, {rtf}"


def first_message_body(reading):
    props = reading["objects"]["200024"]["props"]
    if "hresult" in props:
        return f"the message's GetProps failed: {props['hresult']}"
    return f"the message's PidTagBody as {', '.join(f'{t} with {v}' for t, v in props.items() if t.startswith('1000'))}"


def row_index_entry_size():
    """Deleted Items' contents table (NID 0x804E), which has no rows, with a row index whose cbEnt is 4, as in an
    Outlook 2007 0xAC table, where an ANSI file's tables have 2."""
    pst = load("outlook97/outlook97_attachments.pst")
    where, offset = tcinfo(pst, 0x804E)
    bid = pst.nodes[0x804E][0]
    hid = struct.unpack_from("<I", pst.block(bid), offset + 10)[0]
    header = heap_item(pst, bid, hid)[0]
    assert pst.block(bid)[header + 2] == 2
    return pst.apply([(where, header + 2, bytes([4]))])


def top_folder_properties(reading):
    props = reading["objects"]["8022"]["props"]
    if "hresult" in props:
        return f"Top of Personal Folders' GetProps failed: {props['hresult']}"
    return "Top of Personal Folders' properties read"


def sent_items_associated_contents(reading):
    failed = [e for e in reading["errors"] if e.startswith("contents 80C2:")]
    return f"Sent Items' {failed[0]}" if failed else "Sent Items' associated contents read"


def root_hierarchy_errors(reading):
    errors = [e for e in reading.get("errors", []) if e.startswith("hierarchy 122")]
    return "; ".join(errors) if errors else "the root folder's hierarchy table read"


def deleted_items_comment_value(reading):
    props = reading["objects"]["8042"]["props"]
    if "hresult" in props:
        return f"Deleted Items' GetProps failed: {props['hresult']}"
    return f"Deleted Items' comment {', '.join(f'{t} {v!r}' for t, v in props.items() if t.startswith('3004'))}"


def deleted_items_contents(reading):
    failed = [e for e in reading["errors"] if e.startswith("contents 8042:")]
    return f"Deleted Items' {failed[0]}" if failed else "Deleted Items' contents table read"


def deleted_items_id_zero(reading):
    props = reading["objects"]["8042"]["props"]
    if "hresult" in props:
        return f"Deleted Items' GetProps failed: {props['hresult']}"
    return f"Deleted Items' property 0 as {', '.join(f'{t} with {v}' for t, v in props.items() if t.startswith('0000'))}"


REFUSED_EXTENDED = "refused by ConfigureMsgService: 80040119"
REFUSED_CORRUPT = "refused by ConfigureMsgService: 80040600"
REFUSED_LOGON = "refused by ConfigureMsgService: 80040111"
RETURNED_UNREADABLE = "MSPST32 returned a pointer that can't be read"
# Outlook 2003's, 2007's and 2010's DLLs are built with stack buffer checks (/GS): one that finds its stack buffer
# overrun ends the process with TerminateProcess(GetCurrentProcess(), code). Outlook 2003's code is
# ERROR_STACK_BUFFER_OVERRUN, and Outlook 2007's and 2010's, built with Visual C++ 8 and 9, is
# STATUS_STACK_BUFFER_OVERRUN.
STACK_OVERRUN = "ended the process: a stack buffer overrun (0x502)"
STACK_OVERRUN_STATUS = "ended the process: a stack buffer overrun (0xC0000409)"

# (name, how the file is made, what else an opened file's outcome says, the outcome in 97, 98, 2000, 2002, 2003, 2007
# and 2010). Outlook 2003 adds a search folder, Content.Filter, to a file it opens, so it reads one folder more, and
# Outlook 2007 adds another, All Messages, which Outlook 2010 doesn't.
CASES = [
    ("search_activity_list_missing", search_activity_list_missing, None,
     (REFUSED_EXTENDED, REFUSED_EXTENDED, "opens, 9 folders", "opens, 9 folders")
     + ("opens, 10 folders",)
     + ("opens, 11 folders",)
     + ("opens, 10 folders",)),
    ("search_gatherer_descriptor_missing", search_gatherer_descriptor_missing, None,
     ("opens, 11 folders",) * 5 + ("crashed at MSPST32.DLL+0x1E25C",)
     + (REFUSED_EXTENDED,)),
    ("search_folder_property_context_unreadable", search_folder_property_context_unreadable, None,
     ("opens, 11 folders",) * 3
     + ("crashed at MSMAPI32.DLL+0x11FE2", "refused by ConfigureMsgService: 80040600", "crashed at MSPST32.DLL+0x14676")
     + ("crashed at MSPST32.DLL+0x10B10",)),
    ("reserved_heap_user_root", reserved_heap_user_root, None,
     ("opens, 12 folders",) * 5 + ("refused by OpenMsgStore: 8004011D",)
     + ("opens, 12 folders",)),
    ("subnode_block_is_a_heap", subnode_block_is_a_heap, None,
     ("refused by ConfigureMsgService: 80040119",) * 4 + ("opens, 11 folders", "opens, 12 folders",
                                                           "crashed at MSPST32.DLL+0x17420")),
    ("heap_free_count", heap_free_count, deleted_items_properties,
     ("opens, 9 folders, Deleted Items read",) * 4 + ("opens, 10 folders, Deleted Items read",)
     + ("opens, 11 folders, Deleted Items read",) + ("crashed at MSPST32.DLL+0x7F911",)),
    ("ipm_subtree_flags_outlook97", ipm_subtree_entry_id_flags("outlook97/outlook97_attachments.pst"), ipm_subtree_name,
     ("opens, 9 folders, IPM subtree 'Top of Personal Folders'",) * 4
     + ("opens, 10 folders, IPM subtree 'Top of Personal Folders'",)
     + ("opens, 11 folders, IPM subtree 'Top of Personal Folders'",)
     + ("opens, 11 folders, IPM subtree 'Top of Outlook data file'",)),
    ("ipm_subtree_flags_outlook2010", ipm_subtree_entry_id_flags("outlook2010/outlook2010_attachments.pst"),
     ipm_subtree_name,
     ("opens, 11 folders, IPM subtree 'Top of Personal Folders'",) * 5
     + ("opens, 12 folders, IPM subtree 'Top of Personal Folders'",)
     + ("opens, 10 folders, IPM subtree 'Top of Outlook data file'",)),
    ("column_out_of_order_undefined_type", column_out_of_order_undefined_type, root_hierarchy_errors,
     ("opens, 11 folders, the root folder's hierarchy table read",) * 5
     + ("opens, 1 folders, hierarchy 122: HrQueryAllRows failed: 0x80040817",)
     + ("opens, 1 folders, hierarchy 122: HrQueryAllRows failed: 0x80040817",)),
    ("column_ibit_past_ceb", column_ibit_past_ceb, None,
     ("opens, 10 folders",) * 4 + ("refused by OpenMsgStore: 80040119", "crashed at OLMAPI32.DLL+0x2A2997")
     + ("opens, 11 folders",)),
    ("unicode_row_index_past_rows", unicode_row_index_past_rows, None,
     ("refused by ConfigureMsgService: 80040119",) * 4 + ("crashed at MSPST32.DLL+0x45393", "opens, 11 folders")
     + ("opens, 10 folders",)),
    ("receive_folder_row_without_class", receive_folder_row_without_class, None,
     ("refused by OpenMsgStore: 8004010F",) * 7),
    ("column_missed_by_binary_search", renamed_root_hierarchy_column(0x36020003, 0x00010003),
     root_hierarchy_cells(0x00010003, 0x3001001E),
     ("opens, 11 folders, 00010003 8004010F, 3001001E " + ROOT_FOLDER_NAMES,) * 7),
    ("row_index_entry_to_another_row", root_row_index("the first record's dwRowIndex set to the second's"),
     root_hierarchy_cells(0x3001001E),
     ("opens, 10 folders, 3001001E ['Top of Personal Folders', 'Top of Personal Folders', 'Search Root', "
      "'IPM_VIEWS', 'IPM_COMMON_VIEWS']",) * 5
     + ("opens, 11 folders, 3001001E " + ROOT_FOLDER_NAMES,)
     + ("opens, 11 folders, 3001001E " + ROOT_FOLDER_NAMES,)),
    ("row_index_empty", root_row_index("hidRoot 0"), root_hierarchy_cells(0x3001001E),
     ("opens, 6 folders, 3001001E Top of Personal Folders",) * 5 + ("opens, 11 folders, 3001001E " + ROOT_FOLDER_NAMES,)
     + ("opens, 11 folders, 3001001E " + ROOT_FOLDER_NAMES,)),
    ("row_index_btype", root_row_index("bType 0"), root_hierarchy_cells(0x3001001E),
     ("opens, 1 folders, 3001001E []",) * 5 + (REFUSED_CORRUPT,)
     + ("opens, 1 folders, 3001001E []",)),
    ("row_index_cbent", root_row_index("cbEnt 4"), root_hierarchy_cells(0x3001001E),
     ("opens, 1 folders, 3001001E []",) * 5 + (REFUSED_CORRUPT,)
     + ("opens, 1 folders, 3001001E []",)),
    ("row_index_hidroot_missing", root_row_index("hidRoot naming no heap item"), root_hierarchy_cells(0x3001001E),
     ("opens, 1 folders, 3001001E []",) * 5 + ("opens, 11 folders, 3001001E " + ROOT_FOLDER_NAMES,)
     + ("opens, 11 folders, 3001001E " + ROOT_FOLDER_NAMES,)),
    ("row_matrix_one_row_short", root_row_matrix_shortened(55), root_hierarchy_cells(0x3001001E),
     ("opens, 10 folders, 3001001E ['SPAM Search Folder 2', 'Top of Personal Folders', 'Search Root', 'IPM_VIEWS']",)
     * 7),
    ("row_matrix_part_row", root_row_matrix_shortened(1), root_hierarchy_cells(0x3001001E),
     ("opens, 1 folders, 3001001E []",) * 5 + (REFUSED_CORRUPT,)
     + ("opens, 1 folders, 3001001E []",)),
    ("row_matrix_lcb_total_part_row", row_matrix_lcb_total_too_big(1000), inbox_messages,
     ("opens, 9 folders, 0 messages, contents 8082: table failed: 0x80040600",) * 4
     + ("opens, 10 folders, 0 messages, contents 8082: table failed: 0x80040600",
        "opens, 11 folders, 0 messages, contents 8082: table failed: 0x80040600")
     + ("opens, 10 folders, 0 messages, contents 8082: table failed: 0x80040600",)),
    ("row_matrix_lcb_total_whole_rows", row_matrix_lcb_total_too_big(1020), inbox_messages,
     ("opens, 9 folders, 600 messages",) * 4 + ("opens, 10 folders, 600 messages", "opens, 11 folders, 600 messages")
     + ("opens, 10 folders, 600 messages",)),
    ("column_found_by_binary_search", renamed_root_hierarchy_column(0x36030003, 0x00020003),
     root_hierarchy_cells(0x00020003, 0x3001001E),
     ("opens, 11 folders, 00020003 0, 3001001E 8004010F",) * 5
     + ("opens, 11 folders, 00020003 0, 3001001E " + ROOT_FOLDER_NAMES,)
     + ("opens, 11 folders, 00020003 0, 3001001E " + ROOT_FOLDER_NAMES,)),
    ("search_activity_list_unreadable", search_activity_list_unreadable, None,
     (REFUSED_CORRUPT, REFUSED_CORRUPT, "opens, 12 folders", "opens, 12 folders")
     + ("opens, 12 folders",)
     + ("opens, 13 folders",)
     + ("opens, 12 folders",)),
    ("search_folder_tables", search_folder_tables, store_state,
     ("opens, 12 folders, store state 0x0", "opens, 12 folders, store state 0x0",
      "opens, 12 folders, store state 0x1000000", "opens, 12 folders, store state 0x1000000")
     + ("opens, 12 folders, store state 0x1000000",)
     + (REFUSED_EXTENDED,)
     + (REFUSED_EXTENDED,)),
    ("cell_existence_block_42", cell_existence_block(42), None,
     ("opens, 9 folders", "opens, 9 folders", "opens, 5 folders", "opens, 5 folders")
     + ("opens, 6 folders",)
     + ("refused by ConfigureMsgService: 80040604",)
     + ("opens, 6 folders",)),
    ("cell_existence_block_52", cell_existence_block(52), None,
     ("opens, 5 folders", "opens, 5 folders", "opens, 5 folders", "opens, 5 folders")
     + ("opens, 6 folders",)
     + ("refused by ConfigureMsgService: 80040604",)
     + ("opens, 6 folders",)),
    ("cell_existence_block_256", cell_existence_block(256), None,
     ("opens, 9 folders", "opens, 9 folders", "opens, 5 folders", "opens, 5 folders")
     + ("opens, 6 folders",)
     + ("opens, 7 folders",)
     + ("opens, 6 folders",)),
    ("cell_existence_block_65535", cell_existence_block(65535), None,
     ("opens, 5 folders",) * 4 + ("opens, 6 folders", "crashed at MSVCR80.DLL+0x17181")
     + ("opens, 6 folders",)),
    ("undefined_type", undefined_type, deleted_items_comment,
     ("opens, 9 folders, Deleted Items' comment as 3004CFFF", "opens, 9 folders, Deleted Items' comment as 3004FFFF",
      "crashed at MSPST32.DLL+0x1F245", "opens, 9 folders, Deleted Items' GetProps failed: 80070057")
     + ("opens, 10 folders, Deleted Items' GetProps failed: 80070057",)
     + ("opens, 11 folders, Deleted Items' GetProps failed: 80070057",)
     + ("opens, 10 folders, Deleted Items' GetProps failed: 80070057",)),
    ("unicode_in_ansi", unicode_in_ansi, deleted_items_comment,
     ("opens, 9 folders, Deleted Items' comment as 3004001F",) * 3
     + ("opens, 9 folders, Deleted Items' comment as 3004000A",)
     + ("opens, 10 folders, Deleted Items' comment as 3004000A",)
     + ("opens, 11 folders, Deleted Items' comment as 3004000A",)
     + ("opens, 10 folders, Deleted Items' comment as 3004000A",)),
    ("html_unreadable", html_unreadable, first_message_html,
     ("opens, 9 folders, the message's GetProps failed: 80040119",) * 3
     + ("opens, 9 folders, the message's PidTagHtml as 1013000A with {'error': '80040119'}",)
     + ("opens, 10 folders, the message's PidTagHtml as 1013000A with {'error': '80040119'}",)
     + ("opens, 11 folders, the message's PidTagHtml as 1013000A with {'error': '80040119'}",)
     + ("opens, 10 folders, the message's PidTagHtml as 1013000A with {'error': '80040119'}",)),
    ("rtf_unreadable", rtf_unreadable, first_message_rtf,
     ("opens, 9 folders, the message's GetProps failed: 80040119",) * 4
     + ("opens, 10 folders, the message's 0E1F000B with True, 1009000A with {'error': '80040119'}",
        "opens, 11 folders, the message's 0E1F000A with {'error': '80040119'}, 1009000A with {'error': '80040119'}")
     + ("opens, 10 folders, the message's 0E1F000A with {'error': '80040119'}, 1009000A with {'error': '80040119'}",)),
    ("stored_rtf_in_sync_false", stored_rtf_in_sync_false, enron_rtf_in_sync,
     ("opens, 10 folders, the message's 0E1F000B with False, the RTF as stored",) * 4
     + ("opens, 11 folders, the message's 0E1F000B with True, the RTF as stored",
        "opens, 12 folders, the message's 0E1F000B with False, the RTF rebuilt")
     + ("opens, 11 folders, the message's 0E1F000B with False, the RTF rebuilt",)),
    ("stored_rtf_in_sync_rtf_unreadable", stored_rtf_in_sync_rtf_unreadable, enron_rtf_in_sync,
     ("opens, 10 folders, the message's GetProps failed: 80040119",) * 4
     + ("opens, 11 folders, the message's 0E1F000B with True, RTF {'error': '80040119'}",
        "opens, 12 folders, the message's 0E1F000A with {'error': '80040119'}, RTF {'error': '80040119'}")
     + ("opens, 11 folders, the message's 0E1F000A with {'error': '80040119'}, RTF {'error': '80040119'}",)),
    ("body_unreadable", body_unreadable, first_message_body,
     ("opens, 9 folders, the message's GetProps failed: 80040119",) * 4
     + ("opens, 10 folders, the message's PidTagBody as 1000000A with {'error': '80040119'}",)
     + ("opens, 11 folders, the message's PidTagBody as 1000000A with {'error': '80040119'}",)
     + ("opens, 10 folders, the message's PidTagBody as 1000000A with {'error': '80040119'}",)),
    ("comment_hnid_1", comment_hnid_1, deleted_items_comment_value,
     ("opens, 9 folders, Deleted Items' comment 3004001E ''",) * 4
     + ("opens, 10 folders, Deleted Items' comment 3004001E ''", "opens, 11 folders, Deleted Items' comment 3004001E ''")
     + ("opens, 10 folders, Deleted Items' comment 3004001E ''",)),
    ("property_id_zero", property_id_zero, deleted_items_id_zero,
     ("opens, 9 folders, Deleted Items' property 0 as 0000000A with {'error': '8004010F'}",) * 3
     + ("opens, 9 folders, Deleted Items' GetProps failed: 80070057",)
     + ("opens, 10 folders, Deleted Items' GetProps failed: 80070057",)
     + ("opens, 11 folders, Deleted Items' GetProps failed: 80070057",)
     + ("opens, 10 folders, Deleted Items' GetProps failed: 80070057",)),
    ("row_index_entry_size", row_index_entry_size, deleted_items_contents,
     ("opens, 9 folders, Deleted Items' contents 8042: table failed: 0x80040600",) * 4
     + ("opens, 10 folders, Deleted Items' contents 8042: table failed: 0x80040600",)
     + ("opens, 11 folders, Deleted Items' contents 8042: table failed: 0x80040600",)
     + ("opens, 10 folders, Deleted Items' contents 8042: table failed: 0x80040600",)),
    ("guid_wrong_size", guid_wrong_size, None,
     (RETURNED_UNREADABLE, RETURNED_UNREADABLE, RETURNED_UNREADABLE, "crashed at MSVCRT.DLL+0x16AB")
     + ("crashed at MSMAPI32.DLL+0x11A18",)
     + ("crashed at MSVCR80.DLL+0x14E20",)
     + ("crashed at MSVCR90.DLL+0x3AF60",)),
    ("lcb_total", lcb_total, data_tree_body,
     ("opens, 9 folders, a body of 100,100 characters, the file's first",) * 4
     + ("opens, 10 folders, a body of 100,100 characters, the file's first",)
     + ("opens, 11 folders, a body of 100,100 characters, the file's first",)
     + ("opens, 10 folders, a body of 100,100 characters, the file's first",)),
    ("error_code", error_code, error_code_value,
     ("opens, 9 folders, the message's 0x7C01 as 7C01000A with 00000000",) * 3
     + ("opens, 9 folders, the message's GetProps failed: 80070057",)
     + ("opens, 10 folders, the message's GetProps failed: 80070057",)
     + ("opens, 11 folders, the message's GetProps failed: 80070057",)
     + ("opens, 10 folders, the message's GetProps failed: 80070057",)),
    ("folder_properties_unreadable", folder_properties_unreadable, deleted_items_properties,
     ("opens, 9 folders, Deleted Items' GetProps failed: 80040600",) * 3 + ("crashed at MSMAPI32.DLL+0x11FE2",)
     + ("crashed at MSMAPI32.DLL+0x2B2EB",)
     + (REFUSED_CORRUPT,)
     + ("crashed at OLMAPI32.DLL+0xE46F1",)),
    ("top_folder_properties_unreadable", top_folder_properties_unreadable, top_folder_properties,
     ("opens, 11 folders, Top of Personal Folders' GetProps failed: 80040600",) * 3
     + ("crashed at MSMAPI32.DLL+0x11FE2", "crashed at MSMAPI32.DLL+0x2B2EB", "crashed at OLMAPI32.DLL+0x54C1E")
     + ("crashed at OLMAPI32.DLL+0xE46F1",)),
    ("table_bid_reserved_bit", table_bid_reserved_bit, sent_items_associated_contents,
     ("opens, 11 folders, Sent Items' associated contents read",) * 5
     + ("opens, 11 folders, Sent Items' contents 80C2: HrQueryAllRows failed: 0x80040881",)
     + ("opens, 11 folders, Sent Items' contents 80C2: HrQueryAllRows failed: 0x80040881",)),
    ("zero_row_size", zero_row_size, None,
     ("crashed at MSPST32.DLL+0x40980", "crashed at MSPST32.DLL+0x3FB1F", "crashed at MSPST32.DLL+0x1FBCF",
      "crashed at MSPST32.DLL+0x1D9F8")
     + ("crashed at MSPST32.DLL+0xFE5E",)
     + ("crashed at MSPST32.DLL+0x17EE9",)
     + ("crashed at MSPST32.DLL+0x15AB7",)),
    ("string_column_cb_data", string_column_cb_data, None,
     ("crashed at MSPST32.DLL+0x19824", "crashed at MSPST32.DLL+0x19961", "crashed at MSPST32.DLL+0xE321",
      "crashed at MSPST32.DLL+0x9536")
     + (STACK_OVERRUN, STACK_OVERRUN_STATUS, STACK_OVERRUN_STATUS)),
    ("no_password", no_password, None, (REFUSED_LOGON,) * 7),
    ("receive_folder_column", receive_folder_column, None, ("refused by OpenMsgStore: 80040119",) * 5
     + ("refused by OpenMsgStore: 8004010F",)
     + ("refused by OpenMsgStore: 8004010F",)),
    ("nameid_no_bucket_count", name_to_id_map(0x0001, new_id=0x0005), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 8004010F",)
     + ("refused by ConfigureMsgService: 8004010F",)
     + ("refused by ConfigureMsgService: 8004010F",)),
    ("nameid_bucket_count_type", name_to_id_map(0x0001, new_type=0x0002), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 8004010F",)
     + ("refused by ConfigureMsgService: 8004010F",)
     + ("refused by ConfigureMsgService: 8004010F",)),
    ("nameid_bucket_count_0", name_to_id_map(0x0001, new_value=0), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 80040600",)
     + (REFUSED_CORRUPT,)
     + (REFUSED_CORRUPT,)),
    ("nameid_bucket_count_1000", name_to_id_map(0x0001, new_value=0x1000), None,
     ("opens, 9 folders",) * 4 + ("opens, 10 folders",)
     + ("opens, 11 folders",)
     + ("opens, 10 folders",)),
    ("nameid_bucket_count_1001", name_to_id_map(0x0001, new_value=0x1001), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 80040600",)
     + (REFUSED_CORRUPT,)
     + (REFUSED_CORRUPT,)),
    ("nameid_no_string_stream", name_to_id_map(0x0004, new_id=0x0005), None,
     ("opens, 9 folders",) * 4 + ("refused by OpenMsgStore: 8004011C",)
     + ("refused by OpenMsgStore: 8004011C",)
     + ("refused by OpenMsgStore: 8004011C",)),
    ("nameid_entry_stream_type", name_to_id_map(0x0003, new_type=0x0003), None,
     ("opens, 9 folders",) * 4 + ("refused by OpenMsgStore: 8004011C",)
     + ("refused by OpenMsgStore: 8004011C",)
     + ("refused by OpenMsgStore: 8004011C",)),
    ("nameid_guid_stream_unreadable", name_to_id_map(0x0002, new_value=0x7FE0), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 80040119",)
     + (REFUSED_EXTENDED,)
     + (REFUSED_EXTENDED,)),
    ("nameid_bucket_unreadable", name_to_id_map(0x1076, new_value=0x7FE0), None,
     ("opens, 9 folders",) * 4 + ("opens, 10 folders",)
     + ("opens, 11 folders",)
     + ("opens, 10 folders",)),
    ("required_of_another_type", retyped(0x300B, 0x001E), message_properties(0x300B),
     ("opens, 9 folders, the message's 300B000A with 8004010F",) * 4
     + ("opens, 10 folders, the message's 300B000A with 8004010F",)
     + ("opens, 11 folders, the message's 300B000A with 8004010F",)
     + ("opens, 10 folders, the message's 300B000A with 8004010F",)),
    ("message_flags_of_another_type", retyped(0x0E07, 0x000B), message_properties(0x0E07),
     ("opens, 9 folders, the message's GetProps failed: 80040600",) * 4
     + ("opens, 10 folders, the message's GetProps failed: 80040600",)
     + ("opens, 11 folders, the message's GetProps failed: 80040600",)
     + ("opens, 10 folders, the message's GetProps failed: 80040600",)),
    ("body_of_another_type", retyped(0x1000, 0x0102), message_properties(0x1000, 0x1009, 0x1013),
     ("opens, 9 folders, the message's 10000102",) * 4
     + ("opens, 10 folders, the message's 1000000A with 8004010F",)
     + ("opens, 11 folders, the message's 1000000A with 8004010F",)
     + ("opens, 10 folders, the message's 1000000A with 8004010F",)),
    ("html_as_string", retyped(0x1000, 0x001E, 0x1013), message_properties(0x1000, 0x1009, 0x1013),
     ("opens, 9 folders, the message's 1013001E",) * 4
     + ("opens, 10 folders, the message's 1000001E, 10090102, 10130102",)
     + ("opens, 11 folders, the message's 1000001E, 10090102, 10130102",)
     + ("opens, 10 folders, the message's 1000001E, 10090102, 10130102",)),
    ("html_as_binary", retyped(0x1000, 0x0102, 0x1013), message_properties(0x1000, 0x1009, 0x1013),
     ("opens, 9 folders, the message's 10130102",) * 3 + ("opens, 9 folders, the message's 1013001E",)
     + ("opens, 10 folders, the message's 1000001E, 10090102, 10130102",)
     + ("opens, 11 folders, the message's 1000001E, 10090102, 10130102",)
     + ("opens, 10 folders, the message's 1000001E, 10090102, 10130102",)),
    ("root_folder_properties", root_folder_properties, None,
     ("crashed at MAPI32.DLL+0x3A095", "crashed at MAPI32.DLL+0x38AF4", "crashed at MSMAPI32.DLL+0x49D4F",
      "crashed at MSMAPI32.DLL+0x4C276")
     + ("crashed at MSMAPI32.DLL+0x85E09",)
     + ("crashed at OLMAPI32.DLL+0x240B61",)
     + ("crashed at OLMAPI32.DLL+0x25F87E",)),
]


def outcome(reading, detail):
    """One line for what MSPST32 did with a file, with `detail`'s description of what it read, if it opened it."""
    if reading["outcome"] == "rejected":
        match = re.match(r"(\w+) failed: 0x([0-9A-F]{8})", reading["detail"])
        return f"refused by {match.group(1)}: {match.group(2)}" if match else f"refused: {reading['detail']}"
    if reading["outcome"] == "crashed" and " in read_values" in reading.get("where", ""):
        return RETURNED_UNREADABLE  # MSPST32 returned, and the script crashed reading what it returned
    if reading["outcome"] == "crashed" and "TerminateProcess(1282)" in reading.get("detail", ""):
        return STACK_OVERRUN
    if reading["outcome"] == "crashed" and f"TerminateProcess({0xC0000409})" in reading.get("detail", ""):
        return STACK_OVERRUN_STATUS
    if reading["outcome"] != "ok":
        return f"{reading['outcome']} at {reading.get('at') or reading.get('detail')}"
    folders = sum(1 for o in reading["objects"].values() if o.get("kind") == "folder")
    return f"opens, {folders} folders" + (f", {detail(reading)}" if detail else "")


def run_version(version, folder):
    """In its own process: runs `version`'s MSPST32 on every file in `folder`, writing <name>.<version>.json."""
    import fuzz
    import mspst
    mspst.VERSION = version
    mspst.DUMP_LIMIT = 1 << 31
    emu = mspst.emulator()
    paths = []
    for name, *_ in CASES:
        if not os.path.exists(os.path.join(folder, f"{name}.pst")):
            continue
        path = os.path.join(folder, f"{name}.{version}.pst")
        with open(os.path.join(folder, f"{name}.pst"), "rb") as source, open(path, "wb") as f:
            f.write(source.read())
        paths.append(path)
    # Reading 600 messages takes Outlook 2010's MSPST32 over a minute, and longer with seven others running.
    fuzz.run_mspst(emu, paths, 8, 300)
    for path in paths:
        os.remove(path)
        os.replace(path[:-4] + ".mspst.json", path[:-4] + ".json")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--outlook", nargs="+", default=VERSIONS, choices=VERSIONS)
    parser.add_argument("--keep")
    parser.add_argument("--only", nargs="+", help="run only these cases")
    parser.add_argument("--run", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.run:
        return run_version(args.run, args.keep)

    cases = [case for case in CASES if not args.only or case[0] in args.only]
    folder = args.keep or tempfile.mkdtemp()
    os.makedirs(folder, exist_ok=True)
    for name, build, *_ in cases:
        with open(os.path.join(folder, f"{name}.pst"), "wb") as f:
            f.write(build())
    for version in args.outlook:
        subprocess.run([sys.executable, "-I", __file__, "--run", version, "--keep", folder], check=True)

    wrong = 0
    for name, build, detail, expected in cases:
        print(f"{name}: {build.__doc__.strip()}")
        for version in args.outlook:
            with open(os.path.join(folder, f"{name}.{version}.json")) as f:
                line = outcome(json.load(f), detail)
            index = VERSIONS.index(version)
            want = expected[index]
            wrong += line != want
            print(f"  Outlook {version}: {line}" + ("" if line == want else f"  (expected: {want})"))
    print("Every outcome is as expected." if not wrong else f"{wrong} outcomes aren't as expected.")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
