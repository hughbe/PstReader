// swift-tools-version:6.0

import PackageDescription

// The fuzzer needs a Swift with libFuzzer, which Xcode's doesn't have: Swift on Linux, or a swift.org toolchain
// on macOS. See README.md.
let package = Package(
    name: "PstReaderFuzz",
    dependencies: [
        .package(name: "PstReader", path: ".."),
        .package(url: "https://github.com/hughbe/SwiftMAPI", from: "2.5.0"),
    ],
    targets: [
        // What the fuzzer does with an input, and how it changes one. Built without libFuzzer so it can be tested.
        .target(
            name: "PstFuzzSupport",
            dependencies: [
                .product(name: "PstReader", package: "PstReader"),
                .product(name: "MAPI", package: "SwiftMAPI"),
            ]),
        // The libFuzzer entry points. Build with -sanitize=fuzzer.
        .executableTarget(
            name: "PstReaderFuzz",
            dependencies: ["PstFuzzSupport"]),
        .testTarget(
            name: "PstFuzzSupportTests",
            dependencies: ["PstFuzzSupport", .product(name: "PstReader", package: "PstReader")]),
    ],
    swiftLanguageModes: [.v6]
)
