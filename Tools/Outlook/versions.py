"""Checks what OutlookVersions.md says each Outlook version's MSPST32 does with a damaged file.

    ../../../WindowsHarness/.venv/bin/python -I versions.py [--outlook 97|98|2000|2002|2003 ...] [--keep DIR]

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
VERSIONS = ("97", "98", "2000", "2002", "2003")


def load(path):
    with open(os.path.join(RESOURCES, path), "rb") as f:
        return pstlayout.Pst(f.read())


def leaf_entry(pst, kind, key):
    """The page and offset of the entry for `key` (a NID or BID) in a leaf page of the NBT or BBT."""
    for ib, page_kind, level in pst.pages:
        if page_kind == kind and level == 0:
            c_ent, _, cb_ent = pst.data[ib + 496:ib + 499]
            for i in range(c_ent):
                found = struct.unpack_from("<I", pst.data, ib + i * cb_ent)[0]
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


def folder_properties_unreadable():
    """Deleted Items' (NID 0x8042) property context has a BTH header whose bType is 0xB6 instead of 0xB5, so its
    properties can't be read."""
    pst = load("outlook97/outlook97_attachments.pst")
    bid = pst.nodes[0x8042][0]
    bth = heap_item(pst, bid, struct.unpack_from("<I", pst.block(bid), 4)[0])[0]
    assert pst.block(bid)[bth] == 0xB5
    return pst.apply([(f"block{bid:X}", bth, bytes([0xB6]))])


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


def first_message_body(reading):
    props = reading["objects"]["200024"]["props"]
    if "hresult" in props:
        return f"the message's GetProps failed: {props['hresult']}"
    return f"the message's PidTagBody as {', '.join(f'{t} with {v}' for t, v in props.items() if t.startswith('1000'))}"


def deleted_items_id_zero(reading):
    props = reading["objects"]["8042"]["props"]
    if "hresult" in props:
        return f"Deleted Items' GetProps failed: {props['hresult']}"
    return f"Deleted Items' property 0 as {', '.join(f'{t} with {v}' for t, v in props.items() if t.startswith('0000'))}"


REFUSED_EXTENDED = "refused by ConfigureMsgService: 80040119"
REFUSED_CORRUPT = "refused by ConfigureMsgService: 80040600"
REFUSED_LOGON = "refused by ConfigureMsgService: 80040111"
RETURNED_UNREADABLE = "MSPST32 returned a pointer that can't be read"
# Outlook 2003's DLLs are built with stack buffer checks (/GS): one that finds its stack buffer overrun ends the process
# with TerminateProcess(GetCurrentProcess(), ERROR_STACK_BUFFER_OVERRUN).
STACK_OVERRUN = "ended the process: a stack buffer overrun (0x502)"

