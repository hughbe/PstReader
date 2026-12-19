"""Make PstReader's Outlook samples: one PST per feature, each written by an Outlook version's MSPST32.DLL itself
(mspst.py).

    python3 -I generate.py [--outlook 97|98|2000|2002|2003|2007|2010] [--unicode] [recipe ...]

Writes Tests/PstReaderTests/Resources/outlook<version>/outlook<version>_<recipe>.pst and outlook<version>_manifest.json, which records
how each was made. Outlook 97 is the default. With --unicode, which Outlook 2003 and later have, the files are Unicode
PSTs, and <version> is 2003unicode, 2007unicode or 2010unicode. The same recipe always makes the same bytes. The tests (OutlookTests.swift)
check PstReader reads back what each recipe wrote.

MSPST32's own view of each message, and of the message store and its folders, is written to mapi/, for
OutlookMapiTests.swift to check that PstReader reads them as MSPST32 does. With MSGREADER set to a MsgReader checkout,
each message is also saved as a .msg file by the same version's MAPI, as Save As does, with IMsg's view of it, into
that checkout's test resources, for MsgReader to check the same way.
"""
import hashlib
import json
import os
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mspst  # noqa: E402
import pstlayout  # noqa: E402
from mspst import Store  # noqa: E402

RESOURCES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Tests", "PstReaderTests", "Resources")
# Where the samples go, and the start of their names: outlook97 or outlook98.
PREFIX = "outlook" + mspst.VERSION
OUT = os.path.join(RESOURCES, PREFIX)
# What wrote each version's files.
WRITERS = {"97": "MSPST32.DLL 5.0.1457.3 (Outlook 97), in WindowsHarness",
           "98": "MSPST32.DLL 5.5.2175.1 (Outlook 98), in WindowsHarness",
           "2000": "MSPST32.DLL 5.5.2817.0 (Outlook 2000), in WindowsHarness",
           "2002": "MSPST32.DLL 10.0.2623 (Outlook 2002), in WindowsHarness",
           "2003": "MSPST32.DLL 11.0.5604 (Outlook 2003), in WindowsHarness",
           "2003unicode": "MSPST32.DLL 11.0.5604 (Outlook 2003), a Unicode file, in WindowsHarness",
           "2007": "MSPST32.DLL 12.0.4518.1014 (Outlook 2007), in WindowsHarness",
           "2007unicode": "MSPST32.DLL 12.0.4518.1014 (Outlook 2007), a Unicode file, in WindowsHarness",
           "2010": "MSPST32.DLL 14.0.4760.1000 (Outlook 2010), in WindowsHarness",
           "2010unicode": "MSPST32.DLL 14.0.4760.1000 (Outlook 2010), a Unicode file, in WindowsHarness"}

# Property tags.
MESSAGE_CLASS, SUBJECT, BODY, IMPORTANCE = 0x001A001E, 0x0037001E, 0x1000001E, 0x00170003
MESSAGE_FLAGS, CLIENT_SUBMIT_TIME, DELIVERY_TIME = 0x0E070003, 0x00390040, 0x0E060040
SENDER_NAME, SENDER_ADDRTYPE, SENDER_EMAIL = 0x0C1A001E, 0x0C1E001E, 0x0C1F001E
DISPLAY_NAME, ADDRTYPE, EMAIL_ADDRESS, RECIPIENT_TYPE = 0x3001001E, 0x3002001E, 0x3003001E, 0x0C150003
ATTACH_METHOD, ATTACH_FILENAME, ATTACH_LONG_FILENAME, ATTACH_DATA = 0x37050003, 0x3704001E, 0x3707001E, 0x37010102
ATTACH_EXTENSION, ATTACH_MIME_TAG, RENDERING_POSITION = 0x3703001E, 0x370E001E, 0x370B0003
COMMENT = 0x3004001E
SUBJECT_W, BODY_W = 0x0037001F, 0x1000001F

