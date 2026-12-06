import CoreGraphics
import Foundation

/// Resolves and positions SVG marker definitions without converting them into reading targets.
struct ReaderEPUBSVGMarkers {
    typealias Scope = ReaderEPUBSVGResources.Scope
    typealias Element = ReaderEPUBChapter.Element
    static let properties = ["marker-start", "marker-mid", "marker-end"]

    static func presentationAttributes(_ attributes: [String: String]) -> [String: String] {
        guard let marker = attributes["marker"] else { return attributes }
        var resolved = attributes
        for property in properties where resolved[property] == nil { resolved[property] = marker }
        return resolved
    }

    struct Definition {
        let reference: ReaderEPUBReference
        let scope: Scope
        let element: Element
        let style: [String: String]

        func size(in viewport: CGSize) -> CGSize? {
            let width = ReaderEPUBFixedPage.length(style["markerWidth"] ?? style["markerwidth"] ?? "3", relative: viewport.width)
            let height = ReaderEPUBFixedPage.length(style["markerHeight"] ?? style["markerheight"] ?? "3", relative: viewport.height)
            guard let width, let height, width > 0, height > 0 else { return nil }
            return CGSize(width: width, height: height)
        }

        func origin(in box: CGRect) -> CGPoint? {
            func coordinate(_ value: String, origin: CGFloat, extent: CGFloat, start: String, end: String) -> CGFloat? {
                switch value {
                case start: return origin
                case "center": return origin + extent / 2
                case end: return origin + extent
                default:
                    return ReaderEPUBFixedPage.length(value, relative: extent).map {
                        $0 + (value.hasSuffix("%") ? origin : 0)
                    }
                }
            }
            guard let x = coordinate(style["refX"] ?? style["refx"] ?? "0", origin: box.minX, extent: box.width,
                                     start: "left", end: "right"),
                  let y = coordinate(style["refY"] ?? style["refy"] ?? "0", origin: box.minY, extent: box.height,
                                     start: "top", end: "bottom") else { return nil }
            return CGPoint(x: x, y: y)
        }

        func transform(for vertex: Vertex, strokeWidth: CGFloat, into host: CGAffineTransform,
                       nonScalingStroke: Bool) -> CGAffineTransform? {
            let units = style["markerUnits"] ?? style["markerunits"] ?? "strokeWidth"
            let scale: CGFloat
            switch units {
            case "strokeWidth": scale = strokeWidth
            case "userSpaceOnUse": scale = 1
            default: return nil
            }
            let orientation = style["orient"] ?? "0"
            let angle: CGFloat
            switch orientation {
            case "auto": angle = vertex.angle
            case "auto-start-reverse": angle = vertex.angle + (vertex.property == "marker-start" ? .pi : 0)
            default:
                guard let fixed = ReaderEPUBFixedPage.transformAngle(orientation[...]) else { return nil }
                angle = fixed
            }
            guard scale > 0 else { return nil }
            if nonScalingStroke, units == "strokeWidth" {
                let origin = vertex.point.applying(host)
                let heading = atan2(host.b * cos(angle) + host.d * sin(angle),
                                    host.a * cos(angle) + host.c * sin(angle))
                let handedness: CGFloat = host.a * host.d - host.b * host.c < 0 ? -1 : 1
                return CGAffineTransform(translationX: origin.x, y: origin.y)
                    .rotated(by: heading).scaledBy(x: scale, y: scale * handedness)
            }
            return CGAffineTransform(translationX: vertex.point.x, y: vertex.point.y)
                .rotated(by: angle).scaledBy(x: scale, y: scale).concatenating(host)
        }
    }

    let page: Scope
    let resources: ReaderEPUBSVGResources?

    func definition(for value: String?) -> Definition? {
        guard let value, let address = ReaderEPUBCSS.address(in: value[...]),
              address.rest.allSatisfy(\.isWhitespace),
              let reference = ReaderEPUBReference(href: address.url, from: page.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let scope: Scope
        if reference.path == page.chapter.reference.path { scope = page }
        else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            scope = document.scope
        }
        guard let element = scope.chapter.element(withFragment: fragment),
              element.name == "marker", element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
        return Definition(reference: reference, scope: scope, element: element, style: scope.properties(of: element))
    }

    struct Vertex {
        let point: CGPoint
        let angle: CGFloat
        let property: String
    }

    /// Records authored vertices while a path is parsed. Core Graphics can subdivide arcs into
    /// several cubic curves, but those artificial knots never receive markers.
    final class Path {
        private struct Segment {
            let end: CGPoint
            let outgoing: CGFloat?
            let incoming: CGFloat?
        }
        private struct Subpath {
            let start: CGPoint
            var segments: [Segment] = []
            var closed = false
        }
        private var subpaths: [Subpath] = []
        private var current: CGPoint { subpaths.last!.segments.last?.end ?? subpaths.last!.start }

