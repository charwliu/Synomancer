import CoreGraphics
import Foundation

/// Ink paths for stretched SVG text, in PDF page coordinates. The paths are
/// read from the painted content itself, so they survive closing the book.
public struct EBookPDFTextContours {
    private let glyphs: [CGPath]

    public init?(page: CGPDFPage) {
        var root: CGPDFDictionaryRef?
        guard let catalog = page.document?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "StructTreeRoot", &root),
              let glyphs = Scanner().read(page), !glyphs.isEmpty else { return nil }
        self.glyphs = glyphs
    }

    /// Resolve each visual line independently. A union of line bounds can
    /// include unrelated glyphs between columns or inside a bend.
    public static func highlight(lines: [CGRect], contours: Self?) -> (ink: CGPath?, boxes: [CGRect]) {
        let ink = CGMutablePath()
        var boxes: [CGRect] = []
        for line in lines {
            if let path = contours?.highlight(in: line) { ink.addPath(path) }
            else { boxes.append(line) }
        }
        return (ink.isEmpty ? nil : ink, boxes)
    }

    /// PDFKit returns the height of the whole line even for a single letter.
    /// Use the ink center to avoid picking up neighboring overhangs.
    public func highlight(in selection: CGRect) -> CGPath? {
        guard !selection.isEmpty, !selection.isInfinite else { return nil }
        let result = CGMutablePath()
        var margin = min(selection.width, selection.height)
        for glyph in glyphs {
            let box = glyph.boundingBoxOfPath
            guard selection.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
            result.addPath(glyph)
            // On a steep bend, the reported advance can be narrower than
            // the rotated ink. Allow overhang by one glyph, not a whole line.
            margin = max(margin, box.width, box.height)
        }
        guard !result.isEmpty else { return nil }
        // Reject mixed selections and unrelated page artwork. PDFKit should
        // keep the native highlight when only part of the hit has contours.
        let bounds = result.boundingBoxOfPath
        guard selection.insetBy(dx: -margin, dy: -margin).contains(bounds),
              bounds.insetBy(dx: -margin / 2, dy: -margin / 2).contains(
                CGPoint(x: selection.midX, y: selection.midY)) else { return nil }
        return result
    }

    /// Only accept the sequence emitted by PositionedText: a marked cluster
    /// containing invisible text followed by a filled, flattened glyph path.
    private final class Scanner {
        private struct State {
            var transform = CGAffineTransform.identity
            var invisible = false
        }

        private var state = State()
        private var saved: [State] = []
        private var depth = 0
        private var cluster: Int?
        private var sawText = false
        private var path = CGMutablePath()
        private var glyphs: [CGPath] = []
        private var valid = true
        private var remainingPoints = 250_000

        private static func owner(_ info: UnsafeMutableRawPointer?) -> Scanner {
            Unmanaged<Scanner>.fromOpaque(info!).takeUnretainedValue()
        }

        func read(_ page: CGPDFPage) -> [CGPath]? {
            guard let table = CGPDFOperatorTableCreate() else { return nil }
            defer { CGPDFOperatorTableRelease(table) }
            CGPDFOperatorTableSetCallback(table, "q") { _, info in Scanner.owner(info).save() }
            CGPDFOperatorTableSetCallback(table, "Q") { _, info in Scanner.owner(info).restore() }
            CGPDFOperatorTableSetCallback(table, "cm") { s, info in Scanner.owner(info).concatenate(s) }
            CGPDFOperatorTableSetCallback(table, "Tr") { s, info in
                var mode: CGPDFInteger = 0
                Scanner.owner(info).state.invisible = CGPDFScannerPopInteger(s, &mode) && mode == 3
            }
            CGPDFOperatorTableSetCallback(table, "BDC") { s, info in Scanner.owner(info).begin(s) }
            CGPDFOperatorTableSetCallback(table, "BMC") { _, info in Scanner.owner(info).depth += 1 }
            CGPDFOperatorTableSetCallback(table, "EMC") { _, info in Scanner.owner(info).end() }
            CGPDFOperatorTableSetCallback(table, "Tj") { _, info in Scanner.owner(info).text() }
            CGPDFOperatorTableSetCallback(table, "TJ") { _, info in Scanner.owner(info).text() }
            CGPDFOperatorTableSetCallback(table, "m") { s, info in Scanner.owner(info).point(s, move: true) }
            CGPDFOperatorTableSetCallback(table, "l") { s, info in Scanner.owner(info).point(s, move: false) }
            CGPDFOperatorTableSetCallback(table, "h") { _, info in
                let state = Scanner.owner(info)
                if !state.path.isEmpty { state.path.closeSubpath() }
            }
            CGPDFOperatorTableSetCallback(table, "f") { _, info in Scanner.owner(info).fill() }
            CGPDFOperatorTableSetCallback(table, "n") { _, info in Scanner.owner(info).resetPath() }
            let stream = CGPDFContentStreamCreateWithPage(page)
            defer { CGPDFContentStreamRelease(stream) }
            let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(self).toOpaque())
            defer { CGPDFScannerRelease(scanner) }
            guard CGPDFScannerScan(scanner), valid, depth == 0, saved.isEmpty else { return nil }
            return glyphs
        }

        private func save() {
            guard saved.count < 64 else { valid = false; return }
            saved.append(state)
        }

        private func restore() {
            guard let previous = saved.popLast() else { valid = false; return }
            state = previous
        }

        private func concatenate(_ scanner: CGPDFScannerRef) {
            var v = [CGFloat](repeating: 0, count: 6)
            for i in v.indices.reversed() {
                guard CGPDFScannerPopNumber(scanner, &v[i]) else { valid = false; return }
            }
            state.transform = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
                .concatenating(state.transform)
        }

        private func begin(_ scanner: CGPDFScannerRef) {
            depth += 1
            var properties: CGPDFDictionaryRef?
            var id: CGPDFInteger = 0
            guard cluster == nil, CGPDFScannerPopDictionary(scanner, &properties), let properties,
                  CGPDFDictionaryGetInteger(properties, "MCID", &id) else { return }
            cluster = depth
        }

        private func end() {
            if depth == cluster {
                resetPath()
                sawText = false
                cluster = nil
            }
            depth -= 1
            if depth < 0 { valid = false }
        }

        private func text() {
            if depth == cluster { sawText = state.invisible }
        }

        private func point(_ scanner: CGPDFScannerRef, move: Bool) {
            guard valid, sawText, depth == cluster else { return }
            var x: CGFloat = 0, y: CGFloat = 0
            guard remainingPoints > 0, CGPDFScannerPopNumber(scanner, &y),
                  CGPDFScannerPopNumber(scanner, &x) else { valid = false; return }
            remainingPoints -= 1
            let point = CGPoint(x: x, y: y).applying(state.transform)
            guard abs(point.x) < 10_000_000, abs(point.y) < 10_000_000 else { valid = false; return }
            if move { path.move(to: point) }
            else if !path.isEmpty { path.addLine(to: point) }
        }

        private func resetPath() {
            if !path.isEmpty { path = CGMutablePath() }
        }

        private func fill() {
            if valid, sawText, depth == cluster, !path.isEmpty { glyphs.append(path) }
            sawText = false
            resetPath()
        }
    }
}
