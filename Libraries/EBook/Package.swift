// swift-tools-version: 6.0
import PackageDescription

let layoutDependencies: [Target.Dependency] = [
    "PublicationCore", "EBookStyles", .product(name: "SwiftMathCore", package: "SwiftMath"),
    "CSS", "GraphicsCore", "SVG",
    .product(name: "GraphicsCoreCG", package: "GraphicsCore"),
    .product(name: "GraphicsCoreHB", package: "GraphicsCore")
]

let package = Package(
    name: "EBook",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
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
        .target(name: "EBookLayoutHB", dependencies: layoutDependencies, swiftSettings: [.define("EBOOK_HB_ONLY")]),
        .target(name: "EBookLayout", dependencies: layoutDependencies + [
            .product(name: "GraphicsCoreCT", package: "GraphicsCore")
        ]),
        .executableTarget(name: "HBLayoutProbe", dependencies: ["EBookLayoutHB", "EPUBCore", "EBookStyles", "PublicationCore"],
                          path: "Tests/HBLayoutProbe"),
        .target(name: "EBook", dependencies: [
            "PublicationCore", "EPUBCore", "KindleCore", "EBookStyles", "KindleKF8", "KindleMOBI", "EBookLayout"
        ]),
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
