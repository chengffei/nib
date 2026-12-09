// swift-tools-version:6.0
import PackageDescription

// Nib's terminal: a trimmed fork of oesoll/GhosttyTerminal v0.2.3 (MIT), see README.md.
// The engine (libghostty) is the prebuilt GhosttyKit.xcframework from that project's release; SwiftPM downloads it, Zig is not needed.
let package = Package(
    name: "GhosttyTerminal",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "GhosttyTerminal", targets: ["GhosttyTerminal"]),
    ],
    targets: [
        .binaryTarget(
            name: "GhosttyKit",
            url: "https://github.com/oesoll/GhosttyTerminal/releases/download/v0.1.0/GhosttyKit.xcframework.zip",
            checksum: "ba68fdaa7ca90cf6ae212a8f73da473cd03504becfd6d7a93b70bfd94e8d291a"
        ),
        .target(
            name: "GhosttyTerminal",
            dependencies: ["GhosttyKit"],
            path: "Sources/GhosttyTerminal",
            exclude: ["LICENSE-ghostty"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("IOSurface"),
                .linkedFramework("Carbon"),
            ]
        ),
    ]
)
