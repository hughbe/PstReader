"""Hypothesis strategies for what a PST holds and how it's laid out.

Values come in every type, multi-valued and empty ones included, and at the sizes where storage changes: either
side of the heap's 3,580-byte limit, and of a data block's 8,180 bytes (8,176 in Unicode files). A long value is
drawn as its length and a pattern, so that Hypothesis can draw and shrink it without drawing every byte.
"""
import struct

from hypothesis import strategies as st

import pstwriter as w

INT16, INT32, INT64 = (-2**15, 2**15 - 1), (-2**31, 2**31 - 1), (-2**63, 2**63 - 1)
# FILETIMEs from 1601 to the end of 9999, and OLE dates from 1899 to the end of 9999.
FILETIME_MAX = 2650467743990000000
APPTIME_MAX = 2958465.99

# Sizes either side of where a value moves: from a PC record or table cell to the heap, from the heap to a
# subnode, and from one data block to a data tree.
BOUNDARIES = [0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 3578, 3579, 3580, 3581, 3582, 8175, 8176, 8177, 8179, 8180, 8181,
              16352, 16360, 16361]

CP1252 = st.characters(codec="cp1252", exclude_characters="\0\x81\x8d\x8f\x90\x9d")
TEXT = st.characters(codec="utf-8", exclude_characters="\0")


