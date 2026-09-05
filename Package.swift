// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Cliplet",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Cliplet", targets: ["Cliplet"])],
    targets: [
        .executableTarget(name: "Cliplet"),
        .testTarget(name: "ClipletTests", dependencies: ["Cliplet"])
    ]
)
