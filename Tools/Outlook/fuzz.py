"""Damages PSTs inside their structures and compares how an Outlook version's MSPST32, PstReader and FileCheck take
each damaged copy.

    python3 -I fuzz.py OUT COPIES [--outlook 97|98|2000|2002|2003|2007|2010] [--samples VERSION] [--seed N] [--jobs N] [--batch N]
                       [--only REGION]
    python3 -I fuzz.py --report OUT
    python3 -I fuzz.py --recheck OUT

Each copy is one of the seeds (the version's own samples, or those --samples names, such as 2003unicode, and four
files other programs wrote) with one to three fields of a real structure changed, and its CRCs and signatures made right
again (pstlayout.py), so the damage gets past the first checks. For each copy:

- MSPST32 opens it and reads everything (mspst.Store.dump_all), in a copy of one emulated machine forked for each
  file. What it did is compared with what it did with the undamaged file: read the file as before, read different
  values, read a different structure, lost an object, refused the file, or crashed.
- PstReader reads everything (`pstbench oracle`), and the differences from MSPST32's reading that the undamaged file
  doesn't have are grouped into kinds (pstdiff.py).
- FileCheck checks it (`pstbench checkfiles`), and finds a problem if it lists one the undamaged file doesn't have.

OUT/log.jsonl has a line for each copy, and OUT/findings up to EXAMPLES copies of each kind of difference, with both
readings. The same --seed makes the same copies, so a campaign can be run against each version and compared. --report
prints what MSPST32 did, and in how many of those copies FileCheck found a problem, then the commonest kinds of
difference. --recheck makes each copy again from the log and runs only FileCheck on it, for when FileCheck changes.

Run with WindowsHarness's venv, after building pstbench (`swift build -c release -Xswiftc -enable-testing` in
Benchmarks).
"""
import argparse
import collections
import concurrent.futures
import hashlib
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mspst  # noqa: E402
import pstdiff  # noqa: E402
import pstlayout  # noqa: E402
from windowsharness import realmapi as rm  # noqa: E402

RESOURCES = os.path.join(HERE, "..", "..", "Tests", "PstReaderTests", "Resources")
PSTBENCH = os.path.join(HERE, "..", "..", "Benchmarks", ".build", "release", "pstbench")
# The version's own samples, then ANSI files other programs and Outlook versions wrote. Encrypted with high
# encryption, password-protected and the damaged sample are left out.
RECIPES = ("attachments", "deleted", "empty", "encryption_compressible", "encryption_none", "folders",
           "many_messages", "named_properties", "property_types", "recipients", "value_sizes")
OTHERS = ("EDRM Enron Email Data Set/sample.pst", "hughbe/Outlook98Backup.pst", "hughbe/Personal Folders.pst",
          "farnulfo/pst-exp/sample2.pst")
# The most copies kept for each kind of difference.
EXAMPLES = 3
# What MSPST32 did with a copy, from least to most changed.
CHANGES = ("Read the file as before", "Read different values", "Read a different structure", "Lost an object",
           "Refused the file", "Crashed", "Hung", "The script failed")
# The exceptions the emulated code raises when it faults; any other comes from these scripts, not from MSPST32.
FAULTS = ("EmuError", "UcError")


def seeds(version):
    return [f"outlook{version}/outlook{version}_{recipe}.pst" for recipe in RECIPES] + list(OTHERS)


class Seed:
    def __init__(self, path):
        self.path = path
        self.name = path.replace("/", "_").replace(" ", "_")[:-4]
        with open(os.path.join(RESOURCES, path), "rb") as f:
            self.pst = pstlayout.Pst(f.read())
        self.regions = collections.defaultdict(list)
        for field in self.pst.fields:
            # Blocks whose encryption can't be undone here are left alone.
            if field.where.startswith("block") and self.pst.block(int(field.where[5:], 16)) is None:
                continue
            self.regions[field.region].append(field)
        self.mspst = self.ours = None
        self.problems = set()

    def mutate(self, rng, only=None):
        """A damaged copy, and its edits: one field most of the time, else two or three, usually near each other."""
        regions = sorted(r for r in self.regions if not only or r.startswith(only))
        edits, first = [], None
        for _ in range(1 if rng.random() < 0.75 else rng.randrange(2, 4)):
            if first is not None and rng.random() < 0.7:
                field = rng.choice([f for f in self.pst.fields if f.where == first.where])
            else:
                field = rng.choice(self.regions[rng.choice(regions)])
            first = first or field
            old = self.pst.read(field.where, field.offset, field.width)
            if len(old) != field.width:
                continue
            edits.append((field, old, value_for(field, old, self.pst, rng)))
        data = self.pst.apply([(f.where, f.offset, new) for f, _, new in edits])
        return data, [{"region": f.region, "where": f.where, "offset": f.offset, "old": old.hex(), "new": new.hex()}
                      for f, old, new in edits]


