import Foundation
import CoreGraphics

public struct EBookPageRegion {
    private enum Shape {
        case rectangle(CGRect)
        case circle(center: CGPoint, radius: CGFloat)
        case polygon([CGPoint])
    }

    private let shape: Shape
    private let percentage: Bool

    public init?(_ fragment: String) {
        guard let delimiter = fragment.firstIndex(of: "=") else { return nil }
        let selector = fragment[..<delimiter]
        guard ["xywh", "xyr", "xyn"].contains(selector) else { return nil }
        var values = fragment[fragment.index(after: delimiter)...]
        percentage = values.hasPrefix("percent:")
        if percentage { values = values.dropFirst(8) }
        else if values.hasPrefix("pixel:") { values = values.dropFirst(6) }
        let fields = values.split(separator: ",", omittingEmptySubsequences: false)
        switch selector {
        case "xywh": guard fields.count == 4 else { return nil }
        case "xyr": guard fields.count == 3 else { return nil }
        default: guard fields.count >= 6, fields.count.isMultiple(of: 2) else { return nil }
        }
        let numbers = fields.compactMap { [percentage] field -> Double? in
            let parts = percentage ? field.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false) : [field]
            guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            if percentage { return Double(field).flatMap { $0.isFinite ? $0 : nil } }
            return Int(field).map(Double.init)
        }
        // Some region indexes, including Haruko, write fractional percentages near the page edge.
        guard numbers.count == fields.count, !percentage || numbers.allSatisfy({ $0 <= 100 + 1e-9 }) else { return nil }
        switch selector {
        case "xywh":
            guard numbers[2] > 0, numbers[3] > 0 else { return nil }
            let rect = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            guard !percentage || (rect.maxX <= 100 + 1e-9 && rect.maxY <= 100 + 1e-9) else { return nil }
            shape = .rectangle(rect)
        case "xyr":
            guard numbers[2] > 0 else { return nil }
            shape = .circle(center: CGPoint(x: numbers[0], y: numbers[1]), radius: numbers[2])
        default:
            shape = .polygon(stride(from: 0, to: numbers.count, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) })
        }
    }

    public static func svgElementID(_ fragment: String) -> String? {
        guard fragment.hasPrefix("id="), fragment.count > 3 else { return nil }
        return String(fragment.dropFirst(3))
    }

    public static func isSelector(_ fragment: String) -> Bool {
        ["xywh=", "xyr=", "xyn=", "id="].contains { fragment.hasPrefix($0) }
    }

    public func normalized(in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let extent = percentage ? CGSize(width: 100, height: 100) : size
        let page = CGRect(origin: .zero, size: extent)
        let region: CGRect
        switch shape {
        case .rectangle(let rect):
            region = rect
        case .circle(let center, let radius):
            // The percentage radius uses the page width, while the center's y uses the page height.
            let radiusY = percentage ? radius * size.width / size.height : radius
            let dx = max(0, (center.x - page.maxX) / radius)
            let dy = max(0, (center.y - page.maxY) / radiusY)
            guard dx * dx + dy * dy < 1 else { return nil }
            let reachX = radius * sqrt(1 - dy * dy)
            let reachY = radiusY * sqrt(1 - dx * dx)
            region = CGRect(x: center.x - reachX, y: center.y - reachY, width: 2 * reachX, height: 2 * reachY)
        case .polygon(let points):
            let polygon = CGMutablePath()
            polygon.addLines(between: points)
            polygon.closeSubpath()
            region = polygon.intersection(CGPath(rect: page, transform: nil)).boundingBoxOfPath
        }
        return Self.normalized(region, in: extent)
    }

    public static func normalized(_ bounds: CGRect, in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let rect = bounds.intersection(CGRect(origin: .zero, size: size))
        guard !rect.isEmpty, !rect.isInfinite else { return nil }
        return CGRect(x: rect.minX / size.width, y: rect.minY / size.height, width: rect.width / size.width, height: rect.height / size.height)
    }

    public static func center(of region: CGRect) -> LayoutPagePoint {
        LayoutPagePoint(x: region.midX, y: region.midY)
    }
}

/// Shares decoded CSS image URLs across elements using the same style rule.
