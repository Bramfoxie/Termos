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
                .product(name: "TermosCore", package: "TermosKit"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/TermosTerminal"
        ),
        .target(
            name: "TermosTerminalSupport",
            dependencies: [
                "TermosTerminal",
                "TermosTerminalPTY",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/TermosTerminalSupport"
        ),
        .testTarget(
            name: "TermosTerminalTests",
            dependencies: ["TermosTerminal", "TermosTerminalSupport"],
            path: "Tests/TermosTerminalTests"
        ),
        .executableTarget(
            name: "terminal-benchmark",
            dependencies: [
                "TermosTerminal",
                "TermosTerminalSupport",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/terminal-benchmark"
        ),
    ],
    swiftLanguageModes: [.v6]
)
