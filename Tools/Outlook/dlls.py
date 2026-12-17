"""Checks what OutlookVersions.md says about the differences between Outlook 97's, 98's and 2000's MSPST32.DLL as
files: how each was built, the functions it exports and imports, and strings and property tags in it.

    ../../../WindowsHarness/.venv/bin/python -I dlls.py

It prints each version's build, and for each later version the imports it adds and drops, and the strings and property
tags it adds and drops, of those listed in STRINGS and TAGS. It exits with 1 if any of these differs from what's below. The DLLs come from each
version's CD image, as WindowsHarness's messaging module finds and checks them, so it needs all three images.
"""
import datetime
import os
import struct
import sys

HARNESS = os.environ.get("HARNESS", os.path.join(os.path.dirname(__file__), "..", "..", "..", "WindowsHarness"))
sys.path.insert(0, HARNESS)
import pefile  # noqa: E402
from windowsharness import messaging  # noqa: E402

VERSIONS = ("97", "98", "2000")

# Each version's file version, link date (the PE header's TimeDateStamp, UTC), linker version and SizeOfCode.
BUILDS = {
    "97": ("5.0.1457.3", "1997-02-20", "4.20", 522240),
    "98": ("5.5.2175.1", "1998-03-08", "5.0", 518144),
    "2000": ("5.5.2817.0", "1999-03-13", "5.0", 522752),
}

EXPORTS = ["ABProviderInit", "HrAddFavs", "MSProviderInit", "NDBGetFileInfo", "OSTServiceEntry", "PABServiceEntry",
           "PSTServiceEntry", "ScGetPABImporter"]

# The imports each version adds and drops, compared with the version before. MAPI's functions are imported by ordinal,
# from MAPI32.DLL until Outlook 2000 and from MSMAPI32.DLL in it; they're compared as if both were MAPI32.DLL.
IMPORTS = {
    "98": ({"ADVAPI32.DLL!RegCloseKey", "ADVAPI32.DLL!RegCreateKeyExA", "ADVAPI32.DLL!RegOpenKeyExA",
            "ADVAPI32.DLL!RegQueryValueExA", "KERNEL32.DLL!CreateDirectoryA", "KERNEL32.DLL!GetModuleFileNameA",
            "SHELL32.DLL!SHGetPathFromIDListA", "SHELL32.DLL!SHGetSpecialFolderLocation"},
           {"KERNEL32.DLL!HeapAlloc", "KERNEL32.DLL!HeapCreate", "KERNEL32.DLL!HeapDestroy", "KERNEL32.DLL!HeapFree",
            "KERNEL32.DLL!HeapReAlloc", "KERNEL32.DLL!HeapSize"}),
    "2000": ({"KERNEL32.DLL!GetModuleHandleA", "KERNEL32.DLL!GetSystemDefaultLCID",
              "KERNEL32.DLL!GetSystemDefaultLangID", "USER32.DLL!CharNextA", "USER32.DLL!CreateDialogParamA",
              "USER32.DLL!DialogBoxParamA"},
             {"GAPI32.DLL!LpConvLockDlg@8", "GAPI32.DLL!LpFreeDlg@4", "GDI32.DLL!CreateSolidBrush",
              "GDI32.DLL!DeleteObject", "GDI32.DLL!SetBkColor", "KERNEL32.DLL!CreateDirectoryA",
              "KERNEL32.DLL!GetCurrentThreadId", "KERNEL32.DLL!GetVersionExA", "SHELL32.DLL!SHGetPathFromIDListA",
              "SHELL32.DLL!SHGetSpecialFolderLocation", "USER32.DLL!CallNextHookEx",
              "USER32.DLL!CreateDialogIndirectParamA", "USER32.DLL!DialogBoxIndirectParamA", "USER32.DLL!GetSysColor",
              "USER32.DLL!IsWindow", "USER32.DLL!IsWindowEnabled", "USER32.DLL!SetWindowsHookExA",
              "USER32.DLL!UnhookWindowsHookEx"}),
}

# Strings, as ANSI or UTF-16 (resources), and the versions that have them.
STRINGS = {
    "Microsoft Exchange Offline Folders": ("97",),
    "exchange.ost": ("97",),
    "Microsoft Outlook Offline Folders": ("98", "2000"),
    "outlook.ost": ("98", "2000"),
    "EXCHMEM.DLL": ("98", "2000"),
    "USEMHEAPMGR": ("98", "2000"),
    "MHEAPDLLNAME32": ("98", "2000"),
    "NumberOfHeaps": ("98", "2000"),
    "Software\\Microsoft\\Windows Messaging Subsystem\\Applications": ("98", "2000"),
    "Application Data": ("98",),
    "Default User": ("98",),
    "\\fswiss\\fcharset%lu Cordia New;": ("98", "2000"),
    "Ctl3dRegister": ("97", "98"),
    "ctl3d32": ("97", "98"),
    "GetUserDefaultStoragePath": ("2000",),
    "msmapi32.dll": ("2000",),
    "PSTDisconnectDelay": ("2000",),
    "Software\\Microsoft\\Office\\8.0\\Outlook\\PST": ("2000",),
    "Software\\Microsoft\\Office\\9.0\\Outlook\\PST": ("2000",),
}

