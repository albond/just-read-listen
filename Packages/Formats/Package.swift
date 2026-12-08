// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Formats",
    platforms: [.iOS(.v26), .macOS(.v26), .tvOS(.v26), .visionOS(.v26), .watchOS(.v26)],
    products: [.library(name: "Formats", targets: ["Formats"])],
    dependencies: [.package(path: "../ReaderCore")],
    targets: [
        .target(name: "Formats", dependencies: ["ReaderCore"]),
    ]
)
