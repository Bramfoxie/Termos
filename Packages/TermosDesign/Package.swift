// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosDesign",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosDesign", targets: ["TermosDesign"])
    ],
    targets: [
        .target(name: "TermosDesign")
    ],
    swiftLanguageModes: [.v6]
)
