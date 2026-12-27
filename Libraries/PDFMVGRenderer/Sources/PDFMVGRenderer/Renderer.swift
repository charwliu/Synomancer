import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
@_spi(PDFImage) import MVG
@_exported import PDFPageProgram

public enum PDFDrawingBackend: String, Sendable { case quartz, mvg }

/// One immutable document revision per renderer. Page numbers start at one.
public actor PDFMetalDocument {
    private let document: CGPDFDocument
    private let driver: MVGRenderer
    private struct Key: Equatable {
        let page: Int
        let box: Int32
        let angle: Int32
    }
    private var last: (Key, CompiledScene)?
    private var generation: UInt64 = 0

    public init(data: Data) throws {
        guard let source = CGDataProvider(data: data as CFData), let doc = CGPDFDocument(source), doc.isUnlocked else {
            throw PDFUnsupported("locked or invalid document")
        }
        document = doc
        driver = try MVGRenderer()
    }

    public func usage() async -> MVGUsage { await driver.usage() }

    public func render(
        page number: Int, box: CGPDFBox = .cropBox, rotation: Int32? = nil,
        pixels: CGSize, region: CGRect? = nil
    ) async throws -> RenderedTile {
        try Task.checkCancellation()
        guard number > 0, number <= document.numberOfPages, let page = document.page(at: number) else {
            throw PDFUnsupported("page index")
        }
        let geometry = try PageGeometry(page, box: box, rotation: rotation)
        let key = Key(page: number, box: box.rawValue, angle: rotation ?? page.rotationAngle)
        let bounds = CGRect(origin: .zero, size: pixels)
        let rect = region ?? bounds
        guard pixels.width > 0, pixels.height > 0, max(pixels.width, pixels.height) < 1e7,
            bounds.contains(rect), rect == rect.integral, rect.width * rect.height <= 16_000_000
        else { throw PDFUnsupported("pixel region") }
        let request = try RenderRequest(
            pageToPixels: GraphicsCG.transform(
                CGAffineTransform(scaleX: pixels.width / geometry.size.width, y: pixels.height / geometry.size.height)),
            region: PixelRegion(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height)))
        let scene: CompiledScene
        if let last, last.0 == key {
            scene = last.1
        } else {
            generation &+= 1
            let current = generation
            last = nil
            // Do not retain an entire book of compiled paths during a long scroll.
            let usage = await driver.usage()
            if usage.gpuBytes > 96 << 20 || usage.cpuBytes > 48 << 20 { await driver.trim() }
            try Task.checkCancellation()
            let list = try autoreleasepool { try record(PageProgram(page: page, geometry: geometry)) }
            try Task.checkCancellation()
            scene = try await driver.compile(list)
            try Task.checkCancellation()
            if generation == current { last = (key, scene) }
        }
        let output = try await driver.render(scene, request: request)
        try Task.checkCancellation()
        return output
    }

    private func record(_ program: PageProgram) throws -> DisplayList {
        let rect = CGRect(origin: .zero, size: program.geometry.size)
        let recorder = try MVGRecorder(bounds: GraphicsCG.rect(rect), resources: program.resources)
        let paper = try GraphicsCG.path(CGPath(rect: rect, transform: nil))
        try recorder.draw(path: paper, paint: Paint(fill: .solid(SRGBA(1, 1, 1))))
        try recorder.clip(paper, rule: .nonZero)
        for command in program.commands {
            switch command {
            case .save: try recorder.save()
            case .restore: try recorder.restore()
            case .clip(let path, let rule): try recorder.clip(path, rule: rule)
            case .path(let path, let paint): try recorder.draw(path: path, paint: paint)
            case .image(let id, let t, let nearest):
                try recorder.save()
                try recorder.concat(t)
                try recorder.draw(
                    image: id, in: GraphicsCG.rect(CGRect(x: 0, y: 0, width: 1, height: 1)), interpolate: !nearest)
                try recorder.restore()
            }
        }
        return try recorder.finish()
    }
}

public typealias PDFReplayTile = RenderedTile
