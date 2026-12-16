# Fuzzing PstReader

This package fuzzes PstReader with [libFuzzer](https://llvm.org/docs/LibFuzzer.html) and AddressSanitizer. Each input
is opened strictly and with `.recover`, and everything PstReader's public API can read is read: every folder,
message, recipient, attachment, embedded message and property value, the named property map, the node database's
pages and blocks, and the deleted items recovery finds. Then the input is checked with `FileCheck`. Errors are
expected. The fuzzer reports crashes, hangs, leaks and memory errors.

## The mutator

libFuzzer changes bytes anywhere in its input, and in a PST file almost any such change breaks a CRC, so PstReader
rejects the file before it reads the structure that changed. The custom mutator in
[PstMutator.swift](Sources/PstFuzzSupport/PstMutator.swift) reads the file's header and BTrees, picks one structure,
lets libFuzzer change only that structure's bytes, and then corrects the CRCs. The structure is one of these:

- a block's data, decoded first if the file is encrypted;
- one allocation of the heap a block holds, or the heap's page map;
- a BTree page's entries and counts;
- the header after its CRC;
- another block's data copied over a block.

One time in ten it changes bytes anywhere, as libFuzzer would, and corrects the CRCs only half of those times, so
damaged CRCs are fuzzed as well.

## Running it

libFuzzer needs a Swift that Xcode doesn't include. On Linux, Swift has it. On macOS, install a toolchain from
[swift.org](https://www.swift.org/install/macos/) and select it:

```bash
export TOOLCHAINS=$(plutil -extract CFBundleIdentifier raw ~/Library/Developer/Toolchains/swift-latest.xctoolchain/Info.plist)
```

Then run the fuzzer for ten minutes, with four fuzzers at once:

```bash
Fuzz/fuzz.sh -jobs=4 -workers=4 -max_total_time=600
```

The seeds are the sample files under 1 MB in `Tests/PstReaderTests/Resources`. The inputs the fuzzer finds are kept
in memory, because each is a whole PST file. An input that crashes, hangs or leaks is written to `Fuzz/artifacts`,
and the script then fails.

To read an input the way the fuzzer does, without libFuzzer, for example to debug a crash in Xcode:

```bash
swift run --package-path Fuzz PstReaderFuzz Fuzz/artifacts/crash-…
```

`swift test --package-path Fuzz` tests the mutator with Xcode's Swift: it checks that the CRCs it writes are the ones
Outlook writes, and that bytes it decodes and encodes again are unchanged.

## In CI

The [Fuzz workflow](../.github/workflows/fuzz.yml) runs on Linux for 5 minutes on each push and pull request, and for
an hour each night. If it fails, the inputs that failed are uploaded as the `fuzz-artifacts` artifact.