@st.composite
def sized(draw, length, unit=1):
    """A length, mostly small, sometimes at one of the boundaries, as a number of `unit`-byte items."""
    if draw(st.integers(0, 3)) == 0:
        return max(0, draw(st.sampled_from(BOUNDARIES)) // unit + draw(st.integers(-1, 1)))
    return draw(st.integers(0, length))


@st.composite
def blob(draw, length=40):
    size = draw(sized(length))
    if size <= 64:
        return draw(st.binary(min_size=size, max_size=size))
    start, step = draw(st.integers(0, 255)), draw(st.integers(1, 255))
    return bytes((start + step * i) & 0xFF for i in range(size))


@st.composite
def text(draw, alphabet, unit, length=20):
    size = draw(sized(length, unit))
    piece = draw(st.text(alphabet, min_size=1, max_size=max(1, min(size, 32))))
    out = (piece * (size // len(piece) + 1))[:size]
    # In a Unicode string the size in bytes, not characters, is what moves a value.
    while unit == 2 and len(out.encode("utf-16-le")) > 2 * size and out:
        out = out[:-1]
    return out


def values(ptype):
    """Values of type `ptype`, as the writer takes them."""
    if ptype & w.MV:
        base = ptype & ~w.MV
        count = st.integers(0, 5)
        return count.flatmap(lambda n: st.lists(values(base), min_size=n, max_size=n))
    return {
        w.PT_SHORT: st.integers(*INT16),
        w.PT_LONG: st.integers(*INT32),
        w.PT_FLOAT: st.floats(width=32),
        w.PT_DOUBLE: st.floats(),
        w.PT_CURRENCY: st.integers(*INT64),
        w.PT_APPTIME: st.floats(0, APPTIME_MAX),
        w.PT_ERROR: st.integers(0, 2**32 - 1),
        w.PT_BOOLEAN: st.booleans(),
        w.PT_LONGLONG: st.integers(*INT64),
        w.PT_SYSTIME: st.integers(0, FILETIME_MAX),
        w.PT_CLSID: st.binary(min_size=16, max_size=16),
        w.PT_BINARY: blob(),
        w.PT_STRING8: text(CP1252, 1).map(lambda s: s.encode("cp1252")),
        w.PT_UNICODE: text(TEXT, 2),
    }[ptype]


def types(unicode):
    """Property types a file holds. Outlook writes PtypString8 only in ANSI files and PtypString only in Unicode
    ones, but MS-PST allows either in both."""
    return st.sampled_from(w.ALL_TYPES)


# Property IDs with no meaning PstReader or MSPST32 gives them, so that each is stored and read as it is.
FREE_IDS = st.one_of(st.integers(0x4000, 0x5FFF), st.integers(0x6800, 0x7FFF).filter(lambda i: i not in range(0x7000, 0x7008)))


@st.composite
def properties(draw, unicode, named, extra=(), max_size=6):
    """Properties, {id: (type, value)}: some with free IDs, some named, and some from `extra`, (id, type) pairs
    with a meaning, such as those a contents table has columns for."""
    props = {}
    ids = draw(st.lists(FREE_IDS, max_size=max_size, unique=True))
    if named:
        ids += draw(st.lists(st.integers(0x8000, 0x8000 + named - 1), max_size=3, unique=True))
    for pid in ids:
        ptype = draw(types(unicode))
        props[pid] = (ptype, draw(values(ptype)))
    for pid, ptype in draw(st.lists(st.sampled_from(list(extra)), max_size=len(extra), unique_by=lambda e: e[0])) if extra else []:
        ptype = ptype or (w.PT_UNICODE if unicode else w.PT_STRING8)
        props[pid] = (ptype, draw(values(ptype)))
    return props


def message_extra(unicode):
    """Properties with a meaning: the subject and body, and those the contents table has columns for."""
    return [(0x0037, None), (0x1000, None), (0x0017, w.PT_LONG), (0x0036, w.PT_LONG), (0x0042, None),
            (0x0057, w.PT_BOOLEAN), (0x0058, w.PT_BOOLEAN), (0x0E06, w.PT_SYSTIME), (0x0E07, w.PT_LONG)]


RECIPIENT_EXTRA = [(0x0C15, w.PT_LONG), (0x0E0F, w.PT_BOOLEAN), (0x0FFE, w.PT_LONG), (0x3001, None), (0x3002, None),
                   (0x3003, None), (0x300B, w.PT_BINARY), (0x3900, w.PT_LONG), (0x39FF, None), (0x3A40, w.PT_BOOLEAN)]


@st.composite
def recipients(draw, unicode, named, max_size=3):
    """A message's recipients. Every row of a table has the same column types, so each property ID has one type
    across a message's recipients."""
    schema = draw(properties(unicode, named, RECIPIENT_EXTRA, max_size=3))
    out = []
    for _ in range(draw(st.integers(0, max_size))):
        keep = draw(st.lists(st.sampled_from(sorted(schema)), unique=True)) if schema else []
        out.append(w.Recipient({pid: (schema[pid][0], draw(values(schema[pid][0]))) for pid in keep}))
    return out


@st.composite
def messages(draw, unicode, named, depth=2, associated=False):
    props = draw(properties(unicode, named, [] if associated else message_extra(unicode)))
    message = w.Message(props, status=draw(st.none() | st.integers(*INT32)))
    message.recipients = draw(recipients(unicode, named))
    for _ in range(draw(st.integers(0, 2))):
        aprops = draw(properties(unicode, named, [(0x3704, None), (0x0E20, w.PT_LONG), (0x370B, w.PT_LONG)], max_size=3))
        if depth > 0 and draw(st.integers(0, 3)) == 0:
            message.attachments.append(w.Attachment(aprops, draw(messages(unicode, named, depth - 1))))
        else:
            aprops[0x3701] = (w.PT_BINARY, draw(blob()))
            message.attachments.append(w.Attachment(aprops))
    return message


@st.composite
def folders(draw, unicode, named, depth=2):
    name = draw(text(CP1252, 1, 12))
    folder = w.Folder(name, draw(properties(unicode, named, max_size=2)))
    folder.messages = draw(st.lists(messages(unicode, named), max_size=3))
    folder.associated = draw(st.lists(messages(unicode, named, associated=True), max_size=2))
    if depth > 0:
        folder.subfolders = draw(st.lists(folders(unicode, named, depth - 1), max_size=2))
    return folder


@st.composite
def named_properties(draw, buckets):
    """Names for the Name-to-ID-Map: numbers and strings in PS_MAPI, PS_PUBLIC_STRINGS and other sets, some of
    them numbers chosen to land in the same hash bucket."""
    guids = [w.PS_MAPI, w.PS_PUBLIC_STRINGS] + draw(st.lists(st.binary(min_size=16, max_size=16), max_size=3))
    names = []
    for _ in range(draw(st.integers(0, 12))):
        guid = draw(st.sampled_from(guids))
        if draw(st.booleans()):
            names.append(w.NamedProperty(guid, name=draw(st.text(TEXT, max_size=12))))
        elif draw(st.booleans()):
            wguid = 1 if guid == w.PS_MAPI else 2 if guid == w.PS_PUBLIC_STRINGS else 3 + guids[2:].index(guid)
            bucket, k = draw(st.integers(0, buckets - 1)), draw(st.integers(0, 2**32 // buckets - 1))
            names.append(w.NamedProperty(guid, lid=(bucket + k * buckets) ^ (wguid << 1) & 0xFFFFFFFF))
        else:
            names.append(w.NamedProperty(guid, lid=draw(st.integers(0, 2**32 - 1))))
    unique, seen = [], set()
    for name in names:
        key = (name.guid, name.lid, name.name)
        if key not in seen:
            seen.add(key)
            unique.append(name)
    return unique


def optional(strategy):
    return st.none() | strategy


@st.composite
def layouts(draw, unicode=None, mspst32=False):
    """A layout. With `mspst32`, only one Outlook 97's MSPST32 reads: data tree and heap blocks, and the XBLOCKs of
    an XXBLOCK, full but the last, and BTHs with at most two levels."""
    unicode = draw(st.booleans()) if unicode is None else unicode
    max_block = 8176 if unicode else 8180
    layout = w.Layout(
        unicode=unicode,
        crypt=draw(st.sampled_from([0, 1, 2])),
        nbt_leaf=draw(optional(st.integers(1, 31))),
        bbt_leaf=draw(optional(st.integers(1, 41))),
        branch=draw(optional(st.integers(2, 41))),
        page_bid_step=draw(st.sampled_from([1, 4])),
        block_size=draw(optional(st.integers(1, max_block))),
        xblock_entries=draw(optional(st.integers(1, 64))),
        slblock_entries=draw(optional(st.integers(1, 64))),
        heap_block_size=draw(optional(st.integers(3660, max_block))),
        heap_allocations=draw(optional(st.integers(1, 16))),
        bth_leaf=draw(optional(st.integers(1, 32))),
        bth_index=draw(optional(st.integers(2, 16))),
        rows_in_subnode=draw(st.booleans()),
        pad_heap_blocks=draw(st.booleans()),
        empty_mv_counted=draw(st.booleans()),
        buckets=draw(st.sampled_from([251, 1, 2, 13, 4096])),
        share_blocks=draw(st.booleans()),
        nid_step=draw(st.sampled_from([1, 1, 2, 31])),
        seed=draw(st.integers(0, 2**32 - 1)),
        gaps=draw(st.integers(0, 8)),
    )
    if mspst32:
        layout.block_size = None
        layout.xblock_entries = None
        layout.pad_heap_blocks = True
        layout.bth_index = None
    return layout


@st.composite
def files(draw, unicode=None, mspst32=False):
    """A layout and a store to write with it."""
    layout = draw(layouts(unicode, mspst32))
    named = draw(named_properties(layout.buckets))
    store = w.Store(folders=draw(st.lists(folders(layout.unicode, len(named)), max_size=3)), named=named,
                    props=draw(properties(layout.unicode, len(named), max_size=3)))
    return store, layout
