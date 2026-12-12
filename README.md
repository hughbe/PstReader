# PstReader

Swift library for reading ANSI and Unicode Outlook Personal Folders files. The format reference is [MS-PST revision 11.2](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-pst/141923d5-15ab-4ef1-a524-6dce75aae546), published on 18 February 2025.

The reader also handles the 4 KiB-page Unicode OST layout (`wVer == 36`). It reports `PstReadError.unsupportedWindowsInformationProtection` when the header declares Windows Information Protection encryption (`bCryptMethod == 0x10`). Version 37 files with a supported encoding method follow the Unicode PST path.

## Example Usage

Add the following line to your project's SwiftPM dependencies:
```swift
.package(url: "https://github.com/hughbe/PstReader", from: "2.0.0"),
```

```swift
import Foundation
import PstReader

let file = try PstFile(contentsOf: URL(fileURLWithPath: "<path-to-file>.pst"))
if let rootFolder = file.rootFolder {
    print(rootFolder)
}
```

### Large files

PstReader reads only what you use, so opening a file of several gigabytes and reading one folder doesn't read the rest:
- **Folders:** `getRootFolder()` reads only the root folder. A folder's `children` and `searchFolders` are read the first time they're used, and then kept.
- **Messages:** `folder.messages()` is a collection over the folder's contents table. A message's properties are read when it's used, so `messages().count` or `messages()[1000]` don't read the others. `getMessages()` still returns an array of them all.
- **Properties:** a value is decoded the first time it's read, and then kept. `properties.propertyIds` lists an object's property IDs without reading any value.
- **Attachments:** `attachment.readData { piece in … }` reads an attachment's data a block at a time, and `attachment.writeData(to:)` writes it to a file the same way, so a large attachment never has to fit in memory. `attachDataBinary` still gives all of it as one `Data`.

```swift
guard let inbox = file.rootFolder?["Top of Personal Folders"]?["Inbox"] else {
    return
}

for message in try inbox.messages() where message.hasAttachments == true {
    for attachment in try message.getMessageDetails().attachments {
        try attachment.writeData(to: folderURL.appendingPathComponent(attachment.filename ?? "attachment"))
    }
}
```

A `PstFile`, and the folders, messages and attachments read from it, can be used from several threads at once. For example, an app can process each folder on its own thread:

```swift
let folders = rootFolder.children
DispatchQueue.concurrentPerform(iterations: folders.count) { index in
    process(folders[index])
}
```

### Password-protected files

MS-PST requires readers to check a PST's password (section 2.4.3.3), so a protected file only opens with its password. Without it, `PstFile` throws `PstReadError.passwordRequired`, and with the wrong one `PstReadError.incorrectPassword`:

```swift
let file = try PstFile(contentsOf: url, password: "secret")
```

The password protects nothing: the contents aren't encrypted with it, and only a CRC-32 of it is stored (section 4.2). To recover or examine a file without its password, open it with `.ignoreProtection`. `isPasswordProtected` still says whether the file has one, and `isPassword(_:)` checks a password later:

```swift
let file = try PstFile(contentsOf: url, password: .ignoreProtection)
if file.isPasswordProtected && !file.isPassword(input) {
    // Your app decides what to do.
}
```

OST files aren't checked: Outlook opens them without a password.

### Damaged files

PstReader checks a file as Outlook does. Its behaviour on damaged files was compared with the Personal Folders provider that ships with Outlook 97 (`MSPST32.DLL` 5.0.1457.3), run on 428 copies of two PSTs that each had one deliberate fault in a page or block, and on 928 copies of ten PSTs that each had one fault inside a structure (a heap, property record, table definition, row matrix, data tree, subnode block or the named-property map), with the block's CRC recomputed so the fault gets past the integrity checks.

**What is checked** ([MS-PST] sections 2.2.2.6–2.2.2.8):
- The header's `dwCRCPartial` and, in Unicode files, `dwCRCFull`.
- That the file is at least as long as the header's `ibFileEof`.
- Each node and block BTree page's CRC.
- Each block's trailer: its `cb` and `bid` must be the block's, and its `dwCRC` must match the block's data.

**What a damaged part loses.** As with MSPST32, only what the damaged block holds is lost:

| Damaged | Result |
|---|---|
| Header, or a root BTree page | `PstFile` throws (`invalidHeaderCRC`, `fileTruncated`, `invalidPage`) |
| The message store, the root folder or the receive folder table | `PstFile` throws `invalidBlock`; MSPST32 reads these when it logs on |
| A BTree page below the root | Only the nodes or blocks below it are lost; whatever needs one throws `invalidPage` |
| A folder's properties | The folder is still listed and its subfolders and messages still read; its stored properties are missing and `propertiesError` says why |
| A folder's hierarchy table | `subfoldersError`; `children` and `searchFolders` are empty |
| A folder's contents table | `getMessages()` or `getAssociatedContents()` throws, even for an empty folder |
| A message's or attachment's properties | `getMessageDetails()` or `getAttachmentDetails()` throws |
| A value stored in blocks of its own, such as a large body or attachment data | Only that value is lost. `getAllProperties()` leaves it out and returns the rest, as MAPI's `GetProps` does; `getAllProperties(unreadable:)` also says which values were left out and why |
| A message's or attachment's subnode BTree | The message or attachment is still read; values stored in subnodes are missing and `propertiesError` says why. A message's recipients and attachments are then unavailable too |
| A message's recipient or attachment table | `recipientsError` or `attachmentsError`; the rest of the message is still read |

