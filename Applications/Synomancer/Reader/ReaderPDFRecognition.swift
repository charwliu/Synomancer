import CoreGraphics
import Foundation
import PDFKit
import Vision

struct ReaderPDFRecognizedLine: Codable, Equatable, Identifiable, Sendable {
    struct Baseline: Codable, Equatable, Sendable {
        let start: CGPoint
        let end: CGPoint
        let height: CGFloat
    }

    struct Glyph: Codable, Equatable, Sendable {
        let range: Range<Int>
        let bounds: CGRect
    }

    var id = UUID()
    let pageID: String
    let text: String
    let bounds: CGRect
    var baseline: Baseline?
    var confidence: Float?
    var glyphs: [Glyph]?
}

struct ReaderPDFRecognitionTarget: Sendable {
    let pageID: String
    let index: Int
    let region: CGRect?
}

struct ReaderPDFRecognitionProfile: Equatable, Sendable {
    let languages: [String]
    let revision: Int

    var cacheIdentifier: String { "1:\(revision):\(languages.joined(separator: ","))" }
}

struct ReaderPDFRecognitionCacheKey: Sendable {
    let fingerprint: String
    let target: ReaderPDFRecognitionTarget
    let profile: ReaderPDFRecognitionProfile

    var regionIdentifier: String {
        guard let region = target.region else { return "" }
        return [region.minX, region.minY, region.width, region.height]
            .map { String($0 == 0 ? 0 : Double($0).bitPattern, radix: 16) }
            .joined(separator: ":")
    }
}

actor ReaderPDFSessionRecognition {
    private let document: PDFDocument

    init(source: URL, password: String?) throws {
        try Task.checkCancellation()
        guard let document = PDFDocument(url: source), document.isEncrypted else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        if document.isLocked, let password { _ = document.unlock(withPassword: password) }
        guard !document.isLocked, document.allowsCopying else { throw ReaderFailure.unsupportedPDFEdit }
        self.document = document
    }

    func recognize(target: ReaderPDFRecognitionTarget, languages: [String]) throws -> [ReaderPDFRecognizedLine] {
        try recognize(target: target, profile: ReaderPDFRecognition.profile(for: languages))
    }

    func recognize(target: ReaderPDFRecognitionTarget, profile: ReaderPDFRecognitionProfile) throws -> [ReaderPDFRecognizedLine] {
        try autoreleasepool { try ReaderPDFRecognition.recognize(in: document, target: target, profile: profile) }
    }
}

enum ReaderPDFRecognition {
    static let preferredLanguages = ["zh-Hans", "en-US"]
    private static let configuration = {
        let request = makeRequest()
        return (available: (try? request.supportedRecognitionLanguages()) ?? [],
                systemDefault: request.recognitionLanguages, revision: request.revision)
    }()

    static var availableLanguages: [String] { configuration.available }

    static func profile(for requested: [String]) -> ReaderPDFRecognitionProfile {
        let available = Set(configuration.available)
        var seen = Set<String>()
        let selected = requested.filter { available.contains($0) && seen.insert($0).inserted }
        let preferred = preferredLanguages.filter(available.contains)
        let fallback = preferred.isEmpty ? configuration.systemDefault : preferred
        return .init(languages: selected.isEmpty ? fallback : selected, revision: configuration.revision)
    }

    static func recognize(source: URL, target: ReaderPDFRecognitionTarget, languages: [String])
        throws -> [ReaderPDFRecognizedLine] {
        try recognize(source: source, target: target, profile: profile(for: languages))
    }

    static func recognize(source: URL, target: ReaderPDFRecognitionTarget, profile: ReaderPDFRecognitionProfile)
        throws -> [ReaderPDFRecognizedLine] {
        guard let document = PDFDocument(url: source), !document.isEncrypted else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        return try recognize(in: document, target: target, profile: profile)
    }

