@_spi(PDFRendering) import PDFCore
#if os(macOS)
import AppKit
#else
import UIKit

public enum PDFThumbnailLayoutMode: Int, Sendable { case vertical, horizontal }
#endif

extension Notification.Name {
    public static let PDFThumbnailViewDocumentEdited = Self("PDFThumbnailViewDocumentEditedNotification")
    static let thumbnailPageChanged = Self("PDFViewer.ThumbnailPageChanged")
    static let thumbnailLayoutChanged = Self("PDFViewer.ThumbnailLayoutChanged")
}

#if os(macOS)
private final class ThumbnailStrip: NSView {
    weak var owner: PDFThumbnailView?
    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        owner?.begin(at: point, flags: event.modifierFlags)
    }
    override func mouseDragged(with event: NSEvent) {
        guard owner?.allowsDragging == true else { return }
        autoscroll(with: event)
        owner?.drag(to: convert(event.locationInWindow, from: nil))
    }
    override func mouseUp(with event: NSEvent) {
        owner?.end(at: convert(event.locationInWindow, from: nil))
    }
}

private final class ThumbnailCell: NSView {
    let image = NSImageView()
    let label = NSTextField(labelWithString: "")
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#else
private final class ThumbnailScroll: UIScrollView {
    weak var owner: PDFThumbnailView?
    override func layoutSubviews() {
        super.layoutSubviews()
        owner?.refresh()
    }
}

private final class ThumbnailCell: UIView {
    let image = UIImageView()
    let label = UILabel()
}
#endif

/// Native companion to PDFView. Cells retain only the currently visible
/// bitmaps. Page identities survive a successful PDFCore page reorder.
@MainActor open class PDFThumbnailView: PDFPlatformView {
    public weak var pdfView: PDFView? {
        didSet {
            guard oldValue !== pdfView else { return }
            let center = NotificationCenter.default
            for name: Notification.Name in [.PDFViewDocumentChanged, .PDFViewPageChanged,
                                             .PDFViewDisplayBoxChanged, .thumbnailPageChanged, .thumbnailLayoutChanged] {
                center.removeObserver(self, name: name, object: oldValue)
                if let pdfView { center.addObserver(self, selector: #selector(changed(_:)), name: name, object: pdfView) }
            }
            reset()
        }
    }

    public var thumbnailSize = CGSize(width: 80, height: 100) {
        didSet {
            guard thumbnailSize.width.isFinite, thumbnailSize.height.isFinite,
                  thumbnailSize.width >= 1, thumbnailSize.height >= 1 else { thumbnailSize = oldValue; return }
            if oldValue != thumbnailSize { reload() }
        }
    }

    public var selectedPages: [PDFPage]? {
        guard let pdfView else { return nil }
        guard let doc = pdfView.document else { return [] }
        #if os(macOS)
        if allowsMultipleSelection, !selection.isEmpty {
            return selection.filter { $0.document === doc }.sorted { doc.index(for: $0) < doc.index(for: $1) }
        }
        #endif
        return pdfView.currentPage.map { [$0] } ?? []
    }

    #if os(macOS)
    private let scroll = NSScrollView(frame: .zero)
    private let strip = ThumbnailStrip(frame: .zero)
    private var selection = Set<PDFPage>()
    private weak var anchor: PDFPage?
    private var dragOrigin: CGPoint?
    private var dragging = false
    private var selecting = false
    public var maximumNumberOfColumns = 1 {
        didSet {
            if maximumNumberOfColumns < 0 { maximumNumberOfColumns = oldValue }
            if oldValue != maximumNumberOfColumns { reload() }
        }
    }
    public var labelFont: NSFont? { didSet { reload() } }
    public var allowsDragging = false
    public var allowsMultipleSelection = false {
        didSet { if !allowsMultipleSelection { selection.removeAll(); refresh() } }
    }
    public var backgroundColor: NSColor? = .clear {
        didSet {
            scroll.drawsBackground = backgroundColor != nil
            scroll.backgroundColor = backgroundColor ?? .clear
        }
    }
    private var horizontal: Bool { false }
    private var viewport: CGRect { scroll.contentView.bounds }
    #else
    private let scroll = ThumbnailScroll(frame: .zero)
    open override var backgroundColor: UIColor? {
        get { super.backgroundColor }
        set { super.backgroundColor = newValue }
    }
    private let strip = UIView(frame: .zero)
    public var layoutMode: PDFThumbnailLayoutMode = .vertical { didSet { reload() } }
    public var contentInset: UIEdgeInsets = .zero { didSet { scroll.contentInset = contentInset; reload() } }
    private var horizontal: Bool { layoutMode == .horizontal }
    private var viewport: CGRect { scroll.bounds }
    #endif

    private var cells = [Int: ThumbnailCell]()
    private weak var revision: PDFDocumentRef?
    private var columns = 1
    private var cellSize = CGSize.zero
    private var offset: CGFloat = 0
    private var lastSize = CGSize.zero
    private var resizing = false
    private var count: Int { pdfView?.document?.pageCount ?? 0 }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        scroll.frame = bounds
        addSubview(scroll)
        #if os(macOS)
        strip.owner = self
        scroll.documentView = strip
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        #else
        backgroundColor = .clear
        scroll.backgroundColor = .clear
        strip.backgroundColor = .clear
        scroll.owner = self
        scroll.addSubview(strip)
        strip.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        #endif
    }

    #if os(macOS)
    open override func layout() {
        super.layout()
        if bounds.size != lastSize { reload() }
    }
    #else
    open override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastSize { reload() }
    }
    #endif

