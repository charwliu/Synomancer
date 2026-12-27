// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MVGHB", targets: ["MVGHB"]),
        .library(name: "SVGMVGRendererHB", targets: ["SVGMVGRendererHB"]),
        .library(name: "MVG", targets: ["MVG"]),
        .library(name: "SVGMVGRenderer", targets: ["SVGMVGRenderer"])
    ],
    dependencies: [.package(path: "../SVG"), .package(path: "../GraphicsCore")],
    targets: [
        .target(name: "MVGHB", dependencies: [
            "GraphicsCore", .product(name: "GraphicsCoreCG", package: "GraphicsCore"), .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ],
           resources: [.copy("Kernels")]),
        .target(name: "SVGMVGRendererHB", dependencies: ["MVGHB", "SVG", "GraphicsCore", .product(name: "SVGHBRenderer", package: "SVG")],
                swiftSettings: [.define("MVG_HB_ONLY")]),
        .target(name: "MVG", dependencies: [
            "GraphicsCore", .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ], resources: [.copy("Kernels")]),
        .target(name: "SVGMVGRenderer", dependencies: ["MVG", "SVG", "GraphicsCore", .product(name: "SVGHBRenderer", package: "SVG")]),
        .testTarget(name: "SVGMVGRendererTests", dependencies: [
            "SVGMVGRenderer", "MVG", "SVG", "GraphicsCore",
            .product(name: "GraphicsCoreHB", package: "GraphicsCore"),
            .product(name: "SVGSystemRenderer", package: "SVG")
        ], resources: [.copy("Fixtures")]),
        .testTarget(name: "MVGTests", dependencies: ["MVG", "GraphicsCore", .product(name: "GraphicsCoreHB", package: "GraphicsCore")]),
    ]
)
