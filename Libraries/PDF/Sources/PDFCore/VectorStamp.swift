@_spi(Rendering) import GraphicsCore
import Foundation
import PDFObjectStore

/// The name identifies the stamp design. The visible label is independent of
/// the comment for library marks and standard stamps.
public struct PDFVectorStamp: Sendable, Equatable {
    public let name: String
    public let label: String
    public let detail: String?
    public let rotation: Int
    public let color: PDFInkColor

    public init(name: String, label: String, detail: String? = nil, rotation: Int = 0, color: PDFInkColor) throws {
        try self.init(name: name, label: label, detail: detail, rotation: rotation, color: color, draft: false)
    }

    @_spi(PDFRendering) public static func preview(name: String, label: String, detail: String?,
                                                  rotation: Int, color: PDFInkColor) throws -> Self {
        let label = label.allSatisfy(\.isWhitespace) ? "" : label
        return try Self(name: name, label: label, detail: detail, rotation: rotation, color: color, draft: true)
    }

    private init(name: String, label: String, detail: String?, rotation: Int, color: PDFInkColor, draft: Bool) throws {
        guard (1...64).contains(name.utf8.count), name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
              [0, 90, 180, 270].contains(rotation),
              [draft && label.isEmpty ? nil : label, detail].compactMap({ $0 }).allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 1024 &&
                  !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
              }), detail == nil || name == "Revised",
              [color.r, color.g, color.b].allSatisfy({ (0...1).contains($0) })
        else { throw PDFUnsupported("stamp label or style") }
        self.name = name
        self.label = label
        self.detail = detail
        self.rotation = rotation
        self.color = color
    }

    func paint(in box: Rect2D, angle: Int, signatureFont: String? = nil) throws -> String {
        let sideways = !angle.isMultiple(of: 180)
        let w = sideways ? box.height : box.width
        let h = sideways ? box.width : box.height
        guard w > 0, h > 0, w < 1e6, h < 1e6 else { throw PDFUnsupported("stamp dimensions") }
        let width = w * 100 / h
        let bounds = Rect2D(x: 0, y: 0, width: width, height: 100)
        let t = Affine2D(translationX: box.midX, y: box.midY)
            .rotated(by: Double(angle) * .pi / 180).scaledBy(x: h / 100, y: h / 100)
            .translatedBy(x: -width / 2, y: -50)
        var output = try [t.a, t.b, t.c, t.d, t.tx, t.ty].map(numberString).joined(separator: " ") + " cm 1 j\n"
        func text(_ string: String, in frame: Rect2D, size: Double, trailing: Bool = false) throws {
            guard !string.isEmpty else { return }
            let signature = name == "Signature"
            let fonts = signature ? [signatureFont, "Snell Roundhand", "SnellRoundhand", "Helvetica"].compactMap { $0 }
                                  : ["Helvetica-Bold", "Helvetica"]
            let line = try TextAppearance(text: string, box: Rect2D(x: 0, y: 0, width: 500_000, height: 2000),
                pageToUser: Affine2D(scaleX: 1, y: -1), requested: size, shrink: false,
                measure: true, preferredInstalledFont: signatureFont, families: fonts + ["PingFang SC", "SF Arabic"])
            let ink = line.inkBounds
            guard !ink.isEmpty, !frame.isEmpty else { throw PDFUnsupported("empty stamp text") }
            let scale = min(signature ? Double.infinity : 1, frame.width / ink.width, frame.height / ink.height)
            let x = trailing ? frame.maxX - scale * ink.maxX : frame.midX - scale * ink.midX
            let y = frame.midY - scale * ink.midY
            let factor = try numberString(scale)
            output += try "q \(factor) 0 0 \(factor) \(numberString(x)) \(numberString(y)) cm\n\(line.paths)Q\n"
        }
        func border(_ path: PathBuffer2D, fill: String, stroke: Double) throws {
            output += try "q \(fill) rg \(numberString(stroke)) w \(PDFSnapshotDrawing.encode(path.elements))B Q\n"
        }
        switch name {
        case "Signature":
            let pad = min(3, min(w, h) / 6) * 100 / h
            try text(label, in: bounds.insetBy(dx: pad, dy: pad), size: 72)
        case "Check", "Cross", "BlackCheck", "BlackCross":
            let side = min(width, 100)
            let scale = try numberString(side / 100)
            output += try "\(scale) 0 0 \(scale) \(numberString((width - side) / 2)) \(numberString((100 - side) / 2)) cm\n"
            switch name {
            case "Check":
                output += "0.50 0.67 0.32 rg 4.5 w 10 44 m 24 49 l 36 32 l 77 88 l 92 76 l 35 13 l h B"
            case "Cross":
                output += "0.88 0.29 0.22 rg 4.5 w 15 26 m 39 50 l 15 74 l 26 85 l 50 61 l 74 85 l 85 74 l 61 50 l 85 26 l 74 15 l 50 39 l 26 15 l h B"
            case "BlackCheck":
                output += "13 w 1 J 22 47 m 22 31.6667 24 24.3333 28 25 c 41.3333 36.3333 58.3333 54 79 78 c S"
            default:
                output += "9 w 22 22 m 78 78 l 22 78 m 78 22 l S"
            }
        case "Witness", "InitialHere", "SignHere":
            let line = min(3.5, width / 6)
            let frame = bounds.insetBy(dx: line, dy: line)
            let tip = min(frame.width * 0.24, frame.height * 0.62)
            let corner = min(frame.width * 0.16, frame.height * 0.23)
            let path = PathBuffer2D()
            path.move(to: Point2D(x: frame.minX, y: frame.midY))
            path.addLine(to: Point2D(x: frame.minX + tip, y: frame.maxY))
            path.addLine(to: Point2D(x: frame.maxX - corner, y: frame.maxY))
            path.addQuadCurve(to: Point2D(x: frame.maxX, y: frame.maxY - corner),
                              control: Point2D(x: frame.maxX, y: frame.maxY))
            path.addLine(to: Point2D(x: frame.maxX, y: frame.minY + corner))
            path.addQuadCurve(to: Point2D(x: frame.maxX - corner, y: frame.minY),
                              control: Point2D(x: frame.maxX, y: frame.minY))
            path.addLine(to: Point2D(x: frame.minX + tip, y: frame.minY))
            path.closeSubpath()
            let fill = name == "Witness" ? "1 0.92 0.53" : name == "InitialHere" ? "0.76 0.71 0.93" : "1 0.47 0.34"
            try border(path, fill: fill, stroke: line)
            output += "0.06 g\n"
            try text(label, in: Rect2D(x: frame.minX + tip, y: frame.minY,
                width: frame.width - tip - corner * 0.6, height: frame.height), size: 0.43 * frame.height, trailing: true)
        default:
            let revised = name == "Revised"
            let line = min(revised ? 3.3 : 4.5, width / 6)
            let frame = bounds.insetBy(dx: line, dy: line)
            let r = min(frame.width, frame.height) * (revised ? 0.17 : 0.18)
            let outline = PathBuffer2D()
            outline.rectangle(frame, radius: r)
            try border(outline,
                       fill: revised ? "0.78 0.82 0.91" : "0.97 0.97 0.96", stroke: line)
            let area = frame.insetBy(dx: frame.width * (revised ? 0.09 : 0.06), dy: revised ? frame.height * 0.1 : 0)
            if let detail {
                try text(label, in: Rect2D(x: area.minX, y: area.midY, width: area.width, height: area.height / 2),
                         size: frame.height * 0.37)
                try text(detail, in: Rect2D(x: area.minX, y: area.minY, width: area.width, height: area.height * 0.42),
                         size: frame.height * 0.23)
            } else {
                try text(label, in: area, size: frame.height * (revised ? 0.43 : 0.55))
            }
        }
        return output
    }
}
