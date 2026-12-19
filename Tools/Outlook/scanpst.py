"""An Outlook version's Inbox Repair Tool, SCANPST.EXE from its CD, run headless under WindowsHarness, and a comparison
of what it finds in damaged files with what PstReader finds. --outlook picks the version: 97 (5.0.1457.3, the default),
98, 2000 or 2002 (all three 5.5.2174.0, the same program), 2003 (11.0.5510, a new program), 2007 (12.0.4518.1014) or
2010 (14.0.4760.1000).

SCANPST.EXE has its own PST code: it doesn't use MSPST32. Outlook 2003 and later keep it in two DLLs, SCNPST32.DLL
for ANSI files and SCNPST64.DLL for Unicode files, which use the same version's MAPI, so it runs on a machine with that
installed (messaging.emulator). It is driven as a user would: the file's path is entered,
Start is pressed, the report is read, and Repair is pressed if asked for. It writes a log (TEST.LOG) beside the file.

    scanpst.py [--outlook 97|98|2000|2002|2003|2007|2010] scan <file.pst> [--repair <out.pst>]
        Scans one file and prints the report and log. With --repair, repairs it too, without a backup, and saves the
        result.

    scanpst.py [--outlook 97|98|2000|2002|2003|2007|2010] compare <pstinspect> <seeds> <records> [--per-seed N]
        Makes N damaged copies of each .pst in <seeds>, each with one byte of a block or B-tree page changed and its
        CRC recomputed, so that only the structure's own rules can find the change. Runs SCANPST.EXE and pstinspect
        (check, folders, folders --recover) on each, and writes what each found to <records>/<name>.json. Each seed
        is scanned first as it is, and a copy counts as having errors only if SCANPST.EXE logs something the seed's
        own scan doesn't: Outlook 2003's program finds errors in every file Outlook 2003's MSPST32 writes, and Outlook
        2007's in every file Outlook 97 to 2003 write. The copies
        aren't kept: the same seed file and index make the same copy again (`copy`). Records already written are
        kept, so a stopped run carries on.

    scanpst.py recheck <pstinspect> <seeds> <records> [--per-seed N]
        Makes compare's copies again and runs pstinspect on them, keeping what SCANPST.EXE found. It doesn't need
        Outlook, so it's quick after a change to PstReader.

    scanpst.py copy <pstinspect> <seed.pst> <index> <out.pst>
        Makes one of compare's copies again.

    scanpst.py summary <records>
        Counts what each found, and groups the files where only SCANPST.EXE found something by its first message.

WindowsHarness lives in its own repository, next to this one; HARNESS points elsewhere. Run with WindowsHarness's venv,
which has it installed. It needs the version's CD image, which it finds as WindowsHarness's messaging module says.
"""
import collections
import glob
import json
import os
import random
import re
import struct
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor

HARNESS = os.environ.get("HARNESS", os.path.join(os.path.dirname(__file__), "..", "..", "..", "WindowsHarness"))
sys.path.insert(0, os.path.abspath(HARNESS))

from windowsharness import clock, messaging, user32  # noqa: E402
from windowsharness.emu import Emulator, EmuError  # noqa: E402
from windowsharness.winapi import load_library_now  # noqa: E402

# The Outlook version whose Inbox Repair Tool runs.
VERSION = os.environ.get("SCANPST_OUTLOOK", "97")
PATH, LOG = "C:\\TEST.PST", "C:\\TEST.LOG"
WM_COMMAND, BM_SETCHECK = 0x0111, 0x00F1
# The controls of its two dialogs, both titled "Inbox Repair Tool": the file's path and Start; the report, the
# backup check box and Repair. Outlook 2003's program has the same IDs.
FILE_PATH, START = 1004, 1012
REPORT, BACKUP, REPAIR = 1043, 1044, 1048


def executable() -> bytes:
    """VERSION's SCANPST.EXE, taken from its CD into WindowsHarness's cache the first time."""
    return messaging.scanpst_exe(VERSION)


def _control(windows, ident):
    """The newest control with this ID, and its dialog."""
    handle, window = [(h, w) for h, w in windows.items() if w.menu == ident and w.parent][-1]
    return window.parent, handle


