#if os(iOS)
import QuickLookThumbnailing
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MyFilesBrowsingOptions: DynamicProperty {
    enum Layout: String, CaseIterable, Identifiable {
        case grid, list

        var id: Self { self }
        var title: LocalizedStringKey { self == .grid ? "Grid View" : "List View" }
        var icon: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
    }

    enum Sort: String, CaseIterable, Identifiable {
        case name, modified, size

        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .name: "Name"
            case .modified: "Date Modified"
            case .size: "Size"
            }
        }
    }

    @AppStorage("myFilesBrowserLayout") var layout = Layout.grid
    @AppStorage("myFilesBrowserSort") var sort = Sort.name
    @State var query = ""

    func visible<Entry>(_ entries: [Entry], name: KeyPath<Entry, String>, folder: KeyPath<Entry, Bool>,
                        modified: KeyPath<Entry, Date?>, size: KeyPath<Entry, Int?>) -> [Entry] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { search.isEmpty || $0[keyPath: name].localizedStandardContains(search) }.sorted { lhs, rhs in
            if lhs[keyPath: folder] != rhs[keyPath: folder] { return lhs[keyPath: folder] }
            switch sort {
            case .name: break
            case .modified:
                let left = lhs[keyPath: modified] ?? .distantPast
                let right = rhs[keyPath: modified] ?? .distantPast
                if left != right { return left > right }
            case .size:
                let left = lhs[keyPath: size] ?? -1
                let right = rhs[keyPath: size] ?? -1
                if left != right { return left > right }
            }
            return lhs[keyPath: name].localizedStandardCompare(rhs[keyPath: name]) == .orderedAscending
        }
    }

    var menu: some View {
        Menu {
            Picker("Display Mode", selection: $layout) {
                ForEach(Layout.allCases) { mode in Label(mode.title, systemImage: mode.icon).tag(mode) }
            }
            Picker("Sort By", selection: $sort) {
                ForEach(Sort.allCases) { order in Text(order.title).tag(order) }
            }
        } label: {
            Label("View Options", systemImage: layout.icon)
        }
        .accessibilityIdentifier("MyFilesViewOptions")
    }
}

struct MyFilesBrowser<Entry: Identifiable, Sources: View, Item: View>: View {
    let entries: [Entry]
    let layout: MyFilesBrowsingOptions.Layout
    let searching: Bool
    @ViewBuilder let sources: () -> Sources
    @ViewBuilder let item: (Entry) -> Item

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !searching { sources() }
                if entries.isEmpty {
                    if searching {
                        ContentUnavailableView.search
                    } else {
                        ContentUnavailableView("No Files", systemImage: "folder")
                    }
                } else {
                    switch layout {
                    case .grid:
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 125, maximum: 200), spacing: 16)],
                                  alignment: .leading, spacing: 22) {
                            ForEach(entries, content: item)
                        }
                    case .list:
                        LazyVStack(spacing: 0) {
                            ForEach(entries) { entry in
                                item(entry)
                                if entry.id != entries.last?.id { Divider().padding(.leading, 44) }
                            }
                        }
                    }
                    Text("\(entries.count) items")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
    }
}

struct MyFilesLocationTile: View {
    let title: LocalizedStringKey
    let icon: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24))
                .foregroundStyle(Color.accentColor)
                .frame(width: 52, height: 52)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
            Text(title)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .lineLimit(2, reservesSpace: true)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .foregroundStyle(.primary)
    }
}

struct MyFilesItemLabel: View {
    let name: String
    let isFolder: Bool
    let modified: Date?
    let size: Int?
    let layout: MyFilesBrowsingOptions.Layout
    var checked: Bool? = nil
    var downloaded = true
    var thumbnail: MyFilesThumbnail.Source? = nil

    private var contentType: UTType? { UTType(filenameExtension: (name as NSString).pathExtension) }

    private var icon: String {
        if isFolder { return "folder.fill" }
        let type = contentType
        if type?.conforms(to: .pdf) == true { return "doc.richtext" }
        if type?.conforms(to: .image) == true { return "photo" }
        if type?.conforms(to: .audio) == true { return "waveform" }
        if type?.conforms(to: .movie) == true { return "play.rectangle" }
        if type?.conforms(to: .archive) == true { return "doc.zipper" }
        return "doc"
    }

