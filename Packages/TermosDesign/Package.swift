// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosDesign",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosDesign", targets: ["TermosDesign"]),
        .executable(name: "termos-design-gallery", targets: ["termos-design-gallery"]),
    ],
    targets: [
        .target(
            name: "TermosDesign",
            resources: [.copy("Resources/OSMarks-LICENSE.txt")]
        ),
        .target(
            name: "TermosDesignGallery",
            dependencies: ["TermosDesign"]
        ),
        .executableTarget(
            name: "termos-design-gallery",
            dependencies: ["TermosDesignGallery"]
        ),
        .testTarget(
            name: "TermosDesignTests",
            dependencies: ["TermosDesign", "TermosDesignGallery"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
