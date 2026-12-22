// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftEBook",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SwiftEBook", targets: ["SwiftEBook"]),
        .library(name: "BookCompression", targets: ["BookCompression"])
    ],
    targets: [
        .target(name: "BookCompression"),
        .target(name: "PublicationCore"),
        .target(name: "EPUBCore", dependencies: ["PublicationCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleCore", dependencies: ["PublicationCore"]),
        .target(name: "EBookStyles", dependencies: ["PublicationCore"]),
        .target(name: "KindleKF8", dependencies: ["PublicationCore", "KindleCore", "BookCompression", "EBookStyles"]),
        .target(name: "KindleMOBI", dependencies: ["PublicationCore", "KindleCore", "EBookStyles"]),
        .target(name: "EBookLayout", dependencies: ["PublicationCore", "EBookStyles"]),
        .target(name: "SwiftEBook", dependencies: [
            "PublicationCore", "EPUBCore", "KindleCore", "EBookStyles", "KindleKF8", "KindleMOBI", "EBookLayout"
        ]),
        .testTarget(name: "SwiftEBookTests",
                    dependencies: ["SwiftEBook", "BookCompression", "EBookStyles", "EBookLayout"])
    ]
)
