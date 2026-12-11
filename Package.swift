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
        .package(url: "https://github.com/hughbe/DataStream", from: "2.0.0"),
        .package(url: "https://github.com/hughbe/WindowsDataTypes", from: "1.0.0"),
        .package(name: "MAPI", url: "https://github.com/hughbe/SwiftMAPI", from: "1.3.1"),
        .package(url: "https://github.com/hughbe/CompressedRtf", from: "1.1.0"),
        //.package(name: "MAPI", path: "../SwiftMAPI"),
    ],
    targets: [
        .target(
            name: "PstReader",
            dependencies: ["CompressedRtf", "DataStream", "MAPI", "WindowsDataTypes"]),
        .testTarget(
            name: "PstReaderTests",
            dependencies: ["PstReader", "DataStream"],
            resources: [.process("Resources")]),
    ]
)
