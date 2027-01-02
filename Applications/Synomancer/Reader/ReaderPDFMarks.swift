@_spi(PDFRendering) import PDFCore
import CoreGraphics
import GraphicsCore
import CryptoKit
import struct PDFCatalogCore.PDFCatalogAnnotation
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ReaderPDFMark: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case highlight, underline, squiggly, strikeOut, note, ink, rectangle, ellipse, arrow, textBox, stamp, signature

        var id: Self { self }

        var name: String {
            switch self {
            case .highlight: String(appLocalized: "Highlight")
            case .underline: String(appLocalized: "Underline")
            case .squiggly: String(appLocalized: "Squiggly")
            case .strikeOut: String(appLocalized: "Strikethrough")
            case .note: String(appLocalized: "Note")
            case .ink: String(appLocalized: "Freehand")
            case .rectangle: String(appLocalized: "Rectangle")
            case .ellipse: String(appLocalized: "Oval")
            case .arrow: String(appLocalized: "Arrow")
            case .textBox: String(appLocalized: "Text Box")
            case .stamp: String(appLocalized: "Stamp")
            case .signature: String(appLocalized: "Handwritten Signature")
            }
        }

        var hasEditableText: Bool { self == .note || self == .textBox }

        var isShape: Bool { self == .rectangle || self == .ellipse || self == .arrow }

        var hasDrawingHandles: Bool { isShape || self == .ink || self == .stamp || self == .signature }

        var isTextMarkup: Bool {
            switch self {
            case .highlight, .underline, .squiggly, .strikeOut: true
            default: false
            }
        }
    }

    enum Color: String, Codable, CaseIterable, Identifiable, Sendable {
        case black, blue, red, green

        var id: Self { self }

        var name: String {
            switch self {
            case .black: String(appLocalized: "Black")
            case .blue: String(appLocalized: "Blue")
            case .red: String(appLocalized: "Red")
            case .green: String(appLocalized: "Green")
            }
        }
    }

    var id = UUID().uuidString
    let bookID: String
    let pageIndex: Int
    var pageID: String?
    var bounds: CGRect
    var kind: Kind
    var contents: String
    var color: Color?
    var paths: [[CGPoint]]?
    var fontSize: CGFloat?
    var createdAt = Date()
    var libraryGeneration: Int?
    var nativeOriginID: String?
    var nativeStyle: ReaderPDFAnnotationStyle?
    var quadrilateralPoints: [CGPoint]?
    var textStyle: ReaderPDFTextStyle?
    var callout: ReaderPDFCallout?
    var vertexShape: ReaderPDFVertexShape?
    var markupColor: ReaderPDFAnnotationStyle.Color?
    var shapeStyle: ReaderPDFShapeStyle?
    var penStyle: ReaderPDFPenStyle?
    var noteStyle: ReaderPDFNoteStyle?
    var stamp: ReaderPDFStamp?
    var signatureAppearance: ReaderPDFSignatureAppearance?
    var signatureFontName: String? = nil
    var nativeStampName: String?
    var nativeStampSignature: Bool?
    var stackOrder: Int64? = nil
    var signatureRotation: Int? = nil
    var signatureColor: ReaderPDFAnnotationStyle.Color? = nil
    var author: String? = nil
    var completed: Bool? = nil
    var modifiedAt: Date? = nil
    var reviewer: String? = nil
    var reviewedAt: Date? = nil
    // Optional for library records written before review history was stored.
    var reviewHistory: [PDFCatalogAnnotation.Review]? = nil

    static let maximumPathPoints = 2_048
    static func stacksBefore(_ lhs: Self, _ rhs: Self) -> Bool {
        let a = lhs.stackOrder ?? 0
        let b = rhs.stackOrder ?? 0
        if a != b { return a < b }
        return lhs.id < rhs.id
    }
    var hasEditableText: Bool { kind.hasEditableText || (nativeStyle != nil && kind != .stamp && kind != .signature) }
    var hasDrawingHandles: Bool { kind.hasDrawingHandles || callout != nil }
    var displayKindName: String {
        if callout != nil { return String(appLocalized: "Callout") }
        if vertexShape?.isFreeformCloud == true { return String(appLocalized: "Cloud") }
        if let vertexShape { return vertexShape.closed ? String(appLocalized: "Polygon") : String(appLocalized: "Polyline") }
        if shapeStyle?.cloud != nil, shapeStyle?.line == .scalloped { return String(appLocalized: "Cloud") }
        return kind.name
    }
    var isHandwrittenSignature: Bool { kind == .signature || nativeStampSignature == true }

    func togglingIndicator(_ standard: ReaderPDFStamp.Standard) -> ReaderPDFMarkEdit? {
        guard kind == .stamp, !isHandwrittenSignature, let stamp,
              standard == .blackCheck || standard == .blackCross,
              stamp.standard == .blackCheck || stamp.standard == .blackCross else { return nil }
        if stamp.standard == standard { return .init(before: self, after: nil) }
        var replacement = self
        var indicator = standard.template
        indicator.rotation = stamp.rotation
        replacement.stamp = indicator
        replacement.contents = indicator.annotationContents
        replacement.nativeStyle = nil
        replacement.nativeStampName = nil
        replacement.nativeStampSignature = nil
        return .init(before: self, after: replacement)
    }

    var isInlineNote: Bool { kind == .note && nativeOriginID == nil && textStyle != nil && noteStyle == nil }
    var isStickyNote: Bool { kind == .note && !isInlineNote }
    var isInlineTextAnnotation: Bool { kind == .textBox || isInlineNote }

    var effectiveNoteStyle: ReaderPDFNoteStyle {
        if let noteStyle { return noteStyle }
        if let color = nativeStyle?.color { return ReaderPDFNoteStyle(color: color) }
        return ReaderPDFNoteStyle()
    }
    var displayAuthor: String? {
        let name = (author ?? nativeStyle?.author)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }
    var displayDate: Date? { modifiedAt ?? (createdAt == Date(timeIntervalSince1970: 0) ? nil : createdAt) }

    func navigationRegion(in pageBox: CGRect) -> CGRect? {
        guard hasValidGeometry else { return nil }
        guard let points = quadrilateralPoints else {
            let region = bounds.intersection(pageBox)
            return region.isEmpty ? nil : region
        }
        for start in stride(from: 0, to: points.count, by: 4) {
            let quad = points[start..<(start + 4)]
            let x = quad.map(\.x)
            let y = quad.map(\.y)
            guard let left = x.min(), let right = x.max(), let bottom = y.min(), let top = y.max() else { continue }
            let region = CGRect(x: left, y: bottom, width: right - left, height: top - bottom).intersection(pageBox)
            if !region.isEmpty { return region }
        }
        return nil
    }

    static func originalIdentity(pageID: String, annotation: String) -> String {
        SHA256.hash(data: Data("\(pageID)\u{0}\(annotation)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func nativeID(_ origin: String, for scope: ReaderBookGeneration) -> String {
        let seed = "\(scope.key)\u{0}\(origin)"
        return SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var hasValidGeometry: Bool {
        guard !bounds.isNull, !bounds.isEmpty,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy({
                  $0.isFinite && abs($0) <= 10_000_000
              }), fontSize.map({ kind == .textBox && (8...13).contains($0) }) ?? true,
              (reviewHistory?.count ?? 0) <= 4096,
              reviewHistory?.allSatisfy({ ($0.author?.utf8.count ?? 0) <= 512 && ($0.date?.timeIntervalSince1970.isFinite ?? true) }) ?? true,
              nativeStyle?.isValid ?? true, (author?.utf8.count ?? 0) <= 512, (reviewer?.utf8.count ?? 0) <= 512,
              textStyle.map({ (kind == .textBox || isInlineNote) && $0.isValid }) ?? true,
              callout.map({ kind == .textBox && $0.isValid }) ?? true,
              vertexShape.map({ kind == .rectangle && $0.isValid }) ?? true,
              markupColor.map({ kind.isTextMarkup && $0.isValid }) ?? true,
              shapeStyle.map({ kind.isShape && $0.isValid }) ?? true,
              penStyle.map({ (kind == .ink || kind == .signature) && $0.isValid }) ?? true,
              signatureAppearance.map({ kind == .signature && paths == nil && $0.isValid }) ?? true,
              signatureRotation.map({ signatureAppearance != nil && [0, 90, 180, 270].contains($0) }) ?? true,
              signatureColor.map({ isHandwrittenSignature && $0.isValid }) ?? true,
              noteStyle.map({ kind == .note && $0.isValid }) ?? true,
              kind == .stamp ? stamp?.isValid == true : stamp == nil,
              nativeStampName.map({ kind == .stamp && nativeOriginID != nil && !$0.isEmpty && $0.utf8.count <= 128 }) ?? true,
              nativeStampSignature != true || nativeStampName != nil else { return false }
        if let points = quadrilateralPoints {
            guard kind.isTextMarkup,
                  !points.isEmpty, points.count.isMultiple(of: 4), points.count <= Self.maximumPathPoints,
                  points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000 })
            else { return false }
        }
        switch kind {
        case .signature where signatureAppearance != nil:
            return true
        case .ink, .signature, .arrow:
            guard let paths, !paths.isEmpty, paths.count <= 64 else { return false }
            if kind == .arrow, paths.count != 1 || paths[0].count != 2 { return false }
            let pointCount = paths.reduce(0) { $0 + $1.count }
            guard pointCount <= Self.maximumPathPoints else { return false }
            return paths.allSatisfy { path in
                path.count >= 2 && path.allSatisfy { point in
                    point.x.isFinite && point.y.isFinite && abs(point.x) <= 10_000_000 && abs(point.y) <= 10_000_000
                        && point.x >= bounds.minX && point.x <= bounds.maxX
                        && point.y >= bounds.minY && point.y <= bounds.maxY
                }
            }
        default:
            return paths == nil
        }
    }

    var hasValidNativeIdentity: Bool {
        guard let nativeOriginID else { return true }
        return ReaderBookGeneration.isFingerprint(nativeOriginID)
            && pageID == ReaderPDFAnchor.originalID(at: pageIndex)
            && id == Self.nativeID(nativeOriginID, for: .init(bookID: bookID, number: libraryGeneration ?? 0))
    }
}