    @objc private func changed(_ notification: Notification) {
        guard let view = notification.object as? PDFView, view === pdfView else { return }
        switch notification.name {
        case .PDFViewPageChanged:
            #if os(macOS)
            if !selecting { selection.removeAll(); anchor = view.currentPage }
            #endif
            revealCurrent()
            refresh()
        case .thumbnailPageChanged:
            guard let doc = view.document, let page = notification.userInfo?["page"] as? PDFPage else { return }
            cells.removeValue(forKey: doc.index(for: page))?.removeFromSuperview()
            refresh()
        case .thumbnailLayoutChanged:
            if revision !== view.document?.documentRef { reload() }
        case .PDFViewDisplayBoxChanged: reload()
        default: reset()
        }
    }

    private func reset() {
        #if os(macOS)
        anchor = pdfView?.currentPage
        selection.removeAll()
        dragOrigin = nil
        dragging = false
        #endif
        reload()
    }

    private func reload() {
        resizing = true
        revision = pdfView?.document?.documentRef
        lastSize = bounds.size
        scroll.frame = bounds
        for cell in cells.values { cell.removeFromSuperview() }
        cells.removeAll()
        #if os(macOS)
        let labelHeight = ceil((labelFont?.pointSize ?? 11) + 7)
        let available = viewport.width
        #else
        let labelHeight: CGFloat = 18
        let available = max(0, viewport.width - contentInset.left - contentInset.right)
        #endif
        let w = horizontal ? thumbnailSize.width : min(thumbnailSize.width, max(1, available - 16))
        cellSize = CGSize(width: w + 16, height: thumbnailSize.height + labelHeight + 16)
        let fit = max(1, Int(available / cellSize.width))
        #if os(macOS)
        columns = maximumNumberOfColumns == 0 ? fit : min(fit, maximumNumberOfColumns)
        #else
        columns = horizontal ? max(1, count) : fit
        #endif
        offset = max(0, (available - cellSize.width * CGFloat(columns)) / 2)
        let rows = (count + columns - 1) / columns
        strip.frame = CGRect(x: 0, y: 0, width: max(available, cellSize.width * CGFloat(columns)),
                             height: max(viewport.height, CGFloat(rows) * cellSize.height))
        #if !os(macOS)
        scroll.contentSize = strip.frame.size
        #endif
        resizing = false
        revealCurrent()
        refresh()
    }

    private func frame(for index: Int) -> CGRect {
        CGRect(x: offset + CGFloat(index % columns) * cellSize.width,
               y: CGFloat(index / columns) * cellSize.height, width: cellSize.width, height: cellSize.height)
    }

    private func index(at point: CGPoint) -> Int? {
        guard cellSize.width > 0, cellSize.height > 0, point.x >= offset, point.y >= 0,
              strip.bounds.contains(point) else { return nil }
        let col = Int((point.x - offset) / cellSize.width)
        let index = Int(point.y / cellSize.height) * columns + col
        return col < columns && index < count ? index : nil
    }

    private func revealCurrent() {
        guard let view = pdfView, let page = view.currentPage, let doc = view.document, page.document === doc else { return }
        let frame = frame(for: doc.index(for: page))
        guard !viewport.contains(frame) else { return }
        #if os(macOS)
        strip.scrollToVisible(frame)
        #else
        scroll.scrollRectToVisible(frame, animated: false)
        #endif
    }

