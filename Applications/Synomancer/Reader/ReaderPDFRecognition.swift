import CoreGraphics
import Foundation
import PDFCore
import class PDFRenderer.PDFMetalDocument
import Vision

struct ReaderPDFRecognizedLine: Codable, Equatable, Identifiable, Sendable {
    struct Correction: Codable, Equatable, Sendable {
        let originalText: String
        let updatedAt: Date
    }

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
    var correction: Correction?

    var ocrLine: PDFOCRLine {
        let start = baseline?.start ?? CGPoint(x: bounds.minX, y: bounds.minY + bounds.height * 0.15)
        return PDFOCRLine(text: text, start: start, end: baseline?.end ?? CGPoint(x: bounds.maxX, y: start.y),
                          height: baseline?.height ?? bounds.height)
    }

    func correcting(_ replacement: String, at date: Date = .now) -> Self? {
        let value = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf16.count <= 4_096, !value.contains(where: \.isNewline) else { return nil }
        guard !value.utf8.elementsEqual(text.utf8) else { return self }
        let count = value.count
        let remapped = glyphs.flatMap { original -> [Glyph]? in
            guard !original.isEmpty else { return nil }
            var offset = 0
            return value.enumerated().map { index, character in
                let length = character.utf16.count
                let range = offset..<(offset + length)
                offset += length
                let donor = original[min(original.count - 1, index * original.count / count)]
                return Glyph(range: range, bounds: donor.bounds)
            }
        }
        return .init(id: id, pageID: pageID, text: value, bounds: bounds, baseline: baseline, confidence: nil,
                     glyphs: remapped, correction: .init(originalText: correction?.originalText ?? text, updatedAt: date))
    }
}

struct ReaderPDFRecognitionTarget: Sendable {
    let pageID: String
    let index: Int
    let region: CGRect?
}

struct ReaderPDFRecognitionProfile: Equatable, Sendable {
    let languages: [String]
    let revision: Int
    // Version 4 uses independent word geometry for native-text filtering.
    var cacheVersion = 4

    var cacheIdentifier: String { "\(cacheVersion):\(revision):\(languages.joined(separator: ","))" }

    var fallbacks: [Self] {
        guard cacheVersion > 1 else { return [] }
        return (1..<cacheVersion).reversed().map { .init(languages: languages, revision: revision, cacheVersion: $0) }
    }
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
    private let document: CGPDFDocument

    init(source: URL, password: String?) throws {
        try Task.checkCancellation()
        guard let document = CGPDFDocument(source as CFURL), document.isEncrypted else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        if !document.isUnlocked, let password, !password.utf8.contains(0) {
            _ = password.withCString { document.unlockWithPassword($0) }
        }
        guard document.isUnlocked, document.allowsCopying else { throw ReaderFailure.unsupportedPDFEdit }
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
        guard let document = CGPDFDocument(source as CFURL), !document.isEncrypted else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        return try recognize(in: document, target: target, profile: profile)
    }

    fileprivate static func recognize(in document: CGPDFDocument, target: ReaderPDFRecognitionTarget,
                                      profile: ReaderPDFRecognitionProfile)
        throws -> [ReaderPDFRecognizedLine] {
        try Task.checkCancellation()
        guard document.isUnlocked, document.allowsCopying,
              (0..<document.numberOfPages).contains(target.index),
              let page = document.page(at: target.index + 1) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let image = try makeImage(page, region: target.region)
        let lines = try scan(image, target: target, profile: profile)
        guard !lines.isEmpty else { return [] }
        let native: [NativeTextRun]
        do { native = try nativeTextRuns(on: page, in: image.target) }
        catch is PDFUnsupported {
            // An unsupported operator cannot prove a Vision result is redundant.
            try Task.checkCancellation()
            return lines
        }
        return lines.flatMap { scannedFragments(of: $0, native: native) }
    }

    // Whole-book translation calls this only when it has no usable native lines.
    // Filtering Vision results against another text layer would drop the only copy.
    static func translationScan(in document: CGPDFDocument, target: ReaderPDFRecognitionTarget,
                                profile: ReaderPDFRecognitionProfile) throws -> [ReaderPDFRecognizedLine] {
        try Task.checkCancellation()
        guard !document.isEncrypted, document.isUnlocked, document.allowsCopying,
              (0..<document.numberOfPages).contains(target.index),
              let page = document.page(at: target.index + 1) else { throw ReaderFailure.unsupportedPDFEdit }
        return try scan(makeImage(page, region: target.region), target: target, profile: profile)
    }

