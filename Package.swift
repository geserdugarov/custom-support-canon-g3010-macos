// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "G3010",
    platforms: [.macOS(.v11)],
    products: [
        .executable(name: "g3010", targets: ["g3010"]),
        .executable(name: "G3010App", targets: ["G3010App"]),
    ],
    targets: [
        .target(name: "G3010Kit"),
        .executableTarget(name: "g3010", dependencies: ["G3010Kit"]),
        .executableTarget(name: "G3010App", dependencies: ["G3010Kit"]),
        .testTarget(name: "G3010KitTests", dependencies: ["G3010Kit"]),
    ]
)