PROP_TYPES = [0x0002, 0x0003, 0x0004, 0x0005, 0x0006, 0x0007, 0x000A, 0x000B, 0x000D, 0x0014, 0x001E, 0x001F, 0x0040,
              0x0048, 0x0102, 0x1002, 0x1003, 0x1014, 0x101E, 0x101F, 0x1040, 0x1048, 0x1102, 0x0000, 0x0001, 0xFFFF]
SIGNATURES = [0xEC, 0xBC, 0x7C, 0xB5, 0x6C, 0x8C, 0xA5, 0x00, 0x01, 0x02, 0xFF]


def edge_value(old, width, rng):
    top = (1 << (8 * width)) - 1
    choices = [0, 1, 2, top, top - 1, top >> 1, (top >> 1) + 1, (old + 1) & top, (old - 1) & top,
               (old * 2) & top, old ^ (1 << rng.randrange(8 * width)), rng.randrange(top + 1)]
    if width > 1:
        choices += [0xFF, 0x100, 0x1FF4, 0x1FF8, 0x2000, 0xEC, 0x7FFF & top]
    return rng.choice(choices) & top


def value_for(field, old, pst, rng):
    """New bytes for a field: usually a value of the field's kind, such as another HID or BID in the file, so the
    damage gets past the first checks, and otherwise an edge or arbitrary value."""
    width, kind, chance = field.width, field.kind, rng.random()
    old_value = int.from_bytes(old, "little")
    top = (1 << (8 * width)) - 1
    if kind in ("hid", "hnid") and chance < 0.6 and pst.hids:
        value = rng.choice(sorted(pst.hids))
        if rng.random() < 0.2:
            value = (value & 0xFFFF) | (rng.randrange(1, 4) << 16)
        elif kind == "hnid" and rng.random() < 0.3 and pst.nids:
            value = rng.choice(sorted(pst.nids))
    elif kind == "nid" and chance < 0.6 and pst.nids:
        value = rng.choice(sorted(pst.nids))
        if rng.random() < 0.3:
            value = (value & ~0x1F) | rng.randrange(0x20)
    elif kind == "bid" and chance < 0.6 and pst.bids:
        value = rng.choice(pst.bids) | rng.choice([0, 0, 1])
        if rng.random() < 0.2:
            value ^= 2
    elif kind == "type" and chance < 0.7:
        value = rng.choice(PROP_TYPES)
    elif kind == "tag" and chance < 0.7:
        if width == 2:
            value = rng.randrange(0x10000) if rng.random() < 0.5 else (old_value + rng.choice([-1, 1])) & 0xFFFF
        elif rng.random() < 0.6:
            value = (old_value & ~0xFFFF) | rng.choice(PROP_TYPES)
        else:
            value = (rng.randrange(0x10000) << 16) | (old_value & 0xFFFF)
    elif kind == "sig" and chance < 0.6:
        value = rng.choice(SIGNATURES)
    elif kind in ("value", "byte") and chance < 0.5:
        return bytes(rng.randrange(256) for _ in range(width))
    else:
        value = edge_value(old_value, width, rng)
    value &= top
    if value == old_value:
        value = (old_value + 1) & top
    return value.to_bytes(width, "little")


# MSPST32

def mspst_child(emu, path, timeout):
    """In a forked copy of the machine: what MSPST32 reads from the file, written beside it as .mspst.json."""
    signal.alarm(timeout)
    try:
        with open(path, "rb") as f:
            store = mspst.Store(data=f.read(), emu=emu)
        result = store.dump_all()
        result["outcome"] = "ok"
    except rm.MapiError as e:
        result = {"outcome": "rejected", "detail": str(e)[:300]}
    except BaseException as e:
        # The emulated code faulting, or running into something the machine can't do.
        result = {"outcome": "crashed", "detail": f"{type(e).__name__}: {e}"[:300], "at": crash_site(emu, str(e)),
                  "where": traceback.format_exc(limit=-3)[-600:]}
    with open(path[:-4] + ".mspst.json", "w") as f:
        json.dump(result, f, sort_keys=True)
    os._exit(0)


