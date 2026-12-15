# Outlook 97 samples

`generate.py` makes the PSTs in `Tests/PstReaderTests/Resources/outlook97`, one feature each, with Outlook 97's own Personal Folders provider: `MSPST32.DLL` 5.0.1457.3 from the Outlook 97 CD. It runs headless under WindowsHarness, through Windows Messaging's own `MAPI32.DLL`. `Outlook97Tests.swift` checks that PstReader reads back exactly what each recipe wrote.

## Running it

It needs:
- the WindowsHarness repository next to this one, set up as its README says, or `HARNESS` pointing at it;
- the Outlook 97 CD image, at `~/Downloads/microsoft-outlook-97.iso` or wherever `OUTLOOK97_ISO` points.

```bash
../../../WindowsHarness/.venv/bin/python -I generate.py
```

```bash
../../../WindowsHarness/.venv/bin/python -I generate.py attachments password
```

It also writes what MSPST32 reports about each object to `mapi/`: `<recipe>.<NID>.mspst32.json` for each message, with its recipients, attachments and embedded messages, and `<recipe>.folders.mspst32.json` for the message store and its folders, each as `IMAPIProp::GetProps` with no tags gives them. `Outlook97MapiTests.swift` checks that PstReader gives the same. Three recipes save only some of their messages: `many_messages` 3, and `huge_attachment` and `zero_row_size` none.

With `MSGREADER` pointing at a MsgReader checkout, it also saves each of those messages as a .msg file, with Outlook 97's own MAPI as Save As does (`OpenIMsgOnIStg`, then `CopyTo`), into that checkout's `Tests/MsgReaderTests/Resources/outlook97`, with what IMsg reports about it (`<recipe>.<NID>.imsg.json`), for MsgReader to check the same way:

```bash
MSGREADER=../../../MsgReader ../../../WindowsHarness/.venv/bin/python -I generate.py
```

Saving a message changes the PST MSPST32 writes, so each recipe is run again to save its messages: the same recipe makes the same NIDs. The .msg files' storage times are fixed at 1 January 1997, so they're the same bytes each time too.

The first command makes every sample, in under a minute; the second makes only the recipes named. The same recipe always makes the same bytes. `manifest.json` records each file's recipe, size and SHA-256.

## The samples

| File | What it has |
|---|---|
| `empty` | The store as MSPST32 makes it, with its default compressible encryption |
| `encryption_none`, `_compressible`, `_high` | The same folder and message under each `bCryptMethod` |
| `folders` | Six levels of folders, a folder with 40 subfolders, and calendar, contact and task folders |
| `property_types` | Every property type an ANSI PST holds, multi-valued ones included |
| `value_sizes` | Values either side of the heap's 3,580-byte limit, and bodies big enough for a data tree |
| `huge_attachment` | A 17,000,000-byte attachment, whose data tree has an XXBLOCK |
| `many_messages` | 600 messages in one folder |
| `recipients` | To, Cc and Bcc recipients |
| `attachments` | Attachments by value, and an embedded message inside another |
| `named_properties` | Named properties by number and by name, in two property sets |
| `deleted` | Deleted messages and a deleted folder |
| `deleted_details` | Deleted messages with their own bodies, recipients and attachments, and a message changed after it was saved; `CarvingTests` recovers what survives |
| `password` | Protected with the password `café` |
| `zero_row_size` | Not written by MSPST32: `attachments` with one byte changed, so that a table's row size is 0, which crashes MSPST32 ([OutlookBugs.md](../../OutlookBugs.md)) |

## What MSPST32 showed

- **No Unicode strings.** Outlook 97's PSTs are ANSI only: `SetProps` refuses `PT_UNICODE` values with `MAPI_E_BAD_CHARWIDTH`.
- **The password's CRC is of its ANSI bytes, as typed.** `café` is stored as the CRC of `63 61 66 E9`, its Windows-1252 bytes, with no change of case.
- **Provider IDs are off limits.** Properties `0x6600`–`0x67FF` are the provider's own: `SetProps` refuses them with `E_ACCESSDENIED`.
- **`DeleteFolder` takes no flags.** `DEL_MESSAGES` and `DEL_FOLDERS` are refused as unknown, so a folder is emptied before it's deleted.
- **Configuration properties:** `PR_PST_ENCRYPTION` (`0x67020003`: `0x80000000` none, `0x40000000` compressible, `0x20000000` high) is honoured when the file is made. A password (`PR_PST_PW_SZ_NEW`, `0x6704001E`) given then is set too, but logging on then needs it, and MSPST32 asks for it in a dialog. So `generate.py` fills the store first, logs off, and sets the password by configuring the service again, with the old password (empty) in `PR_PST_PW_SZ_OLD` (`0x6703001E`), as Change Password does.

## The Inbox Repair Tool

`scanpst.py` runs Outlook 97's Inbox Repair Tool, `SCANPST.EXE` 5.0.1457.3 from the CD's `Office/WMS/WinNT`, the same way. It has its own PST code, not MSPST32's. The script drives its dialogs as a user would: it enters the file's path, presses Start, reads the report and, if asked, presses Repair. A scan takes about half a second.

```bash
../../../WindowsHarness/.venv/bin/python -I scanpst.py scan ../../Tests/PstReaderTests/Resources/outlook97/outlook97_zero_row_size.pst
```

`compare` makes damaged copies of each sample, each with one byte of a block or B-tree page changed and its CRC recomputed, and records what the Inbox Repair Tool and `pstinspect` find in each. `summary` counts them. The copies aren't kept: `copy` makes any one of them again from its seed file and index.

```bash
swift build -c release
../../../WindowsHarness/.venv/bin/python -I scanpst.py compare ../../.build/release/pstinspect ../../Tests/PstReaderTests/Resources/outlook97 /tmp/scanpst --per-seed 150
../../../WindowsHarness/.venv/bin/python -I scanpst.py summary /tmp/scanpst
```

What it showed is in the README's [Checking a file](../../README.md#checking-a-file), and its crash in [OutlookBugs.md](../../OutlookBugs.md). It also showed that:

- **Its report has three outcomes**: no errors; "only minor inconsistencies", which it logs nothing for and leaves repair optional; and errors. Changing a recipient's name, so that a message's `PR_DISPLAY_TO` no longer matches it, is minor.
- **It writes a log beside the file** (`<name>.LOG`), listing each problem with `!!` and each repair with `??`. Its check messages are in the program as strings: about 200 of them, from the header's CRC to the receive folder table's message classes.
