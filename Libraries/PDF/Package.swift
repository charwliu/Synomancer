// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PDF",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "PDF", targets: ["PDF"]), .library(name: "PDFLabelCore", targets: ["PDFLabelCore"]),
               .library(name: "PDFCatalogCore", targets: ["PDFCatalogCore"])],
    targets: [
        .target(name: "PDFLabelCore"),
        .target(name: "PDFCatalogCore"),
        .target(name: "PDF", dependencies: ["PDFLabelCore", "PDFCatalogCore"]),
        .testTarget(name: "PDFTests", dependencies: ["PDF"])
    ]
)
