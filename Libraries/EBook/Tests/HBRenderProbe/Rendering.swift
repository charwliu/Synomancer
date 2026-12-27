import CoreGraphics
import Foundation
import EBookLayout
@_spi(Reader) import EBook
@_spi(Reader) import EBookSystemRenderer
@_spi(Reader) import EBookMVGRenderer

private enum ProbeError: Error {
    case invalidPDF(String)
    case missingSnapshot(String, Int)
    case pixels(String, Int, Double)
}

private func grayscale(_ image: CGImage) throws -> [UInt8] {
    let w = image.width, h = image.height
    guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
          let data = context.data else { throw EBookError.resourceLimit }
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return Array(UnsafeRawBufferPointer(start: data, count: w * h))
}

@MainActor
func checkRendering(_ layout: EBookLayout, name: String, fixed: Bool) async throws {
    let system = SystemPageRenderer()
    let data = try system.pdfData(for: layout)
    guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
          document.numberOfPages == layout.pages.count else { throw ProbeError.invalidPDF(name) }
    if let folder = ProcessInfo.processInfo.environment["HB_PROBE_OUTPUT"] {
        let file = URL(fileURLWithPath: folder).appendingPathComponent(URL(fileURLWithPath: name).lastPathComponent + ".pdf")
        try data.write(to: file, options: .atomic)
    }
    let count = layout.pages.count
    let last = try system.pdfData(for: layout, pages: (count - 1)..<count)
    guard let lastProvider = CGDataProvider(data: last as CFData),
          let single = CGPDFDocument(lastProvider), single.numberOfPages == 1,
          single.page(at: 1)?.getBoxRect(.mediaBox).size == CGSize(width: layout.pages[count - 1].size.width, height: layout.pages[count - 1].size.height)
    else { throw ProbeError.invalidPDF(name) }
    for invalid in [0..<0, -1..<1, count..<(count + 1)] {
        do {
            _ = try system.pdfData(for: layout, pages: invalid)
            throw ProbeError.invalidPDF(name)
        } catch EBookError.invalidIndex {}
    }
    let metal = try EBookMetalPageRenderer.makeDefault()
    var maximum = 0.0
    for index in layout.pages.indices {
        guard let page = document.page(at: index + 1), page.getBoxRect(.mediaBox).size == CGSize(width: layout.pages[index].size.width, height: layout.pages[index].size.height)
        else { throw ProbeError.invalidPDF(name) }
        let input = EBookNativePage(layout: layout, index: index)
        let cpu: CGImage, gpu: CGImage
        if fixed, let snapshot = try EBookFixedPageSnapshot(input) {
            cpu = try system.render(snapshot)
            gpu = try await metal.render(snapshot)
        } else if let snapshot = try EBookTextPageSnapshot(input) {
            cpu = try system.render(snapshot)
            gpu = try await metal.render(snapshot)
        } else { throw ProbeError.missingSnapshot(name, index) }
        let a = try grayscale(cpu), b = try grayscale(gpu)
        guard cpu.width == gpu.width, cpu.height == gpu.height, a.contains(where: { $0 < 180 }),
              b.contains(where: { $0 < 180 }) else { throw ProbeError.pixels(name, index, .infinity) }
        var delta = 0
        for i in a.indices { delta += abs(Int(a[i]) - Int(b[i])) }
        let mean = Double(delta) / Double(a.count)
        guard mean < 3 else { throw ProbeError.pixels(name, index, mean) }
        maximum = max(maximum, mean)
    }
    print("\(name) PDF pages=\(document.numberOfPages) max grayscale mean difference=\(maximum)")
}
