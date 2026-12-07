// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RexGlance",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "GlanceCore", targets: ["GlanceCore"]),
        .library(name: "RemoteTransport", targets: ["RemoteTransport"]),
        .library(name: "HUDUI", targets: ["HUDUI"]),
        .library(name: "AppCore", targets: ["AppCore"]),
        .executable(name: "RexGlanceApp", targets: ["RexGlanceApp"]),
        .executable(name: "glance", targets: ["glance"]),
    ],
    dependencies: [
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter", from: "0.9.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-json", from: "0.24.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", from: "0.23.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", from: "0.23.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", from: "0.23.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-bash", from: "0.23.0"),
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", branch: "with-generated-files"),
    ],
    targets: [
        .target(
            name: "GlanceCore",
            dependencies: []
        ),
        .target(
            name: "RemoteTransport",
            dependencies: ["GlanceCore"]
        ),
        .target(
            name: "HUDUI",
            dependencies: [
                "GlanceCore",
                .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
                .product(name: "TreeSitterJSON", package: "tree-sitter-json"),
                .product(name: "TreeSitterGo", package: "tree-sitter-go"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
                .product(name: "TreeSitterBash", package: "tree-sitter-bash"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
            ]
        ),
        .target(
            name: "AppCore",
            dependencies: [
                "GlanceCore",
                "RemoteTransport",
                "HUDUI",
            ]
        ),
        .executableTarget(
            name: "RexGlanceApp",
            dependencies: [
                "GlanceCore",
                "RemoteTransport",
                "HUDUI",
                "AppCore",
            ]
        ),
        .executableTarget(
            name: "glance",
            dependencies: [
                "GlanceCore",
                "AppCore",
            ]
        ),
        .executableTarget(
            name: "GlanceTests",
            dependencies: [
                "GlanceCore",
                "RemoteTransport",
                "HUDUI",
                "AppCore",
            ],
            path: "Tests/GlanceTests"
        ),
    ]
)
