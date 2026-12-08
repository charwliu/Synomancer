#if os(macOS)
import SwiftUI

extension EnvironmentValues {
    @Entry var readerWindowWidth: CGFloat = 0
}

struct ReaderWindowToolbarStrip<Tools: View>: View {
    @ViewBuilder let tools: () -> Tools
    @Environment(\.readerWindowWidth) private var width

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tools().fixedSize(horizontal: true, vertical: false)
            ReaderScrollableWindowToolbar(tools: tools)
        }
        .frame(maxWidth: max(120, width - 194), minHeight: 34)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ReaderWindowToolbar")
    }
}

private struct ReaderScrollableWindowToolbar<Tools: View>: View {
    let tools: () -> Tools
    @State private var position = ScrollPosition()
    @State private var viewport = Viewport()

    private struct Viewport: Equatable {
        var offset: CGFloat = 0
        var width: CGFloat = 0
        var contentWidth: CGFloat = 0

        var end: CGFloat { max(0, contentWidth - width) }
    }

    var body: some View {
        HStack(spacing: 4) {
            scrollButton("Show Previous Reader Tools", systemImage: "chevron.left", direction: -1)
            ScrollView(.horizontal) {
                tools().fixedSize(horizontal: true, vertical: false)
            }
            .scrollPosition($position)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Viewport.self) { geometry in
                Viewport(offset: geometry.visibleRect.minX, width: geometry.containerSize.width,
                         contentWidth: geometry.contentSize.width)
            } action: { _, available in
                viewport = available
            }
            scrollButton("Show Next Reader Tools", systemImage: "chevron.right", direction: 1)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func scrollButton(_ title: LocalizedStringResource, systemImage: String, direction: CGFloat) -> some View {
        let canScroll = direction < 0 ? viewport.offset > 1 : viewport.offset < viewport.end - 1
        let scroll = {
            let target = min(viewport.end, max(0, viewport.offset + direction * viewport.width * 0.8))
            position.scrollTo(x: target)
        }
        return Button(action: scroll) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .focusable(canScroll)
        .onKeyPress(keys: [.space, .return], phases: .down) { _ in
            guard canScroll else { return .ignored }
            scroll()
            return .handled
        }
        .disabled(!canScroll)
        .help(Text(title))
    }
}

#endif
