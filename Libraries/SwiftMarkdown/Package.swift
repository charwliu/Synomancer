// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftMarkdown",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SwiftMarkdown", targets: ["SwiftMarkdown"])],
    dependencies: [.package(path: "../SwiftMath")],
    targets: [
        .target(name: "SwiftMarkdown", dependencies: ["SwiftMath"]),
        .testTarget(name: "SwiftMarkdownTests", dependencies: ["SwiftMarkdown"])
    ]
)
