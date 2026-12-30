// swift-tools-version: 6.0
import PackageDescription

let layoutDependencies: [Target.Dependency] = [
    "PublicationCore", "EBookStyles", .product(name: "SwiftMathCore", package: "SwiftMath"),
    "CSS", "GraphicsCore", "SVG",
    .product(name: "GraphicsCoreHB", package: "GraphicsCore")
]

let bookDependencies: [Target.Dependency] = [
    "PublicationCore", "EPUBCore", "KindleCore", "EBookStyles", "KindleKF8", "KindleMOBI"
]

let package = Package(
    name: "EBook",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "EBookRenderers", type: .dynamic, targets: ["EBookSystemRenderer", "EBookRenderer"]),
        .library(name: "EBookLayout", targets: ["EBookLayout"]),
        .library(name: "EBookLayoutDynamic", type: .dynamic, targets: ["EBookLayout"]),
        .library(name: "EBook", targets: ["EBook"]),
        .library(name: "EBookSystemRenderer", targets: ["EBookSystemRenderer"]),
        .library(name: "EBookRendering", targets: ["EBookRendering"]),
        .library(name: "EBookRenderer", targets: ["EBookRenderer"]),
        .library(name: "BookCompression", targets: ["BookCompression"])
    ],
    dependencies: [.package(path: "../SwiftMath"), .package(path: "../CSS"),
                   .package(path: "../GraphicsCore"), .package(path: "../SVG"), .package(path: "../MVG"), .package(path: "../PDF")],
    targets: [
        .target(name: "BookCompression"),
        .target(name: "PublicationCore", dependencies: ["GraphicsCore"]),
        .target(name: "EPUBCore", dependencies: ["GraphicsCore", "PublicationCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleCore", dependencies: ["GraphicsCore", "PublicationCore"]),
        .target(name: "EBookStyles", dependencies: ["GraphicsCore", "PublicationCore", .product(name: "SwiftMathCore", package: "SwiftMath"), "CSS"]),
        .target(name: "KindleKF8", dependencies: ["GraphicsCore", "PublicationCore", "KindleCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleMOBI", dependencies: ["PublicationCore", "KindleCore", "EBookStyles"]),
        .target(name: "EBookLayout", dependencies: layoutDependencies),
        .executableTarget(name: "HBLayoutProbe", dependencies: ["GraphicsCore", "EBookLayout", "EPUBCore", "EBookStyles", "PublicationCore"],
                          path: "Tests/HBLayoutProbe"),
        .executableTarget(name: "HBRenderProbe", dependencies: [
            "GraphicsCore", "EBookLayout", "EPUBCore", "EBookStyles", "PublicationCore", "EBook",
            "EBookSystemRenderer", "EBookRenderer"
        ], path: "Tests/HBRenderProbe", swiftSettings: [.define("HB_RENDER_PROBE")]),
        .target(name: "EBook", dependencies: bookDependencies + ["GraphicsCore", "EBookLayout"]),
        .target(name: "EBookRendering", dependencies: ["EBook"]),
        .target(name: "EBookSystemRenderer", dependencies: [
            "EBook", "EBookRendering", "EBookLayout", "EBookStyles", "PublicationCore", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHBCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreHB", package: "GraphicsCore"),
            .product(name: "MVGCG", package: "MVG")
        ]),
        .target(name: "EBookRenderer", dependencies: [
            "EBook", "EBookLayout", "EBookRendering", "GraphicsCore",
            .product(name: "MVGPresentation", package: "MVG"),
            .product(name: "MVG", package: "MVG"), .product(name: "SVGRenderer", package: "MVG")
        ]),
        .testTarget(name: "EBookTests",
                    dependencies: ["GraphicsCore", "EBook", "BookCompression", "EBookStyles", "EBookLayout",
                                   .product(name: "PDFCore", package: "PDF"),
                                   "EBookSystemRenderer", "EBookRendering", "EBookRenderer", .product(name: "MVG", package: "MVG"),
                                   "SVG", .product(name: "MVGCG", package: "MVG")],
                    resources: [.copy("Fixtures")])
    ]
)
