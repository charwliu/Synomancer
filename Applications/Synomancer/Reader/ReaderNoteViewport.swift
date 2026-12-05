import Foundation
#if os(macOS)
import AppKit
typealias ReaderNoteNativeTextView = NSTextView
#else
import UIKit
typealias ReaderNoteNativeTextView = UITextView
#endif

@MainActor
final class ReaderNoteViewport {
    struct Anchor {
        let offset: Int
        let lineFraction: CGFloat

        func at(_ offset: Int) -> Self { Self(offset: offset, lineFraction: lineFraction) }
    }

    struct Restoration {
        let id = UUID()
        let source: Data
        let anchor: Anchor
    }

    var capture: (() -> (source: Data, anchor: Anchor)?)?
    var commitMarkedText: (() -> Void)?
    private var restored: UUID?
    private var pending: (id: UUID, apply: () -> Bool)?
    private var scheduled = false

    func didRestore(_ request: Restoration) -> Bool { restored == request.id }

    /// Returns true while this mode change owns the next scroll adjustment.
    @discardableResult
    func restore(_ request: Restoration?, source: Data, using apply: @escaping (Anchor) -> Bool) -> Bool {
        guard let request, request.source == source, request.id != restored else {
            pending = nil
            return false
        }
        pending = (request.id, { apply(request.anchor) })
        layoutChanged()
        return true
    }

    func layoutChanged() {
        guard pending != nil, !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            guard let pending, pending.apply() else { return }
            restored = pending.id
            self.pending = nil
        }
    }
}

@MainActor
private extension NSLayoutManager {
    func noteAnchor(at y: CGFloat, in container: NSTextContainer) -> ReaderNoteViewport.Anchor? {
        guard numberOfGlyphs > 0 else { return nil }
        let glyph = glyphIndex(for: CGPoint(x: container.lineFragmentPadding, y: y), in: container)
        guard glyph < numberOfGlyphs else { return nil }
        var line = NSRange()
        let rect = lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
        let fraction = min(1, max(0, (y - rect.minY) / max(1, rect.height)))
        return ReaderNoteViewport.Anchor(offset: characterIndexForGlyph(at: line.location), lineFraction: fraction)
    }

    func noteLineY(at anchor: ReaderNoteViewport.Anchor, in container: NSTextContainer) -> CGFloat? {
        guard let length = textStorage?.length, length > 0 else { return nil }
        ensureLayout(for: container)
        if anchor.offset == length, extraLineFragmentTextContainer === container {
            return extraLineFragmentRect.minY + extraLineFragmentRect.height * anchor.lineFraction
        }
        let char = min(length - 1, max(0, anchor.offset))
        let glyph = glyphIndexForCharacter(at: char)
        guard glyph < numberOfGlyphs else { return nil }
        let line = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return line.minY + line.height * anchor.lineFraction
    }
}

@MainActor
extension ReaderNoteNativeTextView {
    var noteViewportText: String {
        #if os(macOS)
        string
        #else
        text
        #endif
    }

    func captureNoteViewport() -> ReaderNoteViewport.Anchor? {
        #if os(macOS)
        guard let clip = enclosingScrollView?.contentView, let layoutManager, let textContainer else { return nil }
        let top = clip.isFlipped ? clip.bounds.minY : clip.bounds.maxY
        let y = convert(NSPoint(x: clip.bounds.minX, y: top), from: clip).y - textContainerOrigin.y
        #else
        let y = contentOffset.y + adjustedContentInset.top - textContainerInset.top
        #endif
        return layoutManager.noteAnchor(at: y, in: textContainer)
    }

    func restoreNoteViewport(_ anchor: ReaderNoteViewport.Anchor) -> Bool {
        guard window != nil else { return false }
        let atStart = anchor.offset == 0 && anchor.lineFraction == 0
        #if os(macOS)
        guard let scroll = enclosingScrollView, let layoutManager, let textContainer else { return false }
        let clip = scroll.contentView
        guard clip.bounds.height > 0 else { return false }
        scroll.layoutSubtreeIfNeeded()
        var desired = clip.bounds
        if atStart {
            desired.origin.y = clip.isFlipped ? 0 : frame.height - clip.bounds.height
        } else if let y = layoutManager.noteLineY(at: anchor, in: textContainer) {
            let target = clip.convert(NSPoint(x: textContainerOrigin.x, y: y + textContainerOrigin.y), from: self).y
            desired.origin.y = clip.isFlipped ? target : target - clip.bounds.height
        }
        clip.scroll(to: clip.constrainBoundsRect(desired).origin)
        scroll.reflectScrolledClipView(clip)
        #else
        guard bounds.height > 0 else { return false }
        // TextKit can finish laying out a long note before UITextView publishes its updated content size.
        layoutManager.ensureLayout(for: textContainer)
        layoutIfNeeded()
        let top = -adjustedContentInset.top
        let measuredHeight = layoutManager.usedRect(for: textContainer).maxY + textContainerInset.top + textContainerInset.bottom
        let bottom = max(top, max(contentSize.height, measuredHeight) - bounds.height + adjustedContentInset.bottom)
        let y = layoutManager.noteLineY(at: anchor, in: textContainer)
            .map { $0 + textContainerInset.top - adjustedContentInset.top } ?? top
        setContentOffset(CGPoint(x: contentOffset.x, y: atStart ? top : min(bottom, max(top, y))), animated: false)
        #endif
        return true
    }
}
