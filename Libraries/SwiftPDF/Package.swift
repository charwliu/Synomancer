// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftPDF",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SwiftPDF", targets: ["SwiftPDF"])],
    targets: [
        .target(name: "SwiftPDF"),
        .testTarget(name: "SwiftPDFTests", dependencies: ["SwiftPDF"])
    ]
)