    @objc fileprivate func refresh() {
        guard !resizing, cellSize.height > 0, !viewport.isEmpty else { return }
        let area = viewport
        let first = horizontal ? Int(max(0, area.minX - offset) / cellSize.width)
                               : Int(max(0, area.minY) / cellSize.height) * columns
        let end = horizontal ? Int(ceil(max(0, area.maxX - offset) / cellSize.width))
                             : Int(ceil(max(0, area.maxY) / cellSize.height)) * columns
        let range = min(count, first)..<min(count, max(first, end))
        for (i, cell) in cells where !range.contains(i) {
            cell.removeFromSuperview()
            cells.removeValue(forKey: i)
        }
        guard let view = pdfView, let doc = view.document else { return }
        let selected = Set(selectedPages ?? [])
        for i in range {
            guard let page = doc.page(at: i) else { continue }
            let cell: ThumbnailCell
            if let existing = cells[i] { cell = existing }
            else {
                cell = ThumbnailCell(frame: frame(for: i).insetBy(dx: 3, dy: 3))
                cells[i] = cell
                strip.addSubview(cell)
                cell.addSubview(cell.image)
                cell.addSubview(cell.label)
                let imageFrame = CGRect(x: 5, y: 5, width: cell.bounds.width - 10, height: thumbnailSize.height)
                cell.image.frame = imageFrame
                cell.label.frame = CGRect(x: 0, y: imageFrame.maxY, width: cell.bounds.width,
                                          height: cell.bounds.height - imageFrame.maxY - 3)
                let title = page.label ?? String(i + 1)
                #if os(macOS)
                cell.wantsLayer = true
                cell.image.imageScaling = .scaleProportionallyUpOrDown
                cell.label.stringValue = title
                cell.label.alignment = .center
                cell.label.font = labelFont ?? .systemFont(ofSize: 11)
                #else
                cell.isUserInteractionEnabled = false
                cell.image.contentMode = .scaleAspectFit
                cell.label.text = title
                cell.label.font = .systemFont(ofSize: 11)
                cell.label.textAlignment = .center
                #endif
                cell.image.image = page.thumbnail(of: imageFrame.size, for: view.displayBox)
            }
            #if os(macOS)
            cell.layer?.backgroundColor = selected.contains(page) ? NSColor.selectedContentBackgroundColor.cgColor : nil
            cell.label.textColor = selected.contains(page) ? .selectedControlTextColor : .labelColor
            #else
            cell.backgroundColor = selected.contains(page) ? .systemBlue : .clear
            cell.label.textColor = selected.contains(page) ? .white : .label
            #endif
        }
    }

    #if os(macOS)
    fileprivate func begin(at point: CGPoint, flags: NSEvent.ModifierFlags) {
        dragOrigin = nil
        dragging = false
        guard let doc = pdfView?.document, let i = index(at: point), let page = doc.page(at: i) else { return }
        var target = page
        if allowsMultipleSelection && flags.contains(.shift), let anchor, anchor.document === doc {
            let start = doc.index(for: anchor)
            selection = Set((min(start, i)...max(start, i)).compactMap { doc.page(at: $0) })
        } else if allowsMultipleSelection && flags.contains(.command) {
            selection = Set(selectedPages ?? [])
            if selection.contains(page), selection.count > 1 {
                selection.remove(page)
                target = selectedPages?.first ?? page
            } else { selection.insert(page) }
            anchor = target
        } else {
            if !allowsDragging || !selection.contains(page) { selection = [page] }
            anchor = page
        }
        selecting = true
        pdfView?.go(to: target)
        selecting = false
        if allowsDragging, doc.allowsDocumentAssembly { dragOrigin = point }
        refresh()
    }

    fileprivate func drag(to point: CGPoint) {
        guard let start = dragOrigin, hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
        dragging = true
    }

    fileprivate func end(at point: CGPoint) {
        defer { dragOrigin = nil; dragging = false }
        guard dragging, allowsDragging, let doc = pdfView?.document, doc.allowsDocumentAssembly,
              let dest = index(at: point), let selectedPages else { return }
        let indices = selectedPages.map { doc.index(for: $0) }
        let moving = Set(indices)
        let insertion = dest + (point.y >= frame(for: dest).midY ? 1 : 0)
        var order = (0..<doc.pageCount).filter { !moving.contains($0) }
        let position = insertion - indices.filter { $0 < insertion }.count
        guard !indices.isEmpty, (0...order.count).contains(position) else { return }
        order.insert(contentsOf: indices, at: position)
        guard !order.elementsEqual(0..<doc.pageCount) else { return }
        do { try doc.applyPageOrder(order) } catch { return }
        pdfView?.layoutDocumentView()
        NotificationCenter.default.post(name: .PDFThumbnailViewDocumentEdited, object: self)
    }
    #else
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard let i = index(at: gesture.location(in: strip)), let page = pdfView?.document?.page(at: i) else { return }
        pdfView?.go(to: page)
    }
    #endif
}