def scan(pst: bytes, repair: bool = False, exe: bytes = None, budget: int = 2_000_000_000) -> dict:
    """Scans a PST as a user would, and repairs it if asked and the scan found anything. Returns the report, the log,
    any message boxes, the counts the report gives, and the file afterwards."""
    if VERSION in ("2003", "2007", "2010"):
        # Its DLLs use MAPI, so it runs on a machine with the version's Outlook installed, which holds the program.
        # The DLLs it imports are loaded before it starts, and its imports from them link to them.
        emu = messaging.emulator(VERSION)
        for name in (*messaging.RUNTIME[VERSION], "SCNPST32.DLL", "SCNPST64.DLL"):
            if not emu.module_named(name) and not load_library_now(emu, name, messaging.path(VERSION, name)):
                raise EmuError("dllmain", f"{name}'s DllMain failed", 0)
    else:
        exe = exe or executable()
        emu = Emulator(data=exe)
        emu.module_path = b"C:\\OFFICE\\SCANPST.EXE"
        emu.files["C:\\OFFICE\\SCANPST.EXE"] = bytearray(exe)
        # Its only other DLL is GAPI32.DLL, Windows Messaging's dialog helpers, from the same CD.
        gapi = messaging.path(VERSION, "GAPI32.DLL")
        emu.__dict__.setdefault("libraries", {})["GAPI32.DLL"] = gapi
        load_library_now(emu, "GAPI32.DLL", gapi)
    emu.files[PATH] = bytearray(pst)
    # Its dialogs are made with DialogBoxIndirectParamA, so they run for real, and the driver acts when it's idle.
    emu.run_modal_dialogs = True
    out = {"report": None, "repaired": False}
    step = ["start"]

    def on_idle(emu):
        windows = user32.windows(emu)
        texts = {w.menu: w.text.decode("cp1252", "replace") for w in windows.values() if w.parent}
        if step[0] == "start" and FILE_PATH in texts:
            dialog, edit = _control(windows, FILE_PATH)
            windows[edit].text = PATH.encode()
            step[0] = "scanned"
            user32.send(emu, dialog, WM_COMMAND, START, _control(windows, START)[1])
            clock.allow_idle(emu, 5)
            return True
        if step[0] == "scanned" and REPORT in texts:
            out["report"] = texts[REPORT]
            if repair and not out["report"].startswith("No errors"):
                user32.send(emu, _control(windows, BACKUP)[1], BM_SETCHECK, 0, 0)
                dialog, button = _control(windows, REPAIR)
                step[0] = "repaired"
                out["repaired"] = True
                user32.send(emu, dialog, WM_COMMAND, REPAIR, button)
                clock.allow_idle(emu, 5)
                return True
        return False

    emu.on_idle = on_idle
    clock.allow_idle(emu, 5)
    try:
        emu.call(emu.base + emu.pe.OPTIONAL_HEADER.AddressOfEntryPoint, budget=budget)
        out["stopped"] = "exit"
    except EmuError as e:
        # "idle" is the report waiting for OK; anything else is SCANPST.EXE failing.
        out["stopped"] = e.kind if e.kind == "idle" else f"{e.kind}: {e}"
    log = emu.files.get(LOG)
    out["log"] = bytes(log).decode("cp1252", "replace") if log is not None else None
    out["messages"] = list(emu.messages)
    out["pst"] = bytes(emu.files[PATH]) if PATH in emu.files else None
    counts = re.search(r"Folders found in this file: (\d+)\s+Items found in this file: (\d+)", out["report"] or "")
    out["folders"], out["items"] = (int(counts.group(1)), int(counts.group(2))) if counts else (None, None)
    return out


# ----- damaged copies --------------------------------------------------------------------------------------------

_CRC_TABLE = []
for _n in range(256):
    _c = _n
    for _ in range(8):
        _c = (_c >> 1) ^ 0xEDB88320 if _c & 1 else _c >> 1
    _CRC_TABLE.append(_c)


def crc32(data: bytes) -> int:
    """[MS-PST] 5.3: the reflected CRC-32, starting at 0, with no final inversion."""
    c = 0
    for b in data:
        c = _CRC_TABLE[(c ^ b) & 0xFF] ^ (c >> 8)
    return c


def inspect(pstinspect: str, *args: str):
    """pstinspect's JSON for a command, or None and its error."""
    r = subprocess.run([pstinspect, *args, "--json", "--ignore-password"], capture_output=True, text=True, timeout=300)
    try:
        return (json.loads(r.stdout) if r.stdout.strip() else None), r.stderr.strip()[-300:]
    except json.JSONDecodeError:
        return None, (r.stdout + r.stderr).strip()[-300:]


