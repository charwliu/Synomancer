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
        .target(name: "PDFCatalogCore"),
        .target(name: "PDFObjectStore"),
        .target(name: "PDFCore", dependencies: [
            "PDFObjectStore", "PDFCatalogCore", "PDFLabelCore", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ], resources: [.copy("CMaps")]),
        .target(name: "PDF", dependencies: ["PDFLabelCore", "PDFCatalogCore"]),
        .testTarget(name: "PDFTests", dependencies: ["PDF"])
    ]
)
