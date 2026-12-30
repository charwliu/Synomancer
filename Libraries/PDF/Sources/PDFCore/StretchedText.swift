@_spi(Rendering) import GraphicsCore
import CoreGraphics
import Foundation

extension PDFPageRef {
    /// Flattened ink for tagged invisible text, in unrotated PDF coordinates.
    /// Ordinary text and artwork outside the cluster must keep their own selection.
    public func stretchedTextContours() throws -> [CGPath] {
        guard document.allowsCopying else { throw PDFUnsupported("copy denied") }
        guard document.catalog["StructTreeRoot"]?.value.dictionary != nil else { return [] }
        return try contentData().withUnsafeBytes { bytes in
            var lexer = Lexer(data: bytes)
            var operands = [Operand]()
            var transform = CGAffineTransform.identity
            var invisible = false
            var stack = [(CGAffineTransform, Bool)]()
            var depth = 0
            var cluster: Int?
            var sawText = false
            var path = PathBuffer2D()
            var glyphs = [CGPath]()
            var points = 250_000
            while let token = try lexer.next() {
                try Task.checkCancellation()
                guard case .op(let op) = token else {
                    guard operands.count < 4096 else { throw PDFUnsupported("contour operands") }
                    operands.append(token)
                    continue
                }
                defer { operands.removeAll(keepingCapacity: true) }
                switch op {
                case "BI": return [] // Never tokenize inline image payloads as page operators.
                case "q":
                    guard stack.count < 64 else { return [] }
                    stack.append((transform, invisible))
                case "Q":
                    guard let previous = stack.popLast() else { return [] }
                    (transform, invisible) = previous
                case "cm":
                    guard operands.count == 6 else { return [] }
                    let v = try operands.map { try $0.scalar() }
                    transform = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
                        .concatenating(transform)
                case "Tr": invisible = try operands.last?.scalar() == 3
                case "BMC", "BDC":
                    depth += 1
                    if op == "BDC", cluster == nil, case .properties(let props) = operands.last,
                       case .value(let id) = props["MCID"], Int(exactly: id) != nil { cluster = depth }
                case "EMC":
                    guard depth > 0 else { return [] }
                    if depth == cluster { cluster = nil; sawText = false; path = PathBuffer2D() }
                    depth -= 1
                case "Tj", "TJ":
                    if depth == cluster { sawText = invisible }
                case "m", "l":
                    guard sawText, depth == cluster else { continue }
                    guard points > 0, operands.count == 2 else { return [] }
                    points -= 1
                    let point = try CGPoint(x: operands[0].scalar(), y: operands[1].scalar()).applying(transform)
                    guard abs(point.x) < 1e7, abs(point.y) < 1e7 else { return [] }
                    if op == "m" { path.move(to: point) }
                    else if !path.isEmpty { path.addLine(to: point) }
                case "h": if !path.isEmpty { path.closeSubpath() }
                case "f":
                    if sawText, depth == cluster, !path.isEmpty { glyphs.append(try PDFGeometry.path(path.elements)) }
                    sawText = false
                    path = PathBuffer2D()
                case "n": path = PathBuffer2D()
                default: break
                }
            }
            return depth == 0 && stack.isEmpty ? glyphs : []
        }
    }
}
