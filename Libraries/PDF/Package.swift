// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PDF",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "PDF", targets: ["PDF"]),
        .library(name: "PDFCore", targets: ["PDFCore"]),
        .library(name: "PDFLabelCore", targets: ["PDFLabelCore"]),
        .library(name: "PDFCatalogCore", targets: ["PDFCatalogCore"])
    ],
    dependencies: [.package(path: "../GraphicsCore")],
    targets: [
        .target(name: "PDFLabelCore"),
        .target(name: "PDFCatalogCore", dependencies: ["PDFCore"]),
        .binaryTarget(
            name: "OpenSSL",
            url: "https://github.com/krzyzanowskim/OpenSSL/releases/download/4.1.1000/OpenSSL.xcframework.zip",
            checksum: "ddd170787481af63534baaef56ed26839eccbb022d1eb8580dd9d2847fc5fcec"
        ),
        .target(name: "PDFObjectStore", dependencies: ["OpenSSL"]),
        .target(name: "PDFCore", dependencies: [
            "PDFObjectStore", "PDFLabelCore", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ], resources: [.copy("CMaps"), .copy("OpenSSL-LICENSE.txt")]),
        .target(name: "PDF", dependencies: ["PDFLabelCore", "PDFCatalogCore", "PDFCore"]),
        .testTarget(name: "PDFTests", dependencies: ["PDF", "PDFCore"])
    ]
)
