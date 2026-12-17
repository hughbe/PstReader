# How Outlook 97's, 98's and 2000's MSPST32 differ

This compares the Personal Folders provider, `MSPST32.DLL`, from the Outlook 97, 98 and 2000 CDs, in three ways: as files, by what each reads from the samples it wrote, and by what each does with the same damaged files. Two scripts in [`Tools/Outlook`](Tools/Outlook/README.md#comparing-the-versions) check what this document says: `dlls.py` checks the differences between the files, and `versions.py` checks what each version does with each damaged file below.

| Version | `MSPST32.DLL` | Linked | Linker | Size of code |
|---|---|---|---|---|
| Outlook 97 | 5.0.1457.3 | 20 February 1997 | 4.20 | 522,240 bytes |
| Outlook 98 | 5.5.2175.1 | 8 March 1998 | 5.0 | 518,144 bytes |
| Outlook 2000 | 5.5.2817.0 | 13 March 1999 | 5.0 | 522,752 bytes |

The three export the same eight functions. Outlook 97's was linked with version 4.20 of Microsoft's linker, and 98's and 2000's with version 5.0. Their code was compared function by function in Ghidra's disassembly, matching functions by their instructions, strings, constants and calls. Of Outlook 97's 1,785 functions, 60 have the same instructions in Outlook 98, and of Outlook 98's 1,724, 659 have the same instructions in Outlook 2000. Code built with another version of the compiler or linker has other instructions even when it does the same thing, so this document lists what each version does differently, and the differences in what each imports and contains.

## Valid files

The three write the same format. Outlook 98's provider writes the same blocks and nodes as Outlook 97's, some at other offsets, and Outlook 2000's writes the same bytes as Outlook 98's, apart from times and the password sample's token after the header ([Tools/Outlook/README.md](Tools/Outlook/README.md)).

They also read valid files the same way. For every object in the 14 samples each version wrote, the three report the same properties with the same values, apart from the times at which the samples were made. `OutlookMapiTests.testEveryVersionsMspst32ReadsItsSamplesAlike` checks this. The behaviour listed in [What MSPST32 showed](Tools/Outlook/README.md#what-mspst32-showed), such as refusing `PT_UNICODE` values, is the same in all three.

## Damaged files

The differential fuzzer (`Tools/Outlook/fuzz.py`) was run with each version on 4,000 damaged copies of that version's samples and of four files other programs wrote, all with the same seed. 3,995 of the copies had the same damage in all three versions. MSPST32's outcome differed between Outlook 97 and 98 for 23 of them, and between Outlook 98 and 2000 for 32:

- In the 23 copies where Outlook 97 and 98 differ, and in 23 of the 32 where Outlook 98 and 2000 differ, each version crashed in the same code at a different address ([OutlookBugs.md](OutlookBugs.md) has a table of these addresses).
- In 4, Outlook 2000 crashed on a property of an undefined type, which Outlook 98 read.
- In 2, Outlook 2000 opened a file whose search activity list couldn't be read, which Outlook 98 refused.
- In 2, Outlook 2000 lost folders that Outlook 98 read, from a table whose rows' cell existence block is past the end of the row. This isn't a change in the code: each version reads bits from outside the row there.
- In 1, the script that records MSPST32's reading failed with Outlook 98. Run again, the three versions read that copy the same way.

Comparing what each version read from the same copy found one more difference, in the store's `PidTagStoreState`. Each difference is described below. Making each one again on its own, with one change to a sample, found the same outcomes, and showed that Outlook 97 does the same as Outlook 98 in each except the undefined type and the cell existence block.

### The search activity list

The search activity list (NID `0x201`, [MS-PST] 2.4.1) lists a file's search folders. In the files Outlook 97, 98 and 2000 write, it has no data block. Outlook 97 and 98 read it when they log on, and refuse the file if they can't: `ConfigureMsgService` fails with `MAPI_E_EXTENDED_ERROR` (`0x80040119`) when its data block isn't in the BBT, and with `MAPI_E_CORRUPT_STORE` (`0x80040600`) when the BBT gives an offset that doesn't hold the block. Outlook 2000 opens such a file and reads the rest of it. With a data block that holds a property context, Outlook 97 and 98 refuse the file too; with one that holds a hierarchy table, all three open it.

PstReader doesn't read the search activity list to open a file, so it opens these files, as Outlook 2000 does. `FileCheck` reports a missing block. `StructureDamageTests.testSearchActivityListWithoutItsBlockOpens` checks this, and `versions.py`'s `search_activity_list_missing` and `search_activity_list_unreadable` check each version.

### PidTagStoreState when the search folders can't be read

MSPST32 gives the store's `PidTagStoreState` as 0 for the samples Outlook writes, whose search activity list is empty, and as `STORE_HAS_SEARCHES` (`0x01000000`, [MS-OXCSTOR] 2.2.1.5.2) for `hughbe/Personal Folders.pst`, whose list names two search folders. Those folders' contents tables share one table context (NIDs `0x2230` and `0x80030`). With that table's `hnidRows` naming a subnode it doesn't have, neither folder's contents can be read. Outlook 97 and 98 then give `PidTagStoreState` as 0, and Outlook 2000 gives `STORE_HAS_SEARCHES`, as for the undamaged file.

PstReader gives `STORE_HAS_SEARCHES` whenever the file has a search activity list ([MS-PST] 2.5.2.1), so it gives it for this file, as Outlook 2000 does. For the samples Outlook writes, it differs from all three versions (`OutlookMapiTests.differsOnPurpose`). `StructureDamageTests.testStoreHasSearchesWhenItsSearchFoldersCannotBeRead` checks this, and `versions.py`'s `search_folder_tables` checks each version.

### A property of an undefined type

MSPST32 looks up a property's type in a table without checking that the type is one the table covers ([OutlookBugs.md](OutlookBugs.md#a-property-of-an-undefined-type-is-looked-up-past-the-end-of-mspst32s-type-table)). Each version does something different with Deleted Items' comment stored with the type `0xFFFF`:

- Outlook 97's `GetProps` returns the property as `0x3004CFFF`, its type without `MV_FLAG` and `MV_INSTANCE`, with the value `44 65 00 00 00 00 00 00`.
- Outlook 98's returns it as `0x3004FFFF`, with the value `00 00 00 00 00 00 00 00`.
- Outlook 2000's table is at a different place in its image, so a type of `0xCF80` or more, without those bits, is looked up past the end of the image, and MSPST32 crashes.

PstReader leaves the property out and `FileCheck` reports its type. `StructureDamageTests.testUndefinedPropertyTypeIsLeftOut` checks this, and `versions.py`'s `undefined_type` checks each version.

### A row's cell existence block past the end of the row

No version checks that a table's `rgib[TCI_1b]`, where each row's cell existence block starts, is inside the row, so each reads the bits from whatever is past it ([OutlookBugs.md](OutlookBugs.md#a-rows-cell-existence-block-past-the-end-of-the-row-is-read-from-outside-the-row)). What they find there differs between versions: with Top of Personal Folders' hierarchy table changed this way, Outlook 97 and 98 list its folders for some values and Outlook 2000 for others. PstReader reports the table as damaged. `StructureDamageTests.testCellExistenceBlockPastTheRowIsAnError` checks this, and `versions.py`'s `cell_existence_block_42`, `_52` and `_256` check each version.

### Crashes at different addresses

The crashes in [OutlookBugs.md](OutlookBugs.md) are in the same code in each version, at different offsets. `versions.py`'s `zero_row_size`, `string_column_cb_data` and `root_folder_properties` check the offset of each in each version.

## Changes that don't change how files are read

These differences are in the imports, strings and property tags of each version's `MSPST32.DLL`, and `dlls.py` checks each of them. None of them changes what MSPST32 reads from the samples or from the damaged files above.

Outlook 98, compared with Outlook 97:

- Outlook 97 imports Windows' heap functions, such as `HeapCreate` and `HeapAlloc`. Outlook 98 doesn't. It has their names as strings, with `KERNEL32.DLL`, `EXCHMEM.DLL` and its `ExchMHeapCreate` and others, and the registry values `USEMHEAPMGR`, `MHEAPDLLNAME32` and `NumberOfHeaps`, and it imports the registry functions. So it looks its heap functions up by name, in one of those DLLs.
- The Offline Folders service is called "Microsoft Outlook Offline Folders" instead of "Microsoft Exchange Offline Folders", and a new offline folders file `outlook.ost` instead of `exchange.ost`.
- It imports `SHGetSpecialFolderLocation`, `SHGetPathFromIDListA` and `CreateDirectoryA`, and has the strings "Application Data" and "Default User", the names of folders in a Windows user profile.
- It has an RTF font table entry for the Thai font Cordia New, `\fswiss\fcharset%lu Cordia New;`, and the registry key `Software\Microsoft\Windows Messaging Subsystem\Applications`.
- Its code has the property tags `0x66120002`, `0x661E000B`, `0x661F0014`, `0x66200003`, `0x66250102` and `0x7C040102`, which Outlook 97's doesn't, and doesn't have `0x0E070002`, which Outlook 97's does.

Outlook 2000, compared with Outlook 98:

- It imports MAPI's functions, by ordinal, from `MSMAPI32.DLL` instead of `MAPI32.DLL`.
- It drops those Shell functions and the "Application Data" and "Default User" strings. Instead, it has the strings `msmapi32.dll` and `GetUserDefaultStoragePath`, the name of a function `MSMAPI32.DLL` exports, and imports `GetModuleHandleA`.
- It creates its dialogs from its resources, with `CreateDialogParamA` and `DialogBoxParamA`. Outlook 98 creates them from templates it converts with GAPI32's `LpConvLockDlg`, and has CTL3D's function names (`Ctl3dRegister` and others, in `ctl3d32`), the GDI brush functions, `GetSysColor` and the Windows hook functions (`SetWindowsHookExA` and others), which Outlook 2000 doesn't.
- It has the string `PSTDisconnectDelay`, and the registry keys `Software\Microsoft\Office\8.0\Outlook\PST` and `Software\Microsoft\Office\9.0\Outlook\PST`.
- It imports `GetSystemDefaultLCID` and `GetSystemDefaultLangID`, and no longer imports `GetVersionExA` or `GetCurrentThreadId`.
- Its code has the property tags `0x66260102` and `0x7C070102`, which Outlook 98's doesn't.

The Inbox Repair Tool doesn't use MSPST32. Outlook 2000's CD has the same `SCANPST.EXE`, 5.5.2174.0, as Outlook 98's ([OutlookBugs.md](OutlookBugs.md#the-inbox-repair-tool-a-subnode-block-with-too-many-entries-crashes-it)).
