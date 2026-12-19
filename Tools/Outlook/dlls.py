"""Checks what OutlookVersions.md says about the differences between Outlook 97's, 98's, 2000's, 2002's, 2003's, 2007's
and 2010's MSPST32.DLL as files: how each was built, the functions it exports and imports, and strings and property tags in
it.

    ../../../WindowsHarness/.venv/bin/python -I dlls.py

It prints each version's build, and for each later version the imports it adds and drops, and the strings and property
tags it adds and drops, of those listed in STRINGS and TAGS. It exits with 1 if any of these differs from what's below. The DLLs come from each
version's CD image, as WindowsHarness's messaging module finds and checks them, so it needs all seven images.
"""
import datetime
import os
import struct
import sys

HARNESS = os.environ.get("HARNESS", os.path.join(os.path.dirname(__file__), "..", "..", "..", "WindowsHarness"))
sys.path.insert(0, HARNESS)
import pefile  # noqa: E402
from windowsharness import messaging  # noqa: E402

VERSIONS = ("97", "98", "2000", "2002", "2003", "2007", "2010")

# Each version's file version, link date (the PE header's TimeDateStamp, UTC), linker version and SizeOfCode.
BUILDS = {
    "97": ("5.0.1457.3", "1997-02-20", "4.20", 522240),
    "98": ("5.5.2175.1", "1998-03-08", "5.0", 518144),
    "2000": ("5.5.2817.0", "1999-03-13", "5.0", 522752),
    "2002": ("10.0.2623", "2001-02-24", "6.20", 458752),
    "2003": ("11.0.5604", "2003-08-06", "7.10", 670208),
    "2007": ("12.0.4518.1014", "2006-10-27", "8.0", 1020416),
    "2010": ("14.0.4760.1000", "2010-03-23", "9.0", 1178112),
}

EXPORTS = ["ABProviderInit", "HrAddFavs", "MSProviderInit", "NDBGetFileInfo", "OSTServiceEntry", "PABServiceEntry",
           "PSTServiceEntry", "ScGetPABImporter"]
# What a version exports besides EXPORTS: Outlook 2002's DLL exports its entry point. Outlook 2003's exports its entry
# point under another name, the Unicode Personal Folders service's entry point, the service entry point for Outlook's
# cached Exchange mode (NSTServiceEntry), and two more functions for Outlook itself. Outlook 2007's adds a function
# that stops its search indexing, which Outlook 2010's drops.
EXPORTS_ADDED = {"2002": ["DLLEntryPoint"],
                 "2003": ["DllMain", "NSTServiceEntry", "OTONNotifyNewMail", "PSTCrashRecovery",
                          "PSTServiceEntry_Unicode"],
                 "2007": ["DllMain", "NSTServiceEntry", "OTONNotifyNewMail", "PSTCrashRecovery",
                          "PSTServiceEntry_Unicode", "ShutdownSearchIndexer"],
                 "2010": ["DllMain", "NSTServiceEntry", "OTONNotifyNewMail", "PSTCrashRecovery",
                          "PSTServiceEntry_Unicode"]}
# What a version doesn't export of EXPORTS. Outlook 2010 has no Personal Address Book, so its DLL drops the address
# book's service entry point and importer.
EXPORTS_DROPPED = {"2010": ["PABServiceEntry", "ScGetPABImporter"]}

