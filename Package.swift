// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MacXterm",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacXterm", targets: ["MacXterm"])
    ],
    targets: [
        .executableTarget(
            name: "MacXterm",
            path: "Sources/MacXterm",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "MacXtermTests",
            dependencies: ["MacXterm"],
            path: "Tests/MacXtermTests"
        )
    ]
)
