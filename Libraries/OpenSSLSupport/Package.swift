// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenSSLSupport",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "OpenSSL", targets: ["OpenSSL"])
    ],
    targets: [
        .binaryTarget(
            name: "OpenSSL",
            url: "https://github.com/krzyzanowskim/OpenSSL/releases/download/4.1.1000/OpenSSL.xcframework.zip",
            checksum: "ddd170787481af63534baaef56ed26839eccbb022d1eb8580dd9d2847fc5fcec"
        )
    ]
)
