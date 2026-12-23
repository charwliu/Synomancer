// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GraphicsCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "GraphicsCore", targets: ["GraphicsCore"]),
        .library(name: "GraphicsCoreCG", targets: ["GraphicsCoreCG"]),
        .library(name: "GraphicsCoreCT", targets: ["GraphicsCoreCT"])
    ],
    targets: [
        .target(name: "GraphicsCore"),
        .target(name: "GraphicsCoreCG", dependencies: ["GraphicsCore"]),
        .target(name: "GraphicsCoreCT", dependencies: ["GraphicsCore", "GraphicsCoreCG"]),
        .testTarget(name: "GraphicsCoreCTTests", dependencies: ["GraphicsCore", "GraphicsCoreCT"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "GraphicsCoreCGTests", dependencies: ["GraphicsCore", "GraphicsCoreCG"]),
        .testTarget(name: "GraphicsCoreTests", dependencies: ["GraphicsCore"])
    ]
)
