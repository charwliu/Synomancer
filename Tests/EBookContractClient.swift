// External client compiled only against the real EBook products.
import BookCompression
import CoreGraphics
@_spi(Reader) import EBook
import EBookLayout
import EBookRendering
@_spi(Reader) import EBookRenderer
import EBookSystemRenderer
import Foundation

func ebookPageCount(_ layout: EBookLayout) -> Int {
    layout.pages.count
}

func ebookResource(_ bytes: Data, length: Int) throws -> Data? {
    try BookDeflate.inflate(bytes, size: length, zlibHeader: false)
}

func ebookSystemPage(_ snapshot: any EBookPageSnapshot, in target: CGContext) throws {
    try SystemPageRenderer().draw(snapshot, in: target)
}

func ebookRender(
    _ snapshot: any EBookPageSnapshot,
    system: @escaping EBookDrawOperation<Data>,
    metal: @escaping EBookDrawOperation<Data>
) async throws -> (output: Data, path: EBookRenderPath) {
    try await EBookRenderCoordinator(system: system, mvg: metal).render(snapshot)
}

func ebookMetalPage(_ snapshot: EBookTextPageSnapshot) async throws -> EBookMetalFrame {
    let renderer = try EBookMetalPageRenderer.makeDefault()
    return try await renderer.frame(snapshot)
}