enum ReaderPDFSignatureAppearance: Codable, Equatable, Sendable {
    case typed(String)
    case image(Data)

    static let maximumNameLength = 80
    static let maximumInputBytes = 16 * 1024 * 1024
    private static let maximumImageBytes = 128 * 1024
    private static let maximumImageSide = 640

    var isValid: Bool {
        switch self {
        case .typed(let name):
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && name.utf8.count <= 1_024 && name.count <= Self.maximumNameLength
                && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        case .image(let data):
            return Self.imageSize(for: data) != nil
        }
    }

    var imageSize: Size2D? {
        guard case .image(let data) = self else { return nil }
        return Self.imageSize(for: data)
    }

    func pixels() -> RasterPixels? {
        guard case .image(let data) = self, imageSize != nil else { return nil }
        return ImageDecoder.decode(data, mimeType: "image/png", maxSize: Self.maximumImageSide)?.pixels
    }

    static func importingPixels(_ pixels: RasterPixels) throws -> Self? {
        let original = try PDFStampImage.pngData(for: pixels)
        for side in [maximumImageSide, 480, 320, 240, 160] {
            if side >= max(pixels.width, pixels.height) {
                if original.count <= maximumImageBytes { return .image(original) }
                continue
            }
            guard let reduced = ImageDecoder.decode(original, mimeType: "image/png", maxSize: side)?.pixels else { return nil }
            let data = try PDFStampImage.pngData(for: reduced)
            if data.count <= maximumImageBytes { return .image(data) }
        }
        return nil
    }

