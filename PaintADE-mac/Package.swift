// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PaintADE",
    platforms: [
        .macOS(.v13)
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.0.0")
    ],
    targets: [
        .executableTarget(
            name: "PaintADE",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            path: "Sources/PaintADE"
        ),
        /// Stdio MCP façade for provider CLIs. It deliberately delegates
        /// every state change to the already hardened `paintade` bridge
        /// client; it never becomes a second source of authority.
        .executableTarget(
            name: "PaintADEMCP",
            path: "Sources/PaintADEMCP"
        )
    ]
)
