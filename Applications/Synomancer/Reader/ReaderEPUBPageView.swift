import SwiftUI

/// A native drawing surface for one page of a laid-out EPUB chapter.
struct ReaderEPUBPageView: View {
    let layout: ReaderEPUBLayout
    let index: Int
    var viewportCrop: CGRect?
    var selection: Range<Int>?
    var rubyMatch: ReaderEPUBChapter.RubySearchMatch?
    var highlights: [ReaderEPUBLayout.Highlight] = []
    var onTextHit: ((ReaderEPUBLayout.Hit, ReaderPagePoint?) -> Void)?
    var onGraphicalLink: ((ReaderEPUBChapter.Link, ReaderPagePoint?) -> Void)?
    var onImageHit: ((ReaderPagePoint) -> Void)?
    var onBlankHit: (() -> Void)?
    var onOpenFormula: ((ReaderEPUBLayout.EmbeddedFormula) -> Void)?
    var onSelection: ((Range<Int>?, Int?) -> Void)?
    var onTranslateSelection: (() -> Void)?
    var onAddSelectionToNote: (() -> Void)?
    var onReadSelection: (() -> Void)?
    var onReadFromHere: ((Int) -> Void)?
    var onWordPress: ((CGPoint) -> Void)?
    var onWordPressEnd: ((Bool) -> Void)?
    var onSwipe: ((Bool) -> Void)?
    var curlRight: Bool?
    var tableFocus: Int?
    @State private var tableScroll = ScrollPosition()

    fileprivate var table: ReaderEPUBLayout.TablePage? {
        layout.pages.indices.contains(index) ? layout.pages[index].table : nil
    }

    var body: some View {
        if layout.pages.indices.contains(index) {
            let size = viewportCrop?.size ?? layout.pages[index].size
            if let table {
                ZStack(alignment: .topLeading) {
                    Color(cgColor: ReaderEPUBTypography.background(layout.configuration.appearance.theme))
                        .onTapGesture { onBlankHit?() }
                    tableContent(table)
                        .position(x: table.frame.midX - (viewportCrop?.minX ?? 0),
                                  y: table.frame.midY - (viewportCrop?.minY ?? 0))
                }
                .frame(width: size.width, height: size.height)
                .clipped()
            } else {
                platformPage(size: size)
            }
        }
    }

    private func platformPage(size: CGSize) -> some View {
        ReaderEPUBPlatformPage(page: self)
            .frame(width: size.width, height: size.height)
            .accessibilityActions {
                if let onTranslateSelection {
                    Button("Translate Selection", action: onTranslateSelection)
                }
                if let onAddSelectionToNote {
                    Button("Add to Note", action: onAddSelectionToNote)
                }
                if let onReadSelection {
                    Button("Read Selection", action: onReadSelection)
                }
                if let onReadFromHere, let range = layout.logicalRange(onPage: index), !range.isEmpty {
                    Button("Read from Here") { onReadFromHere(range.lowerBound) }
                }
                ForEach(layout.expandableFormulas(onPage: index)) { formula in
                    Button(formula.formula.description) { onOpenFormula?(formula) }
                }
            }
    }

    @ViewBuilder
    private func tableContent(_ table: ReaderEPUBLayout.TablePage) -> some View {
        let size = CGSize(width: table.fragment.width, height: table.fragment.height)
        if table.needsHorizontalScroll {
            ScrollView(.horizontal) { accessibleTable(size: size, table: table) }
                .frame(width: table.frame.width, height: size.height)
                .scrollPosition($tableScroll)
                .onChange(of: tableFocus, initial: true) { _, focus in
                    if let focus, let x = layout.tableScrollOffset(for: focus, onPage: index) {
                        tableScroll.scrollTo(x: x)
                    }
                }
        } else {
            accessibleTable(size: size, table: table)
        }
    }

    private func accessibleTable(size: CGSize, table: ReaderEPUBLayout.TablePage) -> some View {
        platformPage(size: size)
            .accessibilityElement(children: .contain)
            .accessibilityChildren {
                ForEach(table.fragment.cells.filter { !$0.repeatHeading && !$0.lines.isEmpty }, id: \.source.path) { cell in
                    Text(layout.tableCellText(cell))
                }
            }
    }

    fileprivate func draw(in context: CGContext, fillsPaper: Bool = true) {
        if table != nil {
            layout.drawTable(onPage: index, in: context, selection: selection, highlights: highlights, rubyMatch: rubyMatch)
        } else {
            context.saveGState()
            if let viewportCrop { context.translateBy(x: -viewportCrop.minX, y: -viewportCrop.minY) }
            layout.draw(page: index, in: context, selection: selection, highlights: highlights,
                        rubyMatch: rubyMatch, fillsPaper: fillsPaper)
            context.restoreGState()
        }
    }

