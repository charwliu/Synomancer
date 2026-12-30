import CoreGraphics
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public struct PDFBorderKey: RawRepresentable, Hashable, Sendable, _HasCustomAnyHashableRepresentation {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public func _toCustomAnyHashable() -> AnyHashable? { AnyHashable(rawValue) }
    public static let lineWidth = Self(rawValue: "W")
    public static let style = Self(rawValue: "S")
    public static let dashPattern = Self(rawValue: "D")
}

public enum PDFBorderStyle: Int, Sendable {
    case solid, dashed, beveled, inset, underline
}

public final class PDFBorder: NSObject, NSCopying, NSSecureCoding {
    public var lineWidth: CGFloat = 1
    private var pattern: [Any]?
    public var style: PDFBorderStyle = .solid {
        didSet {
            if style == .dashed, pattern?.isEmpty != false { pattern = [3, 2] }
        }
    }
    public var dashPattern: [Any]? {
        get { pattern }
        set {
            pattern = newValue ?? []
            style = pattern?.isEmpty == false ? .dashed : .solid
        }
    }

    public var borderKeyValues: [AnyHashable: Any] {
        var values: [AnyHashable: Any] = [PDFBorderKey.lineWidth: lineWidth, PDFBorderKey.style: style.rawValue]
        if let pattern { values[PDFBorderKey.dashPattern] = pattern }
        return values
    }

    public override init() { super.init() }

    public static var supportsSecureCoding: Bool { true }

    public init?(coder: NSCoder) {
        guard coder.allowsKeyedCoding else { return nil }
        super.init()
        if coder.containsValue(forKey: "PDFBorderLineWidth") {
            let width = coder.decodeDouble(forKey: "PDFBorderLineWidth")
            guard width.isFinite, width >= 0 else { return nil }
            lineWidth = CGFloat(width)
        }
        if coder.containsValue(forKey: "PDFBorderDashPattern") {
            let values = coder.decodeObject(of: [NSArray.self, NSNumber.self], forKey: "PDFBorderDashPattern")
            if let values {
                guard let lengths = values as? [NSNumber], Self.validPattern(lengths) else { return nil }
                pattern = lengths
            }
        }
        if coder.containsValue(forKey: "PDFBorderStyle") {
            guard let value = PDFBorderStyle(rawValue: coder.decodeInteger(forKey: "PDFBorderStyle")) else { return nil }
            style = value
        }
    }

    private static func validPattern(_ lengths: [NSNumber]) -> Bool {
        lengths.allSatisfy {
            CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && $0.doubleValue >= 0
        }
    }

    public func encode(with coder: NSCoder) {
        let lengths = pattern as? [NSNumber]
        guard coder.allowsKeyedCoding, lineWidth.isFinite, lineWidth >= 0,
              pattern == nil || lengths.map(Self.validPattern) == true else {
            coder.failWithError(CocoaError(.coderInvalidValue))
            return
        }
        coder.encode(Double(lineWidth), forKey: "PDFBorderLineWidth")
        coder.encode(style.rawValue, forKey: "PDFBorderStyle")
        coder.encode(lengths, forKey: "PDFBorderDashPattern")
    }

    /// Direct drawing uses the current stroke and dash settings. Annotation
    /// appearance streams encode their own /BS style in PDF user space.
    public func draw(in rect: CGRect) {
        #if os(macOS)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        #else
        guard let context = UIGraphicsGetCurrentContext() else { return }
        #endif
        let transform = context.ctm
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard determinant.isFinite, determinant != 0, lineWidth.isFinite, lineWidth > 0,
              !rect.isEmpty, !rect.isInfinite else { return }
        let box = rect.applying(transform).integral.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        guard !box.isNull, !box.isInfinite else { return }
        let path = context.path
        context.saveGState()
        context.concatenate(transform.inverted())
        context.setLineWidth(lineWidth)
        context.beginPath()
        context.addRect(box)
        context.strokePath()
        context.restoreGState()
        if let path { context.addPath(path) }
    }

    public func copy(with zone: NSZone? = nil) -> Any {
        let result = PDFBorder()
        result.lineWidth = lineWidth
        result.pattern = pattern
        result.style = style
        return result
    }

    func matches(_ other: PDFBorder?) -> Bool {
        guard let other, lineWidth == other.lineWidth, style == other.style else { return false }
        return style != .dashed || NSArray(array: pattern ?? []).isEqual(to: other.pattern ?? [])
    }

    func validated(allowZero: Bool = false) throws -> AnnotationStroke {
        guard (0.01...100).contains(lineWidth) || (allowZero && lineWidth == 0),
              style == .solid || style == .dashed else { throw PDFUnsupported("annotation border style or width") }
        var lengths = [CGFloat]()
        if style == .dashed {
            guard let pattern, (1...32).contains(pattern.count) else { throw PDFUnsupported("annotation dash count") }
            for item in pattern {
                guard let value = item as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      (0.01...10000).contains(value.doubleValue) else { throw PDFUnsupported("annotation dash") }
                lengths.append(CGFloat(value.doubleValue))
            }
        }
        return AnnotationStroke(width: lineWidth, dash: lengths)
    }

    static func read(_ item: Dict) throws -> PDFBorder? {
        try read(.borrowed(item))
    }

