import CoreGraphics
import Foundation

/// Hatch geometry is in PDF user space. Both the inspector and the saved
/// appearance use this path, independent of the background fill and its alpha.
public struct PDFAnnotationHatch: Equatable, Sendable {
    public enum Pattern: String, CaseIterable, Sendable {
        case none, weave, dots, diagonal, crosshatch, stipple, grid
    }
    public var pattern: Pattern
    public private(set) var angle: Int
    public init(_ pattern: Pattern = .none, angle: Int = 0) {
        self.pattern = pattern
        self.angle = [0, 45, 90, 135].contains(angle) ? angle : 0
    }

    public mutating func rotate() { angle = (angle + 45) % 180 }
    public var filled: Bool { pattern == .dots || pattern == .stipple }
    public var width: CGFloat { pattern == .weave ? 0.5 : 0.65 }

    static func read(_ item: Dict) -> Self {
        read(.borrowed(item))
    }

    static func read(_ item: ResourceDict) -> Self {
        let legacy = name(item, "ReaddleHatchingType") ?? ""
        var hatch = Self(name(item, "SynomancerHatch").flatMap(Pattern.init(rawValue:))
                         ?? (legacy.hasPrefix("Earth-") ? .weave : .none))
        var degrees: CGFloat = 0
        if !resourceNumber(item, "SynomancerHatchRotation", &degrees), legacy.hasPrefix("Earth-") {
            degrees = CGFloat(Int(legacy.dropFirst(6)) ?? 0)
        }
        if [0, 45, 90, 135].contains(degrees) { hatch.angle = Int(degrees) }
        return hatch
    }

    var fields: [String: String] {
        ["SynomancerHatch": "/" + pattern.rawValue, "SynomancerHatchRotation": String(angle),
         "ReaddleHatchingType": pattern == .weave && angle == 0 ? "/Earth-0" : "null"]
    }

    public func path(in box: CGRect) -> CGPath {
        let path = CGMutablePath()
        guard pattern != .none, !box.isEmpty, box.width.isFinite, box.height.isFinite,
              box.midX.isFinite, box.midY.isFinite else { return path }
        let transform = CGAffineTransform(translationX: box.midX, y: box.midY)
            .rotated(by: CGFloat(angle) * .pi / 180)
        let area = box.offsetBy(dx: -box.midX, dy: -box.midY)
            .applying(CGAffineTransform(rotationAngle: -CGFloat(angle) * .pi / 180))
        // Keep both the number of PDF operators and preview work bounded on large pages.
        let gap = max(8, max(area.width, area.height) / 70)
        guard gap.isFinite else { return path }
        func line(_ x: CGFloat, _ y: CGFloat, _ u: CGFloat, _ v: CGFloat) {
            path.move(to: CGPoint(x: x, y: y), transform: transform)
            path.addLine(to: CGPoint(x: u, y: v), transform: transform)
        }
        let left = area.minX, bottom = area.minY, right = area.maxX, top = area.maxY
        switch pattern {
        case .none: break
        case .grid:
            for x in stride(from: left, through: right, by: gap) { line(x, bottom, x, top) }
            for y in stride(from: bottom, through: top, by: gap) { line(left, y, right, y) }
        case .diagonal, .crosshatch:
            for x in stride(from: left - area.height, through: right, by: gap) {
                line(x, bottom, x + area.height, top)
                if pattern == .crosshatch { line(x + area.height, bottom, x, top) }
            }
        case .dots, .stipple:
            for (row, y) in stride(from: bottom, through: top, by: gap).enumerated() {
                let start = left + (pattern == .stipple && row % 2 == 1 ? gap / 2 : 0)
                for x in stride(from: start, through: right, by: gap) {
                    path.addEllipse(in: CGRect(x: x, y: y, width: 1.6, height: 1.6), transform: transform)
                }
            }
        case .weave:
            let half = 1.5 * gap
            for x in stride(from: left, through: right, by: 2 * half) {
                for y in stride(from: bottom, through: top, by: 2 * half) {
                    for i in 0..<4 {
                        let offset = (2.1 + CGFloat(i) * 2.6) * gap / 8
                        let u = x + offset, v = y + offset
                        line(u, y, u, y + half)
                        line(u + half, y + half, u + half, y + 2 * half)
                        line(x + half, v, x + 2 * half, v)
                        line(x, v + half, x + half, v + half)
                    }
                }
            }
        }
        return path
    }

    public static let opacity = 0.3

    func state(alpha: Double) throws -> String {
        guard pattern != .none else { return "" }
        let value = try numberString(alpha * Self.opacity)
        return "/Hatch << /CA \(value) /ca \(value) >>"
    }

    var attributes: String {
        guard pattern != .none else { return "" }
        return fields.sorted(by: { $0.key < $1.key }).compactMap { key, value in
            value == "null" ? nil : " /\(key) \(value)"
        }.joined()
    }

    func appearance(_ outline: String, in box: CGRect, fill: Bool, stroke: Bool, tint: String) throws -> String {
        guard pattern != .none else {
            return outline + " " + (fill ? (stroke ? "B" : "f") : (stroke ? "S" : "n"))
        }
        let marks = try PDFSnapshotDrawing.encode(path(in: box))
        var body = fill ? outline + " f\n" : ""
        body += "q \(outline) W n /Hatch gs [] 0 d 0 J \(width) w \(tint) \(marks)\(filled ? "f" : "S") Q\n"
        if stroke { body += outline + " S\n" }
        return body
    }
}
