import CoreGraphics
import Foundation
import GraphicsCore
import PDFObjectStore

public enum PDFAnnotationAppearance: Sendable, Equatable {
    case automatic
    case image(PDFStampImage)
    case vector(PDFVectorAppearance)
    case imported(PDFImportedAppearance)

    var overridesDefault: Bool {
        if case .automatic = self { return false }
        return true
    }
}

/// An immutable normal Form XObject and its resource graph, retained independently of the page.
public final class PDFImportedAppearance: Sendable, Equatable {
    private let source: Data
    private let page: Int
    private let index: Int

    let selector: PDFValue?

    init(source: Data, page: Int, index: Int, selector: PDFValue? = nil) {
        self.selector = selector
        self.source = source
        self.page = page
        self.index = index
    }

    func selectingStampState(_ name: String) throws -> PDFImportedAppearance {
        let value = try PDFObjectStore(source).stampSelector(page: page, index: index, name: name)
        return PDFImportedAppearance(source: source, page: page, index: index, selector: value)
    }

    public static func == (lhs: PDFImportedAppearance, rhs: PDFImportedAppearance) -> Bool {
        lhs === rhs
    }

    /// Apply pending edits to an isolated source revision. Only the resulting
    /// normal Form and its dependencies enter the destination object store.
    func stampArtwork(bounds: CGRect, degrees: Int, tint: PDFInkColor?) throws -> PDFImportedAppearance {
        guard degrees != 0 || tint != nil else { return self }
        var edit = PDFEdit(page: page + 1, action: .comment(index: index, text: ""))
        if degrees != 0 {
            let document = try PDFDocumentRef(data: source)
            guard let original = document.page(at: page + 1) else { throw PDFUnsupported("stamp source page") }
            edit.stampTurn = (Rect2D(bounds).applying(try PageGeometry(original).pageTransform), degrees)
        }
        edit.metadata.stampState = selector
        edit.signatureTint = tint
        let updated = try PDFEditingDocument.applying([edit], to: source, calculation: nil)
        return PDFImportedAppearance(source: updated, page: page, index: index)
    }

    func write(to destination: PDFObjectStore, preserveStates: Bool = false) throws
        -> (ref: PDFObjectReference, state: Data?, states: Data?) {
        let input = try source == destination.source ? destination : PDFObjectStore(source)
        return try destination.normalAppearance(from: input, page: page, index: index,
                                                preserveStates: preserveStates, selector: selector)
    }
}

/// Local, bottom-left origin. The canvas is fitted to the annotation rectangle on each axis.
public struct PDFVectorAppearance: Sendable, Equatable {
    public enum Command: Sendable, Equatable {
        case fill([PathElement2D], color: PDFInkColor)
        case stroke([PathElement2D], color: PDFInkColor, width: Double)
        case text(String, in: Rect2D, size: Double, color: PDFInkColor)
    }

    public let size: Size2D
    public let commands: [Command]
    let body: String

    public init(size: Size2D, commands: [Command]) throws {
        guard (0.001...1e6).contains(size.width), (0.001...1e6).contains(size.height),
              (1...4096).contains(commands.count) else { throw PDFUnsupported("appearance canvas") }
        var pathBudget = 65536, textBudget = 8192
        var output = ""
        func paint(_ color: PDFInkColor) throws -> String {
            try color.checkedComponents().map { try numberString($0) }.joined(separator: " ")
        }
        func path(_ elements: [PathElement2D]) throws -> String {
            guard elements.count >= 2, elements.count <= pathBudget else { throw PDFUnsupported("appearance path") }
            pathBudget -= elements.count
            return try PDFSnapshotDrawing.encode(elements)
        }
        for command in commands {
            try Task.checkCancellation()
            switch command {
            case .fill(let elements, let color):
                output += try paint(color) + " rg " + path(elements) + "f\n"
            case .stroke(let elements, let color, let width):
                guard (0.01...1000).contains(width) else { throw PDFUnsupported("appearance line width") }
                output += try paint(color) + " RG " + numberString(width) + " w " + path(elements) + "S\n"
            case .text(let string, let frame, let fontSize, let color):
                guard !string.isEmpty, string.utf8.count <= textBudget else { throw PDFUnsupported("appearance text") }
                textBudget -= string.utf8.count
                let box = try Geometry64.checked(frame)
                let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: box.minY + box.maxY)
                let text = try TextAppearance(text: string, box: box, pageToUser: flip, requested: fontSize, shrink: true)
                output += try paint(color) + " rg\n" + text.paths
            }
            guard output.utf8.count <= 8 << 20 else { throw PDFUnsupported("appearance size") }
        }
        self.size = size
        self.commands = commands
        body = output
    }
}


extension PDFAnnotation {
    @_spi(PDFRendering) public func reusingStampAppearance(rotation: Int, tint: PDFInkColor?) throws -> PDFAnnotationAppearance? {
        guard let importedAppearance else { return nil }
        return .imported(try importedAppearance.stampArtwork(bounds: bounds, degrees: rotation, tint: tint))
    }
}
