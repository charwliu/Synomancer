// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftMath",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SwiftMathCore", targets: ["SwiftMathCore"]),
        .library(name: "SwiftMath", targets: ["SwiftMath"])
    ],
    targets: [
        .target(name: "SwiftMathCore"),
        .target(name: "SwiftMath", dependencies: ["SwiftMathCore"]),
        .testTarget(name: "SwiftMathTests", dependencies: ["SwiftMath"])
    ]
)
