// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftEBook",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SwiftEBook", targets: ["SwiftEBook"]),
        .library(name: "EBookSystemRenderer", targets: ["EBookSystemRenderer"]),
        .library(name: "EBookRenderer", targets: ["EBookRenderer"]),
        .library(name: "BookCompression", targets: ["BookCompression"])
    ],
    dependencies: [.package(path: "../SwiftMath")],
    targets: [
        .target(name: "BookCompression"),
        .target(name: "PublicationCore"),
        .target(name: "EPUBCore", dependencies: ["PublicationCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleCore", dependencies: ["PublicationCore"]),
        .target(name: "EBookStyles", dependencies: ["PublicationCore", "SwiftMath"]),
        .target(name: "KindleKF8", dependencies: ["PublicationCore", "KindleCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleMOBI", dependencies: ["PublicationCore", "KindleCore", "EBookStyles"]),
        .target(name: "EBookLayout", dependencies: ["PublicationCore", "EBookStyles", "SwiftMath"]),
        .target(name: "SwiftEBook", dependencies: [
            "PublicationCore", "EPUBCore", "KindleCore", "EBookStyles", "KindleKF8", "KindleMOBI", "EBookLayout"
        ]),
        .target(name: "EBookSystemRenderer", dependencies: ["SwiftEBook", "EBookLayout", "EBookStyles", "PublicationCore"]),
        .target(name: "EBookRenderer", dependencies: ["SwiftEBook"]),
        .testTarget(name: "SwiftEBookTests",
                    dependencies: ["SwiftEBook", "BookCompression", "EBookStyles", "EBookLayout",
                                   "EBookSystemRenderer", "EBookRenderer"])
    ]
)
