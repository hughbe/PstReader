"""An Outlook version's own Personal Folders provider, MSPST32.DLL from its CD, run headless under WindowsHarness, so
PSTs can be made by the program that defined the format. VERSION picks the version: "97" (MSPST32.DLL 5.0.1457.3),
"98" (5.5.2175.1), "2000" (5.5.2817.0), "2002" (10.0.2623), "2003" (11.0.5604), "2007" (12.0.4518.1014) or "2010"
(14.0.4760.1000), as WindowsHarness's messaging module lists them. With UNICODE, Outlook 2003's and later versions'
provider makes a Unicode PST (the MSUPST MS service) rather than an ANSI one.

WindowsHarness lives in its own repository, next to this one; HARNESS points elsewhere. Run with WindowsHarness's venv,
which has it installed. It needs the version's CD image, which it finds as WindowsHarness's messaging module says.
"""
import hashlib
import os
import struct
import sys
from typing import Dict, List, Optional

HARNESS = os.environ.get("HARNESS", os.path.join(os.path.dirname(__file__), "..", "..", "..", "WindowsHarness"))
sys.path.insert(0, os.path.abspath(HARNESS))

from windowsharness import clock, filesystem, messaging, ole32, realmapi as rm, user32  # noqa: E402

# The Outlook version whose MSPST32 runs.
VERSION = "97"
# Whether Store makes a Unicode file, through the "MSUPST MS" service of Outlook 2003 and later, rather than an ANSI one
# through "MSPST MS". Earlier versions have only the ANSI service.
UNICODE = False

PST = "C:\\WINDOWS\\SAMPLE.PST"
MSG = "C:\\WINDOWS\\SAMPLE.MSG"

# Store.close saves each message (the first MSG_LIMIT; None for all, 0 for none) as a .msg file into last_msgs, by NID.
MSG_LIMIT: Optional[int] = 0
last_msgs: Dict[int, tuple] = {}
last_folders: Optional[Dict[str, object]] = None  # what MSPST32 reports about the store and its folders

PR_FOLDER_TYPE, FOLDER_SEARCH = 0x36010003, 2

# MSPST's service properties (MFCMAPI's mspst.h).
PR_PST_ENCRYPTION, PR_PST_PW_SZ_OLD, PR_PST_PW_SZ_NEW = 0x67020003, 0x6703001E, 0x6704001E
NO_ENCRYPTION, COMPRESSIBLE_ENCRYPTION, HIGH_ENCRYPTION = 0x80000000, 0x40000000, 0x20000000
# The flag in PR_PST_ENCRYPTION that makes Outlook 2003's MSPST32 create a Unicode file. MAPISVC.INF's [MSUPST MSP]
# section sets PR_PST_ENCRYPTION to it, and that is the only difference between the Unicode and ANSI services, so a
# configuration that sets PR_PST_ENCRYPTION without it makes an ANSI file even through MSUPST MS.
UNICODE_FORMAT = 0x10000000
# The flag that asks for text as PT_UNICODE (GetProps, GetRecipientTable, GetContentsTable and so on), which the
# dumps of a Unicode file use, so MSPST32 gives the text as stored rather than converted to the code page.
MAPI_UNICODE = 0x80000000


def text_flags() -> int:
    return MAPI_UNICODE if UNICODE else 0

# IMAPIProp, IMessage, IMAPIFolder and IStream vtable slots.
GET_LAST_ERROR, SAVE_CHANGES, GET_PROPS, OPEN_PROPERTY, SET_PROPS, GET_IDS_FROM_NAMES = 3, 4, 5, 7, 8, 13
CREATE_ATTACH, MODIFY_RECIPIENTS = 16, 19
CREATE_MESSAGE, DELETE_MESSAGES, CREATE_FOLDER, DELETE_FOLDER = 19, 21, 22, 24
STREAM_WRITE, STREAM_COMMIT = 4, 8
KEEP_OPEN_READWRITE, MAPI_CREATE, MAPI_MODIFY, MAPI_DEFERRED_ERRORS = 0x2, 0x2, 0x1, 0x8
STGM_READWRITE, STGM_CREATE = 0x2, 0x1000
MNID_ID, MNID_STRING = 0, 1
FOLDER_GENERIC = 1

IID_IMESSAGE = bytes.fromhex("0703020000000000c000000000000046")
IID_ISTREAM = bytes.fromhex("0c00000000000000c000000000000046")

PR_ATTACH_DATA_OBJ = 0x3701000D
PR_ENTRYID = 0x0FFF0102
PR_DISPLAY_NAME = 0x3001001E

COPY_TO = 10  # IMAPIProp::CopyTo
GET_ATTACHMENT_TABLE, OPEN_ATTACH, GET_RECIPIENT_TABLE = 14, 15, 18  # IMessage
STREAM_READ = 3
STGM_READ, STGM_SHARE_DENY_WRITE = 0x0, 0x20
PR_ATTACH_NUM, PR_ATTACH_METHOD, ATTACH_EMBEDDED_MSG = 0x0E210003, 0x37050003, 5
MAPI_E_NOT_ENOUGH_MEMORY = 0x8007000E
# Values bigger than this are recorded by size and SHA-256 rather than in full.
DUMP_LIMIT = 4096
STORAGE_COMMIT = 9  # IStorage::Commit
STGM_SHARE_EXCLUSIVE, STGM_TRANSACTED = 0x10, 0x10000
# The time the compound file's storages are made and changed at, whatever this machine's clock says, so the same
# message always makes the same .msg file: 1 January 1997 12:00 UTC.
MSG_STORAGE_TIME = 0x01BBF7DB_504DE000


