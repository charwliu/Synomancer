// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PDF",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "PDF", targets: ["PDF"])],
    targets: [
        .target(name: "PDF"),
        .testTarget(name: "PDFTests", dependencies: ["PDF"])
    ]
)