def crash_site(emu, detail):
    """The module and offset in its image of the first address in a crash's message, such as MSPST32.DLL+0x40980.
    A process that a compiler's stack buffer check ended, with Outlook 2003's ERROR_STACK_BUFFER_OVERRUN or Outlook
    2007's STATUS_STACK_BUFFER_OVERRUN, is named for the check, since it ends where no code is."""
    if f"TerminateProcess({0x502})" in detail or f"TerminateProcess({0xC0000409})" in detail:
        return "stack buffer check"
    match = re.search(r"0x([0-9A-Fa-f]{6,8})", detail)
    if not match or emu is None:
        return None
    address = int(match.group(1), 16)
    for module in emu.modules.values():
        if module.base <= address < module.base + len(module.image):
            return f"{module.names[0]}+0x{address - module.base:X}"
    return f"0x{address:X}"


def run_mspst(emu, paths, jobs, timeout):
    running = {}

    def reap():
        pid, status = os.wait()
        path = running.pop(pid)
        out = path[:-4] + ".mspst.json"
        if not os.path.exists(out):
            hung = os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGALRM
            with open(out, "w") as f:
                json.dump({"outcome": "hung" if hung else "crashed", "detail": f"child status {status}"}, f)

    for path in paths:
        while len(running) >= jobs:
            reap()
        pid = os.fork()
        if pid == 0:
            mspst_child(emu, path, timeout)
        running[pid] = path
    while running:
        reap()


# PstReader

def run_ours(paths, jobs, timeout):
    def one(path):
        out = path[:-4] + ".ours.json"
        try:
            result = subprocess.run([PSTBENCH, "oracle", path, out], capture_output=True, text=True, timeout=timeout)
            if result.returncode != 0 or not os.path.exists(out):
                with open(out, "w") as f:
                    json.dump({"outcome": "crashed", "detail": (result.stderr or result.stdout)[-400:]}, f)
        except subprocess.TimeoutExpired:
            with open(out, "w") as f:
                json.dump({"outcome": "hung", "detail": f"over {timeout}s"}, f)

    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        list(pool.map(one, paths))


def run_check(paths, timeout):
    """FileCheck's problems in each file, by path. A file that crashes the check has the crash as its problem."""
    found = {}
    pending = list(paths)
    while pending:
        try:
            result = subprocess.run([PSTBENCH, "checkfiles"], input="\n".join(pending) + "\n", capture_output=True,
                                    text=True, timeout=timeout * len(pending))
            lines = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
        except subprocess.TimeoutExpired as e:
            lines = [json.loads(line) for line in (e.stdout or b"").decode().splitlines() if line.startswith("{")]
        for line in lines:
            found[line["file"]] = set(line["problems"])
        pending = pending[len(lines):]
        if pending:
            found[pending[0]] = {"the check crashed or hung"}
            pending = pending[1:]
    return found


def kind_id(kind):
    return hashlib.sha1(json.dumps(kind).encode()).hexdigest()[:10]


def prepare(emu, all_seeds, work, args):
    """Runs each reader and the check on each undamaged file, and gives the seeds MSPST32 reads."""
    paths = []
    for seed in all_seeds:
        path = os.path.join(work, f"base_{seed.name}.pst")
        shutil.copy(os.path.join(RESOURCES, seed.path), path)
        paths.append(path)
    run_mspst(emu, paths, args.jobs, args.timeout)
    run_ours(paths, args.jobs, args.timeout)
    checked = run_check(paths, args.timeout)
    usable = []
    for seed, path in zip(all_seeds, paths):
        seed.mspst = pstdiff.load(path[:-4] + ".mspst.json")
        seed.ours = pstdiff.load(path[:-4] + ".ours.json")
        seed.problems = checked.get(path, set())
        if (seed.mspst or {}).get("outcome") != "ok":
            print(f"{seed.name}: left out, as MSPST32 doesn't read it undamaged: {(seed.mspst or {}).get('detail')}")
            continue
        seed.baseline = pstdiff.diffs(seed.mspst, seed.ours)
        usable.append(seed)
        print(f"{seed.name}: {len(seed.pst.fields)} fields, {len(seed.baseline)} differences and "
              f"{len(seed.problems)} problems undamaged", flush=True)
    return usable