    static func importingImage(_ data: Data) -> Self? {
        guard data.count <= maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...20_000).contains(width), (1...20_000).contains(height),
              width * height <= 80_000_000 else { return nil }
        for size in [maximumImageSide, 480, 320, 240, 160] {
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size
            ] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination), data.length <= maximumImageBytes {
                return .image(data as Data)
            }
        }
        return nil
    }

    private static func imageSize(for data: Data) -> Size2D? {
        guard data.count <= maximumImageBytes,
              let size = ImageDecoder.decode(data, mimeType: "image/png")?.size,
              (1...Double(maximumImageSide)).contains(size.width),
              (1...Double(maximumImageSide)).contains(size.height) else { return nil }
        return size
    }
}

struct ReaderPDFStamp: Codable, Equatable, Identifiable, Sendable {
    enum Timestamp: String, Codable, CaseIterable, Identifiable, Sendable {
        case date, time, dateAndTime

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .date: "Date"
            case .time: "Time"
            case .dateAndTime: "Date and Time"
            }
        }
    }

    enum Standard: String, CaseIterable, Codable, Sendable {
        case approved = "Approved"
        case rejected = "NotApproved"
        case draft = "Draft"
        case final = "Final"
        case void = "Void"
        case forComment = "ForComment"
        case completed = "Completed"
        case confidential = "Confidential"
        case forPublicRelease = "ForPublicRelease"
        case notForPublicRelease = "NotForPublicRelease"
        case preliminary = "PreliminaryResults"
        case information = "ForInformation"
        case check = "Check"
        case cross = "Cross"
        case blackCheck = "BlackCheck"
        case blackCross = "BlackCross"
        case witness = "Witness"
        case initialHere = "InitialHere"
        case signHere = "SignHere"
        case revised = "Revised"

        var label: String {
            switch self {
            case .rejected: "NOT APPROVED"
            case .forComment: "FOR COMMENT"
            case .forPublicRelease: "FOR PUBLIC RELEASE"
            case .notForPublicRelease: "NOT FOR PUBLIC RELEASE"
            case .preliminary: "PRELIMINARY RESULTS"
            case .information: "INFORMATION ONLY"
            case .signHere: "SIGN HERE"
            case .initialHere: "INITIAL HERE"
            case .check, .blackCheck: "✓"
            case .cross, .blackCross: "✕"
            default: rawValue.uppercased()
            }
        }

        var color: ReaderPDFAnnotationStyle.Color {
            switch self {
            case .approved, .final, .completed, .check: .init(red: 0.24, green: 0.42, blue: 0.16, alpha: 1)
            case .rejected, .void, .signHere, .cross: .init(red: 0.67, green: 0.19, blue: 0.14, alpha: 1)
            case .blackCheck, .blackCross: .init(red: 0, green: 0, blue: 0, alpha: 1)
            case .witness: .init(red: 0.52, green: 0.33, blue: 0.09, alpha: 1)
            case .initialHere: .init(red: 0.36, green: 0.28, blue: 0.65, alpha: 1)
            default: .init(red: 0.21, green: 0.30, blue: 0.58, alpha: 1)
            }
        }

        var template: ReaderPDFStamp { ReaderPDFStamp(text: label, standard: self, color: color) }
    }

    let text: String
    let standard: Standard?
    let color: ReaderPDFAnnotationStyle.Color
    var revisionLine: String? = nil
    var image: ReaderPDFSignatureAppearance? = nil
    var rotation: Int? = nil
    var timestamp: Timestamp? = nil
    var hidesLabel: Bool? = nil

    static let standardStamps = Standard.allCases.map(\.template)
    var id: String { standard?.rawValue ?? text }
    var accessibleName: String {
        switch standard {
        case .check: String(appLocalized: "Green Checkmark")
        case .cross: String(appLocalized: "Red Cross")
        case .blackCheck: String(appLocalized: "Black Checkmark")
        case .blackCross: String(appLocalized: "Black Cross")
        default: text
        }
    }
    var annotationContents: String {
        if hidesLabel == true { return revisionLine ?? "" }
        return revisionLine.map { "\(text)\n\($0)" } ?? text
    }

    var orientedImageSize: CGSize? {
        guard let image = image?.imageSize else { return nil }
        return (rotation ?? 0).isMultiple(of: 180)
            ? CGSize(width: image.width, height: image.height)
            : CGSize(width: image.height, height: image.width)
    }

    var nominalSize: CGSize {
        if let image = orientedImageSize {
            let scale = min(144 / image.width, 84 / image.height)
            return CGSize(width: image.width * scale, height: image.height * scale)
        }
        if let timestamp {
            if hidesLabel == true {
                let width: CGFloat = switch timestamp {
                case .time: 86
                case .date: 142
                case .dateAndTime: 216
                }
                return CGSize(width: width, height: 36)
            }
            return CGSize(width: min(228, max(128, CGFloat(text.count) * 9)), height: 52)
        }
        return switch standard {
        case .check, .cross, .blackCheck, .blackCross: CGSize(width: 42, height: 42)
        case .witness, .initialHere, .signHere: CGSize(width: 127, height: 34)
        case .revised: CGSize(width: 110, height: 52)
        default: CGSize(width: min(228, max(86, CGFloat(text.count) * 9)), height: 36)
        }
    }

    var isValid: Bool {
        Self.isValidLabel(text) && color.isValid
            && (timestamp == nil || (standard == nil && image == nil))
            && (hidesLabel != true || timestamp != nil)
            && (revisionLine.map { (standard == .revised || timestamp != nil) && Self.isValidLabel($0) } ?? true)
            && hasValidImage
            && (rotation.map { [0, 90, 180, 270].contains($0) } ?? true)
    }

    private var hasValidImage: Bool {
        guard let image else { return true }
        guard case .image = image else { return false }
        return standard == nil && revisionLine == nil && image.isValid
    }

    func applied(at date: Date = .now, timeZone: TimeZone = .current) -> Self {
        guard revisionLine == nil, standard == .revised || timestamp != nil else { return self }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = switch timestamp {
        case .date: "MMM d, yyyy"
        case .time: "HH:mm"
        case .dateAndTime, nil: "HH:mm, MMM d, yyyy"
        }
        var stamp = self
        stamp.revisionLine = formatter.string(from: date)
        return stamp
    }

    private static func isValidLabel(_ label: String) -> Bool {
        !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && label.unicodeScalars.count <= 64
            && !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

struct ReaderPDFNoteStyle: Codable, Equatable, Sendable {
    enum Weight: String, CaseIterable, Codable, Identifiable {
        case regular, medium, bold, italic
        var id: Self { self }
    }

    var color: ReaderPDFAnnotationStyle.Color? = .init(red: 1, green: 0.94, blue: 0, alpha: 1)
    var size: CGFloat = 12
    var weight = Weight.regular

    var isValid: Bool { (6...48).contains(size) && (color?.isValid ?? true) }
}

struct ReaderPDFPenStyle: Codable, Equatable, Sendable {
    var width: CGFloat = 3
    var opacity: CGFloat = 1
    var variableWidth = false
    var color: ReaderPDFAnnotationStyle.Color? = .init(red: 1, green: 0, blue: 0, alpha: 1)

    var isValid: Bool {
        (0.5...24).contains(width) && (0...1).contains(opacity) && (color?.isValid ?? true)
    }
}

struct ReaderPDFCallout: Codable, Equatable, Sendable {
    enum Ending: String, CaseIterable, Identifiable, Codable, Sendable {
        case none = "None", openArrow = "OpenArrow", closedArrow = "ClosedArrow"

        var id: Self { self }
    }

    var tip: CGPoint
    var knee: CGPoint
    var attachment: CGPoint
    var width: CGFloat = 1.5
    var ending: Ending = .openArrow
    var borderColor: ReaderPDFAnnotationStyle.Color?
    var borderLine: ReaderPDFShapeStyle.Line?

    var points: [CGPoint] { [tip, knee, attachment] }
    func textHorizontalInset(imported: Bool) -> CGFloat {
        // Imported /RD bounds already define the border centerline. Extra
        // authoring padding can push the last word onto a second line.
        width / 2 + (imported ? 0 : 2)
    }

    func attached(to bounds: CGRect) -> Self {
        var geometry = self
        geometry.attachment.x = bounds.minX
        geometry.attachment.y = min(bounds.maxY, max(bounds.minY, attachment.y))
        return geometry
    }

    var isValid: Bool {
        (0...24).contains(width) && (borderColor?.isValid ?? true) && borderLine != .scalloped && points.allSatisfy {
            abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000
        }
    }

    mutating func movePoint(_ index: Int, to point: CGPoint) {
        switch index {
        case 0: tip = point
        case 1: knee = point
        case 2: attachment = point
        default: break
        }
    }
}

struct ReaderPDFVertexShape: Codable, Equatable, Sendable {
    var points: [CGPoint]
    var closed: Bool
    var isFreeformCloud: Bool?

    var isValid: Bool {
        (isFreeformCloud != true || closed) && ((closed ? 3 : 2)...ReaderPDFMark.maximumPathPoints).contains(points.count) && points.allSatisfy {
            abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000
        }
    }
}

struct ReaderPDFCloudBorder: Codable, Equatable, Sendable {
    var intensity: CGFloat = 2
    var insets: [CGFloat]?

    var isValid: Bool {
        (0...2).contains(intensity) && (insets.map { $0.count == 4 && $0.allSatisfy { (0...10_000_000).contains($0) } } ?? true)
    }
}

struct ReaderPDFShapeStyle: Codable, Equatable, Sendable {
    enum Ends: String, Codable, CaseIterable { case none, arrow, doubleArrow }
    enum Line: String, Codable, CaseIterable {
        case solid, dotted, dashed, longDash, dashDot, scalloped

        var dashes: [CGFloat] {
            switch self {
            case .solid, .scalloped: []
            case .dotted: [1, 3]
            case .dashed: [4, 3]
            case .longDash: [9, 4]
            case .dashDot: [7, 3, 1, 3]
            }
        }
    }
    enum Pattern: String, Codable, CaseIterable { case none, grid, dots, diagonal, crosshatch, stipple, weave }

    var width: CGFloat = 3
    var line = Line.solid
    var ends = Ends.arrow
    var pattern = Pattern.none
    var opacity: CGFloat = 1
    var stroke: ReaderPDFAnnotationStyle.Color? = .init(red: 1, green: 0, blue: 0, alpha: 1)
    var fill: ReaderPDFAnnotationStyle.Color?
    var cloud: ReaderPDFCloudBorder?
    var patternRotation: Int?

    var isValid: Bool {
        (0.5...24).contains(width) && (0...1).contains(opacity)
            && (stroke?.isValid ?? true) && (fill?.isValid ?? true) && (cloud?.isValid ?? true)
            && (patternRotation.map { [0, 45, 90, 135].contains($0) } ?? true)
    }
}

struct ReaderPDFTextStyle: Codable, Equatable, Sendable {
    var fontName: String?
    var size: CGFloat = 13
    var foreground: ReaderPDFAnnotationStyle.Color?
    var background: ReaderPDFAnnotationStyle.Color?
    var rotation = 0

    var isValid: Bool {
        (4...144).contains(size) && (fontName?.utf8.count ?? 0) <= 128
            && (foreground?.isValid ?? true) && (background?.isValid ?? true)
            && [0, 90, 180, 270].contains(rotation)
    }
}

struct ReaderPDFAnnotationStyle: Codable, Equatable, Sendable {
    struct Color: Codable, Equatable, Sendable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        var isValid: Bool { [red, green, blue, alpha].allSatisfy { (0...1).contains($0) } }
        var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    }

    var color: Color?
    var interiorColor: Color?
    var fontColor: Color?
    var fontName: String?
    var fontSize: CGFloat?
    var alignment: Int?
    var author: String?
    var displayed: Bool
    var printed: Bool
    var noteIcon: Int?
    var startLine: Int?
    var endLine: Int?
    var lineWidth: CGFloat?
    var borderStyle: Int?
    var dashPattern: [CGFloat]?

    var isValid: Bool {
        [color, interiorColor, fontColor].compactMap { $0 }.allSatisfy(\.isValid)
            && (fontName?.utf8.count ?? 0) <= 128 && (author?.utf8.count ?? 0) <= 512
            && (fontSize.map { (1...300).contains($0) } ?? true)
            && (lineWidth.map { (0...512).contains($0) } ?? true)
            && (dashPattern.map { $0.count <= 32 && $0.allSatisfy { (0...1024).contains($0) } } ?? true)
    }
}

