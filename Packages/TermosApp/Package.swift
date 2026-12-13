// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosApp",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosApp", targets: ["TermosApp"])
    ],
    dependencies: [
        .package(path: "../TermosKit"),
        .package(path: "../TermosStore"),
        .package(path: "../TermosDesign"),
    ],
    targets: [
        .target(
            name: "TermosApp",
            dependencies: [
                .product(name: "TermosCore", package: "TermosKit"),
                .product(name: "TermosStore", package: "TermosStore"),
                .product(name: "TermosDesign", package: "TermosDesign"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "TermosAppTests",
            dependencies: ["TermosApp"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
