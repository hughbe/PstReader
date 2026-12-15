"""Outlook 97's Inbox Repair Tool, SCANPST.EXE 5.0.1457.3 from the Outlook 97 CD, run headless under WindowsHarness,
and a comparison of what it finds in damaged files with what PstReader finds.

SCANPST.EXE has its own PST code: it doesn't use MSPST32. It is driven as a user would: the file's path is entered,
Start is pressed, the report is read, and Repair is pressed if asked for. It writes a log (TEST.LOG) beside the file.

    scanpst.py scan <file.pst> [--repair <out.pst>]
        Scans one file and prints the report and log. With --repair, repairs it too, without a backup, and saves the
        result.

    scanpst.py compare <pstinspect> <seeds> <records> [--per-seed N]
        Makes N damaged copies of each .pst in <seeds>, each with one byte of a block or B-tree page changed and its
        CRC recomputed, so that only the structure's own rules can find the change. Runs SCANPST.EXE and pstinspect
        (check, folders, folders --recover) on each, and writes what each found to <records>/<name>.json. The copies
        aren't kept: the same seed file and index make the same copy again (`copy`). Records already written are
        kept, so a stopped run carries on.

    scanpst.py copy <pstinspect> <seed.pst> <index> <out.pst>
        Makes one of compare's copies again.

    scanpst.py summary <records>
        Counts what each found, and groups the files where only SCANPST.EXE found something by its first message.

WindowsHarness lives in its own repository, next to this one; HARNESS points elsewhere. Run with WindowsHarness's venv,
which has it installed. It needs the Outlook 97 CD image, which it finds as its own README says (OUTLOOK97_ISO).
"""
import collections
import glob
import hashlib
import json
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor

HARNESS = os.environ.get("HARNESS", os.path.join(os.path.dirname(__file__), "..", "..", "..", "WindowsHarness"))
sys.path.insert(0, os.path.abspath(HARNESS))

from windowsharness import binary, clock, user32  # noqa: E402
from windowsharness.emu import Emulator, EmuError  # noqa: E402
from windowsharness.winapi import load_library_now  # noqa: E402

SCANPST = ("Office/WMS/WinNT/scanpst.exe", "292ee2b4bd46838ed4fc4e5e60acdcf24d4c558f021c65583626b010af9fd6e0")
PATH, LOG = "C:\\TEST.PST", "C:\\TEST.LOG"
WM_COMMAND, BM_SETCHECK = 0x0111, 0x00F1
# The controls of its two dialogs, both titled "Inbox Repair Tool": the file's path and Start; the report, the
# backup check box and Repair.
FILE_PATH, START = 1004, 1012
REPORT, BACKUP, REPAIR = 1043, 1044, 1048


def executable() -> bytes:
    """SCANPST.EXE, taken from the CD into WindowsHarness's cache the first time."""
    target = os.path.join(binary.CACHE_DIR, "SCANPST.EXE")
    if not os.path.exists(target):
        member, sha256 = SCANPST
        if not os.path.exists(binary.OUTLOOK97_ISO):
            raise RuntimeError(f"The Outlook 97 CD image wasn't found at {binary.OUTLOOK97_ISO}: set OUTLOOK97_ISO")
        os.makedirs(binary.CACHE_DIR, exist_ok=True)
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["bsdtar", "-xf", binary.OUTLOOK97_ISO, "-C", tmp, member], check=True)
            extracted = os.path.join(tmp, member)
            digest = hashlib.sha256(open(extracted, "rb").read()).hexdigest()
            if digest != sha256:
                raise RuntimeError(f"{member} has SHA-256 {digest}, not {sha256}")
            shutil.move(extracted, target)
    return open(target, "rb").read()


def _control(windows, ident):
    """The newest control with this ID, and its dialog."""
    handle, window = [(h, w) for h, w in windows.items() if w.menu == ident and w.parent][-1]
    return window.parent, handle


def scan(pst: bytes, repair: bool = False, exe: bytes = None, budget: int = 2_000_000_000) -> dict:
    """Scans a PST as a user would, and repairs it if asked and the scan found anything. Returns the report, the log,
    any message boxes, the counts the report gives, and the file afterwards."""
    exe = exe or executable()
    emu = Emulator(data=exe)
    emu.module_path = b"C:\\OFFICE\\SCANPST.EXE"
    emu.files["C:\\OFFICE\\SCANPST.EXE"] = bytearray(exe)
    emu.files[PATH] = bytearray(pst)
    # Its only other DLL is GAPI32.DLL, Windows Messaging's dialog helpers.
    emu.__dict__.setdefault("libraries", {})["GAPI32.DLL"] = binary.path("GAPI32.DLL")
    load_library_now(emu, "GAPI32.DLL", binary.path("GAPI32.DLL"))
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
    """Where an ANSI file's blocks and B-tree pages are."""
    blocks = inspect(pstinspect, "blocks", path)[0]["blocks"]
    pages = inspect(pstinspect, "pages", path)[0]
    return {"blocks": [(int(b["bid"], 16), b["offset"], b["size"], b["internal"]) for b in blocks],
            "pages": [(p["offset"], tree) for tree in ("nbt", "bbt") for p in pages[tree]]}


