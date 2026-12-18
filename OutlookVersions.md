# How Outlook 97's, 98's, 2000's, 2002's and 2003's MSPST32 differ

This compares the Personal Folders provider, `MSPST32.DLL`, from the Outlook 97, 98 and 2000 CDs, the Office XP CD, which has Outlook 2002, and the Office 2003 DVD, which has Outlook 2003, in three ways: as files, by what each reads from the samples it wrote, and by what each does with the same damaged files. Two scripts in [`Tools/Outlook`](Tools/Outlook/README.md#comparing-the-versions) check what this document says: `dlls.py` checks the differences between the files, and `versions.py` checks what each version does with each damaged file below.

| Version | `MSPST32.DLL` | Linked | Linker | Size of code |
|---|---|---|---|---|
| Outlook 97 | 5.0.1457.3 | 20 February 1997 | 4.20 | 522,240 bytes |
| Outlook 98 | 5.5.2175.1 | 8 March 1998 | 5.0 | 518,144 bytes |
| Outlook 2000 | 5.5.2817.0 | 13 March 1999 | 5.0 | 522,752 bytes |
| Outlook 2002 | 10.0.2623 | 24 February 2001 | 6.20 | 458,752 bytes |
| Outlook 2003 | 11.0.5604 | 6 August 2003 | 7.10 | 670,208 bytes |

The five export the same eight functions. Outlook 2002's also exports `DLLEntryPoint`, and Outlook 2003's exports `DllMain`, `PSTServiceEntry_Unicode`, `NSTServiceEntry`, `OTONNotifyNewMail` and `PSTCrashRecovery`. Outlook 97's was linked with version 4.20 of Microsoft's linker, 98's and 2000's with version 5.0, 2002's with version 6.20 and 2003's with version 7.10. Outlook 97's, 98's and 2000's code was compared function by function in Ghidra's disassembly, matching functions by their instructions, strings, constants and calls. Of Outlook 97's 1,785 functions, 60 have the same instructions in Outlook 98, and of Outlook 98's 1,724, 659 have the same instructions in Outlook 2000. Code built with another version of the compiler or linker has other instructions even when it does the same thing, so this document lists what each version does differently, and the differences in what each imports and contains. Outlook 2002's and 2003's were compared only in those two ways.

## Valid files

Outlook 97 to 2002 write the same format. Outlook 98's provider writes the same blocks and nodes as Outlook 97's, some at other offsets, and Outlook 2000's writes the same bytes as Outlook 98's, apart from times and the password sample's token after the header ([Tools/Outlook/README.md](Tools/Outlook/README.md)). Outlook 2002's writes the same nodes as Outlook 2000's, with blocks of the same sizes, some at other offsets. Their bytes differ only in times, and in the row version (`dwRowVer`, [MS-PST] 2.3.4.4.1) of two rows of a contents table in `many_messages`, which is one more in Outlook 2002's.

Outlook 97, 98 and 2000 also read valid files the same way. For every object in the 14 samples each version wrote, the three report the same properties with the same values, apart from the times at which the samples were made. Outlook 2002 reports the same, with two differences:

- Its `PidTagStoreSupportMask` has `STORE_ANSI_OK` (`0x00020000`) as well, on every object that has it: `0x237FD` instead of `0x37FD`. PstReader doesn't give this property, as it describes the session rather than the file.
- It lists `PidTagStoreProvider` on folders and on messages that aren't embedded, as well as on the message store, with the same value. PstReader lists it on the same objects.

Outlook 2003's provider writes the same format in an ANSI file, and the same nodes as Outlook 2002's, with four more for a search folder named Content.Filter. It adds the folder under the root folder of every file it opens: the folder itself (`0x2223`), its search update queue (`0x2226`), its search criteria object (`0x2227`) and its contents table (`0x2230`). Its contents tables have one more column, `PidTagItemTemporaryFlags` (`0x10970003`). It numbers nodes, named properties and recipient rows differently, and makes every file at least 271,360 bytes long, the end of the range that the first allocation map covers. It writes a Unicode file, with the same nodes, when the encryption level it's given has the bit `0x10000000` as well (`generate.py --unicode`).

Outlook 2003's MSPST32 reads the samples as Outlook 2002's does, with these differences:

- Its `PidTagStoreSupportMask` has `STORE_RTF_OK` (`0x00000800`) and `STORE_HTML_OK` (`0x00010000`) as well: `0x33FFD` in an ANSI file. In a Unicode file it has `STORE_UNICODE_OK` (`0x00040000`) instead of `STORE_ANSI_OK`: `0x53FFD`. It gives `PidTagStoreUnicodeMask` (`0x340F`) too, with the same value.
- A message's `PidTagAccess` is 7 rather than 3: it adds `MAPI_ACCESS_DELETE`.
- It lists `PidTagRtfInSync` on every message. It never stores the property, ignores a stored value, and gives true if the message has an RTF body or no body at all, and false otherwise. When a message is saved, it makes the other body forms from the one it was given, so a message saved with RTF gets a plain text body too.
- Asked for every property of a message that has only a plain text body, it gives `PidTagRtfCompressed` and `PidTagHtml` as `MAPI_E_NOT_FOUND` errors.
- It writes `PidTagPstLrNoRestrictions` (`0x6633`) to the message store and hides it, as it hides the password.

PstReader gives `PidTagRtfInSync` as Outlook 2003 does, except that it gives a stored value as stored, as the earlier versions do. The other differences describe the session, and PstReader doesn't give them. `OutlookMapiTests.testEveryVersionsMspst32ReadsItsSamplesAlike` checks all of this, apart from the numbering and the session's properties.

Outlook 2003's Inbox Repair Tool finds errors in every file that Outlook 2003's MSPST32 writes. The root folder's hierarchy table has a row for Content.Filter with no values except its row ID and row version, and the search domain object (`0x261`) has no data. The tool fills in the row from the folder's properties and deletes the node. A Unicode file in the test resources that Outlook wrote, `DFRWS2009-Outlook-Email.pst`, has the same row and gets the same two findings. The tool also finds errors in every file Outlook 97 to 2002 write, because their contents tables don't have the `0x1097` column. PstReader's check, which follows MSPST32, finds nothing wrong in any of these files.

The behaviour listed in [What MSPST32 showed](Tools/Outlook/README.md#what-mspst32-showed) is the same in all five, except that Outlook 2002's and 2003's accept `PT_UNICODE` values, which the others refuse. In an ANSI file, Outlook 2002 and 2003 store them as `PT_STRING8`, in the system's code page. A character the code page doesn't have becomes a similar one where Windows has one, and otherwise a question mark: "Body Ω" becomes "Body O". Their `unicode_values` samples have a subject and a body written this way, and `OutlookTests.testOutlook2002StoresUnicodeValuesAsAnsi` checks that PstReader reads them as each version stored them.

## Damaged files

The differential fuzzer (`Tools/Outlook/fuzz.py`) was run with each version on 4,000 damaged copies of that version's samples and of four files other programs wrote, all with the same seed. 3,995 of the copies had the same damage in all three versions. MSPST32's outcome differed between Outlook 97 and 98 for 23 of them, and between Outlook 98 and 2000 for 31:

- In the 23 copies where Outlook 97 and 98 differ, and in 23 of the 31 where Outlook 98 and 2000 differ, each version crashed in the same code at a different address ([OutlookBugs.md](OutlookBugs.md) has a table of these addresses).
- In 4, Outlook 2000 crashed on a property of an undefined type, which Outlook 98 read.
- In 2, Outlook 2000 opened a file whose search activity list couldn't be read, which Outlook 98 refused.
- In 2, Outlook 2000 lost folders that Outlook 98 read, from a table whose rows' cell existence block is past the end of the row. This isn't a change in the code: each version reads bits from outside the row there.

Outlook 2000's and 2002's MSPST32 were compared by running both on the same 4,000 damaged copies of Outlook 2002's samples and the four other files, with the same seed. They read 3,512 of them the same way, refused them in the same way or crashed in the same code. Of the other 488:

- In 449, Outlook 2002 crashed in `MSMAPI32.DLL` on a folder whose properties MSPST32 couldn't read ([OutlookBugs.md](OutlookBugs.md#asking-outlook-2002s-mapi-for-every-property-of-an-object-whose-properties-cant-be-read-crashes-it)). Outlook 2000 read 403 of them, with that folder's `GetProps` failing, refused 45, and crashed on 1 in its own `MSMAPI32.DLL`.
- In 27, Outlook 2002 gave none of an object's properties, because one of them had an undefined type, `PT_NULL` or `PT_ERROR`, or the property ID 0 or `0xFFFF` ([Asking for every property](#asking-for-every-property)).
- In 4, Outlook 2000 crashed on a property of an undefined type, which Outlook 2002 read.
- In 3, a property was retyped `PT_UNICODE` or `PT_MV_UNICODE` ([A Unicode string in an ANSI file](#a-unicode-string-in-an-ansi-file)).
- In 1, a message's `PidTagHtml` couldn't be read ([A value that can't be read](#a-value-that-cant-be-read)).
- In 2, an XBLOCK named a smaller block in place of one of its data blocks, and the two versions returned different memory in that block's place ([OutlookBugs.md](OutlookBugs.md#a-data-tree-with-a-large-lcbtotal-returns-memory-it-never-filled)).
- In 1, a contents table's column had an `ibData` past the end of the row, so each version read a different entry ID from memory outside the row, and couldn't open it.
- In 1, a string column's large `cbData` overflowed MSPST32's stack ([OutlookBugs.md](OutlookBugs.md#a-string-column-with-a-large-cbdata-overflows-mspst32s-stack)), and each version crashed at a different address.

Outlook 2002's and 2003's MSPST32 were compared the same way, on 4,000 damaged copies of Outlook 2003's ANSI samples and the four other files. They read 2,683 of them the same way, apart from the differences they have on the undamaged files, refused 676 with the same error and crashed on 395 in the same code. Of the other 246:

- In 105, the Name-to-ID-Map was damaged. Outlook 2003 refused 103 of them and crashed on 2, where Outlook 2002 read 100 and crashed on 3 ([The Name-to-ID-Map](#the-name-to-id-map)).
- In 56, a message had a value in a subnode that couldn't be read. Outlook 2002's `GetProps` gave none of the message's properties, and Outlook 2003's gave that value as `PT_ERROR` with the others ([A value that can't be read](#a-value-that-cant-be-read)).
- In 31, the Content.Filter search folder (`0x2223`) that Outlook 2003 adds to every file couldn't be read. Outlook 2003 opens that folder as it logs on, and refused these files. Outlook 2002 crashed asking for the folder's properties ([OutlookBugs.md](OutlookBugs.md#asking-outlook-2002s-mapi-for-every-property-of-an-object-whose-properties-cant-be-read-crashes-it)).
- In 25, an NBT or BBT entry or a block of another node that Outlook 2003 reads as it logs on, such as the outgoing queue table, was damaged. Outlook 2003 refused them, and Outlook 2002 read 16 and crashed on 9.
- In 10, both refused the file, with different errors, and in 3, Outlook 2003 opened a file that Outlook 2002 refused.
- In 10, both read the file, with other differences in values.
- In 6, both crashed, in different code.

PstReader opens a file whose Content.Filter folder can't be read, and gives the folder's `propertiesError`.

Comparing what each version read from the same copy found one more difference, in the store's `PidTagStoreState`. Each difference is described below. Making each one again on its own, with one change to a sample, found the same outcomes, and showed that Outlook 97 does the same as Outlook 98 in each except the undefined type and the cell existence block.

### The search activity list

The search activity list (NID `0x201`, [MS-PST] 2.4.1) lists a file's search folders. In the files Outlook 97, 98 and 2000 write, it has no data block. Outlook 97 and 98 read it when they log on, and refuse the file if they can't: `ConfigureMsgService` fails with `MAPI_E_EXTENDED_ERROR` (`0x80040119`) when its data block isn't in the BBT, and with `MAPI_E_CORRUPT_STORE` (`0x80040600`) when the BBT gives an offset that doesn't hold the block. Outlook 2000, 2002 and 2003 open such a file and read the rest of it. With a data block that holds a property context, Outlook 97 and 98 refuse the file too; with one that holds a hierarchy table, all five open it.

PstReader doesn't read the search activity list to open a file, so it opens these files, as Outlook 2000, 2002 and 2003 do. `FileCheck` reports a missing block. `StructureDamageTests.testSearchActivityListWithoutItsBlockOpens` checks this, and `versions.py`'s `search_activity_list_missing` and `search_activity_list_unreadable` check each version.

### The Name-to-ID-Map

Outlook 2003's MSPST32 reads the Name-to-ID-Map (NID `0x61`, [MS-PST] 2.4.7) as it logs on, and Outlook 97 to 2002 read it only when a client asks for a named property. Outlook 2003 refuses a file when:

- the map doesn't store PidTagNameidBucketCount (`0x0001`) as a PtypInteger32: `ConfigureMsgService` fails with `MAPI_E_NOT_FOUND` (`0x8004010F`);
- the bucket count isn't from 1 to `0x1000`: `ConfigureMsgService` fails with `MAPI_E_CORRUPT_STORE` (`0x80040600`). MS-PST says writers use 251, and every file in the test resources does;
- the map doesn't store its GUID, entry or string stream (`0x0002` to `0x0004`) as PtypBinary: `OpenMsgStore` fails with `MAPI_E_UNCONFIGURED` (`0x8004011C`);
- one of the three streams can't be read, or the map's heap or BTH is damaged: `ConfigureMsgService` fails with `MAPI_E_EXTENDED_ERROR` (`0x80040119`) or `MAPI_E_CORRUPT_STORE`.

It doesn't read the hash buckets (`0x1000` and up) as it logs on, so it opens a file with a damaged bucket, as the other versions do. Outlook 97 to 2002 open all of these files.

PstReader refuses these files, as Outlook 2003 does, with `missingProperty` or `invalidNamedProperty(.invalidBucketCount)`, or the error it found reading the map, and `.recover` opens them. `FileCheck` reports each of these. `StructureDamageTests.testNameToIdMapIsReadWhenOpening` checks this, and `versions.py`'s `nameid_*` cases check each version.

### PidTagStoreState when the search folders can't be read

MSPST32 gives the store's `PidTagStoreState` as 0 for the samples Outlook writes, whose search activity list is empty, and as `STORE_HAS_SEARCHES` (`0x01000000`, [MS-OXCSTOR] 2.2.1.5.2) for `hughbe/Personal Folders.pst`, whose list names two search folders. Those folders' contents tables share one table context (NIDs `0x2230` and `0x80030`). With that table's `hnidRows` naming a subnode it doesn't have, neither folder's contents can be read. Outlook 97 and 98 then give `PidTagStoreState` as 0, and Outlook 2000, 2002 and 2003 give `STORE_HAS_SEARCHES`, as for the undamaged file.

PstReader gives `STORE_HAS_SEARCHES` whenever the file has a search activity list ([MS-PST] 2.5.2.1), so it gives it for this file, as Outlook 2000, 2002 and 2003 do. For the samples Outlook writes, it differs from all five versions (`OutlookMapiTests.differsOnPurpose`). `StructureDamageTests.testStoreHasSearchesWhenItsSearchFoldersCannotBeRead` checks this, and `versions.py`'s `search_folder_tables` checks each version.

### A property of an undefined type

MSPST32 looks up a property's type in a table without checking that the type is one the table covers ([OutlookBugs.md](OutlookBugs.md#a-property-of-an-undefined-type-is-looked-up-past-the-end-of-mspst32s-type-table)). Each version does something different with Deleted Items' comment stored with the type `0xFFFF`:

- Outlook 97's `GetProps` returns the property as `0x3004CFFF`, its type without `MV_FLAG` and `MV_INSTANCE`, with the value `44 65 00 00 00 00 00 00`.
- Outlook 98's returns it as `0x3004FFFF`, with the value `00 00 00 00 00 00 00 00`.
- Outlook 2000's table is at a different place in its image, so a type of `0xCF80` or more, without those bits, is looked up past the end of the image, and MSPST32 crashes.
- Outlook 2002's and 2003's open the file, and `GetProps` on Deleted Items fails with `MAPI_E_INVALID_PARAMETER` ([Asking for every property](#asking-for-every-property)).

PstReader leaves the property out, reads Deleted Items' other values, and `FileCheck` reports the type. `StructureDamageTests.testUndefinedPropertyTypeIsLeftOut` checks this, and `versions.py`'s `undefined_type` checks each version.

### A row's cell existence block past the end of the row

No version checks that a table's `rgib[TCI_1b]`, where each row's cell existence block starts, is inside the row, so each reads the bits from whatever is past it ([OutlookBugs.md](OutlookBugs.md#a-rows-cell-existence-block-past-the-end-of-the-row-is-read-from-outside-the-row)). What they find there comes from the process's heap, so it differs between versions and with the other DLLs loaded. With Top of Personal Folders' hierarchy table changed this way, Outlook 97 and 98 list its folders for two of the three values that `versions.py` tries, and Outlook 2000, 2002 and 2003 for none. PstReader reports the table as damaged. `StructureDamageTests.testCellExistenceBlockPastTheRowIsAnError` checks this, and `versions.py`'s `cell_existence_block_42`, `_52` and `_256` check each version.

### A GUID value of the wrong size

Given a `PT_CLSID` property whose value isn't 16 bytes, Outlook 97's, 98's and 2000's `GetProps` return a pointer made of the value's first bytes, which crashes the program that reads it. Outlook 2002's `GetProps` crashes itself, in the C run-time's `memcpy`, before it returns, and Outlook 2003's crashes in `MSMAPI32.DLL` ([OutlookBugs.md](OutlookBugs.md#a-guid-value-of-the-wrong-size-gives-a-pointer-made-of-its-bytes)). PstReader reports the value as an error (`invalidPropertySize`) and reads the object's other values. `versions.py`'s `guid_wrong_size` checks each version.

### A stored error value

Given a property stored with the type `PtypErrorCode` (`0x000A`), Outlook 97, 98 and 2000 give its value as 0 ([SpecDifferences.md](SpecDifferences.md#error-values)). In Outlook 2002 and 2003, `GetProps` on the object fails with `MAPI_E_INVALID_PARAMETER` ([Asking for every property](#asking-for-every-property)). PstReader gives the stored value, and `FileCheck` reports the property (`unstoredPropertyType`). `versions.py`'s `error_code` checks each version.

### A value that can't be read

When MSPST32 can't read a message's `PidTagBody` stored in a subnode, because the subnode's data block isn't in the file, `GetProps` on the message fails with `MAPI_E_EXTENDED_ERROR` (`0x80040119`) in Outlook 97 to 2002. Outlook 97, 98 and 2000 do the same for `PidTagHtml` (`0x1013`). Outlook 2002's gives `PidTagHtml` as `PT_ERROR` with `MAPI_E_EXTENDED_ERROR`, and returns the message's other properties with `MAPI_W_ERRORS_RETURNED`. Outlook 2003's does that for both. The differential fuzzer found this in a copy of `farnulfo/pst-exp/sample2.pst` whose BBT had lost the block holding a message's HTML, and in copies of Outlook 2003's samples with damaged subnode BTrees and data trees.

PstReader reports any value it can't read as an error for that property alone and reads the message's other properties, as Outlook 2003 does. `StructureDamageTests.testHtmlWhoseBlockIsMissingIsAnErrorForThatPropertyAlone` and `testXBlockWithTooManyEntries` check this, and `versions.py`'s `html_unreadable` and `body_unreadable` check each version.

### A Unicode string in an ANSI file

No version writes a `PT_UNICODE` (`0x001F`) property to an ANSI file. Outlook 97, 98 and 2000 refuse one, and Outlook 2002 and 2003 store it as `PT_STRING8`. Given Deleted Items' comment stored with the type `PT_UNICODE`, Outlook 97's, 98's and 2000's `GetProps` read its 20 bytes as 10 UTF-16 characters. Outlook 2002's and 2003's give it as `PT_ERROR` with `MAPI_E_NOT_FOUND`, and give the folder's other properties. They do the same with `PT_MV_UNICODE` (`0x101F`), where the other versions give `MAPI_E_NOT_ENOUGH_MEMORY` for the comment, whose bytes don't make a multi-valued property. PstReader reads a `PT_UNICODE` value as Outlook 97 to 2000 do, and reports the `PT_MV_UNICODE` one as an error (`invalidMultiValuedProperty`). `StructureDamageTests.testUnicodeStringInAnAnsiFileIsReadAsUtf16` checks this, and `versions.py`'s `unicode_in_ansi` checks each version.

### A property stored with another type

Every version reads the properties [MS-PST] requires of a folder, message or attachment with the type MS-PST gives them, and gives `MAPI_E_NOT_FOUND` for one stored with another type, such as a message's `PidTagSearchKey` stored as `PT_STRING8`. A message whose `PidTagMessageFlags` has another type can't be read: its `GetProps` fails with `MAPI_E_CORRUPT_STORE`. Other properties, such as a folder's comment or any named property, are given with the type they're stored with.

The versions differ for a message's bodies:

- Outlook 97 to 2002 give a `PidTagBody` stored as binary as it's stored. Outlook 2003 gives `MAPI_E_NOT_FOUND`, and does the same for a `PidTagRtfCompressed` stored as a string.
- `PidTagHtml` was first defined as a string, `PR_BODY_HTML` (`0x1013001E`). Outlook 97 to 2002 give one stored that way as a string. Outlook 2003 gives it as binary, and also gives a plain text and an RTF body made from it.
- Given a binary `PidTagHtml`, Outlook 2002 gives it as `PT_STRING8`, and the other versions as binary.

PstReader gives no value for a body stored with another type, as Outlook 2003 does, except that it gives a `PidTagHtml` stored as a string as it's stored, as Outlook 97 to 2002 do. [README.md](README.md#calculated-properties) describes the rest. `CalculatedPropertyTests.testRequiredPropertyOfAnotherTypeHasNoValue` and `testDisplayNamesAndBodiesOfAnotherType` check PstReader, and `versions.py`'s `required_of_another_type`, `message_flags_of_another_type`, `body_of_another_type`, `html_as_string` and `html_as_binary` check each version.

### Asking for every property

A client asks `IMAPIProp::GetProps` for every property of an object by giving no tag array. In Outlook 97, 98 and 2000, MSPST32 answers that call itself. In Outlook 2002 and 2003, `MSMAPI32.DLL` answers it for a folder or message from a PST: it gets the object's list of properties with `GetPropList`, and asks `GetProps` for the properties in that list.

In every version, `GetPropList` lists each property as it is stored, and `GetProps` refuses a tag array with `MAPI_E_INVALID_PARAMETER` (`0x80070057`) when one of its tags has an undefined type, `PT_NULL` (`0x0001`) or `PT_ERROR` (`0x000A`), or the property ID `0x0000` or `0xFFFF`. So when an object has a stored property like that, Outlook 2002 and 2003 can't give any of its properties, where Outlook 97, 98 and 2000 give them all, including the damaged one. A client can still ask Outlook 2002 or 2003 for the object's other properties by naming them. The differential fuzzer's copies, run with both versions, had 25 objects that Outlook 2000 read and Outlook 2002 couldn't, for this reason.

The same code in `MSMAPI32.DLL` doesn't check whether `GetPropList` succeeded. For a folder whose property context MSPST32 can't read, that crashes Outlook 2002 and 2003 ([OutlookBugs.md](OutlookBugs.md#asking-outlook-2002s-mapi-for-every-property-of-an-object-whose-properties-cant-be-read-crashes-it)). For a message, `GetProps` fails with `MAPI_E_CORRUPT_STORE`, as in the other versions.

PstReader reads every property it can, and reports the others, as Outlook 97, 98 and 2000 do. `versions.py`'s `undefined_type`, `property_id_zero`, `error_code` and `folder_properties_unreadable` check each version.

### Crashes at different addresses

The crashes in [OutlookBugs.md](OutlookBugs.md) are in the same code in each version, at different offsets. `versions.py`'s `zero_row_size`, `string_column_cb_data` and `root_folder_properties` check the offset of each in each version. Outlook 2003's `MSPST32.DLL` has the compiler's stack buffer checks, so for `string_column_cb_data` it ends the process with `ERROR_STACK_BUFFER_OVERRUN` instead of writing through the overwritten pointer.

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

Outlook 2002, compared with Outlook 2000:

- It imports GAPI32's string and IME functions (`CbGSzLen`, `SzGNext`, `FInitIME` and others) from `MSMAPI32.DLL` instead of `GAPI32.DLL`. It also imports MAPI functions Outlook 2000's doesn't: `HrRTFFromTextStream`, `HrTextFromCompressedRTFStreamEx`, `ScUpdateRTFAux`, `ScGetAttachTable`, `ScUpdateAttachTable`, `HrCreateNewWrappedObject`, `HrCreateNewWrappedObjectEx`, `DDLUnwrapObject`, the three `OlkURE_` text functions, and ordinals 62, 183 and 185.
- It delay-loads `MSO.DLL`, Office's shared library, and calls two of its functions by ordinal to compare strings. Ordinal 298 passes its arguments to Windows' `CompareStringA`, and ordinal 299 is Office's version of `CompareStringW`. Outlook 2002's `MSMAPI32.DLL` and `CONTAB32.DLL` delay-load it too.
- It imports the C run-time's `memcpy`, `memset`, `strlen` and other string functions from `MSVCRT.DLL`, and `GetVersionExA`, `GetFileInformationByHandle`, `ExpandEnvironmentStringsA`, `LoadLibraryW`, `RegOpenKeyExW` and `RegQueryValueExW`. It no longer imports `RegCreateKeyExA`, `IsDBCSLeadByteEx`, `IsValidCodePage`, `IsBadCodePtr` or `lstrlenW`.
- It still looks its heap functions up by name, but only in `KERNEL32.DLL`: it doesn't have `EXCHMEM.DLL`, `USEMHEAPMGR`, `MHEAPDLLNAME32` or `NumberOfHeaps`.
- It doesn't have the RTF font table entries for Arial and Cordia New, the registry key `Software\Microsoft\Windows Messaging Subsystem\Applications`, the property tag `0x661E000B`, or the option "&Allow upgrade to large tables.", which Outlook 98's and 2000's have.
- It has the registry keys `Software\Microsoft\Office\10.0\Outlook\PST` and `Software\Policies\Microsoft\Office\10.0\Outlook`, and the values `ForcePSTPath`, `WarnFileSize` and `PSTNullFreeOnClose`.
- Its code has `PidTagStoreSupportMask` (`0x340D0003`), which Outlook 97's to 2000's have only outside their code.
- It has the strings `EnableUnicode`, "&Unicode" and "Your Outlook Personal Folder File will be converted to a new format the next time you start Outlook.", but it refuses a Unicode PST, as Outlook 2000's does: `ConfigureMsgService` fails with `MAPI_E_EXTENDED_ERROR`. It reads neither of those registry keys as it opens the file, and setting `EnableUnicode` to 1 under them doesn't change this.

Outlook 2003, compared with Outlook 2002:

- It imports the wide-character versions of most of the Windows functions it uses, such as `CreateFileW`, `FindFirstFileW`, `GetModuleFileNameW`, `DialogBoxParamW` and `MessageBoxW`, instead of the ANSI versions.
- It imports `TerminateProcess`, `UnhandledExceptionFilter` and `SetUnhandledExceptionFilter`, which its stack buffer checks use to end the process. It also imports the C run-time's start-up functions (`_initterm`, `_onexit` and others), `malloc`, `free` and `qsort`, and no longer imports `memcpy`, `memset`, `strlen` or the other string functions.
- It imports MAPI's body conversion functions, `ConvertRTFPT`, `ConvertHtmlRTF`, `ConvertHtmlPT`, their stream versions and `ConvertHtmlToHtmlStream`, and no longer imports `HrRTFFromTextStream`, `HrTextFromCompressedRTFStreamEx` or `ScUpdateRTFAux`. Outlook 2003's MSPST32 makes a message's other body forms when it's saved ([Valid files](#valid-files)).
- It imports MAPI's critical section functions (`DDCS_Init`, `DDCS_Enter` and others) instead of Windows' `InitializeCriticalSection`, `EnterCriticalSection` and others, MAPI's thread functions `HrCreateThreadManager` and `HrRunFnOnThreadAsync`, and `CoCreateInstance`, `CoCreateGuid` and `CreateStreamOnHGlobal` from `OLE32.DLL`.
- It has the registry keys `Software\Microsoft\Office\11.0\Outlook\PST` and `Software\Policies\Microsoft\Office\11.0\Outlook`, and the values `NewPSTFormat`, `PSTDisconnectDisable`, `MaxFileSize`, `MaxLargeFileSize` and `WarnLargeFileSize`. It doesn't have the 8.0, 9.0 and 10.0 keys, `EnableUnicode`, "&Unicode", the message about converting the file to a new format, the Offline Folders service's name or `outlook.ost`.
- Its code has `PidTagStoreUnicodeMask` (`0x340F0003`), `PidTagPstLrNoRestrictions` (`0x6633000B`) and `PidTagPstConfigurationFlags` (`0x67700003`), which Outlook 2002's doesn't.

The Inbox Repair Tool doesn't use MSPST32. Outlook 2000's and 2002's CDs have the same `SCANPST.EXE`, 5.5.2174.0, as Outlook 98's ([OutlookBugs.md](OutlookBugs.md#the-inbox-repair-tool-an-slblock-or-xblock-with-too-many-entries-crashes-it)). Outlook 2003's DVD has a new program, `SCANPST.EXE` 11.0.5510, which checks ANSI files with `SCNPST32.DLL` and Unicode files with `SCNPST64.DLL`, and uses Outlook 2003's MAPI. Its findings on undamaged files are described under [Valid files](#valid-files). Its crash on an SLBLOCK with too many entries is the old program's, in new code, and its Unicode DLL crashes on an XBLOCK with too many entries too.