    fileprivate static func recognize(in document: PDFDocument, target: ReaderPDFRecognitionTarget,
                                      profile: ReaderPDFRecognitionProfile)
        throws -> [ReaderPDFRecognizedLine] {
        try Task.checkCancellation()
        guard !document.isLocked, document.allowsCopying,
              (0..<document.pageCount).contains(target.index),
              let page = document.page(at: target.index), let cgPage = page.pageRef else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let image = try makeImage(cgPage, region: target.region)
        try Task.checkCancellation()
        let request = makeRequest()
        request.revision = profile.revision
        request.automaticallyDetectsLanguage = profile.languages.count > 1
        if !profile.languages.isEmpty { request.recognitionLanguages = profile.languages }
        let handler = VNImageRequestHandler(cgImage: image.bitmap)
        try handler.perform([request])
        try Task.checkCancellation()
        var lines: [ReaderPDFRecognizedLine] = []
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            guard let textStart = candidate.string.firstIndex(where: { !$0.isWhitespace }),
                  let last = candidate.string.lastIndex(where: { !$0.isWhitespace }) else { continue }
            let visible = candidate.string[textStart...last]
            let text = String(visible)
            let box = observation.boundingBox
            let pixels = CGRect(x: box.minX * CGFloat(image.bitmap.width), y: box.minY * CGFloat(image.bitmap.height),
                                width: box.width * CGFloat(image.bitmap.width), height: box.height * CGFloat(image.bitmap.height))
            let coordinates = pixels.applying(image.toPage).intersection(image.target)
            guard !coordinates.isNull, !coordinates.isEmpty else { continue }
            if hasNativeText(text, in: coordinates, on: page) { continue }
            let textPixels = pixels.intersection(image.target.applying(image.toPage.inverted()))
            let start = CGPoint(x: textPixels.minX, y: textPixels.minY + textPixels.height * 0.15)
                .applying(image.toPage)
            let end = CGPoint(x: textPixels.maxX, y: textPixels.minY + textPixels.height * 0.15)
                .applying(image.toPage)
            let bottom = CGPoint(x: textPixels.minX, y: textPixels.minY).applying(image.toPage)
            let top = CGPoint(x: textPixels.minX, y: textPixels.maxY).applying(image.toPage)
            let baseline = ReaderPDFRecognizedLine.Baseline(
                start: start, end: end, height: hypot(top.x - bottom.x, top.y - bottom.y))
            let glyphs = try locateGlyphs(in: visible, candidate: candidate, image: image)
            lines.append(ReaderPDFRecognizedLine(pageID: target.pageID, text: text, bounds: coordinates,
                                                 baseline: baseline, confidence: candidate.confidence, glyphs: glyphs))
        }
        return lines
    }

    private static func locateGlyphs(in visible: Substring, candidate: VNRecognizedText,
                                     image: PageImage) throws -> [ReaderPDFRecognizedLine.Glyph] {
        var offset = 0
        var glyphs: [ReaderPDFRecognizedLine.Glyph] = []
        for index in visible.indices {
            try Task.checkCancellation()
            let next = visible.index(after: index)
            let length = visible[index..<next].utf16.count
            defer { offset += length }
            guard !visible[index].isWhitespace,
                  let observation = try? candidate.boundingBox(for: index..<next) else { continue }
            let box = observation.boundingBox
            let pixels = CGRect(x: box.minX * CGFloat(image.bitmap.width), y: box.minY * CGFloat(image.bitmap.height),
                                width: box.width * CGFloat(image.bitmap.width), height: box.height * CGFloat(image.bitmap.height))
            let bounds = pixels.applying(image.toPage).intersection(image.target)
            guard !bounds.isNull, !bounds.isEmpty, !bounds.isInfinite else { continue }
            glyphs.append(.init(range: offset..<(offset + length), bounds: bounds))
        }
        return glyphs
    }

    static func hasNativeText(_ text: String, in bounds: CGRect, on page: PDFPage) -> Bool {
        let recognized = normalized(text)
        let native = normalized(page.selection(for: bounds.insetBy(dx: -2, dy: -2))?.string ?? "")
        return !recognized.isEmpty && !native.isEmpty &&
            (native.contains(recognized) || Double(native.count) / Double(recognized.count) >= 0.6)
    }

    private static func makeRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        return request
    }

    static func matches(_ line: ReaderPDFRecognizedLine, query: String) -> Bool {
        let needle = normalized(query)
        return !needle.isEmpty && normalized(line.text).contains(needle)
    }

    static func sameLine(_ first: ReaderPDFRecognizedLine, _ second: ReaderPDFRecognizedLine) -> Bool {
        first.pageID == second.pageID && normalized(first.text) == normalized(second.text)
            && overlap(first.bounds, second.bounds) > 0.65
    }

    static func merge(_ lines: [ReaderPDFRecognizedLine], adding updates: [ReaderPDFRecognizedLine],
                      includingNewLines: Bool = true) -> [ReaderPDFRecognizedLine] {
        var result = lines
        for candidate in updates {
            if let existing = result.firstIndex(where: { sameLine($0, candidate) }) {
                if result[existing].glyphs?.isEmpty != false, candidate.glyphs?.isEmpty == false,
                   result[existing].text.utf8.elementsEqual(candidate.text.utf8) {
                    result[existing].glyphs = candidate.glyphs
                }
            } else if includingNewLines {
                result.append(candidate)
            }
        }
        return result
    }

    private struct PageImage {
        let bitmap: CGImage
        let target: CGRect
        let toPage: CGAffineTransform
    }

    struct RasterGeometry {
        let target: CGRect
        let pixels: CGRect
        let clip: CGRect
        let pageToBitmap: CGAffineTransform
    }

    static func rasterGeometry(_ page: CGPDFPage, region: CGRect?) throws -> RasterGeometry {
        let crop = page.getBoxRect(.cropBox)
        let target = crop.intersection(region ?? crop)
        guard !target.isEmpty, !target.isNull,
              crop.width.isFinite, crop.height.isFinite, !crop.isEmpty else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let rotation = normalizedRotation(page.rotationAngle)
        let sideways = rotation == 90 || rotation == 270
        let scale = min(2.8, 2_600 / max(crop.width, crop.height))
        guard scale > 0 else { throw ReaderFailure.unsupportedPDFEdit }
        let width = max(1, Int((sideways ? crop.height : crop.width) * scale))
        let height = max(1, Int((sideways ? crop.width : crop.height) * scale))
        let fullRaster = CGRect(x: 0, y: 0, width: width, height: height)
        let pageToFull = page.getDrawingTransform(.cropBox, rect: fullRaster, rotate: 0, preserveAspectRatio: true)
        guard pageToFull.isInvertible else { throw ReaderFailure.unsupportedPDFEdit }
        let targetPixels = target.applying(pageToFull).intersection(fullRaster)
        guard !targetPixels.isEmpty, !targetPixels.isNull else { throw ReaderFailure.unsupportedPDFEdit }
        let raster = targetPixels.integral
        let pixels = CGRect(origin: .zero, size: raster.size)
        let offset = CGAffineTransform(translationX: -raster.minX, y: -raster.minY)
        return RasterGeometry(target: target, pixels: pixels, clip: targetPixels.applying(offset),
                              pageToBitmap: pageToFull.concatenating(offset))
    }

    private static func makeImage(_ page: CGPDFPage, region: CGRect?) throws -> PageImage {
        let geometry = try rasterGeometry(page, region: region)
        guard let surface = CGContext(data: nil, width: Int(geometry.pixels.width), height: Int(geometry.pixels.height),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        surface.setFillColor(CGColor(gray: 1, alpha: 1))
        surface.fill(geometry.pixels)
        surface.clip(to: geometry.clip)
        surface.concatenate(geometry.pageToBitmap)
        surface.drawPDFPage(page)
        guard let bitmap = surface.makeImage() else { throw ReaderFailure.unsupportedPDFEdit }
        return PageImage(bitmap: bitmap, target: geometry.target, toPage: geometry.pageToBitmap.inverted())
    }

    static func normalizedRotation(_ value: Int32) -> Int32 { ((value % 360) + 360) % 360 }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace).joined()
    }

    private static func overlap(_ first: CGRect, _ second: CGRect) -> Double {
        let common = first.intersection(second)
        guard !common.isNull, !common.isEmpty else { return 0 }
        return Double(common.width * common.height / min(first.width * first.height, second.width * second.height))
    }
}

private extension CGAffineTransform {
    var isInvertible: Bool {
        let determinant = a * d - b * c
        return determinant.isFinite && determinant != 0
    }
}
