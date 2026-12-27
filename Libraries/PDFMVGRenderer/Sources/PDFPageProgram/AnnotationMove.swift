import CoreGraphics
import Foundation
import PDFObjectStore

extension PDFObjectStore {
    /// The normal appearance is fitted to Rect by the PDF viewer. Translate
    /// only page-space geometry so authored appearance streams stay untouched.
    func movedAnnotation(_ fields: PDFDictionary, by delta: CGSize, pageToUser map: CGAffineTransform,
                         size: CGSize, appearance: Data?, metadata: [String: Data] = [:]) throws -> Data {
        guard delta.width.isFinite, delta.height.isFinite, delta != .zero,
              fields["A"] == nil, fields["AA"] == nil, fields["IRT"] == nil,
              fields["Path"] == nil, fields["Measure"] == nil else {
            throw PDFUnsupported("annotation movement")
        }
        let kind = fields["Subtype"]?.name
        guard (kind == "Line") == (fields["L"] != nil),
              (kind == "PolyLine" || kind == "Polygon") == (fields["Vertices"] != nil) else {
            throw PDFUnsupported("annotation geometry")
        }
        let offset = CGPoint(x: map.a * delta.width + map.c * delta.height,
                             y: map.b * delta.width + map.d * delta.height)
        var budget = 131_072
        func translate(_ value: PDFValue, key: String) throws -> Data {
            let coords = try require(resolve(value).array)
            budget -= coords.count
            guard budget >= 0, coords.count >= 2, coords.count.isMultiple(of: 2) else {
                throw PDFUnsupported("annotation point list")
            }
            let points = try coords.map { try require(Double(String(decoding: $0.raw, as: UTF8.self))) }
            switch key {
            case "Rect":
                guard points.count == 4 else { throw PDFUnsupported("annotation rectangle") }
                let rectangle = CGRect(x: points[0], y: points[1], width: points[2] - points[0],
                                       height: points[3] - points[1]).standardized.applying(map.inverted())
                let target = rectangle.offsetBy(dx: delta.width, dy: delta.height)
                guard !target.isEmpty, CGRect(origin: .zero, size: size).insetBy(dx: -0.00001, dy: -0.00001)
                        .contains(target) else { throw PDFUnsupported("annotation outside page") }
            case "QuadPoints":
                guard points.count.isMultiple(of: 8) else { throw PDFUnsupported("annotation quads") }
            case "L":
                guard points.count == 4 else { throw PDFUnsupported("line endpoints") }
            case "Vertices":
                guard points.count >= (kind == "Polygon" ? 6 : 4) else { throw PDFUnsupported("vertices") }
            case "CL":
                guard [4, 6].contains(points.count) else { throw PDFUnsupported("callout") }
            default: break
            }
            let moved = try points.enumerated().map { i, n in
                try numberString(n + (i.isMultiple(of: 2) ? offset.x : offset.y))
            }
            return Data(("[" + moved.joined(separator: " ") + "]").utf8)
        }

        var patch = metadata
        patch["Rect"] = try translate(require(fields["Rect"]), key: "Rect")
        if let appearance {
            patch["AP"] = appearance
            if kind == "FreeText" { patch["SynomancerGenerated"] = Data("1".utf8) }
        }
        for key in ["QuadPoints", "CL", "Vertices", "L"] {
            if let value = fields[key] { patch[key] = try translate(value, key: key) }
        }
        if let ink = fields["InkList"] {
            let paths = try require(resolve(ink).array)
            guard (1...4096).contains(paths.count) else { throw PDFUnsupported("ink paths") }
            var data = Data("[".utf8)
            for path in paths {
                try Task.checkCancellation()
                data.append(try translate(path, key: "InkList"))
            }
            data.append(93)
            patch["InkList"] = data
        }
        return try Self.encode(fields, replacing: patch)
    }
}
