// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MVGCG", targets: ["MVGCG"]),
        .library(name: "MVG", targets: ["MVG"]),
        .library(name: "MVGPresentation", targets: ["MVGPresentation"]),
        .library(name: "PDFRenderer", targets: ["PDFRenderer"]),
        .library(name: "PDFViewer", targets: ["PDFViewer"]),
        .library(name: "SVGRenderer", targets: ["SVGRenderer"])
    ],
    dependencies: [.package(path: "../PDF"), .package(path: "../SVG"), .package(path: "../GraphicsCore")],
    targets: [
        .target(name: "MVGCG", dependencies: ["MVG", "SVGRenderer", "SVG"]),
        .target(name: "MVG", dependencies: [
            "GraphicsCore",
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ], resources: [.process("Kernels")]),
        .target(name: "MVGPresentation", dependencies: ["MVG"], resources: [.process("Shaders")]),
        .testTarget(name: "MVGPresentationTests", dependencies: ["MVGPresentation", "MVG"]),
        .target(name: "PDFRenderer", dependencies: [
            "MVG", "GraphicsCore", .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "PDFCore", package: "PDF")
        ]),
        .target(name: "PDFViewer", dependencies: ["MVGPresentation", "PDFRenderer", .product(name: "PDFCore", package: "PDF")]),
        .executableTarget(name: "PDFReadingCheck", dependencies: [
            .product(name: "PDFCore", package: "PDF"), .product(name: "PDFCatalogCore", package: "PDF")
        ]),
        .executableTarget(name: "PDFBench", dependencies: ["PDFRenderer"]),
        .testTarget(name: "PDFCoreTests", dependencies: [
            "MVG", "MVGPresentation", "PDFRenderer", "PDFViewer", .product(name: "PDFCore", package: "PDF"),
            .product(name: "PDFCatalogCore", package: "PDF")
        ]),
        .target(name: "SVGRenderer", dependencies: ["MVG", "SVG", "GraphicsCore", .product(name: "SVGHBText", package: "SVG")]),
        .testTarget(name: "SVGRendererTests", dependencies: [
            "SVGRenderer", "MVGCG", "MVG", "SVG", "GraphicsCore",
            .product(name: "GraphicsCoreHB", package: "GraphicsCore"),
            .product(name: "SVGHBText", package: "SVG")
        ], resources: [.copy("Fixtures")]),
        .testTarget(name: "MVGTests", dependencies: ["MVGCG", "MVG", "GraphicsCore", .product(name: "GraphicsCoreHB", package: "GraphicsCore")]),
    ]
)
