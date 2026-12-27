// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MVGCG", targets: ["MVGCG"]),
        .library(name: "MVG", targets: ["MVG"]),
        .library(name: "SVGMVGRenderer", targets: ["SVGMVGRenderer"])
    ],
    dependencies: [.package(path: "../SVG"), .package(path: "../GraphicsCore")],
    targets: [
        .target(name: "MVGCG", dependencies: ["MVG"]),
        .target(name: "MVG", dependencies: [
            "GraphicsCore",
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ], resources: [.copy("Kernels")]),
        .target(name: "SVGMVGRenderer", dependencies: ["MVG", "SVG", "GraphicsCore", .product(name: "SVGHBText", package: "SVG")]),
        .testTarget(name: "SVGMVGRendererTests", dependencies: [
            "SVGMVGRenderer", "MVGCG", "MVG", "SVG", "GraphicsCore",
            .product(name: "GraphicsCoreHB", package: "GraphicsCore"),
            .product(name: "SVGSystemRenderer", package: "SVG")
        ], resources: [.copy("Fixtures")]),
        .testTarget(name: "MVGTests", dependencies: ["MVGCG", "MVG", "GraphicsCore", .product(name: "GraphicsCoreHB", package: "GraphicsCore")]),
    ]
)