/// Keep the ordered IDs and their reverse lookup together across revision changes.
#if os(macOS)
// Export writes the mark ID to /NM. Adoption derives a new ID from that
// name and the physical page in the saved file, even for reordered pages.
struct ReaderPDFSavedSelection {
    private let origins: [String: String]

    init(ids: Set<String>, marks: [ReaderPDFMark], order: ReaderPDFPageOrder) {
        var origins: [String: String] = [:]
        for mark in marks where ids.contains(mark.id) {
            guard let index = order.index(for: mark) else { continue }
            origins[mark.id] = ReaderPDFMark.originalIdentity(
                pageID: ReaderPDFAnchor.originalID(at: index), annotation: "name:" + mark.id)
        }
        self.origins = origins
    }

    func resolve(in marks: [ReaderPDFMark]) -> [String: ReaderPDFMark] {
        guard !origins.isEmpty else { return [:] }
        var byOrigin: [String: ReaderPDFMark] = [:]
        var duplicates = Set<String>()
        for mark in marks {
            guard let origin = mark.nativeOriginID else { continue }
            if byOrigin.updateValue(mark, forKey: origin) != nil { duplicates.insert(origin) }
        }
        return origins.compactMapValues { duplicates.contains($0) ? nil : byOrigin[$0] }
    }
}
#endif

