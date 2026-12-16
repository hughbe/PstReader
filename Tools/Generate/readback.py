"""Checks a file the writer made: `pstinspect check` finds no problems in it, and `pstinspect dump` reads back each
folder, message, recipient, attachment and embedded message with exactly the values the writer stored."""
import datetime
import json
import math
import os
import struct
import subprocess
import uuid

import pstwriter as w

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
PSTINSPECT = os.environ.get("PSTINSPECT", os.path.join(ROOT, ".build", "release", "pstinspect"))


def pstinspect(*arguments):
    """Runs pstinspect with --json, and returns its exit status and its report, or its error as a string."""
    result = subprocess.run([PSTINSPECT, *arguments, "--json"], capture_output=True, text=True, timeout=600)
    if result.returncode in (0, 1):
        return result.returncode, json.loads(result.stdout)
    return result.returncode, result.stderr.strip()


def check(path):
    """The problems FileCheck finds, as strings."""
    status, report = pstinspect("check", path)
    if isinstance(report, str):
        return [f"pstinspect check failed ({status}): {report}"]
    return [f"{p['location']}, property {p['property']}, row {p['row']}: {p['problem']}" for p in report["problems"]]


def dump(path):
    status, report = pstinspect("dump", path)
    if isinstance(report, str):
        raise AssertionError(f"pstinspect dump failed ({status}): {report}")
    return report


# -- Values as pstinspect writes them

FILETIME_EPOCH = datetime.datetime(1601, 1, 1)
OLE_EPOCH = datetime.datetime(1899, 12, 30)


def _seconds(text):
    """Seconds since 1601 of a time pstinspect wrote, which it gives to the second."""
    when = datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ")
    return (when - FILETIME_EPOCH).total_seconds()


def same(ptype, expected, actual):
    """Whether pstinspect's JSON value `actual` is the value `expected` of type `ptype`."""
    if ptype & w.MV:
        if not isinstance(actual, list) or len(actual) != len(expected):
            return False
        return all(same(ptype & ~w.MV, e, a) for e, a in zip(expected, actual))
    if ptype in (w.PT_SHORT, w.PT_LONG, w.PT_LONGLONG, w.PT_ERROR):
        return actual == expected
    if ptype == w.PT_BOOLEAN:
        return actual is bool(expected)
    if ptype in (w.PT_FLOAT, w.PT_DOUBLE):
        if ptype == w.PT_FLOAT:
            expected = struct.unpack("<f", struct.pack("<f", expected))[0]
        if not math.isfinite(expected):
            return actual is None
        return actual == expected
    if ptype == w.PT_CURRENCY:
        return isinstance(actual, (int, float)) and abs(actual - expected / 10000) <= 1e-9 * max(1, abs(expected / 10000))
    if ptype == w.PT_SYSTIME:
        return isinstance(actual, str) and abs(_seconds(actual) - expected / 1e7) <= 1
    if ptype == w.PT_APPTIME:
        when = (OLE_EPOCH + datetime.timedelta(days=expected) - FILETIME_EPOCH).total_seconds()
        return isinstance(actual, str) and abs(_seconds(actual) - when) <= 1
    if ptype == w.PT_CLSID:
        return actual == str(uuid.UUID(bytes_le=bytes(expected))).upper()
    if ptype == w.PT_BINARY:
        return actual == bytes(expected).hex().upper()
    if ptype == w.PT_STRING8:
        return actual == bytes(expected).decode("cp1252")
    if ptype == w.PT_UNICODE:
        return actual == expected
    raise ValueError(f"type {ptype:#x}")


def describe(ptype, value):
    text = repr(value)
    return f"{ptype:#06x} {text[:200]}{'…' if len(text) > 200 else ''}"


# -- Comparing objects

def compare_properties(where, expected, actual, differences):
    """Compares a description's properties, {id: (type, value)}, with pstinspect's list of them. A value PstReader
    calculates ([MS-PST] 2.5) is compared only if it's the subject and has no prefix marker."""
    listed = {int(p["id"], 16): p for p in actual}
    for pid, (ptype, value) in sorted(expected.items()):
        if ptype == w.PT_OBJECT:
            continue
        got = listed.get(pid)
        if got is None:
            differences.append(f"{where}: property {pid:#06x} is missing ({describe(ptype, value)})")
            continue
        if "error" in got:
            differences.append(f"{where}: property {pid:#06x} can't be read: {got['error']}")
            continue
        if got.get("calculated"):
            subject = pid == 0x0037 and not (value or "")[:1] in ("\x01", b"\x01")
            if not subject:
                continue
        if not same(ptype, value, got.get("value")):
            differences.append(f"{where}: property {pid:#06x} is {json.dumps(got.get('value'))[:200]}, not {describe(ptype, value)}")
    for pid, got in sorted(listed.items()):
        if pid not in expected and not got.get("calculated"):
            differences.append(f"{where}: property {pid:#06x} isn't in the description: {json.dumps(got)[:200]}")


