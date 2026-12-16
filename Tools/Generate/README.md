# Generated PSTs

`pstwriter.py` writes ANSI and Unicode PSTs from a description of their folders, messages, recipients, attachments, embedded messages and named properties. Its files are laid out as Outlook 97 writes them by default, and in other ways MS-PST allows when asked. `test_generate.py` uses Hypothesis to make many such files, and checks that `pstinspect check` finds nothing wrong with each one and that PstReader reads back exactly what was written.

## The writer

A `Store` says what a file holds, and a `Layout` says how it's laid out:

```python
import pstwriter as w

message = w.Message({0x0037: (w.PT_STRING8, b"Hello"), 0x1000: (w.PT_STRING8, b"Body")},
                    recipients=[w.Recipient({0x3001: (w.PT_STRING8, b"Someone"), 0x0C15: (w.PT_LONG, 1)})],
                    attachments=[w.Attachment({0x3704: (w.PT_STRING8, b"a.bin"), 0x3701: (w.PT_BINARY, b"\0" * 20000)})])
store = w.Store(folders=[w.Folder("Mine", messages=[message])])
data = w.write(store, w.Layout(crypt=2, block_size=100, rows_in_subnode=True))
```

Each object's `props` maps a property ID to its type and value: bytes for `PT_STRING8` and `PT_BINARY`, `str` for `PT_UNICODE`, a FILETIME integer for `PT_SYSTIME`, a count of ten-thousandths for `PT_CURRENCY`, 16 bytes for `PT_CLSID`, and a list for a multivalued type. Named property IDs start at 0x8000, in the order of `Store.named`. The writer adds the properties Outlook gives every object of each kind: a message's class, flags, size and times, and an attachment's method and rendering position, when the description doesn't have them, and each folder's name and content counts.

The file has the nodes, folders and table templates Outlook 97 writes in a new file, and follows Outlook where [SpecDifferences.md](../../SpecDifferences.md) says it differs from MS-PST. The `Layout` fields change how the file is laid out:

| Field | What it changes |
|---|---|
| `unicode` | A Unicode file (`wVer` 23) instead of ANSI |
| `crypt` | `bCryptMethod`: 0 none, 1 permute (Outlook's default), 2 cyclic |
| `nbt_leaf`, `bbt_leaf`, `branch` | The most entries in a BTree page, so the NBT and BBT have more levels |
| `page_bid_step` | How much each page's BID is more than the last one's |
| `block_size`, `xblock_entries` | The most data in a data tree's block, and the most BIDs in an XBLOCK, so values need XBLOCKs and XXBLOCKs |
| `slblock_entries` | The most entries in an SLBLOCK, so subnode trees need SIBLOCKs |
| `heap_block_size`, `heap_allocations` | How much each heap block holds, so heaps span many blocks |
| `pad_heap_blocks` | Whether a heap's blocks but the last are padded to a full block, as Outlook writes them |
| `bth_leaf`, `bth_index` | The most records in a BTH's leaf and index allocations, so BTHs have index levels |
| `rows_in_subnode` | Puts every table's row matrix in a subnode |
| `pad_row_blocks` | Whether a row matrix's blocks but the last are padded. MS-PST requires it, so turning it off makes a corrupt file |
| `empty_mv_counted` | Stores an empty multivalued string or binary value as a count of 0 instead of HNID 0 |
| `buckets` | The Name-to-ID-Map's bucket count |
| `share_blocks` | Whether identical blocks are stored once and shared between nodes, as Outlook does |
| `nid_step` | How much each NID's index is more than the last one of its type |
| `seed`, `gaps` | Shuffles blocks, pages, heap allocations, table columns and rows, and leaves up to `gaps` 64-byte units free between blocks |

`write` raises `LayoutError` when a layout can't hold the description, such as a table row wider than a block. The writer doesn't write 4K files (`wVer` 36), OSTs, or files over 32 MB, which need FMaps.

## The tests

`readback.py` runs `pstinspect check` and `pstinspect dump --json` on a file, and compares the dump with the description. `strategies.py` has the Hypothesis strategies: values of every type at the sizes where a value moves from a property record into the heap, a subnode or a data tree, layouts that use every field above, named properties whose hashes collide, and folder trees with messages, recipients, attachments and embedded messages.

Build `pstinspect` first, then run the tests with WindowsHarness's venv, which has Hypothesis:

```bash
swift build -c release
cd Tools/Generate
../../../WindowsHarness/.venv/bin/python -I -m pytest test_generate.py
```

`GENERATE_EXAMPLES` sets how many examples each test tries (100 if it isn't set), and `PSTINSPECT` points at another `pstinspect`. When a test fails, Hypothesis shrinks the description to a small one, the file is kept as `failures/<test>.pst` with what's wrong with it in `failures/<test>.txt`, and the description is saved in `.hypothesis/`, so the next run tries it first.

| Test | What it writes |
|---|---|
| `test_files` | Any description, laid out any way |
| `test_value_sizes` | One message with values of every type at the sizes where they move between places |
| `test_many_rows` | Up to 700 messages, 400 recipients and 40 attachments, so row matrices span several blocks |
| `test_deep` | Embedded messages up to 12 deep, in folders up to 20 deep |
| `test_colliding_names` | Many named properties in 1, 2, 13 or 251 buckets |
| `test_mspst32` | ANSI files for Outlook 97's MSPST32 to read |

### A second opinion from MSPST32

`mspstcheck.py` gives an ANSI file to Outlook 97's own Personal Folders provider under WindowsHarness, with [`Tools/Outlook/mspst.py`](../Outlook/README.md), and compares what it reads with the description. `test_mspst32` runs only when `GENERATE_MSPST32` is set, to the number of examples to try, and needs WindowsHarness set up as Tools/Outlook's README says:

```bash
GENERATE_MSPST32=20 ../../../WindowsHarness/.venv/bin/python -I -m pytest test_generate.py -k mspst32
```

It uses only layouts MSPST32 reads. MSPST32 refuses or misreads files whose data trees or heaps have blocks or XBLOCKs that aren't full, and BTHs with more than two levels, although MS-PST allows them; [SpecDifferences.md](../../SpecDifferences.md) has the details. MSPST32 and PstReader read BTrees of up to eight levels of pages, so the writer never writes more.