def layout(pstinspect: str, path: str) -> dict:
    """Where a file's blocks and B-tree pages are, and whether it's Unicode."""
    blocks = inspect(pstinspect, "blocks", path)[0]["blocks"]
    pages = inspect(pstinspect, "pages", path)[0]
    with open(path, "rb") as f:
        unicode = struct.unpack_from("<H", f.read(12), 10)[0] >= 23  # wVer
    return {"blocks": [(int(b["bid"], 16), b["offset"], b["size"], b["internal"]) for b in blocks],
            "pages": [(p["offset"], tree) for tree in ("nbt", "bbt") for p in pages[tree]], "unicode": unicode}


def damage(data: bytes, where: dict, rng: random.Random):
    """One byte of a block's data or of a page's entries changed, with its CRC recomputed ([MS-PST] 2.2.2.8.1,
    2.2.2.7.1). An ANSI block's trailer is 12 bytes, with its dwCRC at 8, and a page's dwCRC, at 508, covers its first
    500 bytes. A Unicode block's trailer is 16 bytes, with its dwCRC at 4, and a page's dwCRC, at 500, covers its first
    496 bytes."""
    data = bytearray(data)
    trailer_size, block_crc, page_bytes, page_crc = (16, 4, 496, 500) if where.get("unicode") else (12, 8, 500, 508)
    if rng.random() < 0.6:
        bid, offset, size, internal = rng.choice(where["blocks"])
        trailer = offset + (size + trailer_size + 63) // 64 * 64 - trailer_size
        at = offset + rng.randrange(size)
        old = data[at]
        data[at] = rng.choice([b for b in range(256) if b != old])
        struct.pack_into("<I", data, trailer + block_crc, crc32(data[offset:offset + size]))
        what = {"kind": "internal block" if internal else "data block", "bid": hex(bid), "offset": at - offset}
    else:
        offset, tree = rng.choice(where["pages"])
        at = offset + rng.randrange(page_bytes)
        old = data[at]
        data[at] = rng.choice([b for b in range(256) if b != old])
        struct.pack_into("<I", data, offset + page_crc, crc32(data[offset:offset + page_bytes]))
        what = {"kind": tree + " page", "page": offset, "offset": at - offset}
    what.update(old=old, new=data[at])
    return bytes(data), what


def copies(pstinspect: str, seed: str):
    """compare's damaged copies of a seed file, in order: the seed's name picks them."""
    data = open(seed, "rb").read()
    where = layout(pstinspect, seed)
    rng = random.Random(os.path.basename(seed))
    while True:
        yield damage(data, where, rng)


def _count(tree):
    """The folders and messages in pstinspect's folder tree. Search folders count as folders, as SCANPST.EXE counts
    them, but their messages are in other folders. Outlook 2007's tool doesn't count the All Messages search folder
    (NID 0x723) that Outlook 2007 adds to every file, so it isn't counted."""
    searches = [s for s in tree.get("searchFolders") or [] if s.get("nid") != "0x723"]
    folders, messages = 1 + len(searches), tree.get("messages") or 0
    for sub in tree.get("subfolders", []):
        f, m = _count(sub)
        folders += f
        messages += m
    return folders, messages


def _logged(log):
    """The lines of a log that say what SCANPST.EXE found: not its banner or the steps it took."""
    return [line.rstrip() for line in (log or "").splitlines()[3:] if line.strip() and not line.strip().startswith("**")]


def _beyond(lines, seed_lines):
    """The lines of a copy's log that its seed's own log doesn't have, each counted as often as it appears."""
    left = collections.Counter(seed_lines)
    extra = []
    for line in lines:
        if left[line]:
            left[line] -= 1
        else:
            extra.append(line)
    return extra


def _severity(report):
    """How bad a scan's report is: 0 for no errors, 1 for only minor inconsistencies, which it doesn't log, and 2 for
    errors."""
    if not report or report.startswith("No errors"):
        return 0
    return 1 if report.startswith("Only minor") else 2


def _found(report, beyond, seed_report):
    """Whether a copy's scan found something its seed's didn't: a worse report, or lines the seed's log doesn't have.
    Outlook 2010's program reports only minor inconsistencies in every file Outlook 2010's MSPST32 writes."""
    return _severity(report) > 0 and (bool(beyond) or _severity(report) > _severity(seed_report))