struct ReaderPDFPageOrder: Sendable {
    let ids: [String]
    let indices: [String: Int]

    init(_ ids: [String]) {
        self.ids = ids
        indices = Dictionary(ids.enumerated().lazy.map { ($0.element, $0.offset) },
                             uniquingKeysWith: { first, _ in first })
    }

    func index(for mark: ReaderPDFMark) -> Int? {
        indices[mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)]
    }
}

enum ReaderPDFAnchor {
    static let maximumPages = 12_000

    static func originalIndex(of value: String) -> Int? {
        if let number = value.split(separator: "-").last, value.hasPrefix("original-"),
           let index = Int(number), index >= 0, index < maximumPages,
           value == originalID(at: index) { return index }
        return nil
    }

    static func originalID(at index: Int) -> String { "original-\(index)" }
}

struct ReaderPDFMarkEdit: Sendable {
    let before: ReaderPDFMark?
    let after: ReaderPDFMark?

    // A pending drag must never mask a newer revision of the annotation.
    func geometryPreview(for stored: ReaderPDFMark) -> ReaderPDFMark? {
        guard let before, let after, before.id == stored.id, before == stored,
              before.id == after.id, before.pageID == after.pageID, before.pageIndex == after.pageIndex,
              before.bounds != after.bounds || before.paths != after.paths ||
              before.vertexShape != after.vertexShape || before.callout != after.callout else { return nil }
        return after
    }