def check(what: str, hr: int) -> None:
    rm.check(what, hr)


def open_imsg(emu, session: int, malloc: int, storage: int) -> int:
    """An IMessage on a storage (MAPI32's OpenIMsgOnIStg). IMsg can refuse a .msg file with a warning rather than an
    error: MAPI_W_ERRORS_RETURNED, and no message, when an attachment is missing PR_RECORD_KEY or
    PR_RENDERING_POSITION. That is a failure here too, rather than a message pointer left over from an earlier call."""
    out = emu.alloc(4)
    emu.put_u32(out, 0)
    hr = rm.call(emu, "OpenIMsgOnIStg", session, rm.export(emu, "MAPIAllocateBuffer"), rm.export(emu, "MAPIAllocateMore"),
                 rm.export(emu, "MAPIFreeBuffer"), malloc, 0, storage, 0, 0, 0, out)
    check("OpenIMsgOnIStg", hr)
    message = emu.u32(out)
    if not message:
        raise rm.MapiError("OpenIMsgOnIStg (no message)", hr)
    return message


MAPI_ASSOCIATED = 0x40


def emulator():
    """An emulated machine with VERSION's Windows Messaging installed and initialized, and no profile yet."""
    emu = messaging.emulator(VERSION)
    rm.initialize(emu)
    return emu


def let_time_pass(emu) -> None:
    """Lets the machine's clock move on for up to an hour while the first thread waits with no time-out, as a
    program waits while it's inside a MAPI call. Outlook 2010's MSPST32 sometimes waits that way for one of its own
    threads, which waits with a time-out itself. A wait with its own time-out goes on to that time-out anyway."""
    clock.allow_idle(emu, 3600)


def ansi(data: bytes) -> str:
    """Windows-1252 text as Windows decodes it: the five bytes the code page leaves undefined (0x81, 0x8D, 0x8F, 0x90
    and 0x9D) become the characters with the same numbers, where Python's codec refuses them."""
    return "".join(chr(b) if b in (0x81, 0x8D, 0x8F, 0x90, 0x9D) else bytes([b]).decode("cp1252") for b in data) \
        if any(b in (0x81, 0x8D, 0x8F, 0x90, 0x9D) for b in data) else data.decode("cp1252")


# The size and struct format of each fixed-size type's values in a multi-valued property.
MULTIPLE = {0x0002: (2, "<h"), 0x0003: (4, "<i"), 0x0004: (4, "<f"), 0x0005: (8, "<d"), 0x0007: (8, "<d"),
            0x0006: (8, "<q"), 0x0014: (8, "<q"), 0x0040: (8, "<Q")}

