// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosAI",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosAI", targets: ["TermosAI"])
    ],
    targets: [
        .target(name: "TermosAI"),
        .testTarget(
            name: "TermosAITests",
            dependencies: ["TermosAI"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
