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
        .package(path: "../TermosBackup"),
        .package(path: "../TermosDesign"),
        .package(path: "../TermosSSH"),
        .package(path: "../TermosTerminal"),
        .package(path: "../TermosSession"),
        .package(path: "../TermosSFTP"),
        .package(path: "../TermosAI"),
        .package(path: "../TermosRoutes"),
    ],
    targets: [
        .target(
            name: "TermosApp",
            dependencies: [
                .product(name: "TermosCore", package: "TermosKit"),
                .product(name: "TermosStore", package: "TermosStore"),
                .product(name: "TermosBackup", package: "TermosBackup"),
                .product(name: "TermosDesign", package: "TermosDesign"),
                .product(name: "TermosSSH", package: "TermosSSH"),
                .product(name: "TermosTerminal", package: "TermosTerminal"),
                .product(name: "TermosSession", package: "TermosSession"),
                .product(name: "TermosSFTP", package: "TermosSFTP"),
                .product(name: "TermosAI", package: "TermosAI"),
                .product(name: "TermosRoutes", package: "TermosRoutes"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "TermosAppTests",
            dependencies: [
                "TermosApp",
                .product(name: "TermosBackup", package: "TermosBackup"),
                .product(name: "TermosSSH", package: "TermosSSH"),
                .product(name: "TermosSession", package: "TermosSession"),
                .product(name: "TermosTerminal", package: "TermosTerminal"),
                .product(name: "TermosAI", package: "TermosAI"),
                .product(name: "TermosSFTP", package: "TermosSFTP"),
                .product(name: "TermosRoutes", package: "TermosRoutes"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
