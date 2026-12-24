// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SVG", targets: ["SVG"]),
        .library(name: "SVGSystemRenderer", targets: ["SVGSystemRenderer"])
    ],
    dependencies: [.package(path: "../GraphicsCore"), .package(path: "../CSS")],
    targets: [
        .target(name: "SVG", dependencies: ["GraphicsCore", "CSS"]),
        .target(name: "SVGSystemRenderer", dependencies: [
            "SVG", "GraphicsCore", .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreCT", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHB", package: "GraphicsCore")
        ]),
        .testTarget(name: "SVGTests", dependencies: ["SVG", "SVGSystemRenderer", "GraphicsCore", "CSS"], resources: [.copy("Fixtures")])
    ]
)