def logged_row(seed, path, edits):
    """A copy's line in the log, from the readings and problems its run left next to it, with the differences from
    MSPST32 its damage added."""
    ref, ours = pstdiff.load(path[:-4] + ".mspst.json"), pstdiff.load(path[:-4] + ".ours.json")
    new = pstdiff.diffs(ref, ours) - seed.baseline
    kinds = sorted({pstdiff.signature(d) for d in new}, key=json.dumps)
    return {"copy": os.path.basename(path), "seed": seed.path, "edits": edits,
            "mspst": pstdiff.mspst_change(seed.mspst, ref),
            "mspst_detail": None if (ref or {}).get("outcome") == "ok" else
            {k: (ref or {}).get(k) for k in ("outcome", "detail", "at")},
            "outcome": pstdiff.outcome(ref, ours), "kinds": kinds}, new


def campaign(args):
    mspst.VERSION = args.outlook
    mspst.UNICODE = (args.samples or "").endswith("unicode")
    mspst.DUMP_LIMIT = 1 << 31
    os.makedirs(os.path.join(args.out, "findings"), exist_ok=True)
    work = os.path.join(args.out, "work")
    os.makedirs(work, exist_ok=True)
    rng = random.Random(args.seed)
    emu = mspst.emulator()
    usable = prepare(emu, [Seed(path) for path in seeds(args.samples or args.outlook)], work, args)

    index_path = os.path.join(args.out, "findings", "index.json")
    index = pstdiff.load(index_path) or {}
    with open(os.path.join(args.out, "campaign.json"), "w") as f:
        json.dump({"outlook": args.outlook, "seed": args.seed, "copies": args.copies,
                   "seeds": [s.path for s in usable]}, f, indent=1)
    # A campaign that stopped carries on after the last copy in its log. The copies already logged are made again,
    # and not run, so that the random sequence continues where it stopped.
    log_path = os.path.join(args.out, "log.jsonl")
    logged = [json.loads(line) for line in open(log_path)] if os.path.exists(log_path) else []
    for row in logged:
        seed = rng.choice(usable)
        _, edits = seed.mutate(rng, args.only)
        if seed.path != row["seed"] or json.loads(json.dumps(edits)) != row["edits"]:
            sys.exit(f"{row['copy']} isn't the copy this seed makes, so the campaign can't carry on")
    if logged:
        print(f"carrying on after the {len(logged)} copies in the log", flush=True)
    log = open(log_path, "a")
    done, start = len(logged), time.time()
    while done < args.copies:
        batch = []
        for i in range(min(args.batch, args.copies - done)):
            seed = rng.choice(usable)
            data, edits = seed.mutate(rng, args.only)
            path = os.path.join(work, f"c{done + i:06d}.pst")
            with open(path, "wb") as f:
                f.write(data)
            batch.append((seed, path, edits))
        copies = [path for _, path, _ in batch]
        run_mspst(emu, copies, args.jobs, args.timeout)
        run_ours(copies, args.jobs, args.timeout)
        checked = run_check(copies, args.timeout)
        for seed, path, edits in batch:
            row, new = logged_row(seed, path, edits)
            kinds = row["kinds"]
            row["problems"] = sorted(checked.get(path, set()) - seed.problems)[:5]
            log.write(json.dumps(row) + "\n")
            keep = False
            for kind in kinds:
                entry = index.setdefault(kind_id(kind), {"kind": kind, "count": 0, "examples": [], "regions": {}})
                entry["count"] += 1
                region = edits[0]["region"] if edits else "?"
                entry["regions"][region] = entry["regions"].get(region, 0) + 1
                if len(entry["examples"]) < EXAMPLES:
                    entry["examples"].append(os.path.basename(path)[:-4])
                    keep = True
            base = path[:-4]
            if keep:
                dest = os.path.join(args.out, "findings", "copies")
                os.makedirs(dest, exist_ok=True)
                for ext in (".pst", ".mspst.json", ".ours.json"):
                    if os.path.exists(base + ext):
                        shutil.move(base + ext, os.path.join(dest, os.path.basename(base) + ext))
                with open(os.path.join(dest, os.path.basename(base) + ".meta.json"), "w") as f:
                    json.dump({"seed": seed.path, "edits": edits, "new": sorted(map(list, new))}, f, indent=1)
            for ext in (".pst", ".mspst.json", ".ours.json"):
                if os.path.exists(base + ext):
                    os.remove(base + ext)
        done += len(batch)
        log.flush()
        with open(index_path, "w") as f:
            json.dump(index, f, indent=1)
        print(f"{done} copies, {(done - len(logged)) / (time.time() - start):.1f} a second, {len(index)} kinds of difference",
              flush=True)