# The imports each version adds and drops, compared with the version before. MAPI's functions are imported by ordinal,
# from MAPI32.DLL until Outlook 98, from MSMAPI32.DLL in Outlook 2000 to 2003 and from OLMAPI32.DLL from Outlook
# 2007; they're compared as if all three were MAPI32.DLL. Outlook 2007's and 2010's C run-time libraries, MSVCR80.DLL
# and MSVCR90.DLL, are compared as if they were MSVCRT.DLL.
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
    # Outlook 2007's MSPST32 has its own threads, critical sections and throttling, through OLMAPI32's thread and
    # throttle managers, where Outlook 2003's used MSMAPI32's critical sections (DDCS_*). It writes the event log,
    # asks the Service Control Manager about Windows Search, and waits for the user to be idle (GetLastInputInfo).
    # The C run-time library is Visual C++ 2005's, with its secure functions (*_s).
    "2007": ({"ADVAPI32.DLL!CloseServiceHandle", "ADVAPI32.DLL!ConvertSidToStringSidW",
              "ADVAPI32.DLL!DeregisterEventSource", "ADVAPI32.DLL!OpenSCManagerA", "ADVAPI32.DLL!OpenServiceW",
              "ADVAPI32.DLL!QueryServiceConfigW", "ADVAPI32.DLL!RegCreateKeyExW", "ADVAPI32.DLL!RegDeleteValueW",
              "ADVAPI32.DLL!RegSetValueExW", "ADVAPI32.DLL!RegisterEventSourceA", "ADVAPI32.DLL!ReportEventW",
              "KERNEL32.DLL!Beep", "KERNEL32.DLL!CompareStringW", "KERNEL32.DLL!CreateEventW",
              "KERNEL32.DLL!CreateFileMappingW", "KERNEL32.DLL!CreateMutexW", "KERNEL32.DLL!CreateProcessA",
              "KERNEL32.DLL!CreateThread", "KERNEL32.DLL!DebugBreak", "KERNEL32.DLL!DeleteCriticalSection",
              "KERNEL32.DLL!EnterCriticalSection", "KERNEL32.DLL!FileTimeToSystemTime",
              "KERNEL32.DLL!GetFileAttributesA", "KERNEL32.DLL!GetFileSize", "KERNEL32.DLL!GetLocalTime",
              "KERNEL32.DLL!GetModuleFileNameA", "KERNEL32.DLL!GetOverlappedResult", "KERNEL32.DLL!GetProcessHeap",
              "KERNEL32.DLL!GetProcessTimes", "KERNEL32.DLL!GetTempFileNameA", "KERNEL32.DLL!GetTempPathA",
              "KERNEL32.DLL!GetTempPathW", "KERNEL32.DLL!GlobalFlags", "KERNEL32.DLL!HeapAlloc",
              "KERNEL32.DLL!HeapFree", "KERNEL32.DLL!InitializeCriticalSection",
              "KERNEL32.DLL!InitializeCriticalSectionAndSpinCount", "KERNEL32.DLL!IsBadStringPtrW",
              "KERNEL32.DLL!IsDebuggerPresent", "KERNEL32.DLL!LeaveCriticalSection", "KERNEL32.DLL!MoveFileW",
              "KERNEL32.DLL!OpenThread", "KERNEL32.DLL!PulseEvent", "KERNEL32.DLL!ResetEvent",
              "KERNEL32.DLL!SetFileAttributesW", "KERNEL32.DLL!TryEnterCriticalSection", "KERNEL32.DLL!VirtualProtect",
              "KERNEL32.DLL!WaitForMultipleObjects", "KERNEL32.DLL!WaitForSingleObjectEx", "KERNEL32.DLL!lstrcmpW",
              "MAPI32.DLL!347", "MAPI32.DLL!CreateVirtualStream@4", "MAPI32.DLL!EnterThrottleSupplier@4",
              "MAPI32.DLL!EtwTraceErrorTag@8", "MAPI32.DLL!EtwTraceMessage", "MAPI32.DLL!FIsOutlookExe@0",
              "MAPI32.DLL!GetDefCachedModeDownloadDelegatePIM@4", "MAPI32.DLL!GetDefCachedModeDownloadPubFoldFavs@4",
              "MAPI32.DLL!GetDelegateCheckPrivateItemAccessInterval@4", "MAPI32.DLL!GetThrottleSupplier@4",
              "MAPI32.DLL!HrConvertString8ToUnicodeEx@32", "MAPI32.DLL!HrConvertUnicodeToString8Ex@32",
              "MAPI32.DLL!HrCopyUnicodeEx@28", "MAPI32.DLL!HrCreateNewWrappedObjectEx@48",
              "MAPI32.DLL!HrCreateShutdownObj@4", "MAPI32.DLL!HrCreateThrottleManager@12",
              "MAPI32.DLL!HrCreateThrottleMutex@16", "MAPI32.DLL!HrCreateThrottleQueue@16",
              "MAPI32.DLL!HrOlkCreateMsoCycleManager@4", "MAPI32.DLL!HrOpenOfflineObj@20",
              "MAPI32.DLL!HrRunFnOnThreadEx@24", "MAPI32.DLL!HrRunFnOnThreadWait@16", "MAPI32.DLL!HrVersionCompare@8",
              "MAPI32.DLL!LeaveThrottleSupplier@4", "MAPI32.DLL!MAPIReallocateBuffer@12",
              "MAPI32.DLL!REFTRACK_AddRefEx@16", "MAPI32.DLL!REFTRACK_CreateRefTrackRoot@8",
              "MAPI32.DLL!ReadRegDWordValueAndPolicy@24", "MAPI32.DLL!ShowCountedBucketedString@24",
              "MAPI32.DLL!UnwrapObjectAll@8", "MSVCRT.DLL!??2@YAPAXI@Z", "MSVCRT.DLL!??3@YAXPAX@Z",
              "MSVCRT.DLL!?_type_info_dtor_internal_method@type_info@@QAEXXZ", "MSVCRT.DLL!?terminate@@YAXXZ",
              "MSVCRT.DLL!__CppXcptFilter", "MSVCRT.DLL!__clean_type_info_names_internal", "MSVCRT.DLL!_amsg_exit",
              "MSVCRT.DLL!_crt_debugger_hook", "MSVCRT.DLL!_decode_pointer", "MSVCRT.DLL!_encode_pointer",
              "MSVCRT.DLL!_encoded_null", "MSVCRT.DLL!_except_handler4_common", "MSVCRT.DLL!_initterm_e",
              "MSVCRT.DLL!_lock", "MSVCRT.DLL!_malloc_crt", "MSVCRT.DLL!_strlwr_s", "MSVCRT.DLL!_unlock",
              "MSVCRT.DLL!_waccess", "MSVCRT.DLL!_wcslwr_s", "MSVCRT.DLL!_wfopen_s", "MSVCRT.DLL!_wstrdate_s",
              "MSVCRT.DLL!_wstrtime_s", "MSVCRT.DLL!exit", "MSVCRT.DLL!fclose", "MSVCRT.DLL!fopen_s",
              "MSVCRT.DLL!fwprintf", "MSVCRT.DLL!fwprintf_s", "MSVCRT.DLL!iswalnum", "MSVCRT.DLL!memcpy",
              "MSVCRT.DLL!memset", "MSVCRT.DLL!strncmp", "MSVCRT.DLL!strrchr", "MSVCRT.DLL!strstr",
              "MSVCRT.DLL!vsprintf_s", "MSVCRT.DLL!vswprintf_s", "MSVCRT.DLL!wcscpy_s", "MSVCRT.DLL!wcsncmp",
              "MSVCRT.DLL!wcstoul", "USER32.DLL!GetAsyncKeyState", "USER32.DLL!GetLastInputInfo",
              "USER32.DLL!MessageBoxA", "USER32.DLL!MsgWaitForMultipleObjects",
              "USER32.DLL!MsgWaitForMultipleObjectsEx"},
             {"KERNEL32.DLL!DeleteFileA", "KERNEL32.DLL!InterlockedDecrement", "KERNEL32.DLL!InterlockedIncrement",
              "MAPI32.DLL!62", "MAPI32.DLL!65", "MAPI32.DLL!68", "MAPI32.DLL!DDCS_Enter@4", "MAPI32.DLL!DDCS_Init@12",
              "MAPI32.DLL!DDCS_Leave@4", "MAPI32.DLL!DDCS_TryEnter@4", "MAPI32.DLL!DDCS_Uninit@4",
              "MAPI32.DLL!DDLUnwrapObject@8", "MAPI32.DLL!HrCreateNewWrappedObject@28",
              "MAPI32.DLL!HrCreateNewWrappedObjectEx@44", "MAPI32.DLL!HrCreateThreadManager@8",
              "MAPI32.DLL!HrRunFnOnThreadAsync@16", "MAPI32.DLL!REFTRACK_AddRef@8", "MAPI32.DLL!ShowBucketedString@8",
              "MSVCRT.DLL!_XcptFilter", "MSVCRT.DLL!_except_handler3", "MSVCRT.DLL!_wcslwr", "MSVCRT.DLL!wcscmp",
              "MSVCRT.DLL!wcslen", "OLE32.DLL!CoCreateGuid", "OLE32.DLL!CoCreateInstance",
              "OLE32.DLL!CreateStreamOnHGlobal"}),
    # Outlook 2010's MSPST32 logs through Event Tracing for Windows, computes hashes through CryptoAPI, and asks
    # whether it runs under WOW64 and on battery power. It runs its work on OLMAPI32's threads through new functions
    # that log each call (HrLogAndRunFnOnThread*), asks whether the client is starting, resuming or synchronizing, and
    # no longer calls MAPI's IME functions or opens files in the temporary folder. The C run-time library is Visual
    # C++ 2008's, with C++ exceptions, and the C++ library's std::string (MSVCP90.DLL).
    "2010": ({"ADVAPI32.DLL!CryptAcquireContextA", "ADVAPI32.DLL!CryptCreateHash", "ADVAPI32.DLL!CryptDestroyHash",
              "ADVAPI32.DLL!CryptGetHashParam", "ADVAPI32.DLL!CryptHashData", "ADVAPI32.DLL!CryptReleaseContext",
              "ADVAPI32.DLL!GetTraceEnableFlags", "ADVAPI32.DLL!GetTraceEnableLevel",
              "ADVAPI32.DLL!GetTraceLoggerHandle", "ADVAPI32.DLL!RegisterEventSourceW",
              "ADVAPI32.DLL!RegisterTraceGuidsA", "ADVAPI32.DLL!TraceEvent", "ADVAPI32.DLL!UnregisterTraceGuids",
              "GDI32.DLL!CreateFontIndirectW", "GDI32.DLL!DeleteObject", "GDI32.DLL!GetDeviceCaps",
              "GDI32.DLL!GetObjectW", "KERNEL32.DLL!GetModuleHandleExW", "KERNEL32.DLL!GetNativeSystemInfo",
              "KERNEL32.DLL!GetSystemInfo", "KERNEL32.DLL!GetSystemPowerStatus", "KERNEL32.DLL!IsWow64Process",
              "KERNEL32.DLL!OpenFileMappingW", "KERNEL32.DLL!QueueUserAPC", "KERNEL32.DLL!RtlCaptureStackBackTrace",
              "KERNEL32.DLL!SleepEx", "MAPI32.DLL!19", "MAPI32.DLL!349", "MAPI32.DLL!FClientIsBooting@0",
              "MAPI32.DLL!FClientIsDeepSyncing@0", "MAPI32.DLL!FClientIsResuming@0",
              "MAPI32.DLL!HrCreateNewWrappedObjectEx@52", "MAPI32.DLL!HrGetIMAPISession4@8",
              "MAPI32.DLL!HrLogAndRunFnOnThread@20", "MAPI32.DLL!HrLogAndRunFnOnThreadEx2@32",
              "MAPI32.DLL!HrLogAndRunFnOnThreadEx@24", "MAPI32.DLL!MAPIGetInitInfo@8", "MAPI32.DLL!MemGetMalloc@4",
              "MAPI32.DLL!REFTRACK_FCheckLeaks@8", "MAPI32.DLL!SyncEventOccurredEx@8",
              "MSVCP90.DLL!??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@ABV01@@Z",
              "MSVCP90.DLL!??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@PBD@Z",
              "MSVCP90.DLL!??1?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@XZ",
              "MSVCRT.DLL!??0exception@std@@QAE@ABQBD@Z", "MSVCRT.DLL!??0exception@std@@QAE@ABV01@@Z",
              "MSVCRT.DLL!??0exception@std@@QAE@XZ", "MSVCRT.DLL!??1exception@std@@UAE@XZ",
              "MSVCRT.DLL!??_U@YAPAXI@Z", "MSVCRT.DLL!??_V@YAXPAX@Z", "MSVCRT.DLL!?what@exception@std@@UBEPBDXZ",
              "MSVCRT.DLL!_CxxThrowException", "MSVCRT.DLL!__CxxFrameHandler3",
              "MSVCRT.DLL!_invalid_parameter_noinfo", "MSVCRT.DLL!_vsnwprintf_s", "MSVCRT.DLL!_wcsicmp",
              "MSVCRT.DLL!_wsplitpath_s", "MSVCRT.DLL!_wtoi", "MSVCRT.DLL!memmove_s", "MSVCRT.DLL!wcscat_s",
              "MSVCRT.DLL!wcsncpy_s", "USER32.DLL!CharUpperBuffW", "USER32.DLL!GetDC", "USER32.DLL!GetWindow",
              "USER32.DLL!ReleaseDC", "USER32.DLL!SendDlgItemMessageW"},
             {"KERNEL32.DLL!CreateFileMappingA", "KERNEL32.DLL!CreateMutexA", "KERNEL32.DLL!CreateProcessA",
              "KERNEL32.DLL!GetFileSize", "KERNEL32.DLL!GetPrivateProfileStringW", "KERNEL32.DLL!GetTempFileNameA",
              "KERNEL32.DLL!GetTempPathA", "KERNEL32.DLL!GetUserDefaultLangID", "KERNEL32.DLL!IsBadWritePtr",
              "MAPI32.DLL!52", "MAPI32.DLL!FDeinitIME@4", "MAPI32.DLL!FIMEMessage@20", "MAPI32.DLL!FInitIME@12",
              "MAPI32.DLL!FSetActiveIMEStatus@8", "MAPI32.DLL!HrCreateNewWrappedObjectEx@48",
              "MAPI32.DLL!HrOlkCreateMsoCycleManager@4", "MAPI32.DLL!HrRunFnOnThreadEx@24",
              "MAPI32.DLL!HrRunFnOnThreadWait@16", "MAPI32.DLL!HrVersionCompare@8", "MAPI32.DLL!NCheckIMEMessage@16",
              "MAPI32.DLL!SyncEventOccurred@4", "MSVCRT.DLL!fopen_s", "MSVCRT.DLL!fwprintf_s",
              "MSVCRT.DLL!vsprintf_s", "MSVCRT.DLL!wcscpy_s", "USER32.DLL!GetPropA",
              "USER32.DLL!MsgWaitForMultipleObjects", "USER32.DLL!WinHelpW"}),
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
    "GetUserDefaultStoragePath": ("2000", "2002", "2003", "2007"),
    "msmapi32.dll": ("2000", "2002", "2003"),
    "PSTDisconnectDelay": ("2000", "2002", "2003", "2007", "2010"),
    "Software\\Microsoft\\Office\\8.0\\Outlook\\PST": ("2000", "2002"),
    "Software\\Microsoft\\Office\\9.0\\Outlook\\PST": ("2000", "2002"),
    "&Allow upgrade to large tables.": ("98", "2000"),
    "Software\\Microsoft\\Office\\10.0\\Outlook\\PST": ("2002",),
    "Software\\Policies\\Microsoft\\Office\\10.0\\Outlook": ("2002",),
    "EnableUnicode": ("2002",),
    "ForcePSTPath": ("2002", "2003", "2007"),
    "WarnFileSize": ("2002", "2003", "2007", "2010"),
    "PSTNullFreeOnClose": ("2002", "2003", "2007", "2010"),
    "&Unicode": ("2002",),
    "Your Outlook Personal Folder File will be converted to a new format the next time you start Outlook.": ("2002",),
    "mso.dll": ("2002", "2003", "2007", "2010"),
    "Software\\Microsoft\\Office\\11.0\\Outlook\\PST": ("2003",),
    "Software\\Policies\\Microsoft\\Office\\11.0\\Outlook": ("2003",),
    "NewPSTFormat": ("2003", "2007", "2010"),
    "PSTDisconnectDisable": ("2003", "2007", "2010"),
    "MaxFileSize": ("2003", "2007", "2010"),
    "MaxLargeFileSize": ("2003", "2007", "2010"),
    "WarnLargeFileSize": ("2003", "2007", "2010"),
    "Software\\Microsoft\\Office\\12.0\\Outlook\\PST": ("2007",),
    "Software\\Policies\\Microsoft\\Office\\12.0\\Outlook": ("2007",),
    "olmapi32.dll": ("2007", "2010"),
    "Windows Search": ("2007", "2010"),
    "Software\\Microsoft\\Office\\14.0\\Outlook\\PST": ("2010",),
    "Software\\Policies\\Microsoft\\Office\\14.0\\Outlook": ("2010",),
    # Outlook 2010's MSPST32 rebuilds its search queue when it finds it out of step with what it has indexed, and lets
    # a policy allow PSTs to grow past their limit for signed programs.
    "PST_E_SGO_QUEUE_INCONSISTENT": ("2010",),
    "PSTDisableGrowAllowAuthenticodeOverrides": ("2010",),
}

