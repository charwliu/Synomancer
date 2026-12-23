// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GraphicsCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "GraphicsCore", targets: ["GraphicsCore"])],
    targets: [
        .target(name: "GraphicsCore"),
        .testTarget(name: "GraphicsCoreTests", dependencies: ["GraphicsCore"])
    ]
)