        func move(to point: CGPoint) { subpaths.append(Subpath(start: point)) }

        func append(to end: CGPoint, outgoing: CGFloat?, incoming: CGFloat?) {
            if let last = subpaths.last, last.closed { move(to: last.start) }
            subpaths[subpaths.count - 1].segments.append(Segment(end: end, outgoing: outgoing, incoming: incoming))
        }

        func line(to end: CGPoint) {
            let direction = Self.direction(from: current, to: end)
            append(to: end, outgoing: direction, incoming: direction)
        }

        func curve(to end: CGPoint, controls: [CGPoint]) {
            let start = current
            let outgoing = (controls + [end]).lazy.compactMap { Self.direction(from: start, to: $0) }.first
            let incoming = (Array(controls.reversed()) + [start]).lazy.compactMap { Self.direction(from: $0, to: end) }.first
            append(to: end, outgoing: outgoing, incoming: incoming)
        }

        func close() {
            guard let last = subpaths.last, !last.closed else { return }
            line(to: last.start)
            subpaths[subpaths.count - 1].closed = true
        }

        func ellipse(_ box: CGRect) {
            guard !box.isEmpty else { return }
            let first = CGPoint(x: box.maxX, y: box.midY)
            move(to: first)
            append(to: CGPoint(x: box.midX, y: box.maxY), outgoing: .pi / 2, incoming: .pi)
            append(to: CGPoint(x: box.minX, y: box.midY), outgoing: .pi, incoming: -.pi / 2)
            append(to: CGPoint(x: box.midX, y: box.minY), outgoing: -.pi / 2, incoming: 0)
            append(to: first, outgoing: 0, incoming: .pi / 2)
            subpaths[subpaths.count - 1].closed = true
        }

        func rectangle(_ box: CGRect, rx: CGFloat, ry: CGFloat) {
            guard !box.isEmpty else { return }
            if rx == 0 || ry == 0 {
                move(to: box.origin)
                line(to: CGPoint(x: box.maxX, y: box.minY))
                line(to: CGPoint(x: box.maxX, y: box.maxY))
                line(to: CGPoint(x: box.minX, y: box.maxY))
                close()
                return
            }
            let first = CGPoint(x: box.minX + rx, y: box.minY)
            move(to: first)
            line(to: CGPoint(x: box.maxX - rx, y: box.minY))
            append(to: CGPoint(x: box.maxX, y: box.minY + ry), outgoing: 0, incoming: .pi / 2)
            line(to: CGPoint(x: box.maxX, y: box.maxY - ry))
            append(to: CGPoint(x: box.maxX - rx, y: box.maxY), outgoing: .pi / 2, incoming: .pi)
            line(to: CGPoint(x: box.minX + rx, y: box.maxY))
            append(to: CGPoint(x: box.minX, y: box.maxY - ry), outgoing: .pi, incoming: -.pi / 2)
            line(to: CGPoint(x: box.minX, y: box.minY + ry))
            append(to: first, outgoing: -.pi / 2, incoming: 0)
            subpaths[subpaths.count - 1].closed = true
        }

        private static func direction(from start: CGPoint, to end: CGPoint) -> CGFloat? {
            start == end ? nil : atan2(end.y - start.y, end.x - start.x)
        }

        func vertices() -> [Vertex] {
            var points: [(CGPoint, CGFloat)] = []
            for subpath in subpaths {
                let segments = subpath.segments
                var following = Array<CGFloat?>(repeating: nil, count: segments.count)
                var next: CGFloat?
                for index in segments.indices.reversed() {
                    following[index] = next
                    next = segments[index].outgoing ?? next
                }
                let initial = next
                let final = segments.reversed().lazy.compactMap(\.incoming).first
                var preceding: CGFloat?
                var incoming = subpath.closed ? final : nil
                var point = subpath.start
                func angle(_ incoming: CGFloat?, _ outgoing: CGFloat?) -> CGFloat {
                    guard let incoming, let outgoing else { return incoming ?? outgoing ?? 0 }
                    let change = outgoing - incoming
                    return incoming + atan2(sin(change), cos(change)) / 2
                }
                for (index, segment) in segments.enumerated() {
                    let outgoing = segment.outgoing ?? preceding ?? following[index]
                    points.append((point, angle(incoming, outgoing)))
                    preceding = segment.incoming ?? preceding
                    incoming = segment.incoming ?? following[index] ?? preceding
                    point = segment.end
                }
                points.append((point, angle(incoming, subpath.closed ? initial : nil)))
            }
            return points.enumerated().flatMap { index, value -> [Vertex] in
                if points.count == 1 {
                    return ["marker-start", "marker-end"].map { Vertex(point: value.0, angle: value.1, property: $0) }
                }
                let property = index == 0 ? "marker-start" : index == points.count - 1 ? "marker-end" : "marker-mid"
                return [Vertex(point: value.0, angle: value.1, property: property)]
            }
        }
    }
}
