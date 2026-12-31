import AppKit
#if REFERENCE_PDFKIT
import PDFKit
#else
import PDFCore
@_spi(PDFRendering) import PDFViewer
#endif

@MainActor private final class Overlays: NSObject {
    var mounted = Set<ObjectIdentifier>()
    var removed = 0

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? { NSView(frame: .zero) }
    func pdfView(_ view: PDFView, willDisplayOverlayView overlay: NSView, for page: PDFPage) {
        mounted.insert(ObjectIdentifier(page))
    }
    func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlay: NSView, for page: PDFPage) {
        mounted.remove(ObjectIdentifier(page))
        removed += 1
    }
}

#if REFERENCE_PDFKIT
extension Overlays: @preconcurrency PDFPageOverlayViewProvider {}
#else
extension Overlays: PDFPageOverlayViewProvider {}
#endif

@MainActor private final class NativeReader: PDFView {
    #if !REFERENCE_PDFKIT
    var postCount = 0
    override func drawPagePost(_ page: PDFPage, to context: CGContext) {
        postCount += 1
        super.drawPagePost(page, to: context)
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(convert(CGRect(x: 25, y: 75, width: 8, height: 8), from: page))
    }
    #endif
    nonisolated override func draw(_ page: PDFPage, to context: CGContext) {
        page.draw(with: .cropBox, to: context)
    }
    override func go(to destination: PDFDestination) { super.go(to: destination) }
    override func go(to rect: CGRect, on page: PDFPage) { super.go(to: rect, on: page) }
    override func perform(_ action: PDFAction) { super.perform(action) }
    override func convert(_ point: CGPoint, from page: PDFPage) -> CGPoint { super.convert(point, from: page) }
    override func convert(_ point: CGPoint, to page: PDFPage) -> CGPoint { super.convert(point, to: page) }
    override func page(for point: CGPoint, nearest: Bool) -> PDFPage? { super.page(for: point, nearest: nearest) }
}

@MainActor private final class LinkListener: NSObject, PDFViewDelegate {
    var last: URL?
    var restrictScale = false
    var proposed: CGFloat = 0
    var requests = [String]()
    nonisolated func pdfViewWillChangeScaleFactor(_ sender: PDFView, toScale value: CGFloat) -> CGFloat {
        MainActor.assumeIsolated {
            proposed = value
            return restrictScale ? 1.35 : value
        }
    }
    nonisolated func pdfViewPerformGo(toPage sender: PDFView) {
        MainActor.assumeIsolated { requests.append("go") }
    }
    nonisolated func pdfViewPerformFind(_ sender: PDFView) {
        MainActor.assumeIsolated { requests.append("find") }
    }
    nonisolated func pdfViewPerformPrint(_ sender: PDFView) {
        MainActor.assumeIsolated { requests.append("print") }
    }
    nonisolated func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {
        let url = action.url
        MainActor.assumeIsolated { last = url }
    }
    nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        MainActor.assumeIsolated { last = url }
    }
}

#if !REFERENCE_PDFKIT
@MainActor private final class PrintProbe: PDFView {
    var calls = 0
    override func print(with printInfo: NSPrintInfo, autoRotate: Bool, pageScaling: PDFPrintScalingMode) {
        precondition(!autoRotate && pageScaling == .pageScaleNone)
        calls += 1
    }
}
#endif

@MainActor private final class ViewObserver: NSObject {
    weak var owner: PDFView?
    var names = [Notification.Name]()
    var closeOn: Notification.Name?
    var disableLinksOn: Notification.Name?
    init(_ view: PDFView) {
        owner = view
        super.init()
        for name in [Notification.Name.PDFViewAnnotationWillHit, .PDFViewAnnotationHit,
                     .PDFViewCopyPermission, .PDFViewPrintPermission] {
            NotificationCenter.default.addObserver(self, selector: #selector(receive(_:)), name: name, object: view)
        }
    }
    @objc func receive(_ event: Notification) {
        precondition(event.object as? PDFView === owner)
        if event.name == .PDFViewAnnotationWillHit || event.name == .PDFViewAnnotationHit {
            let mark = event.userInfo?["PDFAnnotation"] as! PDFAnnotation
            let page = event.userInfo?["PDFPage"] as! PDFPage
            precondition(mark.page === page && page.document === owner?.document)
        }
        names.append(event.name)
        if event.name == closeOn { owner?.document = nil }
        if event.name == disableLinksOn { owner?.enableDataDetectors = false }
    }
}

@MainActor private final class ThumbnailObserver: NSObject {
    var edits = 0
    @objc func edited(_ event: Notification) { edits += 1 }
}

@MainActor private final class FileDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func load(_ urls: URL...) {
        draggingPasteboard.clearContents()
        precondition(draggingPasteboard.writeObjects(urls.map { $0 as NSURL }))
    }
}

#if !REFERENCE_PDFKIT
private final class LegacyPage: PDFPage {
    var transforms = 0
    var draws = 0
    override func transformContext(for box: PDFDisplayBox) {
        transforms += 1
        super.transformContext(for: box)
    }
    override func draw(with box: PDFDisplayBox) {
        draws += 1
        NSGraphicsContext.current!.cgContext.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    }
}

private final class LegacyMark: PDFAnnotation {
    var draws = 0
    override func draw(with box: PDFDisplayBox) {
        draws += 1
        NSGraphicsContext.current!.cgContext.fill(bounds)
    }
}

@MainActor private final class LegacyView: PDFView {
    var calls = [String]()
    override func draw(_ page: PDFPage) {
        calls.append("page")
        super.draw(page)
    }
    override func drawPagePost(_ page: PDFPage) {
        calls.append("post")
        super.drawPagePost(page)
    }
}
#endif