def _seed_scan(job):
    """A seed's own scan, kept as <records>/seeds/<name>.json: its log's lines and its report."""
    records, seed = job
    record = os.path.join(records, "seeds", os.path.basename(seed)[:-4] + ".json")
    if not os.path.exists(record):
        s = scan(open(seed, "rb").read())
        json.dump({"report": (s.get("report") or "")[:200], "log": _logged(s.get("log"))}, open(record, "w"), indent=1)
    kept = json.load(open(record))
    return os.path.basename(seed)[:-4], (kept["log"], kept["report"])


def _compare_one(job):
    pstinspect, records, name, data, what, (seed_lines, seed_report) = job
    record = os.path.join(records, name + ".json")
    if os.path.exists(record):
        return
    try:
        s = scan(data, repair=True)
    except Exception as e:  # the emulator failing, not SCANPST.EXE
        s = {"report": None, "stopped": f"harness: {e!r}"[:300], "log": None, "messages": [], "pst": None,
             "folders": None, "items": None, "repaired": False}
    with tempfile.TemporaryDirectory() as tmp:
        path, repaired = os.path.join(tmp, "copy.pst"), os.path.join(tmp, "repaired.pst")
        open(path, "wb").write(data)
        check, error = inspect(pstinspect, "check", path)
        strict, strict_error = inspect(pstinspect, "folders", path)
        recovered, recovered_error = inspect(pstinspect, "folders", path, "--recover")
        after = None
        if s.get("repaired") and s.get("pst"):
            open(repaired, "wb").write(s["pst"])
            after, after_error = inspect(pstinspect, "folders", repaired)
            after = _count(after) if after else after_error
    report = s.get("report") or ""
    logged = _logged(s.get("log"))
    beyond = _beyond(logged, seed_lines)
    json.dump({
        "name": name, "damage": what,
        "scanpst": {"report": report[:200], "stopped": s.get("stopped"), "folders": s.get("folders"),
                    "items": s.get("items"),
                    "errors": _found(report, beyond, seed_report),
                    "log": logged[:200], "beyond_seed": beyond[:200],
                    "messages": s.get("messages", [])[:5], "repaired": after},
        "pstreader": {"problems": [p["problem"] for p in check["problems"]][:100] if check else None,
                      "error": None if check else error,
                      "strict": _count(strict) if strict else strict_error,
                      "recover": _count(recovered) if recovered else recovered_error},
    }, open(record, "w"), indent=1)


def _pstreader(pstinspect: str, data: bytes) -> dict:
    """What pstinspect makes of a copy: the check's problems, and the folders and items it reads."""
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "copy.pst")
        open(path, "wb").write(data)
        check, error = inspect(pstinspect, "check", path)
        strict, strict_error = inspect(pstinspect, "folders", path)
        recovered, recovered_error = inspect(pstinspect, "folders", path, "--recover")
    return {"problems": [p["problem"] for p in check["problems"]][:100] if check else None,
            "error": None if check else error,
            "strict": _count(strict) if strict else strict_error,
            "recover": _count(recovered) if recovered else recovered_error}


def _recheck_seed(job):
    pstinspect, records, seed, per_seed = job
    name = os.path.basename(seed)[:-4]
    for index, (data, what) in zip(range(per_seed), copies(pstinspect, seed)):
        path = os.path.join(records, f"{name}.{index:04d}.json")
        if not os.path.exists(path):
            continue
        record = json.load(open(path))
        if record["damage"] != what:
            raise SystemExit(f"{path}: the copy made now isn't the one scanned")
        record["pstreader"] = _pstreader(pstinspect, data)
        json.dump(record, open(path, "w"), indent=1)
    return name


def recheck(pstinspect: str, seeds: str, records: str, per_seed: int) -> None:
    """Runs a new pstinspect on the copies compare scanned, and keeps SCANPST.EXE's results."""
    paths = sorted(glob.glob(os.path.join(seeds, "*.pst")))
    with ProcessPoolExecutor(int(os.environ.get("WORKERS", os.cpu_count() or 4))) as pool:
        for name in pool.map(_recheck_seed, [(pstinspect, records, seed, per_seed) for seed in paths]):
            print(name, flush=True)


