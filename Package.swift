// swift-tools-version: 6.0
// ============================================================================
//  Title        : Package manifest
//  File         : Package.swift
//  Description  : SwiftPM manifest for the NoSleep executable and its tests
//  Author       : Sergio Farfan <sergio.farfan@gmail.com>
//  Version      : 1.2.0
//  Created      : 2026-03-02
//  Updated      : 2026-12-04
//  License      : GPL-3.0-or-later (see LICENSE)
//  Repository   : https://github.com/sergio-farfan/nosleep
//  Runtime      : Swift
// ============================================================================

import PackageDescription

let package = Package(
    name: "NoSleep",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "NoSleep",
            path: "Sources/NoSleep"
        ),
        .testTarget(
            name: "NoSleepTests",
            dependencies: ["NoSleep"],
            path: "Tests/NoSleepTests"
        )
    ]
)
