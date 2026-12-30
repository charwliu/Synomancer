import Foundation

/// The keyed dictionary is also readable from legacy PDFKit archives. A
/// separate, isolated page carries editable geometry and Form resources that
/// cannot be represented by the dictionary alone.
enum AnnotationCoding {
    private static let snapshot = "PDFCoreAnnotationPage"
    private static let dictionary = "PDFAnnotDictionary"
    private static let keys: [PDFAnnotationKey] = [
        .subtype, .rect, .name, .contents, .textLabel, .date, .flags, .color,
        .border, .interiorColor, .iconName, .open, .defaultAppearance, .quadding,
        .linePoints, .lineEndingStyles, .quadPoints
    ]

    static func encode(_ item: PDFAnnotation, with coder: NSCoder) {
        guard coder.allowsKeyedCoding, item.attachedPage?.document?.allowsCopying != false,
              item.attachedPage?.document?.isEncrypted != true, let mark = item.copy() as? PDFAnnotation,
              mark !== item, !mark.bounds.isEmpty, !mark.bounds.isInfinite else {
            coder.failWithError(CocoaError(.coderInvalidValue))
            return
        }
        let page = PDFPage()
        let box = mark.bounds.union(mark.popup?.bounds ?? .null).insetBy(dx: -8, dy: -8)
        page.setBounds(box, for: .mediaBox)
        page.addAnnotation(mark)
        guard mark.page === page, let bytes = page.dataRepresentation else {
            coder.failWithError(CocoaError(.coderInvalidValue))
            return
        }
        let fields = NSMutableDictionary()
        for key in keys {
            if let value = item.value(forAnnotationKey: key) { fields[key.rawValue] = value }
        }
        coder.encode(fields, forKey: dictionary)
        coder.encode(bytes as NSData, forKey: snapshot)
        coder.encode(true, forKey: "PDFAnnotBaseSaveAppearance")
        coder.encode(true, forKey: "PDFAnnotBaseExport")
    }

    static func decode(_ coder: NSCoder) -> (annotation: PDFAnnotation, identifier: String?)? {
        guard coder.allowsKeyedCoding, coder.containsValue(forKey: dictionary) else { return nil }
        let classes: [AnyClass] = [NSDictionary.self, NSArray.self, NSString.self, NSNumber.self,
                                   NSValue.self, NSDate.self, PDFAnnotationColor.self, PDFBorder.self]
        guard let fields = coder.decodeObject(of: classes, forKey: dictionary) as? [String: Any],
              let subtype = fields["/Subtype"] as? String, subtype.hasPrefix("/"),
              let rect = fields["/Rect"] as? CGRect, !rect.isEmpty, !rect.isInfinite else { return nil }
        let identifier = fields["/NM"] as? String
        if coder.containsValue(forKey: snapshot) {
            guard let bytes = coder.decodeObject(of: NSData.self, forKey: snapshot) as Data?,
                  let document = PDFDocument(data: bytes), document.pageCount == 1,
                  !document.isEncrypted, document.allowsCopying,
                  let page = document.page(at: 0),
                  let mark = page.annotations.first, mark.type == String(subtype.dropFirst()),
                  page.annotations.count == (mark.popup == nil ? 1 : 2),
                  let detached = mark.copy() as? PDFAnnotation else { return nil }
            return (detached, identifier)
        }
        // Do not synthesize a different annotation from an unknown archive.
        guard ["/Square", "/Circle", "/Text", "/Line", "/FreeText", "/Highlight",
               "/Underline", "/StrikeOut", "/Squiggly", "/Redact", "/Stamp"].contains(subtype) else { return nil }
        let item = PDFAnnotation(bounds: rect, forType: .init(rawValue: subtype), withProperties: fields)
        return (item, identifier)
    }
}
