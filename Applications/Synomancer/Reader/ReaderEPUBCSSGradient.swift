import CoreGraphics
import Foundation

/// A generated CSS image. Its gradient box is the tile allocated by CSS image sizing.
struct ReaderEPUBCSSGradient {
    private enum Kind: String {
        case linear = "linear-gradient", radial = "radial-gradient", conic = "conic-gradient"
    }

    private enum Extent: String {
        case closestSide = "closest-side", farthestSide = "farthest-side"
        case closestCorner = "closest-corner", farthestCorner = "farthest-corner"
    }

    private enum RadialSize {
        case extent(Extent), circle(String), ellipse(String, String)
    }

    private enum Shape {
        case linear(angle: CGFloat)
        case corner(x: CGFloat, y: CGFloat)
        case radial(RadialSize, circle: Bool, center: ReaderEPUBMaskImage.Position)
        case conic(angle: CGFloat, center: ReaderEPUBMaskImage.Position)
    }

    private enum Offset {
        case fraction(Double), length(String)

        init?(_ token: String, angular: Bool) {
            if token.hasSuffix("%"), let percent = Double(token.dropLast()), percent.isFinite, abs(percent) <= 1e8 {
                self = .fraction(percent / 100)
            } else if angular, let angle = ReaderEPUBCSSGradient.angle(token) {
                self = .fraction(Double(angle) / (2 * .pi))
            } else if !angular, ReaderEPUBMaskImage.isLength(token) {
                self = .length(token)
            } else { return nil }
        }

        func position(distance: CGFloat, em: CGFloat) -> Double {
            switch self {
            case .fraction(let fraction): fraction
            case .length(let token): Double((ReaderEPUBFixedPage.length(token, em: em) ?? 0) / distance)
            }
        }
    }

    private enum StopColor {
        case current, value(CGColor)
    }

    private struct Stop {
        let color: StopColor
        let position: Offset?
        var hint: Offset?
    }

    private let shape: Shape
    private let repeats: Bool
    private let linearRGB: Bool
    private let stops: [Stop]

    /// Returns the first gradient function and the remaining shorthand tokens.
    static func function(in input: Substring) -> (gradient: Self, rest: Substring)? {
        let text = input.drop(while: \.isWhitespace)
        guard let open = text.firstIndex(of: "(") else { return nil }
        let name = text[..<open].lowercased()
        let repeats = name.hasPrefix("repeating-")
        guard let kind = Kind(rawValue: repeats ? String(name.dropFirst("repeating-".count)) : name) else { return nil }
        let start = text.index(after: open)
        var depth = 1
        for index in text[start...].indices {
            if text[index] == "(" { depth += 1 }
            if text[index] == ")" { depth -= 1 }
            if depth == 0 {
                guard let gradient = parse(kind, repeats: repeats, body: text[start..<index]) else { return nil }
                return (gradient, text[text.index(after: index)...])
            }
        }
        return nil
    }

    private static func parse(_ kind: Kind, repeats: Bool, body: Substring) -> Self? {
        var parts = ReaderEPUBCSS.components(body, separatedBy: ",")
        guard (2...1025).contains(parts.count) else { return nil }
        let initial = ReaderEPUBCSS.words(in: parts[0]).map { $0.lowercased() }
        let hasPrelude = initial.first.flatMap(color) == nil
        var prelude = hasPrelude ? initial : []
        var linearRGB = false
        if let space = prelude.firstIndex(of: "in") {
            guard space + 1 < prelude.count, ["srgb", "srgb-linear"].contains(prelude[space + 1]) else { return nil }
            linearRGB = prelude[space + 1] == "srgb-linear"
            prelude.removeSubrange(space...space + 1)
        }
        guard let shape = shape(kind, prelude) else { return nil }
        if hasPrelude { parts.removeFirst() }
        var stops: [Stop] = []
        for part in parts {
            let tokens = ReaderEPUBCSS.words(in: part).map(String.init)
            guard let first = tokens.first else { return nil }
            if let color = color(first) {
                let positions = tokens.dropFirst().compactMap { Offset($0, angular: kind == .conic) }
                guard positions.count <= 2, positions.count == tokens.count - 1 else { return nil }
                stops.append(Stop(color: color, position: positions.first))
                if positions.count == 2 { stops.append(Stop(color: color, position: positions[1])) }
            } else {
                guard tokens.count == 1, let hint = Offset(first, angular: kind == .conic),
                      let last = stops.indices.last, stops[last].hint == nil else { return nil }
                stops[last].hint = hint
            }
        }
        guard stops.count >= 2, stops.last?.hint == nil else { return nil }
        return Self(shape: shape, repeats: repeats, linearRGB: linearRGB, stops: stops)
    }

