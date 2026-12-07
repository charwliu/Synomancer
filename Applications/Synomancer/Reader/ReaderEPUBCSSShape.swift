import CoreGraphics
import Foundation

struct ReaderEPUBClipCoordinates {
    let pageViewport: CGSize
    let em: CGFloat
    let rightToLeft: Bool

    func length(_ value: ReaderEPUBCSSMeasurement, relative: CGFloat) -> CGFloat {
        value.resolve(relative: relative, em: em, viewport: pageViewport)
    }

    func position(_ anchor: ReaderEPUBMaskImage.Position.Anchor, relative: CGFloat) -> CGFloat {
        anchor.offset(freeSpace: relative, em: em, viewport: pageViewport, rightToLeft: rightToLeft)
    }

    func position(_ position: ReaderEPUBMaskImage.Position, in box: CGSize) -> CGPoint {
        CGPoint(x: self.position(position.x, relative: box.width),
                y: self.position(position.y, relative: box.height))
    }
}

/// A CSS shape() path resolved in the local space of its reference box.
struct ReaderEPUBCSSShape {
    private enum Origin: String {
        case start, end, origin
    }

    private enum Point {
        case position(ReaderEPUBMaskImage.Position)
        case offset(ReaderEPUBCSSMeasurement, ReaderEPUBCSSMeasurement, Origin)

        init?(_ tokens: [String], relative: Bool, control: Bool = false) {
            if !relative, let position = ReaderEPUBMaskImage.Position.parse(tokens.joined(separator: " "), forBasicShape: true) {
                self = .position(position)
                return
            }
            guard tokens.count == 2 || (control && tokens.count == 4 && tokens[2] == "from"),
                  let x = ReaderEPUBCSSMeasurement(tokens[0], allowsViewportUnits: true),
                  let y = ReaderEPUBCSSMeasurement(tokens[1], allowsViewportUnits: true),
                  let origin = tokens.count == 4 ? Origin(rawValue: tokens[3]) : .start else { return nil }
            self = .offset(x, y, origin)
        }

        func resolve(in box: CGSize, coordinates: ReaderEPUBClipCoordinates, start: CGPoint, end: CGPoint = .zero) -> CGPoint {
            switch self {
            case .position(let position):
                return coordinates.position(position, in: box)
            case let .offset(x, y, origin):
                let reference: CGPoint = switch origin {
                case .start: start
                case .end: end
                case .origin: .zero
                }
                return CGPoint(x: reference.x + coordinates.length(x, relative: box.width),
                               y: reference.y + coordinates.length(y, relative: box.height))
            }
        }
    }

    private struct Arc {
        let horizontal: ReaderEPUBCSSMeasurement
        let vertical: ReaderEPUBCSSMeasurement?
        let rotation: ReaderEPUBCSSMeasurement?
        let sweep: Bool
        let large: Bool

        static let keywords: Set<String> = ["of", "rotate", "cw", "ccw", "large", "small"]

        init?(_ tokens: ArraySlice<String>) {
            var radii: [ReaderEPUBCSSMeasurement]?
            var rotation: ReaderEPUBCSSMeasurement?
            var sweep: Bool?
            var large: Bool?
            var remaining = tokens
            while let item = remaining.popFirst() {
                switch item {
                case "of":
                    guard radii == nil, let first = remaining.popFirst(),
                          let radius = ReaderEPUBCSSMeasurement(first, allowsViewportUnits: true) else { return nil }
                    radii = [radius]
                    if let next = remaining.first, let second = ReaderEPUBCSSMeasurement(next, allowsViewportUnits: true) {
                        radii?.append(second)
                        remaining = remaining.dropFirst()
                    }
                case "rotate":
                    guard rotation == nil, let angle = remaining.popFirst(),
                          let value = ReaderEPUBCSSMeasurement(angle, dimension: .angle, allowsViewportUnits: true) else { return nil }
                    rotation = value
                case "cw", "ccw":
                    guard sweep == nil else { return nil }
                    sweep = item == "cw"
                case "large", "small":
                    guard large == nil else { return nil }
                    large = item == "large"
                default: return nil
                }
            }
            guard let radii else { return nil }
            horizontal = radii[0]
            vertical = radii.count == 2 ? radii[1] : nil
            self.rotation = rotation
            self.sweep = sweep ?? false
            self.large = large ?? false
        }

        func radii(in box: CGSize, coordinates: ReaderEPUBClipCoordinates) -> CGSize {
            guard let vertical else {
                let radius = coordinates.length(horizontal, relative: hypot(box.width, box.height) / sqrt(2))
                return CGSize(width: radius, height: radius)
            }
            return CGSize(width: coordinates.length(horizontal, relative: box.width),
                          height: coordinates.length(vertical, relative: box.height))
        }
    }

    private enum Command {
        case move(Point)
        case line(Point)
        case axis(ReaderEPUBMaskImage.Position.Anchor, horizontal: Bool, relative: Bool)
        case curve(Point, Point, Point?)
        case smooth(Point, Point?)
        case arc(Point, Arc)
        case close

