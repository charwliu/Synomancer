@_spi(PDFRendering) import PDFCore
import SwiftUI

/// Coordinates remain in page space until the viewport lays out the editor.
struct ViewerFloatingTarget {
    let page: Int
    let bounds: CGRect
    let item: PDFReadingAnnotation?
    let isNote: Bool
    let color: PDFInkColor
    var noteSize = 12
    var noteStyle = 0
    var font: Font {
        guard isNote else { return .system(size: 14) }
        let style = item?.noteStyle ?? noteStyle
        let size = min(48, max(6, item?.noteSize ?? noteSize))
        let font = Font.system(size: CGFloat(size), weight: style == 1 ? .medium : style == 2 ? .bold : .regular)
        return style == 3 ? font.italic() : font
    }

    @MainActor func finish(_ model: ViewerModel, close: () -> Void) {
        let text = model.draft
        if let item = self.item {
            guard text != (item.contents ?? "") || model.noteColor != nil else { close(); return }
            var edit = PDFEdit(page: self.page, action: .comment(index: item.id, text: text))
            edit.annotationColor = model.noteColor
            model.edit([edit])
        } else {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { close(); return }
            let point = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
            var edit = PDFEdit(page: self.page, action: .note(at: point, text: text, color: model.noteColor ?? self.color))
            edit.noteFont = (self.noteSize, self.noteStyle)
            model.edit([edit])
        }
    }
}

struct ViewerFloatingEditor: View {
    @Bindable var model: ViewerModel
    let revision: UUID
    let target: ViewerFloatingTarget
    let anchor: CGRect?
    let close: () -> Void
    let details: () -> Void
    @State private var palette = false
    @State private var deleting = false
    @FocusState private var focused: Bool

    private static let colors: [PDFInkColor] = [
        .init(red: 1, green: 0.97, blue: 0.57), .init(red: 1, green: 0.69, blue: 0.65),
        .init(red: 0.97, green: 0.85, blue: 0.65), .init(red: 0.82, green: 0.91, blue: 0.72),
        .init(red: 0.67, green: 0.78, blue: 0.99), .init(red: 0.67, green: 0.55, blue: 0.96),
        .init(red: 0.84, green: 0.84, blue: 0.84)
    ]

    private var editable: Bool { model.current?.canEditPages == true && target.item?.supportsEditing != false }
    private var paper: Color {
        guard target.isNote else { return .white }
        let ink = model.noteColor ?? target.color
        if ink == .yellow || ink == Self.colors[0] { return Color(red: 1, green: 0.985, blue: 0.815) }
        return Color(red: 0.62 + 0.38 * ink.r, green: 0.62 + 0.38 * ink.g, blue: 0.62 + 0.38 * ink.b)
    }

    private func finish() {
        guard model.current?.id == revision, !model.operation else { return }
        guard editable else { close(); return }
        target.finish(model, close: close)
        // Dismiss on a successful revision change. Keep the draft if PDFCore rejects it.
    }

    private var footer: some View {
        HStack(spacing: 0) {
            if palette {
                Button("Close", systemImage: "xmark") { palette = false }.tint(.white)
                ForEach(Self.colors.indices, id: \.self) { index in
                    let ink = Self.colors[index]
                    Spacer(minLength: 1)
                    Button {
                        model.noteColor = ink == target.color ? nil : ink
                        palette = false
                        focused = true
                    } label: {
                        Circle().fill(Color(red: ink.r, green: ink.g, blue: ink.b))
                            .frame(width: 17, height: 17).frame(minWidth: 26, minHeight: 40)
                    }.accessibilityLabel(Text(["Yellow", "Red", "Orange", "Green", "Blue", "Purple", "Gray"][index] as String))
                }
            } else if editable {
                Button { palette = true } label: {
                    Circle().fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red],
                                                 center: .center)).frame(width: 20, height: 20)
                        .frame(width: 32, height: 40)
                }.accessibilityLabel(Text("Color"))
                Spacer()
                Button(role: .destructive) {
                    if target.item == nil { close() } else { deleting = true }
                } label: {
                    Label("Delete Note", systemImage: "trash").font(.title3).foregroundStyle(.red)
                        .frame(width: 32, height: 40)
                }
            } else {
                Spacer()
                Button("Close", systemImage: "xmark", action: close)
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(palette ? Color.white : .black)
        .padding(.horizontal, 10).frame(height: 44)
        .background(palette ? Color(white: 0.23) : .clear)
    }

    private func rect(in size: CGSize) -> CGRect {
        let source = anchor ?? CGRect(x: size.width / 2 - 175, y: size.height / 2 - 112, width: 0, height: 0)
        let w = min(size.width, target.isNote ? 350 : max(120, source.width))
        let h = min(size.height, target.isNote ? 225 : max(44, source.height))
        let y = target.isNote ? source.maxY + 8 : source.minY
        return CGRect(x: min(max(0, source.minX), size.width - w),
                      y: min(max(0, y), size.height - h), width: w, height: h)
    }

    var body: some View {
        GeometryReader { proxy in
            let box = rect(in: proxy.size)
            Color.clear.contentShape(Rectangle()).onTapGesture { finish() }.accessibilityHidden(true)
            VStack(spacing: 0) {
                TextEditor(text: $model.draft)
                    .font(target.font)
                    .scrollContentBackground(.hidden).focused($focused)
                    .foregroundStyle(.black).disabled(!editable)
                    .padding(target.isNote ? 10 : 2)
                    .accessibilityLabel(target.isNote ? Text("Note") : Text("Text box"))
                if target.isNote { footer }
            }
            .environment(\.colorScheme, .light)
            .frame(width: box.width, height: box.height)
            .background(paper)
            .clipShape(.rect(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).stroke(target.isNote ? Color.black.opacity(0.25) : .accentColor) }
            .position(x: box.midX, y: box.midY)
            .background {
                Button("Update", action: finish).keyboardShortcut(.return, modifiers: .command).opacity(0)
                Button("Cancel", action: close).keyboardShortcut(.cancelAction).opacity(0)
            }
            .contextMenu {
                if target.item != nil && model.noteColor == nil {
                    Button("Properties", action: details)
                }
            }
        }
        .disabled(model.operation)
        .onAppear { focused = editable }
        .confirmationDialog("Delete annotation?", isPresented: $deleting) {
            Button("Delete", role: .destructive) {
                guard model.current?.id == revision, editable, let item = target.item else { return }
                model.edit([.init(page: target.page, action: .remove(index: item.id))])
            }
        }
    }
}
