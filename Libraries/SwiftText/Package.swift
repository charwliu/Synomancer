// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftText",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SwiftText", targets: ["SwiftText"]),
        .library(name: "SwiftTextPDF", targets: ["SwiftTextPDF"]),
        .library(name: "SwiftTextEBook", targets: ["SwiftTextEBook"])
    ],
    dependencies: [.package(path: "../SwiftEBook")],
    targets: [
        .target(name: "SwiftText"),
        .target(name: "SwiftTextPDF", dependencies: ["SwiftText"]),
        .target(name: "SwiftTextEBook", dependencies: [
            "SwiftText", .product(name: "SwiftEBook", package: "SwiftEBook")
        ]),
        .testTarget(name: "SwiftTextTests", dependencies: [
            "SwiftText", "SwiftTextPDF", "SwiftTextEBook", .product(name: "SwiftEBook", package: "SwiftEBook")
        ])
    ]
)
