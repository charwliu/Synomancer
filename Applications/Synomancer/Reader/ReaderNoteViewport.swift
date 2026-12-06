import Foundation
#if os(macOS)
import AppKit
typealias ReaderNoteNativeTextView = NSTextView
#else
import UIKit
typealias ReaderNoteNativeTextView = UITextView
#endif

struct ReaderNoteReturnPosition: Identifiable {
    let id = UUID()
    let noteID: UUID
    let preview: Bool
    let source: String
    let selection: [NSRange]
    let anchor: ReaderNoteViewport.Anchor?

    func preservingAnchor(from previous: Self?) -> Self {
        guard anchor == nil, let previous, previous.noteID == noteID, previous.preview == preview,
              let anchor = previous.restore(in: source).viewport?.anchor else { return self }
        return .init(noteID: noteID, preview: preview, source: source, selection: selection, anchor: anchor)
    }

    func restore(in markdown: String) -> (selection: [NSRange], viewport: ReaderNoteViewport.Restoration?) {
        let current = Data(markdown.utf8)
        let previous = Data(source.utf8)
        let edit = previous == current ? nil : ReaderNoteByteEdit(original: previous, edited: current)
        func relocate(_ range: NSRange) -> NSRange? {
            guard Range(range, in: source) != nil else { return nil }
            guard let edit else { return range }
            let original = source as NSString
            guard original.length > 0 else { return nil }
            // Keep the line as context so an edited or ambiguously repeated passage cannot move the caret.
            let context = original.lineRange(for: range)
            guard context.length > 0, let span = Range(context, in: source) else { return nil }
            let utf8 = source.utf8
            let lower = utf8.distance(from: utf8.startIndex, to: span.lowerBound)
            let upper = utf8.distance(from: utf8.startIndex, to: span.upperBound)
            guard let relocated = edit.relocated(lower..<upper) else { return nil }
            let start = markdown.utf8.index(markdown.utf8.startIndex, offsetBy: relocated.lowerBound)
            guard let position = String.Index(start, within: markdown) else { return nil }
            let location = position.utf16Offset(in: markdown) + range.location - context.location
            let result = NSRange(location: location, length: range.length)
            return Range(result, in: markdown) == nil ? nil : result
        }
        let viewport = anchor.flatMap { anchor in
            relocate(NSRange(location: anchor.offset, length: 0)).map {
                ReaderNoteViewport.Restoration(source: current, anchor: anchor.at($0.location))
            }
        }
        return (selection.compactMap(relocate), viewport)
    }
}

struct ReaderNoteNarrationPress {
    let character: Int
    let word: NSRange

    init?(character: Int, word: NSRange, previousSelection: NSRange) {
        guard NSLocationInRange(character, word), !NSLocationInRange(character, previousSelection) else { return nil }
        self.character = character
        self.word = word
    }

    func start(in selection: Range<Int>) -> Int? {
        NSRange(selection) == word ? character : nil
    }
}

@MainActor
final class ReaderNoteViewport {
    struct Anchor {
        let offset: Int
        let lineFraction: CGFloat

        func at(_ offset: Int) -> Self { Self(offset: offset, lineFraction: lineFraction) }
    }

    struct Restoration {
        let id: UUID
        let source: Data
        let anchor: Anchor

        init(id: UUID = UUID(), source: Data, anchor: Anchor) {
            self.id = id
            self.source = source
            self.anchor = anchor
        }
    }

    private let schedule: (@escaping @MainActor () -> Void) -> Void
    var capture: (() -> (source: Data, anchor: Anchor)?)?
    var commitMarkedText: (() -> Void)?
    private var restored: UUID?
    private var pending: (id: UUID, apply: () -> Bool)?
    private var scheduled: (id: UUID, token: UUID)?

    init(schedule: @escaping (@escaping @MainActor () -> Void) -> Void = { apply in
        Task { @MainActor in apply() }
    }) {
        self.schedule = schedule
    }

    func didRestore(_ request: Restoration) -> Bool { restored == request.id }

    func currentAnchor(in source: Data, pending: Restoration?) -> Anchor? {
        // A view being mounted may still owe the position captured by the preceding mode.
        if let pending, pending.source == source, !didRestore(pending) { return pending.anchor }
        guard let snapshot = capture?(), snapshot.source == source else { return nil }
        return snapshot.anchor
    }

    /// Returns true while this mode change owns the next scroll adjustment.
    @discardableResult
    func restore(_ request: Restoration?, source: Data, using apply: @escaping (Anchor) -> Bool) -> Bool {
        guard let request, request.source == source, request.id != restored else {
            cancelPending()
            return false
        }
        pending = (request.id, { apply(request.anchor) })
        layoutChanged()
        return true
    }

