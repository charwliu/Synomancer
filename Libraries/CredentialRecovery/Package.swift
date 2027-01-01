// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CredentialRecovery",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "CredentialRecovery", targets: ["CredentialRecovery"])
    ],
    dependencies: [.package(path: "../SQRL")],
    targets: [
        .target(
            name: "CredentialRecovery",
            dependencies: [.product(name: "SQRL", package: "SQRL")],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "CredentialRecoveryTests", dependencies: ["CredentialRecovery"])
    ]
)