    private var canPreview: Bool {
        !isFolder && downloaded && (contentType?.conforms(to: .pdf) == true || contentType?.conforms(to: .image) == true)
    }

    var body: some View {
        Group {
            switch layout {
            case .grid:
                VStack(spacing: 6) {
                    ZStack(alignment: .topLeading) {
                        Group {
                            if let thumbnail, canPreview {
                                MyFilesThumbnail(source: thumbnail, icon: icon)
                            } else {
                                symbol.font(.system(size: 48))
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 88, maxHeight: 88)
                        if let checked { checkmark(checked).padding(5) }
                    }
                    .background(.quaternary.opacity(0.37), in: RoundedRectangle(cornerRadius: 12))
                    title.multilineTextAlignment(.center).lineLimit(2, reservesSpace: true)
                    metadata.lineLimit(1)
                }
                .padding(.bottom, 4)
            case .list:
                HStack(spacing: 12) {
                    if let checked { checkmark(checked) }
                    symbol.font(.system(size: 23)).frame(width: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        title.lineLimit(1)
                        metadata.lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if isFolder && checked == nil {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 8)
                .frame(minHeight: 48)
            }
        }
        .foregroundStyle(.primary)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(checked == true ? .isSelected : [])
    }

    private var symbol: some View {
        Image(systemName: icon)
            .foregroundStyle(isFolder ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
    }

    private var title: some View {
        HStack(spacing: 5) {
            Text(verbatim: name).font(.subheadline)
            if !downloaded {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Download")
            }
        }
    }

    private var metadata: some View {
        HStack(spacing: 6) {
            if let modified { Text(modified, format: .dateTime.year().month(.abbreviated).day()) }
            if let size, !isFolder { Text(Int64(size), format: ByteCountFormatStyle(style: .file)) }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func checkmark(_ checked: Bool) -> some View {
        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 20))
            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
            .background(.background, in: Circle())
            .accessibilityHidden(true)
    }
}

struct MyFilesThumbnail: View {
    enum Source: Sendable {
        case store(MyFilesEntry)
        case disk(MyFilesDiskEntry, access: ReaderImportSource?)

        var cacheKey: String {
            switch self {
            case .store(let entry): "\(entry.id):\(entry.revision)"
            case .disk(let entry, _): "\(entry.id.path):\(String(describing: entry.stamp))"
            }
        }
    }

    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    let source: Source
    let icon: String
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 132, maxHeight: 76)
            } else {
                Image(systemName: icon).font(.system(size: 42)).foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
        .task(id: source.cacheKey) {
            image = await thumbnail()
        }
    }

    private func thumbnail() async -> UIImage? {
        let key = source.cacheKey as NSString
        if let cached = Self.cache.object(forKey: key) { return cached }
        let folder: URL?
        let url: URL
        let access: ReaderImportSource?
        switch source {
        case .store(let entry):
            access = nil
            guard let staged = try? await Task.detached(priority: .utility, operation: {
                let folder = try MyFilesDiskOperations.scratch()
                do {
                    let url = folder.appending(path: entry.name)
                    let current = try MyFilesStore().copyContents(entry.id, to: url)
                    guard current.revision == entry.revision else { throw MyFilesStore.Conflict.revision(current) }
                    return url
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
            }).value else { return nil }
            url = staged
            folder = staged.deletingLastPathComponent()
        case .disk(let entry, let parentAccess):
            access = ReaderImportSource(entry.id, folderAccess: parentAccess)
            url = entry.id
            folder = nil
        }
        defer {
            withExtendedLifetime(access) {}
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
        guard !Task.isCancelled else { return nil }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 132, height: 84),
                                                    scale: scale, representationTypes: .thumbnail)
        guard let result = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
              !Task.isCancelled else { return nil }
        let thumbnail = result.uiImage
        if let backing = thumbnail.cgImage { Self.cache.setObject(thumbnail, forKey: key, cost: backing.bytesPerRow * backing.height) }
        return thumbnail
    }
}
#endif