def compare(pstinspect: str, seeds: str, records: str, per_seed: int) -> None:
    os.makedirs(os.path.join(records, "seeds"), exist_ok=True)
    paths = sorted(glob.glob(os.path.join(seeds, "*.pst")))
    total, done = len(paths) * per_seed, 0
    with ProcessPoolExecutor(int(os.environ.get("WORKERS", os.cpu_count() or 4))) as pool:
        seed_scans = dict(pool.map(_seed_scan, [(records, seed) for seed in paths]))

        def jobs():
            for seed in paths:
                name = os.path.basename(seed)[:-4]
                for index, (data, what) in zip(range(per_seed), copies(pstinspect, seed)):
                    yield pstinspect, records, f"{name}.{index:04d}", data, what, seed_scans[name]

        for _ in pool.map(_compare_one, jobs(), chunksize=4):
            done += 1
            if done % max(1, total // 20) == 0 or done == total:
                print(f"{done}/{total} ({100 * done // total}%)", flush=True)


def summary(records: str) -> None:
    recs = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(records, "*.json")))]
    seed_reports = {os.path.basename(p)[:-5]: json.load(open(p))["report"]
                    for p in glob.glob(os.path.join(records, "seeds", "*.json"))}
    for r in recs:
        seed = r["name"].rsplit(".", 1)[0]
        if seed in seed_reports and r["scanpst"]["report"]:
            r["scanpst"]["errors"] = _found(r["scanpst"]["report"], r["scanpst"].get("beyond_seed"), seed_reports[seed])
    print(len(recs), "damaged files")
    print("SCANPST.EXE stopped:", dict(collections.Counter((r["scanpst"]["stopped"] or "")[:60] for r in recs)))
    both = collections.Counter()
    for r in recs:
        found = r["scanpst"]["errors"] if r["scanpst"]["report"] else "no report"
        both[(found, None if r["pstreader"]["problems"] is None else bool(r["pstreader"]["problems"]))] += 1
    print("(SCANPST.EXE found errors, PstReader's check found problems):", dict(both))
    same = sum(1 for r in recs if r["scanpst"]["report"]
               and [r["scanpst"]["folders"], r["scanpst"]["items"]] == list(r["pstreader"]["recover"] or []))
    print("folders and items SCANPST.EXE found that PstReader's recovery found too:", same, "of",
          sum(1 for r in recs if r["scanpst"]["report"]))
    groups = collections.defaultdict(list)
    for r in recs:
        if r["scanpst"]["errors"] and r["pstreader"]["problems"] == []:
            lines = [line.strip() for line in r["scanpst"].get("beyond_seed", r["scanpst"]["log"])
                     if line.strip().startswith("!!")]
            key = re.sub(r"\(.*", "", re.sub(r"[0-9A-F]{3,}", "#", lines[0])) if lines else "(minor, not logged)"
            groups[key].append(r["name"])
    print("Only SCANPST.EXE found something, by its first message:")
    for key, names in sorted(groups.items(), key=lambda kv: -len(kv[1])):
        print(f"  {len(names):4}  {key}  e.g. {names[0]}")


if __name__ == "__main__":
    arguments = sys.argv[1:]
    if arguments[:1] == ["--outlook"]:
        VERSION, arguments = arguments[1], arguments[2:]
        # The worker processes compare starts import this module afresh, so they're told through the environment.
        os.environ["SCANPST_OUTLOOK"] = VERSION
    command, args = arguments[0], arguments[1:]
    if command == "scan":
        result = scan(open(args[0], "rb").read(), repair="--repair" in args)
        print(result["report"] or result["stopped"])
        print(result["log"] or "")
        if "--repair" in args and result["repaired"]:
            open(args[args.index("--repair") + 1], "wb").write(result["pst"])
    elif command == "compare":
        compare(args[0], args[1], args[2], int(args[args.index("--per-seed") + 1]) if "--per-seed" in args else 150)
    elif command == "recheck":
        recheck(args[0], args[1], args[2], int(args[args.index("--per-seed") + 1]) if "--per-seed" in args else 150)
    elif command == "copy":
        pstinspect, seed, index, out = args
        data, what = next(c for i, c in enumerate(copies(pstinspect, seed)) if i == int(index))
        open(out, "wb").write(data)
        print(what)
    elif command == "summary":
        summary(args[0])
    else:
        sys.exit(__doc__)
