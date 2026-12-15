// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosSession",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosSession", targets: ["TermosSession"])
    ],
    dependencies: [
        .package(path: "../TermosKit"),
        .package(path: "../TermosSFTP"),
        .package(path: "../TermosSSH"),
        .package(path: "../TermosStore"),
        .package(path: "../TermosTerminal"),
    ],
    targets: [
        .target(
            name: "TermosSession",
            dependencies: [
                .product(name: "TermosCore", package: "TermosKit"),
                .product(name: "TermosSFTP", package: "TermosSFTP"),
                .product(name: "TermosSSH", package: "TermosSSH"),
                .product(name: "TermosStore", package: "TermosStore"),
                .product(name: "TermosTerminal", package: "TermosTerminal"),
            ]
        ),
        .testTarget(
            name: "TermosSessionTests",
            dependencies: [
                "TermosSession",
                .product(name: "TermosTerminal", package: "TermosTerminal"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
