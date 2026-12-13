// swift-tools-version:5.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "PstReader",
    products: [
        .library(
            name: "PstReader",
            targets: ["PstReader"]),
        .executable(
            name: "pstinspect",
            targets: ["pstinspect"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hughbe/DataStream", from: "2.1.2"),
        .package(url: "https://github.com/hughbe/WindowsDataTypes", from: "1.1.0"),
        .package(name: "MAPI", url: "https://github.com/hughbe/SwiftMAPI", from: "2.2.0"),
        .package(url: "https://github.com/hughbe/CompressedRtf", from: "1.1.0"),
    ],
    targets: [
        .target(
            name: "CPstReader",
            linkerSettings: [.linkedLibrary("z")]),
        .target(
            name: "PstReader",
            dependencies: ["CPstReader", "CompressedRtf", "DataStream", "MAPI", "WindowsDataTypes"]),
        .target(
            name: "PstInspectCore",
            dependencies: ["PstReader", "MAPI", "WindowsDataTypes"]),
        .target(
            name: "pstinspect",
            dependencies: ["PstInspectCore"]),
        .testTarget(
            name: "PstReaderTests",
            dependencies: ["PstReader", "PstInspectCore", "DataStream", .product(name: "MAPITestSupport", package: "MAPI")],
            resources: [.process("Resources")]),
    ]
)
