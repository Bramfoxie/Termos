// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosSSH",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosSSH", targets: ["TermosSSH"]),
        .executable(name: "termos-askpass", targets: ["TermosAskPass"]),
    ],
    dependencies: [
        .package(path: "../TermosKit")
    ],
    targets: [
        .target(name: "TermosPTY", path: "Sources/TermosPTY"),
        .target(
            name: "TermosSSH",
            dependencies: [
                "TermosPTY",
                .product(name: "TermosCore", package: "TermosKit"),
            ],
            path: "Sources/TermosSSH"
        ),
        .executableTarget(name: "TermosAskPass", dependencies: ["TermosPTY"], path: "Sources/TermosAskPass"),
        .executableTarget(name: "TermosSSHProbe", dependencies: ["TermosSSH"], path: "Tests/Probe"),
        .testTarget(
            name: "TermosSSHTests",
            dependencies: [
                "TermosSSH",
                .product(name: "TermosCore", package: "TermosKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
