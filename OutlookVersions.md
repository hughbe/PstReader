# How Outlook 97's to 2010's MSPST32 differ

This compares the Personal Folders provider, `MSPST32.DLL`, from the Outlook 97, 98 and 2000 CDs, the Office XP CD, which has Outlook 2002, and the Office 2003, 2007 and 2010 DVDs, which have Outlook 2003, 2007 and 2010, in three ways: as files, by what each reads from the samples it wrote, and by what each does with the same damaged files. Two scripts in [`Tools/Outlook`](Tools/Outlook/README.md#comparing-the-versions) check what this document says: `dlls.py` checks the differences between the files, and `versions.py` checks what each version does with each damaged file below.

| Version | `MSPST32.DLL` | Linked | Linker | Size of code |
|---|---|---|---|---|
| Outlook 97 | 5.0.1457.3 | 20 February 1997 | 4.20 | 522,240 bytes |
| Outlook 98 | 5.5.2175.1 | 8 March 1998 | 5.0 | 518,144 bytes |
| Outlook 2000 | 5.5.2817.0 | 13 March 1999 | 5.0 | 522,752 bytes |
| Outlook 2002 | 10.0.2623 | 24 February 2001 | 6.20 | 458,752 bytes |
| Outlook 2003 | 11.0.5604 | 6 August 2003 | 7.10 | 670,208 bytes |
| Outlook 2007 | 12.0.4518.1014 | 27 October 2006 | 8.0 | 1,020,416 bytes |
| Outlook 2010 | 14.0.4760.1000 | 23 March 2010 | 9.0 | 1,178,112 bytes |

The first six export the same eight functions. Outlook 2002's also exports `DLLEntryPoint`, Outlook 2003's exports `DllMain`, `PSTServiceEntry_Unicode`, `NSTServiceEntry`, `OTONNotifyNewMail` and `PSTCrashRecovery`, and Outlook 2007's exports those and `ShutdownSearchIndexer`. Outlook 2010's exports Outlook 2003's, except `PABServiceEntry` and `ScGetPABImporter`, two of the eight. Outlook 97's was linked with version 4.20 of Microsoft's linker, 98's and 2000's with version 5.0, 2002's with version 6.20, 2003's with version 7.10, 2007's with version 8.0 and 2010's with version 9.0. Outlook 97's, 98's and 2000's code was compared function by function in Ghidra's disassembly, matching functions by their instructions, strings, constants and calls. Of Outlook 97's 1,785 functions, 60 have the same instructions in Outlook 98, and of Outlook 98's 1,724, 659 have the same instructions in Outlook 2000. Code built with another version of the compiler or linker has other instructions even when it does the same thing, so this document lists what each version does differently, and the differences in what each imports and contains. Outlook 2002's, 2003's, 2007's and 2010's were compared only in those two ways.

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

PstReader gives `PidTagRtfInSync` as Outlook 2007 does: as Outlook 2003 does, except that it gives a stored value as stored, as the earlier versions do. The other differences describe the session, and PstReader doesn't give them. `OutlookMapiTests.testEveryVersionsMspst32ReadsItsSamplesAlike` checks all of this, apart from the numbering and the session's properties.

Outlook 2003's Inbox Repair Tool finds errors in every file that Outlook 2003's MSPST32 writes. The root folder's hierarchy table has a row for Content.Filter with no values except its row ID and row version, and the search domain object (`0x261`) has no data. The tool fills in the row from the folder's properties and deletes the node. A Unicode file in the test resources that Outlook wrote, `DFRWS2009-Outlook-Email.pst`, has the same row and gets the same two findings. The tool also finds errors in every file Outlook 97 to 2002 write, because their contents tables don't have the `0x1097` column. PstReader's check, which follows MSPST32, finds nothing wrong in any of these files.

Outlook 2007's provider writes the same format as Outlook 2003's, ANSI and Unicode, and the same nodes, with nine more ([SpecDifferences.md](SpecDifferences.md#nid-types-and-heap-types-ms-pst-doesnt-define)). One of them is a second search folder, All Messages (`0x723`), under Search Root, whose contents table (`0x730`) has a row for every message in the file. It names the Content.Filter folder "SPAM Search Folder 2", and numbers folders differently: Deleted Items is `0x8062` rather than `0x8042`.

Outlook 2007's MSPST32 adds each new message to All Messages through the search management queue (`0x1E1`). It works through the queue in `OLMAPI32.DLL`'s idle routines, which run from the client's message loop, so the table is only complete once the client has run its message loop for a while. `generate.py` runs the loop for ten minutes of the emulated machine's time before closing each file, and the queue is empty in every sample.

Outlook 2007 also stores these properties, and hides them from `GetProps` and `GetPropList`:

- on every message, `PidTagReplItemid` (`0x0E30`), as 16 bytes of binary where MS-PST gives `PtypInteger32`, `PidTagReplChangenum` (`0x0E33`) and `PidTagReplVersionHistory` (`0x0E34`);
- on each folder that holds messages, `PidTagPstHiddenCount` (`0x6635`) and `PidTagPstHiddenUnread` (`0x6636`), and on All Messages, `0x6634` as well;
- on the message store, `PidTagLatestPstEnsure` (`0x66FA`).

PstReader lists them as stored. Outlook 2007's MSPST32 reads the samples as Outlook 2003's does, with these differences:

- Its `PidTagStoreSupportMask` and `PidTagStoreUnicodeMask` have `STORE_ITEMPROC`, `STORE_PUSHER_OK`, `STORE_FULLTEXT_QUERY_OK` and `STORE_FILTER_SEARCH_OK` (`0x06A00000`) as well, and it gives both on attachments too.
- The message store lists `PidTagReplVersionHistory` and `PidTagReplFlags` (`0x0E38`), and its `PidTagStoreState` is `STORE_HAS_SEARCHES` ([PidTagStoreState](#pidtagstorestate-when-the-search-folders-cant-be-read)).
- Top of Personal Folders and Search Root have no `PidTagComment`, where Outlook 2003 gives an empty one.
- One message in `deleted_details` has a `PidTagMessageSize` 48 bytes larger.

Outlook 2007's MSPST32 also gives a stored `PidTagRtfInSync` as stored, as Outlook 97 to 2002 do, where Outlook 2003's ignores it. The samples don't store the property, but other programs' files do, such as the Enron sample. When a message stores it as false and has an HTML body, Outlook 2007's gives a `PidTagRtfCompressed` it makes from the HTML body, with `\fromhtml1`, instead of the stored one. PstReader gives a stored value as stored, and the stored RTF body. `StructureDamageTests.testStoredRtfInSyncIsAnErrorWhenTheRtfBodyCannotBeRead` checks this, and `versions.py`'s `stored_rtf_in_sync_false` checks each version.

PstReader gives the stored values, so it gives each version's. `OutlookMapiTests.testEveryVersionsMspst32ReadsItsSamplesAlike` checks all of this, apart from the folders' numbering.

Outlook 2007's Inbox Repair Tool, `SCANPST.EXE` 12.0.4518.1014, finds no errors in the samples, apart from `zero_row_size`. In the two `empty` samples it reports only minor inconsistencies, and logs none. It finds errors in every file Outlook 97 to 2003 write, because their tables don't have the columns Outlook 2007's do. Each hierarchy table, and the template it's made from (`0x60D`), lacks `0x0E30`, `0x0E33`, `0x0E34`, `0x0E38`, `0x3613`, `0x6635` and `0x6636`. Each contents table, and its template (`0x60E`), lacks `0x0039`, `0x0070`, `0x0071` and `0x65C6`, and in Outlook 97's files `0x1097` too, and each search contents table, and its template (`0x610`), lacks `0x0E2A` and `0x3008`. The tool also reports the tables `0x6B6`, `0x6D7` and `0x6F8` as missing templates, and reports the All Messages table (`0x730`), which those files don't have, as missing its columns. A file whose All Messages table has no rows, with the work of adding them still in the search management queue, stops the tool with "Fatal Error: 80040818".

Outlook 2010's provider writes the same format as Outlook 2007's, with the same header, and the same nodes, apart from three changes:

- It doesn't add the All Messages search folder (`0x723`) or its contents table (`0x730`). Its `PidTagStoreState` is still `STORE_HAS_SEARCHES` ([PidTagStoreState](#pidtagstorestate-when-the-search-folders-cant-be-read)).
- It adds two internal nodes. `0xE01` is a heap with the client signature `0xCC`, which MS-PST 2.3.1.2 reserves, and lists the NID of each message in the file. `0xE41` has no data.
- It names the IPM subtree "Top of Outlook data file". `PstFile.getIpmSubtree()` finds that folder by the message store's `PidTagIpmSubtreeEntryId`, whatever its name. When that entry ID names no folder, every version looks in the root folder's hierarchy table for a folder with its own default name for the IPM subtree, and creates one if there's none: Outlook 97 to 2007 look for "Top of Personal Folders", and Outlook 2010 for "Top of Outlook data file". So in a file another version wrote, each creates a second, empty IPM subtree, and stores its entry ID, while the Inbox and the other folders stay in the first. PstReader looks for both names, "Top of Personal Folders" first, and so gives the folder that holds them. `versions.py`'s `ipm_subtree_flags_outlook97` and `ipm_subtree_flags_outlook2010` check each version, and `DefaultFolderTests.testOutlook2010sIpmSubtreeIsFoundByName` checks PstReader.

It also writes two sizes differently. A message's `PidTagMessageSize` is the size of its node's data and its subnodes' data: 3,648 bytes for the first message in `value_sizes`, whose node holds 148 bytes and whose subnodes hold 3,500. Outlook 2007's is smaller than that: 3,552 bytes for the same message, whose node holds 226 bytes. An embedded message's `PtypObject` value gives its size as 0, where Outlook 2007's gives the message's size, and the attachment's `PidTagAttachSize` grows with the message's.

Outlook 2010's MSPST32 reads the samples as Outlook 2007's does, with these differences, apart from the sizes:

- Its `PidTagStoreSupportMask` and `PidTagStoreUnicodeMask` have `0x08000000` as well, which MS-OXCSTOR 2.2.2.1.1 doesn't define.
- The message store's `PidTagReplVersionHistory` has version 11 rather than 10, and its `PidTagReplFlags` is 0 rather than 3.
- Search Root has no subfolders, as there's no All Messages folder.

Outlook 2010's Inbox Repair Tool, `SCANPST.EXE` 14.0.4760.1000, finds no errors in the samples, apart from `zero_row_size`, and reports only minor inconsistencies in each of them, without logging any. It finds errors in every file Outlook 97 to 2007 write. Each contents table, and its template (`0x60E`), lacks `0x0E30`, `0x0E33`, `0x0E34`, `0x0E38`, `0x0E3C`, `0x0E3D`, `0x3008` and `0x3013`, as well as the columns Outlook 2007's tool requires. In Outlook 97's to 2003's files, it also reports the hierarchy and search contents tables that Outlook 2007's tool reports.

The behaviour listed in [What MSPST32 showed](Tools/Outlook/README.md#what-mspst32-showed) is the same in all seven, except that Outlook 2002's to 2010's accept `PT_UNICODE` values, which the others refuse. In an ANSI file, Outlook 2002 to 2010 store them as `PT_STRING8`, in the system's code page. A character the code page doesn't have becomes a similar one where Windows has one, and otherwise a question mark: "Body Ω" becomes "Body O". Their `unicode_values` samples have a subject and a body written this way, and `OutlookTests.testOutlook2002StoresUnicodeValuesAsAnsi` checks that PstReader reads them as each version stored them.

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

Outlook 2003's and 2007's MSPST32 were compared the same way, on 4,000 damaged copies of Outlook 2007's ANSI samples and the four other files, and on 4,000 of its Unicode samples. They read 2,872 ANSI and 2,852 Unicode copies the same way, refused them in the same way or crashed on both. Of the other 1,128 ANSI and 1,148 Unicode copies:

- In 690 ANSI and 674 Unicode, Outlook 2007 refused the file as it configured the store, and Outlook 2003 didn't. Each had damage in a block or B-tree page that Outlook 2007 reads then and Outlook 2003 doesn't. Outlook 2007 reads the nodes it adds to every file (`0x6B6`, `0x6D7`, `0x6F8`, the All Messages search folder `0x723` and its contents table `0x730`), the table templates (`0x60D` to `0x610`, `0x64C`, `0x671` and `0x692`), the root folder's hierarchy table and every other folder's hierarchy table that has a block of its own. In a file without its nodes, such as the Enron sample, it also reads every folder's property context.
- In 102 ANSI and 85 Unicode, a row index was damaged, and Outlook 2007 read the file as before, because it doesn't use the row index to find a table's rows ([A table's row index](#a-tables-row-index)). Outlook 2003 lost or repeated rows, or couldn't read the table.
- In 48 ANSI and 44 Unicode, the only damage was in the nodes Outlook 2007 adds, which Outlook 2003 doesn't read.
- In 36 ANSI and 39 Unicode, a contents table was damaged, and Outlook 2003 lost messages that Outlook 2007 read.
- In 45 ANSI and 40 Unicode, Outlook 2007 crashed and Outlook 2003 didn't, and in 12 Unicode, Outlook 2003 crashed and Outlook 2007 didn't. Each crash is one of those in [OutlookBugs.md](OutlookBugs.md).
- In 56 ANSI and 59 Unicode, both refused the file, with different errors or in different calls, and in 16 ANSI and 14 Unicode, one of them refused the file and the other read it.
- In 135 ANSI and 181 Unicode, both read the file, with different structures or values. In 100 ANSI and 133 Unicode of them, the damage was in a block or page that Outlook 2007 reads as it configures the store.

PstReader opens a file whose Outlook 2007 nodes can't be read. `FileCheck` reports damage in them.

Outlook 2007's and 2010's MSPST32 were compared the same way, on 4,000 damaged copies of Outlook 2010's ANSI samples and the four other files, and on 4,000 of its Unicode samples. They read 3,314 ANSI and 3,311 Unicode copies the same way, refused them in the same way or crashed on both. Of the other 686 ANSI and 689 Unicode copies:

- In 522 ANSI and 517 Unicode, Outlook 2007 refused the file as it configured the store, and Outlook 2010 didn't. Each had damage in a folder, a folder's hierarchy table, a table template or the B-tree pages and blocks leading to them, which Outlook 2007 reads as it configures the store and Outlook 2010 doesn't read then. Outlook 2010 lost the folder in 176 ANSI and 164 Unicode copies, refused the file in a later call in 131 and 134, read other structures or values in 87 and 121, and read 32 and 29 as before. It crashed on 96 and 68, most of them in `OLMAPI32.DLL` asking for every property of a folder whose properties couldn't be read ([OutlookBugs.md](OutlookBugs.md#asking-outlook-2002s-mapi-for-every-property-of-an-object-whose-properties-cant-be-read-crashes-it)), and one Unicode copy ran past the time limit.
- In 46 ANSI and 54 Unicode, Outlook 2007 refused the file in `OpenMsgStore` with `MAPI_E_FAILONEPROVIDER` (`0x8004011D`), and Outlook 2010 didn't. In 35 ANSI and 41 Unicode of them, the damage was in the heap of node `0xC01`, which Outlook 2007 reads as it opens the store and Outlook 2010 doesn't ([SpecDifferences.md](SpecDifferences.md#the-node-database)). Outlook 2010 read 33 ANSI and 41 Unicode of these copies as before.
- In 51 ANSI and 59 Unicode, Outlook 2010 ended the process on a heap whose `cFree` is wrong, which Outlook 2007 read ([OutlookBugs.md](OutlookBugs.md#a-heap-whose-cfree-is-wrong-ends-outlook-2010s-mspst32)). In 3 Unicode, it crashed searching a subnode BTree block with too many entries ([OutlookBugs.md](OutlookBugs.md#a-subnode-btree-block-with-too-many-entries-is-searched-past-its-end-by-outlook-2010s-mspst32)), and in 1 ANSI it crashed in `MSO.DLL`.
- In 12 ANSI and 7 Unicode, Outlook 2007 crashed and Outlook 2010 didn't.
- In 15 ANSI and 13 Unicode, both refused the file, with different errors or in different calls, and in 4 ANSI and 8 Unicode, one of them refused the file and the other read it.
- In 35 ANSI and 28 Unicode, both read the file, with different structures or values.

PstReader opened all of the copies Outlook 2007 refused in `OpenMsgStore`, and 1,019 of the 1,039 it refused as it configured the store. `FileCheck` found the damage in all but 1 of these copies, in which an allocation's end was moved by one byte, which leaves a valid heap. In 8 of the copies it found, the damage was in node `0xC01`'s heap: its `bSig` or `bClientSig` was changed, or its `hidUserRoot` was 0 or named its second allocation. MS-PST doesn't describe that node, so the check reads it as every file Outlook 2007 or later wrote lays it out ([SpecDifferences.md](SpecDifferences.md#nid-types-and-heap-types-ms-pst-doesnt-define)).

Comparing what each version read from the same copy found one more difference, in the store's `PidTagStoreState`. Each difference is described below. Making each one again on its own, with one change to a sample, found the same outcomes, and showed that Outlook 97 does the same as Outlook 98 in each except the undefined type and the cell existence block.

### The search activity list

The search activity list (NID `0x201`, [MS-PST] 2.4.1) lists a file's search folders. In the files Outlook 97, 98 and 2000 write, it has no data block. Outlook 97 and 98 read it when they log on, and refuse the file if they can't: `ConfigureMsgService` fails with `MAPI_E_EXTENDED_ERROR` (`0x80040119`) when its data block isn't in the BBT, and with `MAPI_E_CORRUPT_STORE` (`0x80040600`) when the BBT gives an offset that doesn't hold the block. Outlook 2000 to 2010 open such a file and read the rest of it. With a data block that holds a property context, Outlook 97 and 98 refuse the file too; with one that holds a hierarchy table, Outlook 97 to 2003 open it.

Outlook 2003 doesn't list the Content.Filter search folder (`0x2223`) it adds to every file. Outlook 2007's and 2010's own files list it and every other search folder, but not the All Messages search folder (`0x723`) that Outlook 2007 adds. Their Inbox Repair Tools report a search folder that isn't in the list ("SAL missing entry") and an entry that names no search folder ("Extra entry in the SAL"). In a file that Outlook 2007 or later has opened, which has node `0x6B6`, `FileCheck` reports both too (`notInSearchActivityList`, `searchActivityListNamesNoFolder`), unless the search management queue (`0x1E1`) holds SUDs Outlook hasn't processed. Outlook updates the list in idle time, and `hughbe/backup.pst`, which Outlook closed with 34 SUDs waiting, has an empty list. Outlook 2010's tool reports Content.Filter missing from that list. Of the other test files, five that Aspose wrote break this rule, and Outlook 2010's tool reports the one it was run on, `test.pst`. `aspose_Outlook.pst`'s list names two folders that aren't in the file, as Outlook 2007's tool reports, and the other four leave out Content.Filter. `FileCheckTests.testSearchActivityList` checks this.

PstReader doesn't read the search activity list to open a file, so it opens these files, as Outlook 2000 to 2010 do. `FileCheck` reports a missing block. `StructureDamageTests.testSearchActivityListWithoutItsBlockOpens` checks this, and `versions.py`'s `search_activity_list_missing` and `search_activity_list_unreadable` check each version.

### The Name-to-ID-Map

Outlook 2003's and 2007's MSPST32 read the Name-to-ID-Map (NID `0x61`, [MS-PST] 2.4.7) as they log on, and Outlook 97 to 2002 read it only when a client asks for a named property. Outlook 2003 and 2007 refuse a file when:

- the map doesn't store PidTagNameidBucketCount (`0x0001`) as a PtypInteger32: `ConfigureMsgService` fails with `MAPI_E_NOT_FOUND` (`0x8004010F`);
- the bucket count isn't from 1 to `0x1000`: `ConfigureMsgService` fails with `MAPI_E_CORRUPT_STORE` (`0x80040600`). MS-PST says writers use 251, and every file in the test resources does;
- the map doesn't store its GUID, entry or string stream (`0x0002` to `0x0004`) as PtypBinary: `OpenMsgStore` fails with `MAPI_E_UNCONFIGURED` (`0x8004011C`);
- one of the three streams can't be read, or the map's heap or BTH is damaged: `ConfigureMsgService` fails with `MAPI_E_EXTENDED_ERROR` (`0x80040119`) or `MAPI_E_CORRUPT_STORE`.

They don't read the hash buckets (`0x1000` and up) as they log on, so they open a file with a damaged bucket, as the other versions do. Outlook 97 to 2002 open all of these files.

PstReader refuses these files, as Outlook 2003 and 2007 do, with `missingProperty` or `invalidNamedProperty(.invalidBucketCount)`, or the error it found reading the map, and `.recover` opens them. `FileCheck` reports each of these. `StructureDamageTests.testNameToIdMapIsReadWhenOpening` checks this, and `versions.py`'s `nameid_*` cases check each version.

### The All Messages search folder

Outlook 2007 adds the All Messages search folder (`0x723`) to every file it opens, and Outlook 2010 doesn't. The folder's contents table (`0x730`) has a row for every message in the file, with copies of 49 of its properties. Outlook 2007's Inbox Repair Tool requires each row to match its message, and logs "GUST TC contents were updated to be consistant with message PCs" when one doesn't.

Outlook 2007's MSPST32 updates a row in idle time, from its client's message loop, after the message changes. With `outlook2007_attachments.pst`'s message given a new subject and body through MAPI, the row matched the message when the message loop had run before the store was closed. When it hadn't, the row kept the old `PidTagSubject`, `PidTagMessageSize`, `PidTagChangeKey` and `PidTagLastModificationTime`, and the search management queue (`0x1E1`) held a SUD of type `0x0002` (`SUDT_MSG_MOD`, [MS-PST] 2.4.8.1.1) naming the Inbox (`0x8082`) and the message. That SUD is the update still to be done.

`hughbe_Outlook.pst`, which Outlook wrote and no other program changed, doesn't follow this. Its row for the message in Drafts (`0x200084`) gives a `PidTagMessageSize` 48 bytes smaller than the message's own, and its search management queue is empty. Outlook 2007's Inbox Repair Tool also reports that the Drafts folder's contents table doesn't match the message. Which version of Outlook wrote the file isn't known. In `aspose_Outlook.pst`, 9 rows are out of date and the queue is empty, but most of those messages give a `PidTagLastModificationTime` in 2013 and their rows one in 2011, so another program, most likely Aspose.Email, changed them.

`FileCheck` doesn't compare All Messages' rows with their messages, since `hughbe_Outlook.pst` would break that rule even allowing for the queue.

### PidTagStoreState when the search folders can't be read

Outlook 97's to 2003's MSPST32 give the store's `PidTagStoreState` as 0 for the samples they write, whose search activity list is empty, and as `STORE_HAS_SEARCHES` (`0x01000000`, [MS-OXCSTOR] 2.2.1.5.2) for `hughbe/Personal Folders.pst`, whose list names two search folders. Those folders' contents tables share one table context (NIDs `0x2230` and `0x80030`). With that table's `hnidRows` naming a subnode it doesn't have, neither folder's contents can be read. Outlook 97 and 98 then give `PidTagStoreState` as 0, and Outlook 2000, 2002 and 2003 give `STORE_HAS_SEARCHES`, as for the undamaged file. Outlook 2007 and 2010 refuse the file, with `MAPI_E_EXTENDED_ERROR`. Outlook 2007 gives `STORE_HAS_SEARCHES` for its own samples, which all have the All Messages search folder, and Outlook 2010 gives it for its own, which have none, and whose search activity list names Content.Filter.

PstReader gives `STORE_HAS_SEARCHES` whenever the file has a search activity list ([MS-PST] 2.5.2.1), so it gives it for this file, as Outlook 2000, 2002 and 2003 do. For the samples Outlook 97 to 2003 write, it differs from them (`OutlookMapiTests.differsOnPurpose`), and for Outlook 2007's and 2010's it gives what they give. `StructureDamageTests.testStoreHasSearchesWhenItsSearchFoldersCannotBeRead` checks this, and `versions.py`'s `search_folder_tables` checks each version.

### A property of an undefined type

MSPST32 looks up a property's type in a table without checking that the type is one the table covers ([OutlookBugs.md](OutlookBugs.md#a-property-of-an-undefined-type-is-looked-up-past-the-end-of-mspst32s-type-table)). Each version does something different with Deleted Items' comment stored with the type `0xFFFF`:

- Outlook 97's `GetProps` returns the property as `0x3004CFFF`, its type without `MV_FLAG` and `MV_INSTANCE`, with the value `44 65 00 00 00 00 00 00`.
- Outlook 98's returns it as `0x3004FFFF`, with the value `00 00 00 00 00 00 00 00`.
- Outlook 2000's table is at a different place in its image, so a type of `0xCF80` or more, without those bits, is looked up past the end of the image, and MSPST32 crashes.
- Outlook 2002's, 2003's and 2007's open the file, and `GetProps` on Deleted Items fails with `MAPI_E_INVALID_PARAMETER` ([Asking for every property](#asking-for-every-property)).

PstReader leaves the property out, reads Deleted Items' other values, and `FileCheck` reports the type. `StructureDamageTests.testUndefinedPropertyTypeIsLeftOut` checks this, and `versions.py`'s `undefined_type` checks each version.

### A table's row index

A table's row index maps each row's ID to the row's place in the row matrix ([MS-PST] 2.3.4.3). Outlook 97's to 2003's MSPST32 find each row through the row index, in the order of its keys, so damage to the index changes which rows they give. Outlook 2007's gives every whole row in the row matrix, sorted by `PidTagLtpRowId`, and reads only the row index's header. In Outlook 2007's root folder hierarchy table, which has five rows, each change below gave these results:

| Change | Outlook 97 to 2003 | Outlook 2007 |
|---|---|---|
| A record's `dwRowIndex` set to the next record's | One row twice, and another left out | Every row |
| The row index's `hidRoot` set to 0 | One row five times | Every row |
| `hidRoot` naming no heap item | No rows | Every row |
| The header's `bType` set to 0, or `cbEnt` to 4 | No rows | Refuses the file |
| The row matrix one row shorter | The four rows left | The four rows left |
| The row matrix one byte shorter | No rows | Refuses the file |

Outlook 2007 reads the root folder's hierarchy table as it configures the store, so a table it can't read there makes `ConfigureMsgService` fail with `MAPI_E_CORRUPT_STORE`. No version compares the number of rows with the row index. When a row matrix in a subnode has an `lcbTotal` larger than its blocks hold, every version reads the extra bytes as zeros at the end of the last block. With 1,000 bytes added to the `lcbTotal` of Outlook 97's `outlook97_many_messages` Inbox, which has 60-byte rows, none of them can read the Inbox's contents table. With 1,020, the rows of zeros have no `PidTagLtpRowId` and are left out, and they all give the 600 messages.

The rows of the Inbox of Outlook 97's `outlook97_deleted` are in the row matrix in the order `0x200024`, `0x200144`, `0x200064`, `0x200124`, `0x2000A4`, `0x2000E4`, and every version gives them in ascending order. With the second row's `PidTagLtpRowId` changed to `0x200014`, Outlook 97 gives that row last, where its row index key `0x200144` puts it, and Outlook 2007 gives it first.

Of the copies of Outlook 2007's samples that Outlook 2003 and 2007 read differently, 102 ANSI and 85 Unicode ones had a damaged row index that Outlook 2007 read past as if it were intact.

PstReader gives a table's rows as Outlook 2007 does, and reads the row index only when it's asked for it, with `TableContext.rowIndex()`. A row matrix whose last block holds a part row is an error (`invalidRowMatrixRemainder`). `FileCheck` checks the row index against the rows: it reports an entry past the row matrix (`rowPastMatrix`), two entries for the same row (`rowReused`), an entry whose ID isn't the row's `PidTagLtpRowId` (`rowIdDiffers`) and a row no entry names (`rowNotIndexed`). `StructureDamageTests`' `testRowsComeFromTheRowMatrix`, `testRowsAreInRowIdOrder` and `testRowMatrixWhoseLcbTotalIsTooBig` check this, and `versions.py`'s `row_index_*` and `row_matrix_*` cases check each version.

### A table's columns out of order

A table's columns are in ascending order of tag ([MS-PST] 2.3.4.1). Every version's MSPST32, from Outlook 97 to 2007, finds a column with a binary search on its whole tag, so it can miss a column when they aren't in order. The search doesn't only miss the column that is out of place. In Outlook 2007's root folder hierarchy table, whose 13 columns the search first compares with the seventh, `PidTagContentUnreadCount` renamed to `0x00020003` is found, because it is the seventh, and every version gives its values. But the search for `PidTagDisplayName`, the fifth, then goes the wrong way, and Outlook 97 to 2003 give no display name in any row. `PidTagContentCount`, the sixth, renamed to `0x00010003`, isn't found, and Outlook 97, 2003 and 2007 give `MAPI_E_NOT_FOUND` for it in every row, where the cells hold 0.

Outlook 2007's MSPST32 adds a column it doesn't find to the table, in tag order, and saves it to the file. It fills the new column from each row's object: after renaming the seventh column, the table it saved has two `PidTagDisplayName` columns, both with each folder's name. It also adds `PidTagContentCount` to each contents, FAI contents and search contents table that doesn't have it, and `PidTagContentCount` or `PidTagContentUnreadCount` to a hierarchy table without them, when a client first reads the table's rows. Opening and closing a file doesn't add them. Outlook 2007's own files don't have the column in their contents tables until a client has read them, and Outlook 97's and 2003's MSPST32 leave the tables as they are. Adding a column needs the size of its type, which is why Outlook 2007 can't read a table with a column of an undefined type that is out of order ([below](#a-table-column-of-an-undefined-type)).

PstReader finds a table's columns with the same binary search, so it gives no value for a column the search misses, as Outlook 97 to 2003 do. Read with `.recover`, it reads every column. `FileCheck` reports columns that aren't in order (`notSorted`), and accepts the columns Outlook 2007 adds. `StructureDamageTests.testColumnTheBinarySearchMissesHasNoValue` checks this, and `versions.py`'s `column_missed_by_binary_search` and `column_found_by_binary_search` check each version.

### A table column of an undefined type

A table's columns are in ascending order of tag ([MS-PST] 2.3.4.1). Outlook 2007's MSPST32 can't read a table with a column that is both out of order and of a type [MS-OXCDATA] doesn't define: `HrQueryAllRows` fails with `0x80040817`. It reads a table with only one of the two, as Outlook 97 to 2003 read a table with both. Of the tags tried in place of the root folder's hierarchy table column `0x66360003`, it refused `0x00000000`, `0x000000EB`, `0x000000EC`, `0x000000FF` and `0x123400EC`, and read `0x0000001E`, `0x00000102`, `0x66370000` and `0x663700EC`. `HrQueryAllRows` reads the rows with the table's own columns when it isn't given any. As Outlook 2007's `MSPST32.DLL` reads them, it calls the function at offset `0x185D1` to make sure the table has the out-of-order column. That function finds a column with a binary search on the column's whole tag (`0x186FB`), which assumes the columns are in order, and adds a column it doesn't find to the table (`0x189E8`). Asked for the out-of-order column, the search doesn't find it, so MSPST32 adds the column again. To add it, it needs the size of the column's type, from the function at `0x18BC9`, which knows only the types MS-OXCDATA defines. For any other type the add fails with `0x80040817`. A column of a known type is added again, and the table is read. A column that is in order is found, so its type isn't looked up. The differential fuzzer found this in one copy of Outlook 2007's samples.

PstReader reads the table, and `FileCheck` reports the column as out of order and as of a type a table can't hold. `versions.py`'s `column_out_of_order_undefined_type` checks each version.

### A row's cell existence block past the end of the row

No version checks that a table's `rgib[TCI_1b]`, where each row's cell existence block starts, is inside the row, so each reads the bits from whatever is past it ([OutlookBugs.md](OutlookBugs.md#a-rows-cell-existence-block-past-the-end-of-the-row-is-read-from-outside-the-row)). What they find there comes from the process's heap, so it differs between versions and with the other DLLs loaded. With Top of Personal Folders' hierarchy table changed this way, Outlook 97 and 98 list its folders for two of the three values that `versions.py` tries, and Outlook 2000, 2002 and 2003 for none. Outlook 2007 refuses the file for two of them, with `MAPI_E_COLLISION` (`0x80040604`), and doesn't list the folders for the third. PstReader reports the table as damaged. `StructureDamageTests.testCellExistenceBlockPastTheRowIsAnError` checks this, and `versions.py`'s `cell_existence_block_42`, `_52` and `_256` check each version.

### A column whose iBit is past the cell existence block

A column's `iBit` is its bit in each row's cell existence block, which has a bit for each column ([MS-PST] 2.3.4.2). With a column of the Enron sample's root folder hierarchy table given an `iBit` of `0x80`, Outlook 97 to 2002 read the file, Outlook 2003's MSPST32 refuses it at logon with `MAPI_E_EXTENDED_ERROR` (`0x80040119`), and Outlook 2007 crashes in its MAPI, `OLMAPI32.DLL`, at offset `0x2A2997`, with the stack already damaged. The differential fuzzer found this in one copy.

PstReader reports the table in the folder's `subfoldersError` (`invalidCEBBit`), and `FileCheck` reports the column. `StructureDamageTests.testColumnBitPastTheCellExistenceBlock` checks this, and `versions.py`'s `column_ibit_past_ceb` checks each version.

### A GUID value of the wrong size

Given a `PT_CLSID` property whose value isn't 16 bytes, Outlook 97's, 98's and 2000's `GetProps` return a pointer made of the value's first bytes, which crashes the program that reads it. Outlook 2002's and 2007's `GetProps` crash themselves, in the C run-time's `memcpy`, before they return, and Outlook 2003's crashes in `MSMAPI32.DLL` ([OutlookBugs.md](OutlookBugs.md#a-guid-value-of-the-wrong-size-gives-a-pointer-made-of-its-bytes)). PstReader reports the value as an error (`invalidPropertySize`) and reads the object's other values. `versions.py`'s `guid_wrong_size` checks each version.

### A stored error value

Given a property stored with the type `PtypErrorCode` (`0x000A`), Outlook 97, 98 and 2000 give its value as 0 ([SpecDifferences.md](SpecDifferences.md#error-values)). In Outlook 2002, 2003 and 2007, `GetProps` on the object fails with `MAPI_E_INVALID_PARAMETER` ([Asking for every property](#asking-for-every-property)). PstReader gives the stored value, and `FileCheck` reports the property (`unstoredPropertyType`). `versions.py`'s `error_code` checks each version.

### A value that can't be read

When MSPST32 can't read a message's `PidTagBody` stored in a subnode, because the subnode's data block isn't in the file, `GetProps` on the message fails with `MAPI_E_EXTENDED_ERROR` (`0x80040119`) in Outlook 97 to 2002. Outlook 97, 98 and 2000 do the same for `PidTagHtml` (`0x1013`). Outlook 2002's gives `PidTagHtml` as `PT_ERROR` with `MAPI_E_EXTENDED_ERROR`, and returns the message's other properties with `MAPI_W_ERRORS_RETURNED`. Outlook 2003's and 2007's do that for both, and for `PidTagRtfCompressed` (`0x1009`), which Outlook 97 to 2002 also treat as they treat `PidTagBody`. Outlook 2007's also gives `PidTagRtfInSync` as `PT_ERROR` with the same error, whether the message stores it or not, and Outlook 2003's gives it as true. The differential fuzzer found this in a copy of `farnulfo/pst-exp/sample2.pst` whose BBT had lost the block holding a message's HTML, and in copies of Outlook 2003's samples with damaged subnode BTrees and data trees.

PstReader reports any value it can't read as an error for that property alone and reads the message's other properties, as Outlook 2003 and 2007 do. PstReader gives `PidTagRtfInSync` as Outlook 2007 does. `StructureDamageTests.testHtmlWhoseBlockIsMissingIsAnErrorForThatPropertyAlone`, `testRtfInSyncIsAnErrorWhenTheRtfBodyCannotBeRead`, `testStoredRtfInSyncIsAnErrorWhenTheRtfBodyCannotBeRead` and `testXBlockWithTooManyEntries` check this, and `versions.py`'s `html_unreadable`, `rtf_unreadable`, `stored_rtf_in_sync_rtf_unreadable` and `body_unreadable` check each version.

### A Unicode string in an ANSI file

No version writes a `PT_UNICODE` (`0x001F`) property to an ANSI file. Outlook 97, 98 and 2000 refuse one, and Outlook 2002, 2003 and 2007 store it as `PT_STRING8`. Given Deleted Items' comment stored with the type `PT_UNICODE`, Outlook 97's, 98's and 2000's `GetProps` read its 20 bytes as 10 UTF-16 characters. Outlook 2002's, 2003's and 2007's give it as `PT_ERROR` with `MAPI_E_NOT_FOUND`, and give the folder's other properties. Outlook 2002 and 2003 do the same with `PT_MV_UNICODE` (`0x101F`), where the other versions give `MAPI_E_NOT_ENOUGH_MEMORY` for the comment, whose bytes don't make a multi-valued property. PstReader reads a `PT_UNICODE` value as Outlook 97 to 2000 do, and reports the `PT_MV_UNICODE` one as an error (`invalidMultiValuedProperty`). `StructureDamageTests.testUnicodeStringInAnAnsiFileIsReadAsUtf16` checks this, and `versions.py`'s `unicode_in_ansi` checks each version.

### A property stored with another type

Every version reads the properties [MS-PST] requires of a folder, message or attachment with the type MS-PST gives them, and gives `MAPI_E_NOT_FOUND` for one stored with another type, such as a message's `PidTagSearchKey` stored as `PT_STRING8`. A message whose `PidTagMessageFlags` has another type can't be read: its `GetProps` fails with `MAPI_E_CORRUPT_STORE`. Other properties, such as a folder's comment or any named property, are given with the type they're stored with.

The versions differ for a message's bodies:

- Outlook 97 to 2002 give a `PidTagBody` stored as binary as it's stored. Outlook 2003 and 2007 give `MAPI_E_NOT_FOUND`, and do the same for a `PidTagRtfCompressed` stored as a string.
- `PidTagHtml` was first defined as a string, `PR_BODY_HTML` (`0x1013001E`). Outlook 97 to 2002 give one stored that way as a string. Outlook 2003 and 2007 give it as binary, and also give a plain text and an RTF body made from it.
- Given a binary `PidTagHtml`, Outlook 2002 gives it as `PT_STRING8`, and the other versions as binary.

PstReader gives no value for a body stored with another type, as Outlook 2003 and 2007 do, except that it gives a `PidTagHtml` stored as a string as it's stored, as Outlook 97 to 2002 do. [README.md](README.md#calculated-properties) describes the rest. `CalculatedPropertyTests.testRequiredPropertyOfAnotherTypeHasNoValue` and `testDisplayNamesAndBodiesOfAnotherType` check PstReader, and `versions.py`'s `required_of_another_type`, `message_flags_of_another_type`, `body_of_another_type`, `html_as_string` and `html_as_binary` check each version.

### Asking for every property

A client asks `IMAPIProp::GetProps` for every property of an object by giving no tag array. In Outlook 97, 98 and 2000, MSPST32 answers that call itself. In Outlook 2002 and 2003, `MSMAPI32.DLL` answers it for a folder or message from a PST: it gets the object's list of properties with `GetPropList`, and asks `GetProps` for the properties in that list. Outlook 2007 gives the same outcomes as Outlook 2002 and 2003 in each case below.

In every version, `GetPropList` lists each property as it is stored, and `GetProps` refuses a tag array with `MAPI_E_INVALID_PARAMETER` (`0x80070057`) when one of its tags has an undefined type, `PT_NULL` (`0x0001`) or `PT_ERROR` (`0x000A`), or the property ID `0x0000` or `0xFFFF`. So when an object has a stored property like that, Outlook 2002, 2003 and 2007 can't give any of its properties, where Outlook 97, 98 and 2000 give them all, including the damaged one. A client can still ask them for the object's other properties by naming them. The differential fuzzer's copies, run with both versions, had 25 objects that Outlook 2000 read and Outlook 2002 couldn't, for this reason.

The same code in `MSMAPI32.DLL` doesn't check whether `GetPropList` succeeded. For a folder whose property context MSPST32 can't read, that crashes Outlook 2002 and 2003 ([OutlookBugs.md](OutlookBugs.md#asking-outlook-2002s-mapi-for-every-property-of-an-object-whose-properties-cant-be-read-crashes-it)). Outlook 2007's `OLMAPI32.DLL` has the same code. It refuses the file `folder_properties_unreadable` makes from Outlook 97's sample, with `MAPI_E_CORRUPT_STORE`, and crashes on the copy of its own sample that `top_folder_properties_unreadable` makes, whose Top of Personal Folders' properties can't be read. For a message, `GetProps` fails with `MAPI_E_CORRUPT_STORE`, as in the other versions.

PstReader reads every property it can, and reports the others, as Outlook 97, 98 and 2000 do. `versions.py`'s `undefined_type`, `property_id_zero`, `error_code`, `folder_properties_unreadable` and `top_folder_properties_unreadable` check each version.

### Crashes at different addresses

The crashes in [OutlookBugs.md](OutlookBugs.md) are in the same code in each version, at different offsets. `versions.py`'s `zero_row_size`, `string_column_cb_data`, `root_folder_properties` and `top_folder_properties_unreadable` check the offset of each in each version. Outlook 2003's, 2007's and 2010's `MSPST32.DLL` have the compiler's stack buffer checks, so for `string_column_cb_data` they end the process instead of writing through the overwritten pointer: Outlook 2003's with `ERROR_STACK_BUFFER_OVERRUN`, and Outlook 2007's and 2010's with `STATUS_STACK_BUFFER_OVERRUN`.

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

Outlook 2007, compared with Outlook 2003:

- It imports MAPI's functions from `OLMAPI32.DLL`, and has the string `olmapi32.dll` instead of `msmapi32.dll`. It imports the C run-time from `MSVCR80.DLL` instead of `MSVCRT.DLL`, including the functions with a `_s` suffix that check their buffers' sizes, such as `wcscpy_s` and `vswprintf_s`, and `memcpy` and `memset` again.
- It delay-loads `OLE32.DLL`, `OLEAUT32.DLL`, `SHLWAPI.DLL` and `EXSEC32.DLL`. Outlook 2003's imports `OLE32.DLL` directly and delay-loads only `MSO.DLL`.
- It imports Windows' critical section functions again, instead of MAPI's `DDCS_` functions, and Windows' thread and wait functions, such as `CreateThread`, `OpenThread`, `CreateEventW`, `WaitForMultipleObjects` and `MsgWaitForMultipleObjectsEx`. From MAPI it imports `HrRunFnOnThreadEx`, `HrRunFnOnThreadWait`, `HrCreateShutdownObj` and the throttle functions (`HrCreateThrottleManager`, `EnterThrottleSupplier` and others), and no longer imports `HrCreateThreadManager` or `HrRunFnOnThreadAsync`.
- It imports the service control manager's functions (`OpenSCManagerA`, `OpenServiceW`, `QueryServiceConfigW` and `CloseServiceHandle`), has the string "Windows Search", and exports `ShutdownSearchIndexer`. As it opens a file, it opens the Windows Search service, `WSearch`, to see whether it's installed. It also imports `GetLastInputInfo`, which tells how long the user has been idle.
- It imports the event log functions `RegisterEventSourceA`, `ReportEventW` and `DeregisterEventSource`, and reads the file with overlapped I/O (`GetOverlappedResult`).
- It has the registry keys `Software\Microsoft\Office\12.0\Outlook\PST` and `Software\Policies\Microsoft\Office\12.0\Outlook`, and not the 11.0 keys.
- Its code has `PidTagPstHiddenCount` (`0x66350003`), `PidTagPstHiddenUnread` (`0x66360003`) and `PidTagLatestPstEnsure` (`0x66FA0003`), which Outlook 2003's doesn't.

The Inbox Repair Tool doesn't use MSPST32. Outlook 2000's and 2002's CDs have the same `SCANPST.EXE`, 5.5.2174.0, as Outlook 98's ([OutlookBugs.md](OutlookBugs.md#the-inbox-repair-tool-an-slblock-or-xblock-with-too-many-entries-crashes-it)). Outlook 2003's DVD has a new program, `SCANPST.EXE` 11.0.5510, which checks ANSI files with `SCNPST32.DLL` and Unicode files with `SCNPST64.DLL`, and uses Outlook 2003's MAPI. Its findings on undamaged files are described under [Valid files](#valid-files). Its crash on an SLBLOCK with too many entries is the old program's, in new code, and its Unicode DLL crashes on an XBLOCK with too many entries too.
