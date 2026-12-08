// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "WatchLink",
    platforms: [.iOS(.v26), .macOS(.v26), .tvOS(.v26), .visionOS(.v26), .watchOS(.v26)],
    products: [.library(name: "WatchLink", targets: ["WatchLink"])],
    targets: [
        .target(name: "WatchLink"),
    ]
)