    static func read(_ item: ResourceDict) throws -> PDFBorder? {
        let border = PDFBorder()
        var dash: ResourceList?
        if has(item, "BS") {
            let fields = try require(dict(item, "BS"))
            if has(fields, "W"), !resourceNumber(fields, "W", &border.lineWidth) {
                throw PDFUnsupported("border width")
            }
            switch name(fields, "S") ?? "S" {
            case "S": break
            case "D":
                border.dashPattern = [3]
                if has(fields, "D") { dash = try require(list(fields, "D")) }
            default: throw PDFUnsupported("border style")
            }
        } else if has(item, "Border") {
            let values = try require(list(item, "Border"))
            let count = resourceCount(values)
            guard (3...4).contains(count), try number(values, 0) == 0, try number(values, 1) == 0 else {
                throw PDFUnsupported("rounded annotation border")
            }
            border.lineWidth = try number(values, 2)
            if count == 4, !resourceArray(values, 3, &dash) { throw PDFUnsupported("border dash") }
        } else { return nil }
        if let dash {
            let count = resourceCount(dash)
            guard (1...32).contains(count) else { throw PDFUnsupported("border dash count") }
            border.dashPattern = try numbers(dash, count)
        }
        _ = try border.validated(allowZero: ["Link", "Square", "Circle", "Polygon"].contains(name(item, "Subtype") ?? ""))
        return border
    }
}

// Keep mutable platform objects out of the Sendable edit transaction.
struct AnnotationStroke: Sendable {
    let width: CGFloat
    let dash: [CGFloat]

    var pattern: String {
        get throws { try "[" + dash.map(numberString).joined(separator: " ") + "]" }
    }
    var dictionary: String {
        get throws {
            let style = try dash.isEmpty ? "/S /S" : "/S /D /D " + pattern
            return try "<< /W \(numberString(width)) \(style) >>"
        }
    }
}

/// A value snapshot suitable for editing across the document actor boundary.
public struct PDFAnnotationStroke: Equatable, Sendable {
    public var width: CGFloat
    public var dash: [CGFloat]
    public var start: PDFLineStyle
    public var end: PDFLineStyle
    public var hatch = PDFAnnotationHatch()
    @_spi(PDFRendering) public enum BoxShape: String, Sendable { case rectangle = "Square", ellipse = "Circle" }
    @_spi(PDFRendering) public var boxShape: BoxShape?
    @_spi(PDFRendering) public var hidden = false

    static func isClosed(_ kind: String) -> Bool {
        BoxShape(rawValue: kind) != nil || kind == "Polygon"
    }

    func targetKind(_ original: String) throws -> String {
        guard let boxShape else { return original }
        guard BoxShape(rawValue: original) != nil else { throw PDFUnsupported("incompatible shape") }
        return boxShape.rawValue
    }

    @_spi(PDFRendering) public var cloudIntensity: CGFloat?

    public init(width: CGFloat, dash: [CGFloat] = [], start: PDFLineStyle = .none, end: PDFLineStyle = .none) {
        self.width = width
        self.dash = dash
        self.start = start
        self.end = end
    }

    static func supports(_ kind: String) -> Bool {
        ["Ink", "Square", "Circle", "Line", "PolyLine", "Polygon"].contains(kind)
    }

    // /BS /W must be zero for a fill-only shape. Retain the tool width
    // separately so recoloring or unhiding it does not change the scallops.
    static func toolWidth(_ item: Dict, width: CGFloat) -> CGFloat {
        toolWidth(.borrowed(item), width: width)
    }

    static func toolWidth(_ item: ResourceDict, width: CGFloat) -> CGFloat {
        var saved: CGFloat = 0
        if width == 0, resourceNumber(item, "SynomancerStrokeWidth", &saved),
           (0.01...100).contains(saved) { return saved }
        return width
    }

    static func read(_ item: Dict, kind: String) throws -> Self {
        try read(.borrowed(item), kind: kind)
    }

    static func read(_ item: ResourceDict, kind: String) throws -> Self {
        guard supports(kind) else { throw PDFUnsupported("annotation stroke type") }
        let border = try PDFBorder.read(item) ?? PDFBorder()
        let style = try border.validated(allowZero: Self.isClosed(kind))
        let ends = try PDFLineStyle.read(item)
        var pen = Self(width: style.width, dash: style.dash, start: ends.0, end: ends.1)
        if isClosed(kind) {
            pen.hatch = .read(item)
            pen.boxShape = BoxShape(rawValue: kind)
            pen.hidden = style.width == 0 || list(item, "C").map { resourceCount($0) == 0 } == true
            pen.width = toolWidth(item, width: style.width)
        }
        pen.cloudIntensity = try cloud(item, kind: kind)
        return pen
    }

    func validated(for kind: String) throws -> AnnotationStroke {
        if let cloudIntensity {
            guard (0...2).contains(cloudIntensity), Self.isClosed(kind) else {
                throw PDFUnsupported("invalid cloud border")
            }
        }
        guard (!hidden && hatch.pattern == .none) || Self.isClosed(kind),
              Self.supports(kind), dash.count <= 32,
              (start == .none && end == .none) || kind == "Line" || kind == "PolyLine" else {
            throw PDFUnsupported("annotation stroke type or endpoints")
        }
        let border = PDFBorder()
        guard !hidden || (0...100).contains(width) else { throw PDFUnsupported("hidden border width") }
        border.lineWidth = hidden ? 0 : width
        border.dashPattern = dash.map { NSNumber(value: Double($0)) }
        return try border.validated(allowZero: Self.isClosed(kind))
    }
}
