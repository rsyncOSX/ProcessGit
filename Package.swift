// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "ProcessGit",
    platforms: [.macOS(.v14)],
    products: [
        .library(
            name: "ProcessGit",
            targets: ["ProcessGit"]
        )
    ],
    targets: [
        .target(
            name: "ProcessGit"
        ),
        .testTarget(
            name: "ProcessGitTests",
            dependencies: ["ProcessGit"]
        )
    ]
)
