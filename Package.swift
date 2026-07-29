// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PromptConverter",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "PromptConverter", targets: ["PromptConverter"])
    ],
    targets: [
        .executableTarget(
            name: "PromptConverter",
            path: "Sources/PromptConverter"
        ),
        .testTarget(
            name: "PromptConverterTests",
            dependencies: ["PromptConverter"],
            path: "Tests/PromptConverterTests"
        )
    ]
)
