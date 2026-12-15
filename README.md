# PstReader

Swift library for reading ANSI and Unicode Outlook Personal Folders files. The format reference is [MS-PST revision 11.2](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-pst/141923d5-15ab-4ef1-a524-6dce75aae546), published on 18 February 2025.

The reader also handles the 4 KiB-page Unicode OST layout (`wVer == 36`). It reports `PstReadError.unsupportedWindowsInformationProtection` when the header declares Windows Information Protection encryption (`bCryptMethod == 0x10`). Version 37 files with a supported encoding method follow the Unicode PST path.

## Example Usage

Add the following line to your project's SwiftPM dependencies. PstReader needs Swift 6.0 or later (Xcode 16 or later), and works from code in the Swift 5 or Swift 6 language mode:
```swift
.package(url: "https://github.com/hughbe/PstReader", from: "2.1.1"),
```

```swift
import Foundation
import PstReader

let file = try PstFile(contentsOf: URL(fileURLWithPath: "<path-to-file>.pst"))
if let rootFolder = file.rootFolder {
    print(rootFolder)
}
```

### Message bodies

A message can store its body as plain text, HTML and compressed RTF. `bestBody` picks the one most like the original message, by [MS-OXBBODY](https://learn.microsoft.com/en-us/openspecs/exchange_server_protocols/ms-oxbbody)'s Best Body Algorithm, as [MsgReader](https://github.com/hughbe/MsgReader) does for .msg files:

```swift
let message = try listed.getMessageDetails()
switch message.bestBody {
case .html(let html)?:
    print(html)
case .text(let text)?:
    print(text)
case .rtf(let rtf)?:
    print(rtf.count, "bytes of RTF")
case nil:
    print("No body")
}
```

Outlook often stores an HTML message's body only as compressed RTF that encapsulates the HTML ([MS-OXRTFEX](https://learn.microsoft.com/en-us/openspecs/exchange_server_protocols/ms-oxrtfex)), so `bestBody` gives the HTML or plain text that such RTF was made from, and `.rtf` is only RTF written as RTF. Each format can also be read on its own: `htmlBody` (PidTagHtml, or else the HTML in the RTF body), `textBody` (PidTagBody, or else the plain text the RTF body was made from) and `rtfBody` (the decompressed RTF). `body`, `bodyHtml` and `rtfCompressed` are the stored properties alone. These all come from [SwiftMAPI](https://github.com/hughbe/SwiftMAPI), whose README says where its choice differs from MS-OXBBODY's table, for the way Outlook stores HTML messages in PST files.

Across the sample files' 4,924 messages, `bestBody` is HTML for 1,722, plain text for 2,294 and RTF for 485, and 423 have no body. 377 of the HTML messages store their HTML only in their RTF body, where `bodyHtml` is nil.

### Inline images and signed messages

An HTML body shows an embedded image with `<img src="cid:...">`, or by a URL that is the attachment's PidTagAttachContentLocation. `attachment(contentId:)` and `attachment(url:)` find the attachment either refers to, and `security` reads a signed or encrypted message from the MIME content Outlook keeps in its attachment ([MS-OXOSMIME](https://learn.microsoft.com/en-us/openspecs/exchange_server_protocols/ms-oxosmime)):

```swift
if let image = message.attachment(url: "cid:image001.png@01CC3097.BF0BAC70") {
    print(image.attachLongFilename ?? "", image.attachDataBinary?.count ?? 0)
}

if case .clearSigned(let mime)? = message.security {
    // A clear-signed message's attachments and inline images are only in its signed content.
    print(mime.textBody ?? "", mime.attachments.count)
}
```

These come from [SwiftMAPI](https://github.com/hughbe/SwiftMAPI)'s `MessageWithAttachments`, whose README describes them, so [MsgReader](https://github.com/hughbe/MsgReader) finds the same attachment in the same message read from a .msg file. They look through `readableAttachments`: each attachment with its details, read first if needed, so they work on a message from `getMessages()` as well as on its details. An HTML body can refer to images the file doesn't store, such as those in a reply it quotes, so not every reference has an attachment.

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

A `PstFile`, and the folders, messages and attachments read from it, can be used from several threads at once, and every public type is `Sendable`. So Swift 6 code can share a file between tasks, or keep it in an actor, without `@preconcurrency` or a queue of its own. For example, to read each folder's messages in a task of its own:

```swift
func allFolders(_ folder: PstFile.Folder) -> [PstFile.Folder] {
    return [folder] + folder.children.flatMap(allFolders)
}

let messages = try await withThrowingTaskGroup(of: [PstFile.Message].self) { group in
    for folder in allFolders(try file.getRootFolder()) {
        group.addTask { try folder.messages().map { try $0.getMessageDetails() } }
    }
    return try await group.reduce(into: []) { $0 += $1 }
}
```

The values a message's properties hold are `Sendable` too: SwiftMAPI's parsed values, and Foundation and standard library types. `getProperty(id:)` still returns them as `Any?`, so cast one to its type, which is `Sendable`, before sending it to another task.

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

PstReader checks a file as Outlook does. Its behaviour on damaged files was compared with the Personal Folders provider that ships with Outlook 97 (`MSPST32.DLL` 5.0.1457.3), run on 428 copies of two PSTs that each had one deliberate fault in a page or block, and on 928 copies of ten PSTs that each had one fault inside a structure (a heap, property record, table definition, row matrix, data tree, subnode block or the named-property map), with the block's CRC recomputed so the fault gets past the integrity checks. A differential fuzzer then compared the two on 20,000 copies of 16 PSTs, each with one random change inside a real structure and its CRCs recomputed; where they disagreed, PstReader follows MS-PST, and MSPST32 where MS-PST doesn't say.

**What is checked** ([MS-PST] sections 2.2.2.6–2.2.2.8):
- The header's `dwCRCPartial` and, in Unicode files, `dwCRCFull`.
- That the file is at least as long as the header's `ibFileEof`, and that its `fAMapValid` is one of the values MS-PST defines.
- The first PMap's trailer, at `0x4600` ([MS-PST] 2.2.2.7.3), unless `fAMapValid` says the maps aren't valid: MSPST32 refuses the file otherwise. PstReader doesn't use the PMap, and checks only the first, as MSPST32 does; `FileCheck` checks them all.
- Each node and block BTree page's CRC, and its header: `cbEnt` must hold an entry, `cEntMax` must be the number of entries of that size the page holds, and `cEnt` can't be more ([MS-PST] 2.2.2.7.7.1).
- Each block's trailer: its `cb` and `bid` must be the block's, and its `dwCRC` must match the block's data.

**What a damaged part loses.** As with MSPST32, only what the damaged block holds is lost:

| Damaged | Result |
|---|---|
| Header, a root BTree page, or the first PMap | `PstFile` throws (`invalidHeaderCRC`, `fileTruncated`, `invalidPage`, `invalidPageMap`) |
| The message store or the receive folder table (NID `0x62B`) | `PstFile` throws. MSPST32 reads both when it logs on, so PstReader reads them in full when it opens a file: their blocks, heaps, BTHs, table definitions, rows and values |
| The root folder's blocks | `PstFile` throws `invalidBlock`. Damage inside the root folder's property context only sets its `propertiesError` |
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
- **A data tree whose `lcbTotal` is wrong.** The value is `lcbTotal` bytes long: cut short, or with zeros after the data, where MSPST32 returns the last block's padding and trailer and then memory it never filled (see [OutlookBugs.md](OutlookBugs.md)). An `lcbTotal` more than the tree's blocks could hold is an error (`invalidLcbTotal`), where MSPST32 still tries to return it. A data tree with no blocks is an error (`invalidCEnt`).
- **A table with no columns, or whose row matrix can't be found**, is an error (`invalidColumnCount`, `invalidHid` or `noSuchNode`), even if it has no rows.
- **A row matrix without the blocks its rows need** is an error (`invalidRowMatrixSize`). Each block but the last holds a full block of rows.
- **A heap, property tree or table definition that doesn't hold together** loses what it holds, as in the table above.
- **A BTH whose header gives the wrong sizes.** A property context's BTH must have 2-byte keys and 6-byte entries, and a table's row index 4-byte keys and 2-byte entries in ANSI files or 4-byte ones in Unicode files ([MS-PST] 2.3.3, 2.3.4.3); otherwise it's an error (`invalidCbKey` or `invalidCbEnt`), as MSPST32 can't read it either. 0xAC tables have 4-byte row index entries even in ANSI files.
- **BTree pages are binary-searched**, as MSPST32 does. The first entry of a branch page covers every key before the second's, so a damaged first key loses nothing.
- **A table's rows give their object by their `PidTagLtpRowId` cell**, not by the row index's key. MS-PST says the two must match ([MS-PST] 2.3.4.4.1); MSPST32 uses the cell, so a row whose index key is damaged still gives the right folder, message or attachment, and a row without the cell is left out.
- **A GUID value that isn't 16 bytes** is an error (`invalidPropertySize`).
- **A value naming a subnode its node doesn't have** is an error when it's read (`noSuchNode`). MSPST32 refuses a message store with one.
- **A BTH allocation that isn't a whole number of records, or a row matrix in a heap that isn't a whole number of rows,** is an error (`invalidBthAllocation`, `invalidRowMatrixRemainder`). MSPST32 refuses a store whose receive folder table has either. Neither appears in any of the 73 sample files.
- **A BTH index record whose `hidNextLevel` is 0** is an error (`emptyIndexRecord`): only `hidRoot` may be 0, in an empty BTH ([MS-PST] 2.3.2.1, 2.3.2.2).
- **An XXBLOCK that names data blocks instead of XBLOCKs** is an error (`dataBlockInXXBlock`), as MSPST32 can't read the data either ([MS-PST] 2.2.2.8.3.2).

**Where PstReader differs from MSPST32:**
- MSPST32 also rejects a branch page entry whose child page has a `cLevel` that isn't below its own. PstReader doesn't, because Aspose.Email writes files like this (`destination.pst` has a level-3 page below a level-2 one) with intact entries.
- When MSPST32 opens a file that lacks some default folders, such as Inbox or Sent Items, it creates them. PstReader only reads, so it reports such a file as it is.
- MSPST32 also rejects a page whose trailer has a different BID from the header or parent page entry that points to it. PstReader only checks pages' CRCs, because Aspose.Email writes files like this: when it rewrites a page, it leaves the old BID in whatever points to it. The pages are otherwise intact.
- MSPST32 reads some folders when it logs on, so in some files it rejects a damaged hierarchy table that PstReader only reports in `subfoldersError`.
- MSPST32 allocates space in some files as it opens them, and then checks the AMap it allocates from, and some of the PMap's bits. A damaged AMap trailer, or an AMap that doesn't mark itself allocated, makes it refuse such a file. Which files it does this for, and which PMap bits it checks, depend on what it writes, so PstReader, which only reads, doesn't check the AMaps when opening a file. `FileCheck` does.
- MSPST32 opens a file whose `fAMapValid` isn't one MS-PST defines. PstReader doesn't, as MS-PST says it MUST be one; `.recover` opens it, taking the AMaps as invalid.
- MSPST32 reads the recipient and attachment table templates (nodes `0x692` and `0x671`) whenever it opens a message's recipients or attachments, so damage to a template fails those tables for every message. PstReader doesn't use the templates, so it still reads the tables.
- When one of an object's values can't be read, MSPST32's `GetProps` fails for the whole object, unless the value is too large for `GetProps` to return. PstReader returns every value it can still read, and `getAllProperties(unreadable:)` says which it couldn't. PstReader also still gives an object's calculated properties, such as its entry ID, when its stored ones can't be read.
- MSPST32 leaves a message out of a folder's contents when a value in the message's row of the contents table can't be read. PstReader still lists the message; the value is an error when it's read.
- Some damage crashes MSPST32 or MAPI32 itself, or makes them return memory they never filled. PstReader reads or reports it instead. [OutlookBugs.md](OutlookBugs.md) has the details:
  - a table whose row size (`rgib[TCI_bm]`) is 0;
  - a root folder whose properties can't be read;
  - a string column whose `cbData` is more than 4;
  - a GUID value that isn't 16 bytes;
  - a data tree whose `lcbTotal` is more than its blocks hold.

### Recovering damaged files

The rules above make PstReader strict by default, which suits code that writes PSTs and wants invalid files rejected. For forensics and recovery, open a file with `.recover` instead. PstReader then reads past damage wherever it can, and gets back more than Outlook would:

- A file is opened even if Outlook would refuse it.
- Pages and blocks whose CRCs are wrong are read as they are.
- An entry that's out of order is still found. This applies to the node and block BTrees, subnode trees and property records.
- A BTree page or BTH header that gives the wrong entry size is read with the size MS-PST requires.
- A table row without a `PidTagLtpRowId` cell gives its object by the row index's key.
- A data tree whose `lcbTotal` is wrong returns all of its blocks' data, neither cut short nor padded, and data blocks an XXBLOCK names are read as they are.
- A BTH or row matrix with a partial record or row at its end gives the whole ones, and a BTH index record that points nowhere loses only the records below it.
- A value in a subnode that isn't there is left out, and the object's other values are still read.
- A damaged first PMap, or an `fAMapValid` MS-PST doesn't define, is ignored. The AMaps are then taken as invalid.
- A Name-to-ID-Map whose bucket count MS-PST doesn't allow is read, and names are found in it by searching. A string name of odd length is read as MSPST32 reads it, with the next byte as its last character's high byte.

Each piece of damage read past is listed in `problems`, with the error it would otherwise have been and what was done instead. PstReader reads only what's used, so `problems` grows as more of the file is read. Values read from damaged parts may be wrong.

```swift
let file = try PstFile(contentsOf: url, options: .recover)
// … read what you need …
for problem in file.problems {
    print(problem.error, problem.recovery)
}
```

### Recovering deleted items

The node database is never changed in place ([MS-PST] 2.6.1.3.1): a changed object is written to new blocks, and a deleted one's blocks are only dropped from the BBT. Both stay in the file until Outlook reuses their space. `recoverDeletedItems()` reads them back.

```swift
let items = try file.recoverDeletedItems()
for recovered in items.messages {
    let message = recovered.message
    print(message.subject ?? "", recovered.status)  // .deleted, or .earlierVersion(of:) a message still in the file
    for attachment in message.attachments {
        try attachment.getAttachmentDetails().writeData(to: folderURL.appendingPathComponent(attachment.filename ?? "attachment"))
    }
}
```

- **What's recovered:**
  - **Messages** are ordinary `Message`s, with recipients and attachments, but only the properties their PC stores: none are calculated.
  - **Folders**, **attachments** whose message didn't survive, and **other objects** come with their properties.
- **What may be lost:** whatever has been overwritten is gone. When a recovered PC's values in subnodes can't be found, its `subnodesError`, and a message's `propertiesError`, `recipientsError` and `attachmentsError`, say so.
- **Deleted or earlier version:** a message is an earlier version of the message with the same search key, if there is one, and deleted if not. Anything else is identified by the NBT entry left in an unused page slot, when there is one, and otherwise its status is `.unknown`.
- **Inferred links:** most recovered PCs no longer say which subnode BTree holds their values. PstReader picks the surviving tree that holds every subnode the PC refers to, and `subnodesFoundBy` says whether that was the only such tree or the closest of several.
- **Lower level:** `items.carving`, or `nodeDatabase.carve()`, gives:
  - every block the BBT doesn't reference: its BID, offset, trailer, whether the BBT lists an other copy, and whether its AMap marks its space `.free` or `.allocated`. A deleted object's blocks are usually in free space, which Outlook may reuse at any time. Unreferenced blocks in allocated space were never freed, as MS-PST requires ([MS-PST] 2.6.1.1.3): in `enron.pst`, 396 of them, holding old versions of objects;
  - every heap, PC and TC read from them;
  - a view of the node database that also finds them by BID.

Recovery reads every block in the file once, and every surviving heap. For the 73 sample files, it takes 0.6 s in a release build.

### Where each value is

For a forensic report, `properties.location(id:)` says where a stored value is in the file: the PC record or table cell that holds or names it, and each block and range of bytes its data is in.

```swift
if let location = try message.properties.location(id: 0x0037) {  // PidTagSubject
    print(location.storage)  // .inRecord, .inCell, .inHeap(hid), .inSubnode(nid) or .empty
    print(location.holder)   // the PC record or table cell
    for span in location.spans {
        // The bytes are span.range of the block's decoded data, and in the file at span.fileRange, encoded with
        // the file's cipher, unless the block is compressed.
        print(span.bid, span.range, span.fileRange ?? "compressed")
    }
}
```

- A PC record holds a value of 4 bytes or fewer, and a table cell one of 8 bytes or fewer ([MS-PST] 2.3.3.3, 2.3.4.4.2). For those, the span is the bytes of the record or cell that hold the value.
- Any other value is in a heap allocation, or in a subnode's data blocks, in order. A PtypObject value is in the subnode its allocation names ([MS-PST] 2.3.3.5).
- The location is always that of the stored value. Where `getProperty` returns a value PstReader calculates ([MS-PST] 2.5.3), `properties.isCalculated(id:)` is true: the subject, for example, is stored with a marker and its prefix's length, which PstReader removes. A calculated property that isn't stored, such as an entry ID, has no location.
- `location.unfilled` counts zero bytes at the end of a value that aren't in the file, which a data tree with a damaged `lcbTotal` adds.

Every stored value PstReader returns as stored, of every folder, message, contents table row, recipient, attachment and embedded message in the 73 sample files was read back from the bytes its location gives: 558,307 values. All but 4 decode, independently of the reader, to the value the reader returns. The 4 are in `pstreadertests@outlook.com.ost`: contents table rows whose `PidTagSentRepresentingName` cell names an allocation holding a conversation index, which isn't valid UTF-16. The reader reads those same bytes, and returns an empty string for them.

### Calculated properties

Some properties aren't stored, but calculated when they're read ([MS-PST] 2.5), such as an object's entry ID, or a message's subject without its prefix. PstReader gives each object the properties Outlook 97's own reader, MSPST32, lists for it, with the same values: `Outlook97MapiTests.swift` checks every message, recipient, attachment, embedded message, folder and message store in the Outlook 97 samples against what MSPST32 itself reported. Where MS-PST and MSPST32 disagree, PstReader follows MSPST32, and MAPI's own definitions:

- **PidTagStoreRecordKey** is the message store's record key, as MAPI defines it. MS-PST gives the store's entry ID.
- **PidTagStoreProvider** is the Personal Folders provider's own MAPIUID (`4E495441-F9BF-B801-00AA-0037D96E0000`) for an ANSI file, as MAPI defines it, and only the message store lists it; folders and messages give it to `getProperty`. MS-PST gives the store's record key, and lists it on every object. Outlook 97 can't say what a Unicode file's provider gives, so for one PstReader keeps MS-PST's value.
- **PidTagRtfInSync** is listed only when the message stores it. MS-PST lists it on every message; `getProperty` still gives MS-PST's value.
- **An embedded message** has no PidTagEntryId and lists no PidTagRecordKey. MS-PST lists both, but its NID is a subnode's, so an entry ID made from it would name another node, or none.
- **An attachment** has no PidTagEntryId, as MS-PST and MSPST32 agree. Each recipient lists PidTagRowid and PidTagInstanceKey, from its table row's PidTagLtpRowId, which with PidTagLtpRowVer is the table's own bookkeeping: `getProperty` reads those two, but they aren't listed.
- **PtypObject properties** are opened, not read: PidTagMessageRecipients and PidTagMessageAttachments, a folder's PidTagContainerHierarchy, PidTagContainerContents and PidTagFolderAssociatedContents, and the store's PidTagReceiveFolderSettings. MS-PST and MSPST32 list them; PstReader doesn't, but `getProperty` gives MS-PST's value for them, true. An embedded message's PidTagAttachDataObject has no value either: `getEmbeddedMessage()` reads the message, and `properties.location(id:)` gives its bytes. MsgReader does the same, so a message reads the same from a .pst as from a .msg.

Where PstReader still differs from MSPST32:
- PidTagAccess, PidTagAccessLevel and PidTagStoreSupportMask describe what the open session may do, not the file, so PstReader doesn't give them.
- MSPST32 makes PidTagStoreEntryId, and the store's PidTagEntryId, from the path it opened the file from. PstReader gives them only if the message store stores its entry ID ([MS-PST] 2.5.3.1.1), as none of Outlook 97's files do.
- PstReader lists every stored property, including the store's PidTagPstPassword and a message's properties in the provider's own range, 0x6600 to 0x67FF, which MSPST32 hides.
- The store's PidTagStoreState is `STORE_HAS_SEARCHES` when the file has a search activity list, as MS-PST says. Every file Outlook 97 writes has one, but MSPST32 gives 0.

### Named properties

Properties with IDs 0x8000 and up are named properties: each file gives them its own IDs, and its Name-to-ID-Map ([MS-PST] 2.4.7) maps each ID to a name, which is a GUID and either a number or a string. `getProperty(name:)`, and SwiftMAPI's accessors for named properties such as `appointmentStartWhole`, look IDs up in it. `file.namedPropertyMap()` gives the map itself:

```swift
let map = try file.namedPropertyMap()
for id in message.properties.propertyIds where id >= 0x8000 {
    print(String(id, radix: 16), map.name(of: id) as Any)
}
let keywords = map.id(of: NamedProperty(set: .publicStrings, name: "Keywords"))
for entry in map.entries {
    print(entry.id, entry.nameid, entry.name as Any, entry.nameError as Any)
}
```

- **An ID's name** is the entry at its position in the Entry Stream, as in MSPST32: ID 0x8000 is the first entry.
- **A name's ID** is looked up in the hash table, as MS-PST describes, and a record found there is used only if the entry it names has that name. Otherwise the Entry Stream is searched, so a name is found even when the hash table is wrong.
- **The map as stored:** `map.guids`, `map.stringStream` and `map.buckets` are its GUID Stream, String Stream and hash buckets. Each entry's `nameid` is its record as stored, and `hashRecord` is the record the hash table should hold for it. `NamedPropertyMap.bucket(of:count:)` gives the bucket a record belongs in.
- **An entry whose name can't be read** has `nameError` instead: a GUID index past the GUID Stream, a numeric name without a GUID, or a string outside the String Stream, not on a 4-byte boundary, or of odd length. Only that entry is lost.
- **A bucket count MS-PST doesn't allow** makes `namedPropertyMap()` throw, as no name can be hashed. MSPST32 then finds no name, and looks up no ID. `.recover` reads such a map.

**Compared with Outlook 97.** In seven undamaged ANSI PSTs, every name and ID PstReader reads matched MSPST32's `GetNamesFromIDs` and `GetIDsFromNames`, in both directions: 1,311 named properties. The two were also compared on 39 copies of two of those files, each with one change to the map and its block's CRC recomputed. MSPST32 neither crashed nor hung on any of them. They agree on what each change loses, except here:
- MSPST32 finds a name only through the hash table. When the hash table is wrong, it doesn't find the name; PstReader does, by searching. The hash table can be wrong because of a damaged record, a bucket count other than the one the records were hashed with, or a string whose CRC no longer matches it.
- A hash record whose `wPropIdx` names another entry gives MSPST32 that entry's ID, even an ID past the end of the Entry Stream. PstReader ignores the record.
- When MSPST32 lists every named property, it lists an entry whose `wPropIdx` isn't its position under `0x8000 + wPropIdx`. Yet looking up that ID doesn't find the entry, and looking up its position does. PstReader always uses the position.
- When any entry's name can't be read, MSPST32 can't list any named property (`MAPI_E_CORRUPT_STORE`), though it still looks up each of the other IDs on its own. PstReader lists the rest.
- An odd string length is an error. MSPST32 reads the byte after the string too, as `.recover` does.

### Reading the file's structure

PstReader reads a file in the three layers MS-PST describes, and each is public. The messaging layer (`PstFile`, `Folder`, `Message`, `Attachment`) is built on the other two, so anything it reads can also be read, and checked, a level down. This is meant for forensics, and for checking files a PST writer makes.

- **The node database** ([MS-PST] 2.2), `file.nodeDatabase`:
  - the `header`;
  - every BTree page of the NBT and BBT, with its entries, and the entries left in its unused slots;
  - every node, with its data block, subnode block and parent;
  - every block, with its offset, size and reference count, its data as stored and decoded, and its trailer;
  - data trees and subnode BTrees.
- **The allocation maps** ([MS-PST] 2.2.2.7.2–2.2.2.7.5), `nodeDatabase.allocationMaps()`: every AMap, PMap and FMap, with its trailer and bits, the DList, and whether any range of the file is marked allocated. Whether the header says they can be trusted is in `areValid`.
- **Heaps, property contexts and table contexts** ([MS-PST] 2.3): `Heap`, `PropertyContext` and `TableContext` read any node's or subnode's heap, PC or TC. Each gives its raw structures: allocations, PC records, columns, row index, and each row's index entry.
- **The messaging layer** ([MS-PST] 2.4): each folder, message and attachment gives its node's `nid`.

```swift
import MAPI  // NID
import PstReader

let file = try PstFile(contentsOf: url)
let nodeDatabase = file.nodeDatabase

// Every node, and where its data is.
for node in try nodeDatabase.nodes() {
    print(node)
}
let store = try nodeDatabase.node(NID.SpecialInternal.messageStore)!
let block = try nodeDatabase.block(store.dataBid)!
print(block.offset, block.size, block.referenceCount)
let stored = try nodeDatabase.storedData(of: block)  // as it is in the file
let decoded = try nodeDatabase.data(store.dataBid)   // decoded

// Entries left in the unused slots of the NBT's pages: they can name nodes that have since been removed.
for page in try nodeDatabase.nodeBTreePages() {
    if case let .nodes(entries) = page.unusedEntries {
        for entry in entries {
            print(entry.nid, entry.bidData)
        }
    }
}

// A node's property context: each record's property ID, type, and value or where its value is.
let storeProperties = try PropertyContext.read(nodeDatabase, nid: store.nid)
for record in storeProperties.records {
    print(record.wPropId, record.wPropType, record.dwValueHnid)
}

// A folder's hierarchy table: one row for each subfolder.
let root = try file.getRootFolder()
let hierarchy = try TableContext(nodeDatabase, nid: NID(type: .hierarchyTable, nid: root.nid))
for row in try hierarchy.rows() {
    print(row.nid, try row.properties.getProperty(id: 0x3001) ?? "")
}
```

### Checking a file

`FileCheck` reads the whole file and lists everything MS-PST says is wrong with it, rather than stopping at the first problem. It's for checking the files a PST writer makes.

```swift
let check = try FileCheck(contentsOf: url)  // or try file.check()
for problem in check.problems {
    print(problem)  // node 0x12D, property 0x3001: invalidColumn(wrongSize(cbData: 8, expected: 4)) ([MS-PST] 2.3.4.2, 2.3.4.4.2)
}
```

Each problem gives what's wrong, where it is (the header, a BTree page, a block, a node or a subnode), the property and table row it's in, if any, and the section of MS-PST that gives the rule. Only an unreadable header throws.

**What it checks:**

- **The node database** ([MS-PST] 2.2):
  - every page's and block's CRC, signature and trailer;
  - BTree pages: keys in order, inside their parent's range and not repeated, each page one level below its parent, and none reached twice;
  - pages and blocks inside the file, not overlapping;
  - every reference to a block finds it, and each block's reference count is one for its BBT entry plus one for each reference, with none left unreferenced;
  - data trees hold the `lcbTotal` they give, an XXBLOCK's entries are XBLOCKs, and no subnode BTree holds itself;
  - every AMap, PMap and FMap: its trailer, and an ANSI page's `dwPadding`;
  - the header's `ibAMapLast` is the last AMap, and its `cbAMapFree` is the free space the AMaps give;
  - when `fAMapValid` says the AMaps are valid, they mark every page, block and map page allocated, and nothing else. Space they mark allocated that nothing uses is listed once for each AMap, with its size: carving recovers the blocks in it. The PMap's reserved pages ([MS-PST] 2.2.2.7.3) aren't counted. Outlook 2013 doesn't maintain `fAMapValid` ([MS-PST] 2.6.1.3.7, note 23), so in its files the AMaps are checked even if they're stale.
- **Heaps, PCs and TCs** ([MS-PST] 2.3):
  - every PC value and table cell is read, and every value stored in a subnode finds it;
  - every property's type is one [MS-OXCDATA] defines;
  - every named property ID (0x8000 or more) in a PC, or in a table column a row has a value in, has an entry in the Name-to-ID-Map ([MS-PST] 2.4.2.2, 2.4.7), as MsgReader's check requires of a .msg file's named property mapping. Aspose.Email breaks this rule: in its three sample files, 2,415 values on messages and in contents tables have IDs past the end of their maps;
  - heap page maps: each allocation inside its block, and the page map just after the last one, at an even offset ([MS-PST] 2.6.2.1.3), where every writer puts it;
  - values of fixed-size types longer than 4 bytes are in allocations of their size;
  - BTHs: keys in order, allocations holding whole records, no index record pointing nowhere, and no levels in an empty one;
  - table columns: in tag order, the size their type needs, inside their part of the row, not overlapping, each with its own Cell Existence bit, and `PidTagLtpRowId` and `PidTagLtpRowVer` where they must be, as PtypInteger32;
  - the Cell Existence Block's size, the row matrix holds whole rows, and the deprecated `hidIndex` is zero;
  - each row index entry gives its own row, and that row has a `PidTagLtpRowId` cell holding the entry's ID;
  - each hierarchy, contents, FAI contents, recipient and attachment table has the columns MS-PST requires of its kind of table ([MS-PST] 2.4.4.4.1, 2.4.4.5.1, 2.4.4.6.1, 2.4.5.3.1, 2.4.6.1.1).
- **The messaging layer** ([MS-PST] 2.4, 2.7):
  - the nodes every file must have, and the message store's required properties, their types, and the folders its entry IDs name;
  - each folder's and message's parent is a folder, and other nodes have none;
  - the properties folders, messages and attachments must have;
  - each folder's hierarchy, contents and associated contents tables list exactly its children, and each row's copies of their properties match theirs;
  - each folder's counts of its messages, unread messages and subfolders;
  - each message's attachment table lists exactly its attachments;
  - the Name-to-ID-Map ([MS-PST] 2.4.7): its streams hold whole records, and its bucket count is one MS-PST allows. Each entry's GUID and string are inside their streams, its string is aligned and of even length, and its `wPropIdx` is its position. No name is stored twice, and the hash table holds exactly one record for each entry, in the bucket the record hashes to. Two writers break the hash table's rules: Aspose.Email stores two records with the wrong `wPropIdx`, and the writer of `enron.pst` and `albert_meyers_000_1_1.pst` put string names' records in the bucket of their string's offset rather than its CRC.

**Where Outlook departs from MS-PST**, the check follows Outlook, so the files Outlook 97's MSPST32 writes check clean:

- MS-PST 2.4.5.1.1 lists `PidTagMessageStatus` as a property every message has, but 2.5.2.3 and 2.5.3.1 say to read it from the folder's contents table, and Outlook stores it only there.
- MS-PST 2.4.5.3 says every message has a recipient table, but Outlook writes none for a message without recipients.
- Outlook leaves a contents table column for a named property ID its Name-to-ID-Map doesn't have, with no value in any row, as in `Outlook98Backup.pst` and the EDRM Enron `sample.pst`. Such a column isn't listed; one that a row has a value in is.
- MS-PST's lists of a table's columns include ones Outlook 2000 and 2003 added, such as the replication columns (`0x0E30`, `0x0E33`, `0x0E34`, `0x0E38`) and a hierarchy table's `PidTagContainerClass`, which files from Outlook 97 to 2002 don't have. Only the columns every version writes are required: they're the ones Outlook 97's Inbox Repair Tool requires, and every sample file has them.

**Compared with Outlook 97.** The check was run on 4,000 copies of 16 PSTs, each with one random change inside a real structure and its CRCs recomputed, and so was MSPST32:

| What MSPST32 did | Copies | The check found a problem in |
|---|---|---|
| Read the file as before | 1,643 | 1,473 |
| Read different values | 743 | 691 |
| Read a different structure | 478 | 477 |
| Lost an object | 550 | 550 |
| Refused the file | 572 | 571 |
| Crashed | 14 | 14 |

The allocation maps were compared separately, on 194 copies of five ANSI PSTs with a damaged AMap, PMap, DList or allocation field in the header. MSPST32 refused every file whose first PMap's trailer was damaged, unless `fAMapValid` was 0, and so does PstReader; it opened every file with a damaged DList, or whose `ibAMapLast`, `cbAMapFree` or `cbPMapFree` was wrong; and it refused a damaged AMap only when it allocated from it as it opened the file. The check reports all of these except the DList, which is optional and may be stale ([MS-PST] 2.2.2.7.4).

The one refusal it doesn't report is a change to the stored password, which MSPST32 rightly asks for. The changes it misses that MSPST32 reads past are mostly in values, where any bytes are valid. Files MSPST32 can't open even undamaged aren't counted. Every crash is one of the bugs in [OutlookBugs.md](OutlookBugs.md).

**Compared with Outlook 97's Inbox Repair Tool.** `SCANPST.EXE` has its own PST code. It was run, with `Tools/Outlook97/scanpst.py`, on 2,250 copies of the 15 Outlook 97 sample files, each with one byte of a block or B-tree page changed and its CRC recomputed:

| | Copies |
|---|---|
| Neither found anything | 640 |
| Both found something | 1,466 |
| Only the check found something | 73 |
| Only the Inbox Repair Tool found something | 65 |
| The Inbox Repair Tool stopped or crashed | 6 |

In 2,072 copies, PstReader's recovery found the same folders and items as the Inbox Repair Tool. What only the check finds are rules the Inbox Repair Tool doesn't enforce, such as a table's deprecated `hidIndex` and the Name-to-ID-Map. The check also enforces the structural rules that only the Inbox Repair Tool found broken: a zero `hidIndex` in an HID that isn't all zero, a page map that isn't just after the allocations, and a table's required columns. The Inbox Repair Tool also checks rules of Outlook's messaging layer that MS-PST doesn't give, and the check doesn't: the receive folder table's message classes, a message's `PidTagDisplayTo`, `PidTagDisplayCc` and `PidTagDisplayBcc` against its recipients (a change it calls "minor"), and its flags against its attachments. Its crashes are in [OutlookBugs.md](OutlookBugs.md).

The check also compares a row's subject with its message's without the prefix marker ([MS-PST] 2.5.3.1.1.1), since some tables leave the marker out. It leaves out `PidTagLtpRowId` and `PidTagLtpRowVer`, which belong to the row, not the object.

### Inspecting a file from the command line

`pstinspect` prints any level of a file, from its folders and messages down to its blocks, and checks it, carves it and saves its attachments, without writing any Swift:

```bash
swift run -c release pstinspect folders Archive.pst
```

| Command | What it prints |
|---|---|
| `info <file>` | The file's type, encryption, header, and how many nodes and blocks it has |
| `folders <file>` | The folder tree, with each folder's NID and message counts |
| `messages <file> <folder>` | A folder's messages: NID, class, subject, sender, date and size. `--associated` for its associated contents |
| `message <file> <message>` | A message's properties, [best body](#message-bodies), recipients and attachments |
| `save-attachment <file> <message> <attachment> --output <path>` | Writes an attachment's data to a file, a piece at a time |
| `names <file>` | The named-property map: each ID's GUID and name or LID |
| `check <file>` | Everything [Checking a file](#checking-a-file) finds, with where it is and the MS-PST section it breaks |
| `carve <file>` | What [Recovering deleted items](#recovering-deleted-items) finds: each item's status, block, offset, and whether its space is free |
| `nodes <file>`, `blocks <file>`, `pages <file>`, `maps <file>` | The NBT, the BBT, their pages, and the allocation maps |
| `node <file> <node>` | A node's entry, data tree and subnodes |
| `block <file> <bid>` | A block's entry, trailer and data as a hex dump. `--stored` for the bytes as stored, still encoded or compressed |
| `properties <file> <node>` | A node's property context: each record's ID, name, type, value, and [where the value is](#where-each-value-is) |
| `table <file> <node>` | A node's table context: its columns, and each row's cells |
| `heap <file> <node>` | A node's heap: its client signature, user root and allocations |

A NID is given in hex, like `0x200024`, or decimal. A subnode is its node's NID and then its own, with a slash between them, so `properties Archive.pst 0x200024/0x8025` prints the properties of attachment `0x8025` of message `0x200024`.

Every command takes these options:
- `--json`: write JSON instead of text, keeping the same fields in the same order;
- `--password <password>` or `--ignore-password`: open a password-protected file;
- `--recover`: read past damage, as `.recover` does, and list what was read past under `readProblems`;
- `--full`: don't shorten long strings and binary values in text (JSON always has them whole);
- `--limit <n>`: list at most n items.

`pstinspect` exits with 0 on success, 1 when `check` finds problems, 2 when it doesn't understand its arguments, and 3 when the file, or what was asked for, can't be read. So `pstinspect check` can fail a script or a CI job.

The commands are in the `PstInspectCore` module, so other tools can run them too: `PstInspect.run(arguments, output:error:)` returns the exit status, and passes the report to `output`.

## Upgrading to 2.2.0

2.2.0 gives each object the calculated properties Outlook 97's own reader gives it (see [Calculated properties](#calculated-properties)). These changes can break code written for 2.1.1:

- **PidTagStoreRecordKey** is the store's record key, not its entry ID, and every object has it. **PidTagStoreProvider** of an ANSI file is the Personal Folders provider's MAPIUID, not the store's record key.
- **Not listed any more**, though `getProperty` still reads them: PidTagStoreProvider on folders and messages, PidTagRtfInSync on a message that doesn't store it, an embedded message's PidTagRecordKey, and a recipient's PidTagLtpRowId and PidTagLtpRowVer.
- **Removed:** an attachment's and an embedded message's PidTagEntryId. An embedded message's PidTagAttachDataObject (`attachDataObject`) is nil: use `getEmbeddedMessage()`, or `properties.location(id:)` for its bytes.
- **Added:** each recipient's PidTagRowid and PidTagInstanceKey.
- **`PropertiesReader.isCalculated(id:)`** is also true for a stored property PstReader doesn't list.
- **`FileCheck.Kind`** has three new cases: `unmappedNamedProperty`, for a named property ID the Name-to-ID-Map has no entry for; `misplacedPageMap`, for a heap page map that isn't just after its allocations; and `missingColumn`, for a table without a column MS-PST requires. A `switch` over `FileCheck.Kind` without a `default` needs cases for them.
- **Only an HID that is all zero is empty.** One whose `hidIndex` is 0 but whose `hidBlockIndex` isn't is invalid: reading it throws `invalidHid`, as MSPST32 gives `MAPI_E_CORRUPT_DATA` for it. `HID.isEmpty` says which is which.
- **A heap allocation can't run into the page map after it.** Reading one throws `invalidHid`, as MSPST32 gives `MAPI_E_CORRUPT_STORE`. `HNDataBlock.ibHnpm` says where the page map is.

2.2.0 also adds `attachment(contentId:)`, `attachment(url:baseURL:)` and `security` to messages (see [Inline images and signed messages](#inline-images-and-signed-messages)). It requires SwiftMAPI 2.5.0.

## Upgrading to 2.1.1

2.1.1 makes PstReader's types `Sendable`, builds it in the Swift 6 language mode, and reads message bodies with SwiftMAPI's `bestBody`. These changes can break code written for 2.1.0:

- **Swift 6.0:** PstReader needs Swift 6.0 or later, Xcode 16 or later, to build. Code using it can still be in the Swift 5 language mode.
- **SwiftMAPI 2.4.1:** PstReader requires SwiftMAPI 2.4.1, for `bestBody`, and WindowsDataTypes 1.2.0, whose types are `Sendable`. SwiftMAPI 2.3.0 changed seven properties that held `Any` into enums, and removed its deprecated names; see [its release notes](https://github.com/hughbe/SwiftMAPI/releases/tag/2.3.0). The one PstReader's own values meet is a rule's condition: `condition.packet as? Restriction.AndRestriction` becomes `if case let .and(and) = condition.packet`.
- **`PstFile` is `final`**, so it can't be subclassed.
- **`PropertiesReader(propertyFactories:)`** takes `@Sendable` closures. Code in the Swift 6 language mode can't capture a non-`Sendable` value in one; Swift 5 code gets a warning.
- **Body accessors removed**, in favour of SwiftMAPI's, which every `MessageStorage` has, so PstReader and MsgReader read bodies the same way:
  - `bodyHtmlString` read only PidTagHtml, so it missed HTML stored in the RTF body. Use `htmlBody`, or `bestBody`.
  - `getBodyRtf()` is `rtfBody`, which is nil instead of throwing when the RTF is damaged.
  - `bodyRtfString`, the RTF markup as a string, is gone: use `rtfBody`'s bytes, or `textBody` or `htmlBody` for what the RTF was made from.
  - `bodyText` is `body`. `textBody` also reads plain text from the RTF body.
- **CompressedRtf** is no longer a direct dependency: SwiftMAPI uses it.

## Upgrading to 2.0.1

2.0.1 reads damaged files as Outlook's MSPST32 does, recovers deleted items, and makes the lower layers public. These changes can break code written for 2.0.0:

- **Damaged files:** `.skipIntegrityChecks` is gone. `.recover` replaces it: it reads past damage, as `.skipIntegrityChecks` did, and more, and lists what it read past in `problems`. See [Recovering damaged files](#recovering-damaged-files).
- **Errors:** `PstReadError` has new cases, so a `switch` over it needs a `default` or cases for `invalidCEntMax`, `entryOutOfOrder`, `missingRowID` and `subnodeTreeNotFound`. `invalidLcbTotal`'s second value is now `capacity:`, the most the data tree can hold, where it was `actual:`.
- **Messages:** a message's `folder` is optional, since a recovered message's folder is often unknown. A message in a folder, or embedded in one, still has it.
- **Value locations:** `PropertiesReader` gains `location(id:)` and `isCalculated(id:)`. `HID` is now `Hashable`. Nothing that existed changes.
- **Named properties:** `file.namedPropertyMap()` gives the Name-to-ID-Map, and `NAMEID` is public. `PstReadError` gains `invalidNamedProperty`, and `FileCheck.Kind` gains `namedPropertyMap`. A map whose bucket count MS-PST doesn't allow is now refused, so `getProperty(name:)` finds no name in such a file, as MSPST32 finds none; `.recover` reads it.
- **Allocation maps:** a file whose first PMap's trailer is damaged is now refused, with `invalidPageMap`, as MSPST32 refuses it. `ROOT.fAMapValid` is `.invalid` for a value MS-PST doesn't define, which only `.recover` reads past; `fAMapValidRawValue` is the byte as stored.

## Upgrading from 1.x

2.0.0 reads files more correctly, as Outlook does, and only reads what you use. Some of that changes public API:

- **Passwords:** a password-protected file throws `passwordRequired` or `incorrectPassword` unless you give its password. Open it with `password: .ignoreProtection` to read it anyway. See [Password-protected files](#password-protected-files).
- **Damaged files:** pages and blocks are checked as Outlook checks them, so a damaged item is left out or reported instead of read as if it were intact. `.recover` reads past damage instead, and lists what it read past in `problems`. See [Damaged files](#damaged-files) and [Recovering damaged files](#recovering-damaged-files).
- **SwiftMAPI 2.1:** property values use SwiftMAPI 2.1's types, which fix many values 1.x read wrongly (dates, counters, flags). Integers are signed, as MS-OXCDATA defines them, so `emailCount`, `unreadCount` and `sizeInBytes` are `Int32?`. SwiftMAPI's README lists every change.
- **Folders:** `Folder` is a class, and its `children` and `searchFolders` are read the first time they're used. `getRootFolder()` throws where `rootFolder` returns nil. `folder.messages()` reads messages one at a time; see [Large files](#large-files).
- **Errors:** a folder, message or attachment that can't be fully read reports why, in `propertiesError`, `recipientsError`, `attachmentsError` or `subfoldersError`, rather than being dropped.
- **Lower-level reading:** the node database, heaps, PCs and TCs are public, in place of `readBlock(dataBid:)` and `readSubNodeBlock(subNodeTree:nid:)`. See [Reading the file's structure](#reading-the-files-structure).


## Development

- **Tests:** `swift test` reads every file in `Tests/PstReaderTests/Resources`, including password-protected, damaged and Outlook 97 samples. CI runs them on macOS, and on Linux with Swift 6.0 and the latest Swift, and runs the tests that read one file from several threads or tasks with the thread sanitizer: `swift test --sanitize=thread --filter "LazyAndConcurrentReadingTests|SwiftConcurrencyTests"`.
- **Outlook 97 samples:** [Tools/Outlook97](Tools/Outlook97/README.md) has Outlook 97's own Personal Folders provider write PSTs with known contents, and makes the damaged samples. It also records what MSPST32 itself reports about each object, for `Outlook97MapiTests.swift`, and with `MSGREADER` set saves each message as a .msg file for MsgReader's tests. [OutlookBugs.md](OutlookBugs.md) lists the bugs found in that provider.
- **Benchmarks:** `Benchmarks` is its own package, so it adds nothing to PstReader's build. It times opening every test file, reading the folder tree, reading every property and describing everything:

  ```bash
  cd Benchmarks
  swift build -c release -Xswiftc -enable-testing
  .build/release/pstbench ../Tests/PstReaderTests/Resources
  ```

  Its `values` and `dump` modes print every value and every description, so two builds can be compared byte for byte before and after a change.

## Resources

- [https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h](https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h)
