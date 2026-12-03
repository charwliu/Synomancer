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

    var id = UUID()
    let pageID: String
    let text: String
    let bounds: CGRect
    var baseline: Baseline?
}

struct ReaderPDFRecognitionTarget: Sendable {
    let pageID: String
    let index: Int
    let region: CGRect?
}

enum ReaderPDFRecognition {
    static let preferredLanguages = ["zh-Hans", "en-US"]

    static func recognize(source: URL, target: ReaderPDFRecognitionTarget, languages: [String])
        throws -> [ReaderPDFRecognizedLine] {
        guard let document = PDFDocument(url: source), !document.isEncrypted, document.allowsCopying,
              (0..<document.pageCount).contains(target.index),
              let page = document.page(at: target.index), let cgPage = page.pageRef else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let image = try makeImage(cgPage, region: target.region)
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let supported = Set(try request.supportedRecognitionLanguages())
        let selected = languages.filter(supported.contains)
        if !selected.isEmpty { request.recognitionLanguages = selected }
        let handler = VNImageRequestHandler(cgImage: image.bitmap)
        try handler.perform([request])
        try Task.checkCancellation()
        var lines: [ReaderPDFRecognizedLine] = []
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let box = observation.boundingBox
            let pixels = CGRect(x: box.minX * CGFloat(image.bitmap.width), y: box.minY * CGFloat(image.bitmap.height),
                                width: box.width * CGFloat(image.bitmap.width), height: box.height * CGFloat(image.bitmap.height))
            let coordinates = pixels.applying(image.toPage).intersection(image.target)
            guard !coordinates.isNull, !coordinates.isEmpty else { continue }
            let existing = page.selection(for: coordinates.insetBy(dx: -2, dy: -2))?.string ?? ""
            let recognized = normalized(text)
            let native = normalized(existing)
            if !recognized.isEmpty && !native.isEmpty &&
                (native.contains(recognized) || Double(native.count) / Double(recognized.count) >= 0.6) {
                continue
            }
            let textPixels = pixels.intersection(image.target.applying(image.toPage.inverted()))
            let start = CGPoint(x: textPixels.minX, y: textPixels.minY + textPixels.height * 0.15)
                .applying(image.toPage)
            let end = CGPoint(x: textPixels.maxX, y: textPixels.minY + textPixels.height * 0.15)
                .applying(image.toPage)
            let bottom = CGPoint(x: textPixels.minX, y: textPixels.minY).applying(image.toPage)
            let top = CGPoint(x: textPixels.minX, y: textPixels.maxY).applying(image.toPage)
            let baseline = ReaderPDFRecognizedLine.Baseline(
                start: start, end: end, height: hypot(top.x - bottom.x, top.y - bottom.y))
            lines.append(ReaderPDFRecognizedLine(pageID: target.pageID, text: text, bounds: coordinates,
                                                 baseline: baseline))
        }
        return lines
    }

    static func matches(_ line: ReaderPDFRecognizedLine, query: String) -> Bool {
        let needle = normalized(query)
        return !needle.isEmpty && normalized(line.text).contains(needle)
    }

    static func merge(_ lines: [ReaderPDFRecognizedLine], adding updates: [ReaderPDFRecognizedLine])
        -> [ReaderPDFRecognizedLine] {
        var result = lines
        for candidate in updates {
            if !result.contains(where: {
                $0.pageID == candidate.pageID && normalized($0.text) == normalized(candidate.text)
                    && overlap($0.bounds, candidate.bounds) > 0.65
            }) {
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

    private static func makeImage(_ page: CGPDFPage, region: CGRect?) throws -> PageImage {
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
        let pixels = CGRect(x: 0, y: 0, width: width, height: height)
        guard let surface = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let transform = page.getDrawingTransform(.cropBox, rect: pixels, rotate: 0, preserveAspectRatio: true)
        guard transform.isInvertible else { throw ReaderFailure.unsupportedPDFEdit }
        let clip = target.applying(transform).intersection(pixels)
        guard !clip.isEmpty, !clip.isNull else { throw ReaderFailure.unsupportedPDFEdit }
        surface.setFillColor(CGColor(gray: 1, alpha: 1))
        surface.fill(pixels)
        surface.clip(to: clip)
        surface.concatenate(transform)
        surface.drawPDFPage(page)
        guard let bitmap = surface.makeImage() else { throw ReaderFailure.unsupportedPDFEdit }
        return PageImage(bitmap: bitmap, target: target, toPage: transform.inverted())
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
