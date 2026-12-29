import Foundation

extension PDFEdit {
    /// Nil requires a new page layout. A nil slot denotes an insertion.
    @_spi(PDFRendering) public var annotationDamage: (page: Int, slot: Int?)? {
        switch action {
        case .rotate, .setText, .setChecked, .setChoice:
            // Calculated form fields can update widgets on other pages.
            return nil
        case .retarget(let index, _), .reshapeLink(let index, _, _), .comment(let index, _),
             .reply(let index, _, _), .review(let index, _, _), .move(let index, _), .remove(let index):
            return (page, index)
        case .markup, .ink, .square, .ellipse, .line, .polyline, .note, .vectorStamp,
             .imageStamp, .styledText, .freeText, .link, .namedLink, .actionLink:
            return (page, nil)
        }
    }
}
