"""Checks what OutlookVersions.md says about the differences between Outlook 97's, 98's, 2000's, 2002's and 2003's
MSPST32.DLL as files: how each was built, the functions it exports and imports, and strings and property tags in it.

    ../../../WindowsHarness/.venv/bin/python -I dlls.py

It prints each version's build, and for each later version the imports it adds and drops, and the strings and property
tags it adds and drops, of those listed in STRINGS and TAGS. It exits with 1 if any of these differs from what's below. The DLLs come from each
version's CD image, as WindowsHarness's messaging module finds and checks them, so it needs all five images.
"""
import datetime
import os
import struct
import sys

HARNESS = os.environ.get("HARNESS", os.path.join(os.path.dirname(__file__), "..", "..", "..", "WindowsHarness"))
sys.path.insert(0, HARNESS)
import pefile  # noqa: E402
from windowsharness import messaging  # noqa: E402

VERSIONS = ("97", "98", "2000", "2002", "2003")

# Each version's file version, link date (the PE header's TimeDateStamp, UTC), linker version and SizeOfCode.
BUILDS = {
    "97": ("5.0.1457.3", "1997-02-20", "4.20", 522240),
    "98": ("5.5.2175.1", "1998-03-08", "5.0", 518144),
    "2000": ("5.5.2817.0", "1999-03-13", "5.0", 522752),
    "2002": ("10.0.2623", "2001-02-24", "6.20", 458752),
    "2003": ("11.0.5604", "2003-08-06", "7.10", 670208),
}

EXPORTS = ["ABProviderInit", "HrAddFavs", "MSProviderInit", "NDBGetFileInfo", "OSTServiceEntry", "PABServiceEntry",
           "PSTServiceEntry", "ScGetPABImporter"]
# What a version exports besides EXPORTS: Outlook 2002's DLL exports its entry point. Outlook 2003's exports its entry
# point under another name, the Unicode Personal Folders service's entry point, the service entry point for Outlook's
# cached Exchange mode (NSTServiceEntry), and two more functions for Outlook itself.
EXPORTS_ADDED = {"2002": ["DLLEntryPoint"],
                 "2003": ["DllMain", "NSTServiceEntry", "OTONNotifyNewMail", "PSTCrashRecovery",
                          "PSTServiceEntry_Unicode"]}