# 1 January 1997 12:00 UTC as a FILETIME, and a day.
NOON_1997 = 0x01BBF7DB_504DE000
DAY = 864_000_000_000

PS_PUBLIC_STRINGS = bytes.fromhex("2903020000000000c000000000000046")  # {00020329-0000-0000-C000-000000000046}
PSETID_COMMON = bytes.fromhex("0820060000000000c000000000000046")  # {00062008-0000-0000-C000-000000000046}


def note(subject: str, body: str = None, extra: dict = None) -> dict:
    props = {MESSAGE_CLASS: "IPM.Note", SUBJECT: subject}
    if body is not None:
        props[BODY] = body
    props.update(extra or {})
    return props


def contents(store: Store) -> None:
    """The content the encryption samples share: a folder with a message in it."""
    folder = store.create_folder(store.ipm_subtree(), "Encrypted", {COMMENT: "Folder comment"})
    store.create_message(folder, note("Same in every encryption", "The body is the same in every file.",
                                      {CLIENT_SUBMIT_TIME: NOON_1997}))


def empty() -> bytes:
    """A store as MSPST32 makes it, with its default (compressible) encryption."""
    return Store().close()


def encryption_none() -> bytes:
    store = Store(encryption=mspst.NO_ENCRYPTION)
    contents(store)
    return store.close()


def encryption_compressible() -> bytes:
    store = Store(encryption=mspst.COMPRESSIBLE_ENCRYPTION)
    contents(store)
    return store.close()


def encryption_high() -> bytes:
    store = Store(encryption=mspst.HIGH_ENCRYPTION)
    contents(store)
    return store.close()


def folders() -> bytes:
    """A folder tree: six levels deep, a folder with 40 subfolders, and folders of other classes."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    parent = store.ipm_subtree()
    for depth in range(1, 7):
        parent = store.create_folder(parent, f"Level {depth}")
    store.create_message(parent, note("At the bottom"))
    wide = store.create_folder(store.ipm_subtree(), "Wide")
    for i in range(40):
        store.create_folder(wide, f"Child {i:02}")
    for name, cls in (("Calendar", "IPF.Appointment"), ("Contacts", "IPF.Contact"), ("Tasks", "IPF.Task")):
        store.create_folder(store.ipm_subtree(), name, {0x3613001E: cls})
    return store.close()


# Every type an ANSI PST can hold (MSPST32 refuses PT_UNICODE: MAPI_E_BAD_CHARWIDTH), in the message-class range.
TYPED_VALUES = {
    0x7C000002: -2,                                     # PT_I2
    0x7C010003: 0x12345678,                             # PT_LONG
    0x7C020004: 1.5,                                    # PT_R4
    0x7C030005: 2.25,                                   # PT_DOUBLE
    0x7C040006: 123456789,                              # PT_CURRENCY: 12,345.6789
    0x7C050007: 35431.5,                                # PT_APPTIME: 1 January 1997, noon
    0x7C06000B: True,                                   # PT_BOOLEAN
    0x7C070014: 0x0123456789ABCDEF,                     # PT_I8
    0x7C08001E: "ANSI text: café",                      # PT_STRING8
    0x7C090040: NOON_1997,                              # PT_SYSTIME
    0x7C0A0048: bytes(range(16)),                       # PT_CLSID
    0x7C0B0102: bytes([1, 2, 3]),                       # PT_BINARY
    0x7C0C1002: [1, -1],                                # PT_MV_I2
    0x7C0D1003: [1, 2, 3],                              # PT_MV_LONG
    0x7C0E1005: [0.5, 1.5],                             # PT_MV_DOUBLE
    0x7C0F1014: [1, 2],                                 # PT_MV_I8
    0x7C10101E: ["one", "twé"],                         # PT_MV_STRING8
    0x7C111040: [NOON_1997, NOON_1997 + DAY],           # PT_MV_SYSTIME
    0x7C121048: [bytes(range(16)), bytes(range(16, 32))],  # PT_MV_CLSID
    0x7C131102: [b"\x01", b"\x02\x03"],                 # PT_MV_BINARY
    0x7C14000B: False,                                  # PT_BOOLEAN false
    0x7C15001E: "",                                     # empty PT_STRING8
    0x7C160102: b"",                                    # empty PT_BINARY
}


def property_types() -> bytes:
    store = Store(encryption=mspst.NO_ENCRYPTION)
    store.create_message(store.folder("Inbox"), note("Every property type", None, TYPED_VALUES))
    return store.close()


def unicode_values() -> bytes:
    """PT_UNICODE values, which Outlook 2002's and 2003's MSPST32 accept in an ANSI file and store as PT_STRING8, in
    the system's code page, with a similar character or "?" for each character it can't represent. Earlier versions
    refuse them. A Unicode file stores them as they are."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    store.create_message(store.folder("Inbox"), {MESSAGE_CLASS: "IPM.Note", SUBJECT_W: "Grüße 日本 ✓",
                                                 BODY_W: "Body Ω"})
    return store.close()


