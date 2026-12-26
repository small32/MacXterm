// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MacXterm",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacXterm", targets: ["MacXterm"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-ssh.git", from: "0.15.5"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "1.0.0"..<"6.0.0")
    ],
    targets: [
        .executableTarget(
            name: "MacXterm",
            dependencies: [
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto")
            ],
            path: "Sources/MacXterm",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "MacXtermTests",
            dependencies: [
                "MacXterm",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "Crypto", package: "swift-crypto")
            ],
            path: "Tests/MacXtermTests"
        )
    ]
)