    fileprivate func hit(_ point: CGPoint) {
        if let formula = formula(at: point), formula.canExpand {
            onOpenFormula?(formula)
            return
        }
        let original = uncroppedPoint(point)
        let pagePoint = layout.imagePoint(at: original, onPage: index)
        if let hit = textHit(point) { onTextHit?(hit, pagePoint) }
        else if let link = layout.graphicalLink(at: original, onPage: index) { onGraphicalLink?(link, pagePoint) }
        else if let pagePoint { onImageHit?(pagePoint) }
        else { onBlankHit?() }
    }

    fileprivate func uncroppedPoint(_ point: CGPoint) -> CGPoint {
        guard table == nil, let viewportCrop else { return point }
        return CGPoint(x: point.x + viewportCrop.minX, y: point.y + viewportCrop.minY)
    }

    fileprivate func textHit(_ point: CGPoint) -> ReaderEPUBLayout.Hit? {
        table == nil ? layout.hit(at: uncroppedPoint(point), onPage: index) : layout.tableHit(at: point, onPage: index)
    }

    private func formula(at point: CGPoint) -> ReaderEPUBLayout.EmbeddedFormula? {
        table == nil ? layout.formula(at: uncroppedPoint(point), onPage: index) : layout.tableFormula(at: point, onPage: index)
    }

    func word(at point: CGPoint) -> Range<Int>? { word(at: point, character: sourceCharacter(at: point)) }

    func sourceCharacter(at point: CGPoint) -> Range<Int>? {
        layout.sourceCharacter(at: uncroppedPoint(point), onPage: index, inTableFragment: table != nil)
    }

    func word(at point: CGPoint, character: Range<Int>?) -> Range<Int>? {
        if let formula = formula(at: point) { return formula.formula.range }
        guard let hit = textHit(point), !hit.isRuby else { return nil }
        let bounds = table.flatMap { _ in layout.tableCell(at: point, onPage: index)?.source.range } ?? 0..<layout.chapter.text.length
        guard !bounds.isEmpty else { return nil }
        let position = min(character?.lowerBound ?? hit.logicalOffset, bounds.upperBound - 1)
        return layout.chapter.word(at: position, in: bounds)
    }

    fileprivate var accessibilityText: String {
        let text = layout.accessibilityText(onPage: index)
        if text.isEmpty { return String(localized: "Page \(index + 1)") }
        return text
    }
}

#if os(macOS)
import AppKit

extension EnvironmentValues {
    @Entry var readerUsesSharedPaper = false
}

private struct ReaderEPUBPlatformPage: NSViewRepresentable {
    let page: ReaderEPUBPageView
    @Environment(\.readerUsesSharedPaper) private var usesSharedPaper

    func makeNSView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.page = page
        view.fillsPaper = !usesSharedPaper || page.table != nil
        view.setAccessibilityElement(page.table == nil)
        view.setAccessibilityRole(.staticText)
        view.setAccessibilityLabel(page.table == nil ? page.accessibilityText : nil)
        view.needsDisplay = true
    }

    final class Surface: NSView {
        var page: ReaderEPUBPageView?
        var fillsPaper = true
        private var anchor: Int?
        private var origin: CGPoint?
        private var selecting = false

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { fillsPaper }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            page?.draw(in: context, fillsPaper: fillsPaper)
        }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            origin = point
            anchor = page?.textHit(point)?.logicalOffset
            selecting = event.clickCount > 1
            if selecting, let word = page?.word(at: point) { page?.onSelection?(word, nil) }
        }

        override func mouseDragged(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard let origin, hypot(point.x - origin.x, point.y - origin.y) > 3,
                  let anchor, let end = page?.textHit(point)?.logicalOffset, anchor != end else { return }
            selecting = true
            page?.onSelection?(min(anchor, end)..<max(anchor, end), nil)
        }

        override func mouseUp(with event: NSEvent) {
            if !selecting { page?.hit(convert(event.locationInWindow, from: nil)) }
            selecting = false
            anchor = nil
            origin = nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            guard let page, let offset = page.sourceCharacter(at: point)?.lowerBound else { return super.menu(for: event) }
            let menu = NSMenu()
            if page.selection?.contains(offset) == true {
                if let translate = page.onTranslateSelection {
                    addAction(String(localized: "Translate Selection"), to: menu, perform: translate)
                }
                if let read = page.onReadSelection { addAction(String(localized: "Read Selection"), to: menu, perform: read) }
                if let save = page.onAddSelectionToNote { addAction(String(localized: "Add to Note"), to: menu, perform: save) }
            }
            if let read = page.onReadFromHere { addAction(String(localized: "Read from Here"), to: menu) { read(offset) } }
            return menu.items.isEmpty ? super.menu(for: event) : menu
        }

        private func addAction(_ title: String, to menu: NSMenu, perform: @escaping () -> Void) {
            let item = menu.addItem(withTitle: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = perform
        }

        @objc private func performMenuAction(_ item: NSMenuItem) {
            (item.representedObject as? () -> Void)?()
        }
    }
}
#elseif os(iOS)
import UIKit

