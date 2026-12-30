// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "CSS",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "CSS", targets: ["CSS"])],
    dependencies: [.package(path: "../GraphicsCore", traits: [])],
    targets: [
        .target(name: "CSS", dependencies: ["GraphicsCore"]),
        .testTarget(name: "CSSTests", dependencies: ["CSS", "GraphicsCore"])
    ]
)
