# Outlook bugs

These are bugs in Outlook's own PST code, found by comparing PstReader with it. PstReader doesn't copy them: each section says what PstReader does instead, and which test checks it.

They were found by running the Personal Folders provider and Inbox Repair Tool from the Outlook 97, 98 and 2000 CDs and the Office XP CD, which has Outlook 2002, with the scripts in [`Tools/Outlook`](Tools/Outlook/README.md). Outlook 97, 98 and 2000 have every one of them except the last, in the same code at different offsets. Outlook 2002 has them too, though two of them have other effects, and the last is only in Outlook 2002's MAPI:

| Bug | Outlook 97 | Outlook 98 | Outlook 2000 | Outlook 2002 |
|---|---|---|---|---|
| [A table whose row size is 0](#a-table-whose-row-size-is-0-crashes-mspst32) | `MSPST32.DLL` 5.0.1457.3 `0x40980` | `MSPST32.DLL` 5.5.2175.1 `0x3FB1F` | `MSPST32.DLL` 5.5.2817.0 `0x1FBCF` | `MSPST32.DLL` 10.0.2623 `0x1D9F8` |
| [A root folder whose properties can't be read](#a-root-folder-whose-properties-cant-be-read-crashes-mapi32) | `MAPI32.DLL` 5.0.1457.3 `0x3A095` | `MAPI32.DLL` 5.5.2174.0 `0x38AF4` | `MSMAPI32.DLL` 5.5.2814.0 `0x49D4F` | `MSMAPI32.DLL` 10.0.2625 `0x4C276` |
| [A string column with a large cbData](#a-string-column-with-a-large-cbdata-overflows-mspst32s-stack) | `MSPST32.DLL` `0x19824` | `MSPST32.DLL` `0x19961` | `MSPST32.DLL` `0xE321` | `MSPST32.DLL` `0x9536` |
| [A GUID value of the wrong size](#a-guid-value-of-the-wrong-size-gives-a-pointer-made-of-its-bytes) | `MSPST32.DLL`'s `GetProps` | `MSPST32.DLL`'s `GetProps` | `MSPST32.DLL`'s `GetProps` | `MSVCRT.DLL` 6.00.8397.0 `0x16AB`, in `GetProps` |
| [A row's cell existence block past the end of the row](#a-rows-cell-existence-block-past-the-end-of-the-row-is-read-from-outside-the-row) | `MSPST32.DLL` | `MSPST32.DLL` | `MSPST32.DLL` | `MSPST32.DLL` |
| [A data tree with a large lcbTotal](#a-data-tree-with-a-large-lcbtotal-returns-memory-it-never-filled) | `MSPST32.DLL` | `MSPST32.DLL` | `MSPST32.DLL` | `MSPST32.DLL` |
| [A property of an undefined type](#a-property-of-an-undefined-type-is-looked-up-past-the-end-of-mspst32s-type-table) | `MSPST32.DLL` `0x3EA17` | `MSPST32.DLL` `0x3DD64` | `MSPST32.DLL` `0x1F245` | `MSPST32.DLL` `0x2015A` |
| [A subnode block with too many entries](#the-inbox-repair-tool-a-subnode-block-with-too-many-entries-crashes-it) | `SCANPST.EXE` 5.0.1457.3 `0x13CFC` | `SCANPST.EXE` 5.5.2174.0 `0x13E9A` | `SCANPST.EXE` 5.5.2174.0 `0x13E9A` | `SCANPST.EXE` 5.5.2174.0 `0x13E9A` |
| [Every property of an object whose properties can't be read](#asking-outlook-2002s-mapi-for-every-property-of-an-object-whose-properties-cant-be-read-crashes-it) | | | | `MSMAPI32.DLL` 10.0.2625 `0x11FE2` |

The offsets are in each file's image, where the crash happens. The sections below give Outlook 97's code and offsets, except where they say otherwise. In Outlook 2000 and 2002, MAPI itself is in `MSMAPI32.DLL`, which `MAPI32.DLL` loads.

## A table whose row size is 0 crashes MSPST32

The bug is in `MSPST32.DLL` 5.0.1457.3, Outlook 97's Personal Folders provider, at offset `0x40980` in its image. When MSPST32 loads a table context, it divides 8,180, the number of data bytes in an ANSI block, by the table's row size to get the number of rows in each block. The row size is the TCINFO's `rgib[TCI_bm]` ([MS-PST] 2.3.4.1), and MSPST32 doesn't check that it isn't 0:

```nasm
mov   cx, word ptr [eax + 8]      ; rgib[TCI_bm], the row size
mov   eax, 0x1FF4                 ; 8,180
cdq
mov   word ptr [esi + 0xEC], cx
and   ecx, 0xFFFF
idiv  ecx                         ; divide error if the row size is 0
mov   word ptr [esi + 0xEE], ax   ; rows per block
```

Only a damaged table has a row size of 0. In a valid table, `rgib[TCI_bm]` is the offset of the cell existence bitmap, after every column, so it's at least the size of the row ID column. The block's CRC also has to be right, or MSPST32 rejects the block before reading the table.

The store opens normally. Listing the subfolders of a folder that uses the damaged table (`IMAPIContainer::GetHierarchyTable`) raises a divide-by-zero exception (`0xC0000094`). Neither MAPI32 nor MSPST32 has an exception handler active at that point, so it goes to the program that called MAPI, which crashes unless it catches it. MSPST32 was run on 27 files with this damage: 9 sample files, each with one of 3 tables damaged. It crashed on all 9 where the damaged table was the shared hierarchy table. In the other 18, the damaged table was a template it never opened.

PstReader throws `PstReadError.invalidRgib` for that table, which a folder reports in `subfoldersError`, and reads the rest of the file normally.

The sample `Tests/PstReaderTests/Resources/outlook97/outlook97_zero_row_size.pst` is `outlook97_attachments.pst` with one byte changed, at offset 22,556, and `outlook98_zero_row_size.pst` and `outlook2000_zero_row_size.pst` are Outlook 98's and 2000's `attachments` samples changed the same way. That byte is the row size of the hierarchy table that every folder without subfolders shares, so the first of them, Deleted Items, crashes MSPST32. The block's CRC is recomputed, so the file passes PstReader's integrity checks too. `Tools/Outlook/generate.py zero_row_size` makes it. `StructureDamageTests.testZeroRowSizeDoesNotCrash` opens it with the default options and reads and describes every folder, message and attachment, and the tests that read every sample file read it too.

## A root folder whose properties can't be read crashes MAPI32

The bug is in `OpenMsgStore`, in the `MAPI32.DLL` from the Outlook 97 CD, at offset `0x3A095` in its image. After MSPST32 logs on, MAPI32 asks the store's root folder for its entry ID with `HrGetOneProp(PR_ENTRYID)`. When that fails, MAPI32 still calls a method on the interface pointer the call was meant to fill, which is NULL:

```nasm
mov   ecx, dword ptr [esp + 0x18]   ; the interface, NULL after the failed call
mov   eax, dword ptr [ecx]          ; access violation
call  dword ptr [eax + 0xC]
```

Damage inside the root folder's (NID `0x122`) property context that MSPST32 can't read past, such as its heap header or BTH header, sets it off, with the block's CRC recomputed, in files other programs wrote, such as the Enron sample and `hughbe/Outlook98Backup.pst`. MSPST32 itself opens the store. In the samples Outlook 97, 98 and 2000 wrote, the same damage doesn't crash: `GetProps` on the root fails with `MAPI_E_CORRUPT_STORE`. The differential fuzzer found 40 of its first 49 crashes here; a few more came from damage to the root's hierarchy table (`0x12D`), Top of Personal Folders (`0x8022`) and the search root (`0x8062`).

`OpenMsgStore` raises an access violation (`0xC0000005`) with no handler active, so the program that called MAPI crashes.

PstReader opens the file and reports the root folder's damage in its `propertiesError`. The folders below the root still read. `StructureDamageTests.testDamagedRootFolderStillListsItsFolders` checks this.

## Asking Outlook 2002's MAPI for every property of an object whose properties can't be read crashes it

The bug is in `MSMAPI32.DLL` 10.0.2625, Outlook 2002's MAPI, at offset `0x11FE2` in its image. In Outlook 2002, `GetProps` on a folder from a PST runs code in `MSMAPI32.DLL` before MSPST32's. When the caller gives no tag array, to ask for every property, that code first gets the object's list of properties with its `GetPropList`, and uses the list without checking that the call succeeded:

```nasm
mov   eax, dword ptr [edi]         ; the object's methods
lea   ecx, [ebp - 0x14]            ; where the list goes, NULL until GetPropList sets it
push  ecx
push  dword ptr [ebp + 0x10]       ; ulFlags
push  edi
call  dword ptr [eax + 0x18]       ; GetPropList, whose result isn't checked
mov   esi, dword ptr [ebp - 0x14]  ; the list, still NULL if it failed
...
mov   eax, dword ptr [esi]         ; the list's count: an access violation
```

A folder whose property context MSPST32 can't read sets it off, such as one whose BTH header has a `bType` other than `0xB5`, with the block's CRC recomputed. Outlook 97's, 98's and 2000's `GetProps` fail on it with `MAPI_E_CORRUPT_STORE` (`0x80040600`). In Outlook 2002, `GetPropList` fails, and the access violation (`0xC0000005`) has no handler, so the program that called MAPI crashes.

PstReader lists the folder and reports its properties in `propertiesError`, and `FileCheck` reports the block. `StructureDamageTests.testFolderWhosePropertiesCannotBeReadIsListed` checks this, and [`Tools/Outlook/versions.py`](Tools/Outlook/versions.py)'s `folder_properties_unreadable` checks each version.

## A string column with a large cbData overflows MSPST32's stack

The bug is in `MSPST32.DLL` 5.0.1457.3, at offsets `0x19824` and `0x64BCA` in its image. A table's string and binary cells hold a 4-byte HNID, so a valid `TCOLDESC` for such a column has `cbData` 4 ([MS-PST] 2.3.4.2). When MSPST32 reads a row of a table it reads at logon, it copies `cbData` bytes of the cell into a 4-byte slot on its stack, without checking `cbData`. A larger `cbData` overwrites the stack after the slot, including a pointer MSPST32 then writes through.

A `cbData` of 0x84 or 0x8D sets it off, with the block's CRC recomputed, for the message class column (`0x001A001E`) of the receive folder table (`0x62B`), or for the display name column (`0x3001001E`) of the root folder's hierarchy table (`0x12D`).

MSPST32 then writes to whatever address the overwritten pointer holds. The program crashes if nothing is mapped there, and memory is silently corrupted if something is.

PstReader reads the cell as a 4-byte HNID, as MSPST32 does in tables it reads later, and reads the file normally. `StructureDamageTests.testOversizedStringColumnIsReadAsAnHnid` checks this.

## A GUID value of the wrong size gives a pointer made of its bytes

The bug is in `GetProps`, in `MSPST32.DLL` 5.0.1457.3. A `PtypGuid` value is 16 bytes, stored in the heap ([MS-OXCDATA] 2.11.1). MSPST32 doesn't check the size of the heap item before returning it, and for some values of another size it returns an `SPropValue` whose `lpguid` is made of the item's first bytes instead of pointing at them.

A property record whose type is changed to `PT_CLSID` (`0x0048`), while its value is something else, sets it off. In the fuzzer's example, Deleted Items' comment string, `"Deleted Items folder"`, gave `lpguid` = `0x656C6544`, the bytes `"Dele"`.

`GetProps` succeeds. Any program that reads the GUID dereferences that address and crashes. In Outlook 2002, `GetProps` itself crashes before it returns, in the C run-time's `memcpy` (`MSVCRT.DLL` 6.00.8397.0, at `0x16AB`). [`Tools/Outlook/versions.py`](Tools/Outlook/versions.py)'s `guid_wrong_size` checks each version.

In PstReader, a GUID value that isn't 16 bytes is an error (`invalidPropertySize`), and the object's other values still read. `StructureDamageTests.testClsidOfTheWrongSizeIsAnError` checks this.

## A property of an undefined type is looked up past the end of MSPST32's type table

The bug is in `MSPST32.DLL`, where it reads a property record ([MS-PST] 2.3.3.3). To find how the record's value is stored, MSPST32 clears the type's `MV_FLAG` and `MV_INSTANCE` bits (`0x3000`) and uses the result as an index into a table of one byte for each type from 0 to `0x107`. The byte is MSPST32's own code for the type, and a second table gives each code's storage: in the record's 4 bytes, a fixed size in the heap, a variable size, an object, or no value. MSPST32 doesn't check the type against the size of the first table. This is Outlook 2000's code:

```nasm
mov   eax, ecx                         ; the type
and   ah, 0xCF                         ; without MV_FLAG and MV_INSTANCE
test  ch, 0x10                         ; MV_FLAG
mov   dl, byte ptr [eax + 0x62A24080]  ; the table, with no check of the index
```

A property record whose type isn't one [MS-OXCDATA] 2.11.1 defines sets it off, with the block's CRC recomputed. MSPST32 reads the byte at that distance past the start of the table. What happens depends on where the table is in each version's image:

- In Outlook 97 and 98, every type reads a byte inside the image. `GetProps` returns the property, with its undefined type and an 8-byte value that depends on the byte it read. For a named property in the `named_properties` sample, types `0x0103` and `0xCF7F` gave `00 01 00 00 00 00 00 00`, and `0x8000`, `0xCF80`, `0xDF80` and `0xFFFF` gave zeros.
- In Outlook 2000, the table is `0x60` bytes further into an image the same size as Outlook 98's. A type of `0xCF80` or more, once `0x3000` is cleared, reads past the end of the image: `0xCF80` to `0xCFFF`, `0xDF80` to `0xDFFF`, `0xEF80` to `0xEFFF`, and `0xFF80` to `0xFFFF`. That raises an access violation (`0xC0000005`) with no handler active, so the program that called MAPI crashes. A type of `0xCF7F` doesn't.
- In Outlook 2002, the table is in the code section, at `0x2690`, near the start of an image of `0x80000` bytes, so every type reads a byte inside the image. No type crashes it. Outlook 2002's `GetProps` can't be asked for the property, since it refuses a tag array with an undefined type, and asked for every property it fails with `MAPI_E_INVALID_PARAMETER` ([OutlookVersions.md](OutlookVersions.md#asking-for-every-property)).

The differential fuzzer found 4 such crashes in Outlook 2000, on 4,000 copies, each with a property's type changed to `0xFFFF`: a folder's comment, a message's conversation topic and delivery time, and a named property. Outlook 97 and 98 read the same copies. Run on copies of Outlook 2002's samples, Outlook 2000 crashed on 4 more, which Outlook 2002 read. A message's subject doesn't set it off, because MSPST32 makes the subject from other properties.

PstReader leaves the property out, keeps the object's other values, and `FileCheck` reports the type (`invalidPropertyType`). `StructureDamageTests.testUndefinedPropertyTypeIsLeftOut` checks this.

## A row's cell existence block past the end of the row is read from outside the row

The bug is in `MSPST32.DLL`, in every version, where it reads a table's rows. Each row ends with its cell existence block (CEB), which has a bit for each column saying whether the row has a value for it ([MS-PST] 2.3.4.4.1). The TCINFO's `rgib[TCI_1b]` says where the CEB starts and `rgib[TCI_bm]` where the row ends ([MS-PST] 2.3.4.1). MSPST32 reads the CEB at `rgib[TCI_1b]` without checking it against the row size, so when `rgib[TCI_1b]` is at or past `rgib[TCI_bm]`, the bits come from outside the row.

A TCINFO whose `rgib[TCI_1b]` is changed sets it off, with the block's CRC recomputed. In the `attachments` sample, Top of Personal Folders' hierarchy table (NID `0x802D`) has 6 columns and 22-byte rows, with `rgib` (20, 20, 21, 22).

What MSPST32 reads depends on the bytes it finds there, which differ between versions. For a row whose bits say that its entry ID and other columns are missing, the folder can't be opened, and a program listing the table doesn't see it. No error is reported. With `rgib[TCI_1b]` set to 42, Outlook 97 and 98 list the table's four folders, and Outlook 2000 and 2002 list none; with 52, only Outlook 2000 lists them; with 256, only Outlook 97 does. With the root folder's hierarchy table (NID `0x12D`) in Outlook 2000's `named_properties` sample, which has the same columns, set to each value from 0 to 69, Outlook 97 lists the folders for 1, 21, 42, 48 to 50 and 60 to 63, Outlook 98 for 1, 21, 40, 42, 49, 50 and 60 to 63, Outlook 2000 for 1, 21 and 52, and Outlook 2002 for 1, 21 and 66. Of these, only 21 is the table's own value.

PstReader checks that the TCINFO's offsets don't decrease ([MS-PST] 2.3.4.1), so it throws `PstReadError.invalidRgib` for a CEB past the end of the row, which a folder reports in `subfoldersError`. `StructureDamageTests.testCellExistenceBlockPastTheRowIsAnError` checks this, and [`Tools/Outlook/versions.py`](Tools/Outlook/versions.py) checks each version's MSPST32 with 42, 52 and 256.

## A data tree with a large lcbTotal returns memory it never filled

The bug is in `MSPST32.DLL` 5.0.1457.3, where it reads a value stored in a data tree (an XBLOCK and its data blocks). MSPST32 allocates `lcbTotal` bytes for the value and copies each data block's contents in. When `lcbTotal` is more than the blocks hold, it copies past the end of the last block's data, returning that block's padding and trailer, and then leaves the rest of the buffer as it was allocated.

An XBLOCK or XXBLOCK whose `lcbTotal` is more than its data blocks hold sets it off, with the block's CRC recomputed. It's usually a large attachment or body.

The value has the right length, but it ends with the block trailer and then whatever that heap memory held before. Every version does this. With the `value_sizes` sample's 100,000-byte body given an `lcbTotal` of 100,100, each returns the 100,000 stored bytes, the last block's 4 bytes of padding and 12-byte trailer, and then 84 bytes of whatever that memory held. In each version, the last 76 of them are from another message's body, read earlier. [`Tools/Outlook/versions.py`](Tools/Outlook/versions.py)'s `lcb_total` checks each version.

An XBLOCK that names a smaller block in place of one of its data blocks does the same in the middle of the value. MSPST32 copies each data block to where it would start if every block before it were full, 8,180 bytes each in an ANSI file, so the rest of the smaller block's place is left as it was allocated. In two of the differential fuzzer's copies of the `attachments` sample, an entry of the 50,000-byte attachment's XBLOCK named a 40-byte or a 62-byte block. Outlook 2000 and 2002 returned the stored bytes before and after that block's place, and different bytes in it.

In PstReader, up to what the tree's blocks could hold, the value is `lcbTotal` bytes with zeros after the data. More than that is an error (`invalidLcbTotal`). Each data block is at the place MSPST32 copies it to, with zeros in the rest of a smaller block's place. `StructureDamageTests.testDataTreeLongerThanItsBlocksIsZeroFilled`, `testDataTreeLongerThanItsBlocksCouldHoldIsAnError` and `testDataBlockShorterThanTheOthersLeavesAGap` check this.

## The Inbox Repair Tool: a subnode block with too many entries crashes it

The bug is in `SCANPST.EXE` 5.0.1457.3, Outlook 97's Inbox Repair Tool, at offset `0x13CFC` in its image. The tool has its own PST code, and doesn't use MSPST32. To check a node's subnode BTree, it reads each SLBLOCK into a buffer in its own data section, at `0x447F00`, and walks its `cEnt` entries ([MS-PST] 2.2.2.8.3.3.1), without checking `cEnt` against the size of the block:

```nasm
mov   ax, word ptr [ebp + 2]      ; cEnt
...
lea   eax, [ebp + 4]              ; rgentries
mov   dword ptr [esp + 0x18], eax
...
cmp   dword ptr [eax], ecx        ; each entry's nid, past the end of the block, and then of the image
```

An SLBLOCK whose `cEnt` is far more than its entries sets it off, with the block's CRC recomputed. An ANSI SLBLOCK of 16 bytes holds one entry; a `cEnt` of `0x3D01` claims 15,617.

The tool reads past the end of its image, at `0x455000`, and crashes with an access violation before writing anything. Each version's tool was run on damaged copies of its own sample files (`Tools/Outlook/scanpst.py compare`): Outlook 97's on 2,400, and Outlook 98's and 2000's on 2,250 each. Outlook 97's and 98's crashed on 3 and Outlook 2000's on 6, every one an SLBLOCK with its `cEnt` changed. Without crashing, they gave up with "An error has occurred which caused the scan to be stopped" on more: Outlook 97's on 3, all with damaged internal blocks; Outlook 98's on 5, four with damaged internal blocks and one with a damaged NBT page; and Outlook 2000's on 2, both with damaged internal blocks.

PstReader opens the file and lists every message. The message reads its own values, and its `propertiesError`, `recipientsError` and `attachmentsError` say why its subnodes can't be read. `FileCheck` reports the block. `StructureDamageTests.testSubnodeBlockWithTooManyEntries` checks this.
