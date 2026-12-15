// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosRoutes",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TermosRoutes", targets: ["TermosRoutes"]),
        .executable(name: "termos-route-helper", targets: ["termos-route-helper"]),
    ],
    targets: [
        .target(name: "CTermosRouteTable", path: "Sources/CTermosRouteTable", publicHeadersPath: "include"),
        .target(
            name: "CTermosRouteAuth",
            path: "Sources/CTermosRouteAuth",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("Security")]
        ),
        .target(name: "TermosRouteCore", dependencies: ["CTermosRouteTable"]),
        .target(name: "TermosRouteHelperKit", dependencies: ["TermosRouteCore"]),
        .executableTarget(name: "termos-route-helper", dependencies: ["TermosRouteHelperKit"]),
        // A route table in memory and an unprivileged helper on top of it. Only tests use them.
        .target(name: "RouteHelperTesting", dependencies: ["TermosRouteHelperKit"]),
        .executableTarget(name: "RouteHelperFake", dependencies: ["RouteHelperTesting"]),
        .target(
            name: "TermosRoutes",
            dependencies: ["TermosRouteCore", "CTermosRouteAuth"],
            linkerSettings: [.linkedFramework("SystemConfiguration")]
        ),
        .testTarget(
            name: "TermosRoutesTests",
            dependencies: [
                "TermosRoutes", "TermosRouteCore", "TermosRouteHelperKit", "RouteHelperTesting",
                "RouteHelperFake", "termos-route-helper",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
