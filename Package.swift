// swift-tools-version:5.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "PstReader",
    products: [
        .library(
            name: "PstReader",
            targets: ["PstReader"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hughbe/DataStream", from: "2.1.1"),
        .package(url: "https://github.com/hughbe/WindowsDataTypes", from: "1.1.0"),
        .package(name: "MAPI", url: "https://github.com/hughbe/SwiftMAPI", .branch("signed-integers")),
        .package(url: "https://github.com/hughbe/CompressedRtf", from: "1.1.0"),
    ],
    targets: [
        .target(
            name: "PstReader",
            dependencies: ["CompressedRtf", "DataStream", "MAPI", "WindowsDataTypes"]),
        .testTarget(
            name: "PstReaderTests",
            dependencies: ["PstReader", "DataStream", .product(name: "MAPITestSupport", package: "MAPI")],
            resources: [.process("Resources")]),
    ]
)
