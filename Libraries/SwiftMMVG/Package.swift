// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftMMVG",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SwiftMMVG", targets: ["SwiftMMVG"])],
    targets: [
        .target(name: "SwiftMMVG", resources: [.copy("Kernels")]),
        .testTarget(name: "SwiftMMVGTests", dependencies: ["SwiftMMVG"]),
    ]
)
