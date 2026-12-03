// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GroqDictateCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "GroqDictateCore", targets: ["GroqDictateCore"]),
    ],
    targets: [
        .target(
            name: "GroqDictateCore",
            resources: [
                .copy("Resources/silero-vad.mlmodelc"),
                .copy("Resources/silero-vad-LICENSE"),
            ]
        ),
        .testTarget(
            name: "GroqDictateCoreTests",
            dependencies: ["GroqDictateCore"]
        ),
    ]
)
