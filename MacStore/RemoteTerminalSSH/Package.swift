// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "RemoteTerminalSSH",
    platforms: [.macOS(.v15)],
    products: [.library(name: "RemoteTerminalSSH", targets: ["RemoteTerminalSSH"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-ssh.git", exact: "0.15.2"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.101.3"),
    ],
    targets: [
        .target(
            name: "RemoteTerminalSSH",
            dependencies: [
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        .testTarget(
            name: "RemoteTerminalSSHTests",
            dependencies: [
                "RemoteTerminalSSH",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
    ]
)