private struct ReaderEPUBPlatformPage: UIViewRepresentable {
    let page: ReaderEPUBPageView

    func makeUIView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.isOpaque = true
        view.accessibilityTraits = .staticText
        let tap = UITapGestureRecognizer(target: view, action: #selector(Surface.didTap(_:)))
        let select = UILongPressGestureRecognizer(target: view, action: #selector(Surface.didSelect(_:)))
        tap.require(toFail: select)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(select)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: view, action: #selector(Surface.didSwipe(_:)))
            swipe.direction = direction
            swipe.require(toFail: select)
            view.addGestureRecognizer(swipe)
        }
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.configure(page)
        view.isAccessibilityElement = page.table == nil
        view.accessibilityLabel = page.table == nil ? page.accessibilityText : nil
        view.setNeedsDisplay()
    }

    final class Surface: UIView {
        private var page: ReaderEPUBPageView?
        private var selectedWord: (word: Range<Int>, displayed: Range<Int>)?
        private weak var curl: ReaderWebPageCurl?

        func configure(_ next: ReaderEPUBPageView) {
            let previous = page
            page = next
            for gesture in gestureRecognizers ?? [] where gesture is UISwipeGestureRecognizer {
                gesture.isEnabled = next.onSwipe != nil
            }
            guard let previous, previous.index != next.index || previous.layout.chapter.spineIndex != next.layout.chapter.spineIndex else { return }
            curl?.finish()
            guard let right = next.curlRight, window != nil, !bounds.isEmpty, !UIAccessibility.isReduceMotionEnabled,
                  previous.layout.pages[previous.index].size == next.layout.pages[next.index].size else { return }
            let renderer = UIGraphicsImageRenderer(size: .init(width: min(600, bounds.width),
                                                               height: bounds.height * min(1, 600 / bounds.width)))
            func snapshot(_ value: ReaderEPUBPageView) -> UIImage {
                renderer.image { context in
                    let scale = min(1, 600 / bounds.width)
                    context.cgContext.scaleBy(x: scale, y: scale)
                    value.draw(in: context.cgContext)
                }
            }
            let overlay = ReaderWebPageCurl(image: snapshot(previous), covering: self)
            curl = overlay
            overlay?.reveal(snapshot(next), sweep: right ? .left : .right,
                            paper: UIColor(cgColor: ReaderEPUBTypography.background(next.layout.configuration.appearance.theme)))
        }

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            page?.draw(in: context)
        }

        @objc func didTap(_ gesture: UITapGestureRecognizer) {
            page?.hit(gesture.location(in: self))
        }

        @objc func didSwipe(_ gesture: UISwipeGestureRecognizer) {
            page?.onSwipe?(gesture.direction == .left)
        }

        @objc func didSelect(_ gesture: UILongPressGestureRecognizer) {
            guard let page else { return }
            let point = gesture.location(in: self)
            if let onWordPress = page.onWordPress {
                switch gesture.state {
                case .began: onWordPress(page.uncroppedPoint(point))
                case .ended: page.onWordPressEnd?(false)
                case .cancelled: page.onWordPressEnd?(true)
                default: break
                }
                return
            }
            switch gesture.state {
            case .began:
                let character = page.sourceCharacter(at: point)
                selectedWord = page.word(at: point, character: character).map { ($0, $0) }
                if let selectedWord { page.onSelection?(selectedWord.word, character?.lowerBound) }
            case .changed:
                if let selectedWord, let hit = page.textHit(point), !hit.isRuby {
                    let word = selectedWord.word
                    let range = min(word.lowerBound, hit.logicalOffset)..<max(word.upperBound, hit.logicalOffset)
                    if range != selectedWord.displayed {
                        self.selectedWord?.displayed = range
                        page.onSelection?(range, nil)
                    }
                }
            case .ended, .cancelled, .failed: selectedWord = nil
            default: break
            }
        }
    }
}
#endif
