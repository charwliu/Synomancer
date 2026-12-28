// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PDFMVGRenderer",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "PDFMVGRenderer", targets: ["PDFMVGRenderer"])
    ],
    dependencies: [.package(path: "../PDF"), .package(path: "../GraphicsCore"), .package(path: "../MVG")],
    targets: [
        .target(name: "PDFMVGRenderer", dependencies: [
            .product(name: "PDFCore", package: "PDF"), "MVG", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore")
        ]),
        .executableTarget(name: "PDFReadingCheck", dependencies: [
            .product(name: "PDFCore", package: "PDF"), .product(name: "PDFCatalogCore", package: "PDF")
        ]),
        .executableTarget(name: "PDFBench", dependencies: ["PDFMVGRenderer"]),
        .testTarget(name: "PDFProgramTests", dependencies: [
            "PDFMVGRenderer", .product(name: "PDFCore", package: "PDF"),
            .product(name: "PDFCatalogCore", package: "PDF")
        ])
    ]
)
