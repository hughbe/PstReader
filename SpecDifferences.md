# Where Outlook differs from MS-PST

[MS-PST] describes the file format, and Outlook's Personal Folders provider, `MSPST32.DLL`, writes and reads the files. This page lists where the two disagree, and where Outlook stores data MS-PST doesn't describe. The findings come from the sample files in `Tests/PstReaderTests/Resources`, from running Outlook 97's to 2007's MSPST32 with [`Tools/Outlook`](Tools/Outlook/README.md), and from giving Outlook 97's MSPST32 files written by [`Tools/Generate`](Tools/Generate/README.md). Section and note numbers are those of [MS-PST] revision 11.2 (18 February 2025). [OutlookBugs.md](OutlookBugs.md) lists the damage that crashes MSPST32.

## The header

### `dwReserved1` and `dwReserved2` say the file is open

MS-PST 2.2.2.6 says implementations SHOULD NOT modify `dwReserved1` and `dwReserved2`. Its notes 9 and 10 say Outlook 2003 to 2013 use them "for implementation-specific data".

Outlook uses them as a mark that the file is open, and has since Outlook 97. MSPST32 writes two nonzero values there when it opens a file, and zeros when it closes it. A file that still has them set was copied while Outlook had it open, or Outlook stopped without closing it. 23 of the 120 sample PSTs and OSTs are marked, from Outlook 97 files to Outlook 2013 OSTs. So is the example header in MS-PST section 3.1, with `0x0000075C` and `0x0B997BD0`.

Notes 9 and 10 warn that changing the values can stop Outlook reading the file. A stale mark doesn't stop Outlook 97, 98, 2000 or 2002: they open the file as any other, write their own values, and clear them on closing. In files they write, `dwReserved1` is `0x58` and `dwReserved2` changes with each open. Outlook 2003's MSPST32 writes `0x40` in `dwReserved1`. If a client still holds the store, or a folder, message or table opened from it, when MAPI shuts down, Outlook 2003 closes the store without clearing the mark.

PstReader ignores the mark when it reads a file. `FileCheck` reports it as `markedOpen`.

### A token after the header

MSPST32 keeps a list of the processes that have each PST open, with each one's handle to the file. When it opens a file the list already has, it checks whether the two handles are to the same file:

1. It duplicates the other process's handle and reads the header through it.
2. If `dwReserved1` and `dwReserved2` are the ones it has for the open store, it writes 16 bytes through that handle.
3. It reads the 16 bytes back through its own handle.

It leaves the 16 bytes in the file:

| Offset | Size | Value |
|---|---|---|
| 0 | 4 | `GetTickCount()` when it checked |
| 4 | 4 | `dwReserved2` |
| 8 | 4 | the address of the structure in which MSPST32 keeps the open store's `dwReserved1` and `dwReserved2` |
| 12 | 4 | the duplicated handle |

An ANSI file has them at offset `0x200`, just after its 512-byte header. A Unicode file has them at `0x238`, the first multiple of 8 after its 564-byte header. MS-PST describes nothing between the header and the first AMap, at `0x4400`. In Outlook 97's `MSPST32.DLL` the check is the code around RVA `0x21400`, and the list is added to at RVA `0x21050`.

19 of the sample files have a token, ANSI and Unicode. The `password` samples in `Resources/outlook97`, `outlook98`, `outlook2000` and `outlook2002` have one because setting the password reopens the file while MAPI still has it open, so their tick count, address and handle come from the machine that made them. Outlook 2003's `password` samples have no token. PstReader doesn't read the token.

## The node database

### A BID's reserved bit

