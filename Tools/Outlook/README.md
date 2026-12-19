# Outlook samples

`generate.py` makes the PSTs in `Tests/PstReaderTests/Resources/outlook97`, `outlook98`, `outlook2000`, `outlook2002`, `outlook2003`, `outlook2003unicode`, `outlook2007`, `outlook2007unicode`, `outlook2010` and `outlook2010unicode`, one feature each, with each Outlook version's own Personal Folders provider. It runs headless under WindowsHarness, on a machine with only that version's MAPI installed, through its own `MAPI32.DLL`. From Outlook 2000 on, `MAPI32.DLL` loads MAPI from `MSMAPI32.DLL`, in the folder the registry gives as the mail client's, and for Outlook 2007 and 2010 from `OLMAPI32.DLL`. `OutlookTests.swift` checks that PstReader reads back exactly what each recipe wrote.

| Version | `MSPST32.DLL` | `MAPI32.DLL` and `SCANPST.EXE` | From the CD |
|---|---|---|---|
| Outlook 97 | 5.0.1457.3 | 5.0.1457.3 | `Office/WMS/WinNT` |
| Outlook 98 | 5.5.2175.1 | 5.5.2174.0 | the cabinets in `EN/OL98/MPINT.CAB`, `MPINT_2S.CAB` and `MPINT_3S.CAB` |
| Outlook 2000 | 5.5.2817.0 | `MSMAPI32.DLL` 5.5.2814.0, `SCANPST.EXE` 5.5.2174.0 | `PFILES/COMMON/SYSTEM/MAPI/1033` and its `NT` folder, of the English CD |
| Outlook 2002 | 10.0.2623 | `MSMAPI32.DLL` 10.0.2625, `SCANPST.EXE` 5.5.2174.0 | `OFFICE1.CAB` of the Office XP CD, and `FILES/OSP/1033/OSP1.CAB` for the C run-time |
| Outlook 2003 | 11.0.5604 | `MSMAPI32.DLL` 11.0.5601, `SCANPST.EXE` 11.0.5510 | `L2561403.CAB` of the Office 2003 DVD, `O1561403.CAB` for `MSO.DLL`, and the SQL Server desktop engine's merge module for the C run-time |
| Outlook 2007 | 12.0.4518.1014 | `OLMAPI32.DLL` and `SCANPST.EXE` 12.0.4518.1014 | `Ultimater.WW/UltrWW.cab` of the Office 2007 DVD, `Outlook.en-us/OutlkLR.cab` for the English `MSMAPI32.DLL` and `MAPIR.DLL`, and `Office.en-us/msvcr80.dll` for the C run-time |
| Outlook 2010 | 14.0.4760.1000 | `OLMAPI32.DLL` and `SCANPST.EXE` 14.0.4760.1000 | `ProPlus.WW/ProPsWW.cab` and `ProPsWW2.cab` of the Office 2010 DVD, `Outlook.en-us/OutlkLR.cab` for the English `MSMAPI32.DLL` and `MAPIR.DLL`, and `Office.en-us/OfficeLR.cab` for `MSO.DLL`'s English resources |

