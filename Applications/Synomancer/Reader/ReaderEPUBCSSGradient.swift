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
        case perceptual(ReaderEPUBCSSColor.Perceptual)
    }

    private enum Hue: String {
        case shorter, longer, increasing, decreasing

        func adjust(_ first: inout Double, _ last: inout Double) {
            let difference = last - first
            switch self {
            case .shorter:
                if difference > 0.5 { first += 1 }
                if difference < -0.5 { last += 1 }
            case .longer:
                if 0 <= difference, difference < 0.5 { first += 1 }
                if -0.5 < difference, difference < 0 { last += 1 }
            case .increasing:
                if difference < 0 { last += 1 }
            case .decreasing:
                if difference > 0 { first += 1 }
            }
        }
    }

    private enum Interpolation {
        case srgb, linearSRGB, p3, linearP3, oklab, oklch(Hue)

        init?(_ name: String, hue: Hue?) {
            if name == "oklch" { self = .oklch(hue ?? .shorter); return }
            guard hue == nil else { return nil }
            switch name {
            case "srgb": self = .srgb
            case "srgb-linear": self = .linearSRGB
            case "display-p3": self = .p3
            case "display-p3-linear": self = .linearP3
            case "oklab": self = .oklab
            default: return nil
            }
        }

        var outputSpace: CGColorSpace {
            switch self {
            case .srgb: return CGColorSpace(name: CGColorSpace.sRGB)!
            case .linearSRGB: return CGColorSpace(name: CGColorSpace.linearSRGB)!
            case .linearP3: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            case .p3, .oklab, .oklch: return CGColorSpace(name: CGColorSpace.displayP3)!
            }
        }

        var inputSpace: CGColorSpace {
            switch self {
            case .srgb: return CGColorSpace(name: CGColorSpace.extendedSRGB)!
            case .linearSRGB, .oklab, .oklch: return CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
            case .p3: return CGColorSpace(name: CGColorSpace.extendedDisplayP3)!
            case .linearP3: return outputSpace
            }
        }

        private var hue: Hue? {
            if case .oklch(let method) = self { return method }
            return nil
        }

        var perceptual: Bool {
            switch self {
            case .oklab, .oklch: return true
            default: return false
            }
        }

        func components(_ stop: StopColor, currentColor: CGColor, space: CGColorSpace) -> SIMD4<Double> {
            let source: CGColor
            switch stop {
            case .current: source = currentColor
            case .value(let value): source = value
            case .perceptual(let value):
                if perceptual { return value.components(polar: hue != nil) }
                guard let color = value.cgColor else { return .zero }
                source = color
            }
            guard let values = source.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                  values.count == 4 else { return .zero }
            var axes = SIMD3<Double>(values[0], values[1], values[2])
            if perceptual {
                axes = ReaderEPUBCSSColor.Perceptual.lab(fromLinearSRGB: axes)
                if hue != nil { axes = ReaderEPUBCSSColor.Perceptual.lch(fromLab: axes) }
            }
            return SIMD4(axes.x, axes.y, axes.z, values[3])
        }

        func premultiplied(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> (SIMD4<Double>, SIMD4<Double>) {
            var first = a, last = b
            for index in 0..<4 {
                if first[index].isNaN { first[index] = last[index].isNaN ? 0 : last[index] }
                if last[index].isNaN { last[index] = first[index] }
            }
            if let hue {
                var startAngle = first.z, endAngle = last.z
                hue.adjust(&startAngle, &endAngle)
                return (SIMD4(first.x * first.w, first.y * first.w, startAngle, first.w),
                        SIMD4(last.x * last.w, last.y * last.w, endAngle, last.w))
            }
            return (SIMD4(first.x * first.w, first.y * first.w, first.z * first.w, first.w),
                    SIMD4(last.x * last.w, last.y * last.w, last.z * last.w, last.w))
        }

        func encoded(_ sample: SIMD4<Double>) -> SIMD4<Double> {
            let alpha = sample.w
            guard alpha > 0 else { return .zero }
            if !perceptual {
                return SIMD4(min(alpha, max(0, sample.x)), min(alpha, max(0, sample.y)),
                             min(alpha, max(0, sample.z)), alpha)
            }
            var values = SIMD3(sample.x, sample.y, sample.z) / alpha
            if hue != nil {
                values.z = sample.z
                values = ReaderEPUBCSSColor.Perceptual.lab(fromLCH: values)
            }
            let rgb = ReaderEPUBCSSColor.Perceptual.linearSRGB(fromLab: values)
            // Convert D65 linear sRGB to D65 linear Display P3 before applying its transfer curve.
            let p3 = SIMD3(0.822461969 * rgb.x + 0.177538031 * rgb.y,
                           0.033194199 * rgb.x + 0.966805801 * rgb.y,
                           0.017082631 * rgb.x + 0.072397441 * rgb.y + 0.910519929 * rgb.z)
            func gamma(_ component: Double) -> Double {
                let component = min(1, max(0, component))
                return component <= 0.0031308 ? 12.92 * component : 1.055 * pow(component, 1 / 2.4) - 0.055
            }
            return SIMD4(gamma(p3.x) * alpha, gamma(p3.y) * alpha, gamma(p3.z) * alpha, alpha)
        }
    }

    private struct Stop {
        let color: StopColor
        let position: Offset?
        var hint: Offset?
    }

    private let shape: Shape
    private let repeats: Bool
    private let interpolation: Interpolation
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
        var interpolation = Interpolation.srgb
        if let space = prelude.firstIndex(of: "in") {
            guard space + 1 < prelude.count else { return nil }
            var end = space + 1
            var hue: Hue?
            if end + 1 < prelude.count, let method = Hue(rawValue: prelude[end + 1]) {
                guard end + 2 < prelude.count, prelude[end + 2] == "hue" else { return nil }
                hue = method
                end += 2
            }
            guard let method = Interpolation(prelude[space + 1], hue: hue) else { return nil }
            interpolation = method
            prelude.removeSubrange(space...end)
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
        return Self(shape: shape, repeats: repeats, interpolation: interpolation, stops: stops)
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
        if ReaderEPUBCSSColor.isCurrent(source) { return .current }
        if let color = ReaderEPUBCSSColor.perceptual(source) { return .perceptual(color) }
        return ReaderEPUBCSSColor.resolve(source).map(StopColor.value)
    }

    private final class Ramp {
        struct Point {
            var position: Double
            let components: SIMD4<Double>
            var exponent = 1.0
        }

        let points: [Point]
        let repeats: Bool
        let period: Double
        private let interpolation: Interpolation
        private let pairs: [(SIMD4<Double>, SIMD4<Double>)]

        init(points: [Point], repeats: Bool, interpolation: Interpolation) {
            self.points = points
            self.repeats = repeats
            self.interpolation = interpolation
            period = points.last!.position - points.first!.position
            pairs = zip(points, points.dropFirst()).map { interpolation.premultiplied($0.components, $1.components) }
        }

        var average: SIMD4<Double> {
            var total = SIMD4<Double>.zero
            for index in pairs.indices {
                let a = points[index], b = points[index + 1]
                let weight = period > 0 ? (b.position - a.position) / period : 1 / Double(points.count - 1)
                for step in 0..<8 {
                    total += segment(index, fraction: (Double(step) + 0.5) / 8) * (weight / 8)
                }
            }
            return total
        }

        private func segment(_ index: Int, fraction: Double) -> SIMD4<Double> {
            let (a, b) = pairs[index]
            let exponent = points[index].exponent
            let t = if exponent == 0 { 1.0 }
                else if exponent.isInfinite { 0.0 }
                else if exponent == 1 { fraction }
                else { pow(fraction, exponent) }
            return interpolation.encoded(a + (b - a) * t)
        }

        func endpoint(_ index: Int) -> SIMD4<Double> {
            let value = points[index].components
            return interpolation.encoded(interpolation.premultiplied(value, value).0)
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
                return endpoint(low == 0 ? 0 : points.count - 1)
            }
            let a = points[low - 1]
            let b = points[low]
            return segment(low - 1, fraction: (position - a.position) / (b.position - a.position))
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

    private func ramp(distance: CGFloat, em: CGFloat, currentColor: CGColor) -> Ramp {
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
        let space = interpolation.inputSpace
        let points = stops.enumerated().map { index, stop -> Ramp.Point in
            let color = interpolation.components(stop.color, currentColor: currentColor, space: space)
            let t = offsets[index]!
            var point = Ramp.Point(position: t, components: color)
            if let hint = stop.hint, index + 1 < offsets.count, let next = offsets[index + 1], next > t {
                let h = (hint.position(distance: distance, em: em) - t) / (next - t)
                point.exponent = h <= 0 ? 0 : h >= 1 ? .infinity : log(0.5) / log(h)
            }
            return point
        }
        return Ramp(points: points, repeats: repeats, interpolation: interpolation)
    }

    func draw(in context: CGContext, rect: CGRect, em: CGFloat, currentColor: CGColor, pixelLimit: Int) {
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite, !Task.isCancelled else { return }
        let space = interpolation.outputSpace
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
            let ramp = ramp(distance: distance, em: em, currentColor: currentColor)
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
            let ramp = ramp(distance: radii.width > 0 ? radii.width : 1, em: em, currentColor: currentColor)
            if radii.height == 0 || (radii.width == 0 && circle) {
                paint(repeats ? ramp.average : ramp.endpoint(ramp.points.count - 1))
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
            let ramp = ramp(distance: 1, em: em, currentColor: currentColor)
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
