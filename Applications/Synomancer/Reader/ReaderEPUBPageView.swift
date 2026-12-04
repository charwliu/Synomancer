import NaturalLanguage
import SwiftUI

/// A native drawing surface for one page of a laid-out EPUB chapter.
struct ReaderEPUBPageView: View {
    let layout: ReaderEPUBLayout
    let index: Int
    var selection: Range<Int>?
    var rubyMatch: ReaderEPUBChapter.RubySearchMatch?
    var highlights: [ReaderEPUBLayout.Highlight] = []
    var onTextHit: ((ReaderEPUBLayout.Hit, ReaderPagePoint?) -> Void)?
    var onGraphicalLink: ((ReaderEPUBChapter.Link, ReaderPagePoint?) -> Void)?
    var onImageHit: ((ReaderPagePoint) -> Void)?
    var onBlankHit: (() -> Void)?
    var onOpenFormula: ((ReaderEPUBLayout.EmbeddedFormula) -> Void)?
    var onSelection: ((Range<Int>?) -> Void)?
    var onTranslateSelection: (() -> Void)?
    var onSwipe: ((Bool) -> Void)?
    var curlRight: Bool?
    var tableFocus: Int?
    @State private var tableScroll = ScrollPosition()

    fileprivate var table: ReaderEPUBLayout.TablePage? {
        layout.pages.indices.contains(index) ? layout.pages[index].table : nil
    }

    var body: some View {
        if layout.pages.indices.contains(index) {
            let size = layout.pages[index].size
            if let table {
                ZStack(alignment: .topLeading) {
                    Color(cgColor: ReaderEPUBTypography.background(layout.configuration.appearance.theme))
                        .onTapGesture { onBlankHit?() }
                    tableContent(table)
                        .position(x: table.frame.midX, y: table.frame.midY)
                }
                .frame(width: size.width, height: size.height)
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

    fileprivate func draw(in context: CGContext) {
        if table != nil { layout.drawTable(onPage: index, in: context, selection: selection, highlights: highlights, rubyMatch: rubyMatch) }
        else { layout.draw(page: index, in: context, selection: selection, highlights: highlights, rubyMatch: rubyMatch) }
    }

    fileprivate func hit(_ point: CGPoint) {
        if let formula = formula(at: point), formula.canExpand {
            onOpenFormula?(formula)
            return
        }
        let pagePoint = layout.imagePoint(at: point, onPage: index)
        if let hit = textHit(point) { onTextHit?(hit, pagePoint) }
        else if let link = layout.graphicalLink(at: point, onPage: index) { onGraphicalLink?(link, pagePoint) }
        else if let pagePoint { onImageHit?(pagePoint) }
        else { onBlankHit?() }
    }

    fileprivate func textHit(_ point: CGPoint) -> ReaderEPUBLayout.Hit? {
        table == nil ? layout.hit(at: point, onPage: index) : layout.tableHit(at: point, onPage: index)
    }

    private func formula(at point: CGPoint) -> ReaderEPUBLayout.EmbeddedFormula? {
        table == nil ? layout.formula(at: point, onPage: index) : layout.tableFormula(at: point, onPage: index)
    }

    func word(at point: CGPoint) -> Range<Int>? {
        if let formula = formula(at: point) { return formula.formula.range }
        guard let hit = textHit(point), !hit.isRuby else { return nil }
        let text = layout.chapter.text.string as NSString
        guard text.length > 0 else { return nil }
        let bounds = table.flatMap { _ in layout.tableCell(at: point, onPage: index)?.source.range } ?? 0..<text.length
        guard !bounds.isEmpty else { return nil }
        let position = min(hit.logicalOffset, bounds.upperBound - 1)
        let window = text.rangeOfComposedCharacterSequences(for: NSRange(max(bounds.lowerBound, position - 128)..<min(bounds.upperBound, position + 128)))
        let context = text.substring(with: window)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = context
        let index = String.Index(utf16Offset: position - window.location, in: context)
        let range = NSRange(tokenizer.tokenRange(at: index), in: context)
        if range.location != NSNotFound, range.length > 0 {
            let word = (window.location + range.location)..<(window.location + NSMaxRange(range))
            if word.contains(position) { return word }
        }
        let cluster = text.rangeOfComposedCharacterSequence(at: position)
        return cluster.location..<NSMaxRange(cluster)
    }

    fileprivate var accessibilityText: String {
        let text = layout.accessibilityText(onPage: index)
        if text.isEmpty { return String(localized: "Page \(index + 1)") }
        return text
    }
}

#if os(macOS)
import AppKit

private struct ReaderEPUBPlatformPage: NSViewRepresentable {
    let page: ReaderEPUBPageView

    func makeNSView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.page = page
        view.setAccessibilityElement(page.table == nil)
        view.setAccessibilityRole(.staticText)
        view.setAccessibilityLabel(page.table == nil ? page.accessibilityText : nil)
        view.needsDisplay = true
    }

    final class Surface: NSView {
        var page: ReaderEPUBPageView?
        private var anchor: Int?
        private var origin: CGPoint?
        private var selecting = false

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            page?.draw(in: context)
        }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            origin = point
            anchor = page?.textHit(point)?.logicalOffset
            selecting = event.clickCount > 1
            if selecting, let word = page?.word(at: point) { page?.onSelection?(word) }
        }

        override func mouseDragged(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard let origin, hypot(point.x - origin.x, point.y - origin.y) > 3,
                  let anchor, let end = page?.textHit(point)?.logicalOffset, anchor != end else { return }
            selecting = true
            page?.onSelection?(min(anchor, end)..<max(anchor, end))
        }

        override func mouseUp(with event: NSEvent) {
            if !selecting { page?.hit(convert(event.locationInWindow, from: nil)) }
            selecting = false
            anchor = nil
            origin = nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let point = convert(event.locationInWindow, from: nil)
            guard let page, page.onTranslateSelection != nil, let selection = page.selection,
                  let hit = page.textHit(point), selection.contains(hit.logicalOffset) else { return super.menu(for: event) }
            let menu = NSMenu()
            let translate = menu.addItem(withTitle: String(localized: "Translate Selection"),
                                         action: #selector(translateSelection), keyEquivalent: "")
            translate.target = self
            return menu
        }

        @objc private func translateSelection() { page?.onTranslateSelection?() }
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
        private var selectedWord: Range<Int>?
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
            let point = gesture.location(in: self)
            switch gesture.state {
            case .began:
                selectedWord = page?.word(at: point)
                if let selectedWord { page?.onSelection?(selectedWord) }
            case .changed:
                if let word = selectedWord, let hit = page?.textHit(point), !hit.isRuby {
                    page?.onSelection?(min(word.lowerBound, hit.logicalOffset)..<max(word.upperBound, hit.logicalOffset))
                }
            case .ended, .cancelled, .failed: selectedWord = nil
            default: break
            }
        }
    }
}
#endif
