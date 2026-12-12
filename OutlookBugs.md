# Outlook bugs

Bugs in Outlook's own PST code, found by comparing PstReader with it. PstReader doesn't copy them: each section says what PstReader does instead, and which test checks it.

They were found with Outlook 97's Personal Folders provider running in the x86 emulator of the [OrgPlusChartReader](https://github.com/hughbe/OrgPlusChartReader) harness (see `Tools/Outlook97/README.md`), not in Outlook on Windows.

## Outlook 97: a table whose row size is 0 crashes it

**Where:** `MSPST32.DLL` 5.0.1457.3, Outlook 97's Personal Folders provider, at offset `0x40980` in its image.

**What goes wrong:** when MSPST32 loads a table context, it divides 8,180, the number of data bytes in an ANSI block, by the table's row size to get the number of rows in each block. The row size is the TCINFO's `rgib[TCI_bm]` ([MS-PST] 2.3.4.1), and MSPST32 doesn't check that it isn't 0:

```nasm
mov   cx, word ptr [eax + 8]      ; rgib[TCI_bm], the row size
mov   eax, 0x1FF4                 ; 8,180
cdq
mov   word ptr [esi + 0xEC], cx
and   ecx, 0xFFFF
idiv  ecx                         ; divide error if the row size is 0
mov   word ptr [esi + 0xEE], ax   ; rows per block
```

**What sets it off:** a damaged table whose `rgib[TCI_bm]` is 0. In a valid table it can't be: it is the offset of the cell existence bitmap, after every column, so it's at least the size of the row ID column. The block's CRC also has to be right, or MSPST32 rejects the block before reading the table.

**What happens:** the store opens normally. Listing the subfolders of a folder that uses the damaged table (`IMAPIContainer::GetHierarchyTable`) raises a divide-by-zero exception (`0xC0000094`). Neither MAPI32 nor MSPST32 has an exception handler active at that point, so it goes to the program that called MAPI, which crashes unless it catches it. MSPST32 was run on 27 files with this damage: 9 sample files, each with one of 3 tables damaged. It crashed on all 9 where the damaged table was the shared hierarchy table. In the other 18, the damaged table was a template it never opened.

**What PstReader does:** it throws `PstReadError.invalidRgib` for that table, which a folder reports in `subfoldersError`, and reads the rest of the file normally.

**Sample:** `Tests/PstReaderTests/Resources/outlook97/outlook97_zero_row_size.pst` is `outlook97_attachments.pst` with one byte changed, at offset 22,556. That byte is the row size of the hierarchy table that every folder without subfolders shares, so the first of them, Deleted Items, crashes MSPST32. The block's CRC is recomputed, so the file passes PstReader's integrity checks too. `Tools/Outlook97/generate.py zero_row_size` makes it. `StructureDamageTests.testZeroRowSizeDoesNotCrash` opens it with the default options and reads and describes every folder, message and attachment. The tests that read every sample file read it too.
