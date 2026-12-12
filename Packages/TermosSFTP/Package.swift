// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosSFTP",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosSFTP", targets: ["TermosSFTP"])
    ],
    dependencies: [
        .package(path: "../TermosKit")
    ],
    targets: [
        .target(
            name: "TermosSFTP",
            dependencies: [.product(name: "TermosCore", package: "TermosKit")]
        ),
        .testTarget(
            name: "TermosSFTPTests",
            dependencies: [
                "TermosSFTP",
                .product(name: "TermosCore", package: "TermosKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
