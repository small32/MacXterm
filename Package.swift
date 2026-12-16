// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RustXterm",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "RustXterm", targets: ["RustXterm"])
    ],
    targets: [
        .executableTarget(
            name: "RustXterm",
            path: "Sources/RustXterm",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "RustXtermTests",
            dependencies: ["RustXterm"],
            path: "Tests/RustXtermTests"
        )
    ]
)
