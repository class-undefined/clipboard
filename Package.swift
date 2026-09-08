// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Cliplet",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Cliplet", targets: ["Cliplet"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .executableTarget(name: "Cliplet", dependencies: ["CSQLite"], resources: [.copy("Resources/Copy.aiff")]),
        .testTarget(name: "ClipletTests", dependencies: ["Cliplet"])
    ]
)