@main struct NativeViewClient {
    @MainActor static func checkThumbnails(_ view: PDFView, document: PDFDocument) {
        let thumbs = PDFThumbnailView(frame: CGRect(x: 0, y: 0, width: 210, height: 580))
        precondition(thumbs.pdfView == nil && thumbs.selectedPages == nil)
        precondition(thumbs.thumbnailSize == CGSize(width: 80, height: 100))
        precondition(thumbs.maximumNumberOfColumns == 1 && !thumbs.allowsMultipleSelection && !thumbs.allowsDragging)
        let name: Notification.Name = .PDFThumbnailViewDocumentEdited
        precondition(name.rawValue == "PDFThumbnailViewDocumentEditedNotification")
        view.document = nil
        thumbs.pdfView = view
        thumbs.backgroundColor = .windowBackgroundColor
        thumbs.labelFont = .systemFont(ofSize: 11)
        thumbs.thumbnailSize = CGSize(width: 72, height: 90)
        thumbs.layoutSubtreeIfNeeded()
        view.document = document
        precondition(thumbs.selectedPages?.first === view.currentPage)
        view.goToLastPage(nil)
        precondition(thumbs.selectedPages?.first === document.page(at: 3))
        view.goToFirstPage(nil)
        precondition(thumbs.selectedPages?.first === document.page(at: 0))
        #if !REFERENCE_PDFKIT
        let host = NSWindow(contentRect: thumbs.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = thumbs
        let scroll = thumbs.subviews.compactMap { $0 as? NSScrollView }.first!
        let strip = scroll.documentView!
        func event(_ type: NSEvent.EventType, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: strip.convert(CGPoint(x: 100, y: y), to: nil),
                modifierFlags: flags, timestamp: 1, windowNumber: host.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let first = document.page(at: 0)!, second = document.page(at: 1)!, third = document.page(at: 2)!
        func firstImage() -> Data {
            let cell = strip.subviews.min { $0.frame.minY < $1.frame.minY }!
            return cell.subviews.compactMap { $0 as? NSImageView }.first!.image!.tiffRepresentation!
        }
        let observer = ThumbnailObserver()
        NotificationCenter.default.addObserver(observer, selector: #selector(ThumbnailObserver.edited(_:)),
                                               name: name, object: thumbs)
        defer { NotificationCenter.default.removeObserver(observer) }
        view.go(to: second)
        let initial = firstImage()
        let square = PDFAnnotation(bounds: CGRect(x: 25, y: 40, width: 60, height: 30), forType: .square)
        square.interiorColor = .red
        first.addAnnotation(square)
        view.annotationsChanged(on: first)
        precondition(firstImage() != initial)
        first.removeAnnotation(square)
        view.annotationsChanged(on: first)
        precondition(firstImage() == initial)
        thumbs.allowsMultipleSelection = true
        strip.mouseDown(with: event(.leftMouseDown, 160))
        precondition(view.currentPage === second && thumbs.selectedPages == [second])
        strip.mouseDown(with: event(.leftMouseDown, 300, .shift))
        precondition(thumbs.selectedPages == [second, third])
        strip.mouseDown(with: event(.leftMouseDown, 160, .command))
        precondition(thumbs.selectedPages == [third])
        thumbs.allowsMultipleSelection = false
        thumbs.allowsDragging = true
        strip.mouseDown(with: event(.leftMouseDown, 300))
        strip.mouseDragged(with: event(.leftMouseDragged, 25))
        strip.mouseUp(with: event(.leftMouseUp, 25))
        precondition(document.page(at: 0) === third && document.page(at: 1) === first)
        precondition(thumbs.selectedPages == [third] && observer.edits == 1)
        let reopened = PDFDocument(data: document.dataRepresentation()!)!
        precondition(reopened.page(at: 0)?.rotation == 180 && reopened.page(at: 1)?.rotation == 0)
        thumbs.maximumNumberOfColumns = 0
        precondition(Set(strip.subviews.map { $0.frame.minX }).count == 2)
        #endif
        thumbs.pdfView = nil
        precondition(thumbs.selectedPages == nil)
    }

    @MainActor static func checkReset() {
        let source = PDFDocument()
        let page = PDFPage()
        source.insert(page, at: 0)
        for (i, name) in ["One", "Two"].enumerated() {
            let item = PDFAnnotation(bounds: CGRect(x: 20, y: 40 + i * 30, width: 100, height: 20),
                                     forType: .widget, withProperties: nil)
            item.widgetFieldType = .text
            item.fieldName = name
            item.widgetDefaultStringValue = "default"
            item.widgetStringValue = "edited"
            page.addAnnotation(item)
        }
        let bytes = source.dataRepresentation()!
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 300, height: 250))
        #if !REFERENCE_PDFKIT
        let button = PDFAnnotation(bounds: CGRect(x: 20, y: 120, width: 120, height: 36), forType: .widget)
        button.widgetFieldType = .button
        button.widgetControlType = .pushButtonControl
        button.fieldName = "Clear"
        let click = PDFActionResetForm()
        click.fields = ["One"]
        button.action = click
        page.addAnnotation(button)
        let saved = PDFDocument(data: source.dataRepresentation()!)!
        let host = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = view
        view.document = saved
        view.scaleFactor = 0.25
        view.layoutDocumentView()
        let savedPage = saved.page(at: 0)!
        let point = view.convert(CGPoint(x: 80, y: 138), from: savedPage)
        precondition(view.bounds.contains(point))
        func event(_ kind: NSEvent.EventType, at location: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: kind, location: view.convert(location, to: nil as NSView?),
                modifierFlags: [], timestamp: 1, windowNumber: host.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let reset = savedPage.annotations.first { $0.fieldName == "Clear" }!
        let observer = ViewObserver(view)
        defer { NotificationCenter.default.removeObserver(observer) }
        let outside = CGPoint(x: -10, y: -10)
        view.mouseDown(with: event(.leftMouseDown, at: point))
        precondition(reset.isHighlighted)
        view.mouseDragged(with: event(.leftMouseDragged, at: outside))
        precondition(!reset.isHighlighted)
        view.mouseDragged(with: event(.leftMouseDragged, at: point))
        precondition(reset.isHighlighted)
        view.mouseUp(with: event(.leftMouseUp, at: outside))
        precondition(!reset.isHighlighted)
        precondition(observer.names == [.PDFViewAnnotationWillHit])
        precondition(savedPage.annotations.first { $0.fieldName == "One" }!.widgetStringValue == "edited")
        observer.closeOn = .PDFViewAnnotationHit
        view.mouseDown(with: event(.leftMouseDown, at: point))
        view.mouseUp(with: event(.leftMouseUp, at: point))
        precondition(view.document == nil && !reset.isHighlighted)
        precondition(savedPage.annotations.first { $0.fieldName == "One" }!.widgetStringValue == "edited")
        observer.closeOn = nil
        observer.names.removeAll()
        view.document = saved
        view.layoutDocumentView()
        view.mouseDown(with: event(.leftMouseDown, at: point))
        view.mouseUp(with: event(.leftMouseUp, at: point))
        precondition(!reset.isHighlighted)
        precondition(savedPage.annotations.first { $0.fieldName == "One" }!.widgetStringValue == "default")
        precondition(savedPage.annotations.first { $0.fieldName == "Two" }!.widgetStringValue == "edited")
        precondition(observer.names == [.PDFViewAnnotationWillHit, .PDFViewAnnotationHit])
        let currentButton = savedPage.annotations.first { $0.fieldName == "Clear" }!
        view.mouseDown(with: event(.leftMouseDown, at: point))
        precondition(currentButton.isHighlighted)
        view.document = nil
        precondition(!currentButton.isHighlighted)
        view.mouseUp(with: event(.leftMouseUp, at: point))
        precondition(observer.names.last == .PDFViewAnnotationWillHit)
        view.document = saved
        view.layoutDocumentView()
        observer.names.removeAll()
        observer.closeOn = .PDFViewAnnotationWillHit
        view.mouseDown(with: event(.leftMouseDown, at: point))
        view.mouseUp(with: event(.leftMouseUp, at: point))
        precondition(view.document == nil && !currentButton.isHighlighted)
        precondition(observer.names == [.PDFViewAnnotationWillHit])
        observer.closeOn = nil
        observer.names.removeAll()
        view.document = saved
        view.layoutDocumentView()
        let field = view.convert(CGPoint(x: 50, y: 50), from: savedPage)
        view.mouseDown(with: event(.leftMouseDown, at: field))
        view.mouseUp(with: event(.leftMouseUp, at: field))
        precondition(observer.names == [.PDFViewAnnotationWillHit, .PDFViewAnnotationHit])
        #endif
        for names: [String]? in [nil, [], ["One"]] {
            for include in [true, false] {
                let doc = PDFDocument(data: bytes)!
                view.document = doc
                let action = PDFActionResetForm()
                action.fields = names
                action.fieldsIncludedAreCleared = include
                let fields = doc.page(at: 0)!.annotations
                precondition(fields.count == 2)
                for field in fields { field.widgetStringValue = "changed" }
                precondition(fields.allSatisfy { $0.widgetStringValue == "changed" })
                view.perform(action)
                for item in fields {
                    let cleared = names.map { $0.contains(item.fieldName!) == include } ?? true
                    precondition(item.widgetStringValue == (cleared ? "default" : "changed"))
                }
            }
        }
    }

    @MainActor static func checkSelectionOwnership(_ view: PDFView, _ page: PDFPage) {
        let original = page.selection(for: NSRange(location: 0, length: 1))!
        view.setCurrentSelection(original, animate: false)
        let live = view.currentSelection!
        precondition(live !== original && live.string == original.string)
        live.color = .clear
        precondition(view.currentSelection === live && original.color == nil)
        view.currentSelection = original
        precondition(view.currentSelection === original)
        view.highlightedSelections = [original]
        precondition(view.highlightedSelections?.first === original)
        view.highlightedSelections = nil
        view.clearSelection()
    }

    #if !REFERENCE_PDFKIT
    @MainActor static func checkViewSearch(_ document: PDFDocument) {
        let source = "📖 Cat cats bobcat CAT"
        func hits(_ mode: PDFViewSearch.Mode) -> [Int] {
            PDFViewSearch.ranges(in: source, query: "cat", options: [.caseInsensitive], mode: mode).map(\.location)
        }
        precondition(hits(.contains) == [3, 7, 15, 19])
        precondition(hits(.prefix) == [3, 7, 19])
        precondition(hits(.wholeWord) == [3, 19])
        precondition(PDFViewSearch.ranges(in: source, query: "", options: [], mode: .contains).isEmpty)
        precondition(PDFViewSearch.ranges(in: source, query: "Cat cats", options: [], mode: .wholeWord).count == 1)
        let search = PDFViewSearch()
        precondition(search.index == NSNotFound && search.advance(backwards: false) == nil)
        let page = document.page(at: 0)!
        let query = String(page.string!.prefix(1))
        for i in 0..<min(3, document.pageCount) {
            let part = document.page(at: i)!
            search.append(part, query: query, options: [], mode: .contains)
            search.append(part, query: query, options: [], mode: .contains)
        }
        let matches = (0..<min(3, document.pageCount)).flatMap { search.highlights(on: document.page(at: $0)!) }
        precondition(!matches.isEmpty && matches.count == search.count)
        precondition(search.advance(backwards: true)?.pages.first === matches.last?.pages.first)
        precondition(search.index == matches.count - 1)
        let first = search.advance(backwards: false)!
        precondition(search.index == 0 && first.pages.first === page && first.string == query)
        precondition(search.highlights(on: page).first!.color != matches[0].color)
        for i in matches.indices.dropFirst() {
            let next = search.advance(backwards: false)!
            let expected = matches[i].pages.first!
            precondition(next.pages.first === expected && next.range(at: 0, on: expected) == matches[i].range(at: 0, on: expected))
        }
    }

    @MainActor static func checkSelectionAlpha(_ view: PDFView, _ page: PDFPage) {
        let original = page.selection(for: NSRange(location: 0, length: 1))!
        let box = view.convert(original.bounds(for: page), from: page)
        let ctx = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 64 - box.midX, y: 64 - box.midY)
        let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
        func maximumAlpha() -> UInt8 {
            view.drawPagePost(page, to: ctx)
            return stride(from: 3, to: 128 * 512, by: 4).map { bytes[$0] }.max()!
        }
        view.setCurrentSelection(original, animate: false)
        view.currentSelection?.color = .clear
        precondition(maximumAlpha() == 0)
        view.currentSelection?.color = NSColor.systemYellow.withAlphaComponent(0.45)
        precondition(maximumAlpha() == 115)

        let transformed = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        transformed.clip(to: CGRect(x: 64, y: 0, width: 64, height: 128))
        transformed.translateBy(x: 64, y: 64)
        transformed.rotate(by: 0.35)
        transformed.scaleBy(x: 2, y: -3)
        transformed.translateBy(x: -box.midX, y: -box.midY)
        transformed.setAlpha(0.5)
        view.highlightedSelections = [view.currentSelection!]
        let map = transformed.userSpaceToDeviceSpaceTransform
        let clip = transformed.boundingBoxOfClipPath
        view.drawPagePost(page, to: transformed)
        precondition(transformed.userSpaceToDeviceSpaceTransform == map && transformed.boundingBoxOfClipPath == clip)
        let pixels = transformed.data!.assumingMemoryBound(to: UInt8.self)
        var overlap: UInt8 = 0
        for y in 0..<128 {
            for x in 0..<128 {
                let alpha = pixels[512 * y + 4 * x + 3]
                if x < 64 { precondition(alpha == 0, "highlight escaped the caller's clip") }
                overlap = max(overlap, alpha)
            }
        }
        precondition((101...103).contains(overlap), "selection overlap ignored caller opacity: \(overlap)")
        view.highlightedSelections = nil
        view.clearSelection()
    }
    #endif

