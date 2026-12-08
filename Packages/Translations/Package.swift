// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Translations",
    platforms: [.iOS(.v26), .macOS(.v26), .tvOS(.v26), .visionOS(.v26), .watchOS(.v26)],
    products: [.library(name: "Translations", targets: ["Translations"])],
    targets: [
        .target(name: "Translations"),
    ]
)
