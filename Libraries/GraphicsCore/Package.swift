// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "GraphicsCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "GraphicsCore", targets: ["GraphicsCore"]),
        .library(name: "GraphicsCoreCG", targets: ["GraphicsCoreCG"]),
        .library(name: "GraphicsCoreCT", targets: ["GraphicsCoreCT"]),
        .library(name: "GraphicsCoreHBCG", targets: ["GraphicsCoreHBCG"]),
        .library(name: "GraphicsCoreHB", targets: ["GraphicsCoreHB"])
    ],
    traits: [.default(enabledTraits: ["AppleFontAccess"]), "AppleFontAccess"],
    targets: [
        .target(name: "CHarfBuzz", exclude: ["COPYING", "README.md"],
                sources: ["GraphicsHarfBuzz.cc"],
                cxxSettings: [.define("HAVE_CORETEXT", .when(traits: ["AppleFontAccess"]))],
                linkerSettings: [.linkedFramework("CoreFoundation", .when(traits: ["AppleFontAccess"])), .linkedFramework("CoreText", .when(traits: ["AppleFontAccess"])), .linkedFramework("CoreGraphics", .when(traits: ["AppleFontAccess"]))]),
        .target(name: "CTextBoundary", linkerSettings: [.linkedLibrary("icucore")]),
        .target(name: "GraphicsCoreCJK", resources: [.copy("Fonts")]),
        .target(name: "GraphicsCoreHB", dependencies: [
            "GraphicsCore", "CHarfBuzz", "CTextBoundary",
            .target(name: "GraphicsCoreCJK", condition: .when(platforms: [.iOS]))
        ]),
        .target(name: "GraphicsCoreHBCG", dependencies: ["GraphicsCore", "GraphicsCoreHB"]),
        .testTarget(name: "GraphicsCoreHBTests", dependencies: ["GraphicsCore", "GraphicsCoreHB", "GraphicsCoreHBCG"]),
        .target(name: "CImageCodec",
                exclude: ["SOURCE.md", "webp/COPYING", "webp/AUTHORS", "webp/PATENTS", "lcms/LICENSE", "tiff/LICENSE.md", "jpeg/LICENSE.md", "jpeg/README.ijg", "openjpeg/LICENSE"],
                cSettings: [.define("WEBP_USE_THREAD"), .headerSearchPath("webp"), .headerSearchPath("lcms"), .headerSearchPath("tiff"), .headerSearchPath("jpeg")],
                linkerSettings: [.linkedLibrary("z")]),
        .target(name: "GraphicsCore", dependencies: ["CImageCodec"]),
        .target(name: "GraphicsCoreCG", dependencies: ["GraphicsCore"]),
        .target(name: "GraphicsCoreCT", dependencies: ["GraphicsCore", "GraphicsCoreCG"]),
        .testTarget(name: "GraphicsCoreCTTests", dependencies: ["GraphicsCore", "GraphicsCoreCT"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "GraphicsCoreCGTests", dependencies: ["GraphicsCore", "GraphicsCoreCG"]),
        .testTarget(name: "GraphicsCoreTests", dependencies: ["GraphicsCore"])
    ],
    cxxLanguageStandard: .cxx17
)
