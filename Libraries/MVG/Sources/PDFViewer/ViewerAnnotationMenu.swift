@_spi(PDFRendering) import PDFCore
import PDFRenderer
import SwiftUI

/// Menu actions address the original page slot, never whichever annotation
/// happens to be selected by the time a contextual menu is dismissed.
struct ViewerAnnotationMenu: View {
    let model: ViewerModel
    let revision: ViewerRevision
    let page: Int
    let item: PDFReadingAnnotation
    let available: Bool
    let displayWidth: CGFloat?
    var delete: (() -> Void)?

    private var current: Bool { model.current?.id == revision.id && !model.operation }
    private var editable: Bool { available && current && revision.canEditPages && item.supportsEditing }
    private var markup: Bool { PDFMarkupStyle(rawValue: item.kind) != nil }
    private var completed: Bool { item.review?.state == .completed }
    private var canRotate: Bool {
        (item.kind == "Stamp" && item.hasStampAppearance) || item.textStyle?.points.isEmpty == true ||
            (item.isHandwrittenSignature && !item.signaturePaths.isEmpty && item.annotationStroke != nil)
    }
    private var canFlip: Bool {
        guard item.kind == "Line", let pen = item.annotationStroke else { return false }
        return (pen.start == .none && [.openArrow, .closedArrow].contains(pen.end)) ||
            (pen.end == .none && [.openArrow, .closedArrow].contains(pen.start))
    }

    var body: some View {
        if !item.isHandwrittenSignature {
            Button("Copy", action: copy).disabled(!revision.reader.allowsCopying || !current)
        }
        Button("Delete", role: .destructive) {
            guard editable else { return }
            if let delete { delete() } else { apply(.remove(index: item.id)) }
        }.disabled(!editable)
        Divider()
        Button(completed ? "Mark as Incomplete" : "Mark as Completed") {
            apply(.review(index: item.id, state: completed ? .reset : .completed, author: nil))
        }.disabled(!editable)
        Divider()
        Button("Bring to Front") { stack(true) }.disabled(!editable)
        Button("Send to Back") { stack(false) }.disabled(!editable)
        if canFlip {
            Button("Flip Arrow") {
                guard var pen = item.annotationStroke else { return }
                (pen.start, pen.end) = (pen.end, pen.start)
                update { $0.annotationStroke = pen }
            }.disabled(!editable)
        }
        if canRotate {
            Menu("Rotate") {
                Button("Rotate 90° Left") { rotate(90) }
                Button("Rotate 90° Right") { rotate(-90) }
                Button("Rotate 180°") { rotate(180) }
            }.disabled(!editable)
        }
        if markup {
            Menu("Color") {
                swatch("Yellow", 1, 0.83, 0.09)
                swatch("Red", 1, 0.22, 0.28)
                swatch("Green", 0.20, 0.72, 0.40)
                swatch("Blue", 0.12, 0.51, 0.94)
                swatch("Purple", 0.62, 0.35, 0.91)
            }.disabled(!editable || item.annotationColor == nil)
        }
    }

    private func swatch(_ title: LocalizedStringKey, _ r: Double, _ g: Double, _ b: Double) -> some View {
        Button {
            update { $0.annotationColor = PDFInkColor(red: r, green: g, blue: b) }
        } label: {
            Label { Text(title) } icon: { Image(systemName: "circle.fill").foregroundStyle(Color(red: r, green: g, blue: b)) }
        }
    }

    private func stack(_ front: Bool) {
        guard editable else { return }
        let number = page, slot = item.id
        model.change { editor, id in
            try await editor.stackAnnotation(page: number, slot: slot, front: front, expected: id)
        }
    }

    private func apply(_ action: PDFPageEdit) {
        guard editable else { return }
        model.edit([PDFEdit(page: page, action: action)])
    }

    private func update(_ configure: (inout PDFEdit) throws -> Void) {
        guard editable else { return }
        var edit = PDFEdit(page: page, action: .comment(index: item.id, text: item.contents ?? ""))
        do {
            try configure(&edit)
            model.edit([edit])
        } catch { model.error = error.localizedDescription }
    }

    private func rotate(_ degrees: Int) {
        let bounds = item.bounds, size = revision.sizes[page - 1]
        guard !bounds.isEmpty else { return }
        if let style = item.textStyle, style.points.isEmpty, let frame = item.textFrame {
            update { edit in
                let next = try PDFTextBoxStyle(font: style.font, size: style.size,
                    rotation: (style.rotation + degrees + 360) % 360, ink: style.ink, paper: style.paper,
                    ending: style.ending, border: style.border, width: style.width, dash: style.dash,
                    autoFit: style.autoFit, alignment: style.alignment)
                edit.textReplacement = .styledText(in: frame, text: item.contents ?? "", style: next)
            }
            return
        }
        let turn = degrees != 180
        let scale = turn ? min(1, size.width / bounds.height, size.height / bounds.width) : 1
        let w = (turn ? bounds.height : bounds.width) * scale
        let h = (turn ? bounds.width : bounds.height) * scale
        let box = CGRect(x: min(max(0, bounds.midX - w / 2), size.width - w),
                         y: min(max(0, bounds.midY - h / 2), size.height - h), width: w, height: h)
        if item.kind == "Stamp" {
            update { $0.stampTurn = (box, degrees) }
        } else if let pen = item.annotationStroke, let ink = item.annotationColor {
            let transform = CGAffineTransform(translationX: box.midX, y: box.midY)
                .rotated(by: -CGFloat(degrees) * .pi / 180).scaledBy(x: scale, y: scale)
                .translatedBy(x: -bounds.midX, y: -bounds.midY)
            let paths = item.signaturePaths.map { path in path.map { $0.applying(transform) } }
            update {
                $0.signatureInk = true
                $0.stampReplacement = .ink(paths: paths, width: pen.width * scale, color: ink)
                $0.annotationOpacity = item.annotationOpacity
            }
        }
    }

    private func copy() {
        guard current, revision.reader.allowsCopying, !item.isHandwrittenSignature else { return }
        Task {
            do {
                if markup {
                    let excerpts = try await revision.reader.markupExcerpts(page, displayWidth: displayWidth, slots: [item.id])
                    guard current, let text = excerpts[item.id], !text.isEmpty else { return }
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    #else
                    UIPasteboard.general.string = text
                    #endif
                } else {
                    let image = try await Self.preview(revision.copy.data, page, item, revision.sizes[page - 1])
                    guard current else { return }
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([NSImage(cgImage: image, size: item.bounds.size)])
                    #else
                    UIPasteboard.general.image = UIImage(cgImage: image)
                    #endif
                }
            } catch { if current { model.error = error.localizedDescription } }
        }
    }

    @concurrent private static func preview(_ data: Data, _ page: Int, _ item: PDFReadingAnnotation,
                                            _ size: CGSize) async throws -> CGImage {
        let isolated = try PDFEditingDocument.isolatedAnnotation(data, page: page, slot: item.id)
        let renderer = try PDFMetalDocument(viewerData: isolated, password: nil)
        let scale = min(3, 2048 / max(1, item.bounds.width, item.bounds.height))
        let full = CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
        let rect = item.bounds.applying(CGAffineTransform(scaleX: full.width / size.width, y: full.height / size.height))
        return try await renderer.pageRegion(page: page, size: size, pixels: full,
            region: rect.integral.intersection(CGRect(origin: .zero, size: full)), annotations: .screen, displayZoom: 1)
    }
}