    private static func shape(_ kind: Kind, _ tokens: [String]) -> Shape? {
        switch kind {
        case .linear:
            if tokens.isEmpty { return .linear(angle: .pi) }
            if tokens.count == 1, let angle = angle(tokens[0]) { return .linear(angle: angle) }
            guard (2...3).contains(tokens.count), tokens[0] == "to" else { return nil }
            let x = tokens.contains("left") ? -1.0 : tokens.contains("right") ? 1.0 : 0.0
            let y = tokens.contains("top") ? -1.0 : tokens.contains("bottom") ? 1.0 : 0.0
            guard (x == 0 ? 0 : 1) + (y == 0 ? 0 : 1) == tokens.count - 1 else { return nil }
            return .corner(x: x, y: y)
        case .radial, .conic:
            let at = tokens.firstIndex(of: "at") ?? tokens.endIndex
            let head = Array(tokens[..<at])
            let position = at == tokens.endIndex ? "center" : tokens.dropFirst(at + 1).joined(separator: " ")
            guard let center = ReaderEPUBMaskImage.Position.parse(position) else { return nil }
            if kind == .conic {
                if head.isEmpty { return .conic(angle: 0, center: center) }
                guard head.count == 2, head[0] == "from", let from = angle(head[1]) else { return nil }
                return .conic(angle: from, center: center)
            }
            let shapes = head.filter { $0 == "circle" || $0 == "ellipse" }
            guard shapes.count <= 1 else { return nil }
            let sizes = head.filter { $0 != "circle" && $0 != "ellipse" }
            if sizes.isEmpty { return .radial(.extent(.farthestCorner), circle: shapes.first == "circle", center: center) }
            if sizes.count == 1, let extent = Extent(rawValue: sizes[0]) {
                return .radial(.extent(extent), circle: shapes.first == "circle", center: center)
            }
            guard sizes.allSatisfy({ ReaderEPUBMaskImage.isLength($0, negative: false) }) else { return nil }
            if sizes.count == 1, shapes.first != "ellipse", !sizes[0].hasSuffix("%") {
                return .radial(.circle(sizes[0]), circle: true, center: center)
            }
            if sizes.count == 2, shapes.first != "circle" {
                return .radial(.ellipse(sizes[0], sizes[1]), circle: false, center: center)
            }
            return nil
        }
    }

    private static func angle(_ token: String) -> CGFloat? {
        if Double(token) == 0 { return 0 }
        for (unit, factor) in [("grad", 0.9), ("deg", 1.0), ("rad", 180 / Double.pi), ("turn", 360.0)]
            where token.lowercased().hasSuffix(unit) {
            guard let value = Double(token.dropLast(unit.count)), value.isFinite, abs(value) <= 1e8 else { return nil }
            return value * factor * .pi / 180
        }
        return nil
    }

