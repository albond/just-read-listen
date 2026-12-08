// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LocalSpeech",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "LocalSpeech", targets: ["LocalSpeech"])],
    dependencies: [
        .package(url: "https://github.com/k2-fsa/sherpa-onnx", exact: "2.0.3"),
        .package(path: "../Voices"),
    ],
    targets: [
        .target(
            name: "LocalSpeech",
            dependencies: [
                .product(name: "sherpa-onnx", package: "sherpa-onnx"),
                .product(name: "Voices", package: "Voices"),
            ]
        ),
    ]
)
