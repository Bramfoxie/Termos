// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosCore", targets: ["TermosCore"])
    ],
    targets: [
        .target(name: "TermosCore"),
        .testTarget(
            name: "TermosCoreTests",
            dependencies: ["TermosCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
