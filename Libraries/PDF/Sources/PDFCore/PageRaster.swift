import Foundation
import GraphicsCore
import os

/// A tile of the upright cropped page, with a top-left pixel origin.
/// PDFCore constructs the request after validating page and output limits.
@_spi(PDFRendering) public struct PDFPageRaster: Sendable {
    public let geometry: PageGeometry
    public let annotations: AnnotationMode
    public let fullSize: Size2D
    public let pageToPixels: Affine2D
    public let width, height: Int
    public let opaque: Bool

    init(_ geometry: PageGeometry, annotations: AnnotationMode, columns: Int, rows: Int,
         x: Int, y: Int, width: Int, height: Int, opaque: Bool = true) throws {
        guard columns > 0, rows > 0, width > 0, height > 0, x >= 0, y >= 0,
              width <= columns - x, height <= rows - y else { throw PDFUnsupported("page raster region") }
        self.geometry = geometry
        self.annotations = annotations
        self.opaque = opaque
        self.width = width
        self.height = height
        fullSize = Size2D(width: Double(columns), height: Double(rows))
        pageToPixels = try Geometry64.checked(Affine2D(a: fullSize.width / geometry.pageSize.width, b: 0, c: 0,
            d: fullSize.height / geometry.pageSize.height, tx: -Double(x), ty: -Double(y)))
    }

    public typealias Driver = @Sendable (PDFPageRef, Self) throws -> RasterPixels
    private static let driver = OSAllocatedUnfairLock<Driver?>(initialState: nil)

    public static func install(_ draw: @escaping Driver) {
        driver.withLock { if $0 == nil { $0 = draw } }
    }

    static var hasDriver: Bool { driver.withLock { $0 != nil } }

    /// Rasterize an upright page or a selected crop with the installed renderer.
    public static func snapshot(_ page: PDFPageRef, geometry: PageGeometry, annotations: AnnotationMode,
                                width: Int, height: Int, opaque: Bool = true) throws -> RasterPixels {
        guard (1...8192).contains(width), (1...8192).contains(height), width * height <= 16 << 20 else {
            throw PDFUnsupported("snapshot dimensions")
        }
        return try Self(geometry, annotations: annotations, columns: width, rows: height,
                        x: 0, y: 0, width: width, height: height, opaque: opaque).render(page)
    }

    /// Measure visible marks against transparency in unrotated page coordinates.
    public static func markedBounds(_ page: PDFPageRef, in box: Rect2D) throws -> Rect2D? {
        let geometry = try PageGeometry(bounds: Geometry64.checked(box), rotation: 0)
        let scale = 1024 / max(box.width, box.height)
        guard scale.isFinite else { throw PDFUnsupported("mark scale") }
        let width = max(1, Int(ceil(box.width * scale))), height = max(1, Int(ceil(box.height * scale)))
        let request = try Self(geometry, annotations: .omitted, columns: width, rows: height,
                               x: 0, y: 0, width: width, height: height, opaque: false)
        let pixels = try request.render(page)
        var left = width, right = -1, top = height, bottom = -1
        try pixels.bytes.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for y in 0..<height {
                try Task.checkCancellation()
                let row = y * pixels.bytesPerRow
                for x in 0..<width where bytes[row + 4 * x + 3] != 0 {
                    left = min(left, x)
                    right = max(right, x)
                    top = min(top, y)
                    bottom = y
                }
            }
        }
        guard right >= left else { return nil }
        let marked = Rect2D(x: Double(left), y: Double(top), width: Double(right + 1 - left),
                            height: Double(bottom + 1 - top))
        let matrix = geometry.pageTransform.concatenating(request.pageToPixels)
        return try marked.applying(Geometry64.inverse(matrix)).intersection(box)
    }

    /// Render an unprotected worker tile. Printing uses the authenticated DPI gate instead.
    public static func tile(_ page: PDFPageRef, geometry: PageGeometry, columns: Int, rows: Int,
                            x: Int, y: Int, width: Int, height: Int, opaque: Bool) throws -> RasterPixels {
        guard page.document.catalog.store.authenticatedProtection == nil,
              width > 0, height > 0, width <= (16 << 20) / height else { throw PDFUnsupported("worker tile") }
        let grid = try Self(geometry, annotations: .omitted, columns: columns, rows: rows,
                            x: x, y: y, width: width, height: height, opaque: opaque)
        if let draw = driver.withLock({ $0 }) { return try grid.render(page, using: draw) }
        return try grid.solidPaths(page)
    }

    /// Standalone PDF clients without the MVG plugin can still rasterize
    /// simple filled vector pages. Reject unsupported paints before publishing.
    private func solidPaths(_ page: PDFPageRef) throws -> RasterPixels {
        let program = try PageProgram(source: .stored(page), geometry: geometry, cache: PageFontCache(),
                                      annotations: .omitted, redactionCuts: [])
        var result = Data(repeating: opaque ? 255 : 0, count: width * height * 4)
        var work = 32_000_000
        let tile = Rect2D(x: 0, y: 0, width: Double(width), height: Double(height))
        var clips = [PDFContour(rect: tile)]
        for command in program.commands {
            try Task.checkCancellation()
            switch command {
            case .save: clips.append(try require(clips.last))
            case .restore:
                guard clips.count > 1 else { throw PDFUnsupported("tile restore") }
                clips.removeLast()
            case .clip(let path, let rule):
                let shape = try PDFContour(Geometry64.apply(pageToPixels, to: path))
                let clip = try require(clips.last)
                clips[clips.count-1] = try shape.intersection(clip, using: rule)
            case .path(let path, let paint):
                guard case .solid(let color) = paint.fill, paint.stroke == nil else { throw PDFUnsupported("tile paint") }
                let shape = try PDFContour(Geometry64.apply(pageToPixels, to: path))
                let visible = try shape.intersection(require(clips.last), using: paint.rule)
                let box = visible.boundingBox.integral.intersection(tile)
                guard !box.isEmpty else { continue }
                let area = Int(box.width) * Int(box.height)
                guard visible.elements.count <= work / area else { throw PDFUnsupported("tile sampling budget") }
                work -= visible.elements.count * area
                let measure = try PathMeasure(visible.elements, tolerance: 0.01)
                let c = color.components
                for y in Int(box.minY)..<Int(box.maxY) {
                    try Task.checkCancellation()
                    for x in Int(box.minX)..<Int(box.maxX) {
                        let point = Point2D(x: Double(x) + 0.5, y: Double(y) + 0.5)
                        guard measure.contains(point, rule: .nonZero) else { continue }
                        let offset = 4 * (y * width + x)
                        for channel in 0..<4 {
                            let src = (channel == 3 ? 1 : c[channel]) * c.w * 255
                            let dst = Double(result[offset + channel]) * (1 - c.w)
                            result[offset + channel] = UInt8(clamping: Int((src + dst).rounded()))
                        }
                    }
                }
            default: throw PDFUnsupported("tile requires a page renderer")
            }
        }
        return try require(RasterPixels(width: width, height: height, bytesPerRow: width*4, bytes: result))
    }

    func render(_ page: PDFPageRef, using override: Driver? = nil) throws -> RasterPixels {
        try Task.checkCancellation()
        guard let draw = override ?? Self.driver.withLock({ $0 }) else { throw PDFUnsupported("missing bitmap renderer") }
        let pixels = try draw(page, self)
        try Task.checkCancellation()
        guard pixels.width == width, pixels.height == height, !pixels.isMask, pixels.space == .sRGB
        else { throw PDFUnsupported("invalid page raster") }
        return pixels
    }
}
