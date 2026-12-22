// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftMVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SwiftMVG", targets: ["SwiftMVG"])],
    targets: [
        .target(name: "SwiftMVG", resources: [.copy("Kernels")]),
        .testTarget(name: "SwiftMVGTests", dependencies: ["SwiftMVG"]),
    ]
)
