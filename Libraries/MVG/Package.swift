// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MVG", targets: ["MVG"]),
        .library(name: "SVGMVGRenderer", targets: ["SVGMVGRenderer"])
    ],
    dependencies: [.package(path: "../SVG"), .package(path: "../GraphicsCore")],
    targets: [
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