Outlook 98's provider writes the same blocks and nodes as Outlook 97's, and reports the same properties. Some blocks are at other offsets, and the creation and modification times differ. Outlook 2000's writes the same bytes as Outlook 98's, except for the creation and modification times and the password sample's token after the header. Outlook 2002's writes the same nodes as Outlook 2000's, some of their blocks at other offsets, and differs from it in the times and in two table rows' row versions ([OutlookVersions.md](../../OutlookVersions.md#valid-files)). Its `MSPST32.DLL` needs Office's `MSO.DLL` 10.0, from `OFFICE1.CAB`, which is installed with it.

Outlook 2003's provider writes the same nodes as Outlook 2002's, and four more for a search folder, Content.Filter, which it adds to every file it opens. It numbers nodes, named properties and recipient rows differently, and it makes every file at least 271,360 bytes, as far as the first allocation map reaches. It is the first to write Unicode PSTs: `--unicode` makes the `outlook2003unicode` samples ([OutlookVersions.md](../../OutlookVersions.md#valid-files)). Its MAPI loads Outlook's `RTFHTML.DLL` to save a message as a .msg file, and Outlook 2002's and 2003's MAPI use Internet Explorer's MLang and MIME library. Internet Explorer 5.01's come from the Office XP CD.

Outlook 2007's provider writes the same nodes as Outlook 2003's, and nine more, among them a second search folder, All Messages, with a row for every message ([OutlookVersions.md](../../OutlookVersions.md#valid-files)). It numbers folders differently. Its `MAPI32.DLL` is Outlook 2003's, which loads the mail client's MAPI: the Office 2007 DVD has none, as Windows XP has one, and it uses Internet Explorer 5.01's files as Outlook 2003 does. MSPST32 adds messages to All Messages in MAPI's idle routines, so before closing each file `generate.py` runs the message loop, as Outlook would, for ten minutes of the emulated machine's time. Office 2007 needs Windows XP SP2, so the machine reports itself as that. `--outlook 2007 --unicode` makes the `outlook2007unicode` samples.

Outlook 2010's provider writes the same nodes as Outlook 2007's, except All Messages, and two more internal nodes. It names the IPM subtree "Top of Outlook data file". Its MAPI needs Office's shared library, `MSO.DLL`, with its resources and culture data, and Office 2010 needs Windows XP SP3, so the machine reports itself as that. Its `MSPST32.DLL` hashes with CryptoAPI, which WindowsHarness answers as the Microsoft Base Cryptographic Provider does. `--outlook 2010 --unicode` makes the `outlook2010unicode` samples.

## Running it

It needs:
- the WindowsHarness repository next to this one, set up as its README says, or `HARNESS` pointing at it;
- the version's CD image: for Outlook 97, wherever `OUTLOOK97_ISO` points (WindowsHarness's `binary.py` has a default); for Outlook 98, wherever `OUTLOOK98_ISO` points, or `OUTLOOK98.ISO` in WindowsHarness's cache; for Outlook 2000, wherever `OUTLOOK2000_ISO` points, or `OUTLOOK2000.ISO` in WindowsHarness's cache; for Outlook 2002, the Office XP CD, wherever `OUTLOOK2002_ISO` points, or `OUTLOOK2002.ISO` in WindowsHarness's cache; for Outlook 2003, the Office 2003 DVD, wherever `OUTLOOK2003_ISO` points, or `OUTLOOK2003.ISO` in WindowsHarness's cache, and the Office XP CD as well, for Internet Explorer's files; for Outlook 2007, the Office 2007 DVD, wherever `OUTLOOK2007_ISO` points, or `OUTLOOK2007.ISO` in WindowsHarness's cache, and the Office 2003 DVD and Office XP CD as well; for Outlook 2010, the Office 2010 DVD, wherever `OUTLOOK2010_ISO` points, or `OUTLOOK2010.ISO` in WindowsHarness's cache, and the Office 2003 DVD and Office XP CD as well. Outlook 98's, 2002's, 2003's, 2007's and 2010's files are in cabinets, which need `cabextract`. Outlook 2000's and 2002's images can also be raw ones, with 2,448- or 2,352-byte sectors, as an `.mdf` file is.

```bash
../../../WindowsHarness/.venv/bin/python -I generate.py
```

```bash
../../../WindowsHarness/.venv/bin/python -I generate.py --outlook 98 attachments password
```

The first command makes every Outlook 97 sample, in under a minute; the second makes only the Outlook 98 recipes named. `--outlook 2003 --unicode`, `--outlook 2007 --unicode` and `--outlook 2010 --unicode` make the Unicode samples. On the same machine, the same recipe always makes the same bytes. `outlook<version>_manifest.json` records each file's recipe, size and SHA-256.

It also writes what MSPST32 reports about each object to `mapi/`: `outlook<version>_<recipe>.<NID>.mspst32.json` for each message, with its recipients, attachments and embedded messages, and `outlook<version>_<recipe>.folders.mspst32.json` for the message store and its folders, each as `IMAPIProp::GetProps` with no tags gives them. `OutlookMapiTests.swift` checks that PstReader gives the same. Three recipes save only some of their messages: `many_messages` 3, and `huge_attachment` and `zero_row_size` none.

With `MSGREADER` pointing at a MsgReader checkout, it also saves each of those messages as a .msg file, with the same version's MAPI as Save As does (`OpenIMsgOnIStg`, then `CopyTo`), into that checkout's `Tests/MsgReaderTests/Resources/outlook<version>`, with what IMsg reports about it (`<recipe>.<NID>.imsg.json`), for MsgReader to check the same way:

```bash
MSGREADER=../../../MsgReader ../../../WindowsHarness/.venv/bin/python -I generate.py
```

Saving a message changes the PST MSPST32 writes, so each recipe is run again to save its messages: the same recipe makes the same NIDs. The .msg files' storage times are fixed at 1 January 1997, so they're the same bytes each time too.

## The samples

| File | What it has |
|---|---|
| `empty` | The store as MSPST32 makes it, with its default compressible encryption |
| `encryption_none`, `_compressible`, `_high` | The same folder and message under each `bCryptMethod` |
| `folders` | Six levels of folders, a folder with 40 subfolders, and calendar, contact and task folders |
| `property_types` | Every property type an ANSI PST holds, multi-valued ones included |
| `value_sizes` | Values either side of the heap's 3,580-byte limit, and bodies big enough for a data tree |
| `unicode_values` | A subject and body set as `PT_UNICODE`, which Outlook 2002's to 2010's MSPST32 store as `PT_STRING8` in an ANSI file, and Outlook 2003's to 2010's as they are in a Unicode file. Outlook 2002 to 2010 only: the others refuse them |
| `huge_attachment` | A 17,000,000-byte attachment, whose data tree has an XXBLOCK. Outlook 97's only: Outlook 98's has the same blocks and nodes |
| `many_messages` | 600 messages in one folder |
| `recipients` | To, Cc and Bcc recipients |
| `attachments` | Attachments by value, and an embedded message inside another |
| `named_properties` | Named properties by number and by name, in two property sets |
| `deleted` | Deleted messages and a deleted folder |
| `deleted_details` | Deleted messages with their own bodies, recipients and attachments, and a message changed after it was saved; `CarvingTests` recovers what survives |
| `password` | Protected with the password `café` |
| `zero_row_size` | Not written by MSPST32: `attachments` with one byte changed, so that a table's row size is 0, which crashes MSPST32 ([OutlookBugs.md](../../OutlookBugs.md)) |

The `password` samples have a 16-byte token after the header, and the bytes in it depend on the machine that made them ([SpecDifferences.md](../../SpecDifferences.md#a-token-after-the-header)).

## What MSPST32 showed

Outlook 97's to 2010's providers behave the same way in each of these, except the first and the last:

- Outlook 97 to 2002 write only ANSI PSTs. Outlook 97's, 98's and 2000's `SetProps` refuses `PT_UNICODE` values with `MAPI_E_BAD_CHARWIDTH`. Outlook 2002's to 2010's accept them, and in an ANSI file store them as `PT_STRING8` in the system's code page. A character the code page doesn't have becomes a similar one where Windows has one, and otherwise a question mark (the `unicode_values` sample). Outlook 2003 to 2010 write a Unicode PST when `PR_PST_ENCRYPTION` has the bit `0x10000000` as well as the encryption, which is what MAPISVC.INF's Unicode Personal Folders service (`MSUPST MS`) adds.
- The password's CRC is of its ANSI bytes, as typed: `café` is stored as the CRC of `63 61 66 E9`, its Windows-1252 bytes, with no change of case.
- Properties `0x6600`–`0x67FF` are the provider's own: `SetProps` refuses them with `E_ACCESSDENIED`.
- `DeleteFolder` refuses `DEL_MESSAGES` as an unknown flag (`MAPI_E_UNKNOWN_FLAGS`), so a folder is emptied before it's deleted.
- `PR_PST_ENCRYPTION` (`0x67020003`: `0x80000000` none, `0x40000000` compressible, `0x20000000` high) is honoured when the file is made. A password (`PR_PST_PW_SZ_NEW`, `0x6704001E`) given then is set too, but logging on then needs it, and MSPST32 asks for it in a dialog. So `generate.py` fills the store first, logs off, and sets the password by configuring the service again, with the old password (empty) in `PR_PST_PW_SZ_OLD` (`0x6703001E`), as Change Password does.
- While a file is open, its header's `dwReserved1` and `dwReserved2` say so ([SpecDifferences.md](../../SpecDifferences.md)). Outlook 2003's leaves them set if a client still holds the store, or a folder, message or table opened from it, when MAPI shuts down, so `generate.py` releases each of those first.

## Damaged copies

`fuzz.py` makes damaged copies of a version's samples, or another set that `--samples` names, such as `2003unicode`, and of four ANSI files other programs wrote, each with one to three fields of a real structure changed and its CRCs and signatures made right again (`pstlayout.py`). For each copy it records what that version's MSPST32 did compared with the undamaged file, whether FileCheck found a problem the undamaged file doesn't have, and how PstReader's reading differs from MSPST32's (`pstdiff.py`). MSPST32 runs in a copy of one emulated machine, forked for each file. The same `--seed` makes the same copies, so the versions can be compared.

```bash
(cd ../../Benchmarks && swift build -c release -Xswiftc -enable-testing)
../../../WindowsHarness/.venv/bin/python -I fuzz.py /tmp/fuzz98 4000 --outlook 98
../../../WindowsHarness/.venv/bin/python -I fuzz.py /tmp/fuzz98 --report
```

A copy takes about a second with 10 processes. `findings/` keeps up to three copies of each kind of difference, with both readings. After a change to FileCheck, `--recheck` makes each copy again from the log and runs only FileCheck on it, which takes a few minutes.

## The Inbox Repair Tool

`scanpst.py` runs a version's Inbox Repair Tool, `SCANPST.EXE`, the same way. It has its own PST code, not MSPST32's. The script drives its dialogs as a user would: it enters the file's path, presses Start, reads the report and, if asked, presses Repair. Each version's tool has the same dialogs. A scan takes about half a second.

```bash
../../../WindowsHarness/.venv/bin/python -I scanpst.py --outlook 98 scan ../../Tests/PstReaderTests/Resources/outlook98/outlook98_zero_row_size.pst
```

`compare` makes damaged copies of each sample, each with one byte of a block or B-tree page changed and its CRC recomputed, and records what the Inbox Repair Tool and `pstinspect` find in each. `summary` counts them. The copies aren't kept: `copy` makes any one of them again from its seed file and index. After a change to PstReader, `recheck` makes the copies again and runs the new `pstinspect` on them, keeping the Inbox Repair Tool's results.

```bash
swift build -c release
../../../WindowsHarness/.venv/bin/python -I scanpst.py --outlook 98 compare ../../.build/release/pstinspect ../../Tests/PstReaderTests/Resources/outlook98 /tmp/scanpst98 --per-seed 150
../../../WindowsHarness/.venv/bin/python -I scanpst.py summary /tmp/scanpst98
```

What it showed is in the README's [Checking a file](../../README.md#checking-a-file), and its crash in [OutlookBugs.md](../../OutlookBugs.md). It also showed that:

- Its report has three outcomes: no errors; "only minor inconsistencies", which it logs nothing for and leaves repair optional; and errors. Changing a recipient's name, so that a message's `PR_DISPLAY_TO` no longer matches it, is minor.
- It writes a log beside the file (`<name>.LOG`), listing each problem with `!!` and each repair with `??`. Its check messages are in the program as strings: about 200 of them, from the header's CRC to the receive folder table's message classes. Outlook 98's, 2000's and 2002's CDs have the same program, 5.5.2174.0. Outlook 2003's DVD has a new program, `SCANPST.EXE` 11.0.5510, which repairs ANSI files with `SCNPST32.DLL` and Unicode files with `SCNPST64.DLL`, and uses Outlook 2003's MAPI. `scanpst.py --outlook 2003` runs it. It finds errors in every file Outlook 2003's MSPST32 writes ([OutlookVersions.md](../../OutlookVersions.md#valid-files)), so `compare` scans each seed first and counts only what a damaged copy adds. Outlook 2007's DVD has `SCANPST.EXE` 12.0.4518.1014, with the same two DLLs, and `scanpst.py --outlook 2007` runs it. It finds no errors in Outlook 2007's samples, and errors in every file Outlook 97 to 2003 write. Outlook 2010's DVD has `SCANPST.EXE` 14.0.4760.1000, with the same two DLLs, and `scanpst.py --outlook 2010` runs it. It reports only minor inconsistencies in Outlook 2010's samples, and errors in every file Outlook 97 to 2007 write, so `compare` counts a copy as one it found something in only when its report is worse than its seed's or its log has a line its seed's doesn't. Its worker thread reads the file and queues an asynchronous procedure call back to the thread that asked, which waits in an alertable `SleepEx`, so WindowsHarness runs asynchronous procedure calls as Windows does.

## Comparing the versions

[OutlookVersions.md](../../OutlookVersions.md) describes how Outlook 97's to 2010's `MSPST32.DLL` differ, and two scripts check what it says. They need WindowsHarness and all seven CD and DVD images, as `generate.py` does.

`dlls.py` compares the seven files: each one's build, the functions it exports and imports, and the strings and property tags it has. It exits with 1 if any of these differs from what the document says.

```bash
../../../WindowsHarness/.venv/bin/python -I dlls.py
```

`versions.py` makes each damaged file the document describes, and those [OutlookBugs.md](../../OutlookBugs.md) and [SpecDifferences.md](../../SpecDifferences.md) describe for each version, with one change to a sample and its CRCs recomputed, and runs each version's MSPST32 on it, as `fuzz.py` does. It prints what each version did, as the call that refused the file, the place a crash happened, or how many folders it read, and exits with 1 if any differs from what the document says. `--outlook` picks the versions, `--only` picks cases by name, and `--keep DIR` keeps the files and MSPST32's readings.

```bash
../../../WindowsHarness/.venv/bin/python -I versions.py
```