# The imports each version adds and drops, compared with the version before. MAPI's functions are imported by ordinal,
# from MAPI32.DLL until Outlook 98 and from MSMAPI32.DLL since; they're compared as if both were MAPI32.DLL.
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
    # GAPI32's string functions come from MSMAPI32.DLL, and so do RTF conversion and attachment tables.
    "2002": ({"ADVAPI32.DLL!RegOpenKeyExW", "ADVAPI32.DLL!RegQueryValueExW", "KERNEL32.DLL!CreateDirectoryA",
              "KERNEL32.DLL!ExpandEnvironmentStringsA", "KERNEL32.DLL!GetFileInformationByHandle",
              "KERNEL32.DLL!GetVersionExA", "KERNEL32.DLL!InterlockedExchange", "KERNEL32.DLL!LoadLibraryW",
              "KERNEL32.DLL!LocalAlloc", "KERNEL32.DLL!RaiseException", "KERNEL32.DLL!lstrcpynA", "MAPI32.DLL!183",
              "MAPI32.DLL!185", "MAPI32.DLL!62", "MAPI32.DLL!CbGSzLen@4", "MAPI32.DLL!DDLUnwrapObject@8",
              "MAPI32.DLL!FDeinitIME@4", "MAPI32.DLL!FGAlign@8", "MAPI32.DLL!FGLeadByte@4", "MAPI32.DLL!FIMEMessage@20",
              "MAPI32.DLL!FInitIME@12", "MAPI32.DLL!FSetActiveIMEStatus@8", "MAPI32.DLL!HrCreateNewWrappedObject@28",
              "MAPI32.DLL!HrCreateNewWrappedObjectEx@44", "MAPI32.DLL!HrRTFFromTextStream@20",
              "MAPI32.DLL!HrTextFromCompressedRTFStreamEx@24", "MAPI32.DLL!NCheckIMEMessage@16",
              "MAPI32.DLL!OlkURE_GetTextW@12", "MAPI32.DLL!OlkURE_SetTextW@8", "MAPI32.DLL!OlkURE_ThunkAndSetTextW@8",
              "MAPI32.DLL!ScGetAttachTable@16", "MAPI32.DLL!ScUpdateAttachTable@20", "MAPI32.DLL!ScUpdateRTFAux@8",
              "MAPI32.DLL!SzGFindCh@8", "MAPI32.DLL!SzGNext@4", "MAPI32.DLL!SzGPrev@8", "MAPI32.DLL!UlGCharType@4",
              "MSVCRT.DLL!memcmp", "MSVCRT.DLL!memcpy", "MSVCRT.DLL!memmove", "MSVCRT.DLL!memset", "MSVCRT.DLL!strcpy",
              "MSVCRT.DLL!strlen", "MSVCRT.DLL!strncpy", "MSVCRT.DLL!strrchr", "MSVCRT.DLL!wcslen",
              "USER32.DLL!GetSysColor"},
             {"ADVAPI32.DLL!RegCreateKeyExA", "GAPI32.DLL!CbGSzLen@4", "GAPI32.DLL!FDeinitIME@4",
              "GAPI32.DLL!FGAlign@8", "GAPI32.DLL!FGLeadByte@4", "GAPI32.DLL!FIMEMessage@20", "GAPI32.DLL!FInitIME@12",
              "GAPI32.DLL!FSetActiveIMEStatus@8", "GAPI32.DLL!NCheckIMEMessage@16", "GAPI32.DLL!SzGFindCh@8",
              "GAPI32.DLL!SzGNext@4", "GAPI32.DLL!SzGPrev@8", "GAPI32.DLL!UlGCharType@4", "KERNEL32.DLL!IsBadCodePtr",
              "KERNEL32.DLL!IsDBCSLeadByteEx", "KERNEL32.DLL!IsValidCodePage", "KERNEL32.DLL!lstrlenW"}),
    # Wide-character file and registry functions replace the ANSI ones, the C run-time library replaces the code's own
    # memory and string functions, and MSMAPI32's body conversion (Convert*) and critical sections (DDCS_*) are new.
    # TerminateProcess and UnhandledExceptionFilter come with the compiler's stack buffer checks.
    "2003": ({"ADVAPI32.DLL!RegEnumValueA", "ADVAPI32.DLL!RegEnumValueW", "ADVAPI32.DLL!RegQueryInfoKeyA",
              "KERNEL32.DLL!CreateDirectoryW", "KERNEL32.DLL!CreateEventA", "KERNEL32.DLL!CreateFileW",
              "KERNEL32.DLL!DeleteFileW", "KERNEL32.DLL!ExpandEnvironmentStringsW", "KERNEL32.DLL!FindFirstFileW",
              "KERNEL32.DLL!FormatMessageW", "KERNEL32.DLL!GetCurrentThreadId", "KERNEL32.DLL!GetDriveTypeW",
              "KERNEL32.DLL!GetFileAttributesW", "KERNEL32.DLL!GetFileSizeEx", "KERNEL32.DLL!GetFullPathNameW",
              "KERNEL32.DLL!GetModuleFileNameW", "KERNEL32.DLL!GetModuleHandleW",
              "KERNEL32.DLL!GetPrivateProfileStringW", "KERNEL32.DLL!GetSystemDirectoryW",
              "KERNEL32.DLL!GetSystemTimeAsFileTime", "KERNEL32.DLL!GetWindowsDirectoryW",
              "KERNEL32.DLL!InterlockedCompareExchange", "KERNEL32.DLL!InterlockedDecrement",
              "KERNEL32.DLL!InterlockedIncrement", "KERNEL32.DLL!IsBadCodePtr", "KERNEL32.DLL!LoadLibraryExW",
              "KERNEL32.DLL!OutputDebugStringA", "KERNEL32.DLL!QueryPerformanceCounter", "KERNEL32.DLL!SetEvent",
              "KERNEL32.DLL!SetLastError", "KERNEL32.DLL!SetUnhandledExceptionFilter", "KERNEL32.DLL!TerminateProcess",
              "KERNEL32.DLL!UnhandledExceptionFilter", "KERNEL32.DLL!lstrcmpiW", "KERNEL32.DLL!lstrlenW",
              "MAPI32.DLL!128", "MAPI32.DLL!164", "MAPI32.DLL!165", "MAPI32.DLL!174", "MAPI32.DLL!250",
              "MAPI32.DLL!259", "MAPI32.DLL!65", "MAPI32.DLL!68", "MAPI32.DLL!CbPhysicalMemory@0",
              "MAPI32.DLL!ConvertHtmlPT@28", "MAPI32.DLL!ConvertHtmlPTStream@28", "MAPI32.DLL!ConvertHtmlRTF@24",
              "MAPI32.DLL!ConvertHtmlToHtmlStream@16", "MAPI32.DLL!ConvertRTFPT@28", "MAPI32.DLL!ConvertRTFPTStream@28",
              "MAPI32.DLL!DDCS_Enter@4", "MAPI32.DLL!DDCS_Init@12", "MAPI32.DLL!DDCS_Leave@4",
              "MAPI32.DLL!DDCS_TryEnter@4", "MAPI32.DLL!DDCS_Uninit@4", "MAPI32.DLL!GetDefCachedMode@4",
              "MAPI32.DLL!HrConvertMAPIErrorEx@36", "MAPI32.DLL!HrConvertSPropValuesEx@64",
              "MAPI32.DLL!HrConvertStringEx@40", "MAPI32.DLL!HrCreateThreadManager@8", "MAPI32.DLL!HrDeleteOneProp@8",
              "MAPI32.DLL!HrGetEMSUnicodeMode@12", "MAPI32.DLL!HrRunFnOnThreadAsync@16", "MAPI32.DLL!REFTRACK_AddRef@8",
              "MAPI32.DLL!ShowBucketedString@8", "MAPI32.DLL!SyncEventOccurred@4", "MSVCRT.DLL!_XcptFilter",
              "MSVCRT.DLL!__dllonexit", "MSVCRT.DLL!_adjust_fdiv", "MSVCRT.DLL!_except_handler3",
              "MSVCRT.DLL!_initterm", "MSVCRT.DLL!_onexit", "MSVCRT.DLL!_strnicmp", "MSVCRT.DLL!_vsnprintf",
              "MSVCRT.DLL!_vsnwprintf", "MSVCRT.DLL!_wcslwr", "MSVCRT.DLL!_wcsnicmp", "MSVCRT.DLL!free",
              "MSVCRT.DLL!malloc", "MSVCRT.DLL!qsort", "MSVCRT.DLL!strchr", "MSVCRT.DLL!towlower", "MSVCRT.DLL!wcschr",
              "MSVCRT.DLL!wcscmp", "MSVCRT.DLL!wcsrchr", "OLE32.DLL!CoCreateGuid", "OLE32.DLL!CoCreateInstance",
              "OLE32.DLL!CreateStreamOnHGlobal", "USER32.DLL!CharNextW", "USER32.DLL!CreateDialogParamW",
              "USER32.DLL!DialogBoxParamW", "USER32.DLL!GetDlgItemTextW", "USER32.DLL!GetWindowTextW",
              "USER32.DLL!LoadStringW", "USER32.DLL!MessageBoxW", "USER32.DLL!SetDlgItemTextW",
              "USER32.DLL!SetWindowTextW", "USER32.DLL!WinHelpW"},
             {"ADVAPI32.DLL!InitializeSecurityDescriptor", "ADVAPI32.DLL!SetSecurityDescriptorDacl",
              "KERNEL32.DLL!CreateDirectoryA", "KERNEL32.DLL!CreateFileA", "KERNEL32.DLL!DeleteCriticalSection",
              "KERNEL32.DLL!EnterCriticalSection", "KERNEL32.DLL!ExpandEnvironmentStringsA",
              "KERNEL32.DLL!FindFirstFileA", "KERNEL32.DLL!FormatMessageA", "KERNEL32.DLL!GetDriveTypeA",
              "KERNEL32.DLL!GetFileAttributesA", "KERNEL32.DLL!GetModuleFileNameA",
              "KERNEL32.DLL!GetPrivateProfileStringA", "KERNEL32.DLL!GetSystemDirectoryA",
              "KERNEL32.DLL!GetWindowsDirectoryA", "KERNEL32.DLL!InitializeCriticalSection",
              "KERNEL32.DLL!IsBadHugeReadPtr", "KERNEL32.DLL!IsBadHugeWritePtr", "KERNEL32.DLL!LeaveCriticalSection",
              "KERNEL32.DLL!lstrcatA", "KERNEL32.DLL!lstrcpyA", "KERNEL32.DLL!lstrcpynA",
              "MAPI32.DLL!HrRTFFromTextStream@20", "MAPI32.DLL!HrTextFromCompressedRTFStreamEx@24",
              "MAPI32.DLL!OlkURE_ThunkAndSetTextW@8", "MAPI32.DLL!ScGetAttachTable@16",
              "MAPI32.DLL!ScUpdateAttachTable@20", "MAPI32.DLL!ScUpdateRTFAux@8", "MSVCRT.DLL!memcmp",
              "MSVCRT.DLL!memcpy", "MSVCRT.DLL!memset", "MSVCRT.DLL!strcpy", "MSVCRT.DLL!strlen", "MSVCRT.DLL!strncpy",
              "MSVCRT.DLL!strrchr", "USER32.DLL!CharNextA", "USER32.DLL!CreateDialogParamA",
              "USER32.DLL!DialogBoxParamA", "USER32.DLL!GetWindowTextA", "USER32.DLL!IsChild", "USER32.DLL!MessageBoxA",
              "USER32.DLL!SetWindowTextA", "USER32.DLL!WinHelpA", "USER32.DLL!wsprintfA"}),
}

