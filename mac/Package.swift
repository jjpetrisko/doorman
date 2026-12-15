// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Doorman",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Doorman", targets: ["Doorman"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0")
    ],
    targets: [
        .target(name: "DoormanCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(
            name: "Doorman", dependencies: ["DoormanCore", .product(name: "Sparkle", package: "Sparkle")]),
        .testTarget(name: "DoormanCoreTests", dependencies: ["DoormanCore"]),
    ]
)
