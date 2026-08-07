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
        // A tiny stdio facade.  It owns no state or permissions: all calls
        // are delegated to PaintADE's already capability-gated bridge.
        .executableTarget(
            name: "PaintADEMCP",
            path: "Sources/PaintADEMCP"
        ),
        .testTarget(
            name: "PaintADETests",
            dependencies: ["PaintADE"],
            path: "Tests/PaintADETests"
        )
    ]
)
