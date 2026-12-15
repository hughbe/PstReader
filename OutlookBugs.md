# Outlook bugs

These are bugs in Outlook's own PST code, found by comparing PstReader with it. PstReader doesn't copy them: each section says what PstReader does instead, and which test checks it.

They were found by running the Personal Folders provider and Inbox Repair Tool from the Outlook 97 and Outlook 98 CDs, with the scripts in [`Tools/Outlook`](Tools/Outlook/README.md). Both versions have every one of them, in the same code at different offsets:

| Bug | Outlook 97 | Outlook 98 |
|---|---|---|
| [A table whose row size is 0](#a-table-whose-row-size-is-0-crashes-mspst32) | `MSPST32.DLL` 5.0.1457.3 `0x40980` | `MSPST32.DLL` 5.5.2175.1 `0x3FB1F` |
| [A root folder whose properties can't be read](#a-root-folder-whose-properties-cant-be-read-crashes-mapi32) | `MAPI32.DLL` 5.0.1457.3 `0x3A095` | `MAPI32.DLL` 5.5.2174.0 `0x38AF4` |
| [A string column with a large cbData](#a-string-column-with-a-large-cbdata-overflows-mspst32s-stack) | `MSPST32.DLL` `0x19824` | `MSPST32.DLL` `0x19961` |
| [A GUID value of the wrong size](#a-guid-value-of-the-wrong-size-gives-a-pointer-made-of-its-bytes) | `MSPST32.DLL`'s `GetProps` | `MSPST32.DLL`'s `GetProps` |
| [A data tree with a large lcbTotal](#a-data-tree-with-a-large-lcbtotal-returns-memory-it-never-filled) | `MSPST32.DLL` | `MSPST32.DLL` |
| [A subnode block with too many entries](#the-inbox-repair-tool-a-subnode-block-with-too-many-entries-crashes-it) | `SCANPST.EXE` 5.0.1457.3 `0x13CFC` | `SCANPST.EXE` 5.5.2174.0 `0x13E9A` |

The offsets are in each file's image, where the crash happens. The sections below give Outlook 97's code and offsets.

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

The sample `Tests/PstReaderTests/Resources/outlook97/outlook97_zero_row_size.pst` is `outlook97_attachments.pst` with one byte changed, at offset 22,556, and `outlook98_zero_row_size.pst` is Outlook 98's `attachments` sample changed the same way. That byte is the row size of the hierarchy table that every folder without subfolders shares, so the first of them, Deleted Items, crashes MSPST32. The block's CRC is recomputed, so the file passes PstReader's integrity checks too. `Tools/Outlook/generate.py zero_row_size` makes it. `StructureDamageTests.testZeroRowSizeDoesNotCrash` opens it with the default options and reads and describes every folder, message and attachment, and the tests that read every sample file read it too.

## A root folder whose properties can't be read crashes MAPI32

The bug is in `OpenMsgStore`, in the `MAPI32.DLL` from the Outlook 97 CD, at offset `0x3A095` in its image. After MSPST32 logs on, MAPI32 asks the store's root folder for its entry ID with `HrGetOneProp(PR_ENTRYID)`. When that fails, MAPI32 still calls a method on the interface pointer the call was meant to fill, which is NULL:

```nasm
mov   ecx, dword ptr [esp + 0x18]   ; the interface, NULL after the failed call
mov   eax, dword ptr [ecx]          ; access violation
call  dword ptr [eax + 0xC]
```

Damage inside the root folder's (NID `0x122`) property context that MSPST32 can't read past, such as its heap header or BTH header, sets it off, with the block's CRC recomputed. MSPST32 itself opens the store. The differential fuzzer found 40 of its first 49 crashes here; a few more came from damage to the root's hierarchy table (`0x12D`), Top of Personal Folders (`0x8022`) and the search root (`0x8062`).

`OpenMsgStore` raises an access violation (`0xC0000005`) with no handler active, so the program that called MAPI crashes.

PstReader opens the file and reports the root folder's damage in its `propertiesError`. The folders below the root still read. `StructureDamageTests.testDamagedRootFolderStillListsItsFolders` checks this.

## A string column with a large cbData overflows MSPST32's stack

The bug is in `MSPST32.DLL` 5.0.1457.3, at offsets `0x19824` and `0x64BCA` in its image. A table's string and binary cells hold a 4-byte HNID, so a valid `TCOLDESC` for such a column has `cbData` 4 ([MS-PST] 2.3.4.2). When MSPST32 reads a row of a table it reads at logon, it copies `cbData` bytes of the cell into a 4-byte slot on its stack, without checking `cbData`. A larger `cbData` overwrites the stack after the slot, including a pointer MSPST32 then writes through.

A `cbData` of 0x84 or 0x8D sets it off, with the block's CRC recomputed, for the message class column (`0x001A001E`) of the receive folder table (`0x62B`), or for the display name column (`0x3001001E`) of the root folder's hierarchy table (`0x12D`).

MSPST32 then writes to whatever address the overwritten pointer holds. The program crashes if nothing is mapped there, and memory is silently corrupted if something is.

PstReader reads the cell as a 4-byte HNID, as MSPST32 does in tables it reads later, and reads the file normally. `StructureDamageTests.testOversizedStringColumnIsReadAsAnHnid` checks this.

## A GUID value of the wrong size gives a pointer made of its bytes

The bug is in `GetProps`, in `MSPST32.DLL` 5.0.1457.3. A `PtypGuid` value is 16 bytes, stored in the heap ([MS-OXCDATA] 2.11.1). MSPST32 doesn't check the size of the heap item before returning it, and for some values of another size it returns an `SPropValue` whose `lpguid` is made of the item's first bytes instead of pointing at them.

A property record whose type is changed to `PT_CLSID` (`0x0048`), while its value is something else, sets it off. In the fuzzer's example, Deleted Items' comment string, `"Deleted Items folder"`, gave `lpguid` = `0x656C6544`, the bytes `"Dele"`.

`GetProps` succeeds. Any program that reads the GUID dereferences that address and crashes.

In PstReader, a GUID value that isn't 16 bytes is an error (`invalidPropertySize`), and the object's other values still read. `StructureDamageTests.testClsidOfTheWrongSizeIsAnError` checks this.

## A data tree with a large lcbTotal returns memory it never filled

The bug is in `MSPST32.DLL` 5.0.1457.3, where it reads a value stored in a data tree (an XBLOCK and its data blocks). MSPST32 allocates `lcbTotal` bytes for the value and copies each data block's contents in. When `lcbTotal` is more than the blocks hold, it copies past the end of the last block's data, returning that block's padding and trailer, and then leaves the rest of the buffer as it was allocated.

An XBLOCK or XXBLOCK whose `lcbTotal` is more than its data blocks hold sets it off, with the block's CRC recomputed. It's usually a large attachment or body.

The value has the right length, but it ends with the block trailer and then whatever that heap memory held before.

In PstReader, up to what the tree's blocks could hold, the value is `lcbTotal` bytes with zeros after the data. More than that is an error (`invalidLcbTotal`). `StructureDamageTests.testDataTreeLongerThanItsBlocksIsZeroFilled` and `testDataTreeLongerThanItsBlocksCouldHoldIsAnError` check this.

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

The tool reads past the end of its image, at `0x455000`, and crashes with an access violation before writing anything. Each version's tool was run on damaged copies of its own sample files (`Tools/Outlook/scanpst.py compare`): Outlook 97's on 2,400 and Outlook 98's on 2,250. Each crashed on 3, every one an SLBLOCK with its `cEnt` changed. Without crashing, Outlook 97's gave up with "An error has occurred which caused the scan to be stopped" on 3 more, all with damaged internal blocks, and Outlook 98's on 5, four with damaged internal blocks and one with a damaged NBT page.

PstReader opens the file and lists every message. The message reads its own values, and its `propertiesError`, `recipientsError` and `attachmentsError` say why its subnodes can't be read. `FileCheck` reports the block. `StructureDamageTests.testSubnodeBlockWithTooManyEntries` checks this.
