// swift-tools-version:5.5
import PackageDescription

let package = Package(
    name: "pstbench",
    platforms: [.macOS(.v10_15)],
    dependencies: [
        .package(path: ".."),
        // As PstReader requires it.
        .package(name: "MAPI", url: "https://github.com/hughbe/SwiftMAPI", .branch("signed-integers")),
    ],
    targets: [
        .executableTarget(
            name: "pstbench",
            dependencies: [
                .product(name: "PstReader", package: "PstReader"),
                .product(name: "MAPI", package: "MAPI"),
            ]
        ),
    ]
)
