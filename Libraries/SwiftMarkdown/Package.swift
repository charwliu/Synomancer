// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftMarkdown",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SwiftMarkdown", targets: ["SwiftMarkdown"])],
    dependencies: [
        .package(path: "../SwiftMath"),
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.9.0")
    ],
    targets: [
        .target(name: "SwiftMarkdown", dependencies: ["SwiftMath", .product(name: "Markdown", package: "swift-markdown")]),
        .testTarget(name: "SwiftMarkdownTests", dependencies: ["SwiftMarkdown"])
    ]
)