MS-PST 2.2.2.2 says writers MUST set a BID's reserved bit to zero, and its note 4 says Outlook 2003 to 2013 use the bit "for implementation-specific data". Outlook 97, 98, 2000 and 2002 set it in some of the BIDs that XBLOCKs, XXBLOCKs and SLBLOCKs hold, and in page BIDs, which they count up one at a time. They never set it in an NBT entry, a BBT entry or a block trailer. MSPST32 ignores the bit in an NBT entry's `bidData`, except that Outlook 2007's refuses a table context whose `bidData` has it set: `HrQueryAllRows` on the table fails with `0x80040881`. It reads a property context whose `bidData` has the bit set, as Outlook 97 to 2003 read both. No version can find a block whose BBT key has the bit set, and neither can PstReader, which ignores the bit in `bidData`, as MS-PST says readers must. `versions.py`'s `table_bid_reserved_bit` checks each version. `FileCheck` checks only the three places Outlook never sets it.

### Padding in NBT and BBT entries

MS-PST 2.2.2.7.7.3 and 2.2.2.7.7.4 say a Unicode BBT entry's and NBT entry's `dwPadding` MUST be zero. Outlook 2003's MSPST32 writes other values there, in every sample file it made, and so do the other writers of nearly every Unicode file in the test resources. PstReader ignores `dwPadding`, and `FileCheck` doesn't check it. MS-PST 2.2.2.7.7.4 also says an NBT entry's NID is a 4-byte NID extended to 8 bytes, and every Unicode file in the test resources has zeros in those 4 bytes, so `FileCheck` reports an NBT entry or intermediate page key that doesn't.

### A page trailer's BID

MS-PST 2.2.2.7.1 gives a page trailer's `bid` as the BID of the page, but doesn't say it must be the BID in the header's or parent page's BREF that points to the page. MSPST32 refuses a file where they differ, with `MAPI_E_CORRUPT_STORE` (`0x80040600`). Aspose.Email writes files like this. PstReader reads them, and `FileCheck` reports them as `pageBidDiffers`.

### How deep a BTree can be

MS-PST 2.2.2.7.7 says the NBT and BBT use "a general BTree implementation that supports up to 8 intermediate levels", which would allow a root page with a `cLevel` of 8. Outlook 97's MSPST32 reads a BTree whose root page has a `cLevel` of 7, eight levels of pages in all, and refuses one whose root has a `cLevel` of 8 with `MAPI_E_CORRUPT_STORE`. PstReader reads the same BTrees as MSPST32, and refuses a deeper one as `bTreeTooDeep`.

### NID types and heap types MS-PST doesn't define

