import enum GraphicsCore.PathElement2D
import struct GraphicsCore.ImageID
import struct GraphicsCore.Rect2D
// External client of the implemented V1 subset. No Metal device or kernels required.
import CoreGraphics
import Foundation
import MVG

private func renderPage(_ list: DisplayList, options: RenderOptions) async throws -> RenderedTile {
    let renderer: any MVGRendering = try MVGRenderer()
    _ = try await renderer.compile(list)
    return try await renderer.render(list, options: options)
}

private struct Frozen: MVGResourceSnapshot {
    let scopeID: UUID
    let references: MVGResourceUse
    let pixel: CGImage

    func image(_ id: ImageID) throws -> CGImage {
        guard references.images.contains(id) else { throw MVGError.invalidResource }
        return pixel
    }
    func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.invalidResource }
    func outline(font: FontID, glyph: UInt32) throws -> [PathElement2D]? { nil }
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? { nil }
}

private final class Source: MVGResourceFreezing, Sendable {
    let scopeID: UUID
    let frozen: Frozen

    init(scopeID: UUID, frozen: Frozen) {
        self.scopeID = scopeID
        self.frozen = frozen
    }

    func freeze(_ use: MVGResourceUse) throws -> any MVGResourceSnapshot { frozen }
    func image(_ id: ImageID) throws -> CGImage { try frozen.image(id) }
    func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.invalidResource }
    func outline(font: FontID, glyph: UInt32) throws -> [PathElement2D]? { nil }
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? { nil }
}

@main
enum ResourceChecks {
    static func main() throws {
        let scope = UUID()
        let id = try ImageID(scope: .zero, key: "page", revision: 1)
        let use = MVGResourceUse(images: [id, id])
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let frozen = Frozen(scopeID: scope, references: use, pixel: context.makeImage()!)
        let page = Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 10, height: 10))
        let recorder: any MVGRecording = try MVGRecorder(bounds: page, resources: frozen)
        try recorder.drawImage(id, in: page)
        try recorder.draw(path: [.move(.init(x: 0, y: 0)), .line(.init(x: 5, y: 0)),
                                 .line(.init(x: 5, y: 5)), .close],
                          paint: .init(fill: .solid(.init(0, 0, 0))))
        let list = try recorder.finish()
        precondition(list.bounds == page && list.commandCount == 2)
        var source: Source? = Source(scopeID: scope, frozen: frozen)
        weak let weakSource = source
        let snapshot = try source!.checkedSnapshot(for: use)
        source = nil
        precondition(weakSource == nil && snapshot.references.images.count == 1)
        context.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        let image = try snapshot.image(id)
        precondition(CFDataGetBytePtr(image.dataProvider!.data!)[0] == 255)
        do {
            _ = try Source(scopeID: UUID(), frozen: frozen).checkedSnapshot(for: use)
            fatalError("Foreign resources accepted")
        } catch MVGError.invalidResource {}
        do {
            _ = try Source(scopeID: scope, frozen: frozen).checkedSnapshot(
                for: .init(images: [id], fonts: [FontID(value: UUID())], masks: [MaskID(value: UUID())]))
            fatalError("Incomplete resource set accepted")
        } catch MVGError.invalidResource {}

        let budget = ResourceBudget(residentBytes: 100, maxInFlight: 2, maxRetries: 1)
        func expect(_ result: MVGAdmission, _ required: Int, pinned: Int = 0, transient: Int = 0,
                    active: Int = 0, submitted: Int = 0, external: Bool = false) throws {
            let actual = try budget.admission(requiredBytes: required, pinnedBytes: pinned,
                                              transientBytes: transient, inFlight: active,
                                              submitted: submitted, external: external)
            precondition(actual == result)
        }
        try expect(.capacityExceeded, Int.max)
        try expect(.resourceBusy, 40, pinned: 70)
        try expect(.resourceBusy, 40, pinned: 70, transient: 30, active: 1, submitted: 1)
        try expect(.wait, 30, pinned: 70, transient: 30, active: 1, submitted: 1)
        try expect(.admit, 30, pinned: 70)
        try expect(.admit, 40)
        try expect(.wait, 40, transient: 70, active: 1, submitted: 1)
        try expect(.resourceBusy, 40, transient: 70, active: 1, submitted: 1, external: true)
        try expect(.resourceBusy, 1, active: 2)
        try expect(.wait, 1, active: 2, submitted: 1)
        try expect(.resourceBusy, 1, active: 2, submitted: 1, external: true)
        do {
            try expect(.admit, 1, pinned: 1, transient: Int.max, active: 1, submitted: 1)
            fatalError("Invalid accounting accepted")
        } catch MVGError.invalidState {}
        print("Resource snapshot and budget admission checks passed")
    }
}
