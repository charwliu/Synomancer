// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "SVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SVG", targets: ["SVG"]),
        .library(name: "SVGHBText", targets: ["SVGHBText"]),
    ],
    dependencies: [.package(path: "../GraphicsCore", traits: []), .package(path: "../CSS")],
    targets: [
        .target(name: "SVG", dependencies: ["GraphicsCore", "CSS"]),
        .target(name: "SVGHBText", dependencies: [
            "SVG", "GraphicsCore", .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ]),
        .testTarget(name: "SVGTests", dependencies: ["SVG", "SVGHBText", "GraphicsCore", .product(name: "GraphicsCoreHB", package: "GraphicsCore"), "CSS"], resources: [.copy("Fixtures")])
    ]
)