def value_sizes() -> bytes:
    """Values either side of where a heap item becomes a subnode (3,580 bytes, [MS-PST] 2.3.1.1), a body that needs a
    data tree (XBLOCK) and a binary value written through a stream."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    inbox = store.folder("Inbox")
    store.create_message(inbox, note("Heap", "h" * 3500))
    store.create_message(inbox, note("Subnode", "s" * 3700))
    store.create_message(inbox, note("Data tree", None), streams={BODY: body_text(100_000)})
    store.create_message(inbox, note("Big binary", None, {0x7C000102: bytes(i % 251 for i in range(40_000))}))
    return store.close()


def body_text(size: int) -> bytes:
    line = b"The quick brown fox jumps over the lazy dog. 0123456789\r\n"
    return (line * (size // len(line) + 1))[:size]


def huge_attachment() -> bytes:
    """An attachment of 17,000,000 bytes: more than one XBLOCK can list (2,043 blocks of 8,180 bytes in an ANSI
    file), so its data tree has an XXBLOCK ([MS-PST] 2.2.2.8.3.2)."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    store.create_message(store.folder("Inbox"), note("Huge attachment"), attachments=[
        {"props": {ATTACH_METHOD: 1, ATTACH_FILENAME: "huge.bin", ATTACH_LONG_FILENAME: "huge.bin"},
         "streams": {ATTACH_DATA: huge_data()}}])
    return store.close()


def huge_data() -> bytes:
    """17,000,000 bytes that differ from block to block: each 4-byte word is its own offset."""
    return b"".join(i.to_bytes(4, "little") for i in range(0, 17_000_000, 4))