    private static func scan(_ image: PageImage, target: ReaderPDFRecognitionTarget,
                             profile: ReaderPDFRecognitionProfile) throws -> [ReaderPDFRecognizedLine] {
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
            let line = ReaderPDFRecognizedLine(pageID: target.pageID, text: text, bounds: coordinates,
                                               baseline: baseline, confidence: candidate.confidence, glyphs: glyphs)
            lines.append(line)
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

    private struct NativeTextRun {
        let text: String
        let bounds: CGRect
    }

    private static func nativeTextRuns(on page: CGPDFPage, in region: CGRect) throws -> [NativeTextRun] {
        try nativeTextRuns(PDFReadingPage.nativeWords(on: page), in: region)
    }

    @concurrent static func recognizeForViewer(_ input: PDFOCRInput) async throws -> [PDFOCRLine] {
        let rect = CGRect(x: 0, y: 0, width: input.image.width, height: input.image.height).applying(input.toPage)
        let image = PageImage(bitmap: input.image, target: rect, toPage: input.toPage)
        let target = ReaderPDFRecognitionTarget(pageID: String(input.page), index: input.page - 1, region: nil)
        let languages = UserDefaults.standard.string(forKey: "readerPDFRecognitionLanguages") ?? ""
        let profile = profile(for: languages.split(separator: ",").map(String.init))
        let lines = try scan(image, target: target, profile: profile)
        let native = nativeTextRuns(input.words, in: rect)
        return lines.flatMap { scannedFragments(of: $0, native: native) }.map(\.ocrLine)
    }

    private static func nativeTextRuns(_ words: [PDFReadingLine], in region: CGRect) -> [NativeTextRun] {
        words.compactMap { word in
            guard word.bounds.intersects(region), !word.text.contains("\u{fffd}") else { return nil }
            return NativeTextRun(text: normalized(word.text), bounds: word.bounds)
        }
    }

    private static func scannedFragments(of line: ReaderPDFRecognizedLine, native: [NativeTextRun])
        -> [ReaderPDFRecognizedLine] {
        let nativeRuns = native.filter { $0.bounds.intersects(line.bounds) }
        guard !nativeRuns.isEmpty else { return [line] }
        guard let glyphs = line.glyphs, !glyphs.isEmpty else {
            return matchesNative(line.text, in: nativeRuns.map(\.text).joined()) ? [] : [line]
        }
        let horizontal = line.baseline.map { abs($0.end.x - $0.start.x) >= abs($0.end.y - $0.start.y) }
            ?? (line.bounds.width >= line.bounds.height)
        func dimensions(_ rect: CGRect) -> (along: CGFloat, across: CGFloat) {
            horizontal ? (rect.width, rect.height) : (rect.height, rect.width)
        }

        // Vision may extend word boxes into the whitespace beside native text. An exact
        // word match can use the smaller box as its reference, with overlap still required.
        var nativeOffsets = IndexSet()
        var remaining = glyphs[...]
        let source = line.text
        for token in source.split(whereSeparator: \.isWhitespace) {
            let range = NSRange(token.startIndex..<token.endIndex, in: source)
            remaining = remaining.drop(while: { $0.range.upperBound <= range.location })
            let wordGlyphs = remaining.prefix(while: { $0.range.lowerBound < NSMaxRange(range) })
            let box = wordGlyphs.reduce(CGRect.null) { $0.union($1.bounds) }
            guard !box.isEmpty else { continue }
            let word = normalized(String(token))
            let recognized = dimensions(box)
            if nativeRuns.contains(where: { run in
                guard run.text == word, !word.isEmpty else { return false }
                let intersection = run.bounds.intersection(box)
                guard !intersection.isEmpty else { return false }
                let covered = dimensions(intersection)
                let authored = dimensions(run.bounds)
                return covered.along >= 0.75 * min(authored.along, recognized.along)
                    && covered.across >= 0.45 * min(authored.across, recognized.across)
            }) {
                nativeOffsets.insert(integersIn: range.location..<NSMaxRange(range))
            }
        }

        // Keep the stricter geometric check for glyphs without an exact native word match.
        func belongsToNativeText(_ glyph: ReaderPDFRecognizedLine.Glyph) -> Bool {
            if nativeOffsets.contains(glyph.range.lowerBound) { return true }
            let recognized = dimensions(glyph.bounds)
            return nativeRuns.contains { native in
                let intersection = native.bounds.intersection(glyph.bounds)
                guard !intersection.isEmpty else { return false }
                let covered = dimensions(intersection)
                return covered.along >= 0.78 * recognized.along && covered.across >= 0.45 * recognized.across
            }
        }

        var fragments: [ReaderPDFRecognizedLine] = []
        var scanned: [ReaderPDFRecognizedLine.Glyph] = []
        var foundNative = false
        for glyph in glyphs {
            if belongsToNativeText(glyph) {
                foundNative = true
                if let fragment = fragment(of: line, glyphs: scanned) { fragments.append(fragment) }
                scanned.removeAll(keepingCapacity: true)
            } else {
                scanned.append(glyph)
            }
        }
        guard foundNative else { return [line] }
        if let fragment = fragment(of: line, glyphs: scanned) { fragments.append(fragment) }
        return fragments
    }

    #if READER_LIBRARY_TESTS
    static func scannedFragments(of line: ReaderPDFRecognizedLine, on page: CGPDFPage) throws -> [ReaderPDFRecognizedLine] {
        try scannedFragments(of: line, native: nativeTextRuns(on: page, in: line.bounds))
    }
    #endif

    private static func fragment(of line: ReaderPDFRecognizedLine, glyphs: [ReaderPDFRecognizedLine.Glyph])
        -> ReaderPDFRecognizedLine? {
        guard let first = glyphs.first, let last = glyphs.last else { return nil }
        let start = first.range.lowerBound
        let range = start..<last.range.upperBound
        let bounds = glyphs.reduce(CGRect.null) { $0.union($1.bounds) }
        let baseline = line.baseline.flatMap { original -> ReaderPDFRecognizedLine.Baseline? in
            let dx = original.end.x - original.start.x
            let dy = original.end.y - original.start.y
            let length = hypot(dx, dy)
            guard length > 0 else { return nil }
            let x = dx / length
            let y = dy / length
            let center = (bounds.midX - original.start.x) * x + (bounds.midY - original.start.y) * y
            let radius = (bounds.width * abs(x) + bounds.height * abs(y)) / 2
            let lower = max(0, center - radius)
            let upper = min(length, center + radius)
            guard upper > lower else { return nil }
            return .init(start: CGPoint(x: original.start.x + x * lower, y: original.start.y + y * lower),
                         end: CGPoint(x: original.start.x + x * upper, y: original.start.y + y * upper),
                         height: original.height)
        }
        return .init(pageID: line.pageID, text: (line.text as NSString).substring(with: NSRange(range)),
                     bounds: bounds, baseline: baseline, confidence: line.confidence, glyphs: glyphs.map {
                         .init(range: ($0.range.lowerBound - start)..<($0.range.upperBound - start), bounds: $0.bounds)
                     })
    }

    static func matchesNative(_ text: String, in source: String) -> Bool {
        let recognized = normalized(text)
        let native = normalized(source)
        return !recognized.isEmpty && native.contains(recognized)
    }

    private static func makeRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        return request
    }

