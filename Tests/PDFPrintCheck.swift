import AppKit
import PDFRenderer
@_spi(PDFRendering) import PDFCore

enum ReaderFailure: Error { case storage(String) }
extension PDFDocument: PDFRenderSource {}

@main struct PDFPrintCheck {
    private static func checkSquareRaster() throws {
        var paper = CGRect(x: 0, y: 0, width: 1200, height: 1200)
        let bytes = NSMutableData()
        guard let consumer = CGDataConsumer(data: bytes),
              let context = CGContext(consumer: consumer, mediaBox: &paper, nil) else {
            throw PDFUnsupported("square print fixture")
        }
        context.beginPDFPage(nil)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(paper.insetBy(dx: 300, dy: 300))
        context.endPDFPage()
        context.closePDF()
        guard let provider = CGDataProvider(data: bytes as CFData),
              let document = CGPDFDocument(provider), let page = document.page(at: 1) else {
            throw PDFUnsupported("square print page")
        }
        let image = try PDFPrintPages.raster(page, dpi: 300) { _ in }
        guard image.width == 4096, image.height == 4096,
              let data = image.dataProvider?.data, let pixels = CFDataGetBytePtr(data),
              pixels[0] == 255, pixels[image.bytesPerRow * 2048 + 2048 * 4] == 0 else {
            throw PDFUnsupported("square print pixels")
        }
    }

    @MainActor static func main() async throws {
        PDFMetalDocument.installPageDrawing()
        try checkSquareRaster()
        NSApplication.shared.setActivationPolicy(.prohibited)
        for permissions: CGPDFAccessPermissions in [[], .allowsLowQualityPrinting, .allowsHighQualityPrinting] {
            let options = [kCGPDFContextOwnerPassword: "owner", kCGPDFContextUserPassword: "user",
                           kCGPDFContextAccessPermissions: NSNumber(value: permissions.rawValue)] as CFDictionary
            let bytes = NSMutableData()
            var paper = CGRect(x: 0, y: 0, width: 144, height: 72)
            guard let consumer = CGDataConsumer(data: bytes),
                  let context = CGContext(consumer: consumer, mediaBox: &paper, options) else {
                throw PDFUnsupported("protected print fixture")
            }
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 10, y: 15, width: 80, height: 24))
            context.endPDFPage()
            context.closePDF()
            guard let doc = PDFDocument(data: bytes as Data) else { throw PDFUnsupported("protected document") }
            let job = try ReaderPDFPrintJob(title: "Protected")
            func operation() -> NSPrintOperation? {
                doc.printOperation(for: NSPrintInfo(dictionary: [:]), scalingMode: .pageScaleDownToFit, autoRotate: true)
            }
            precondition(doc.isLocked && !ReaderPDFPrintJob.canPrint(doc) && operation() == nil)
            precondition(doc.unlock(withPassword: "user"))
            let allowed = !permissions.isEmpty
            precondition(ReaderPDFPrintJob.canPrint(doc) == allowed && (operation() != nil) == allowed)
            if !allowed {
                do { try await job.prepare(doc); preconditionFailure("printed despite restrictions") }
                catch ReaderFailure.storage { }
                precondition(!FileManager.default.fileExists(atPath: job.url.path))
                continue
            }
            try await job.prepare(doc)
            let output = try Data(contentsOf: job.url)
            let dpi = permissions.contains(.allowsHighQualityPrinting) ? 300 : 150
            precondition(output.range(of: Data("/Width \(dpi * 2)".utf8)) != nil)
            precondition(output.range(of: Data("/Height \(dpi)".utf8)) != nil)
            guard let copy = PDFDocument(data: output), !copy.isEncrypted, copy.pageCount == 1,
                  let page = copy.page(at: 0), page.numberOfCharacters == 0 else {
                throw PDFUnsupported("protected print output")
            }
            let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("host-printed-\(dpi).pdf")
            try output.write(to: url)
            // Exercise the real print operation with a local file destination only.
            let destination = url.deletingLastPathComponent().appendingPathComponent("operation-\(dpi)-\(UUID()).pdf")
            defer { try? FileManager.default.removeItem(at: destination) }
            let info = NSPrintInfo(dictionary: [:])
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = destination
            guard let printJob = doc.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: false),
                  printJob.printInfo.jobDisposition == .save,
                  printJob.printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL == destination else {
                throw PDFUnsupported("local operation required")
            }
            printJob.showsPrintPanel = false
            printJob.showsProgressPanel = false
            guard printJob.run(), let result = CGPDFDocument(destination as CFURL), result.numberOfPages == 1,
                  let printed = result.page(at: 1), let bitmap = CGContext(data: nil, width: 256, height: 256,
                      bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue), let pixels = bitmap.data else {
                throw PDFUnsupported("protected local print")
            }
            let bounds = CGRect(x: 0, y: 0, width: 256, height: 256)
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(bounds)
            bitmap.concatenate(printed.getDrawingTransform(.mediaBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
            bitmap.drawPDFPage(printed)
            let ink = UnsafeBufferPointer(start: pixels.assumingMemoryBound(to: UInt8.self), count: 256 * 256).filter { $0 < 64 }
            precondition(ink.count > 500 && ink.count < 20_000)
            print("Verified protected host print at \(dpi) DPI")
        }
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        guard let doc = PDFDocument(url: file), let second = PDFDocument(url: file) else {
            throw PDFUnsupported("print sample")
        }
        let scheduler = PDFRenderScheduler(limit: 1 << 20, concurrency: 1)
        let a = UUID(), b = UUID()
        let first = scheduler.open(doc, owner: a)
        let other = scheduler.open(second, owner: b)
        precondition(first != other && scheduler.open(doc, owner: b) == first)
        let key = PDFRenderIdentity(url: file.standardizedFileURL, generation: "v1", revision: nil, fingerprint: "same")
        let shared = scheduler.open(doc, owner: a, verified: key)
        precondition(shared != first && scheduler.open(second, owner: b, verified: key) == shared)
        scheduler.close(shared, owner: a)
        scheduler.close(shared, owner: b)
        scheduler.close(first, owner: a)
        scheduler.close(first, owner: b)
        scheduler.close(other, owner: b)
        let job = try ReaderPDFPrintJob(title: "Vector")
        try await job.prepare(doc)
        let printed = try PDFReadingSnapshot(data: Data(contentsOf: job.url))
        let text = try printed.text(1)
        precondition(printed.count == doc.pageCount && !text.text.isEmpty)
        print("Verified independent host print and cache isolation on \(doc.pageCount) pages")
    }
}