class Store:
    """A profile with one Personal Folders file, logged on: the store MSPST32 makes, ready to fill, or with `data`,
    the file given, opened as Outlook opens a Personal Folders file someone adds. `emu` is a machine from emulator(),
    to make it on."""

    def __init__(self, encryption: Optional[int] = None, data: Optional[bytes] = None, emu=None):
        self.emu = emu = emu or emulator()
        let_time_pass(emu)
        if data is not None:
            emu.files[PST] = bytearray(data)
        with self.services() as services:
            service = "MSUPST MS" if UNICODE else "MSPST MS"
            check("CreateMsgService", rm.vcall(emu, services, rm.SERVICEADMIN_CREATE, rm._text(emu, service),
                                               rm._text(emu, "Personal Folders"), 0, 0))
            out = emu.alloc(4)
            check("GetMsgServiceTable", rm.vcall(emu, services, rm.SERVICEADMIN_GET_TABLE, 0, out))
            self.uid = next(r[rm.PR_SERVICE_UID] for r in rm.all_rows(emu, emu.u32(out)))
            config = {rm.PR_PST_PATH: PST, rm.PR_DISPLAY_NAME: "Personal Folders"}
            if encryption is not None:
                config[PR_PST_ENCRYPTION] = encryption | (UNICODE_FORMAT if UNICODE else 0)
            self.configure(services, config)
        self.session = rm.logon(emu, "Sample")
        self.store = rm.default_store(emu, self.session)
        # The folders and messages handed out, which close() releases before the store.
        self.held: List[int] = []

    def keep(self, obj: int) -> int:
        """Holds an object opened from the store until close(), which releases it."""
        self.held.append(obj)
        return obj

    def release(self, obj: int) -> None:
        """Releases an object that keep() holds, before close()."""
        self.held.remove(obj)
        rm.vcall(self.emu, obj, rm.UNKNOWN_RELEASE)

    def services(self):
        """The profile's IMsgServiceAdmin, made with the profile the first time, released on leaving the block."""
        emu, store = self.emu, self

        class Services:
            def __enter__(self):
                out = emu.alloc(4)
                check("MAPIAdminProfiles", rm.call(emu, "MAPIAdminProfiles", 0, out))
                self.admin = emu.u32(out)
                name = rm._text(emu, "Sample")
                if not getattr(store, "uid", None):
                    check("CreateProfile", rm.vcall(emu, self.admin, rm.PROFADMIN_CREATE_PROFILE, name, 0, 0, 0))
                    check("SetDefaultProfile", rm.vcall(emu, self.admin, rm.PROFADMIN_SET_DEFAULT, name, 0))
                check("AdminServices", rm.vcall(emu, self.admin, rm.PROFADMIN_ADMIN_SERVICES, name, 0, 0, 0, out))
                self.services = emu.u32(out)
                return self.services

            def __exit__(self, *_):
                rm.vcall(emu, self.services, rm.UNKNOWN_RELEASE)
                rm.vcall(emu, self.admin, rm.UNKNOWN_RELEASE)

        return Services()

    def configure(self, services: int, config: Dict[int, object]) -> None:
        check("ConfigureMsgService", rm.vcall(self.emu, services, rm.SERVICEADMIN_CONFIGURE,
                                              self.emu.alloc_bytes(self.uid), 0, 0, len(config), self.values(config)))

    # Values

    def values(self, props: Dict[int, object]) -> int:
        """An SPropValue array from {tag: value}, by each tag's type."""
        emu = self.emu
        out = bytearray()

        def text(value: str) -> int:
            return emu.alloc_bytes(value.encode("cp1252") + b"\0")

        def wide(value: str) -> int:
            return emu.alloc_bytes(value.encode("utf-16-le") + b"\0\0")

        def array(fmt: str, items) -> int:
            return emu.alloc_bytes(b"".join(struct.pack(fmt, i) for i in items) or bytes(8))

        for tag, value in props.items():
            kind = tag & 0xFFFF
            if kind == 0x0002:
                body = struct.pack("<h", value) + bytes(6)
            elif kind in (0x0003, 0x000A):
                body = struct.pack("<I", value & 0xFFFFFFFF) + bytes(4)
            elif kind == 0x0004:
                body = struct.pack("<f", value) + bytes(4)
            elif kind in (0x0005, 0x0007):
                body = struct.pack("<d", value)
            elif kind in (0x0006, 0x0014, 0x0040):
                body = struct.pack("<q" if kind == 0x0006 else "<Q", value)
            elif kind == 0x000B:
                body = struct.pack("<H", 1 if value else 0) + bytes(6)
            elif kind == 0x001E:
                body = struct.pack("<I", text(value)) + bytes(4)
            elif kind == 0x001F:
                body = struct.pack("<I", wide(value)) + bytes(4)
            elif kind == 0x0048:
                body = struct.pack("<I", emu.alloc_bytes(value)) + bytes(4)
            elif kind == 0x0102:
                body = struct.pack("<II", len(value), emu.alloc_bytes(bytes(value) or b"\0"))
            elif kind == 0x1002:
                body = struct.pack("<II", len(value), array("<h", value))
            elif kind == 0x1003:
                body = struct.pack("<II", len(value), array("<I", value))
            elif kind == 0x1005:
                body = struct.pack("<II", len(value), array("<d", value))
            elif kind in (0x1014, 0x1040):
                body = struct.pack("<II", len(value), array("<Q", value))
            elif kind == 0x101E:
                body = struct.pack("<II", len(value), array("<I", [text(v) for v in value]))
            elif kind == 0x101F:
                body = struct.pack("<II", len(value), array("<I", [wide(v) for v in value]))
            elif kind == 0x1048:
                body = struct.pack("<II", len(value), emu.alloc_bytes(b"".join(value) or bytes(16)))
            elif kind == 0x1102:
                bins = b"".join(struct.pack("<II", len(v), emu.alloc_bytes(bytes(v) or b"\0")) for v in value)
                body = struct.pack("<II", len(value), emu.alloc_bytes(bins or bytes(8)))
            else:
                raise ValueError(f"type 0x{kind:04X}")
            out += struct.pack("<II", tag, 0) + body
        return emu.alloc_bytes(bytes(out) or bytes(16))

    def set_props(self, obj: int, props: Dict[int, object]) -> None:
        if not props:
            return
        problems = self.emu.alloc(4)
        check("SetProps", rm.vcall(self.emu, obj, SET_PROPS, len(props), self.values(props), problems))
        if self.emu.u32(problems):
            count = self.emu.u32(self.emu.u32(problems))
            if count:
                base = self.emu.u32(problems) + 4
                details = [struct.unpack("<III", self.emu.read(base + 12 * i, 12)) for i in range(count)]
                raise RuntimeError("SetProps problems: " + ", ".join(f"{tag:08X}={sc:08X}" for _, tag, sc in details))

    def save(self, obj: int) -> None:
        check("SaveChanges", rm.vcall(self.emu, obj, SAVE_CHANGES, KEEP_OPEN_READWRITE))

    def write_stream(self, obj: int, tag: int, data: bytes) -> None:
        """A large value through IMAPIProp::OpenProperty and IStream, as clients write bodies."""
        emu = self.emu
        out = emu.alloc(4)
        check("OpenProperty", rm.vcall(emu, obj, OPEN_PROPERTY, tag, emu.alloc_bytes(IID_ISTREAM),
                                       STGM_READWRITE | STGM_CREATE, MAPI_CREATE | MAPI_MODIFY, out))
        stream = emu.u32(out)
        written = emu.alloc(4)
        for start in range(0, len(data), 65536):  # in pieces, each within the emulator's instruction budget
            piece = data[start:start + 65536]
            check("IStream::Write", rm.vcall(emu, stream, STREAM_WRITE, emu.alloc_bytes(piece), len(piece), written))
        check("IStream::Commit", rm.vcall(emu, stream, STREAM_COMMIT, 0))
        rm.vcall(emu, stream, rm.UNKNOWN_RELEASE)

    # Objects

    def ipm_subtree(self) -> int:
        return self.keep(rm.ipm_subtree(self.emu, self.store))

    def folder(self, name: str) -> int:
        """A folder at the top of the IPM subtree, by name (Inbox, Outbox, Sent Items, Deleted Items)."""
        folders = rm.folders_by_name(self.emu, self.store)
        for other, folder in folders.items():
            if other != name:
                rm.vcall(self.emu, folder, rm.UNKNOWN_RELEASE)
        return self.keep(folders[name])

    def create_folder(self, parent: int, name: str, props: Optional[Dict[int, object]] = None) -> int:
        out = self.emu.alloc(4)
        check("CreateFolder", rm.vcall(self.emu, parent, CREATE_FOLDER, FOLDER_GENERIC, rm._text(self.emu, name), 0,
                                       0, 0, out))
        folder = self.keep(self.emu.u32(out))
        self.set_props(folder, {0x3613001E: "IPF.Note", **(props or {})})
        self.save(folder)
        return folder

    def create_message(self, folder: int, props: Dict[int, object], recipients=(), attachments=(),
                       streams: Optional[Dict[int, bytes]] = None, save: bool = True) -> int:
        """A message: props, then large values through streams, recipients and attachments. Each attachment is
        {"props": {...}, "streams": {...}} or {"props": {...}, "message": {<create_message's arguments>}}."""
        out = self.emu.alloc(4)
        check("CreateMessage", rm.vcall(self.emu, folder, CREATE_MESSAGE, 0, 0, out))
        message = self.keep(self.emu.u32(out))
        self.fill(message, props, recipients, attachments, streams)
        if save:
            self.save(message)
        return message

    def fill(self, message: int, props, recipients=(), attachments=(), streams=None) -> None:
        emu = self.emu
        self.set_props(message, props)
        for tag, data in (streams or {}).items():
            self.write_stream(message, tag, data)
        if recipients:
            entries = b"".join(struct.pack("<III", 0, len(r), self.values(r)) for r in recipients)
            adrlist = emu.alloc_bytes(struct.pack("<I", len(recipients)) + entries)
            check("ModifyRecipients", rm.vcall(emu, message, MODIFY_RECIPIENTS, 0, adrlist))
        for attachment in attachments:
            out, number = emu.alloc(4), emu.alloc(4)
            check("CreateAttach", rm.vcall(emu, message, CREATE_ATTACH, 0, 0, number, out))
            attach = emu.u32(out)
            self.set_props(attach, attachment.get("props", {}))
            for tag, data in attachment.get("streams", {}).items():
                self.write_stream(attach, tag, data)
            if "message" in attachment:
                check("OpenProperty(PR_ATTACH_DATA_OBJ)", rm.vcall(
                    emu, attach, OPEN_PROPERTY, PR_ATTACH_DATA_OBJ, emu.alloc_bytes(IID_IMESSAGE), 0,
                    MAPI_CREATE | MAPI_MODIFY, out))
                embedded = emu.u32(out)
                inner = attachment["message"]
                self.fill(embedded, inner.get("props", {}), inner.get("recipients", ()), inner.get("attachments", ()),
                          inner.get("streams"))
                self.save(embedded)
                rm.vcall(emu, embedded, rm.UNKNOWN_RELEASE)
            self.save(attach)
            rm.vcall(emu, attach, rm.UNKNOWN_RELEASE)

    def entry_id(self, obj: int) -> bytes:
        return rm.get_prop(self.emu, obj, PR_ENTRYID)

    def delete_messages(self, folder: int, entry_ids: List[bytes]) -> None:
        emu = self.emu
        bins = b"".join(struct.pack("<II", len(e), emu.alloc_bytes(e)) for e in entry_ids)
        entrylist = emu.alloc_bytes(struct.pack("<II", len(entry_ids), emu.alloc_bytes(bins)))
        check("DeleteMessages", rm.vcall(emu, folder, DELETE_MESSAGES, entrylist, 0, 0, 0))

    def delete_folder(self, parent: int, entry_id: bytes) -> None:
        """IMAPIFolder::DeleteFolder of an empty folder: MSPST32 refuses DEL_MESSAGES as an unknown flag
        (MAPI_E_UNKNOWN_FLAGS)."""
        emu = self.emu
        check("DeleteFolder", rm.vcall(emu, parent, DELETE_FOLDER, len(entry_id), emu.alloc_bytes(entry_id), 0, 0, 0))

    def named_tags(self, obj: int, guid: bytes, names) -> List[int]:
        """IMAPIProp::GetIDsFromNames with MAPI_CREATE: each name is a number (MNID_ID) or a string (MNID_STRING)."""
        emu = self.emu
        p_guid = emu.alloc_bytes(guid)
        pointers = []
        for name in names:
            if isinstance(name, int):
                pointers.append(emu.alloc_bytes(struct.pack("<III", p_guid, MNID_ID, name)))
            else:
                text = emu.alloc_bytes(name.encode("utf-16-le") + b"\0\0")
                pointers.append(emu.alloc_bytes(struct.pack("<III", p_guid, MNID_STRING, text)))
        out = emu.alloc(4)
        check("GetIDsFromNames", rm.vcall(emu, obj, GET_IDS_FROM_NAMES, len(pointers),
                                          emu.alloc_bytes(struct.pack(f"<{len(pointers)}I", *pointers)), MAPI_CREATE,
                                          out))
        tags = emu.u32(out)
        return [emu.u32(tags + 4 + 4 * i) for i in range(emu.u32(tags))]

    def save_as_msg(self, message: int) -> bytes:
        """The message as a .msg file, as Outlook's Save As makes one: an IMessage on a new compound file
        (MAPI32's OpenIMsgOnIStg), which IMAPIProp::CopyTo fills from the message in the store."""
        emu = self.emu
        emu.state["filetime"] = MSG_STORAGE_TIME
        out = emu.alloc(4)
        malloc = emu.call(rm.export(emu, "MAPIGetDefaultMalloc"), budget=rm.BUDGET) & 0xFFFFFFFF
        check("OpenIMsgSession", rm.call(emu, "OpenIMsgSession", malloc, 0, out))
        session = emu.u32(out)
        name = emu.alloc_bytes(MSG.encode("utf-16-le") + b"\0\0")
        check("StgCreateDocfile", ole32.StgCreateDocfile(
            emu, name, STGM_READWRITE | STGM_SHARE_EXCLUSIVE | STGM_CREATE | STGM_TRANSACTED, 0, out))
        storage = emu.u32(out)
        copy = open_imsg(emu, session, malloc, storage)
        check("CopyTo", rm.vcall(emu, message, COPY_TO, 0, 0, 0, 0, 0, emu.alloc_bytes(IID_IMESSAGE), copy, 0,
                                 emu.alloc(4)))
        check("SaveChanges(.msg)", rm.vcall(emu, copy, SAVE_CHANGES, 0))
        rm.vcall(emu, copy, rm.UNKNOWN_RELEASE)
        check("IStorage::Commit", rm.vcall(emu, storage, STORAGE_COMMIT, 0))
        rm.vcall(emu, storage, rm.UNKNOWN_RELEASE)
        rm.call(emu, "CloseIMsgSession", session)
        del emu.state["filetime"]
        return bytes(emu.files.pop(filesystem.full_path(emu, MSG)))

    # What MAPI reports

    def read_stream(self, obj: int, tag: int) -> Optional[bytes]:
        """A value too big for GetProps, through IMAPIProp::OpenProperty and IStream."""
        emu = self.emu
        out = emu.alloc(4)
        if rm.vcall(emu, obj, OPEN_PROPERTY, tag, emu.alloc_bytes(IID_ISTREAM), 0, 0, out) & 0x80000000:
            return None
        stream, data, buffer, count = emu.u32(out), bytearray(), emu.alloc(65536), emu.alloc(4)
        while True:
            check("IStream::Read", rm.vcall(emu, stream, STREAM_READ, buffer, 65536, count))
            if not emu.u32(count):
                break
            data += emu.read(buffer, emu.u32(count))
        rm.vcall(emu, stream, rm.UNKNOWN_RELEASE)
        return bytes(data)

    def read_values(self, p_props: int, count: int, obj: Optional[int] = None) -> Dict[str, object]:
        """An SPropValue array as {"XXXXXXXX" tag: value}, in a form JSON keeps: binary as hex, times and 64-bit
        integers as numbers, errors as {"error": "XXXXXXXX"}, and values over DUMP_LIMIT bytes as their size and
        SHA-256. A value GetProps couldn't return for its size is read through a stream when `obj` is given."""
        emu = self.emu
        values = {}

        def small(data: bytes):
            if len(data) > DUMP_LIMIT:
                return {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
            return data.hex()

        def wide(address: int) -> bytes:
            # The UTF-16 string at the address, up to its NUL.
            data = b""
            while True:
                chunk = emu.read(address + len(data), 4096)
                end = next((i for i in range(0, len(chunk), 2) if chunk[i:i + 2] == b"\0\0"), None)
                if end is not None:
                    return data + chunk[:end]
                data += chunk

        def text(data: bytes):
            return small(data) if len(data) > DUMP_LIMIT else ansi(data)

        def unicode_text(data: bytes):
            # A stream can end part way through a UTF-16 code unit, as when a data tree's lcbTotal is odd: that last
            # byte is given as U+FFFD.
            if len(data) > DUMP_LIMIT:
                return small(data)
            return data[:len(data) & ~1].decode("utf-16-le", "surrogatepass") + ("\ufffd" if len(data) & 1 else "")

        for i in range(count):
            at = p_props + 16 * i
            tag = emu.u32(at)
            kind, raw = tag & 0xFFFF, emu.read(at + 8, 8)
            lo, hi = struct.unpack("<II", raw)
            if kind == 0x000A:
                if lo == MAPI_E_NOT_ENOUGH_MEMORY and obj is not None:
                    for real in (0x001F if UNICODE else 0x001E, 0x0102):
                        data = self.read_stream(obj, (tag & 0xFFFF0000) | real)
                        if data is not None:
                            read = {0x001E: text, 0x001F: unicode_text}.get(real, small)
                            values[f"{(tag & 0xFFFF0000) | real:08X}"] = read(data)
                            break
                    else:
                        values[f"{tag:08X}"] = {"error": f"{lo:08X}"}
                else:
                    values[f"{tag:08X}"] = {"error": f"{lo:08X}"}
                continue
            if kind == 0x0002:
                value = struct.unpack("<h", raw[:2])[0]
            elif kind == 0x0003:
                value = struct.unpack("<i", raw[:4])[0]
            elif kind == 0x0004:
                value = struct.unpack("<f", raw[:4])[0]
            elif kind in (0x0005, 0x0007):
                value = struct.unpack("<d", raw)[0]
            elif kind in (0x0006, 0x0014, 0x0040):
                value = struct.unpack("<q" if kind != 0x0040 else "<Q", raw)[0]
            elif kind == 0x000B:
                value = bool(lo & 0xFFFF)
            elif kind == 0x001E:
                value = text(emu.cstr(lo))
            elif kind == 0x001F:
                value = unicode_text(wide(lo))
            elif kind == 0x0048:
                value = emu.read(lo, 16).hex()
            elif kind == 0x0102:
                value = small(emu.read(hi, lo))
            elif kind & 0x1000:
                one = kind & 0x0FFF
                if one == 0x0102:
                    value = [small(emu.read(emu.u32(hi + 8 * j + 4), emu.u32(hi + 8 * j))) for j in range(lo)]
                elif one == 0x001E:
                    value = [ansi(emu.cstr(emu.u32(hi + 4 * j))) for j in range(lo)]
                elif one == 0x001F:
                    value = [unicode_text(wide(emu.u32(hi + 4 * j))) for j in range(lo)]
                elif one == 0x0048:
                    value = [emu.read(hi + 16 * j, 16).hex() for j in range(lo)]
                elif one in MULTIPLE:
                    size, fmt = MULTIPLE[one]
                    value = [struct.unpack(fmt, emu.read(hi + size * j, size))[0] for j in range(lo)]
                else:
                    value = {"type": f"{kind:04X}", "raw": raw.hex()}
            else:
                value = {"type": f"{kind:04X}", "raw": raw.hex()}
            values[f"{tag:08X}"] = value
        return dict(sorted(values.items()))

    def all_props(self, obj: int) -> Dict[str, object]:
        """IMAPIProp::GetProps with no tag array: every property the object lists, as the provider reports it."""
        emu = self.emu
        count, out = emu.alloc(4), emu.alloc(4)
        hr = rm.vcall(emu, obj, GET_PROPS, 0, text_flags(), count, out)
        check("GetProps", hr & ~0x00040380 if hr == 0x00040380 else hr)  # MAPI_W_ERRORS_RETURNED is a warning
        return self.read_values(emu.u32(out), emu.u32(count), obj)

    def table_rows(self, table: int) -> List[Dict[str, object]]:
        emu = self.emu
        out = emu.alloc(4)
        check("HrQueryAllRows", rm.call(emu, "HrQueryAllRows", table, 0, 0, 0, 0, out))
        rows = emu.u32(out)
        return [self.read_values(emu.u32(rows + 4 + 12 * r + 8), emu.u32(rows + 4 + 12 * r + 4))
                for r in range(emu.u32(rows))]

    def dump(self, message: int) -> Dict[str, object]:
        """Everything MAPI reports about a message: its properties, its recipient table's rows, and each attachment's
        properties and embedded message, as the message's provider (MSPST32, or IMsg for a .msg file) gives them."""
        emu = self.emu
        out = emu.alloc(4)
        result = {"properties": self.all_props(message)}
        check("GetRecipientTable", rm.vcall(emu, message, GET_RECIPIENT_TABLE, text_flags(), out))
        table = emu.u32(out)
        result["recipients"] = self.table_rows(table)
        rm.vcall(emu, table, rm.UNKNOWN_RELEASE)
        check("GetAttachmentTable", rm.vcall(emu, message, GET_ATTACHMENT_TABLE, text_flags(), out))
        table = emu.u32(out)
        attachments = []
        for row in self.table_rows(table):
            check("OpenAttach", rm.vcall(emu, message, OPEN_ATTACH, row[f"{PR_ATTACH_NUM:08X}"], 0, rm.MAPI_BEST_ACCESS,
                                         out))
            attach = emu.u32(out)
            entry = {"row": row, "properties": self.all_props(attach)}
            if entry["properties"].get(f"{PR_ATTACH_METHOD:08X}") == ATTACH_EMBEDDED_MSG:
                check("OpenProperty(PR_ATTACH_DATA_OBJ)", rm.vcall(emu, attach, OPEN_PROPERTY, PR_ATTACH_DATA_OBJ,
                                                                    emu.alloc_bytes(IID_IMESSAGE), 0, 0, out))
                embedded = emu.u32(out)
                entry["embedded"] = self.dump(embedded)
                rm.vcall(emu, embedded, rm.UNKNOWN_RELEASE)
            rm.vcall(emu, attach, rm.UNKNOWN_RELEASE)
            attachments.append(entry)
        rm.vcall(emu, table, rm.UNKNOWN_RELEASE)
        result["attachments"] = attachments
        return result

    def dump_msg(self, data: bytes) -> Dict[str, object]:
        """What MAPI's IMsg reports about a .msg file: dump() of the message OpenIMsgOnIStg opens on it."""
        emu = self.emu
        path = filesystem.full_path(emu, MSG)
        emu.files[path] = bytearray(data)
        out = emu.alloc(4)
        malloc = emu.call(rm.export(emu, "MAPIGetDefaultMalloc"), budget=rm.BUDGET) & 0xFFFFFFFF
        check("OpenIMsgSession", rm.call(emu, "OpenIMsgSession", malloc, 0, out))
        session = emu.u32(out)
        check("StgOpenStorage", ole32.StgOpenStorage(emu, emu.alloc_bytes(MSG.encode("utf-16-le") + b"\0\0"), 0,
                                                     STGM_READ | STGM_SHARE_DENY_WRITE, 0, 0, out))
        storage = emu.u32(out)
        try:
            message = open_imsg(emu, session, malloc, storage)
        except rm.MapiError:
            rm.vcall(emu, storage, rm.UNKNOWN_RELEASE)
            rm.call(emu, "CloseIMsgSession", session)
            del emu.files[path]
            raise
        result = self.dump(message)
        rm.vcall(emu, message, rm.UNKNOWN_RELEASE)
        rm.vcall(emu, storage, rm.UNKNOWN_RELEASE)
        rm.call(emu, "CloseIMsgSession", session)
        del emu.files[path]
        return result

    def dump_folders(self) -> Dict[str, object]:
        """What MSPST32 reports about the message store and every folder, each folder by its NID."""
        emu = self.emu
        folders = {}

        def walk(folder: int) -> None:
            props = self.all_props(folder)
            folders[f"{struct.unpack('<I', bytes.fromhex(props[f'{PR_ENTRYID:08X}'])[-4:])[0]:08X}"] = props
            if props.get(f"{PR_FOLDER_TYPE:08X}") == FOLDER_SEARCH:
                return  # a search folder has no subfolders, and no hierarchy table (MAPI_E_NO_SUPPORT)
            for row in rm.subfolders(emu, folder):
                child = rm.open_entry(emu, self.store, row[PR_ENTRYID])
                walk(child)
                rm.vcall(emu, child, rm.UNKNOWN_RELEASE)

        out, kind = emu.alloc(4), emu.alloc(4)
        check("OpenEntry(root)", rm.vcall(emu, self.store, rm.STORE_OPEN_ENTRY, 0, 0, 0, rm.MAPI_BEST_ACCESS, kind, out))
        walk(emu.u32(out))
        rm.vcall(emu, emu.u32(out), rm.UNKNOWN_RELEASE)
        return {"store": self.all_props(self.store), "folders": dict(sorted(folders.items()))}

    def dump_all(self) -> Dict[str, object]:
        """Everything MSPST32 reads from the file, in the shape `pstbench oracle` writes PstReader's reading in: the
        store's properties, and each folder and message under the root folder by its NID in hex, with each message's
        recipients and attachments. An object MSPST32 can't open or read has {"hresult": …} for its properties, and
        a table it can't open is listed in "errors". The root folder is opened as a client opens it, so a file it
        refuses raises rm.MapiError."""
        let_time_pass(self.emu)
        emu = self.emu
        objects, errors, seen = {}, [], set()

        def nid(entry_id: bytes) -> str:
            return f"{struct.unpack('<I', entry_id[-4:])[0]:X}"

        def failed(e: rm.MapiError) -> Dict[str, str]:
            return {"hresult": f"{e.hr:08X}"}

        # The root folder's hierarchy table's rows, with every column, as MSPST32 gives them.
        root_hierarchy: List[Dict[str, object]] = []

        def rows(what: str, key: str, call) -> List[Dict[str, object]]:
            try:
                return call()
            except rm.MapiError as e:
                errors.append(f"{what} {key}: {e}")
                return []

        def table(obj: int, method: int, flags: int = 0) -> List[Dict[str, object]]:
            out = emu.alloc(4)
            check("table", rm.vcall(emu, obj, method, flags | text_flags(), out))
            result = self.table_rows(emu.u32(out))
            rm.vcall(emu, emu.u32(out), rm.UNKNOWN_RELEASE)
            return result

        def message(key: str, entry_id: bytes) -> None:
            try:
                obj = rm.open_entry(emu, self.store, entry_id)
            except rm.MapiError as e:
                objects[key] = {"kind": "message", "props": failed(e)}
                return
            try:
                record = {"kind": "message", "props": self.all_props(obj)}
            except rm.MapiError as e:
                record = {"kind": "message", "props": failed(e)}
            record["recipients"] = rows("recipients", key, lambda: table(obj, GET_RECIPIENT_TABLE))
            attachments, out = [], emu.alloc(4)
            for row in rows("attachments", key, lambda: table(obj, GET_ATTACHMENT_TABLE)):
                try:
                    check("OpenAttach", rm.vcall(emu, obj, OPEN_ATTACH, row.get(f"{PR_ATTACH_NUM:08X}", 0), 0,
                                                 rm.MAPI_BEST_ACCESS, out))
                    attach = emu.u32(out)
                    try:
                        attachments.append({"props": self.all_props(attach)})
                    finally:
                        rm.vcall(emu, attach, rm.UNKNOWN_RELEASE)
                except rm.MapiError as e:
                    attachments.append(failed(e))
            record["attachments"] = attachments
            objects[key] = record
            rm.vcall(emu, obj, rm.UNKNOWN_RELEASE)

        def folder(key: str, obj: int, depth: int) -> None:
            # A folder listed twice, as a damaged hierarchy can, is read once.
            if depth >= 64 or key in seen:
                return
            seen.add(key)
            try:
                objects[key] = {"kind": "folder", "props": self.all_props(obj)}
            except rm.MapiError as e:
                objects[key] = {"kind": "folder", "props": failed(e)}
            for what, flags in (("contents", 0), ("assoc", MAPI_ASSOCIATED)):
                for row in rows(what, key, lambda: table(obj, rm.CONTAINER_GET_CONTENTS_TABLE, flags)):
                    entry_id = bytes.fromhex(row.get(f"{PR_ENTRYID:08X}", ""))
                    if entry_id:
                        message(nid(entry_id), entry_id)
            hierarchy = rows("hierarchy", key, lambda: table(obj, rm.CONTAINER_GET_HIERARCHY_TABLE))
            if depth == 0:
                root_hierarchy.extend(hierarchy)
            for row in hierarchy:
                entry_id = bytes.fromhex(row.get(f"{PR_ENTRYID:08X}", ""))
                if not entry_id:
                    continue
                try:
                    child = rm.open_entry(emu, self.store, entry_id)
                except rm.MapiError as e:
                    objects.setdefault(nid(entry_id), {"kind": "folder", "props": failed(e)})
                    continue
                folder(nid(entry_id), child, depth + 1)
                rm.vcall(emu, child, rm.UNKNOWN_RELEASE)

        out, kind = emu.alloc(4), emu.alloc(4)
        check("OpenEntry(root)", rm.vcall(emu, self.store, rm.STORE_OPEN_ENTRY, 0, 0, 0, rm.MAPI_BEST_ACCESS, kind, out))
        root = emu.u32(out)
        root_props = self.all_props(root)
        folder(nid(bytes.fromhex(root_props[f"{PR_ENTRYID:08X}"])), root, 0)
        return {"store": self.all_props(self.store), "objects": objects, "errors": errors,
                "root_hierarchy": root_hierarchy}

    def messages(self, folder: Optional[int] = None):
        """Every message in the IPM subtree, depth first, as (entry ID, opened message). The caller releases each
        message."""
        emu = self.emu
        folder = folder or self.ipm_subtree()
        for row in rm.contents(emu, folder):
            yield row[PR_ENTRYID], rm.open_entry(emu, self.store, row[PR_ENTRYID])
        for row in rm.subfolders(emu, folder):
            child = rm.open_entry(emu, self.store, row[PR_ENTRYID])
            try:
                yield from self.messages(child)
            finally:
                rm.vcall(emu, child, rm.UNKNOWN_RELEASE)

    def msg_files(self, limit: Optional[int] = None) -> Dict[int, tuple]:
        """Each message in the IPM subtree (the first `limit`), by its NID (the last four bytes of its entry ID), as
        (.msg file, what MSPST32 reports about the message, what IMsg reports about the .msg file)."""
        files = {}
        for entry_id, message in self.messages():
            if limit is not None and len(files) >= limit:
                break
            pst_view = self.dump(message)
            msg = self.save_as_msg(message)
            files[struct.unpack("<I", entry_id[-4:])[0]] = (msg, pst_view, self.dump_msg(msg))
            rm.vcall(self.emu, message, rm.UNKNOWN_RELEASE)
        return files

    def close(self, password: Optional[str] = None) -> bytes:
        """Logs off, so MSPST32 writes everything out, and returns the file. With `password`, then sets it as the
        Personal Folders' Change Password does, through the service's configuration (old password empty).

        First, unless MSG_LIMIT is 0, each message (the first MSG_LIMIT) is also saved as a .msg file, into
        last_msgs, so that MsgReader can read the same messages."""
        global last_msgs, last_folders
        if VERSION in ("2007", "2010"):
            # Outlook 2007's MSPST32 queues its search folder work, such as adding each message to All Messages, and
            # does it in OLMAPI32's idle routines, which run from the client's message loop. Outlook runs one, so the
            # queue is empty in its files. Ten minutes of the machine's time is enough for 600 messages.
            user32.pump(self.emu, 600)
        last_msgs = self.msg_files(MSG_LIMIT) if MSG_LIMIT != 0 else {}
        last_folders = self.dump_folders() if MSG_LIMIT != 0 else None
        # Every object opened from the store, then the store, is released first, as a client releases them before it
        # logs off. Outlook 2003's MSPST32 closes a store that is still held when MAPI shuts down without clearing
        # dwReserved1 and dwReserved2.
        for obj in reversed(self.held):
            rm.vcall(self.emu, obj, rm.UNKNOWN_RELEASE)
        self.held = []
        rm.vcall(self.emu, self.store, rm.UNKNOWN_RELEASE)
        rm.logoff(self.emu, self.session)
        if password is not None:
            with self.services() as services:
                self.configure(services, {PR_PST_PW_SZ_OLD: "", PR_PST_PW_SZ_NEW: password})
        rm.uninitialize(self.emu)
        return bytes(self.emu.files[PST])