def damage(data: bytes, where: dict, rng: random.Random):
    """One byte of a block's data or of a page's entries changed, with its CRC recomputed ([MS-PST] 2.2.2.8.1,
    2.2.2.7.1: an ANSI block's trailer is 12 bytes, its dwCRC at 8; a page's dwCRC covers its first 500 bytes)."""
    data = bytearray(data)
    if rng.random() < 0.6:
        bid, offset, size, internal = rng.choice(where["blocks"])
        trailer = offset + (size + 12 + 63) // 64 * 64 - 12
        at = offset + rng.randrange(size)
        old = data[at]
        data[at] = rng.choice([b for b in range(256) if b != old])
        struct.pack_into("<I", data, trailer + 8, crc32(data[offset:offset + size]))
        what = {"kind": "internal block" if internal else "data block", "bid": hex(bid), "offset": at - offset}
    else:
        offset, tree = rng.choice(where["pages"])
        at = offset + rng.randrange(500)
        old = data[at]
        data[at] = rng.choice([b for b in range(256) if b != old])
        struct.pack_into("<I", data, offset + 508, crc32(data[offset:offset + 500]))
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
    folders, messages = 1, tree.get("messages") or 0
    for sub in tree.get("subfolders", []):
        f, m = _count(sub)
        folders += f
        messages += m
    return folders, messages


def _compare_one(job):
    pstinspect, records, name, data, what = job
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
    json.dump({
        "name": name, "damage": what,
        "scanpst": {"report": report[:200], "stopped": s.get("stopped"), "folders": s.get("folders"),
                    "items": s.get("items"), "errors": bool(report) and not report.startswith("No errors"),
                    "log": [line.rstrip() for line in (s.get("log") or "").splitlines()[3:]
                            if line.strip() and not line.strip().startswith("**")][:200],
                    "messages": s.get("messages", [])[:5], "repaired": after},
        "pstreader": {"problems": [p["problem"] for p in check["problems"]][:100] if check else None,
                      "error": None if check else error,
                      "strict": _count(strict) if strict else strict_error,
                      "recover": _count(recovered) if recovered else recovered_error},
    }, open(record, "w"), indent=1)


def compare(pstinspect: str, seeds: str, records: str, per_seed: int) -> None:
    os.makedirs(records, exist_ok=True)

    def jobs():
        for seed in sorted(glob.glob(os.path.join(seeds, "*.pst"))):
            for index, (data, what) in zip(range(per_seed), copies(pstinspect, seed)):
                yield pstinspect, records, f"{os.path.basename(seed)[:-4]}.{index:04d}", data, what

    done = 0
    with ProcessPoolExecutor(int(os.environ.get("WORKERS", os.cpu_count() or 4))) as pool:
        for _ in pool.map(_compare_one, jobs(), chunksize=4):
            done += 1
            if done % 100 == 0:
                print("done", done, flush=True)


def summary(records: str) -> None:
    recs = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(records, "*.json")))]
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
            lines = [line.strip() for line in r["scanpst"]["log"] if line.strip().startswith("!!")]
            key = re.sub(r"\(.*", "", re.sub(r"[0-9A-F]{3,}", "#", lines[0])) if lines else "(minor, not logged)"
            groups[key].append(r["name"])
    print("Only SCANPST.EXE found something, by its first message:")
    for key, names in sorted(groups.items(), key=lambda kv: -len(kv[1])):
        print(f"  {len(names):4}  {key}  e.g. {names[0]}")


if __name__ == "__main__":
    command, args = sys.argv[1], sys.argv[2:]
    if command == "scan":
        result = scan(open(args[0], "rb").read(), repair="--repair" in args)
        print(result["report"] or result["stopped"])
        print(result["log"] or "")
        if "--repair" in args and result["repaired"]:
            open(args[args.index("--repair") + 1], "wb").write(result["pst"])
    elif command == "compare":
        compare(args[0], args[1], args[2], int(args[args.index("--per-seed") + 1]) if "--per-seed" in args else 150)
    elif command == "copy":
        pstinspect, seed, index, out = args
        data, what = next(c for i, c in enumerate(copies(pstinspect, seed)) if i == int(index))
        open(out, "wb").write(data)
        print(what)
    elif command == "summary":
        summary(args[0])
    else:
        sys.exit(__doc__)