**Damaged structures.** Where a structure is wrong but its block's CRC is right, PstReader reads it as MSPST32 does:
- **Records and subnode entries out of order.** A property context's records and a subnode BTree's entries are sorted, and MSPST32 finds them by binary search. One out of order, or repeating an ID, is read only if such a search would find it; the rest are left out.
- **A data tree whose `lcbTotal` is wrong.** The value is `lcbTotal` bytes long: cut short, or with zeros after the data. A data tree with no blocks is an error (`invalidCEnt`).
- **A table with no columns, or whose row matrix can't be found**, is an error (`invalidColumnCount`, `invalidHid` or `noSuchNode`), even if it has no rows.
- **A row matrix without the blocks its rows need** is an error (`invalidRowMatrixSize`). Each block but the last holds a full block of rows.
- **A heap, property tree or table definition that doesn't hold together** loses what it holds, as in the table above.

**Where PstReader differs from MSPST32:**
- MSPST32 also rejects a page whose trailer has a different BID from the header or parent page entry that points to it. PstReader only checks pages' CRCs, because Aspose.Email writes files like this: when it rewrites a page, it leaves the old BID in whatever points to it. The pages are otherwise intact.
- MSPST32 reads some folders when it logs on, so in some files it rejects a damaged hierarchy table that PstReader only reports in `subfoldersError`.
- MSPST32 reads the recipient and attachment table templates (nodes `0x692` and `0x671`) whenever it opens a message's recipients or attachments, so damage to a template fails those tables for every message. PstReader doesn't use the templates, so it still reads the tables.
- When one of an object's values can't be read, MSPST32's `GetProps` fails for the whole object, unless the value is too large for `GetProps` to return. PstReader returns every value it can still read, and `getAllProperties(unreadable:)` says which it couldn't. PstReader also still gives an object's calculated properties, such as its entry ID, when its stored ones can't be read.
- MSPST32 leaves a message out of a folder's contents when a value in the message's row of the contents table can't be read. PstReader still lists the message; the value is an error when it's read.
- MSPST32 itself crashes on a table whose row size (`rgib[TCI_bm]`) is 0, by dividing by it. PstReader throws `invalidRgib`. [OutlookBugs.md](OutlookBugs.md) has the details.

To read a damaged file as it is, for example to recover what is left of it, open it with `.skipIntegrityChecks`. Damaged pages and blocks are then read without being checked, so values read from them may be wrong:

```swift
let file = try PstFile(contentsOf: url, options: .skipIntegrityChecks)
```

## Upgrading from 1.x

2.0.0 reads files more correctly, as Outlook does, and only reads what you use. Some of that changes public API:

- **Passwords:** a password-protected file throws `passwordRequired` or `incorrectPassword` unless you give its password. Open it with `password: .ignoreProtection` to read it anyway. See [Password-protected files](#password-protected-files).
- **Damaged files:** pages and blocks are checked as Outlook checks them, so a damaged item is left out or reported instead of read as if it were intact. `.skipIntegrityChecks` reads them unchecked. See [Damaged files](#damaged-files).
- **SwiftMAPI 2.1:** property values use SwiftMAPI 2.1's types, which fix many values 1.x read wrongly (dates, counters, flags). Integers are signed, as MS-OXCDATA defines them, so `emailCount`, `unreadCount` and `sizeInBytes` are `Int32?`. SwiftMAPI's README lists every change.
- **Folders:** `Folder` is a class, and its `children` and `searchFolders` are read the first time they're used. `getRootFolder()` throws where `rootFolder` returns nil. `folder.messages()` reads messages one at a time; see [Large files](#large-files).
- **Errors:** a folder, message or attachment that can't be fully read reports why, in `propertiesError`, `recipientsError`, `attachmentsError` or `subfoldersError`, rather than being dropped.
- **Lower-level reading:** `readBlock(dataBid:)` and `readSubNodeBlock(subNodeTree:nid:)` are now `readData(dataBid:)` and `readSubNodeData(subNodeTree:nid:)`, which return `Data`. A table's rows are `rows()` or `getRows()`, and `getDataStream(hid:)`, `getSize(hid:)` and `decrypt` can throw.


## Development

- **Tests:** `swift test` reads every file in `Tests/PstReaderTests/Resources`, including password-protected, damaged and Outlook 97 samples.
- **Outlook 97 samples:** [Tools/Outlook97](Tools/Outlook97/README.md) has Outlook 97's own Personal Folders provider write PSTs with known contents, and makes the damaged samples. [OutlookBugs.md](OutlookBugs.md) lists the bugs found in that provider.
- **Benchmarks:** `Benchmarks` is its own package, so it adds nothing to PstReader's build. It times opening every test file, reading the folder tree, reading every property and describing everything:

  ```bash
  cd Benchmarks
  swift build -c release -Xswiftc -enable-testing
  .build/release/pstbench ../Tests/PstReaderTests/Resources
  ```

  Its `values` and `dump` modes print every value and every description, so two builds can be compared byte for byte before and after a change.

## Resources

- [https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h](https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h)
