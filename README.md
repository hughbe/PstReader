# PstReader

Swift library for reading ANSI and Unicode Outlook Personal Folders files. The format reference is [MS-PST revision 11.2](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-pst/141923d5-15ab-4ef1-a524-6dce75aae546), published on 18 February 2025.

The reader also handles the 4 KiB-page Unicode OST layout (`wVer == 36`). It reports `PstReadError.unsupportedWindowsInformationProtection` when the header declares Windows Information Protection encryption (`bCryptMethod == 0x10`). Version 37 files with a supported encoding method follow the Unicode PST path.

## Usage

Add the following line to your project's SwiftPM dependencies. PstReader needs Swift 6.0 or later (Xcode 16 or later), and works from code in the Swift 5 or Swift 6 language mode:
```swift
.package(url: "https://github.com/hughbe/PstReader", from: "2.1.3"),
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
- `getRootFolder()` reads only the root folder, and `getIpmSubtree()` only the folder that holds the folders a user sees, such as the Inbox. Outlook names that folder "Top of Personal Folders", and Outlook 2010 and later "Top of Outlook data file". A folder's `children` and `searchFolders` are read the first time they're used, and then kept.
- `folder.messages()` is a collection over the folder's contents table. A message's properties are read when it's used, so `messages().count` or `messages()[1000]` don't read the others. `getMessages()` still returns an array of them all.
- A value is decoded the first time it's read, and then kept. `properties.propertyIds` lists an object's property IDs without reading any value.
- `attachment.readData { piece in … }` reads an attachment's data a block at a time, and `attachment.writeData(to:)` writes it to a file the same way, so a large attachment never has to fit in memory. `attachDataBinary` still gives all of it as one `Data`.

```swift
guard let inbox = file.ipmSubtree?["Inbox"] else {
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

#### What is checked

PstReader checks these as it reads a file ([MS-PST] sections 2.2.2.6–2.2.2.8):

- The header's `dwCRCPartial` and, in Unicode files, `dwCRCFull`.
- That the file is at least as long as the header's `ibFileEof`, and that its `fAMapValid` is one of the values MS-PST defines.
- The first PMap's trailer, at `0x4600` ([MS-PST] 2.2.2.7.3), unless `fAMapValid` says the maps aren't valid: MSPST32 refuses the file otherwise. PstReader doesn't use the PMap, and checks only the first, as MSPST32 does; `FileCheck` checks them all.
- Each node and block BTree page's CRC and signature ([MS-PST] 5.5), and its header: `cbEnt` must hold an entry, `cEntMax` must be the number of entries of that size the page holds, and `cEnt` can't be more ([MS-PST] 2.2.2.7.7.1).
- Each block's trailer: its `cb` and `bid` must be the block's, its `wSig` must be the signature of its offset and BID, and its `dwCRC` must match the block's data.

#### What a damaged part loses

As with MSPST32, only what the damaged block holds is lost:

| Damaged | Result |
|---|---|
| Header, a root BTree page, or the first PMap | `PstFile` throws (`invalidHeaderCRC`, `fileTruncated`, `invalidPage`, `invalidPageMap`) |
| The message store or the receive folder table (NID `0x62B`) | `PstFile` throws. MSPST32 reads both when it logs on, so PstReader reads them in full when it opens a file: their blocks, heaps, BTHs, table definitions, rows and values. Like MSPST32, it reads the receive folder table's rows in row matrix order, checks only its row index's `bType`, `cbKey` and `cbEnt`, and doesn't read the subnode BTree of either node, or the root folder's. Like MSPST32, it also refuses a PST whose message store has no PidTagPstPassword stored as a PtypInteger32, or whose receive folder table has no PidTagMessageClass column of the file's string type or no column `0x66050003` |
| The Name-to-ID-Map (NID `0x61`) | `PstFile` throws, as Outlook 2003's and 2007's MSPST32 refuse the file. It reads the map's heap and BTH, and requires PidTagNameidBucketCount as a PtypInteger32 from 1 to `0x1000` and the GUID, entry and string streams as PtypBinary values it can read. A hash bucket isn't read until a name is looked up |
| The root folder's blocks | `PstFile` throws `invalidBlock`. Damage inside the root folder's property context only sets its `propertiesError` |
| A BTree page below the root | Only the nodes or blocks below it are lost; whatever needs one throws `invalidPage` |
| A folder's properties | The folder is still listed and its subfolders and messages still read; its stored properties are missing and `propertiesError` says why |
| A folder's hierarchy table | `subfoldersError`; `children` and `searchFolders` are empty |
| A folder's contents table | `getMessages()` or `getAssociatedContents()` throws, even for an empty folder |
| A message's or attachment's properties | `getMessageDetails()` or `getAttachmentDetails()` throws |
| A value stored in blocks of its own, such as a large body or attachment data | Only that value is lost. `getAllProperties()` leaves it out and returns the rest, as MAPI's `GetProps` does; `getAllProperties(unreadable:)` also says which values were left out and why |
| A message's or attachment's subnode BTree | The message or attachment is still read; values stored in subnodes are missing and `propertiesError` says why. A message's recipients and attachments are then unavailable too |
| A message's recipient or attachment table | `recipientsError` or `attachmentsError`; the rest of the message is still read |

#### Damaged structures

Where a structure is wrong but its block's CRC is right, PstReader reads it as MSPST32 does:

- A property context's records and a subnode BTree's entries are sorted, and MSPST32 finds them by binary search. One out of order, or repeating an ID, is read only if such a search would find it; the rest are left out.
- A table's columns are sorted by tag, and MSPST32 finds them by binary search too. A column the search misses has no value in any row, as in Outlook 97 to 2003. Outlook 2007's MSPST32 adds such a column to the table again, filled from each row's object, and saves it ([OutlookVersions.md](OutlookVersions.md#a-tables-columns-out-of-order)).
- A value in a data tree whose `lcbTotal` is wrong is `lcbTotal` bytes long: cut short, or with zeros after the data, where MSPST32 returns the last block's padding and trailer and then memory it never filled (see [OutlookBugs.md](OutlookBugs.md)). When a data block before the last holds less than a whole block, the next block starts where MSPST32 puts it, as if the smaller block were full, and the bytes between are zeros, where MSPST32 leaves memory it never filled. An `lcbTotal` more than the tree's blocks could hold is an error (`invalidLcbTotal`), where MSPST32 still tries to return it. A data tree with no blocks is an error (`invalidCEnt`).
- A table with no columns, or whose row matrix can't be found, is an error (`invalidColumnCount`, `invalidHid` or `noSuchNode`), even if it has no rows.
- A table's rows are the whole rows in its row matrix, in ascending order of `PidTagLtpRowId`, as Outlook 2007's MSPST32 gives them. The row index isn't used to find them, so a row index entry that is missing, repeated or past the end changes nothing. Outlook 97 to 2003 find each row through the row index, and with such an entry they give a row twice, leave one out or can't read the table ([OutlookVersions.md](OutlookVersions.md#a-tables-row-index)). No version compares the number of rows with the row index.
- In a row matrix stored in a subnode, each block but the last holds a full block of rows, and is padded after them to the block's full size ([MS-PST] 2.3.4.4); a block that isn't is an error (`rowMatrixBlockNotFull`). The last block holds whole rows, or it's an error (`invalidRowMatrixRemainder`). When `lcbTotal` is more than the blocks hold, the extra bytes are read as zeros at the end of the last block, as MSPST32 reads them: whole rows of zeros have no `PidTagLtpRowId`, so they're left out, and a part row is an error.
- A heap, property tree or table definition that doesn't hold together loses what it holds, as in the table above.
- A property context's BTH must have 2-byte keys and 6-byte entries, and a table's row index 4-byte keys and 2-byte entries in ANSI files or 4-byte ones in Unicode files ([MS-PST] 2.3.3, 2.3.4.3); otherwise it's an error (`invalidCbKey` or `invalidCbEnt`), as MSPST32 can't read it either. 0xAC tables have 4-byte row index entries even in ANSI files.
- BTree pages are binary-searched, as MSPST32 does. The first entry of a branch page covers every key before the second's, so a damaged first key loses nothing.
- A table's rows give their object by their `PidTagLtpRowId` cell, not by the row index's key. MS-PST says the two must match ([MS-PST] 2.3.4.4.1); MSPST32 uses the cell, so a row whose index key is damaged still gives the right folder, message or attachment, and a row without the cell is left out.
- A GUID value that isn't 16 bytes is an error (`invalidPropertySize`).
- A value naming a subnode its node doesn't have is an error when it's read (`noSuchNode`). MSPST32 refuses a message store with one.
- A BTH allocation that isn't a whole number of records, or a row matrix in a heap that isn't a whole number of rows, is an error (`invalidBthAllocation`, `invalidRowMatrixRemainder`). MSPST32 refuses a store whose receive folder table has either. Neither appears in any of the 73 sample files.
- A BTH index record whose `hidNextLevel` is 0 is an error (`emptyIndexRecord`): only `hidRoot` may be 0, in an empty BTH ([MS-PST] 2.3.2.1, 2.3.2.2).
- An XXBLOCK that names data blocks instead of XBLOCKs is an error (`dataBlockInXXBlock`), as MSPST32 can't read the data either ([MS-PST] 2.2.2.8.3.2).

#### Where PstReader differs from MSPST32

- MSPST32 also rejects a branch page entry whose child page has a `cLevel` that isn't below its own. PstReader doesn't, because Aspose.Email writes files like this (`destination.pst` has a level-3 page below a level-2 one) with intact entries.
- MSPST32 misreads a data tree, and refuses a heap, when a block other than the last isn't full, and refuses both when an XBLOCK other than the last in an XXBLOCK isn't full. It also refuses a BTH with more than two levels. MS-PST allows all of these, and PstReader reads them. [SpecDifferences.md](SpecDifferences.md) has the details.
- When MSPST32 opens a file that lacks some default folders, such as Inbox or Sent Items, it creates them. PstReader only reads, so it reports such a file as it is.
- MSPST32 also rejects a page whose trailer has a different BID from the header or parent page entry that points to it. PstReader only checks pages' CRCs and signatures, because Aspose.Email writes files like this: when it rewrites a page, it leaves the old BID in whatever points to it. The pages are otherwise intact. `FileCheck` reports them.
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
  - a table whose rows' cell existence block starts past the end of the row;
  - a data tree whose `lcbTotal` is more than its blocks hold.

### Recovering damaged files

The rules above make PstReader strict by default, which suits code that writes PSTs and wants invalid files rejected. For forensics and recovery, open a file with `.recover` instead. PstReader then reads past damage wherever it can, and gets back more than Outlook would:

- A file is opened even if Outlook would refuse it.
- Pages and blocks whose CRCs are wrong are read as they are.
- An entry that's out of order is still found. This applies to the node and block BTrees, subnode trees, property records and table columns.
- A BTree page or BTH header that gives the wrong entry size is read with the size MS-PST requires.
- A table row without a `PidTagLtpRowId` cell gives its object by the row index's key.
- A data tree whose `lcbTotal` is wrong returns all of its blocks' data, neither cut short nor padded, and data blocks an XXBLOCK names are read as they are.
- A row matrix block that isn't padded to its full size is read.
- A BTH or row matrix with a partial record or row at its end gives the whole ones, and a BTH index record that points nowhere loses only the records below it.
- A value in a subnode that isn't there is left out, and the object's other values are still read.
- A damaged first PMap, or an `fAMapValid` MS-PST doesn't define, is ignored. The AMaps are then taken as invalid.
- A Name-to-ID-Map whose bucket count isn't from 1 to `0x1000` is read, and names are found in it by searching. A string name of odd length is read as MSPST32 reads it, with the next byte as its last character's high byte.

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

- Recovered messages are ordinary `Message`s, with recipients and attachments, but only the properties their PC stores: none are calculated.
- Recovered folders, attachments whose message didn't survive, and other objects come with their properties.
- Whatever has been overwritten is gone. When a recovered PC's values in subnodes can't be found, its `subnodesError`, and a message's `propertiesError`, `recipientsError` and `attachmentsError`, say so.
- A recovered message is an earlier version of the message with the same search key, if there is one, and deleted if not. Anything else is identified by the NBT entry left in an unused page slot, when there is one, and otherwise its status is `.unknown`.
- Most recovered PCs don't say which subnode BTree holds their values. PstReader picks the surviving tree that holds every subnode the PC refers to, and `subnodesFoundBy` says whether that was the only such tree or the closest of several.
- At a lower level, `items.carving`, or `nodeDatabase.carve()`, gives:
  - every block the BBT doesn't reference: its BID, offset, trailer, whether the BBT lists another copy, and whether its AMap marks its space `.free` or `.allocated`. A deleted object's blocks are usually in free space, which Outlook may reuse at any time. Unreferenced blocks in allocated space were never freed, as MS-PST requires ([MS-PST] 2.6.1.1.3): in `enron.pst`, 396 of them, holding old versions of objects;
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
- `location.zeros` gives where a value has zero bytes that aren't in the file, as ranges of its bytes, and the spans fill the rest. A damaged data tree adds them: at the end, where its `lcbTotal` is more than its blocks hold, and after a data block before the last that holds less than a whole block.

Every stored value PstReader returns as stored, of every folder, message, contents table row, recipient, attachment and embedded message in the 73 sample files was read back from the bytes its location gives: 558,307 values. All but 4 decode, independently of the reader, to the value the reader returns. The 4 are in `pstreadertests@outlook.com.ost`: contents table rows whose `PidTagSentRepresentingName` cell names an allocation holding a conversation index, which isn't valid UTF-16. The reader reads those same bytes, and returns an empty string for them.

### Stored values

`properties.storedValue(id:)` gives a stored property's type and bytes before they're decoded, to copy a value without changing it, for example into a .msg file with [MsgReader](https://github.com/hughbe/MsgReader)'s `MsgFileWriter`. A decoded value can lose detail: a `Date` can't hold every FILETIME exactly, a currency value is decoded to a `Double`, and a PtypString8 value is decoded to a `String` without its bytes.

```swift
switch try message.properties.storedValue(id: 0x0E06) {  // PidTagMessageDeliveryTime
case let .bytes(type, data)?:
    print(type, data.count)  // 64 (PtypTime) 8
case let .values(type, values)?:
    print(type, values.count)  // a PtypMultipleString, PtypMultipleString8 or PtypMultipleBinary, value by value
case nil:
    break  // not stored
}
```

- A fixed-length value has its type's size: 1 byte for PtypBoolean, 2 for PtypInteger16, 4 for PtypInteger32, and 8 for PtypTime. The rest of a PC record or table cell is left out.
- Strings are as stored. A PtypString8 value is in the code page `properties.string8CodePage` gives, which is the one PstReader decodes it with.
- As with `location(id:)`, this is the stored value even where PstReader calculates the value `getProperty` returns.

Every stored value of every folder, message, recipient and attachment in the sample files decodes to the value `getProperty` returns, for every type that decodes without a code page.

### Calculated properties

Some properties aren't stored, but calculated when they're read ([MS-PST] 2.5), such as an object's entry ID, or a message's subject without its prefix. PstReader gives each object the properties Outlook's own reader, MSPST32, lists for it, with the same values: `OutlookMapiTests.swift` checks every message, recipient, attachment, embedded message, folder and message store in the Outlook 97, 98, 2000, 2002 and 2003 samples, ANSI and Unicode, against what that version's MSPST32 itself reported. Where MS-PST and MSPST32 disagree, PstReader follows MSPST32, and MAPI's own definitions:

- PidTagStoreRecordKey is the message store's record key, as MAPI defines it. MS-PST gives the store's entry ID.
- PidTagStoreProvider is the Personal Folders provider's own MAPIUID (`4E495441-F9BF-B801-00AA-0037D96E0000`), as MAPI defines it, which Outlook 2003 gives for Unicode files too. The message store, folders and messages that aren't embedded list it, as in Outlook 2002 and 2003; Outlook 97 to 2000 list it only on the message store. MS-PST gives the store's record key, and lists it on every object.
- PidTagRtfInSync is listed on every message, as in Outlook 2003 to 2010, and given as Outlook 2007 and 2010 give it. A stored value is given as it is, as every version but Outlook 2003 gives it. Otherwise it's true if the message has an RTF body, or no body at all, as Outlook 2003 to 2010, which never store it, give it. When the RTF body can't be read, it's an error, stored or not, where Outlook 2003 gives true. When a message stores it as false and has an HTML body, Outlook 2007 and 2010 give an RTF body they make from the HTML, and PstReader gives the stored RTF body. MS-PST gives true only for a message with an RTF body and a stored value of true. This decides whether a message with plain text and RTF has the RTF as its best body ([MS-OXBBODY]).
- The message store's default folders' entry IDs (PidTagIpmSubtreeEntryId, PidTagIpmOutboxEntryId, PidTagIpmWastebasketEntryId, PidTagIpmSentMailEntryId, PidTagViewsEntryId, PidTagCommonViewsEntryId and PidTagFinderEntryId) are given as Outlook 97's to 2003's MSPST32 give them. A stored entry ID is kept if it names a folder in the file: 24 bytes, with no flags, the store's provider UID and the NID of a normal or search folder. Otherwise the entry ID is that of the folder with the default name, such as "Deleted Items", in the parent's hierarchy table: the root folder's, or the IPM subtree's for Outbox, Deleted Items and Sent Items. Without such a folder there's no value, where MSPST32 creates the folder.
- A PtypString8 or PtypString value ends at its first NUL, as MAPI passes a string and as MSPST32 gives it.
- PtypString8 and PtypString values are decoded with SwiftMAPI, as MsgReader decodes them, so a value reads the same from a .pst and a .msg file. A PtypString8 is in the message's PidTagMessageCodepage, or Windows-1252 without one. A byte Windows-1252 doesn't define is the character with its value, as Windows gives it, and bytes a code page can't decode are read as UTF-8 if they're valid UTF-8 and as Windows-1252 otherwise. In a PtypString, an unpaired surrogate is U+FFFD.
- A folder's PidTagContentCount and PidTagContentUnreadCount are the stored counts less its hidden messages, as MS-PST says.
- MSPST32 reads the properties MS-PST requires of a folder, message or attachment ([MS-PST] 2.4.4.1.1, 2.4.5.1.1, 2.4.6.2.1) with the types MS-PST gives them, and gives `MAPI_E_NOT_FOUND` for one stored with another type. It does the same for a message's PidTagSubject, PidTagDisplayTo, PidTagDisplayCc and PidTagDisplayBcc. PstReader gives such a property no value, or an empty string for the display names, as MSPST32 lists them. Outlook 2003's MSPST32 also gives no value for a body stored with another type: PidTagBody that isn't a string, PidTagRtfCompressed that isn't binary, or PidTagHtml that's neither binary nor PtypString8. PstReader does the same, and its best body and PidTagRtfInSync treat the message as having no such body. Outlook 97 to 2002 give these bodies as stored. Other properties are given as stored, whatever their type, in every version. `FileCheck` reports a required property stored with another type.
- An embedded message has no PidTagEntryId and lists no PidTagRecordKey. MS-PST lists both, but its NID is a subnode's, so an entry ID made from it would name another node, or none.
- An attachment has no PidTagEntryId, as MS-PST and MSPST32 agree. Each recipient lists PidTagRowid and PidTagInstanceKey, from its table row's PidTagLtpRowId, which with PidTagLtpRowVer is the table's own bookkeeping: `getProperty` reads those two, but they aren't listed.
- PtypObject properties are opened, not read: PidTagMessageRecipients and PidTagMessageAttachments, a folder's PidTagContainerHierarchy, PidTagContainerContents and PidTagFolderAssociatedContents, and the store's PidTagReceiveFolderSettings. MS-PST and MSPST32 list them; PstReader doesn't, but `getProperty` gives MS-PST's value for them, true. An embedded message's PidTagAttachDataObject has no value either: `getEmbeddedMessage()` reads the message, and `properties.location(id:)` gives its bytes. MsgReader does the same, so a message reads the same from a .pst as from a .msg.

Where PstReader still differs from MSPST32:

- PidTagAccess, PidTagAccessLevel and PidTagStoreSupportMask describe what the open session may do, not the file, so PstReader doesn't give them.
- MSPST32 makes PidTagStoreEntryId, and the store's PidTagEntryId, from the path it opened the file from. PstReader gives them only if the message store stores its entry ID ([MS-PST] 2.5.3.1.1), as none of Outlook 97's files do.
- PstReader lists every stored property, including some that MSPST32 hides: the store's PidTagPstPassword, a folder's or message's properties in the provider's own range, 0x6600 to 0x67FF, and the properties Outlook 2007 adds. These are the store's PidTagLatestPstEnsure, a folder's PidTagPstHiddenCount and PidTagPstHiddenUnread, and a message's PidTagReplItemid, PidTagReplChangenum and PidTagReplVersionHistory.
- The store's PidTagStoreState is `STORE_HAS_SEARCHES` when the file has a search activity list, as MS-PST says. Every file Outlook writes has one. Outlook 97's to 2003's MSPST32 give 0, and Outlook 2007's and 2010's give `STORE_HAS_SEARCHES`.
- MSPST32 gives the store's PidTagDisplayName from the profile, as the name the file was added under, not from the file. PstReader gives the stored name.
- MSPST32 creates any default folder that's missing when it logs on, and then gives PidTagValidFolderMask as 0xFF. PstReader gives the stored mask, and no entry ID for a folder MSPST32 would create.
- MSPST32 doesn't open a message whose PidTagMessageFlags is stored as a type other than PtypInteger32. PstReader opens it and gives no flags.
- Outlook 2003's MSPST32 gives a PidTagHtml stored as PtypString8 as binary, and Outlook 2002's gives a binary PidTagHtml as PtypString8. PstReader gives it as stored, as Outlook 97's, 98's and 2000's MSPST32 do. When a message has only an HTML body, Outlook 2003's also gives a plain text and an RTF body made from it, which PstReader doesn't.
- A string too large for `GetProps` is read through a stream, which gives every byte, including any after a NUL. PstReader ends the string at its first NUL there too.
- When a message store's records repeat a property ID or are out of order, the records MSPST32 adds or changes as it logs on move the others, so its binary search can then find a different record. PstReader reads the records as they're stored. `FileCheck` reports such a store.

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

- An ID's name is the entry at its position in the Entry Stream, as in MSPST32: ID 0x8000 is the first entry.
- A name's ID is looked up in the hash table, as MS-PST describes, and a record found there is used only if the entry it names has that name. Otherwise the Entry Stream is searched, so a name is found even when the hash table is wrong.
- `map.guids`, `map.stringStream` and `map.buckets` are the map as stored: its GUID Stream, String Stream and hash buckets. Each entry's `nameid` is its record as stored, and `hashRecord` is the record the hash table should hold for it. `NamedPropertyMap.bucket(of:count:)` gives the bucket a record belongs in.
- An entry whose name can't be read has `nameError` instead: a GUID index past the GUID Stream, a numeric name without a GUID, or a string outside the String Stream, not on a 4-byte boundary, or of odd length. Only that entry is lost.
- A bucket count MS-PST doesn't allow makes `namedPropertyMap()` throw, as no name can be hashed. MSPST32 then finds no name, and looks up no ID. `.recover` reads such a map.

#### Compared with Outlook 97

In seven undamaged ANSI PSTs, every name and ID PstReader reads matched MSPST32's `GetNamesFromIDs` and `GetIDsFromNames`, in both directions: 1,311 named properties. The two were also compared on 39 copies of two of those files, each with one change to the map and its block's CRC recomputed. MSPST32 neither crashed nor hung on any of them. They agree on what each change loses, except here:

- MSPST32 finds a name only through the hash table. When the hash table is wrong, it doesn't find the name; PstReader does, by searching. The hash table can be wrong because of a damaged record, a bucket count other than the one the records were hashed with, or a string whose CRC no longer matches it.
- A hash record whose `wPropIdx` names another entry gives MSPST32 that entry's ID, even an ID past the end of the Entry Stream. PstReader ignores the record.
- When MSPST32 lists every named property, it lists an entry whose `wPropIdx` isn't its position under `0x8000 + wPropIdx`. Yet looking up that ID doesn't find the entry, and looking up its position does. PstReader always uses the position.
- When any entry's name can't be read, MSPST32 can't list any named property (`MAPI_E_CORRUPT_STORE`), though it still looks up each of the other IDs on its own. PstReader lists the rest.
- An odd string length is an error. MSPST32 reads the byte after the string too, as `.recover` does.

### Reading the file's structure

PstReader reads a file in the three layers MS-PST describes, and each is public. The messaging layer (`PstFile`, `Folder`, `Message`, `Attachment`) is built on the other two, so anything it reads can also be read, and checked, a level down. This is meant for forensics, and for checking files a PST writer makes.

- The node database ([MS-PST] 2.2), `file.nodeDatabase`:
  - the `header`;
  - every BTree page of the NBT and BBT, with its entries, and the entries left in its unused slots;
  - every node, with its data block, subnode block and parent;
  - every block, with its offset, size and reference count, its data as stored and decoded, and its trailer;
  - data trees and subnode BTrees.
- The allocation maps ([MS-PST] 2.2.2.7.2–2.2.2.7.5), `nodeDatabase.allocationMaps()`: every AMap, PMap and FMap, with its trailer and bits, the DList, and whether any range of the file is marked allocated. Whether the header says they can be trusted is in `areValid`.
- Heaps, property contexts and table contexts ([MS-PST] 2.3): `Heap`, `PropertyContext` and `TableContext` read any node's or subnode's heap, PC or TC. Each gives its raw structures: allocations, PC records, columns, row index, and each row's index entry.
- The messaging layer ([MS-PST] 2.4): each folder, message and attachment gives its node's `nid`.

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

### What each part of the file holds

`file.layout()` divides the whole file into regions, in order: the header, the DList and reserved space, each AMap, PMap and FMap page, each page of the node and block BTrees, each block the block BTree lists, and the space between them. Each block comes with the nodes that use it, so every byte of the file can be traced to a folder, message, attachment or table, or to none.

```swift
let layout = try file.layout()
for region in layout.regions {
    // .header, .reserved, .densityList, .allocationMap(type), .nodeBTree, .blockBTree, .dataBlock, .internalBlock,
    // .unreferencedBlock, .free or .unaccounted
    print(region.range, region.kind, region.level ?? "")
    for use in region.uses {
        // The node, the subnodes from it down to the one that uses the block, and whether the block is part of a
        // subnode BTree rather than of data.
        print(use.node, use.subnodes, use.inSubnodeBTree)
    }
}
print(layout.bytesByKind[.free] ?? 0)
let here = layout.regions(overlapping: 0x4400 ..< 0x4600)
```

- A block's region runs from its offset to the end of its trailer, rounded up to the block alignment ([MS-PST] 2.2.2.8).
- A block that's listed but that no node's data tree or subnode BTree reaches is `.unreferencedBlock`. Space in no listed block or page is `.free` where the AMaps mark it free, and `.unaccounted` where they mark it allocated or can't be trusted. Both can hold the bytes of something deleted.
- `unreadableNodes` lists nodes whose data tree or subnode BTree couldn't be read. Their blocks show as unreferenced.
- It reads every node's data tree and subnode BTree. For the largest sample file, 59 MB with 12,655 regions, that takes 0.12 seconds in a release build.

Each object also gives the `file` it's in, so the blocks and nodes behind a folder, message, recipient or attachment can be found from it. A heap value's `HID` gives its `rawValue`, the 32-bit HNID a property record stores for it.

### Checking a file

`FileCheck` reads the whole file and lists everything MS-PST says is wrong with it, rather than stopping at the first problem. It's for checking the files a PST writer makes.

```swift
let check = try FileCheck(contentsOf: url)  // or try file.check()
for problem in check.problems {
    print(problem)  // node 0x12D, property 0x3001: invalidColumn(wrongSize(cbData: 8, expected: 4)) ([MS-PST] 2.3.4.2, 2.3.4.4.2)
}
```

Each problem gives what's wrong, where it is (the header, a BTree page, a block, a node or a subnode), the property and table row it's in, if any, and the section of MS-PST that gives the rule. Only an unreadable header throws.

#### What it checks

- The header: whether it says a program has the file open. Outlook sets `dwReserved1` and `dwReserved2` when it opens a file and clears them when it closes it, so a file with them set was copied while open, or Outlook stopped without closing it.
- The node database ([MS-PST] 2.2):
  - every page's and block's CRC, signature and trailer;
  - BTree pages: keys in order, inside their parent's range and not repeated, each page one level below its parent, and none reached twice. Each page's trailer gives the BID that the header or parent page entry pointing to it gives, as MSPST32 requires ([MS-PST] 2.2.2.7.1);
  - no NBT entry, BBT entry or block trailer has a BID with its reserved bit set ([MS-PST] 2.2.2.2). MSPST32 ignores the bit in an NBT entry, apart from Outlook 2007's in a table's, but can't find a block whose BBT entry has it. Outlook sets the bit in some of the BIDs that XBLOCKs, XXBLOCKs and SLBLOCKs hold, and in about half of its page BIDs (it counts page BIDs up one at a time), so those aren't checked;
  - in a Unicode file, each NBT entry's NID and each intermediate NBT page's key is a 4-byte NID extended to 8 bytes with zeros ([MS-PST] 2.2.2.7.7.4). The `dwPadding` of NBT and BBT entries isn't checked, because Outlook writes other values there;
  - pages and blocks inside the file, not overlapping;
  - every reference to a block finds it, and each block's reference count is one for its BBT entry plus one for each reference, with none left unreferenced;
  - data trees hold the `lcbTotal` they give, an XXBLOCK's entries are XBLOCKs, and no subnode BTree holds itself;
  - every AMap, PMap and FMap: its trailer, and an ANSI page's `dwPadding`;
  - the header's `ibAMapLast` is the last AMap, and its `cbAMapFree` is the free space the AMaps give;
  - when `fAMapValid` says the AMaps are valid, they mark every page, block and map page allocated, and nothing else. Space they mark allocated that nothing uses is listed once for each AMap, with its size: carving recovers the blocks in it. The PMap's reserved pages ([MS-PST] 2.2.2.7.3) aren't counted. Outlook 2013 doesn't maintain `fAMapValid` ([MS-PST] 2.6.1.3.7, note 23), so in its files the AMaps are checked even if they're stale.
- Heaps, PCs and TCs ([MS-PST] 2.3):
  - every PC value and table cell is read, and every value stored in a subnode finds it;
  - every property's type is one [MS-OXCDATA] defines;
  - every named property ID (0x8000 or more) in a PC, or in a table column a row has a value in, has an entry in the Name-to-ID-Map ([MS-PST] 2.4.2.2, 2.4.7), as MsgReader's check requires of a .msg file's named property mapping. Aspose.Email breaks this rule: in its three sample files, 2,415 values on messages and in contents tables have IDs past the end of their maps;
  - heap page maps: each allocation inside its block, the page map just after the last one, at an even offset ([MS-PST] 2.6.2.1.3), where every writer puts it, and a `cFree` that counts the freed allocations, those of length 0;
  - values of fixed-size types longer than 4 bytes are in allocations of their size;
  - BTHs: keys in order, allocations holding whole records, no index record pointing nowhere, and no levels in an empty one;
  - table columns: in tag order, the size their type needs, inside their part of the row, not overlapping, each with its own Cell Existence bit, and `PidTagLtpRowId` and `PidTagLtpRowVer` where they must be, as PtypInteger32;
  - the Cell Existence Block's size, the row matrix holds whole rows, each of its blocks but the last is full, and the deprecated `hidIndex` is zero;
  - each row index entry names a row in the row matrix, no two name the same row, every row is named, and the row's `PidTagLtpRowId` cell holds the entry's ID;
  - each hierarchy, contents, FAI contents, search contents, recipient and attachment table has the columns MS-PST requires of its kind of table, with the types it gives them ([MS-PST] 2.4.4.4.1, 2.4.4.5.1, 2.4.4.6.1, 2.4.8.6.2.1, 2.4.5.3.1, 2.4.6.1.1). A string column has the file's string type. The receive folder table has the two columns MSPST32 requires.
- The messaging layer ([MS-PST] 2.4, 2.7):
  - the nodes every file must have, and the message store's required properties, their types, and the folders its entry IDs name;
  - each folder's and message's parent is a folder, and other nodes have none;
  - the properties folders, search folders, messages and attachments must have;
  - each folder's hierarchy, contents and associated contents tables list exactly its children, and each row's copies of their properties match theirs. A row doesn't have a value for a property its object must store, such as a message's subject or a folder's display name, when the object has none;
  - each folder's counts of its messages, unread messages and subfolders;
  - each message's attachment table lists exactly its attachments;
  - search ([MS-PST] 2.4.8): each search criteria object is read as a PC, and each search folder's search contents table lists messages. The search management queue and each search update queue hold whole 20-byte SUDs, their head (the node's `nidParent`) is at one, no SUD has the type SUDT_NULL, and each SUD that adds or changes a search folder names one, unless a later SUD deletes it. The search activity list, search domain object and search gatherer folder queue hold whole NIDs. In a file that has the All Messages search folder (`0x723`) that Outlook 2007 adds, the search activity list names every other search folder and nothing else, as Outlook 2007's Inbox Repair Tool requires;
  - the Name-to-ID-Map ([MS-PST] 2.4.7): its bucket count and three streams are stored with the types MS-PST gives them, its streams hold whole records, and its bucket count is from 1 to `0x1000`, as Outlook 2003 and 2007 require. Each entry's GUID and string are inside their streams, its string is aligned and of even length, and its `wPropIdx` is its position. No name is stored twice, and the hash table holds exactly one record for each entry, in the bucket the record hashes to. Two writers break the hash table's rules: Aspose.Email stores two records with the wrong `wPropIdx`, and the writer of `enron.pst` and `albert_meyers_000_1_1.pst` put string names' records in the bucket of their string's offset rather than its CRC.

#### Where Outlook departs from MS-PST

The check follows Outlook, so the files Outlook 97's to 2010's MSPST32 write check clean, ANSI and Unicode. [SpecDifferences.md](SpecDifferences.md) lists every difference found between Outlook and MS-PST. These are the ones that change what the check requires:

- MS-PST 2.4.5.1.1 lists `PidTagMessageStatus` as a property every message has, but 2.5.2.3 and 2.5.3.1 say to read it from the folder's contents table, and Outlook stores it only there.
- MS-PST 2.4.5.3 says every message has a recipient table, but Outlook writes none for a message without recipients.
- Outlook leaves a contents table column for a named property ID its Name-to-ID-Map doesn't have, with no value in any row, as in `Outlook98Backup.pst` and the EDRM Enron `sample.pst`. Such a column isn't listed; one that a row has a value in is.
- Outlook leaves a search folder's counts and its search contents table's rows out of date, so they aren't compared with the messages the table lists. MS-PST 2.4.8.6 doesn't say how search folders are kept up to date. Outlook's search contents tables from 97 to 2003 lack PidTagExchangeRemoteHeader and PidTagLastModificationTime, which MS-PST 2.4.8.6.2.1 requires.
- Outlook's search domain objects name folders that aren't in the file. Outlook 2003 leaves its Content.Filter search folder out of the search activity list, so the list is checked only in a file Outlook 2007 or later has opened, which has node `0x6B6`, and only once Outlook has processed every SUD in its search management queue. Outlook updates the list in idle time. Outlook's search management queues hold SUDs of type `0x0012`, which MS-PST 2.4.8.1.1 doesn't list. Its search gatherer queues hold items that aren't 20 bytes, so they aren't checked: content indexing is out of MS-PST's scope (2.4.8.5).
- MS-PST's lists of a table's columns include ones Outlook 2000, 2003 and 2007 added, such as the replication columns (`0x0E30`, `0x0E33`, `0x0E34`, `0x0E38`) and a hierarchy table's `PidTagContainerClass`, which files from Outlook 97 to 2002 don't have. Only the columns every version writes are required: they're the ones Outlook 97's Inbox Repair Tool requires, and every sample file has them.

#### Compared with Outlook 97, 98, 2000, 2002, 2003, 2007 and 2010

The check was run on 4,000 copies of 15 PSTs, each with one to three random changes inside real structures and its CRCs recomputed, and so was each version's MSPST32 (`Tools/Outlook/fuzz.py`). The same seed made the same changes in each version's own samples, and in Outlook 2003's, 2007's and 2010's Unicode samples. Each cell gives the number of copies, and in brackets how many of them the check found a problem in:

| What MSPST32 did | Outlook 97 and 98 | Outlook 2000 | Outlook 2002 | Outlook 2003 | Outlook 2003, Unicode | Outlook 2007 | Outlook 2007, Unicode | Outlook 2010 | Outlook 2010, Unicode |
|---|---|---|---|---|---|---|---|---|---|
| Read the file as before | 1,363 (1,282) | 1,361 (1,280) | 1,361 (1,280) | 1,234 (1,156) | 1,170 (1,091) | 1,554 (1,364) | 1,533 (1,348) | 1,449 (1,370) | 1,399 (1,318) |
| Read different values | 247 (209) | 245 (207) | 222 (184) | 244 (204) | 254 (205) | 177 (146) | 208 (170) | 243 (202) | 238 (190) |
| Read a different structure | 1,178 (1,174) | 1,178 (1,174) | 805 (801) | 841 (839) | 1,158 (1,156) | 653 (650) | 905 (904) | 504 (501) | 798 (791) |
| Lost an object | 434 (434) | 436 (436) | 430 (430) | 396 (396) | 379 (379) | 58 (58) | 54 (54) | 452 (452) | 438 (438) |
| Refused the file | 754 (754) | 752 (752) | 710 (710) | 841 (840) | 916 (916) | 1,257 (1,256) | 1,212 (1,209) | 865 (862) | 908 (905) |
| Crashed | 24 (24) | 28 (28) | 472 (472) | 402 (402) | 92 (92) | 301 (301) | 88 (88) | 487 (487) | 218 (218) |
| Didn't finish in a minute | 0 | 0 | 0 | 42 (39) | 31 (27) | 0 | 0 | 0 | 1 (1) |

Outlook 97's and 98's MSPST32 did the same with every copy. The only difference in what they read: given a property whose stored type is `0xFFFF`, Outlook 97's `GetProps` reports the type as `0xCFFF`, without the multi-value bits, and Outlook 98's as `0xFFFF`.

Outlook 2000's MSPST32 did the same as Outlook 98's with all but 9 copies:

- It crashed on 4 with a property whose type is `0xFFFF`, which Outlook 97 and 98 read ([OutlookBugs.md](OutlookBugs.md#a-property-of-an-undefined-type-is-looked-up-past-the-end-of-mspst32s-type-table)).
- It lost the folders or messages listed by 2 tables whose `rgib[TCI_1b]` is past `rgib[TCI_bm]` ([MS-PST] 2.3.4.1), which Outlook 97 and 98 read. Every version reads such a table's cell existence blocks from outside its rows, so other values give other results in each version ([OutlookBugs.md](OutlookBugs.md#a-rows-cell-existence-block-past-the-end-of-the-row-is-read-from-outside-the-row)). PstReader refuses those tables.
- It opened 2 whose search activity list (NID `0x201`) couldn't be read, which Outlook 97 and 98 refuse. PstReader opens them.
- In 1 whose search folder contents table can't be read, it kept `STORE_HAS_SEARCHES` in the store's `PidTagStoreState`, as PstReader does, where Outlook 98 cleared it.

Outlook 2002's crashed on far more copies, nearly all of them in its MAPI, `MSMAPI32.DLL`, on a folder whose properties MSPST32 can't read, where the other versions read the file without that folder's properties or refuse it ([OutlookBugs.md](OutlookBugs.md#asking-outlook-2002s-mapi-for-every-property-of-an-object-whose-properties-cant-be-read-crashes-it)). Asked for every property, its `GetProps` also gives none of an object that has a property of an undefined type, `PtypNull` or `PtypErrorCode`, and it refuses a store whose root folder has one. The check reports a stored `PtypNull` or `PtypErrorCode` (`unstoredPropertyType`).

Outlook 2003's crashed on 402 ANSI copies, 377 of them in the same code of its `MSMAPI32.DLL` as Outlook 2002's. It also crashed on 8 Unicode copies with a row index record whose `dwRowIndex` is past the table's rows ([OutlookBugs.md](OutlookBugs.md#a-unicode-row-index-record-with-a-large-dwrowindex-is-read-past-mspst32s-array-of-rows)), and its compiler's stack check ends the process where earlier versions overflow the stack. It refused more copies than Outlook 2002, because it reads the Name-to-ID-Map, and the Content.Filter search folder it adds to every file, as it logs on. PstReader refuses a file whose Name-to-ID-Map Outlook 2003 refuses. With five minutes instead of one, it read 68 of the copies it hadn't finished in a minute, refused 4 and crashed on 1. These copies have damage of many kinds, including a change to a value's bytes, so the time is most likely the emulator's.

Outlook 2007's crashed on 301 ANSI copies, 238 of them in the same code of its MAPI, `OLMAPI32.DLL`, as Outlook 2002's and 2003's. It refused more copies than Outlook 2003, because as it configures the store it reads the nodes it adds to every file, the table templates and every folder's hierarchy table. It lost far fewer objects, because it gives a table's rows from the row matrix rather than through the row index, and adds a column its binary search misses ([OutlookVersions.md](OutlookVersions.md#a-tables-row-index)). PstReader gives a table's rows as Outlook 2007 does.

Outlook 2010's refused fewer copies than Outlook 2007, and lost more objects, because it doesn't read the table templates or every folder's hierarchy table as it configures the store. It loses a folder it can't read instead. It crashed on 487 ANSI copies, 364 of them in the same code of `OLMAPI32.DLL`, and it ends the process on a heap whose `cFree` is wrong.

[OutlookVersions.md](OutlookVersions.md) describes each of these, compares Outlook 2000 with 2002, Outlook 2002 with 2003, Outlook 2003 with 2007 and Outlook 2007 with 2010 on the same copies, and lists the differences between the seven versions' `MSPST32.DLL` files.

The allocation maps were compared separately, on 194 copies of five ANSI PSTs with a damaged AMap, PMap, DList or allocation field in the header. MSPST32 refused every file whose first PMap's trailer was damaged, unless `fAMapValid` was 0, and so does PstReader; it opened every file with a damaged DList, or whose `ibAMapLast`, `cbAMapFree` or `cbPMapFree` was wrong; and it refused a damaged AMap only when it allocated from it as it opened the file. The check reports all of these except the DList, which is optional and may be stale ([MS-PST] 2.2.2.7.4).

Outlook 97's to 2007's MSPST32 read a heap whose `cFree` is wrong, but refuse the store when they next allocate in that heap, and Outlook 2010's ends the process ([OutlookBugs.md](OutlookBugs.md#a-heap-whose-cfree-is-wrong-ends-outlook-2010s-mspst32)). They allocate as they log on when the store's default folders are missing, as in the Enron sample, so only some files with a wrong `cFree` are refused. Outlook 97's, 98's and 2000's Inbox Repair Tool report every one, and so does the check. The changes it misses that MSPST32 reads past are mostly in values, where any bytes are valid. Files MSPST32 can't open even undamaged aren't counted. Every crash is one of the bugs in [OutlookBugs.md](OutlookBugs.md).

#### Compared with the Inbox Repair Tool from Outlook 97 to 2010

`SCANPST.EXE` has its own PST code. Outlook 2002's CD has the same program as Outlook 98's and 2000's. Outlook 2003's DVD has a new program, which checks ANSI files with `SCNPST32.DLL` and Unicode files with `SCNPST64.DLL`, and Outlook 2007's and 2010's DVDs have newer versions of it. Each version's was run, with `Tools/Outlook/scanpst.py`, on copies of that version's sample files, 150 of each, each with one byte of a block or B-tree page changed and its CRC recomputed:

| | Outlook 97 | Outlook 98 | Outlook 2000 | Outlook 2003 | Outlook 2003, Unicode | Outlook 2007 | Outlook 2007, Unicode | Outlook 2010 | Outlook 2010, Unicode |
|---|---|---|---|---|---|---|---|---|---|
| Copies | 2,400 | 2,250 | 2,250 | 2,400 | 2,400 | 2,400 | 2,400 | 2,400 | 2,400 |
| Neither found anything | 640 | 581 | 585 | 629 | 702 | 722 | 692 | 617 | 663 |
| Both found something | 1,629 | 1,522 | 1,539 | 1,538 | 1,520 | 1,231 | 1,296 | 1,560 | 1,549 |
| Only the check found something | 73 | 83 | 71 | 190 | 138 | 179 | 163 | 169 | 146 |
| Only the Inbox Repair Tool found something | 52 | 56 | 47 | 36 | 34 | 199 | 177 | 19 | 13 |
| The Inbox Repair Tool stopped or crashed | 6 | 8 | 8 | 7 | 6 | 69 | 72 | 35 | 29 |

The copies are chosen by each sample's file name, so each version's are different. Outlook 2000's tool was also run on the 2,250 copies Outlook 98's was, and gave the same report, messages, folders, items and repair for every one.

In 2,208 of the 2,394 Outlook 97 copies the Inbox Repair Tool reported on, 2,055 of the 2,242 Outlook 98 ones and 2,057 of the 2,242 Outlook 2000 ones, PstReader's recovery found the same folders and items as it did. Most of what only the Inbox Repair Tool found are changes it calls minor and doesn't log: 34 of Outlook 97's 52, 41 of Outlook 98's 56 and 32 of Outlook 2000's 47. What only the check finds are rules the Inbox Repair Tool doesn't enforce, such as a table's deprecated `hidIndex` and the Name-to-ID-Map. The check also enforces the structural rules that only the Inbox Repair Tool found broken: a zero `hidIndex` in an HID that isn't all zero, a page map that isn't just after the allocations, a table's required columns, a BTree page whose trailer gives a different BID from its parent page's entry, and a block BID with its reserved bit set. The Inbox Repair Tool also checks rules of Outlook's messaging layer that MS-PST doesn't give, and the check doesn't: the receive folder table's message classes, a message's `PidTagDisplayTo`, `PidTagDisplayCc` and `PidTagDisplayBcc` against its recipients (a change it calls "minor"), and its flags against its attachments. Its crashes are in [OutlookBugs.md](OutlookBugs.md).

The check also compares a row's subject with its message's without the prefix marker ([MS-PST] 2.5.3.1.1.1), since some tables leave the marker out. It leaves out `PidTagLtpRowId` and `PidTagLtpRowVer`, which belong to the row, not the object.

Outlook 2003's Inbox Repair Tool reports errors in every file Outlook 2003's MSPST32 writes: the row for the `Content.Filter` search folder in the root folder's hierarchy table, and an empty search domain object. A copy counts as one it found something in only when it reported more than it did for the undamaged file. In 2,209 of the 2,393 ANSI copies it reported on, and 2,183 of the 2,394 Unicode ones, PstReader's recovery found the same folders and items as it did.

The check enforces these rules, which Outlook 2003's Inbox Repair Tool didn't report broken: an NBT entry's `nidParent` is zero for a node that isn't a folder or message, a table's deprecated `hidIndex` is zero, a table's `rgib` offsets are in order, and a BBT entry doesn't put its block past the end of the file. In the copies that change the high bytes of a BBT entry's `ib`, the tool still found every folder and item. Outlook 2003's tool also checks rules the check doesn't:

- a search folder's counts, which Outlook leaves out of date in its own files, and the properties of its search criteria object, which MS-PST 2.4.8.6.4 leaves out of its scope;
- each SUD in the search management queue, whose flags and types in Outlook's own files include ones MS-PST 2.4.8.1.1 doesn't list;
- columns Outlook 2003's tables have and MS-PST doesn't require, such as the outgoing queue table's and a search contents table's `PidTagMessageCcMe`;
- the receive folder table's message classes and folders, and a row's values for properties its message doesn't store, such as `PidTagDisplayCc`, which are calculated from the message's recipients;
- the sizes and attachment tables of embedded messages, and the NID high-water marks for subnodes, which MS-PST 2.6.1.2.2 says aren't allocated from the header's `rgnid`.

Outlook 2007's Inbox Repair Tool reports no errors in the files Outlook 2007's MSPST32 writes, but reports errors in every file Outlook 97 to 2003 write. It doesn't count the All Messages search folder (`0x723`) among the folders it found. In 2,190 of the 2,331 ANSI copies it reported on, and 2,172 of the 2,328 Unicode ones, PstReader's recovery found the same folders and items as it did. It stopped on many more copies than Outlook 2003's, most of them with a damaged data block, and its crashes are in [OutlookBugs.md](OutlookBugs.md). Most of what only Outlook 2007's tool found are changes it calls minor and doesn't log, and one rule the check doesn't enforce. The tool requires the All Messages search folder's contents table (`0x730`) to hold the current values of each message's properties, and logs "GUST TC contents were updated to be consistant with message PCs" when a message's property no longer matches its row, in 90 ANSI and 80 Unicode copies. Outlook 2007 updates that table in idle time after a message changes, and until then the search management queue holds a SUD for the message. But `hughbe_Outlook.pst`, which no other program changed, has a stale row with nothing queued ([OutlookVersions.md](OutlookVersions.md#the-all-messages-search-folder)). So the check doesn't compare a search folder's rows with its messages.

Outlook 2010's Inbox Repair Tool reports only minor inconsistencies, which it doesn't log, in every file Outlook 2010's MSPST32 writes, so a copy counts as one it found something in only when it reported errors or logged a line the undamaged file's scan didn't. In 2,201 of the 2,365 ANSI copies it reported on, and 2,189 of the 2,371 Unicode ones, PstReader's recovery found the same folders and items as it did. It stopped on 27 ANSI and 28 Unicode copies, nearly all of them with damage in the heap of node `0xC01`, and its crashes are in [OutlookBugs.md](OutlookBugs.md). The check reads that heap, and the tables in nodes `0x6B6`, `0x6D7` and `0x6F8`, as every file Outlook 2007 or later wrote lays them out ([SpecDifferences.md](SpecDifferences.md#nid-types-and-heap-types-ms-pst-doesnt-define)). Most of what only the check found breaks the rules listed above for Outlook 2003's tool, or is in the named property map's hash table. What only Outlook 2010's tool found is the kind listed above for Outlook 2003's: rows that differ from their objects in properties the check leaves out, columns MS-PST doesn't require, the receive folder table, a search folder and the NID high-water marks.

### Inspecting a file from the command line

`pstinspect` prints any level of a file, from its folders and messages down to its blocks, and checks it, carves it and saves its attachments, without writing any Swift:

```bash
swift run -c release pstinspect folders Archive.pst
```

| Command | What it prints |
|---|---|
| `info <file>` | The file's type, encryption, header, and how many nodes and blocks it has |
| `folders <file>` | The folder tree, with each folder's NID and message counts. A hierarchy table can list one of its folder's ancestors; `folders` and `dump` show that subfolder by its NID alone, marked as an ancestor, and don't read below it |
| `messages <file> <folder>` | A folder's messages: NID, class, subject, sender, date and size. `--associated` for its associated contents |
| `message <file> <message>` | A message's properties, [best body](#message-bodies), recipients and attachments |
| `save-attachment <file> <message> <attachment> --output <path>` | Writes an attachment's data to a file, a piece at a time |
| `names <file>` | The named-property map: each ID's GUID and name or LID |
| `dump <file>` | The message store, and every folder, message, recipient, attachment and embedded message, with all of their properties. With `--json`, a whole file can be compared with what was written to it |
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

## Development

- `swift test` reads every file in `Tests/PstReaderTests/Resources`, including password-protected, damaged, Outlook 97, 98, 2000, 2002, 2003 and 2007 samples. CI runs them on macOS, and on Linux with Swift 6.0 and the latest Swift, and runs the tests that read one file from several threads or tasks with the thread sanitizer: `swift test --sanitize=thread --filter "LazyAndConcurrentReadingTests|SwiftConcurrencyTests"`.
- [Tools/Outlook](Tools/Outlook/README.md) has each Outlook version's own Personal Folders provider, Outlook 97's, 98's, 2000's or 2002's, write PSTs with known contents, and makes the damaged samples. It also records what MSPST32 itself reports about each object, for `OutlookMapiTests.swift`, and with `MSGREADER` set saves each message as a .msg file for MsgReader's tests. [OutlookBugs.md](OutlookBugs.md) lists the bugs found in those providers, [SpecDifferences.md](SpecDifferences.md) where they differ from MS-PST, and [OutlookVersions.md](OutlookVersions.md) where they differ from each other.
- [Fuzz](Fuzz/README.md) fuzzes PstReader with libFuzzer and AddressSanitizer, using a mutator that changes one structure of a PST file at a time and corrects its CRCs. CI fuzzes on Linux for 5 minutes on each push and pull request, and for an hour each night.
- [Tools/Generate](Tools/Generate/README.md) writes PSTs from a description, laid out in valid but unusual ways, and checks with Hypothesis that `pstinspect check` finds nothing wrong with each and that PstReader reads back what was written. It can also give the files to Outlook 97's MSPST32.
- `Benchmarks` is its own package, so it adds nothing to PstReader's build. It times opening every test file, reading the folder tree, reading every property and describing everything:

  ```bash
  cd Benchmarks
  swift build -c release -Xswiftc -enable-testing
  .build/release/pstbench ../Tests/PstReaderTests/Resources
  ```

  Its `values` and `dump` modes print every value and every description, so two builds can be compared byte for byte before and after a change.

## Resources

- [https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h](https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h)
