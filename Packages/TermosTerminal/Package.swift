// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosTerminal",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosTerminal", targets: ["TermosTerminal"])
    ],
    dependencies: [
        .package(path: "../TermosKit"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6"),
    ],
    targets: [
        .target(
            name: "TermosTerminalPTY",
            path: "Sources/TermosTerminalPTY",
            publicHeadersPath: "include"
        ),
        .target(
            name: "TermosTerminal",
            dependencies: [
                "TermosTerminalPTY",
                .product(name: "TermosCore", package: "TermosKit"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/TermosTerminal"
        ),
        .testTarget(
            name: "TermosTerminalTests",
            dependencies: ["TermosTerminal"],
            path: "Tests/TermosTerminalTests"
        ),
        .executableTarget(
            name: "terminal-benchmark",
            dependencies: [
                "TermosTerminal",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/terminal-benchmark"
        ),
    ],
    swiftLanguageModes: [.v6]
)
