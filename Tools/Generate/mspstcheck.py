"""A second opinion on an ANSI file the writer made: Outlook's own Personal Folders provider, MSPST32, opens it under
WindowsHarness (Tools/Outlook/mspst.py) and reads every folder, message, recipient and attachment, and its reading
is compared with the description.

A file PstReader reads and MSPST32 refuses is a PstReader bug, or a difference between Outlook and MS-PST to list in
SpecDifferences.md. MSPST32 hides properties 0x6600 to 0x67FF, and doesn't open embedded messages here, so neither
is compared.
"""
import hashlib
import math
import os
import struct
import sys

import pstwriter as w

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "Outlook"))


def _mspst(version):
    import mspst
    mspst.VERSION = version
    return mspst


def _same(ptype, expected, actual):
    """Whether mspst.py's reading of a value, `actual`, is `expected` of type `ptype`."""
    if ptype & w.MV:
        return isinstance(actual, list) and len(actual) == len(expected) and \
            all(_same(ptype & ~w.MV, e, a) for e, a in zip(expected, actual))
    if ptype in (w.PT_SHORT, w.PT_LONG, w.PT_LONGLONG, w.PT_CURRENCY, w.PT_SYSTIME):
        return actual == expected
    if ptype == w.PT_ERROR:
        # MSPST32 gives a stored PtypErrorCode value as 0, whatever its value (SpecDifferences.md).
        return actual == {"error": "00000000"}
    if ptype == w.PT_BOOLEAN:
        return actual == bool(expected)
    if ptype in (w.PT_FLOAT, w.PT_DOUBLE, w.PT_APPTIME):
        if ptype == w.PT_FLOAT:
            expected = struct.unpack("<f", struct.pack("<f", expected))[0]
        if isinstance(actual, float) and math.isnan(actual):
            return math.isnan(expected)
        return actual == expected
    # mspst.py gives a single value over 4,096 bytes as its size and hash, and a value in a list whole.
    if isinstance(actual, dict) and "sha256" in actual:
        return actual == {"bytes": len(expected), "sha256": hashlib.sha256(bytes(expected)).hexdigest()}
    if ptype in (w.PT_BINARY, w.PT_CLSID):
        return actual == bytes(expected).hex()
    if ptype == w.PT_STRING8:
        data = bytes(expected)
        # MAPI gives a string up to its first NUL.
        return actual == data.split(b"\0")[0].decode("cp1252")
    if ptype == w.PT_UNICODE:
        return actual == expected.split("\0")[0]
    return False


def _compare_props(where, expected, actual, differences):
    if "hresult" in actual:
        differences.append(f"{where}: MSPST32 can't read its properties: {actual['hresult']}")
        return
    for pid, (ptype, value) in sorted(expected.items()):
        if ptype == w.PT_OBJECT or 0x6600 <= pid <= 0x67FF:
            continue
        tag = f"{pid << 16 | ptype:08X}"
        if actual.get(f"{pid:04X}000A") == {"error": "8007000E"}:
            # MAPI_E_NOT_ENOUGH_MEMORY: too large for GetProps, and mspst.py reads only PT_STRING8 and PT_BINARY
            # values through a stream instead.
            continue
        if tag not in actual:
            others = [t for t in actual if t.startswith(f"{pid:04X}")]
            differences.append(f"{where}: MSPST32 has no {tag}" + (f" (it has {others[0]}: {str(actual[others[0]])[:80]})" if others else ""))
        elif isinstance(actual[tag], dict) and "raw" in actual[tag]:
            continue  # mspst.py doesn't decode this type, so there's nothing to compare.
        elif not _same(ptype, value, actual[tag]):
            differences.append(f"{where}: MSPST32 reads {tag} as {str(actual[tag])[:120]}, not {str(value)[:120]}")


def _by(rows, tag):
    """Rows by the integer value of `tag`; a row without one is keyed by its position, as a string."""
    keyed = {}
    for index, row in enumerate(rows):
        key = row.get(tag) if isinstance(row.get(tag), int) else f"row {index}"
        keyed[key] = row
    return keyed


def second_opinion(data, writer, version="97"):
    """The differences between the description and what MSPST32 reads from the file `data` the writer made."""
    mspst = _mspst(version)
    from windowsharness import realmapi as rm
    differences = []
    try:
        store = mspst.Store(data=data)
        report = store.dump_all()
    except rm.MapiError as error:
        return [f"MSPST32 refuses the file: {error}"]
    differences += [f"MSPST32: {e}" for e in report["errors"]]
    objects = report["objects"]
    _compare_props("message store", {pid: v for pid, v in writer.store_props.items() if pid != 0x0FF9}, report["store"], differences)

    def folder(path, f):
        where = path + "/" + f.name
        got = objects.get(f"{f.nid:X}")
        if got is None:
            differences.append(f"{where}: MSPST32 doesn't list folder {f.nid:#x}")
        else:
            _compare_props(where, f.props, got["props"], differences)
        for m in f.messages + f.associated:
            got = objects.get(f"{m.nid:X}")
            place = f"{where}, message {m.nid:#x}"
            if got is None:
                differences.append(f"{place}: MSPST32 doesn't list it")
                continue
            _compare_props(place, m.props, got["props"], differences)
            # The writer gives each recipient its position as its row ID, PidTagRowid, and MSPST32 gives each
            # attachment its NID as PidTagAttachNumber.
            recipients = _by(got.get("recipients", []), "30000003")
            if set(recipients) != set(range(len(m.recipients))):
                differences.append(f"{place}: MSPST32 lists recipients {sorted(map(str, recipients))}, not {len(m.recipients)}")
            for index, r in enumerate(m.recipients):
                if index in recipients:
                    _compare_props(f"{place}, recipient {index}", r.props, recipients[index], differences)
            attachments = _by([a.get("props", a) for a in got.get("attachments", [])], "0E210003")
            if set(attachments) != {a.nid for a in m.attachments}:
                differences.append(f"{place}: MSPST32 lists attachments {sorted(map(str, attachments))}, "
                                   f"not {[a.nid for a in m.attachments]}")
            for a in m.attachments:
                if a.nid in attachments:
                    _compare_props(f"{place}, attachment {a.nid:#x}", a.props, attachments[a.nid], differences)
        for sub in f.subfolders:
            folder(where, sub)

    folder("", writer.expected_root)
    return differences