# Property tags in the code (the .text section, as 4 little-endian bytes), and the versions that have them.
TAGS = {
    0x0E070002: ("97",),
    0x66120002: ("98", "2000"),
    0x661E000B: ("98", "2000"),
    0x661F0014: ("98", "2000"),
    0x66200003: ("98", "2000"),
    0x66250102: ("98", "2000"),
    0x7C040102: ("98", "2000"),
    0x66260102: ("2000",),
    0x7C070102: ("2000",),
}


def describe(data):
    pe = pefile.PE(data=data)
    info = {"FileVersion": ""}
    for entry in getattr(pe, "FileInfo", [[]])[0]:
        for table in getattr(entry, "StringTable", []):
            info.update({k.decode(): v.decode() for k, v in table.entries.items()})
    header = pe.OPTIONAL_HEADER
    built = datetime.datetime.fromtimestamp(pe.FILE_HEADER.TimeDateStamp, datetime.timezone.utc).date().isoformat()
    build = (info["FileVersion"].split(" ")[0], built, f"{header.MajorLinkerVersion}.{header.MinorLinkerVersion}",
             header.SizeOfCode)
    exports = sorted(e.name.decode() for e in pe.DIRECTORY_ENTRY_EXPORT.symbols)
    imports = set()
    for module in pe.DIRECTORY_ENTRY_IMPORT:
        dll = module.dll.decode().upper().replace("MSMAPI32.DLL", "MAPI32.DLL")
        imports |= {f"{dll}!{i.name.decode() if i.name else i.ordinal}" for i in module.imports}
    mapi = sorted({m.dll.decode().upper() for m in pe.DIRECTORY_ENTRY_IMPORT} & {"MAPI32.DLL", "MSMAPI32.DLL"})
    strings = {s for s in STRINGS if s.encode("latin-1") in data or s.encode("utf-16-le") in data}
    code = next(section.get_data() for section in pe.sections if section.Name.rstrip(b"\0") == b".text")
    tags = {tag for tag in TAGS if struct.pack("<I", tag) in code}
    return build, exports, imports, mapi, strings, tags


def main():
    found = {v: describe(messaging.read(v, "MSPST32.DLL")) for v in VERSIONS}
    wrong = []
    for version in VERSIONS:
        build, exports, _, mapi, _, _ = found[version]
        print(f"Outlook {version}: MSPST32.DLL {build[0]}, linked {build[1]} with linker {build[2]}, "
              f"{build[3]:,} bytes of code, MAPI from {', '.join(mapi)}")
        if build != BUILDS[version]:
            wrong.append(f"Outlook {version}'s build is {build}, not {BUILDS[version]}")
        if exports != EXPORTS:
            wrong.append(f"Outlook {version} exports {exports}")
    for before, version in zip(VERSIONS, VERSIONS[1:]):
        added = found[version][2] - found[before][2]
        dropped = found[before][2] - found[version][2]
        print(f"Outlook {version}, compared with {before}:")
        print(f"  imports added: {', '.join(sorted(added))}")
        print(f"  imports dropped: {', '.join(sorted(dropped))}")
        print(f"  strings added: {', '.join(sorted(found[version][4] - found[before][4]))}")
        print(f"  strings dropped: {', '.join(sorted(found[before][4] - found[version][4]))}")
        print(f"  property tags added to the code: {', '.join(f'{t:08X}' for t in sorted(found[version][5] - found[before][5]))}")
        print(f"  property tags dropped: {', '.join(f'{t:08X}' for t in sorted(found[before][5] - found[version][5]))}")
        if (added, dropped) != IMPORTS[version]:
            wrong.append(f"Outlook {version}'s imports differ from what's expected")
    for string, versions in STRINGS.items():
        has = tuple(v for v in VERSIONS if string in found[v][4])
        if has != versions:
            wrong.append(f"{string!r} is in {has}, not {versions}")
    for tag, versions in TAGS.items():
        has = tuple(v for v in VERSIONS if tag in found[v][5])
        if has != versions:
            wrong.append(f"{tag:08X} is in the code of {has}, not {versions}")
    for line in wrong:
        print(line)
    print("Every difference is as expected." if not wrong else f"{len(wrong)} differences aren't as expected.")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
