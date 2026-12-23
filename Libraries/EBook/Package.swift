// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EBook",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "EBook", targets: ["EBook"]),
        .library(name: "EBookSystemRenderer", targets: ["EBookSystemRenderer"]),
        .library(name: "EBookRenderer", targets: ["EBookRenderer"]),
        .library(name: "BookCompression", targets: ["BookCompression"])
    ],
    dependencies: [.package(path: "../SwiftMath"), .package(path: "../CSS"),
                   .package(path: "../GraphicsCore"), .package(path: "../SVG")],
    targets: [
        .target(name: "BookCompression"),
        .target(name: "PublicationCore"),
        .target(name: "EPUBCore", dependencies: ["PublicationCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleCore", dependencies: ["PublicationCore"]),
        .target(name: "EBookStyles", dependencies: ["PublicationCore", "SwiftMath", "CSS"]),
        .target(name: "KindleKF8", dependencies: ["PublicationCore", "KindleCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleMOBI", dependencies: ["PublicationCore", "KindleCore", "EBookStyles"]),
        .target(name: "EBookLayout", dependencies: [
            "PublicationCore", "EBookStyles", "SwiftMath", "CSS", "GraphicsCore",
            .product(name: "GraphicsCoreCG", package: "GraphicsCore"), "SVG"
        ]),
        .target(name: "EBook", dependencies: [
            "PublicationCore", "EPUBCore", "KindleCore", "EBookStyles", "KindleKF8", "KindleMOBI", "EBookLayout"
        ]),
        .target(name: "EBookSystemRenderer", dependencies: [
            "EBook", "EBookLayout", "EBookStyles", "PublicationCore", .product(name: "SVGSystemRenderer", package: "SVG")
        ]),
        .target(name: "EBookRenderer", dependencies: ["EBook"]),
        .testTarget(name: "EBookTests",
                    dependencies: ["EBook", "BookCompression", "EBookStyles", "EBookLayout",
                                   "EBookSystemRenderer", "EBookRenderer", "SVG", .product(name: "SVGSystemRenderer", package: "SVG")])
    ]
)
