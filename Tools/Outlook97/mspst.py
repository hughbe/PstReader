"""Outlook 97's own Personal Folders provider, MSPST32.DLL 5.0.1457.3 from the Outlook 97 CD, run headless in
WindowsHarness's x86 emulator (its realmapi.py), so PSTs can be made by the program that defined the format.

WindowsHarness lives in its own repository, next to this one; HARNESS points elsewhere. Run with WindowsHarness's venv,
which has it installed. It needs the Outlook 97 CD image, which it finds as its own README says (OUTLOOK97_ISO).
"""
import os
import struct
import sys
from typing import Dict, List, Optional

HARNESS = os.environ.get("HARNESS", os.path.join(os.path.dirname(__file__), "..", "..", "..", "WindowsHarness"))
sys.path.insert(0, os.path.abspath(HARNESS))

from windowsharness import outlook97, realmapi as rm  # noqa: E402

PST = "C:\\WINDOWS\\SAMPLE.PST"

# MSPST's service properties (MFCMAPI's mspst.h).
PR_PST_ENCRYPTION, PR_PST_PW_SZ_OLD, PR_PST_PW_SZ_NEW = 0x67020003, 0x6703001E, 0x6704001E
NO_ENCRYPTION, COMPRESSIBLE_ENCRYPTION, HIGH_ENCRYPTION = 0x80000000, 0x40000000, 0x20000000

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


def check(what: str, hr: int) -> None:
    rm.check(what, hr)


class Store:
    """A profile with one Personal Folders file, logged on: the store MSPST32 makes, ready to fill."""

    def __init__(self, encryption: Optional[int] = None):
        self.emu = emu = outlook97.emulator(profile=None)
        outlook97.install_mapi(emu)
        rm.initialize(emu)
        with self.services() as services:
            check("CreateMsgService", rm.vcall(emu, services, rm.SERVICEADMIN_CREATE, rm._text(emu, "MSPST MS"),
                                               rm._text(emu, "Personal Folders"), 0, 0))
            out = emu.alloc(4)
            check("GetMsgServiceTable", rm.vcall(emu, services, rm.SERVICEADMIN_GET_TABLE, 0, out))
            self.uid = next(r[rm.PR_SERVICE_UID] for r in rm.all_rows(emu, emu.u32(out)))
            config = {rm.PR_PST_PATH: PST, rm.PR_DISPLAY_NAME: "Personal Folders"}
            if encryption is not None:
                config[PR_PST_ENCRYPTION] = encryption
            self.configure(services, config)
        self.session = rm.logon(emu, "Sample")
        self.store = rm.default_store(emu, self.session)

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
        return rm.ipm_subtree(self.emu, self.store)

    def folder(self, name: str) -> int:
        """A folder at the top of the IPM subtree, by name (Inbox, Outbox, Sent Items, Deleted Items)."""
        return rm.folders_by_name(self.emu, self.store)[name]

    def create_folder(self, parent: int, name: str, props: Optional[Dict[int, object]] = None) -> int:
        out = self.emu.alloc(4)
        check("CreateFolder", rm.vcall(self.emu, parent, CREATE_FOLDER, FOLDER_GENERIC, rm._text(self.emu, name), 0,
                                       0, 0, out))
        folder = self.emu.u32(out)
        self.set_props(folder, {0x3613001E: "IPF.Note", **(props or {})})
        self.save(folder)
        return folder

    def create_message(self, folder: int, props: Dict[int, object], recipients=(), attachments=(),
                       streams: Optional[Dict[int, bytes]] = None, save: bool = True) -> int:
        """A message: props, then large values through streams, recipients and attachments. Each attachment is
        {"props": {...}, "streams": {...}} or {"props": {...}, "message": {<create_message's arguments>}}."""
        out = self.emu.alloc(4)
        check("CreateMessage", rm.vcall(self.emu, folder, CREATE_MESSAGE, 0, 0, out))
        message = self.emu.u32(out)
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
            self.save(attach)

    def entry_id(self, obj: int) -> bytes:
        return rm.get_prop(self.emu, obj, PR_ENTRYID)

    def delete_messages(self, folder: int, entry_ids: List[bytes]) -> None:
        emu = self.emu
        bins = b"".join(struct.pack("<II", len(e), emu.alloc_bytes(e)) for e in entry_ids)
        entrylist = emu.alloc_bytes(struct.pack("<II", len(entry_ids), emu.alloc_bytes(bins)))
        check("DeleteMessages", rm.vcall(emu, folder, DELETE_MESSAGES, entrylist, 0, 0, 0))

    def delete_folder(self, parent: int, entry_id: bytes) -> None:
        """IMAPIFolder::DeleteFolder of an empty folder: MSPST32 refuses DEL_MESSAGES and DEL_FOLDERS as unknown
        flags (MAPI_E_UNKNOWN_FLAGS)."""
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

    def close(self, password: Optional[str] = None) -> bytes:
        """Logs off, so MSPST32 writes everything out, and returns the file. With `password`, then sets it as the
        Personal Folders' Change Password does, through the service's configuration (old password empty)."""
        rm.logoff(self.emu, self.session)
        if password is not None:
            with self.services() as services:
                self.configure(services, {PR_PST_PW_SZ_OLD: "", PR_PST_PW_SZ_NEW: password})
        rm.uninitialize(self.emu)
        return bytes(self.emu.files[PST])
