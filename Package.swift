// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "memwhere",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "memwhere", targets: ["memwhere"]),
        .library(name: "MemwhereCore", targets: ["MemwhereCore"]),
    ],
    targets: [
        .target(name: "MemwhereCore"),
        .executableTarget(name: "memwhere", dependencies: ["MemwhereCore"]),
        .executableTarget(name: "MemwhereApp", dependencies: ["MemwhereCore"]),
        .testTarget(name: "MemwhereCoreTests", dependencies: ["MemwhereCore"]),
    ]
)
