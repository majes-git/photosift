// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Photosift",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "FotoKern", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "FotoApp", dependencies: ["FotoKern"]),
        .testTarget(name: "FotoKernTests", dependencies: ["FotoKern"]),
    ],
    swiftLanguageModes: [.v5]
)
