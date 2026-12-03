import PDFKit

#if os(macOS)
private typealias AnnotationColor = NSColor
private typealias AnnotationPath = NSBezierPath
private typealias AnnotationFont = NSFont
#else
private typealias AnnotationColor = UIColor
private typealias AnnotationPath = UIBezierPath
private typealias AnnotationFont = UIFont
#endif

enum ReaderPDFAnnotations {
    static func annotation(for mark: ReaderPDFMark) -> PDFAnnotation? {
        guard mark.hasValidGeometry else { return nil }
        let subtype: PDFAnnotationSubtype = switch mark.kind {
        case .highlight: .highlight
        case .underline: .underline
        case .strikeOut: .strikeOut
        case .note: .text
        case .ink, .signature: .ink
        case .rectangle: .square
        case .ellipse: .circle
        case .arrow: .line
        case .textBox: .freeText
        }
        let annotation = PDFAnnotation(bounds: mark.bounds, forType: subtype, withProperties: nil)
        annotation.shouldPrint = true
        annotation.userName = "Synomancer"
        _ = annotation.setValue(mark.id, forAnnotationKey: .name)
        let strokeColor: AnnotationColor = switch mark.color {
        case .black: .black
        case .blue: .systemBlue
        case .red: .systemRed
        case .green: .systemGreen
        case nil: mark.kind == .highlight ? .yellow : .systemOrange
        }
        annotation.color = mark.kind == .highlight ? strokeColor.withAlphaComponent(0.55) : strokeColor

        switch mark.kind {
        case .note:
            annotation.contents = mark.contents
        case .textBox:
            annotation.contents = mark.contents
            let size = mark.fontSize ?? textSize(for: mark.contents, in: mark.bounds) ?? 8
            annotation.font = .systemFont(ofSize: size)
            annotation.fontColor = strokeColor
            annotation.color = .clear
        case .ink, .signature:
            annotation.border = border(width: mark.kind == .signature ? 1.8 : 2.2)
            for stroke in mark.paths ?? [] {
                let path = AnnotationPath()
                path.move(to: local(stroke[0], in: mark.bounds))
                for point in stroke.dropFirst() {
                    #if os(macOS)
                    path.line(to: local(point, in: mark.bounds))
                    #else
                    path.addLine(to: local(point, in: mark.bounds))
                    #endif
                }
                annotation.add(path)
            }
        case .rectangle, .ellipse:
            annotation.border = border(width: 2)
        case .arrow:
            guard let endpoints = mark.paths?.first else { return nil }
            annotation.border = border(width: 2)
            annotation.startPoint = local(endpoints[0], in: mark.bounds)
            annotation.endPoint = local(endpoints[1], in: mark.bounds)
            annotation.endLineStyle = .openArrow
        case .highlight, .underline, .strikeOut:
            break
        }
        return annotation
    }

    static func textSize(for text: String, in bounds: CGRect) -> CGFloat? {
        guard bounds.width > 10, bounds.height > 8 else { return nil }
        let usable = CGSize(width: bounds.width - 10, height: .greatestFiniteMagnitude)
        return stride(from: CGFloat(13), through: 8, by: -0.5).first { size in
            let rect = (text as NSString).boundingRect(with: usable,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: AnnotationFont.systemFont(ofSize: size)], context: nil)
            return rect.height.rounded(.up) + 8 <= bounds.height && rect.width <= usable.width
        }
    }

    private static func border(width: CGFloat) -> PDFBorder {
        let border = PDFBorder()
        border.style = .solid
        border.lineWidth = width
        return border
    }

    private static func local(_ point: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
    }
}

enum ReaderPDFStrokeGeometry {
    static func bounds(of paths: [[CGPoint]]) -> CGRect {
        paths.joined().reduce(CGRect.null) { bounds, point in
            bounds.union(CGRect(origin: point, size: .zero))
        }
    }

    static func sampled(_ points: [CGPoint], maximum: Int) -> [CGPoint] {
        guard maximum >= 2, points.count >= 2 else { return [] }
        guard points.count > maximum else { return points }
        return (0..<maximum).map { index in
            points[index * (points.count - 1) / (maximum - 1)]
        }
    }

    static func fit(_ paths: [[CGPoint]], inside target: CGRect) -> [[CGPoint]]? {
        let source = bounds(of: paths)
        guard !source.isNull, !target.isEmpty, max(source.width, source.height) > 0 else { return nil }
        let scale = min(target.width / max(source.width, 1), target.height / max(source.height, 1))
        guard scale.isFinite, scale > 0 else { return nil }
        return paths.map { stroke in
            stroke.map { point in
                CGPoint(x: target.midX + (point.x - source.midX) * scale,
                        y: target.midY + (point.y - source.midY) * scale)
            }
        }
    }
}
