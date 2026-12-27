// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PDF",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "PDF", targets: ["PDF"]), .library(name: "PDFLabelCore", targets: ["PDFLabelCore"])],
    targets: [
        .target(name: "PDFLabelCore"),
        .target(name: "PDF", dependencies: ["PDFLabelCore"]),
        .testTarget(name: "PDFTests", dependencies: ["PDF"])
    ]
)