def compare_message(where, expected, actual, differences):
    if "error" in actual:
        differences.append(f"{where}: can't be read: {actual['error']}")
        return
    for key in ("propertiesError", "recipientsError", "attachmentsError"):
        if key in actual:
            differences.append(f"{where}: {key} {actual[key]}")
    compare_properties(where, expected.props, actual["properties"], differences)
    if expected.status is not None and actual.get("status") != expected.status:
        differences.append(f"{where}: PidTagMessageStatus is {actual.get('status')}, not {expected.status}")

    # A recipient's PidTagRowid (0x3000) is its row's ID, which the writer gives as its position.
    recipients = {}
    for recipient in actual["recipients"]:
        row = {int(p["id"], 16): p.get("value") for p in recipient["properties"]}.get(0x3000)
        recipients[row] = recipient
    if len(recipients) != len(actual["recipients"]) or set(recipients) != set(range(len(expected.recipients))):
        rows = sorted(recipients, key=lambda row: (not isinstance(row, int), row if isinstance(row, int) else 0))
        differences.append(f"{where}: {len(actual['recipients'])} recipients with row IDs {rows}, not {len(expected.recipients)}")
    for index, recipient in enumerate(expected.recipients):
        if index in recipients:
            compare_properties(f"{where}, recipient {index}", recipient.props, recipients[index]["properties"], differences)

    attachments = {int(a["nid"], 16): a for a in actual["attachments"]}
    wanted = {a.nid: a for a in expected.attachments}
    if sorted(attachments) != sorted(wanted):
        differences.append(f"{where}: attachments {[hex(n) for n in sorted(attachments)]}, not {[hex(n) for n in sorted(wanted)]}")
    for nid_, attachment in sorted(wanted.items()):
        got = attachments.get(nid_)
        if got is None:
            continue
        place = f"{where}, attachment {nid_:#x}"
        if "error" in got:
            differences.append(f"{place}: can't be read: {got['error']}")
            continue
        compare_properties(place, attachment.props, got["properties"], differences)
        if attachment.embedded:
            if "embedded" not in got:
                differences.append(f"{place}: has no embedded message")
            else:
                compare_message(f"{place}, embedded message", attachment.embedded, got["embedded"], differences)
        elif "embedded" in got:
            differences.append(f"{place}: has an embedded message it shouldn't")


def compare_folder(where, expected, actual, differences):
    where = f"{where}/{expected.name}" if expected.nid != w.NID_ROOT_FOLDER else "root"
    if int(actual["nid"], 16) != expected.nid:
        differences.append(f"{where}: NID {actual['nid']}, not {expected.nid:#x}")
    for key in ("propertiesError", "subfoldersError", "messagesError", "associatedError"):
        if key in actual:
            differences.append(f"{where}: {key} {actual[key]}")
    compare_properties(where, expected.props, actual["properties"], differences)
    for key, messages in (("messages", expected.messages), ("associated", expected.associated)):
        got = {int(m["nid"], 16): m for m in actual.get(key, [])}
        wanted = {m.nid: m for m in messages}
        if sorted(got) != sorted(wanted):
            missing = sorted(set(wanted) - set(got))
            extra = sorted(set(got) - set(wanted))
            differences.append(f"{where}: {key} missing {[hex(n) for n in missing][:10]}, extra {[hex(n) for n in extra][:10]}")
        for nid_, message in sorted(wanted.items()):
            if nid_ in got:
                compare_message(f"{where}, message {nid_:#x}", message, got[nid_], differences)
    got = {int(f["nid"], 16): f for f in actual.get("subfolders", [])}
    wanted = {f.nid: f for f in expected.subfolders}
    if sorted(got) != sorted(wanted):
        differences.append(f"{where}: subfolders {[hex(n) for n in sorted(got)]}, not {[hex(n) for n in sorted(wanted)]}")
    for nid_, folder in sorted(wanted.items()):
        if nid_ in got:
            compare_folder(where, folder, got[nid_], differences)


def compare(writer, report):
    """The differences between what the writer wrote and what pstinspect dump read."""
    differences = []
    if "store" not in report:
        differences.append("the message store can't be read")
    else:
        compare_properties("message store", writer.store_props, report["store"], differences)
    if "rootError" in report:
        differences.append(f"the root folder can't be read: {report['rootError']}")
    else:
        compare_folder("", writer.expected_root, report["root"], differences)
    return differences


def verify(store, layout, path):
    """Writes `store` to `path` with `layout`, and returns FileCheck's problems and the differences in what
    PstReader reads back."""
    data, writer = w.written(store, layout)
    with open(path, "wb") as f:
        f.write(data)
    problems = check(path)
    differences = compare(writer, dump(path))
    return problems, differences
