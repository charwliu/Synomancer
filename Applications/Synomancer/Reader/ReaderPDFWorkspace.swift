import PDFViewer
import SwiftUI

/// Original reader presentation. Commands and the Metal surface share one PDFCore revision.
struct ReaderPDFWorkspace: View {
    let content: PDFViewer.Workspace
    #if os(macOS)
    @AppStorage("reader.pdf.toolbarPosition") private var toolbarPosition: ReaderPDFToolbarPosition = .top
    #endif

    var body: some View {
        VStack(spacing: 0) {
            documentToolbar.frame(height: 54).disabled(content.editingProperties)
            Divider()
            #if os(macOS)
            readingArea
                .padding(toolbarPosition.edge, content.selected == nil ? 0 : ReaderPDFToolbarPosition.thickness)
                .overlay { if content.selected != nil { documentModeToolbar.disabled(content.editingProperties) } }
            #else
            if content.selected != nil { documentModeToolbar.frame(height: 44).disabled(content.editingProperties) }
            readingArea
            #endif
        }
    }

    private var readingArea: some View {
        GeometryReader { proxy in
            let bottom = proxy.size.width < 650
            let width: CGFloat = 320
            let height = content.editingProperties
                ? min(proxy.size.height, max(360, proxy.size.height * 0.65))
                : min(260, proxy.size.height * 0.45)
            let reserved = bottom || content.properties == nil ? 0 : width + 1
            let compact = proxy.size.width - reserved < 650
            let layout = bottom ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                pages(compact: compact, width: proxy.size.width - reserved)
                    .disabled(content.editingProperties)
                if let properties = content.properties {
                    Divider()
                    Group {
                        if content.editingProperties && proxy.size.height < 360 {
                            ScrollView { properties.frame(height: 480) }
                        } else {
                            properties
                        }
                    }
                    .frame(width: bottom ? nil : width, height: bottom ? height : nil)
                    .frame(maxWidth: bottom ? .infinity : nil, maxHeight: bottom ? nil : .infinity, alignment: .top)
                    .background(.background)
                }
            }
        }
    }

    private func pages(compact: Bool, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            if content.sidebar.wrappedValue && !compact {
                content.navigationPanel(false).frame(width: 288)
                Divider()
            }
            content.document
        }
        .overlay(alignment: .leading) {
            if content.sidebar.wrappedValue && compact {
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.15).onTapGesture { content.sidebar.wrappedValue = false }
                    content.navigationPanel(true)
                        .frame(width: min(288, width))
                        .background(.background)
                }
            }
        }
    }

    private var documentToolbar: some View {
        let navigation = content.navigation
        let editing = AnyView(documentEditingTools(compact: false))
        let compactEditing = AnyView(documentEditingTools(compact: true))
        let reading = content.reading
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                navigation.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                editing
                Spacer(minLength: 0)
                reading.fixedSize(horizontal: true, vertical: false)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    navigation
                    compactEditing
                    reading
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
    }

    private var documentModeToolbar: some View {
        #if os(macOS)
        ReaderPDFModeToolbar(position: $toolbarPosition) {
            ReaderPDFAnnotationToolButton(title: "Pan", selected: content.pan, action: content.selectPan) { _ in
                Image(systemName: "hand.raised").font(.body)
            }
            .accessibilityIdentifier("ReaderPDFPan")
        } actions: { vertical in
            content.actions(vertical)
        }
        #else
        HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                content.actions(false).fixedSize(horizontal: true, vertical: false)
                ScrollView(.horizontal) { content.actions(false) }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: .infinity)
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityIdentifier("ReaderPDFModeTools")
        #endif
    }

    @ViewBuilder
    private func documentEditingTools(compact: Bool) -> some View {
        if !content.modes.isEmpty {
            HStack(spacing: 8) {
                if compact {
                    #if os(macOS)
                    toolModeButtons
                    #else
                    Menu("Editing Tools", systemImage: "slider.horizontal.3") {
                        ForEach(content.modes, id: \.self) { mode in
                            Button {
                                content.toggle(mode)
                            } label: {
                                if content.selected == mode {
                                    Label(mode.title, systemImage: "checkmark")
                                } else {
                                    Text(mode.title)
                                }
                            }
                        }
                    }
                    #endif
                } else {
                    toolModeButtons
                }
            }
            .padding(.horizontal, compact ? 4 : 10)
            .frame(height: ReaderPresentation.editingToolsHeight)
            #if os(iOS)
            .background(.quaternary, in: .rect(cornerRadius: 11))
            #endif
        }
    }

    private var toolModeButtons: some View {
        HStack(spacing: 2) {
            ForEach(content.modes, id: \.self) { mode in
                Button {
                    content.toggle(mode)
                } label: {
                    Label(mode.title, systemImage: mode.rawValue)
                        .labelStyle(.titleAndIcon)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                        #if os(macOS)
                        .foregroundStyle(content.selected == mode ? Color.accentColor : .primary)
                        #else
                        .background {
                            if content.selected == mode { Capsule().fill(.background) }
                        }
                        .contentShape(.rect)
                        #endif
                }
                #if os(macOS)
                .buttonStyle(ReaderPDFToolbarButtonStyle())
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityAddTraits(content.selected == mode ? .isSelected : [])
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}
