// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SVG", targets: ["SVG"]),
        .library(name: "SVGHBText", targets: ["SVGHBText"]),
        .library(name: "SVGCGRenderer", targets: ["SVGCGRenderer"])
    ],
    dependencies: [.package(path: "../GraphicsCore"), .package(path: "../CSS")],
    targets: [
        .target(name: "SVG", dependencies: ["GraphicsCore", "CSS"]),
        .target(name: "SVGHBText", dependencies: [
            "SVG", "GraphicsCore", .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ]),
        .target(name: "SVGCGRenderer", dependencies: [
            "SVGHBText",
            "SVG", "GraphicsCore", .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ]),
        .testTarget(name: "SVGTests", dependencies: ["SVG", "SVGCGRenderer", "GraphicsCore", .product(name: "GraphicsCoreHB", package: "GraphicsCore"), "CSS"], resources: [.copy("Fixtures")])
    ]
)