def many_messages() -> bytes:
    """600 messages in one folder: its contents table spans many blocks and the B-trees have more than one level."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    inbox = store.folder("Inbox")
    for i in range(600):
        store.create_message(inbox, note(f"Message {i:03}", f"Body {i}",
                                         {IMPORTANCE: i % 3, DELIVERY_TIME: NOON_1997 + i * DAY // 24}))
    return store.close()


def recipients() -> bytes:
    store = Store(encryption=mspst.NO_ENCRYPTION)
    people = [(1, "Ann To", "ann@example.com"), (1, "Bob To", "bob@example.com"), (2, "Cat Cc", "cat@example.com"),
              (3, "Dan Bcc", "dan@example.com")]
    store.create_message(store.folder("Sent Items"), note("To, Cc and Bcc", "Recipients",
                                                          {SENDER_NAME: "Me", SENDER_ADDRTYPE: "SMTP",
                                                             SENDER_EMAIL: "me@example.com"}),
                         recipients=[{DISPLAY_NAME: name, ADDRTYPE: "SMTP", EMAIL_ADDRESS: address,
                                      RECIPIENT_TYPE: kind} for kind, name, address in people])
    return store.close()


def attachments() -> bytes:
    """Attachments by value, small and large, and embedded messages, one inside another."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    inner = {"props": note("Innermost", "Inside two messages"),
             "attachments": [{"props": {ATTACH_METHOD: 1, ATTACH_FILENAME: "deep.txt", ATTACH_LONG_FILENAME: "deep.txt"},
                              "streams": {ATTACH_DATA: b"deep"}}]}
    middle = {"props": note("Embedded", "Inside one message"),
              "recipients": [{DISPLAY_NAME: "Eve", ADDRTYPE: "SMTP", EMAIL_ADDRESS: "eve@example.com",
                              RECIPIENT_TYPE: 1}],
              "attachments": [{"props": {ATTACH_METHOD: 5, DISPLAY_NAME: "Innermost"}, "message": inner}]}
    store.create_message(store.folder("Inbox"), note("With attachments", "See attached"), attachments=[
        {"props": {ATTACH_METHOD: 1, ATTACH_FILENAME: "hello.txt", ATTACH_LONG_FILENAME: "hello.txt",
                   ATTACH_EXTENSION: ".txt", ATTACH_MIME_TAG: "text/plain", RENDERING_POSITION: 0},
         "streams": {ATTACH_DATA: b"Hello, world!\r\n"}},
        {"props": {ATTACH_METHOD: 1, ATTACH_FILENAME: "big.bin", ATTACH_LONG_FILENAME: "big.bin",
                   RENDERING_POSITION: 0xFFFFFFFF},
         "streams": {ATTACH_DATA: bytes(i % 253 for i in range(50_000))}},
        {"props": {ATTACH_METHOD: 5, DISPLAY_NAME: "Embedded"}, "message": middle},
    ])
    return store.close()


def named_properties() -> bytes:
    """Named properties by number and by name, in two property sets, on two messages."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    inbox = store.folder("Inbox")
    reminder, flag_text, custom, other = store.named_tags(inbox, PSETID_COMMON, [0x8503, 0x8530]) + \
        store.named_tags(inbox, PS_PUBLIC_STRINGS, ["Custom Field", "Another"])
    store.create_message(inbox, note("Named one", None, {(reminder & 0xFFFF0000) | 0x000B: True,
                                                     (flag_text & 0xFFFF0000) | 0x001E: "Follow up",
                                                     (custom & 0xFFFF0000) | 0x0003: 42}))
    store.create_message(inbox, note("Named two", None, {(other & 0xFFFF0000) | 0x001E: "Second"}))
    return store.close()


def deleted() -> bytes:
    """Ten messages, four of them deleted, and a folder deleted after its message."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    inbox = store.folder("Inbox")
    ids = [store.entry_id(store.create_message(inbox, note(f"Kept or deleted {i}", "x" * 5000))) for i in range(10)]
    store.delete_messages(inbox, [ids[i] for i in (1, 3, 5, 7)])
    gone = store.create_folder(store.ipm_subtree(), "Gone")
    store.delete_messages(gone, [store.entry_id(store.create_message(gone, note("In a deleted folder")))])
    gone_id = store.entry_id(gone)
    store.release(gone)
    store.delete_folder(store.ipm_subtree(), gone_id)
    return store.close()


def deleted_details_attachment(i: int) -> bytes:
    """Message i's attachment data: its own bytes, and for message 3 enough of them to need a data tree."""
    return bytes((i * 37 + j) % 251 for j in range(20_000 if i == 3 else 6_000 + i))


