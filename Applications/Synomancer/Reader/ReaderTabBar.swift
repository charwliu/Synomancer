import SwiftUI

extension EnvironmentValues {
    @Entry var readerTabIsActive = true
    @Entry var readerPDFRevisionWrites: ReaderPDFRevisionWrites? = nil
}

struct ReaderTabBar: View {
    let tabs: ReaderTabs
    let select: (ReaderTabs.Selection) -> Void
    let close: (String) -> Void

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    tab(.library, title: String(localized: "Library"), icon: "books.vertical")
                        .id(ReaderTabs.Selection.library)
                    ForEach(tabs.books) { book in
                        tab(.book(book.id), title: book.title, icon: nil)
                            .id(ReaderTabs.Selection.book(book.id))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .onChange(of: tabs.selection, initial: true) { _, selection in
                scroll.scrollTo(selection, anchor: .center)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityLabel("Reading Tabs")
    }

    private func tab(_ selection: ReaderTabs.Selection, title: String, icon: String?) -> some View {
        let selected = tabs.selection == selection
        return HStack(spacing: 2) {
            Button { select(selection) } label: {
                HStack(spacing: 6) {
                    if let icon { Image(systemName: icon) }
                    Text(title).lineLimit(1).truncationMode(.middle)
                }
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .frame(minHeight: 30)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(title)

            if case .book(let id) = selection {
                Button { close(id) } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.medium))
                        .frame(width: 28, height: 30)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close \(title)")
                .help("Close Tab")
            }
        }
        .frame(maxWidth: 220)
        .background(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(0.05), in: .rect(cornerRadius: 6))
    }
}
