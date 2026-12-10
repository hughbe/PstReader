# PstReader

Swift library for reading ANSI and Unicode Outlook Personal Folders files. The format reference is [MS-PST revision 11.2](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-pst/141923d5-15ab-4ef1-a524-6dce75aae546), published on 18 February 2025.

The reader also handles the 4 KiB-page Unicode OST layout (`wVer == 36`). It reports `PstReadError.unsupportedWindowsInformationProtection` when the header declares Windows Information Protection encryption (`bCryptMethod == 0x10`). Version 37 files with a supported encoding method follow the Unicode PST path.

## Example Usage

Add the following line to your project's SwiftPM dependencies:
```swift
.package(url: "https://github.com/hughbe/PstReader", from: "1.0.0"),
```

```swift
import Foundation
import PstReader

let file = try PstFile(contentsOf: URL(fileURLWithPath: "<path-to-file>.pst"))
if let rootFolder = file.rootFolder {
    print(rootFolder)
}
```


## Resources

- [https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h](https://github.com/JasonSchlauch/mfcmapi/blob/master/Guids.h)