        init?(_ part: Substring) {
            let sections = ReaderEPUBCSS.components(part, separatedBy: "/")
            let tokens = ReaderEPUBCSS.words(in: sections[0]).map { $0.lowercased() }
            if tokens == ["close"], sections.count == 1 {
                self = .close
                return
            }
            guard tokens.count >= 3, tokens[1] == "to" || tokens[1] == "by" else { return nil }
            let relative = tokens[1] == "by"
            let coordinate = tokens.dropFirst(2)
            if tokens[0] == "curve" || tokens[0] == "smooth" {
                let with = coordinate.firstIndex(of: "with") ?? coordinate.endIndex
                guard let end = Point(Array(coordinate[..<with]), relative: relative) else { return nil }
                if with == coordinate.endIndex {
                    guard tokens[0] == "smooth", sections.count == 1 else { return nil }
                    self = .smooth(end, nil)
                    return
                }
                guard let control = Point(Array(coordinate[(with + 1)...]), relative: relative, control: true) else { return nil }
                if tokens[0] == "smooth" {
                    guard sections.count == 1 else { return nil }
                    self = .smooth(end, control)
                } else if sections.count == 1 {
                    self = .curve(end, control, nil)
                } else {
                    guard sections.count == 2,
                          let second = Point(ReaderEPUBCSS.words(in: sections[1]).map { $0.lowercased() },
                                             relative: relative, control: true) else { return nil }
                    self = .curve(end, control, second)
                }
                return
            }

            guard sections.count == 1 else { return nil }
            switch tokens[0] {
            case "move", "line":
                guard let point = Point(Array(coordinate), relative: relative) else { return nil }
                self = tokens[0] == "move" ? .move(point) : .line(point)
            case "hline", "vline":
                guard coordinate.count == 1, let token = coordinate.first else { return nil }
                let horizontal = tokens[0] == "hline"
                let anchor: ReaderEPUBMaskImage.Position.Anchor?
                if let length = ReaderEPUBCSSMeasurement(token, allowsViewportUnits: true) {
                    anchor = .init(edge: 0, length: length)
                } else if !relative, !token.hasPrefix("inline-"), !token.hasPrefix("block-") {
                    anchor = ReaderEPUBMaskImage.Position.anchor(token, axis: horizontal ? .x : .y, logical: true)
                } else { anchor = nil }
                guard let anchor else { return nil }
                self = .axis(anchor, horizontal: horizontal, relative: relative)
            case "arc":
                guard let boundary = coordinate.firstIndex(where: Arc.keywords.contains),
                      let end = Point(Array(coordinate[..<boundary]), relative: relative),
                      let arc = Arc(coordinate[boundary...]) else { return nil }
                self = .arc(end, arc)
            default: return nil
            }
        }
    }

    private enum Control {
        case quadratic(CGPoint)
        case cubic(CGPoint)
    }

    private let start: Point
    private let commands: [Command]
    private let fillRule: CGPathFillRule

    init?(_ arguments: Substring) {
        let pieces = ReaderEPUBCSS.components(arguments, separatedBy: ",")
        guard (2...513).contains(pieces.count) else { return nil }
        var header = ReaderEPUBCSS.words(in: pieces[0]).map { $0.lowercased() }[...]
        let rule: CGPathFillRule = header.first == "evenodd" ? .evenOdd : .winding
        if header.first == "nonzero" || header.first == "evenodd" { header = header.dropFirst() }
        guard header.popFirst() == "from", let start = Point(Array(header), relative: false) else { return nil }
        var commands: [Command] = []
        for part in pieces.dropFirst() {
            guard let command = Command(part) else { return nil }
            commands.append(command)
        }
        self.start = start
        self.commands = commands
        fillRule = rule
    }

    func path(in box: CGRect, coordinates: ReaderEPUBClipCoordinates) -> CGPath {
        let path = CGMutablePath()
        var current = start.resolve(in: box.size, coordinates: coordinates, start: .zero)
        var subpathStart = current
        var previous: Control?
        path.move(to: current)
        for command in commands {
            let start = current
            let control = previous
            previous = nil
            func resolve(_ point: Point, end: CGPoint = .zero) -> CGPoint {
                point.resolve(in: box.size, coordinates: coordinates, start: start, end: end)
            }
            func reflect(_ point: CGPoint) -> CGPoint {
                CGPoint(x: 2 * start.x - point.x, y: 2 * start.y - point.y)
            }
            switch command {
            case .move(let point):
                current = resolve(point)
                subpathStart = current
                path.move(to: current)
            case .line(let point):
                current = resolve(point)
                path.addLine(to: current)
            case let .axis(anchor, horizontal, relative):
                if horizontal { current.x = (relative ? start.x : 0) + coordinates.position(anchor, relative: box.width) }
                else { current.y = (relative ? start.y : 0) + coordinates.position(anchor, relative: box.height) }
                path.addLine(to: current)
            case let .curve(end, first, second):
                current = resolve(end)
                let first = resolve(first, end: current)
                if let second {
                    let second = resolve(second, end: current)
                    path.addCurve(to: current, control1: first, control2: second)
                    previous = .cubic(second)
                } else {
                    path.addQuadCurve(to: current, control: first)
                    previous = .quadratic(first)
                }
            case let .smooth(end, second):
                current = resolve(end)
                if let second {
                    let first = if case .cubic(let point) = control { reflect(point) } else { start }
                    let second = resolve(second, end: current)
                    path.addCurve(to: current, control1: first, control2: second)
                    previous = .cubic(second)
                } else {
                    let first = if case .quadratic(let point) = control { reflect(point) } else { start }
                    path.addQuadCurve(to: current, control: first)
                    previous = .quadratic(first)
                }
            case let .arc(end, arc):
                current = resolve(end)
                let rotation = arc.rotation?.resolve(relative: 0, em: coordinates.em, viewport: coordinates.pageViewport) ?? 0
                guard ReaderEPUBFixedPage.appendArc(to: path, from: start, end: current, radii: arc.radii(in: box.size, coordinates: coordinates),
                    rotation: rotation, large: arc.large, sweep: arc.sweep) else {
                    return CGMutablePath()
                }
            case .close:
                path.closeSubpath()
                current = subpathStart
            }
        }
        return ReaderEPUBSVGClips.map(path.normalized(using: fillRule),
                                      through: CGAffineTransform(translationX: box.minX, y: box.minY))
    }
}