    @MainActor static func checkRows() {
        let source = PDFDocument()
        for (i, width) in [110, 150, 210, 240, 130].enumerated() {
            let page = PDFPage()
            let rect = CGRect(x: 0, y: 0, width: CGFloat(width) + 0.25, height: CGFloat(300 - i * 20) + 0.125)
            page.setBounds(rect, for: .mediaBox)
            page.setBounds(rect, for: .cropBox)
            page.rotation = i == 1 ? 90 : 0
            source.insert(page, at: i)
        }
        let doc = PDFDocument(data: source.dataRepresentation()!)!
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 760, height: 600))
        view.document = doc
        view.displayBox = .mediaBox
        view.pageBreakMargins = NSEdgeInsets(top: 2, left: 3, bottom: 5, right: 7)
        for direction: PDFDisplayDirection in [.vertical, .horizontal] {
            view.displayDirection = direction
            for mode: PDFDisplayMode in [.singlePage, .singlePageContinuous, .twoUp, .twoUpContinuous] {
                view.displayMode = mode
                for book in [false, true] where !book || mode.rawValue > 1 {
                    view.displaysAsBook = book
                    for breaks in [false, true] {
                        view.displaysPageBreaks = breaks
                        for zoom: CGFloat in [1, 1.5] {
                            view.scaleFactor = zoom
                            view.layoutDocumentView()
                            let sizes = (0..<doc.pageCount).map { i in
                                let size = view.rowSize(for: doc.page(at: i)!)
                                return "\(size.width)x\(size.height)"
                            }
                            print(direction.rawValue, mode.rawValue, book, breaks, zoom, sizes.joined(separator: " "),
                                  String(format: "%.8f", view.scaleFactorForSizeToFit))
                        }
                    }
                }
            }
        }
        view.displayDirection = .vertical
        view.displayMode = .singlePage
        let listener = LinkListener()
        view.delegate = listener
        listener.restrictScale = true
        view.scaleFactor = 2
        precondition(listener.proposed == 2 && view.scaleFactor == 1.35)
        view.zoomIn(nil)
        precondition(abs(listener.proposed - 1.60542) < 0.00001 && view.scaleFactor == 1.35)
        view.zoomOut(nil)
        precondition(abs(listener.proposed - 1.35 / 1.1892) < 0.00001 && view.scaleFactor == 1.35)
        view.autoScales = true
        precondition(abs(listener.proposed - view.scaleFactorForSizeToFit) < 0.00001 && view.scaleFactor == 1.35)
        for name: PDFActionNamedName in [.goToPage, .find, .print] { view.perform(PDFActionNamed(name: name)) }
        precondition(listener.requests == ["go", "find", "print"])
        view.delegate = nil
        view.autoScales = false
        view.displayBox = .cropBox
        view.displaysAsBook = true
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        // PDFKit may still draw pages from the previous layout when swapping books.
        let samples = CommandLine.arguments.dropFirst(2).map { PDFDocument(url: URL(fileURLWithPath: $0))! }
        defer {
            view.document = nil
            withExtendedLifetime((doc, samples)) {}
        }
        for sample in samples {
            view.document = sample
            checkSelectionOwnership(view, sample.page(at: 0)!)
            #if !REFERENCE_PDFKIT
            checkViewSearch(sample)
            checkSelectionAlpha(view, sample.page(at: 0)!)
            #endif
            for mode: PDFDisplayMode in [.singlePage, .singlePageContinuous, .twoUp, .twoUpContinuous] {
                view.displayMode = mode
                view.scaleFactor = 1.25
                view.layoutDocumentView()
                for index in 0..<sample.pageCount {
                    let size = view.rowSize(for: sample.page(at: index)!)
                    print("sample", sample.pageCount, mode.rawValue, index,
                          String(format: "%.6f %.6f", size.width, size.height))
                }
            }
        }
    }

    #if !REFERENCE_PDFKIT
    @MainActor static func checkPartialDestinations() {
        let doc = PDFDocument()
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 220, height: 180))
        view.displayMode = .singlePage
        view.displayBox = .cropBox
        view.autoScales = false
        let u = kPDFDestinationUnspecifiedValue
        for angle in [0, 90, 180, 270] {
            let page = PDFPage()
            page.setBounds(CGRect(x: 12, y: 25, width: 550, height: 700), for: .cropBox)
            page.rotation = angle
            doc.insert(page, at: doc.pageCount)
        }
        view.document = doc
        view.scaleFactor = 2
        view.layoutSubtreeIfNeeded()
        for index in 0..<doc.pageCount {
            let page = doc.page(at: index)!
            view.go(to: PDFDestination(page: page, at: CGPoint(x: 250, y: 330)))
            for point in [CGPoint(x: u, y: 420), CGPoint(x: 310, y: u), CGPoint(x: u, y: u)] {
                let old = view.currentDestination!.point
                view.go(to: PDFDestination(page: page, at: point))
                let actual = view.currentDestination!.point
                precondition(view.scaleFactor == 2 && view.currentPage === page)
                precondition(abs(actual.x - (point.x == u ? old.x : point.x)) < 0.51)
                precondition(abs(actual.y - (point.y == u ? old.y : point.y)) < 0.51)
            }
        }
        view.document = nil
    }
    #endif

    @MainActor static func checkViewAppearance() {
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 120, height: 120))
        let thumbs = PDFThumbnailView(frame: view.bounds)
        precondition(view.pageShadowsEnabled && view.interpolationQuality == .high)
        precondition(view.backgroundColor == .underPageBackgroundColor)
        precondition(thumbs.backgroundColor?.alphaComponent == 0)
        view.backgroundColor = .orange
        thumbs.backgroundColor = .blue
        precondition(view.backgroundColor == .orange && thumbs.backgroundColor == .blue)
        thumbs.backgroundColor = nil
        #if !REFERENCE_PDFKIT
        precondition(thumbs.backgroundColor == nil)
        #endif
        func bitmap(_ side: Int) -> CGContext {
            CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        }
        let source = bitmap(2)
        source.setFillColor(gray: 0, alpha: 1)
        source.fill(CGRect(x: 0, y: 0, width: 1, height: 2))
        source.setFillColor(gray: 1, alpha: 1)
        source.fill(CGRect(x: 1, y: 0, width: 1, height: 2))
        let image = NSImage(cgImage: source.makeImage()!, size: CGSize(width: 2, height: 2))
        let inserted = PDFPage(image: image, options: [.mediaBox: NSValue(rect: NSRect(x: 0, y: 0, width: 40, height: 40)),
                                                  .upscaleIfSmaller: true])!
        let document = PDFDocument()
        document.insert(inserted, at: 0)
        let page = document.page(at: 0)!
        view.document = document
        view.scaleFactor = 1
        view.layoutDocumentView()
        let original = view.convert(page.bounds(for: .cropBox), from: page)
        func row(_ quality: PDFInterpolationQuality) -> [UInt8] {
            let ctx = bitmap(40)
            view.interpolationQuality = quality
            view.draw(page, to: ctx)
            let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
            return (0..<40).map { bytes[(800 + $0) * 4] }
        }
        let high = row(.high)
        let nearest = row(.none)
        precondition(nearest == Array(repeating: UInt8(0), count: 20) + Array(repeating: UInt8(255), count: 20))
        for smooth in [high, row(.low)] {
            precondition(smooth[19] > 0 && smooth[19] < smooth[20] && smooth[20] < 255)
        }
        precondition(row(.high) == high)
        func withBitmap(_ ctx: CGContext, _ draw: () -> Void) {
            let previous = NSGraphicsContext.current
            defer { NSGraphicsContext.current = previous }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            draw()
        }
        let currentView = bitmap(40)
        let currentPage = bitmap(40)
        let currentMark = bitmap(40)
        let square = PDFAnnotation(bounds: CGRect(x: 4, y: 5, width: 18, height: 12), forType: .square,
                                   withProperties: nil)
        view.interpolationQuality = .high
        withBitmap(currentView) {
            view.draw(page)
            view.drawPagePost(page)
        }
        withBitmap(currentPage) {
            page.draw(with: .cropBox)
            page.transformContext(for: .cropBox)
        }
        withBitmap(currentMark) { square.draw(with: .cropBox) }
        #if !REFERENCE_PDFKIT
        for rendered in [currentView, currentPage] {
            let pixels = rendered.data!.assumingMemoryBound(to: UInt8.self)
            precondition((0..<40).map { pixels[(800 + $0) * 4] } == high)
        }
        let explicitMark = bitmap(40)
        square.draw(with: .cropBox, in: explicitMark)
        let artwork = Data(bytes: currentMark.data!, count: 6400)
        precondition(artwork.contains { $0 != 0 } && artwork == Data(bytes: explicitMark.data!, count: 6400))
        let legacy = LegacyPage()
        legacy.setBounds(CGRect(x: 3, y: 7, width: 38, height: 31), for: .cropBox)
        legacy.rotation = 90
        let target = bitmap(40)
        let outer = bitmap(40)
        withBitmap(outer) {
            let saved = NSGraphicsContext.current
            let oldView = LegacyView(frame: view.frame)
            oldView.draw(legacy, to: target)
            oldView.drawPagePost(legacy, to: target)
            precondition(oldView.calls == ["page", "post"] && legacy.draws == 1)
            precondition(NSGraphicsContext.current === saved)
            let mark = LegacyMark(bounds: CGRect(x: 8, y: 8, width: 5, height: 5), forType: .square)
            mark.draw(with: .cropBox, in: target)
            precondition(mark.draws == 1 && NSGraphicsContext.current === saved)
            let expected = legacy.transform(for: .cropBox)
            legacy.transform(target, for: .cropBox)
            precondition(legacy.transforms == 1 && target.ctm == expected && !expected.isIdentity)
            precondition(NSGraphicsContext.current === saved && outer.ctm.isIdentity)
        }
        func opaquePixels(_ ctx: CGContext) -> Int {
            let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
            return (0..<1600).filter { pixels[$0*4 + 3] == 255 }.count
        }
        precondition(opaquePixels(target) == 29 && opaquePixels(outer) == 0)
        #endif
        #if !REFERENCE_PDFKIT
        let surface = view.documentView!.subviews.first!
        func shadowPixels(_ enabled: Bool) -> Int {
            view.pageShadowsEnabled = enabled
            let ctx = bitmap(120)
            ctx.translateBy(x: 0, y: 120)
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: -surface.bounds.minX, y: -surface.bounds.minY)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            surface.draw(surface.bounds)
            let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
            return (0..<14400).filter { (1...254).contains(pixels[$0 * 4 + 3]) }.count
        }
        let plain = shadowPixels(false)
        precondition(shadowPixels(true) > plain)
        precondition(shadowPixels(false) == plain)
        // The nearest-neighbor setting must not escape into a direct page draw.
        view.interpolationQuality = .none
        let direct = bitmap(40)
        page.draw(with: .cropBox, to: direct)
        let bytes = direct.data!.assumingMemoryBound(to: UInt8.self)
        precondition((0..<40).map { bytes[(800 + $0) * 4] } == high)
        let stripes = bitmap(512)
        stripes.setFillColor(gray: 1, alpha: 1)
        stripes.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        stripes.setFillColor(gray: 0, alpha: 1)
        for x in stride(from: 0, to: 512, by: 17) {
            stripes.fill(CGRect(x: x, y: 0, width: 6, height: 512))
        }
        let large = NSImage(cgImage: stripes.makeImage()!, size: CGSize(width: 40, height: 40))
        let reduced = PDFDocument()
        reduced.insert(PDFPage(image: large)!, at: 0)
        let second = PDFView(frame: view.bounds)
        second.document = reduced
        func shrink(_ quality: PDFInterpolationQuality) -> Data {
            second.interpolationQuality = quality
            let ctx = bitmap(40)
            second.draw(reduced.page(at: 0)!, to: ctx)
            return Data(bytes: ctx.data!, count: 40 * 40 * 4)
        }
        let best = shrink(.high)
        precondition(best != shrink(.low) && best != shrink(.none))
        precondition(best == shrink(.high) && view.interpolationQuality == .none)
        #else
        view.pageShadowsEnabled = false
        #endif
        precondition(view.convert(page.bounds(for: .cropBox), from: page) == original)
    }

    @MainActor private static func textFixture(_ body: String, geometry: String = "", resources: String = "") -> Data {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] \(geometry) /Resources << \(resources) /Font << /F 4 0 R >> >> /Contents 5 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        ]
        var bytes = Data("%PDF-1.7\n".utf8)
        var table = "xref\n0 6\n0000000000 65535 f \n"
        for (index, object) in objects.enumerated() {
            table += String(format: "%010d 00000 n \n", bytes.count)
            bytes.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        bytes.append(Data("\(table)trailer\n<< /Root 1 0 R /Size 6 >>\nstartxref\n\(bytes.count)\n%%EOF\n".utf8))
        return bytes
    }

    @MainActor static func checkAntialiasing() {
        let doc = PDFDocument(data: textFixture("""
            BT /F 17 Tf 20 130 Td (Sample) Tj ET
            1.3 w 20 40 m 270 90 l S
            0.5 g 230 140 40 40 re f
            /Fade gs 0 g 230.25 100.25 40 25 re f
            """, resources: "/ExtGState << /Fade << /ca 0.4 >> >>"))!
        let page = doc.page(at: 0)!
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        precondition(view.shouldAntiAlias)
        view.document = doc
        func render(_ smooth: Bool) -> [UInt8] {
            view.shouldAntiAlias = smooth
            precondition(view.shouldAntiAlias == smooth)
            let context = CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 300,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(view.bounds)
            view.draw(page, to: context)
            return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: 60000))
        }
        let smooth = render(true)
        let sharp = render(false)
        for rows in [40..<90, 100..<170] {
            let indices = rows.flatMap { y in (0..<210).map { x in y * 300 + x } }
            precondition(indices.contains { smooth[$0] > 0 && smooth[$0] < 255 })
            precondition(indices.contains { sharp[$0] == 0 })
            precondition(indices.allSatisfy { sharp[$0] == 0 || sharp[$0] == 255 })
        }
        let gray = 40 * 300 + 250
        precondition(sharp[gray] == smooth[gray] && (1...254).contains(sharp[gray]))
        let translucent = 85 * 300 + 250
        precondition((1...254).contains(sharp[translucent]) && sharp[translucent] == smooth[translucent])
        precondition(sharp[85 * 300 + 230] == sharp[translucent])
        precondition(render(true) == smooth)
    }

    @MainActor static func checkGreeking() {
        let doc = PDFDocument(data: textFixture("BT /F 15 Tf 25 105 Td (Hello) Tj ET"))!
        let page = doc.page(at: 0)!
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        precondition(view.greekingThreshold == 0)
        view.document = doc
        let original = page.string
        func pixels(_ threshold: CGFloat, scale: Int, direct: Bool = false) -> [UInt8] {
            view.greekingThreshold = threshold
            precondition(view.greekingThreshold == threshold)
            let context = CGContext(data: nil, width: 300 * scale, height: 200 * scale,
                                    bitsPerComponent: 8, bytesPerRow: 300 * scale,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
            if direct { page.draw(with: .cropBox, to: context) }
            else { view.draw(page, to: context) }
            return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self),
                                             count: context.bytesPerRow * context.height))
        }
        for scale in [1, 2] {
            let em = CGFloat(15 * scale)
            let direct = pixels(0, scale: scale, direct: true)
            let normal = pixels(0, scale: scale)
            precondition(normal.min()! < 64 && normal == pixels(em - 1, scale: scale))
            let blocks = pixels(em, scale: scale)
            precondition(blocks.min()! > 96 && blocks.min()! < 230 && blocks == pixels(em + 1, scale: scale))
            #if !REFERENCE_PDFKIT
            // PDFKit also changes direct page drawing. Keep viewer state local in PDFCore.
            precondition(direct == pixels(em, scale: scale, direct: true))
            #endif
            precondition(direct == pixels(0, scale: scale, direct: true))
            precondition(normal == pixels(-1, scale: scale))
        }
        precondition(original?.contains("Hello") == true && page.string == original)
    }

    @MainActor static func checkWebLinks() {
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 500, height: 500))
        precondition(!view.enableDataDetectors)
        view.enableDataDetectors = true
        #if !REFERENCE_PDFKIT
        let host = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = view
        defer { view.document = nil; host.close() }
        let body = "BT /F 11 Tf 25 105 Td (Visit https://example.org/review today) Tj 0 -30 Td (ftp://example.org/data) Tj ET"
        let bytes = textFixture(body, geometry: "/CropBox [10 15 260 175] /Rotate 90")
        let doc = PDFDocument(data: bytes)!
        let page = doc.page(at: 0)!
        let listener = LinkListener()
        view.delegate = listener
        view.document = doc
        view.scaleFactor = 1.5
        view.layoutDocumentView()
        func location(_ text: String) -> CGPoint {
            let index = (page.string! as NSString).range(of: text).location
            precondition(index != NSNotFound)
            let box = page.characterBounds(at: index)
            return view.convert(CGPoint(x: box.midX, y: box.midY), from: page)
        }
        let hit = location("example")
        let outside = location("today")
        func send(_ type: NSEvent.EventType, _ point: CGPoint) {
            let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil as NSView?),
                modifierFlags: [], timestamp: 1, windowNumber: host.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!
            if type == .leftMouseDown { view.mouseDown(with: event) }
            else { view.mouseUp(with: event) }
        }
        let observer = ViewObserver(view)
        defer { NotificationCenter.default.removeObserver(observer) }
        precondition(view.areaOfInterest(for: hit).contains(.linkArea))
        precondition(!view.areaOfInterest(for: outside).contains(.linkArea))
        precondition(!view.areaOfInterest(for: location("ftp")).contains(.linkArea))
        send(.leftMouseDown, hit)
        send(.leftMouseUp, hit)
        precondition(listener.last?.absoluteString == "https://example.org/review")
        precondition(observer.names == [.PDFViewAnnotationWillHit, .PDFViewAnnotationHit])
        listener.last = nil
        send(.leftMouseDown, hit)
        send(.leftMouseUp, outside)
        precondition(listener.last == nil)
        send(.leftMouseDown, hit)
        view.enableDataDetectors = false
        send(.leftMouseUp, hit)
        precondition(listener.last == nil && !view.areaOfInterest(for: hit).contains(.linkArea))
        for name in [Notification.Name.PDFViewAnnotationWillHit, .PDFViewAnnotationHit] {
            view.enableDataDetectors = true
            observer.disableLinksOn = name
            send(.leftMouseDown, hit)
            send(.leftMouseUp, hit)
            precondition(!view.enableDataDetectors && listener.last == nil)
        }
        observer.disableLinksOn = nil
        precondition(page.annotations.isEmpty && doc.dataRepresentation() == bytes)
        view.enableDataDetectors = true
        let author = PDFAnnotation(bounds: page.characterBounds(at: 6).union(page.characterBounds(at: 27)), forType: .link)
        author.url = URL(string: "https://example.net/authored")!
        page.addAnnotation(author)
        send(.leftMouseDown, hit)
        send(.leftMouseUp, hit)
        precondition(listener.last == author.url)
        #endif
    }

    @MainActor static func checkAreas() -> PDFDocument {
        let masks: [PDFAreaOfInterest] = [.pageArea, .textArea, .annotationArea, .linkArea, .controlArea,
                                         .textFieldArea, .iconArea, .popupArea, .imageArea, .anyArea]
        precondition(masks.map(\.rawValue) == [1, 2, 4, 8, 16, 32, 64, 128, 256, Int.max])
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 400, height: 320))
        let host = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = view
        defer { view.document = nil; host.close() }
        let source = PDFDocument()
        let page = PDFPage()
        page.setBounds(CGRect(x: 10, y: 15, width: 160, height: 125), for: .cropBox)
        page.rotation = 90
        source.insert(page, at: 0)
        let doc = PDFDocument(data: source.dataRepresentation()!)!
        let target = doc.page(at: 0)!
        view.displayMode = .singlePage
        view.displayBox = .cropBox
        view.document = doc
        view.scaleFactor = 1.5
        view.layoutDocumentView()
        let point = view.convert(CGPoint(x: 65, y: 65), from: target)
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(point, to: nil as NSView?),
            modifierFlags: [], timestamp: 1, windowNumber: host.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0)!
        precondition(view.areaOfInterest(for: CGPoint(x: -10, y: -10)).isEmpty)
        precondition(view.areaOfInterest(for: point) == .pageArea)
        let cases: [(PDFAnnotationSubtype, PDFAnnotationWidgetSubtype?, PDFAreaOfInterest)] = [
            (.text, nil, .iconArea), (.link, nil, .linkArea), (.square, nil, []),
            (.widget, .button, .controlArea), (.widget, .choice, .controlArea),
            (.widget, .text, .textFieldArea), (.widget, .signature, [])
        ]
        for (kind, field, extra) in cases {
            let mark = PDFAnnotation(bounds: CGRect(x: 50, y: 50, width: 36, height: 36), forType: kind, withProperties: nil)
            if let field { mark.widgetFieldType = field; mark.fieldName = "Area" }
            target.addAnnotation(mark)
            let expected: PDFAreaOfInterest = [.pageArea, .annotationArea, extra]
            precondition(view.areaOfInterest(for: point) == expected)
            precondition(view.areaOfInterest(forMouse: event) == expected)
            precondition(mark.isActivatableTextField == (field == .text))
            mark.shouldDisplay = false
            precondition(view.areaOfInterest(for: point) == .pageArea && !mark.isActivatableTextField)
            mark.shouldDisplay = true
            if field != nil {
                mark.isReadOnly = true
                precondition(view.areaOfInterest(for: point) == [.pageArea, .annotationArea] && !mark.isActivatableTextField)
            }
            target.removeAnnotation(mark)
        }
        NSCursor.current.push()
        defer { NSCursor.pop() }
        view.setCursorFor([.pageArea, .textArea, .annotationArea, .linkArea])
        precondition(NSCursor.current == .pointingHand)
        view.setCursorFor([.pageArea, .annotationArea, .textFieldArea])
        precondition(NSCursor.current == .iBeam)
        return doc
    }

    @MainActor static func checkViewActions() {
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let well = NSColorWell(frame: .zero)
        well.color = .magenta
        view.takeBackgroundColorFrom(well)
        #if !REFERENCE_PDFKIT
        // The deprecated SDK action leaves the color unchanged on some macOS releases.
        precondition(view.backgroundColor == well.color)
        #endif
        precondition(!view.acceptsDraggedFiles && !view.allowsDragging)
        view.registerForDraggedTypes([.string])
        view.allowsDragging = true
        precondition(view.acceptsDraggedFiles)
        view.acceptsDraggedFiles = false
        precondition(!view.allowsDragging)
        #if !REFERENCE_PDFKIT
        guard let path = CommandLine.arguments.dropFirst().first else { return }
        let url = URL(fileURLWithPath: path).absoluteURL
        let drag = FileDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        drag.load(url)
        let original = PDFDocument(url: url)!
        view.document = original
        view.currentSelection = original.page(at: 0)!.selection(for: NSRange(location: 0, length: 1))
        precondition(view.draggingEntered(drag).isEmpty && !view.performDragOperation(drag))
        view.acceptsDraggedFiles = true
        precondition(view.registeredDraggedTypes.contains(.fileURL) && view.registeredDraggedTypes.contains(.string))
        precondition(view.draggingEntered(drag) == .copy)
        drag.draggingSourceOperationMask = .move
        precondition(view.draggingUpdated(drag).isEmpty && !view.performDragOperation(drag))
        drag.draggingSourceOperationMask = .copy
        drag.load(url, url.appendingPathExtension("pdf"))
        precondition(!view.prepareForDragOperation(drag) && !view.performDragOperation(drag))
        drag.load(url.deletingPathExtension().appendingPathExtension("txt"))
        precondition(view.draggingEntered(drag).isEmpty)
        let broken = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".PDF")
        try! Data("invalid".utf8).write(to: broken)
        defer { try? FileManager.default.removeItem(at: broken) }
        drag.load(broken)
        precondition(view.prepareForDragOperation(drag) && !view.performDragOperation(drag))
        precondition(view.document === original && view.currentSelection != nil)
        drag.load(url)
        precondition(view.prepareForDragOperation(drag) && view.performDragOperation(drag))
        precondition(view.document !== original && view.document?.documentURL == url)
        precondition(view.currentPage === view.document?.page(at: 0) && view.currentSelection == nil)
        view.acceptsDraggedFiles = false
        precondition(view.registeredDraggedTypes == [.string])
        view.registerForDraggedTypes([.fileURL])
        view.acceptsDraggedFiles = true
        view.acceptsDraggedFiles = false
        precondition(view.registeredDraggedTypes.contains(.fileURL))
        #endif
    }

    @MainActor static func main() {
        _ = NSApplication.shared
        precondition(Notification.Name.PDFViewAnnotationWillHit.rawValue == "PDFViewAnnotationWillHit")
        precondition(Notification.Name.PDFViewAnnotationHit.rawValue == "PDFViewAnnotationHit")
        precondition(Notification.Name.PDFViewCopyPermission.rawValue == "PDFViewCopyPermission")
        precondition(Notification.Name.PDFViewPrintPermission.rawValue == "PDFViewPrintPermission")
        #if !REFERENCE_PDFKIT
        let probe = PrintProbe(frame: .zero)
        probe.print(with: .shared, autoRotate: false)
        precondition(probe.calls == 1)
        if CommandLine.arguments.contains("--denied") {
            let doc = PDFDocument(url: URL(fileURLWithPath: CommandLine.arguments.last!))!
            let lockedView = PDFView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
            let mirror = PDFView(frame: lockedView.frame)
            let detached = PDFView(frame: lockedView.frame)
            lockedView.document = doc
            mirror.document = doc
            detached.document = doc
            detached.document = nil
            let sidebar = PDFThumbnailView(frame: NSRect(x: 0, y: 0, width: 180, height: 400))
            sidebar.pdfView = lockedView
            let events = ViewObserver(lockedView)
            NotificationCenter.default.addObserver(events, selector: #selector(ViewObserver.receive(_:)),
                                                   name: .PDFViewPageChanged, object: lockedView)
            defer { NotificationCenter.default.removeObserver(events) }
            let field = NSSecureTextField(frame: .zero)
            field.stringValue = "wrong"
            lockedView.takePasswordFrom(field)
            precondition(doc.isLocked && lockedView.currentPage == nil && lockedView.visiblePages.isEmpty)
            precondition(events.names.isEmpty)
            field.stringValue = "reader"
            lockedView.takePasswordFrom(field)
            precondition(!doc.isLocked && !doc.allowsCopying && !doc.allowsPrinting)
            let first = doc.page(at: 0)!
            precondition(lockedView.currentPage === first && lockedView.visiblePages.first === first)
            precondition(mirror.currentPage === first && mirror.visiblePages.first === first)
            precondition(sidebar.selectedPages?.first === first)
            precondition(detached.document == nil && detached.currentPage == nil)
            lockedView.takePasswordFrom(field)
            precondition(events.names == [.PDFViewPageChanged])
            let search = PDFViewSearch()
            search.append(doc.page(at: 0)!, query: "a", options: [], mode: .contains)
            precondition(search.count == 0)
            let view = PDFView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
            view.document = doc
            let observer = ViewObserver(view)
            defer { NotificationCenter.default.removeObserver(observer) }
            let listener = LinkListener()
            view.delegate = listener
            view.copy(nil)
            view.printView(nil)
            view.print(with: .shared, autoRotate: false)
            view.print(with: .shared, autoRotate: true, pageScaling: .pageScaleToFit)
            view.perform(PDFActionNamed(name: .print))
            precondition(observer.names == [.PDFViewCopyPermission] + Array(repeating: .PDFViewPrintPermission, count: 4))
            precondition(listener.requests.isEmpty && NSPrintOperation.current == nil)
            return
        }
        #endif
        if CommandLine.arguments.contains("--rows") { checkRows(); return }
        checkAntialiasing()
        checkGreeking()
        checkWebLinks()
        checkViewActions()
        checkViewAppearance()
        // PDFKit can finish a queued area redraw after the test window closes.
        let areaDocument = checkAreas()
        defer { withExtendedLifetime(areaDocument) {} }
        checkReset()
        #if !REFERENCE_PDFKIT
        checkPartialDestinations()
        #endif
        let doc = PDFDocument()
        for angle in [0, 90, 180, 270] {
            let page = PDFPage()
            page.setBounds(CGRect(x: 10, y: 15, width: 180, height: 115), for: .cropBox)
            page.rotation = angle
            doc.insert(page, at: doc.pageCount)
        }
        let view = NativeReader(frame: CGRect(x: 0, y: 0, width: 416, height: 300))
        let actions = [#selector(PDFView.zoomIn(_:)), #selector(PDFView.zoomOut(_:)),
                       #selector(PDFView.goToNextPage(_:)), #selector(PDFView.goToPreviousPage(_:)),
                       #selector(PDFView.goToFirstPage(_:)), #selector(PDFView.goToLastPage(_:))]
        precondition(actions.allSatisfy { view.responds(to: $0) })
        let provider = Overlays()
        view.pageOverlayViewProvider = provider
        view.displayMode = .singlePage
        view.displayBox = .cropBox
        view.document = doc
        view.scaleFactor = 1.25
        view.layoutDocumentView()
        view.layoutSubtreeIfNeeded()
        let first = doc.page(at: 0)!
        precondition(view.document === doc && view.currentPage === first && view.documentView != nil)
        for i in 0..<doc.pageCount {
            let p = doc.page(at: i)!
            view.go(to: p)
            view.layoutSubtreeIfNeeded()
            let point = CGPoint(x: 50, y: 70)
            let mapped = view.convert(point, from: p)
            let back = view.convert(mapped, to: p)
            precondition(hypot(back.x - point.x, back.y - point.y) < 0.001)
            let box = CGRect(x: 32, y: 40, width: 55, height: 25)
            let actual = view.convert(view.convert(box, from: p), to: p)
            precondition(abs(actual.minX - box.minX) + abs(actual.minY - box.minY) < 0.001)
            precondition(abs(actual.width - box.width) + abs(actual.height - box.height) < 0.001)
            precondition(view.page(for: mapped, nearest: false) === p)
            view.annotationsChanged(on: p)
        }
        #if REFERENCE_PDFKIT
        checkThumbnails(view, document: doc)
        #else
        let listener = LinkListener()
        view.delegate = listener
        let url = URL(string: "https://example.org")!
        view.perform(PDFActionURL(url: url))
        precondition(listener.last == url)
        let local = URL(fileURLWithPath: "/example/other.pdf")
        let before = view.currentPage
        view.perform(PDFActionRemoteGoTo(pageIndex: 3, at: .zero, fileURL: local))
        precondition(listener.last == local && view.currentPage === before && view.document === doc)
        let active = doc.page(at: 3)!
        let square = PDFAnnotation(bounds: CGRect(x: 50, y: 45, width: 50, height: 20), forType: .square)
        square.color = .red
        square.interiorColor = .red
        active.addAnnotation(square)
        view.annotationsChanged(on: active)
        let surface = view.documentView!.subviews.first!
        let ctx = CGContext(data: nil, width: 416, height: 300, bitsPerComponent: 8, bytesPerRow: 1664,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: 300)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -surface.bounds.minX, y: -surface.bounds.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        surface.draw(surface.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let rgba = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let green = (0..<(416 * 300)).filter { rgba[4 * $0 + 1] > 240 && rgba[4 * $0] < 16 }.count
        precondition(view.postCount > 0 && (80...110).contains(green), "post-page drawing failed")
        let red = (0..<(416 * 300)).filter { rgba[4 * $0] > 240 && rgba[4 * $0 + 2] < 16 }.count
        precondition((1300...1700).contains(red), "unexpected overlay area \(red)")
        precondition(provider.mounted == [ObjectIdentifier(doc.page(at: 3)!)] && provider.removed >= 3)
        view.goBack(nil)
        precondition(view.currentPage === doc.page(at: 2))
        view.goForward(nil)
        precondition(view.currentPage === doc.page(at: 3))
        view.perform(PDFActionNamed(name: .firstPage))
        view.displayMode = .twoUp
        view.displaysAsBook = true
        precondition(view.visiblePages == [first])
        view.goToNextPage(nil)
        let left = doc.page(at: 1)!, right = doc.page(at: 2)!
        precondition(view.visiblePages == [left, right])
        view.displaysRTL = true
        precondition(view.convert(left.bounds(for: .cropBox), from: left).minX >
                     view.convert(right.bounds(for: .cropBox), from: right).minX)
        view.displaysRTL = false
        view.displayMode = .singlePageContinuous
        view.displayDirection = .horizontal
        view.goToLastPage(nil)
        precondition(view.visiblePages.contains(doc.page(at: 3)!))
        view.displayDirection = .vertical
        view.autoScales = true
        precondition(view.scaleFactor == view.scaleFactorForSizeToFit)
        view.scaleFactor = 3
        precondition(!view.autoScales && view.scaleFactor == 3)
        view.goToFirstPage(nil)
        precondition(view.currentPage === first && !view.canGoToPreviousPage)
        view.displayMode = .singlePage
        checkThumbnails(view, document: doc)
        view.document = nil
        precondition(view.visiblePages.isEmpty && provider.mounted.isEmpty && !view.canGoBack)
        let sidebar = PDFThumbnailView(frame: CGRect(x: 0, y: 0, width: 150, height: 300))
        sidebar.pdfView = view
        let strip = sidebar.subviews.compactMap { $0 as? NSScrollView }.first!.documentView!
        for path in CommandLine.arguments.dropFirst() {
            let sample = PDFDocument(url: URL(fileURLWithPath: path))!
            view.scaleFactor = 1
            view.document = sample
            let page = sample.page(at: 0)!
            let selection = page.selection(for: NSRange(location: 0, length: 1))!
            view.setCurrentSelection(selection, animate: false)
            view.scrollSelectionToVisible(nil)
            precondition(view.currentSelection !== selection && view.currentSelection?.string == selection.string)
            precondition(view.currentSelection?.range(at: 0, on: page) == selection.range(at: 0, on: page))
            view.clearSelection()
            precondition(view.currentSelection == nil)
            for i in 0..<min(10, sample.pageCount) {
                let target = sample.page(at: i)!
                view.go(to: target)
                let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
                let before = view.convert(center, to: target)
                view.scaleFactor *= 1.05
                let after = view.convert(center, to: target)
                precondition(hypot(before.x - after.x, before.y - after.y) < 1)
            }
            view.goToLastPage(nil)
            precondition(view.currentPage === sample.page(at: sample.pageCount - 1))
            precondition(sidebar.selectedPages?.first === view.currentPage)
            precondition((1...4).contains(strip.subviews.count))
            precondition(strip.subviews.contains { $0.frame.maxY > strip.bounds.height - 10 })
            print("Native view navigated", sample.pageCount)
        }
        #endif
    }
}