    private static func color(_ source: String) -> StopColor? {
        let token = source.lowercased()
        if token == "currentcolor" { return .current }
        if let color = ReaderEPUBFixedPage.color(token) { return .value(color) }
        guard let open = token.firstIndex(of: "("), token.hasSuffix(")") else { return nil }
        let name = token[..<open]
        let args = token[token.index(after: open)..<token.index(before: token.endIndex)]
            .split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "/" })
        guard (3...4).contains(args.count) else { return nil }
        func value(_ input: Substring, scale: Double) -> Double? {
            let percent = input.hasSuffix("%")
            guard let number = Double(percent ? input.dropLast() : input), number.isFinite else { return nil }
            return min(1, max(0, number / (percent ? 100 : scale)))
        }
        guard let alpha = args.count == 4 ? value(args[3], scale: 1) : 1 else { return nil }
        if ["rgb", "rgba"].contains(name) {
            guard let r = value(args[0], scale: 255), let g = value(args[1], scale: 255),
                  let b = value(args[2], scale: 255) else { return nil }
            return .value(CGColor(srgbRed: r, green: g, blue: b, alpha: alpha))
        }
        if ["hsl", "hsla"].contains(name) {
            let hue = angle(String(args[0])).map { Double($0) / (2 * .pi) } ?? Double(args[0]).map { $0 / 360 }
            guard let hue, hue.isFinite, args[1].hasSuffix("%"), args[2].hasSuffix("%"),
                  let saturation = value(args[1], scale: 1), let lightness = value(args[2], scale: 1) else { return nil }
            let hueTurns = hue - floor(hue)
            let amplitude = saturation * min(lightness, 1 - lightness)
            func channel(_ offset: Double) -> Double {
                let k = (offset + hueTurns * 12).truncatingRemainder(dividingBy: 12)
                return lightness - amplitude * max(-1, min(k - 3, 9 - k, 1))
            }
            return .value(CGColor(srgbRed: channel(0), green: channel(8), blue: channel(4), alpha: alpha))
        }
        return nil
    }

    static func resolvedColor(_ source: String?) -> CGColor? {
        guard let source, case .value(let color) = color(source.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return color
    }

    private final class Ramp {
        struct Point {
            var position: Double
            let premultiplied: SIMD4<Double>
            var exponent = 1.0
        }

        let points: [Point]
        let repeats: Bool
        let period: Double

        init(points: [Point], repeats: Bool) {
            self.points = points
            self.repeats = repeats
            period = points.last!.position - points.first!.position
        }

        var average: SIMD4<Double> {
            var total = SIMD4<Double>.zero
            for (a, b) in zip(points, points.dropFirst()) {
                let weight = period > 0 ? (b.position - a.position) / period : 1 / Double(points.count - 1)
                total += (a.premultiplied + b.premultiplied) * (weight / 2)
            }
            return total
        }

        func sample(at position: Double) -> SIMD4<Double> {
            let start = points[0].position
            var position = position
            if repeats, period > 0 {
                let phase = (position - start).truncatingRemainder(dividingBy: period)
                position = start + (phase < 0 ? phase + period : phase)
            }
            var low = 0
            var high = points.count
            while low < high {
                let index = low + (high - low) / 2
                if points[index].position <= position { low = index + 1 } else { high = index }
            }
            guard low > 0, low < points.count else {
                return low == 0 ? points[0].premultiplied : points[points.count - 1].premultiplied
            }
            let a = points[low - 1]
            let b = points[low]
            var t = (position - a.position) / (b.position - a.position)
            if a.exponent == 0 { t = 1 }
            else if a.exponent.isInfinite { t = 0 }
            else if a.exponent != 1 { t = pow(t, a.exponent) }
            return a.premultiplied + (b.premultiplied - a.premultiplied) * t
        }

        // Core Graphics takes unassociated color components for a shading function.
        static func unassociated(_ color: SIMD4<Double>) -> [CGFloat] {
            let alpha = min(1, max(0, color.w))
            guard alpha > 0 else { return [0, 0, 0, 0] }
            return [min(1, max(0, color.x / alpha)), min(1, max(0, color.y / alpha)),
                    min(1, max(0, color.z / alpha)), alpha]
        }
    }

    private final class ShadingFunction {
        let ramp: Ramp
        let extent: Double

        init(ramp: Ramp, extent: Double) {
            self.ramp = ramp
            self.extent = extent
        }

        func make() -> CGFunction? {
            let info = Unmanaged.passRetained(self).toOpaque()
            var callbacks = CGFunctionCallbacks(version: 0, evaluate: { info, input, output in
                let callback = Unmanaged<ShadingFunction>.fromOpaque(info!).takeUnretainedValue()
                let color = Ramp.unassociated(callback.ramp.sample(at: input[0] * callback.extent))
                for index in 0..<4 { output[index] = color[index] }
            }, releaseInfo: { info in
                Unmanaged<ShadingFunction>.fromOpaque(info!).release()
            })
            guard let function = CGFunction(info: info, domainDimension: 1, domain: [0, 1], rangeDimension: 4,
                                            range: [0, 1, 0, 1, 0, 1, 0, 1], callbacks: &callbacks) else {
                Unmanaged<ShadingFunction>.fromOpaque(info).release()
                return nil
            }
            return function
        }
    }

    private func ramp(distance: CGFloat, em: CGFloat, currentColor: CGColor, space: CGColorSpace) -> Ramp {
        var offsets = stops.map { $0.position?.position(distance: distance, em: em) }
        offsets[0] = offsets[0] ?? 0
        offsets[offsets.count - 1] = offsets[offsets.count - 1] ?? 1
        var last = 0
        for index in offsets.indices.dropFirst() {
            guard let offset = offsets[index] else { continue }
            let start = offsets[last]!
            let end = max(start, offset)
            offsets[index] = end
            if index > last + 1 {
                for implicit in (last + 1)..<index {
                    offsets[implicit] = start + (end - start) * Double(implicit - last) / Double(index - last)
                }
            }
            last = index
        }
        let points = stops.enumerated().map { index, stop -> Ramp.Point in
            let source = switch stop.color {
            case .current: currentColor
            case .value(let value): value
            }
            let color = source.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
            let t = offsets[index]!
            var point = Ramp.Point(position: t, premultiplied: SIMD4(color[0] * color[3], color[1] * color[3],
                                                                      color[2] * color[3], color[3]))
            if let hint = stop.hint, index + 1 < offsets.count, let next = offsets[index + 1], next > t {
                let h = (hint.position(distance: distance, em: em) - t) / (next - t)
                point.exponent = h <= 0 ? 0 : h >= 1 ? .infinity : log(0.5) / log(h)
            }
            return point
        }
        return Ramp(points: points, repeats: repeats)
    }

    func draw(in context: CGContext, rect: CGRect, em: CGFloat, currentColor: CGColor, pixelLimit: Int) {
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite, !Task.isCancelled,
              let space = CGColorSpace(name: linearRGB ? CGColorSpace.linearSRGB : CGColorSpace.sRGB) else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        let device = context.userSpaceToDeviceSpaceTransform
        let scaleX = hypot(device.a, device.b)
        let scaleY = hypot(device.c, device.d)
        func origin(_ center: ReaderEPUBMaskImage.Position) -> CGPoint {
            CGPoint(x: rect.minX + center.x.offset(freeSpace: rect.width, em: em),
                    y: rect.minY + center.y.offset(freeSpace: rect.height, em: em))
        }
        func paint(_ color: SIMD4<Double>) {
            guard let fill = CGColor(colorSpace: space, components: Ramp.unassociated(color)) else { return }
            context.setFillColor(fill)
            context.fill(rect)
        }
        switch shape {
        case .linear, .corner:
            let direction: CGPoint
            switch shape {
            case .linear(let angle): direction = CGPoint(x: sin(angle), y: -cos(angle))
            case .corner(let x, let y):
                let dx = x * rect.height
                let dy = y * rect.width
                let magnitude = hypot(dx, dy)
                direction = CGPoint(x: dx / magnitude, y: dy / magnitude)
            default: return
            }
            let distance = abs(rect.width * direction.x) + abs(rect.height * direction.y)
            guard distance > 0 else { return }
            let ramp = ramp(distance: distance, em: em, currentColor: currentColor, space: space)
            let deviceDistance = distance * hypot(direction.x * device.a + direction.y * device.c,
                                                   direction.x * device.b + direction.y * device.d)
            if repeats && ramp.period * deviceDistance < 0.5 { paint(ramp.average); return }
            let dx = direction.x * distance / 2
            let dy = direction.y * distance / 2
            if let function = ShadingFunction(ramp: ramp, extent: 1).make(),
               let shading = CGShading(axialSpace: space, start: CGPoint(x: rect.midX - dx, y: rect.midY - dy),
                    end: CGPoint(x: rect.midX + dx, y: rect.midY + dy), function: function, extendStart: true, extendEnd: true) {
                context.drawShading(shading)
            }
        case let .radial(ending, circle, center):
            let focus = origin(center)
            let radii = Self.radii(ending, circle: circle, center: focus, box: rect, em: em)
            let ramp = ramp(distance: radii.width > 0 ? radii.width : 1, em: em, currentColor: currentColor, space: space)
            if radii.height == 0 || (radii.width == 0 && circle) {
                paint(repeats ? ramp.average : ramp.points.last!.premultiplied)
                return
            }
            let rx = max(radii.width, 1e-6)
            let ry = max(radii.height, 1e-6)
            if repeats && ramp.period * min(rx * scaleX, ry * scaleY) < 0.5 { paint(ramp.average); return }
            let cornersX = [abs(rect.minX - focus.x), abs(rect.maxX - focus.x)]
            let cornersY = [abs(rect.minY - focus.y), abs(rect.maxY - focus.y)]
            let extent = max(1, hypot(cornersX.max()! / rx, cornersY.max()! / ry))
            guard let function = ShadingFunction(ramp: ramp, extent: extent).make(),
                  let shading = CGShading(radialSpace: space, start: .zero, startRadius: 0, end: .zero, endRadius: extent,
                                          function: function, extendStart: false, extendEnd: true) else { return }
            context.translateBy(x: focus.x, y: focus.y)
            context.scaleBy(x: rx, y: ry)
            context.drawShading(shading)
        case let .conic(angle, center):
            let ramp = ramp(distance: 1, em: em, currentColor: currentColor, space: space)
            let focus = origin(center)
            let radius = hypot(max(abs(rect.minX - focus.x), abs(rect.maxX - focus.x)),
                               max(abs(rect.minY - focus.y), abs(rect.maxY - focus.y)))
            if repeats && ramp.period * radius * max(scaleX, scaleY) * 2 * .pi < 0.5 { paint(ramp.average); return }
            Self.drawConic(ramp, in: rect.intersection(context.boundingBoxOfClipPath), focus: focus,
                           angle: angle, context: context, space: space,
                           deviceScale: CGSize(width: scaleX, height: scaleY), limit: pixelLimit)
        }
    }

    private static func radii(_ size: RadialSize, circle: Bool, center: CGPoint, box: CGRect, em: CGFloat) -> CGSize {
        switch size {
        case .circle(let value):
            let radius = ReaderEPUBFixedPage.length(value, em: em) ?? 0
            return CGSize(width: radius, height: radius)
        case let .ellipse(x, y):
            return CGSize(width: ReaderEPUBFixedPage.length(x, relative: box.width, em: em) ?? 0,
                          height: ReaderEPUBFixedPage.length(y, relative: box.height, em: em) ?? 0)
        case .extent(let extent):
            let x = [abs(center.x - box.minX), abs(box.maxX - center.x)]
            let y = [abs(center.y - box.minY), abs(box.maxY - center.y)]
            let closest = extent == .closestSide || extent == .closestCorner
            let corner = extent == .closestCorner || extent == .farthestCorner
            let dx = closest ? x.min()! : x.max()!
            let dy = closest ? y.min()! : y.max()!
            if circle {
                let radius = corner ? hypot(dx, dy) : closest ? min(dx, dy) : max(dx, dy)
                return CGSize(width: radius, height: radius)
            }
            let scale: CGFloat = corner ? sqrt(2) : 1
            return CGSize(width: dx * scale, height: dy * scale)
        }
    }

    private static func drawConic(_ ramp: Ramp, in rect: CGRect, focus: CGPoint, angle: CGFloat, context: CGContext,
                                  space: CGColorSpace, deviceScale: CGSize, limit: Int) {
        guard !rect.isEmpty else { return }
        let targetWidth = max(1, rect.width * deviceScale.width)
        let targetHeight = max(1, rect.height * deviceScale.height)
        guard targetWidth.isFinite, targetHeight.isFinite else { return }
        let scale = min(1, 4096 / targetWidth, 4096 / targetHeight,
                        sqrt(CGFloat(limit) / targetWidth / targetHeight))
        let width = max(1, Int((targetWidth * scale).rounded(.down)))
        let height = max(1, Int((targetHeight * scale).rounded(.down)))
        let stepX = rect.width / CGFloat(width)
        let stepY = rect.height / CGFloat(height)
        let turn = angle.truncatingRemainder(dividingBy: 2 * .pi) / (2 * .pi)
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            let pixels = raw.bindMemory(to: UInt8.self)
            for row in 0..<height {
                let y = rect.minY + (CGFloat(row) + 0.5) * stepY - focus.y
                for column in 0..<width {
                    let x = rect.minX + (CGFloat(column) + 0.5) * stepX - focus.x
                    let direction = atan2(x, -y) / (2 * .pi) - turn
                    let color = ramp.sample(at: direction - floor(direction))
                    let index = (row * width + column) * 4
                    for component in 0..<4 {
                        pixels[index + component] = UInt8((min(1, max(0, color[component])) * 255).rounded())
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                 space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
                                    .union(.byteOrder32Big), provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent) else { return }
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    }
}
