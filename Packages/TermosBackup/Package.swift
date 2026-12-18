// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermosBackup",
    platforms: [.macOS(.v26)],
    products: [.library(name: "TermosBackup", targets: ["TermosBackup"])],
    dependencies: [.package(path: "../TermosStore")],
    targets: [
        .target(name: "TermosBackup", dependencies: ["TermosStore"]),
        .testTarget(name: "TermosBackupTests", dependencies: ["TermosBackup", "TermosStore"])
    ],
    swiftLanguageModes: [.v6]
)
