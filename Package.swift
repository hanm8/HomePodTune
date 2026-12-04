// swift-tools-version:5.9
// Copyright 2026 Han Ma
// SPDX-License-Identifier: MIT
import PackageDescription

let package = Package(
    name: "HomePodTune",
    platforms: [.macOS("14.2")],
    targets: [
        .target(name: "TuneCore"),
        .executableTarget(
            name: "HomePodTune",
            dependencies: ["TuneCore"],
            swiftSettings: [.unsafeFlags(["-parse-as-library"])]
        ),
        .testTarget(name: "TuneCoreTests", dependencies: ["TuneCore"]),
    ]
)
