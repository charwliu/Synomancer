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
        // The standalone system comparison runners compile the old view adapters directly.
        .target(name: "PDF", dependencies: ["PDFLabelCore", "PDFCatalogCore"],
                exclude: ["PDFKitLayout.swift", "PDFPageBuffer.swift", "PDFTaggedSelection.swift"]),
        .testTarget(name: "PDFTests", dependencies: ["PDF"])
    ]
)
