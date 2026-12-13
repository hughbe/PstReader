// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "pstbench",
    platforms: [.macOS(.v10_15)],
    dependencies: [
        .package(path: ".."),
        // As PstReader requires it.
        .package(url: "https://github.com/hughbe/SwiftMAPI", branch: "best-body"),
    ],
    targets: [
        .executableTarget(
            name: "pstbench",
            dependencies: [
                .product(name: "PstReader", package: "PstReader"),
                .product(name: "MAPI", package: "SwiftMAPI"),
            ]
        ),
    ],
    // A single-threaded tool whose fuzzer keeps global state for its signal handlers. Swift 5 mode also checks that
    // PstReader builds for code that hasn't moved to Swift 6.
    swiftLanguageModes: [.v5]
)
