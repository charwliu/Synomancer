// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "MVG", targets: ["MVG"])],
    targets: [
        .target(name: "MVG", resources: [.copy("Kernels")]),
        .testTarget(name: "MVGTests", dependencies: ["MVG"]),
    ]
)
