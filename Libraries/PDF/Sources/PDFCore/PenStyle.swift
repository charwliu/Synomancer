import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG

/// Width is in PDF user units. Optional normalized pressure rows correspond to InkList subpaths.
public struct PDFPenStyle: Sendable, Equatable {
    public enum Tip: Int, Sendable { case round, square, fountain, marker }
    public var tip: Tip
    public var width: Double
    public var pressureSensitivity: Double
    public var pressureSamples: [[Double]]?

    public init(tip: Tip = .round, width: Double = 1, pressureSensitivity: Double = 1,
                pressureSamples: [[Double]]? = nil) {
        self.tip = tip
        self.width = width
        self.pressureSensitivity = pressureSensitivity
        self.pressureSamples = pressureSamples
    }

    static let key = "SynomancerPen"

    func validate(counts: [Int]) throws {
        guard (0.01...100).contains(width), (0...1).contains(pressureSensitivity) else {
            throw PDFUnsupported("pen dimensions")
        }
        guard let pressureSamples else { return }
        guard pressureSamples.count == counts.count, (1...2048).contains(counts.count) else {
            throw PDFUnsupported("pressure strokes")
        }
        var budget = 65536
        for (samples, count) in zip(pressureSamples, counts) {
            guard samples.count == count, count >= 2, count <= budget,
                  samples.allSatisfy({ (0...1).contains($0) }) else { throw PDFUnsupported("pressure samples") }
            budget -= count
        }
    }

    static func read(_ item: Dict, width: Double) throws -> Self {
        try read(.borrowed(item), width: width)
    }

    static func read(_ item: ResourceDict, width: Double) throws -> Self {
        let tapered = (try? integer(item, "SynomancerTapered")) == 1
        guard has(item, key) else {
            guard !has(item, "AP") || has(item, "SynomancerTapered") else { throw PDFUnsupported("imported ink appearance") }
            return Self(tip: tapered ? .fountain : .round, width: width)
        }
        let array = try require(list(item, key))
        let count = resourceCount(array)
        guard (2...2050).contains(count),
              let raw = try Int(exactly: number(array, 0)), let tip = Tip(rawValue: raw) else {
            throw PDFUnsupported("pen tip")
        }
        // Restore the writer's six decimal places when CGPDF parses e.g. 0.800000 one ULP low.
        func normalized(_ n: Double) throws -> Double {
            guard (0...1).contains(n) else { throw PDFUnsupported("pen sample range") }
            let value = (n * 1e6).rounded() / 1e6
            return abs(n - value) < 1e-14 ? value : n
        }
        var value = try Self(tip: tip, width: width, pressureSensitivity: normalized(number(array, 1)))
        var counts = [Int]()
        if count > 2 {
            let ink = try require(list(item, "InkList"))
            guard resourceCount(ink) == count - 2 else { throw PDFUnsupported("pressure strokes") }
            var rows = [[Double]](), budget = 65536
            for index in 2..<count {
                var row: ResourceList?, path: ResourceList?
                guard resourceArray(array, index, &row), let row,
                      resourceArray(ink, index - 2, &path), let path else { throw PDFUnsupported("pressure row") }
                let n = resourceCount(row)
                guard n <= budget, resourceCount(path) == n * 2 else { throw PDFUnsupported("pressure count") }
                budget -= n
                counts.append(n)
                rows.append(try numbers(row, n).map(normalized))
            }
            value.pressureSamples = rows
        }
        try value.validate(counts: counts)
        return value
    }

    func token() throws -> String {
        var output = try "[\(tip.rawValue) " + numberString(pressureSensitivity)
        for row in pressureSamples ?? [] {
            output += try " [" + row.map { try numberString($0) }.joined(separator: " ") + "]"
        }
        return output + "]"
    }

    var cap: String {
        switch tip {
        case .round, .fountain: "1 J 1 j"
        case .square: "2 J 0 j"
        case .marker: "0 J 1 j"
        }
    }

    /// Missing pressure uses only the legacy fountain taper. It never creates pressure samples.
    func stroke(_ points: [Point2D], index: Int) throws -> String {
        guard points.count >= 2 else { throw PDFUnsupported("ink path") }
        let samples = pressureSamples?[index]
        func encode(_ p: Point2D) throws -> String { try pointString(GraphicsCG.point(p)) }
        if tip != .fountain && samples == nil {
            var path = try encode(points[0]) + " m "
            for p in points.dropFirst() { path += try encode(p) + " l " }
            return path + "S\n"
        }
        let last = points.count - 1
        var body = ""
        for i in 0..<last {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            let a = points[i], b = points[i + 1]
            let scale: Double
            if let samples {
                let force = (samples[i] + samples[i + 1]) / 2
                scale = max(0.01, 1 - pressureSensitivity * (1 - force))
            } else {
                scale = 0.5 + 0.5 * sin((Double(i) + 0.5) / Double(last) * .pi)
            }
            body += try numberString(width * scale) + " w " + encode(a) + " m "
            if tip == .fountain && last > 1 {
                let prev = points[max(0, i - 1)], next = points[min(last, i + 2)]
                let p = Point2D(x: a.x + (b.x - prev.x) / 6, y: a.y + (b.y - prev.y) / 6)
                let q = Point2D(x: b.x + (a.x - next.x) / 6, y: b.y + (a.y - next.y) / 6)
                body += try encode(p) + " " + encode(q) + " " + encode(b) + " c S\n"
            } else {
                body += try encode(b) + " l S\n"
            }
        }
        return body
    }
}
