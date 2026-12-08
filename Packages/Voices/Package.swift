// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Voices",
    platforms: [.iOS(.v26), .macOS(.v26), .tvOS(.v26), .visionOS(.v26)],
    products: [.library(name: "Voices", targets: ["Voices"])],
    targets: [
        .target(name: "Voices"),
    ]
)