Outlook 2007's MSPST32 adds nine nodes to every file it opens. Six have NID types MS-PST 2.2.2.1 lists: the All Messages search folder (`0x723`) and its contents table (`0x730`), and the internal nodes `0x281`, `0x2A1`, `0x321` and `0xC01`. The other three, `0x6B6`, `0x6D7` and `0x6F8`, have the NID types `0x16`, `0x17` and `0x18`, which MS-PST doesn't list. Each is a table context. `0x6B6`'s columns are `PidTagReplChangenum`, `0x0E37` (binary), `PidTagReplFlags`, `PidTagLtpRowId` and `PidTagLtpRowVer`. The row indexes of `0x6D7` and `0x6F8` have 4-byte entries in an ANSI file, which MS-PST 2.3.4.3 doesn't allow, and which no version of MSPST32 accepts in a folder's table: it can't open the table, with `MAPI_E_CORRUPT_STORE` (`versions.py`'s `row_index_entry_size`). Node `0xC01` is a heap with the client signature `0x9C`, which MS-PST 2.3.1.2 reserves. Outlook 2007's MSPST32 reads it as it logs on, and refuses the file with `MAPI_E_FAILONEPROVIDER` (`0x8004011D`) when the heap's `hidUserRoot` isn't an HID or names no allocation. Outlook 97 to 2003 don't read it, and Outlook 2010 opens such a file (`versions.py`'s `reserved_heap_user_root`). PstReader doesn't read these nodes to open a file. `FileCheck` checks the heap of any internal node whose heap has a client signature MS-PST reserves by MS-PST's rules for every heap (2.3.1), including that `hidUserRoot` names an allocation (`FileCheckTests.testHeapOfAReservedTypeWhoseUserRootIsInvalid`). In every file Outlook 2007 or later wrote, `0xC01`'s user root is a 4-byte HID that names a BTH with 16-byte keys and 4-byte data. Outlook 2007 writes records in that BTH, and Outlook 2010 leaves it empty. Outlook 2010's Inbox Repair Tool stops its scan with "An error has occurred which caused the scan to be stopped" when the HID or the BTH header is changed. `FileCheck` checks that `0xC01`'s heap has the client signature `0x9C` and a user root, that the user root is 4 bytes and holds an HID, and that the BTH it names can be read with those sizes. `FileCheckTests.testNode0xC01` checks this. Outlook 2010's MSPST32 adds the same nodes, except All Messages (`0x723` and `0x730`), and two more internal nodes. `0xE01` is a heap with the client signature `0xCC`, which MS-PST 2.3.1.2 also reserves, and lists the NID of each message in the file. `0xE41` has no data. `FileCheck` checks `0xE01`'s heap in the same way (`FileCheckTests.testOutlook2010sHeapOfAReservedType`). Outlook 2007's MSPST32 also reads the tables in `0x6B6`, `0x6D7` and `0x6F8` as it logs on. In the fuzz campaigns, it refused or crashed on copies with a change in one of them, such as a TCINFO's `rgib[TCI_bm]` set to 0 or a `hnidRows` that names no data. `FileCheck` reads a node whose NID type MS-PST doesn't define as the context its heap's client signature names, as it reads an internal node, and accepts 4-byte row index entries in those nodes' tables. `FileCheckTests.testTableInANodeOfAnUndefinedType` checks this. Every file Outlook 2007 or later wrote gives these three tables the same columns: `0x6B6` has `0x0E33`, `0x0E37`, `0x0E38`, `PidTagLtpRowId` and `PidTagLtpRowVer`; `0x6D7` has `PidTagMessageClass`, `0x0E30`, `0x0E31`, `0x0E33`, `0x0E34`, `0x0E38`, `0x0E3E`, `PidTagLtpRowId` and `PidTagLtpRowVer`; and `0x6F8` has `0x0E33`, `PidTagLastModificationTime`, `PidTagLtpRowId` and `PidTagLtpRowVer`. Outlook 2010's Inbox Repair Tool reports a table in one of these nodes whose heap has the wrong `bSig` or that lacks one of its columns. `FileCheck` reads these three nodes as tables whatever their heap header says, so that a heap it can't read is reported, and requires those columns. `FileCheckTests.testColumnsOfTheTablesInNodesOfUndefinedTypes` checks this.

### Data trees whose blocks aren't full

MS-PST 2.2.2.8.3.2 doesn't say how much data each block of a data tree holds. Outlook fills every block but the last, and Outlook 97's MSPST32 reads a data tree as if each block but the last were full. Given one whose blocks hold less, it returns the wrong bytes for the value: a 3,581-byte binary value in blocks of 100 bytes came back as 120 zeros. It also needs each XBLOCK an XXBLOCK names, but the last, to be full. It can't open a value whose XXBLOCK names XBLOCKs that aren't, and refuses to open a file whose heap is in one, with `MAPI_E_CORRUPT_STORE`. Outlook fills each XBLOCK with 2,043 BIDs in an ANSI file, so it writes an XXBLOCK only for a value over 16 MB. MS-PST 2.3.1.6.2 allows a heap in an XXBLOCK. PstReader reads each block's own data, and any XBLOCKs an XXBLOCK names.

## Lists, tables and properties

### Heaps whose blocks aren't full

MS-PST 2.3.1 doesn't say a heap's blocks but its last must be full. Outlook pads each of them to the full block size, and Outlook 97's MSPST32 needs it. It refuses to open a file whose heaps have blocks that aren't padded, with `MAPI_E_EXTENDED_ERROR` (`0x80040119`), and refuses a table whose heap has one with `MAPI_E_CORRUPT_STORE`. PstReader reads these heaps.