    var inverse: Self { Self(before: after, after: before) }
}

struct ReaderPDFEmbeddedAnnotation: Codable, Hashable, Sendable {
    let id: String
    let pageID: String
    let version: String
    var nativeOriginID: String?
    var embeddedID: String?

    var name: String { embeddedID ?? id }

    var isValid: Bool {
        (UUID(uuidString: id) != nil || ReaderBookGeneration.isFingerprint(id))
            && (UUID(uuidString: name) != nil || ReaderBookGeneration.isFingerprint(name))
            && (nativeOriginID.map(ReaderBookGeneration.isFingerprint) ?? true)
            && ReaderPDFAnnotationVersion.counter(of: version) != nil
    }

    static func valid(_ entries: [Self], on pages: [String]) -> Bool {
        entries.isEmpty || valid(entries, on: ReaderPDFPageOrder(pages))
    }

    static func valid(_ entries: [Self], on order: ReaderPDFPageOrder) -> Bool {
        var ids = Set<String>()
        var names = Set<String>()
        return entries.allSatisfy {
            $0.isValid && order.indices[$0.pageID] != nil &&
                ids.insert($0.id).inserted && names.insert($0.name).inserted
        }
    }
}

enum ReaderPDFAnnotationVersion {
    static func counter(of version: String) -> UInt64? {
        guard version.utf8.count == 54, version.hasPrefix("p"), version.dropFirst(17).first == "-",
              UUID(uuidString: String(version.dropFirst(18))) != nil,
              let count = UInt64(version.dropFirst().prefix(16), radix: 16), count > 0 else { return nil }
        return count
    }
}
