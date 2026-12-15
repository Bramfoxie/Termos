// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosRoutes",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "termos-route-helper", targets: ["termos-route-helper"]),
    ],
    targets: [
        .target(name: "CTermosRouteTable", path: "Sources/CTermosRouteTable", publicHeadersPath: "include"),
        .target(name: "TermosRouteCore", dependencies: ["CTermosRouteTable"]),
        .target(name: "TermosRouteHelperKit", dependencies: ["TermosRouteCore"]),
        .executableTarget(name: "termos-route-helper", dependencies: ["TermosRouteHelperKit"]),
        // A route table in memory and an unprivileged helper on top of it. Only tests use them.
        .target(name: "RouteHelperTesting", dependencies: ["TermosRouteHelperKit"]),
        .executableTarget(name: "RouteHelperFake", dependencies: ["RouteHelperTesting"]),
        .testTarget(
            name: "TermosRoutesTests",
            dependencies: [
                "TermosRouteCore", "TermosRouteHelperKit", "RouteHelperTesting",
                "RouteHelperFake", "termos-route-helper",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
