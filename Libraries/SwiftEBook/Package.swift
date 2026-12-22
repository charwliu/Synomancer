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
        .target(name: "EPUBCore", dependencies: ["PublicationCore", "BookCompression"]),
        .target(name: "KindleCore", dependencies: ["PublicationCore"]),
        .target(name: "SwiftEBook", dependencies: ["PublicationCore", "EPUBCore", "KindleCore"]),
        .testTarget(name: "SwiftEBookTests",
                    dependencies: ["SwiftEBook", "BookCompression", "EPUBCore", "KindleCore", "PublicationCore"])
    ]
)