def recheck(out, timeout):
    """Makes each copy in OUT's log again from its seed and edits, and records FileCheck's problems with it afresh."""
    with open(os.path.join(out, "campaign.json")) as f:
        info = json.load(f)
    rows = [json.loads(line) for line in open(os.path.join(out, "log.jsonl"))]
    work = os.path.join(out, "recheck")
    os.makedirs(work, exist_ok=True)
    seeds_by_path = {path: Seed(path) for path in info["seeds"]}
    baselines = {}
    for path, seed in seeds_by_path.items():
        base = os.path.join(work, f"base_{seed.name}.pst")
        shutil.copy(os.path.join(RESOURCES, path), base)
        baselines[path] = base
    found = run_check(list(baselines.values()), timeout)
    for path, seed in seeds_by_path.items():
        seed.problems = found.get(baselines[path], set())
    for start in range(0, len(rows), 500):
        batch = rows[start:start + 500]
        paths = []
        for row in batch:
            pst = seeds_by_path[row["seed"]].pst
            data = pst.apply([(e["where"], e["offset"], bytes.fromhex(e["new"])) for e in row["edits"]])
            path = os.path.join(work, row["copy"])
            with open(path, "wb") as f:
                f.write(data)
            paths.append(path)
        found = run_check(paths, timeout)
        for row, path in zip(batch, paths):
            row["problems"] = sorted(found.get(path, set()) - seeds_by_path[row["seed"]].problems)[:5]
            os.remove(path)
        print(f"{start + len(batch)} of {len(rows)} copies checked again", flush=True)
    with open(os.path.join(out, "log.jsonl"), "w") as f:
        f.writelines(json.dumps(row) + "\n" for row in rows)
    shutil.rmtree(work)


def rerun(args):
    """Makes the copies in OUT's log whose edits change a region named in --only, and whose MSPST32 outcome is
    --outcome if given, again, runs MSPST32, PstReader and the check on them afresh, and replaces their lines in the
    log. The index of differences is counted again from the
    whole log, and keeps its examples."""
    with open(os.path.join(args.out, "campaign.json")) as f:
        info = json.load(f)
    mspst.VERSION = info["outlook"]
    mspst.UNICODE = any("unicode" in path for path in info["seeds"])
    mspst.DUMP_LIMIT = 1 << 31
    log_path = os.path.join(args.out, "log.jsonl")
    rows = [json.loads(line) for line in open(log_path)]
    prefixes = tuple(args.only.split(",")) if args.only else ("",)
    chosen = [i for i, row in enumerate(rows) if any(e["region"].startswith(prefixes) for e in row["edits"])
              and (args.outcome is None or row["mspst"] == args.outcome)]
    work = os.path.join(args.out, "rerun")
    os.makedirs(work, exist_ok=True)
    emu = mspst.emulator()
    seeds_by_path = {seed.path: seed for seed in prepare(emu, [Seed(path) for path in info["seeds"]], work, args)}
    changed = 0
    for start in range(0, len(chosen), args.batch):
        batch = []
        for i in chosen[start:start + args.batch]:
            row = rows[i]
            seed = seeds_by_path[row["seed"]]
            path = os.path.join(work, row["copy"])
            with open(path, "wb") as f:
                f.write(seed.pst.apply([(e["where"], e["offset"], bytes.fromhex(e["new"])) for e in row["edits"]]))
            batch.append((i, seed, path))
        copies = [path for _, _, path in batch]
        run_mspst(emu, copies, args.jobs, args.timeout)
        run_ours(copies, args.jobs, args.timeout)
        checked = run_check(copies, args.timeout)
        for i, seed, path in batch:
            row, _ = logged_row(seed, path, rows[i]["edits"])
            row["problems"] = sorted(checked.get(path, set()) - seed.problems)[:5]
            row = json.loads(json.dumps(row))
            changed += any(row[k] != rows[i][k] for k in ("mspst", "mspst_detail", "outcome", "kinds"))
            rows[i] = row
            for ext in (".pst", ".mspst.json", ".ours.json"):
                if os.path.exists(path[:-4] + ext):
                    os.remove(path[:-4] + ext)
        print(f"{start + len(batch)} of {len(chosen)} copies run again, {changed} with a different result",
              flush=True)
    with open(log_path, "w") as f:
        f.writelines(json.dumps(row) + "\n" for row in rows)
    index_path = os.path.join(args.out, "findings", "index.json")
    index = pstdiff.load(index_path) or {}
    counted = {}
    for row in rows:
        for kind in row["kinds"]:
            entry = counted.setdefault(kind_id(kind), {"kind": kind, "count": 0, "examples": [], "regions": {}})
            entry["count"] += 1
            region = row["edits"][0]["region"] if row["edits"] else "?"
            entry["regions"][region] = entry["regions"].get(region, 0) + 1
            if row["copy"][:-4] in index.get(kind_id(kind), {}).get("examples", []):
                entry["examples"].append(row["copy"][:-4])
    with open(index_path, "w") as f:
        json.dump(counted, f, indent=1)
    shutil.rmtree(work)


