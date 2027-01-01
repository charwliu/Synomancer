// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SQRL",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SQRL", targets: ["SQRL"])
    ],
    dependencies: [.package(path: "../OpenSSLSupport")],
    targets: [
        .target(
            name: "SQRL",
            dependencies: [.product(name: "OpenSSL", package: "OpenSSLSupport")],
            resources: [.copy("OpenSSL-LICENSE.txt")]
        ),
        .testTarget(name: "SQRLTests", dependencies: ["SQRL"])
    ]
)