def deleted_details() -> bytes:
    """Six messages, each with its own body, recipient and attachment, three of them then deleted; and a message
    changed after it was saved, which leaves its first version behind."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    inbox = store.folder("Inbox")
    ids = []
    for i in range(6):
        message = store.create_message(
            inbox, note(f"Details {i}", f"Body of message {i}. " * (300 + i)),
            recipients=[{DISPLAY_NAME: f"Person {i}.{n} " + "x" * 400, ADDRTYPE: "SMTP",
                         EMAIL_ADDRESS: f"person{i}.{n}@example.com", RECIPIENT_TYPE: 1} for n in range(8)],
            attachments=[{"props": {ATTACH_METHOD: 1, ATTACH_FILENAME: f"file{i}.bin",
                                    ATTACH_LONG_FILENAME: f"file{i}.bin"},
                          "streams": {ATTACH_DATA: deleted_details_attachment(i)}}])
        ids.append(store.entry_id(message))
    changed = store.create_message(inbox, note("Before the change", "First version. " * 400))
    store.set_props(changed, {SUBJECT: "After the change", BODY: "Second version. " * 400})
    store.save(changed)
    store.delete_messages(inbox, [ids[i] for i in (1, 3, 5)])
    return store.close()


def password() -> bytes:
    """Protected with "café": MSPST32 stores the CRC of its Windows-1252 bytes."""
    store = Store(encryption=mspst.NO_ENCRYPTION)
    store.create_message(store.folder("Inbox"), note("Behind a password", "Unlocked"))
    return store.close(password="café")


def zero_row_size() -> bytes:
    """The attachments sample with one byte changed: the row size (rgib[TCI_bm]) of the hierarchy table that its
    empty folders share is 0, and the block's CRC is made right again. MSPST32 divides by this size when it opens the
    table, and crashes; PstReader reports the table as damaged. See OutlookBugs.md."""
    pst = pstlayout.Pst(open(os.path.join(OUT, f"{PREFIX}_attachments.pst"), "rb").read())
    block = pst.block(0x4)
    ib_hnpm, signature, client_signature, hid_user_root = struct.unpack_from("<HBBI", block, 0)
    assert (signature, client_signature) == (0xEC, 0x7C), "block 0x4 is a table context's heap"
    # The heap item hid_user_root points at is the TCINFO: bType, cCols, then rgib[TCI_4b, TCI_2b, TCI_1b, TCI_bm].
    index = (hid_user_root >> 5) - 1
    tcinfo = struct.unpack_from("<H", block, ib_hnpm + 4 + 2 * index)[0]
    assert block[tcinfo] == 0x7C and struct.unpack_from("<H", block, tcinfo + 8)[0] != 0
    return pst.apply([("block4", tcinfo + 8, b"\0\0")])


zero_row_size.writer = "generate.py, by changing the attachments sample"


RECIPES = {
    "empty": empty,
    "encryption_none": encryption_none,
    "encryption_compressible": encryption_compressible,
    "encryption_high": encryption_high,
    "folders": folders,
    "property_types": property_types,
    "unicode_values": unicode_values,
    "value_sizes": value_sizes,
    "huge_attachment": huge_attachment,
    "many_messages": many_messages,
    "recipients": recipients,
    "attachments": attachments,
    "named_properties": named_properties,
    "deleted": deleted,
    "deleted_details": deleted_details,
    "password": password,
    # Made from the attachments sample, so it comes after it.
    "zero_row_size": zero_row_size,
}


# Recipes made only for some versions. huge_attachment's 17 MB file has the same blocks and nodes under Outlook 97 and
# 98, so only Outlook 97's is kept. Only the MSPST32 of Outlook 2002 and later accepts unicode_values's values.
ONLY_FOR = {"huge_attachment": ("97",),
            "unicode_values": ("2002", "2003", "2003unicode", "2007", "2007unicode", "2010", "2010unicode")}


# The most messages a recipe saves as .msg files: many_messages's are alike, and huge_attachment's is 17 MB.
MSG_LIMITS = {"many_messages": 3, "huge_attachment": 0, "zero_row_size": 0}


# A MsgReader checkout to write the .msg files to, from the MSGREADER environment variable.
MSGREADER = os.environ.get("MSGREADER")


def write_views(folder: str, name: str, msgs: dict, folders) -> None:
    """Writes <name>.<NID>.msg, .mspst32.json and .imsg.json for each message given, and <name>.folders.mspst32.json,
    replacing the old files whose names start with <name>."""
    os.makedirs(folder, exist_ok=True)
    for old in os.listdir(folder):
        if old.startswith(f"{name}."):
            os.remove(os.path.join(folder, old))

    def dump(file: str, view) -> None:
        with open(os.path.join(folder, file), "w") as f:
            json.dump(view, f, indent=1, ensure_ascii=False)
            f.write("\n")

    for nid, (msg, pst_view, msg_view) in msgs.items():
        if msg is not None:
            with open(os.path.join(folder, f"{name}.{nid:08X}.msg"), "wb") as f:
                f.write(msg)
        if pst_view is not None:
            dump(f"{name}.{nid:08X}.mspst32.json", pst_view)
        if msg_view is not None:
            dump(f"{name}.{nid:08X}.imsg.json", msg_view)
    if folders:
        dump(f"{name}.folders.mspst32.json", folders)


def main(names) -> None:
    os.makedirs(OUT, exist_ok=True)
    kind = PREFIX[len("outlook"):]
    names = names or [name for name in RECIPES if kind in ONLY_FOR.get(name, (kind,))]
    manifest_path = os.path.join(OUT, f"{PREFIX}_manifest.json")
    manifest = json.load(open(manifest_path)) if os.path.exists(manifest_path) else {}
    for name in names:
        start = time.time()
        # The .msg files come from a second run of the recipe, because opening and copying the messages changes
        # what MSPST32 writes to the PST. The same recipe makes the same messages with the same NIDs.
        mspst.MSG_LIMIT = 0
        data = RECIPES[name]()
        mspst.last_msgs, mspst.last_folders = {}, None
        if MSG_LIMITS.get(name) != 0:
            mspst.MSG_LIMIT = MSG_LIMITS.get(name)
            RECIPES[name]()
            mspst.MSG_LIMIT = 0
        # MSPST32's view of each message, the store and its folders, for OutlookMapiTests. Each file starts
        # with its version and recipe, as SwiftPM puts the test bundle's resources in one folder.
        write_views(os.path.join(OUT, "mapi"), f"{PREFIX}_{name}", {nid: (None, pst_view, None) for nid, (_, pst_view, _) in mspst.last_msgs.items()}, mspst.last_folders)
        # The .msg files and IMsg's view of them, for MsgReader's tests, if its checkout is given.
        if MSGREADER:
            write_views(os.path.join(MSGREADER, "Tests", "MsgReaderTests", "Resources", PREFIX), name, {nid: (msg, None, msg_view) for nid, (msg, _, msg_view) in mspst.last_msgs.items()}, None)
        file = f"{PREFIX}_{name}.pst"
        with open(os.path.join(OUT, file), "wb") as f:
            f.write(data)
        manifest[file] = {"recipe": name, "description": " ".join((RECIPES[name].__doc__ or "").split()),
                          "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                          "writer": getattr(RECIPES[name], "writer", WRITERS[PREFIX[len("outlook"):]])}
        print(f"{file}: {len(data):,} bytes and {len(mspst.last_msgs)} .msg files in {time.time() - start:.1f} s")
    with open(manifest_path, "w") as f:
        json.dump(dict(sorted(manifest.items())), f, indent=2)
        f.write("\n")


def version(args):
    """The version --outlook gives, whether --unicode is given, and the other arguments."""
    unicode = "--unicode" in args
    args = [arg for arg in args if arg != "--unicode"]
    if args[:1] == ["--outlook"]:
        return args[1], unicode, args[2:]
    return "97", unicode, args


if __name__ == "__main__":
    mspst.VERSION, mspst.UNICODE, recipes = version(sys.argv[1:])
    if mspst.UNICODE and mspst.VERSION not in ("2003", "2007", "2010"):
        sys.exit("--unicode needs --outlook 2003 or later: earlier versions write only ANSI files")
    PREFIX = "outlook" + mspst.VERSION + ("unicode" if mspst.UNICODE else "")
    OUT = os.path.join(RESOURCES, PREFIX)
    main(recipes)
