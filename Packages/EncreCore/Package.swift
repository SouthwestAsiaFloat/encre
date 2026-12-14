// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EncreCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "EncreCore", targets: ["EncreCore"])],
    targets: [
        .target(name: "EncreCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "EncreCoreTests", dependencies: ["EncreCore"])
    ]
)
