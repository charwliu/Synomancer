// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftText",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SwiftText", targets: ["SwiftText"]),
        .library(name: "SwiftTextPDF", targets: ["SwiftTextPDF"]),
        .library(name: "SwiftTextEBook", targets: ["SwiftTextEBook"]),
        .library(name: "SwiftTextMarkdown", targets: ["SwiftTextMarkdown"])
    ],
    dependencies: [.package(path: "../EBook"), .package(path: "../PDF")],
    targets: [
        .target(name: "SwiftText"),
        .target(name: "SwiftTextPDF", dependencies: ["SwiftText", .product(name: "PDFCore", package: "PDF")]),
        .target(name: "SwiftTextMarkdown", dependencies: ["SwiftText"]),
        .target(name: "SwiftTextEBook", dependencies: [
            "SwiftText", .product(name: "EBook", package: "EBook")
        ]),
        .testTarget(name: "SwiftTextTests", dependencies: [
            "SwiftText", "SwiftTextPDF", "SwiftTextEBook", "SwiftTextMarkdown", .product(name: "EBook", package: "EBook")
        ])
    ]
)
