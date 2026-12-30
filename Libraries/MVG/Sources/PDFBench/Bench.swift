import Foundation
import Metal
import PDFKit
import PDFRenderer

@main struct Bench {
    private enum Comparison: String { case quartz, mvg }
    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    static func quartz(_ page: CGPDFPage, _ geometry: PageGeometry, _ w: Int, _ h: Int) throws -> Data {
        var bytes = Data(count: w * h * 4)
        try bytes.withUnsafeMutableBytes { buf in
            guard
                let ctx = CGContext(
                    data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { throw PDFUnsupported("bitmap") }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: CGFloat(w) / geometry.size.width, y: -CGFloat(h) / geometry.size.height)
            ctx.concatenate(geometry.userToPage)
            ctx.drawPDFPage(page)
        }
        return bytes
    }
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 6, let backend = Comparison(rawValue: args[1]), let scale = Double(args[3]),
            (0.25...4).contains(scale)
        else {
            throw PDFUnsupported("PDFBench quartz|mvg file scale pages output-directory")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        let dir = URL(fileURLWithPath: args[5])
        guard let doc = CGPDFDocument(CGDataProvider(data: data as CFData)!) else { throw PDFUnsupported("document") }
        let native = try PDFDocumentRef(data: data)
        let pages =
            args[4] == "all" ? Array(1...doc.numberOfPages) : args[4].split(separator: ",").compactMap { Int($0) }
        guard !pages.isEmpty, pages.allSatisfy({ $0 > 0 && $0 <= doc.numberOfPages }) else {
            throw PDFUnsupported("page list")
        }
        if backend == .mvg, ProcessInfo.processInfo.environment["PDF_BENCH_PREWARM"] == "1" {
            let warm = now()
            try await PDFMetalDocument.waitForPrewarm()
            print("prewarm", now() - warm)
        }
        let start = now()
        let renderer = backend == .mvg ? try PDFMetalDocument(data: data) : nil
        print("setup", now() - start)
        var failed = 0
        for n in pages {
            do {
                guard let page = doc.page(at: n), let ref = native.page(at: n) else { throw PDFUnsupported("index") }
                let geometry = try PageGeometry(ref)
                let w = Int(ceil(geometry.size.width * scale))
                let h = Int(ceil(geometry.size.height * scale))
                guard w * h <= 16_000_000 else { throw PDFUnsupported("pixel limit") }
                let file = dir.appendingPathComponent("\(n).bgra")
                var times = [Double]()
                var bytes = Data()
                for pass in 0..<4 {
                    let t = now()
                    if let renderer {
                        let tile = try await renderer.render(page: n, pixels: CGSize(width: w, height: h))
                        times.append(now() - t)
                        if pass == 3 {
                            bytes = Data(count: w * h * 4)
                            bytes.withUnsafeMutableBytes {
                                tile.texture.getBytes(
                                    $0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h),
                                    mipmapLevel: 0)
                            }
                        }
                    } else {
                        bytes = try autoreleasepool { try quartz(page, geometry, w, h) }
                        times.append(now() - t)
                    }
                }
                var sum = 0
                var changed = 0
                var referenceInk = 0
                var renderedInk = 0
                if renderer != nil {
                    let ref = try Data(contentsOf: file, options: .mappedIfSafe)
                    guard ref.count == bytes.count else { throw PDFUnsupported("baseline dimensions") }
                    ref.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
                        bytes.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                            for i in stride(from: 0, to: bytes.count, by: 4) {
                                var worst = 0
                                for c in 0..<3 {
                                    referenceInk += 255 - Int(a[i + c])
                                    renderedInk += 255 - Int(b[i + c])
                                    let d = abs(Int(b[i + c]) - Int(a[i + c]))
                                    sum += d
                                    worst = max(worst, d)
                                }
                                if worst > 32 { changed += 1 }
                            }
                        }
                    }
                    try bytes.write(to: file.appendingPathExtension("mvg"))
                } else {
                    try bytes.write(to: file)
                }
                print(
                    "page", n, w, h, times[0], times.dropFirst().sorted()[1], Double(sum) / Double(w * h * 3),
                    Double(changed) / Double(w * h), referenceInk, renderedInk)
            } catch {
                print("rejected", n, error)
                failed += 1
            }
        }
        var r = rusage()
        getrusage(RUSAGE_SELF, &r)
        print("peakRSS", r.ru_maxrss)
        if let renderer {
            let u = await renderer.usage()
            print("peakMVG", u.peakCPUBytes, u.peakGPUBytes)
        } else if let reader = PDFKit.PDFDocument(data: data) {
            for n in pages {
                try (reader.page(at: n - 1)?.string ?? "").write(
                    to: dir.appendingPathComponent("\(n).txt"), atomically: true, encoding: .utf8)
            }
        }
        if failed > 0 { exit(1) }
    }
}
