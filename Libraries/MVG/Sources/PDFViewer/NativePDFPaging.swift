#if os(iOS)
import UIKit
@_spi(PDFRendering) import PDFCore
import MetalKit

/// Only the selected page hosts the interactive canvas. Neighbours draw a
/// preview so a cancelled gesture never changes the document or its history.
private final class PDFTurnPreview: UIView {
    weak var owner: PDFView?
    weak var page: PDFPage?

    private var surface: PDFMetalSurface?
    private let paper = UIView()

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { surface?.reset() }
        else { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isHidden, let window, let owner, let page, let document = owner.document,
              page.document === document, let reference = document.renderingDocument, let base = page.screenBase, !bounds.isEmpty else { return }
        let frame = owner.turnFrame(page)
        let scale = ScreenPage.density(window.screen.scale, for: bounds.size)
        guard let item = ScreenPage(page: page, number: document.index(for: page) + 1, box: owner.displayBox,
                                    frame: frame, viewport: bounds, density: scale) else { return }
        if surface == nil, let device = MTLCreateSystemDefaultDevice() {
            paper.backgroundColor = .white
            addSubview(paper)
            let view = PDFMetalSurface(device: device)
            addSubview(view)
            surface = view
        }
        paper.frame = frame
        surface?.frame = bounds
        surface?.update(document: reference, base: base, pages: [item],
                        size: CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded()))
    }
}

private final class PDFLeaf: UIViewController {
    let page: PDFPage
    let preview = PDFTurnPreview()

    init(_ page: PDFPage, owner: PDFView) {
        self.page = page
        super.init(nibName: nil, bundle: nil)
        preview.owner = owner
        preview.page = page
        preview.isOpaque = false
        preview.contentMode = .redraw
        preview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = UIView()
        preview.frame = view.bounds
        view.addSubview(preview)
    }
}

@MainActor final class PDFPaging: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private weak var owner: PDFView?
    private weak var document: PDFDocument?
    private weak var active: PDFLeaf?
    private var controller: UIPageViewController?
    private var reversed = false
    private var pageCount = 0
    private var spacing: CGFloat = 0

    init(owner: PDFView, options: [AnyHashable: Any]?) {
        self.owner = owner
        let key = UIPageViewController.OptionsKey.interPageSpacing
        if let number = (options?[key] ?? options?[key.rawValue]) as? NSNumber,
           number.doubleValue.isFinite, number.doubleValue >= 0 {
            spacing = CGFloat(number.doubleValue)
        }
    }

    func updateParent() {
        guard let owner, let controller else { return }
        var parent: UIViewController?
        if owner.window != nil {
            parent = owner.delegate?.pdfViewParentViewController?()
            var responder = owner.next
            while parent == nil, let current = responder {
                parent = current as? UIViewController
                responder = current.next
            }
        }
        guard parent !== controller.parent else { return }
        if controller.parent != nil { controller.willMove(toParent: nil) }
        controller.view.removeFromSuperview()
        if controller.parent != nil { controller.removeFromParent() }
        parent?.addChild(controller)
        owner.addSubview(controller.view)
        if let parent { controller.didMove(toParent: parent) }
    }

    func detach(_ scroll: UIScrollView) {
        guard let controller else { return }
        controller.delegate = nil
        controller.dataSource = nil
        if controller.parent != nil { controller.willMove(toParent: nil) }
        controller.view.removeFromSuperview()
        if controller.parent != nil { controller.removeFromParent() }
        self.controller = nil
        active = nil
        owner?.addSubview(scroll)
        if let owner { scroll.frame = owner.bounds }
    }

    func update(_ scroll: UIScrollView) {
        guard let owner, let page = owner.currentPage else { detach(scroll); return }
        let horizontal = owner.displayDirection == .horizontal
        let direction: UIPageViewController.NavigationOrientation = horizontal ? .horizontal : .vertical
        let rtl = horizontal && owner.displaysRTL
        // Drop UIKit's cached neighbours on document changes and external jumps.
        if document !== owner.document || controller?.navigationOrientation != direction ||
            reversed != rtl || active?.page !== page || pageCount != document?.pageCount {
            detach(scroll)
            document = owner.document
            pageCount = document?.pageCount ?? 0
            reversed = rtl
            let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: direction,
                                             options: [.interPageSpacing: spacing])
            controller = pager
            pager.delegate = self
            pager.dataSource = self
            pager.view.frame = owner.bounds
            updateParent()
            if pager.view.superview == nil { owner.addSubview(pager.view) }
            let leaf = PDFLeaf(page, owner: owner)
            pager.setViewControllers([leaf], direction: .forward, animated: false)
            active = leaf
        }
        controller?.view.frame = owner.bounds
        guard let active else { return }
        active.preview.isHidden = true
        if scroll.superview !== active.view { active.view.addSubview(scroll) }
        scroll.frame = CGRect(origin: .zero, size: owner.bounds.size)
    }

    private func neighbour(_ view: UIViewController, offset: Int) -> UIViewController? {
        guard let owner, let document, let leaf = view as? PDFLeaf, leaf.page.document === document else { return nil }
        let index = document.index(for: leaf.page)
        guard index >= 0, index < document.pageCount,
              let page = document.page(at: index + (reversed ? -offset : offset)) else { return nil }
        return PDFLeaf(page, owner: owner)
    }

    func pageViewController(_ pager: UIPageViewController,
                            viewControllerBefore view: UIViewController) -> UIViewController? {
        neighbour(view, offset: -1)
    }

    func pageViewController(_ pager: UIPageViewController,
                            viewControllerAfter view: UIViewController) -> UIViewController? {
        neighbour(view, offset: 1)
    }

    func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, pager === controller, let leaf = pager.viewControllers?.first as? PDFLeaf,
              leaf.page.document === document else { return }
        active?.preview.isHidden = false
        active?.preview.setNeedsLayout()
        active = leaf
        owner?.go(to: leaf.page)
    }
}
#endif
