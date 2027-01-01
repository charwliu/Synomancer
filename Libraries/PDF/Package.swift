// swift-tools-version: 6.1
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
    dependencies: [
        .package(path: "../GraphicsCore", traits: []),
        .package(path: "../OpenSSLSupport")
    ],
    targets: [
        .target(name: "PDFLabelCore"),
        .target(name: "PDFCatalogCore", dependencies: ["PDFCore"]),
        .target(name: "PDFObjectStore", dependencies: [.product(name: "OpenSSL", package: "OpenSSLSupport")]),
        .target(name: "PDFCore", dependencies: [
            "PDFObjectStore", "PDFLabelCore", "GraphicsCore",
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ], resources: [.copy("CMaps"), .copy("OpenSSL-LICENSE.txt")]),
        .target(name: "PDF", dependencies: ["PDFLabelCore", "PDFCatalogCore", "PDFCore", "GraphicsCore"]),
        .testTarget(name: "PDFTests", dependencies: ["PDF", "PDFCore", "GraphicsCore"])
    ]
)
