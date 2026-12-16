import Foundation
import PstFuzzSupport

#if FUZZING
// Built with -sanitize=fuzzer and -DFUZZING: libFuzzer supplies main and calls these.

/// libFuzzer's own mutation, which the custom mutator calls on the bytes it chooses.
@_silgen_name("LLVMFuzzerMutate")
func LLVMFuzzerMutate(_ data: UnsafeMutablePointer<UInt8>, _ size: Int, _ maxSize: Int) -> Int

@_cdecl("LLVMFuzzerTestOneInput")
public func testOneInput(_ data: UnsafePointer<UInt8>, _ size: Int) -> CInt {
    PstFuzzer.read(Data(bytes: data, count: size))
    return 0
}

@_cdecl("LLVMFuzzerCustomMutator")
public func customMutator(_ data: UnsafeMutablePointer<UInt8>, _ size: Int, _ maxSize: Int, _ seed: UInt32) -> Int {
    return PstMutator(mutate: LLVMFuzzerMutate).mutate(data, size: size, maxSize: maxSize, seed: seed)
}

#else
// Built without libFuzzer: reads each file named on the command line as the fuzzer would, to rerun a crash.

@main
struct Replay {
    static func main() throws {
        for path in CommandLine.arguments.dropFirst() {
            print(path)
            PstFuzzer.read(try Data(contentsOf: URL(fileURLWithPath: path)))
        }
    }
}
#endif
