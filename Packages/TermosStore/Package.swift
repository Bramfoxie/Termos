// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosStore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosStore", targets: ["TermosStore"])
    ],
    dependencies: [
        .package(path: "../TermosKit")
    ],
    targets: [
        .target(
            name: "TermosStore",
            dependencies: [.product(name: "TermosCore", package: "TermosKit")]
        ),
        .testTarget(
            name: "TermosStoreTests",
            dependencies: ["TermosStore"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