# Strings, as ANSI or UTF-16 (resources), and the versions that have them.
STRINGS = {
    "Microsoft Exchange Offline Folders": ("97",),
    "exchange.ost": ("97",),
    "Microsoft Outlook Offline Folders": ("98", "2000", "2002"),
    "outlook.ost": ("98", "2000", "2002"),
    "EXCHMEM.DLL": ("98", "2000"),
    "USEMHEAPMGR": ("98", "2000"),
    "MHEAPDLLNAME32": ("98", "2000"),
    "NumberOfHeaps": ("98", "2000"),
    "Software\\Microsoft\\Windows Messaging Subsystem\\Applications": ("98", "2000"),
    "Application Data": ("98",),
    "Default User": ("98",),
    "\\fswiss\\fcharset%lu Cordia New;": ("98", "2000"),
    "\\fswiss\\fcharset%lu Arial;": ("97", "98", "2000"),
    "Ctl3dRegister": ("97", "98"),
    "ctl3d32": ("97", "98"),
    "GetUserDefaultStoragePath": ("2000", "2002", "2003"),
    "msmapi32.dll": ("2000", "2002", "2003"),
    "PSTDisconnectDelay": ("2000", "2002", "2003"),
    "Software\\Microsoft\\Office\\8.0\\Outlook\\PST": ("2000", "2002"),
    "Software\\Microsoft\\Office\\9.0\\Outlook\\PST": ("2000", "2002"),
    "&Allow upgrade to large tables.": ("98", "2000"),
    "Software\\Microsoft\\Office\\10.0\\Outlook\\PST": ("2002",),
    "Software\\Policies\\Microsoft\\Office\\10.0\\Outlook": ("2002",),
    "EnableUnicode": ("2002",),
    "ForcePSTPath": ("2002", "2003"),
    "WarnFileSize": ("2002", "2003"),
    "PSTNullFreeOnClose": ("2002", "2003"),
    "&Unicode": ("2002",),
    "Your Outlook Personal Folder File will be converted to a new format the next time you start Outlook.": ("2002",),
    "mso.dll": ("2002", "2003"),
    "Software\\Microsoft\\Office\\11.0\\Outlook\\PST": ("2003",),
    "Software\\Policies\\Microsoft\\Office\\11.0\\Outlook": ("2003",),
    "NewPSTFormat": ("2003",),
    "PSTDisconnectDisable": ("2003",),
    "MaxFileSize": ("2003",),
    "MaxLargeFileSize": ("2003",),
    "WarnLargeFileSize": ("2003",),
}

# Property tags in the code (the .text section, as 4 little-endian bytes), and the versions that have them.
TAGS = {
    0x0E070002: ("97",),
    0x66120002: ("98", "2000", "2002", "2003"),
    0x661E000B: ("98", "2000"),
    0x661F0014: ("98", "2000", "2002", "2003"),
    0x66200003: ("98", "2000", "2002", "2003"),
    0x66250102: ("98", "2000", "2002", "2003"),
    0x7C040102: ("98", "2000", "2002", "2003"),
    0x66260102: ("2000", "2002", "2003"),
    0x7C070102: ("2000", "2002", "2003"),
    # PidTagStoreSupportMask, which Outlook 97 to 2000 have only outside their code.
    0x340D0003: ("2002", "2003"),
    # PidTagStoreUnicodeMask, PidTagPstLrNoRestrictions and PidTagPstConfigurationFlags.
    0x340F0003: ("2003",),
    0x6633000B: ("2003",),
    0x67700003: ("2003",),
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
        if exports != sorted(EXPORTS + EXPORTS_ADDED.get(version, [])):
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
        if (added, dropped) != IMPORTS.get(version):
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
