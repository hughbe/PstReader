"""Differences between what MSPST32 and PstReader read from a file.

`diffs(ref, ours)` gives a set of fine-grained differences between MSPST32's reading and PstReader's: (what, where,
detail). `signature` coarsens one, to group the copies that differ in the same way. `mspst_change(before, after)` says
how MSPST32's reading of a damaged copy differs from its reading of the undamaged file.
"""
import json
import re


def ft_from_apptime(d):
    return round(((d - 25569) * 86400 + 11644473600) * 10_000_000)


def same(kind, ref, ours):
    """Whether PstReader's value is MSPST32's, given the value's MAPI type, allowing for how each is encoded."""
    if kind == "000D":
        return True
    if kind == "0040":
        return isinstance(ours, dict) and "date" in ours and abs(ours["date"] - ref) <= 100
    if kind == "1040":
        return isinstance(ours, list) and len(ours) == len(ref) and all(isinstance(o, dict) and abs(o.get("date", 0) - r) <= 100 for o, r in zip(ours, ref))
    if kind == "0007":
        return isinstance(ours, dict) and "date" in ours and abs(ours["date"] - ft_from_apptime(ref)) <= 10_000
    if kind == "0006":
        return isinstance(ours, (int, float)) and abs(ours - ref / 10000) < 1e-6
    if kind in ("0004", "0005"):
        return isinstance(ours, (int, float)) and not isinstance(ours, bool) and abs(ours - ref) <= 1e-6 * max(1, abs(ref))
    if kind == "000B":
        return ours is ref
    if kind in ("0102", "001E") and isinstance(ours, str) and isinstance(ref, str):
        return ours == ref
    return ours == ref


def is_error(v):
    return isinstance(v, dict) and ("error" in v or "hresult" in v)


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def outcome(ref, ours):
    """(MSPST32's outcome, PstReader's): ok, rejected, crashed, hung or harness."""
    r = "crashed" if ref is None else ref.get("outcome", "ok")
    if ours is None:
        o = "crashed"
    elif "outcome" in ours:
        o = ours["outcome"]
    elif "openError" in ours:
        o = "rejected"
    else:
        o = "ok"
    return r, o


def props_diffs(where, kind, ref_props, our_props):
    out = set()
    ref = {t[:4]: (t[4:], v) for t, v in ref_props.items() if not is_error(v)}
    ours = {t: v for t, v in our_props.items() if not is_error(v)}
    for pid, (ptype, v) in ref.items():
        if pid not in ours:
            out.add(("value only in MSPST32", where, f"{kind}:{pid}{ptype}"))
        elif not same(ptype, v, ours[pid]):
            out.add(("value differs", where, f"{kind}:{pid}{ptype}"))
    for pid in ours:
        if pid not in ref:
            out.add(("value only in PstReader", where, f"{kind}:{pid}"))
    return out


def diffs(ref, ours):
    r, o = outcome(ref, ours)
    if r != "ok" or o != "ok":
        detail = ""
        if r != "ok" and ref is not None:
            detail = ref.get("detail", "")
        if o == "rejected":
            detail += " | " + ours.get("openError", "")
        return {("outcome", f"MSPST32 {r}, PstReader {o}", detail[:200])}
    out = set()
    out |= props_diffs("store", "store", ref.get("store", {}), ours.get("store", {}))
    ro, oo = ref.get("objects", {}), ours.get("objects", {})
    for key in ro.keys() - oo.keys():
        out.add(("object only in MSPST32", key, ro[key]["kind"]))
    for key in oo.keys() - ro.keys():
        out.add(("object only in PstReader", key, oo[key]["kind"]))
    for key in ro.keys() & oo.keys():
        a, b = ro[key], oo[key]
        kind = a["kind"]
        if "hresult" in a.get("props", {}):
            out.add(("object unreadable in MSPST32", key, kind))
            continue
        out |= props_diffs(key, kind, a.get("props", {}), b.get("props", {}))
        if kind != "message":
            continue
        if len(a.get("recipients", [])) != len(b.get("recipients", [])):
            out.add(("recipient count differs", key, f"{len(a.get('recipients', []))} vs {len(b.get('recipients', []))}"))
        ra, oa = a.get("attachments", []), b.get("attachments", [])
        if len(ra) != len(oa):
            out.add(("attachment count differs", key, f"{len(ra)} vs {len(oa)}"))
        for i, (x, y) in enumerate(zip(ra, oa)):
            xbad, ybad = "hresult" in x, "error" in y
            if xbad != ybad:
                out.add(("attachment unreadable in " + ("MSPST32" if xbad else "PstReader"), f"{key}/a{i}", "attachment"))
            elif not xbad:
                out |= props_diffs(f"{key}/a{i}", "attachment", x.get("props", {}), y.get("props", {}))
    return out


def signature(d):
    """A difference without the object it's in: the same difference in two messages is one kind."""
    what, where, detail = d
    if what == "outcome":
        # Keep the reason, without addresses and numbers that differ from file to file.
        reason = re.sub(r"0x[0-9A-Fa-f]{6,}", "ADDR", detail.split(" | ")[0])
        reason = re.sub(r"\(nid: \d+\)|\d{3,}", "N", reason)
        ours = re.sub(r"\(.*", "", detail.split(" | ")[1]) if " | " in detail else ""
        return (what, where, reason[:120], ours)
    if what.startswith("value"):
        return (what, detail)
    return (what, detail if not detail[0].isdigit() else "")


def mspst_change(before, after):
    """How MSPST32's reading of a damaged copy (`after`) differs from its reading of the undamaged file (`before`),
    as one of fuzz.CHANGES: the biggest change, from refusing the file down to reading it as before."""
    outcome = "crashed" if after is None else after.get("outcome", "ok")
    if outcome in ("crashed", "hung"):
        return outcome.capitalize()
    if outcome == "rejected":
        return "Refused the file"
    a, b = before.get("objects", {}), after.get("objects", {})
    if a.keys() - b.keys():
        return "Lost an object"

    def unreadable(props):
        return "hresult" in props

    structure = bool(b.keys() - a.keys()) or before.get("errors") != after.get("errors")
    values = before.get("store") != after.get("store")
    for key in a.keys() & b.keys():
        x, y = a[key], b[key]
        if x.get("kind") != y.get("kind") or unreadable(x.get("props", {})) != unreadable(y.get("props", {})):
            structure = True
        elif len(x.get("recipients", [])) != len(y.get("recipients", [])) or \
                [unreadable(t) for t in x.get("attachments", [])] != [unreadable(t) for t in y.get("attachments", [])]:
            structure = True
        elif x != y:
            values = True
    if structure:
        return "Read a different structure"
    return "Read different values" if values else "Read the file as before"
