// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReaderCore",
    platforms: [.iOS(.v26), .macOS(.v26), .tvOS(.v26), .visionOS(.v26), .watchOS(.v26)],
    products: [
        .library(name: "ReaderCore", targets: ["ReaderCore"]),
        .library(name: "ReaderLayout", targets: ["ReaderLayout"]),
    ],
    targets: [
        .target(name: "ReaderCore"),
        // How the text of a chapter is set: fonts, lines, pages, and the exact place kept across every new layout.
        .target(name: "ReaderLayout", dependencies: ["ReaderCore"]),
    ]
)