def report(out):
    with open(os.path.join(out, "campaign.json")) as f:
        info = json.load(f)
    rows = [json.loads(line) for line in open(os.path.join(out, "log.jsonl"))]
    for row in rows:
        detail = (row.get("mspst_detail") or {}).get("detail") or ""
        if row["mspst"] == "Crashed" and not detail.startswith(FAULTS) and not detail.startswith("child status"):
            row["mspst"] = "The script failed"
    print(f"Outlook {info['outlook']}: {len(rows)} copies of {len(info['seeds'])} PSTs, seed {info['seed']}\n")
    print("| What MSPST32 did | Copies | The check found a problem in |")
    print("|---|---|---|")
    for change in CHANGES:
        these = [r for r in rows if r["mspst"] == change]
        if these:
            print(f"| {change} | {len(these):,} | {sum(1 for r in these if r['problems']):,} |")
    def site(row):
        detail = row.get("mspst_detail") or {}
        if "TerminateProcess" in (detail.get("detail") or ""):
            return crash_site(None, detail["detail"]) or "?"
        return detail.get("at") or "?"

    sites = collections.Counter(site(r) for r in rows if r["mspst"] in ("Crashed", "Hung"))
    if sites:
        print("\nWhere MSPST32 crashed:")
        for site, count in sites.most_common():
            print(f"{count:6,}  {site}")
    kinds = collections.Counter(" | ".join(str(x) for x in k if x) for r in rows for k in r["kinds"])
    print(f"\n{sum(1 for r in rows if r['kinds']):,} copies that PstReader read differently from MSPST32, "
          f"in {len(kinds)} kinds of difference. The commonest:")
    for kind, count in kinds.most_common(25):
        print(f"{count:6,}  {kind[:150]}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("out")
    parser.add_argument("copies", type=int, nargs="?")
    parser.add_argument("--outlook", default="97", choices=("97", "98", "2000", "2002", "2003", "2007", "2010"))
    parser.add_argument("--samples", choices=("97", "98", "2000", "2002", "2003", "2003unicode", "2007", "2007unicode",
                                              "2010", "2010unicode"),
                        help="damage these samples instead of the version's own")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument("--batch", type=int, default=200)
    parser.add_argument("--timeout", type=int, default=60)
    parser.add_argument("--only", help="change only regions whose names start with this")
    parser.add_argument("--report", action="store_true")
    parser.add_argument("--recheck", action="store_true", help="run FileCheck again on the copies in OUT's log")
    parser.add_argument("--rerun", action="store_true",
                        help="run every reader again on the copies in OUT's log whose edits change a region named in "
                             "--only, a comma-separated list of prefixes")
    parser.add_argument("--outcome", help="with --rerun, only the copies whose MSPST32 outcome is this, such as Hung")
    args = parser.parse_args()
    if args.report:
        report(args.out)
    elif args.recheck:
        recheck(args.out, args.timeout)
    elif args.rerun:
        rerun(args)
    elif args.copies:
        campaign(args)
    else:
        parser.error("give the number of copies, or --report")


if __name__ == "__main__":
    main()
