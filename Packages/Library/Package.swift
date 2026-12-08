// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Library",
    platforms: [.iOS(.v26), .macOS(.v26), .tvOS(.v26), .visionOS(.v26), .watchOS(.v26)],
    products: [
        // `FolderImport` and `LivingShelf` ride in the same product, so the app needs no new package link; each is its
        // own module and nothing of them runs until it is asked for.
        .library(name: "Library", targets: ["Library", "FolderImport", "LivingShelf"]),
    ],
    dependencies: [.package(path: "../ReaderCore"), .package(path: "../Formats")],
    targets: [
        .target(name: "Library", dependencies: ["ReaderCore", "Formats"]),
        /// "Import from a folder": a copy of this app's sync folder, or a library archive, merged into the library.
        .target(name: "FolderImport", dependencies: ["Library", "ReaderCore", "Formats"]),
        /// The letters that come out of the books on an idle shelf: activities, steering and the rules for when
        /// they play. Pure logic; the app draws it.
        .target(name: "LivingShelf"),
    ]
)