# Property tags in the code (the .text section, as 4 little-endian bytes), and the versions that have them.
TAGS = {
    0x0E070002: ("97",),
    0x66120002: ("98", "2000", "2002", "2003", "2007", "2010"),
    0x661E000B: ("98", "2000"),
    0x661F0014: ("98", "2000", "2002", "2003", "2007", "2010"),
    0x66200003: ("98", "2000", "2002", "2003", "2007", "2010"),
    0x66250102: ("98", "2000", "2002", "2003", "2007", "2010"),
    0x7C040102: ("98", "2000", "2002", "2003", "2007", "2010"),
    0x66260102: ("2000", "2002", "2003", "2007", "2010"),
    0x7C070102: ("2000", "2002", "2003", "2007", "2010"),
    # PidTagStoreSupportMask, which Outlook 97 to 2000 have only outside their code.
    0x340D0003: ("2002", "2003", "2007", "2010"),
    # PidTagStoreUnicodeMask, PidTagPstLrNoRestrictions and PidTagPstConfigurationFlags.
    0x340F0003: ("2003", "2007", "2010"),
    0x6633000B: ("2003", "2007", "2010"),
    0x67700003: ("2003", "2007", "2010"),
    # PidTagPstHiddenCount, PidTagPstHiddenUnread and PidTagLatestPstEnsure, which Outlook 2007's MSPST32 writes and
    # hides.
    0x66350003: ("2007", "2010"),
    0x66360003: ("2007", "2010"),
    0x66FA0003: ("2007", "2010"),
}


# The DLLs whose imports are compared under another DLL's name (IMPORTS).
RENAMED = {"MSMAPI32.DLL": "MAPI32.DLL", "OLMAPI32.DLL": "MAPI32.DLL", "MSVCR80.DLL": "MSVCRT.DLL",
           "MSVCR90.DLL": "MSVCRT.DLL"}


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
        dll = RENAMED.get(module.dll.decode().upper(), module.dll.decode().upper())
        imports |= {f"{dll}!{i.name.decode() if i.name else i.ordinal}" for i in module.imports}
    mapi = sorted({m.dll.decode().upper() for m in pe.DIRECTORY_ENTRY_IMPORT} & {"MAPI32.DLL", "MSMAPI32.DLL",
                                                                                 "OLMAPI32.DLL"})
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
        expected = [e for e in EXPORTS if e not in EXPORTS_DROPPED.get(version, [])] + EXPORTS_ADDED.get(version, [])
        if exports != sorted(expected):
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