### BTHs with more than one index level

MS-PST 2.3.2.1 allows a BTH any number of index levels. Outlook 97's MSPST32 reads a BTH whose `bIdxLevels` is 0 or 1, and refuses a table whose row index has a `bIdxLevels` of 2 or more with `MAPI_E_CORRUPT_STORE`. In an ANSI file, Outlook would need over 266,000 rows in a table to write a third level. PstReader reads any number of levels.

### An HNID below 0x20

MS-PST 2.3.3.2 makes an HNID whose low 5 bits aren't `NID_TYPE_HID` the NID of a subnode, and HID 0 an empty value. Outlook's MSPST32, from 97 to 2007, reads every HNID below `0x20`, whose index is 0, as an empty value, whatever its type bits: a string stored with the HNID `0x1` is an empty string. An HNID of `0x21` names a subnode, and an object without that subnode can't be read. Outlook writes only HID 0 for an empty value. PstReader reads an HNID below `0x20` as Outlook does, and `FileCheck` reports one that isn't 0 (`emptyValueHnid`). `StructureDamageTests.testHnidBelow0x20IsAnEmptyValue` checks this, and `versions.py`'s `comment_hnid_1` checks each version.

### Tables with more columns than a TCINFO holds

The All Messages search folder's contents table (`0x730`), which Outlook 2007 adds to every file, has 49 columns. Its heap has the client signature `0xAC`, which MS-PST 2.3.1.2 reserves, and holds a 40-byte header in place of a TCINFO, with the column definitions in a subnode (libpff's "ac table"). Each column whose values are variable-size keeps them in a subnode of its own, a heap with the client signature `0xA5`, and a value too large for that heap, such as a 3,302-byte `PidTagDisplayTo`, in a subnode of that subnode. The row index has 4-byte entries in an ANSI file too. PstReader reads these tables. `RobustnessAndMessagingTests.testOutlook2007AllMessagesFolder` and `testSearchContentsTableWithMoreColumnsThanTCINFOHolds` check this.

### A receive folder table row without a message class

MS-PST 2.4.1 lists the receive folder table's columns, but doesn't say which cells a row must have. Every version of Outlook's MSPST32, from 97 to 2007, refuses a file whose receive folder table has a row without a `PidTagMessageClass` cell, with `MAPI_E_NOT_FOUND` (`0x8004010F`) as it logs on. An empty message class is a value, and the table's first row has one. A row without its other cells, `0x6605` and the row ID columns, doesn't stop it. PstReader refuses such a file (`PstReadError.missingCell`), and `FileCheck` reports the row. `StructureDamageTests.testReceiveFolderRowWithoutMessageClassIsRefused` checks this, and `versions.py`'s `receive_folder_row_without_class` checks each version.

### Error values

MS-PST doesn't mention `PtypErrorCode`, which MS-OXCDATA 2.11.1 defines as 4 bytes, so a property context or table can store one as it stores any other 4-byte value. No version of MSPST32 from Outlook 97 to 2002 keeps the value:

- When a client sets one with `SetProps`, MSPST32 reports no problem, but doesn't write it to the file.
- When a file another program wrote has one, Outlook 97's, 98's and 2000's MSPST32 give it as 0 (`S_OK`), whatever is stored. Each gave 0 for nine stored values from `0x00000000` to `0xFFFFFFFF`, on the message store, a folder, a message, a recipient table row and an attachment. Asked for every property, Outlook 2002's `GetProps` gives none of a folder's or message's properties when one is stored this way, failing with `MAPI_E_INVALID_PARAMETER` ([OutlookVersions.md](OutlookVersions.md#asking-for-every-property)), and Outlook 2002 refuses a store whose root folder has one. [`Tools/Outlook/versions.py`](Tools/Outlook/versions.py)'s `error_code` checks each version.

None of the 120 PSTs and OSTs in `Tests/PstReaderTests/Resources` has one in a property context. PstReader gives the stored value, and `FileCheck` reports the property (`unstoredPropertyType`). `StructureDamageTests.testStoredNullOrErrorTypeIsReported` checks this.

## The messaging layer

- MS-PST 2.4.5.1.1 lists `PidTagMessageStatus` as a property every message has, but 2.5.2.3 and 2.5.3.1 say to read it from the folder's contents table, and Outlook stores it only there.
- MS-PST 2.4.5.3 says every message has a recipient table, but Outlook writes none for a message without recipients.
- Outlook leaves a contents table column for a named property ID its Name-to-ID-Map doesn't have, with no value in any row, as in `Outlook98Backup.pst` and the EDRM Enron `sample.pst`.
- MS-PST's lists of a table's columns include ones Outlook 2000 and 2003 added, such as the replication columns (`0x0E30`, `0x0E33`, `0x0E34`, `0x0E38`) and a hierarchy table's `PidTagContainerClass`. Files from Outlook 97 to 2002 don't have them.
- MS-PST 2.4.3.1 doesn't list `PidTagPstPassword` among the message store's required properties, and 2.4.3.3 describes it only for a file with a password. MSPST32 refuses a PST whose message store doesn't store it as a `PtypInteger32`: logon fails with `MAPI_E_LOGON_FAILED`. Every PST in the test resources stores it, as 0 when there's no password. `versions.py`'s `no_password` checks each version.
- MS-PST 2.4.1 lists the receive folder table (NID `0x62B`) among the nodes every PST has, but doesn't say which columns it has. MSPST32 refuses a PST whose receive folder table doesn't have `PidTagMessageClass` with the file's string type (`0x001A001E` in an ANSI file, `0x001A001F` in a Unicode one) and the column `0x66050003`. Outlook 97 to 2003 refuse it with `MAPI_E_EXTENDED_ERROR`, and Outlook 2007 with `MAPI_E_NOT_FOUND` (`0x8004010F`). It doesn't check `PidTagLtpRowId`'s or `PidTagLtpRowVer`'s type. `versions.py`'s `receive_folder_column` checks each version.
- MSPST32 reads the properties MS-PST 2.4.4.1.1, 2.4.5.1.1 and 2.4.6.2.1 require with the types MS-PST gives them, and gives `MAPI_E_NOT_FOUND` for one stored with another type ([OutlookVersions.md](OutlookVersions.md#a-property-stored-with-another-type)).
- MS-PST 2.4.8.6.2.1 requires a search contents table to have `PidTagExchangeRemoteHeader` (`0x0E2A`) and `PidTagLastModificationTime` (`0x3008`). Outlook's from 97 to 2003 have neither. Outlook 2007's have both.
- Outlook leaves a search folder's `PidTagContentCount` and `PidTagContentUnreadCount`, and its search contents table's rows, out of date: `hughbe_Outlook.pst` and Aspose.Email's `aspose_Outlook.pst` have rows whose message size and flags differ from the message's. MS-PST 2.4.8.6 doesn't say how a search folder is kept up to date.
- MS-PST 2.4.1 and 2.4.8.4 describe the search activity list and search domain object as lists of folders' NIDs, but Outlook's search domain objects name folders that aren't in the file. Outlook 2003's search activity lists leave out the Content.Filter search folder it adds, and Outlook 2007's leave out the All Messages search folder (`0x723`) it adds. Its search management queues hold SUDs of type `0x0012`, which MS-PST 2.4.8.1.1 doesn't list, and its search gatherer queues hold items that aren't the 20-byte SUDs 2.4.8.5.1 describes.
- MSPST32 calculates some properties differently from MS-PST 2.5. The README's [calculated properties](README.md#calculated-properties) section lists them, and which one PstReader follows.

[MS-PST]: https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-pst/141923d5-15ab-4ef1-a524-6dce75aae546
