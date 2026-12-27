// swift-tools-version: 6.0
import PackageDescription

let layoutDependencies: [Target.Dependency] = [
    "PublicationCore", "EBookStyles", .product(name: "SwiftMathCore", package: "SwiftMath"),
    "CSS", "GraphicsCore", "SVG",
    .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
    .product(name: "GraphicsCoreHB", package: "GraphicsCore")
]

let bookDependencies: [Target.Dependency] = [
    "PublicationCore", "EPUBCore", "KindleCore", "EBookStyles", "KindleKF8", "KindleMOBI"
]
let hbSettings: [SwiftSetting] = [.define("EBOOK_HB_ONLY")]

let package = Package(
    name: "EBook",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "EBookSystemRendererHB", targets: ["EBookSystemRendererHB"]),
        .library(name: "EBookMVGRendererHB", targets: ["EBookMVGRendererHB"]),
        .library(name: "EBookRenderingHB", type: .dynamic, targets: ["EBookSystemRendererHB", "EBookMVGRendererHB"]),
        .library(name: "EBookLayoutHB", type: .dynamic, targets: ["EBookLayoutHB"]),
        .library(name: "EBook", targets: ["EBook"]),
        .library(name: "EBookSystemRenderer", targets: ["EBookSystemRenderer"]),
        .library(name: "EBookRenderer", targets: ["EBookRenderer"]),
        .library(name: "EBookMVGRenderer", targets: ["EBookMVGRenderer"]),
        .library(name: "BookCompression", targets: ["BookCompression"])
    ],
    dependencies: [.package(path: "../SwiftMath"), .package(path: "../CSS"),
                   .package(path: "../GraphicsCore"), .package(path: "../SVG"), .package(path: "../MVG")],
    targets: [
        .target(name: "BookCompression"),
        .target(name: "PublicationCore"),
        .target(name: "EPUBCore", dependencies: ["PublicationCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleCore", dependencies: ["PublicationCore"]),
        .target(name: "EBookStyles", dependencies: ["PublicationCore", .product(name: "SwiftMathCore", package: "SwiftMath"), "CSS"]),
        .target(name: "KindleKF8", dependencies: ["PublicationCore", "KindleCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleMOBI", dependencies: ["PublicationCore", "KindleCore", "EBookStyles"]),
        // Sources/EBookLayoutHB points to the shared layout sources.
        .target(name: "EBookLayoutHB", dependencies: layoutDependencies, swiftSettings: hbSettings),
        .target(name: "EBookLayout", dependencies: layoutDependencies + [
            .product(name: "GraphicsCoreCT", package: "GraphicsCore")
        ]),
        .executableTarget(name: "HBLayoutProbe", dependencies: ["EBookLayoutHB", "EPUBCore", "EBookStyles", "PublicationCore"],
                          path: "Tests/HBLayoutProbe"),
        .executableTarget(name: "HBRenderProbe", dependencies: [
            "EBookLayoutHB", "EPUBCore", "EBookStyles", "PublicationCore", "EBookHB",
            "EBookSystemRendererHB", "EBookMVGRendererHB"
        ], path: "Tests/HBRenderProbe", swiftSettings: [.define("HB_RENDER_PROBE")]),
        .target(name: "EBook", dependencies: bookDependencies + ["EBookLayout"]),
        .target(name: "EBookHB", dependencies: bookDependencies + ["EBookLayoutHB"], swiftSettings: hbSettings),
        .target(name: "EBookRendererHB", dependencies: ["EBookHB"], swiftSettings: hbSettings),
        .target(name: "EBookSystemRendererHB", dependencies: [
            "EBookHB", "EBookLayoutHB", "EBookStyles", "PublicationCore", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "SVGHBRenderer", package: "SVG")
        ], swiftSettings: hbSettings),
        .target(name: "EBookMVGRendererHB", dependencies: [
            "EBookHB", "EBookLayoutHB", "EBookRendererHB", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "MVGHB", package: "MVG"), .product(name: "SVGMVGRendererHB", package: "MVG")
        ], swiftSettings: hbSettings),
        .target(name: "EBookSystemRenderer", dependencies: [
            "EBook", "EBookLayout", "EBookStyles", "PublicationCore", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
            .product(name: "GraphicsCoreCT", package: "GraphicsCore"),
            .product(name: "SVGSystemRenderer", package: "SVG")
        ]),
        .target(name: "EBookRenderer", dependencies: ["EBook"]),
        .target(name: "EBookMVGRenderer", dependencies: [
            "EBook", "EBookLayout", "EBookRenderer", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"), "MVG", .product(name: "SVGMVGRenderer", package: "MVG")
        ]),
        .testTarget(name: "EBookTests",
                    dependencies: ["EBook", "BookCompression", "EBookStyles", "EBookLayout",
                                   "EBookSystemRenderer", "EBookRenderer", "EBookMVGRenderer", "MVG",
                                   "SVG", .product(name: "SVGSystemRenderer", package: "SVG")],
                    resources: [.copy("Fixtures")])
    ]
)
