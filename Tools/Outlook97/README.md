# Outlook 97 samples

`generate.py` makes the PSTs in `Tests/PstReaderTests/Resources/outlook97`, one feature each, with Outlook 97's own Personal Folders provider: `MSPST32.DLL` 5.0.1457.3 from the Outlook 97 CD. It runs headless in the x86 emulator of the [OrgPlusChartReader](https://github.com/hughbe/OrgPlusChartReader) harness, through Windows Messaging's own `MAPI32.DLL` (the harness's `realmapi.py`). `Outlook97Tests.swift` checks that PstReader reads back exactly what each recipe wrote.

## Running it

It needs:
- the OrgPlusChartReader repository next to this one, with its harness set up (see `Harness/README.md`), or `HARNESS` pointing at the harness;
- the Outlook 97 CD image, at `~/Downloads/microsoft-outlook-97.iso` or wherever `OUTLOOK97_ISO` points.

```bash
../../../OrgPlusChartReader/Harness/.venv/bin/python -I generate.py
```

```bash
../../../OrgPlusChartReader/Harness/.venv/bin/python -I generate.py attachments password
```

The first command makes every sample, in about two minutes; the second makes only the recipes named. The same recipe always makes the same bytes. `manifest.json` records each file's recipe, size and SHA-256.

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