    func layoutChanged() {
        guard let id = pending?.id, scheduled?.id != id else { return }
        let token = UUID()
        scheduled = (id, token)
        schedule { [weak self] in
            guard let self, scheduled?.token == token, let pending, pending.id == id else { return }
            let applied = pending.apply()
            guard scheduled?.token == token else { return }
            scheduled = nil
            guard applied else { return }
            restored = id
            self.pending = nil
        }
    }

    func cancelPending() {
        pending = nil
        scheduled = nil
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
extension NSLayoutManager {
    func firstVisibleNoteCharacter(in viewport: CGRect, container: NSTextContainer, accepts: (Int) -> Bool) -> Int? {
        guard !viewport.isEmpty, let textStorage else { return nil }
        ensureLayout(forBoundingRect: viewport, in: container)
        let visibleGlyphs = glyphRange(forBoundingRect: viewport, in: container)
        guard visibleGlyphs.length > 0 else { return nil }
        let visibleCharacters = characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        let text = textStorage.string as NSString
        var offset = visibleCharacters.location
        let end = min(NSMaxRange(visibleCharacters), text.length)
        while offset < end {
            let character = text.rangeOfComposedCharacterSequence(at: offset)
            let glyphs = glyphRange(forCharacterRange: character, actualCharacterRange: nil)
            if glyphs.length > 0, boundingRect(forGlyphRange: glyphs, in: container).intersects(viewport),
               !text.substring(with: character).allSatisfy(\.isWhitespace), accepts(character.location) {
                return character.location
            }
            offset = NSMaxRange(character)
        }
        return nil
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

    func firstVisibleNoteCharacter(accepts: (Int) -> Bool) -> Int? {
        guard window != nil else { return nil }
        #if os(macOS)
        guard let layoutManager, let textContainer else { return nil }
        let viewport = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        #else
        let viewport = bounds.inset(by: adjustedContentInset)
            .offsetBy(dx: -textContainerInset.left, dy: -textContainerInset.top)
        #endif
        return layoutManager.firstVisibleNoteCharacter(in: viewport, container: textContainer, accepts: accepts)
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
        guard !isHiddenOrHasHiddenAncestor, let scroll = enclosingScrollView, let layoutManager, let textContainer else {
            return false
        }
        let clip = scroll.contentView
        guard clip.bounds.width > 0, clip.bounds.height > 0 else { return false }
        scroll.layoutSubtreeIfNeeded()
        var desired = clip.bounds
        if atStart {
            desired.origin.y = clip.isFlipped ? 0 : frame.height - clip.bounds.height
        } else {
            guard let y = layoutManager.noteLineY(at: anchor, in: textContainer) else { return false }
            let target = clip.convert(NSPoint(x: textContainerOrigin.x, y: y + textContainerOrigin.y), from: self).y
            desired.origin.y = clip.isFlipped ? target : target - clip.bounds.height
        }
        clip.scroll(to: clip.constrainBoundsRect(desired).origin)
        scroll.reflectScrolledClipView(clip)
        #else
        guard !isHidden, bounds.width > 0, bounds.height > 0 else { return false }
        // TextKit can finish laying out a long note before UITextView publishes its updated content size.
        layoutManager.ensureLayout(for: textContainer)
        layoutIfNeeded()
        let top = -adjustedContentInset.top
        let measuredHeight = layoutManager.usedRect(for: textContainer).maxY + textContainerInset.top + textContainerInset.bottom
        let bottom = max(top, max(contentSize.height, measuredHeight) - bounds.height + adjustedContentInset.bottom)
        let y: CGFloat
        if atStart { y = top }
        else {
            guard let line = layoutManager.noteLineY(at: anchor, in: textContainer) else { return false }
            y = line + textContainerInset.top - adjustedContentInset.top
        }
        setContentOffset(CGPoint(x: contentOffset.x, y: min(bottom, max(top, y))), animated: false)
        #endif
        return true
    }

    func revealNotePassage(at anchor: ReaderNoteViewport.Anchor) -> Bool {
        guard restoreNoteViewport(anchor) else { return false }
        #if os(macOS)
        guard let layoutManager, let textContainer else { return false }
        let top = visibleRect.minY - textContainerOrigin.y
        let height = visibleRect.height
        #else
        let top = contentOffset.y + adjustedContentInset.top - textContainerInset.top
        let height = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
        #endif
        guard let lineTop = layoutManager.noteLineY(at: anchor, in: textContainer),
              let lineBottom = layoutManager.noteLineY(at: .init(offset: anchor.offset, lineFraction: 1),
                                                       in: textContainer) else { return false }
        return height > 0 && lineTop < top + height && lineBottom > top
    }
}