    static func sameLine(_ first: ReaderPDFRecognizedLine, _ second: ReaderPDFRecognizedLine) -> Bool {
        first.pageID == second.pageID
            && normalized(first.correction?.originalText ?? first.text) == normalized(second.correction?.originalText ?? second.text)
            && overlap(first.bounds, second.bounds) > 0.65
    }

    static func merge(_ lines: [ReaderPDFRecognizedLine], adding updates: [ReaderPDFRecognizedLine],
                      includingNewLines: Bool = true) -> [ReaderPDFRecognizedLine] {
        var result = lines
        for candidate in updates {
            if let existing = result.firstIndex(where: { sameLine($0, candidate) }) {
                if let correction = candidate.correction,
                   correction.updatedAt > (result[existing].correction?.updatedAt ?? .distantPast) {
                    result[existing] = candidate
                } else if result[existing].glyphs?.isEmpty != false, candidate.glyphs?.isEmpty == false,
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

    static func rasterGeometry(_ page: CGPDFPage, region: CGRect?, maxSide: CGFloat = 2600) throws -> RasterGeometry {
        let crop = page.getBoxRect(.cropBox)
        let target = crop.intersection(region ?? crop)
        guard !target.isEmpty, !target.isNull,
              crop.width.isFinite, crop.height.isFinite, !crop.isEmpty else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let rotation = normalizedRotation(page.rotationAngle)
        let sideways = rotation == 90 || rotation == 270
        let scale = min(2.8, maxSide / max(crop.width, crop.height))
        guard scale > 0 else { throw ReaderFailure.unsupportedPDFEdit }
        let width = max(1, Int((sideways ? crop.height : crop.width) * scale))
        let height = max(1, Int((sideways ? crop.width : crop.height) * scale))
        let fullRaster = CGRect(x: 0, y: 0, width: width, height: height)
        let pageToFull = try PDFMetalDocument.bodyTransform(page, fitting: fullRaster)
        guard pageToFull.isInvertible else { throw ReaderFailure.unsupportedPDFEdit }
        let targetPixels = target.applying(pageToFull).intersection(fullRaster)
        guard !targetPixels.isEmpty, !targetPixels.isNull else { throw ReaderFailure.unsupportedPDFEdit }
        let raster = targetPixels.integral
        let pixels = CGRect(origin: .zero, size: raster.size)
        let offset = CGAffineTransform(translationX: -raster.minX, y: -raster.minY)
        return RasterGeometry(target: target, pixels: pixels, clip: targetPixels.applying(offset),
                              pageToBitmap: pageToFull.concatenating(offset))
    }

    static func figureBitmap(_ page: CGPDFPage, region: CGRect) throws -> CGImage {
        try makeImage(page, region: region, maxSide: 2048).bitmap
    }

    private static func makeImage(_ page: CGPDFPage, region: CGRect?, maxSide: CGFloat = 2600) throws -> PageImage {
        let geometry = try rasterGeometry(page, region: region, maxSide: maxSide)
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
        try PDFMetalDocument.drawBody(page, in: surface)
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