# (name, how the file is made, what else an opened file's outcome says, the outcome in 97, 98, 2000, 2002 and 2003).
# Outlook 2003 adds a search folder, Content.Filter, to a file it opens, so it reads one folder more.
CASES = [
    ("search_activity_list_missing", search_activity_list_missing, None,
     (REFUSED_EXTENDED, REFUSED_EXTENDED, "opens, 9 folders", "opens, 9 folders")
     + ("opens, 10 folders",)),
    ("search_activity_list_unreadable", search_activity_list_unreadable, None,
     (REFUSED_CORRUPT, REFUSED_CORRUPT, "opens, 12 folders", "opens, 12 folders")
     + ("opens, 12 folders",)),
    ("search_folder_tables", search_folder_tables, store_state,
     ("opens, 12 folders, store state 0x0", "opens, 12 folders, store state 0x0",
      "opens, 12 folders, store state 0x1000000", "opens, 12 folders, store state 0x1000000")
     + ("opens, 12 folders, store state 0x1000000",)),
    ("cell_existence_block_42", cell_existence_block(42), None,
     ("opens, 9 folders", "opens, 9 folders", "opens, 5 folders", "opens, 5 folders")
     + ("opens, 6 folders",)),
    ("cell_existence_block_52", cell_existence_block(52), None,
     ("opens, 5 folders", "opens, 5 folders", "opens, 5 folders", "opens, 5 folders")
     + ("opens, 6 folders",)),
    ("cell_existence_block_256", cell_existence_block(256), None,
     ("opens, 9 folders", "opens, 9 folders", "opens, 5 folders", "opens, 5 folders")
     + ("opens, 6 folders",)),
    ("undefined_type", undefined_type, deleted_items_comment,
     ("opens, 9 folders, Deleted Items' comment as 3004CFFF", "opens, 9 folders, Deleted Items' comment as 3004FFFF",
      "crashed at MSPST32.DLL+0x1F245", "opens, 9 folders, Deleted Items' GetProps failed: 80070057")
     + ("opens, 10 folders, Deleted Items' GetProps failed: 80070057",)),
    ("unicode_in_ansi", unicode_in_ansi, deleted_items_comment,
     ("opens, 9 folders, Deleted Items' comment as 3004001F",) * 3
     + ("opens, 9 folders, Deleted Items' comment as 3004000A",)
     + ("opens, 10 folders, Deleted Items' comment as 3004000A",)),
    ("html_unreadable", html_unreadable, first_message_html,
     ("opens, 9 folders, the message's GetProps failed: 80040119",) * 3
     + ("opens, 9 folders, the message's PidTagHtml as 1013000A with {'error': '80040119'}",)
     + ("opens, 10 folders, the message's PidTagHtml as 1013000A with {'error': '80040119'}",)),
    ("body_unreadable", body_unreadable, first_message_body,
     ("opens, 9 folders, the message's GetProps failed: 80040119",) * 4
     + ("opens, 10 folders, the message's PidTagBody as 1000000A with {'error': '80040119'}",)),
    ("property_id_zero", property_id_zero, deleted_items_id_zero,
     ("opens, 9 folders, Deleted Items' property 0 as 0000000A with {'error': '8004010F'}",) * 3
     + ("opens, 9 folders, Deleted Items' GetProps failed: 80070057",)
     + ("opens, 10 folders, Deleted Items' GetProps failed: 80070057",)),
    ("guid_wrong_size", guid_wrong_size, None,
     (RETURNED_UNREADABLE, RETURNED_UNREADABLE, RETURNED_UNREADABLE, "crashed at MSVCRT.DLL+0x16AB")
     + ("crashed at MSMAPI32.DLL+0x11A18",)),
    ("lcb_total", lcb_total, data_tree_body,
     ("opens, 9 folders, a body of 100,100 characters, the file's first",) * 4
     + ("opens, 10 folders, a body of 100,100 characters, the file's first",)),
    ("error_code", error_code, error_code_value,
     ("opens, 9 folders, the message's 0x7C01 as 7C01000A with 00000000",) * 3
     + ("opens, 9 folders, the message's GetProps failed: 80070057",)
     + ("opens, 10 folders, the message's GetProps failed: 80070057",)),
    ("folder_properties_unreadable", folder_properties_unreadable, deleted_items_properties,
     ("opens, 9 folders, Deleted Items' GetProps failed: 80040600",) * 3 + ("crashed at MSMAPI32.DLL+0x11FE2",)
     + ("crashed at MSMAPI32.DLL+0x2B2EB",)),
    ("zero_row_size", zero_row_size, None,
     ("crashed at MSPST32.DLL+0x40980", "crashed at MSPST32.DLL+0x3FB1F", "crashed at MSPST32.DLL+0x1FBCF",
      "crashed at MSPST32.DLL+0x1D9F8")
     + ("crashed at MSPST32.DLL+0xFE5E",)),
    ("string_column_cb_data", string_column_cb_data, None,
     ("crashed at MSPST32.DLL+0x19824", "crashed at MSPST32.DLL+0x19961", "crashed at MSPST32.DLL+0xE321",
      "crashed at MSPST32.DLL+0x9536")
     + (STACK_OVERRUN,)),
    ("no_password", no_password, None, (REFUSED_LOGON,) * 5),
    ("receive_folder_column", receive_folder_column, None, ("refused by OpenMsgStore: 80040119",) * 5),
    ("nameid_no_bucket_count", name_to_id_map(0x0001, new_id=0x0005), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 8004010F",)),
    ("nameid_bucket_count_type", name_to_id_map(0x0001, new_type=0x0002), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 8004010F",)),
    ("nameid_bucket_count_0", name_to_id_map(0x0001, new_value=0), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 80040600",)),
    ("nameid_bucket_count_1000", name_to_id_map(0x0001, new_value=0x1000), None,
     ("opens, 9 folders",) * 4 + ("opens, 10 folders",)),
    ("nameid_bucket_count_1001", name_to_id_map(0x0001, new_value=0x1001), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 80040600",)),
    ("nameid_no_string_stream", name_to_id_map(0x0004, new_id=0x0005), None,
     ("opens, 9 folders",) * 4 + ("refused by OpenMsgStore: 8004011C",)),
    ("nameid_entry_stream_type", name_to_id_map(0x0003, new_type=0x0003), None,
     ("opens, 9 folders",) * 4 + ("refused by OpenMsgStore: 8004011C",)),
    ("nameid_guid_stream_unreadable", name_to_id_map(0x0002, new_value=0x7FE0), None,
     ("opens, 9 folders",) * 4 + ("refused by ConfigureMsgService: 80040119",)),
    ("nameid_bucket_unreadable", name_to_id_map(0x1076, new_value=0x7FE0), None,
     ("opens, 9 folders",) * 4 + ("opens, 10 folders",)),
    ("required_of_another_type", retyped(0x300B, 0x001E), message_properties(0x300B),
     ("opens, 9 folders, the message's 300B000A with 8004010F",) * 4
     + ("opens, 10 folders, the message's 300B000A with 8004010F",)),
    ("message_flags_of_another_type", retyped(0x0E07, 0x000B), message_properties(0x0E07),
     ("opens, 9 folders, the message's GetProps failed: 80040600",) * 4
     + ("opens, 10 folders, the message's GetProps failed: 80040600",)),
    ("body_of_another_type", retyped(0x1000, 0x0102), message_properties(0x1000, 0x1009, 0x1013),
     ("opens, 9 folders, the message's 10000102",) * 4
     + ("opens, 10 folders, the message's 1000000A with 8004010F",)),
    ("html_as_string", retyped(0x1000, 0x001E, 0x1013), message_properties(0x1000, 0x1009, 0x1013),
     ("opens, 9 folders, the message's 1013001E",) * 4
     + ("opens, 10 folders, the message's 1000001E, 10090102, 10130102",)),
    ("html_as_binary", retyped(0x1000, 0x0102, 0x1013), message_properties(0x1000, 0x1009, 0x1013),
     ("opens, 9 folders, the message's 10130102",) * 3 + ("opens, 9 folders, the message's 1013001E",)
     + ("opens, 10 folders, the message's 1000001E, 10090102, 10130102",)),
    ("root_folder_properties", root_folder_properties, None,
     ("crashed at MAPI32.DLL+0x3A095", "crashed at MAPI32.DLL+0x38AF4", "crashed at MSMAPI32.DLL+0x49D4F",
      "crashed at MSMAPI32.DLL+0x4C276")
     + ("crashed at MSMAPI32.DLL+0x85E09",)),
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
    fuzz.run_mspst(emu, paths, 8, 120)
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
            want = expected[VERSIONS.index(version)]
            wrong += line != want
            print(f"  Outlook {version}: {line}" + ("" if line == want else f"  (expected: {want})"))
    print("Every outcome is as expected." if not wrong else f"{wrong} outcomes aren't as expected.")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
