// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SVG", targets: ["SVG"])],
    dependencies: [.package(path: "../GraphicsCore"), .package(path: "../CSS")],
    targets: [
        .target(name: "SVG", dependencies: ["GraphicsCore", "CSS"]),
        .testTarget(name: "SVGTests", dependencies: ["SVG", "GraphicsCore", "CSS"], resources: [.copy("Fixtures")])
    ]
)
