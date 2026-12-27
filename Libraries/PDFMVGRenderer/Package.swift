// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PDFMVGRenderer",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "PDFMVGRenderer", targets: ["PDFMVGRenderer"]),
        .library(name: "PDFPageProgram", targets: ["PDFPageProgram"])
    ],
    dependencies: [.package(path: "../PDF"), .package(path: "../GraphicsCore"), .package(path: "../MVG")],
    targets: [
        .target(name: "PDFObjectStore"),
        .target(name: "PDFPageProgram", dependencies: [
            "PDFObjectStore", .product(name: "PDFCatalogCore", package: "PDF"),
            .product(name: "PDFLabelCore", package: "PDF"),
            "GraphicsCore", .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ]),
        .target(name: "PDFMVGRenderer", dependencies: [
            "PDFPageProgram", "MVG", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore")
        ]),
        .executableTarget(name: "PDFReadingCheck", dependencies: ["PDFPageProgram", .product(name: "PDFCatalogCore", package: "PDF")]),
        .executableTarget(name: "PDFBench", dependencies: ["PDFMVGRenderer"]),
        .testTarget(name: "PDFProgramTests", dependencies: ["PDFMVGRenderer", .product(name: "PDFCatalogCore", package: "PDF")])
    ]
)
