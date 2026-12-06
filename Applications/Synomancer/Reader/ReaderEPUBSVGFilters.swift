import Accelerate
import CoreGraphics
import Foundation

/// SVG filter primitives are evaluated in the element's own coordinates, before its clip, mask and opacity.
final class ReaderEPUBSVGFilters {
    typealias Element = ReaderEPUBChapter.Element

    private enum Units: String {
        case userSpaceOnUse, objectBoundingBox
    }

    fileprivate enum Input {
        case graphic, alpha, result(Int)
    }

    fileprivate enum Operation {
        case blur(CGSize)
        case offset(CGSize)
        case flood(CGColor)
        case composite(CGBlendMode)
        case merge
        case shadow(offset: CGSize, deviation: CGSize, color: CGColor)
    }

    private struct Region {
        let x: String?
        let y: String?
        let width: String?
        let height: String?

        init?(_ values: [String: String], units: Units) {
            x = values["x"]
            y = values["y"]
            width = values["width"]
            height = values["height"]
            for value in [x, y, width, height].compactMap({ $0 }) {
                guard Self.length(value, extent: 1, units: units) != nil else { return nil }
            }
        }

        func resolve(in extent: CGRect, units: Units, defaults: CGRect) -> CGRect {
            let left = x.flatMap { Self.length($0, extent: extent.width, units: units) }.map { $0 + extent.minX } ?? defaults.minX
            let top = y.flatMap { Self.length($0, extent: extent.height, units: units) }.map { $0 + extent.minY } ?? defaults.minY
            let width = width.flatMap { Self.length($0, extent: extent.width, units: units) } ?? defaults.width
            let height = height.flatMap { Self.length($0, extent: extent.height, units: units) } ?? defaults.height
            guard [left, top, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return .null }
            return CGRect(x: left, y: top, width: width, height: height)
        }

        private static func length(_ source: String, extent: CGFloat, units: Units) -> CGFloat? {
            let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
            if units == .objectBoundingBox, !value.hasSuffix("%") {
                return ReaderEPUBSVGFilters.number(value).map { $0 * extent }
            }
            // Validate the author value before applying the viewport scale.
            guard let length = ReaderEPUBFixedPage.length(value, relative: 100) else { return nil }
            return value.hasSuffix("%") ? length * extent / 100 : length
        }
    }

    private struct Primitive {
        let operation: Operation
        let inputs: [Input]
        let region: Region
    }

    private struct Definition {
        let units: Units
        let primitiveUnits: Units
        let region: Region
        let primitives: [Primitive]
        let linearRGB: Bool
    }

    struct Plan {
        fileprivate struct Step {
            let operation: Operation
            let inputs: [Input]
            let region: (CGRect) -> CGRect
        }

        fileprivate let region: CGRect
        fileprivate let transform: CGAffineTransform
        fileprivate let steps: [Step]
        fileprivate let linearRGB: Bool
        let bounds: CGRect

        func draw(in context: CGContext, limit: Int?,
                  source: (CGContext, CGFloat, Int) -> Void) {
            guard !bounds.isEmpty, bounds.intersects(context.boundingBoxOfClipPath) else { return }
            let device = transform.concatenating(context.userSpaceToDeviceSpaceTransform)
            let width = region.width * hypot(device.a, device.b)
            let height = region.height * hypot(device.c, device.d)
            guard width.isFinite, height.isFinite, width > 0, height > 0 else { return }
            // Named results stay within one filter grid. Nested groups get a smaller budget.
            let budget = min(limit ?? 2_097_152, 12_582_912 / (steps.count + 4))
            guard budget > 0 else { return }
            let density = min(1, 4096 / width, 4096 / height, sqrt(CGFloat(budget) / width / height))
            let raster = RasterGrid(region: region, width: max(1, Int(width * density)),
                                    height: max(1, Int(height * density)), linearRGB: linearRGB)
            guard let graphic = raster.render(in: region, { bitmap in
                bitmap.concatenate(transform.inverted())
                source(bitmap, max(raster.scaleX, raster.scaleY), budget / 2)
            }) else { return }
            let sourceGraphic = Raster(image: graphic, region: region)
            var sourceAlpha: Raster?
            var results: [Raster] = []
            for step in steps {
                let inputs = step.inputs.map { input -> Raster in
                    switch input {
                    case .graphic: return sourceGraphic
                    case .alpha:
                        if let sourceAlpha { return sourceAlpha }
                        let image = raster.silhouette(of: sourceGraphic, color: CGColor(gray: 0, alpha: 1))
                        let alpha = Raster(image: image, region: region)
                        sourceAlpha = alpha
                        return alpha
                    case .result(let index): return results[index]
                    }
                }
                let defaultRegion = inputs.reduce(CGRect.null) { $0.union($1.region) }
                let output = step.region(defaultRegion.isNull ? region : defaultRegion).intersection(region)
                let image = raster.evaluate(step.operation, inputs: inputs, output: output)
                results.append(Raster(image: image, region: output))
            }
            guard let image = (results.last ?? sourceGraphic).image else { return }
            context.saveGState()
            context.clip(to: bounds)
            context.concatenate(transform)
            raster.draw(image, in: context)
            context.restoreGState()
        }
    }

    private struct Raster {
        let image: CGImage?
        let region: CGRect
    }

    private struct RasterGrid {
        let region: CGRect
        let width: Int
        let height: Int
        let linearRGB: Bool
        var scaleX: CGFloat { CGFloat(width) / region.width }
        var scaleY: CGFloat { CGFloat(height) / region.height }
        private var pixels: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }

        private func bitmap() -> CGContext? {
            let colorSpace = CGColorSpace(name: linearRGB ? CGColorSpace.linearSRGB : CGColorSpace.sRGB)!
            return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                             space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                 | CGBitmapInfo.byteOrder32Big.rawValue)
        }

        func render(in output: CGRect, _ content: (CGContext) -> Void) -> CGImage? {
            guard !output.isEmpty, let bitmap = bitmap() else { return nil }
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: scaleX, y: -scaleY)
            bitmap.translateBy(x: -region.minX, y: -region.minY)
            bitmap.clip(to: output)
            content(bitmap)
            return bitmap.makeImage()
        }

        func draw(_ image: CGImage?, in context: CGContext, offset: CGSize = .zero) {
            guard let image else { return }
            context.saveGState()
            context.translateBy(x: region.minX + offset.width, y: region.maxY + offset.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: region.size))
            context.restoreGState()
        }

        func silhouette(of input: Raster, color: CGColor) -> CGImage? {
            guard input.image != nil else { return nil }
            return render(in: input.region) { context in
                draw(input.image, in: context)
                context.setBlendMode(.sourceIn)
                context.setFillColor(color)
                context.fill(region)
            }
        }

        func evaluate(_ operation: Operation, inputs: [Raster], output: CGRect) -> CGImage? {
            switch operation {
            case .blur(let deviation):
                return render(in: output) { draw(blur(inputs[0].image, deviation: deviation), in: $0) }
            case .offset(let offset):
                return render(in: output) { draw(inputs[0].image, in: $0, offset: offset) }
            case .flood(let color):
                return render(in: output) {
                    $0.setFillColor(color)
                    $0.fill(output)
                }
            case .composite(let mode):
                return render(in: output) {
                    draw(inputs[1].image, in: $0)
                    // A transparent source still affects some Porter-Duff operators.
                    guard let source = inputs[0].image else {
                        if [.sourceIn, .sourceOut].contains(mode) { $0.clear(output) }
                        return
                    }
                    $0.setBlendMode(mode)
                    draw(source, in: $0)
                }
            case .merge:
                return render(in: output) { context in
                    for input in inputs { draw(input.image, in: context) }
                }
            case let .shadow(offset, deviation, color):
                let shadow = blur(silhouette(of: inputs[0], color: color), deviation: deviation)
                return render(in: output) {
                    draw(shadow, in: $0, offset: offset)
                    draw(inputs[0].image, in: $0)
                }
            }
        }

        private func blur(_ image: CGImage?, deviation: CGSize) -> CGImage? {
            guard let image else { return nil }
            // Three box convolutions approximate a Gaussian independently on each axis.
            // The SVG input outside the filter region is transparent black.
            func widths(_ deviation: CGFloat) -> [UInt32] {
                let sigma = min(1024, max(0, deviation))
                let ideal = sqrt(4 * sigma * sigma + 1)
                let lower = max(1, Int(ideal) | 1)
                let low = CGFloat(lower > Int(ideal) ? lower - 2 : lower)
                let smallCount = Int(((12 * sigma * sigma - 3 * low * low - 12 * low - 9) / (-4 * low - 4)).rounded())
                return (0..<3).map { UInt32(max(1, Int(low) + ($0 < smallCount ? 0 : 2))) }
            }
            let horizontal = widths(deviation.width * scaleX)
            let vertical = widths(deviation.height * scaleY)
            guard zip(horizontal, vertical).contains(where: { $0 > 1 || $1 > 1 }) else { return image }
            guard let first = bitmap(), let second = bitmap(), let firstData = first.data, let secondData = second.data else { return nil }
            first.draw(image, in: pixels)
            var input = vImage_Buffer(data: firstData, height: vImagePixelCount(height),
                                      width: vImagePixelCount(width), rowBytes: first.bytesPerRow)
            var output = vImage_Buffer(data: secondData, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: second.bytesPerRow)
            let transparent: [UInt8] = [0, 0, 0, 0]
            for (x, y) in zip(horizontal, vertical) {
                guard x > 1 || y > 1 else { continue }
                let error = vImageBoxConvolve_ARGB8888(&input, &output, nil, 0, 0, y, x,
                                                       transparent, vImage_Flags(kvImageBackgroundColorFill))
                guard error == kvImageNoError else { return nil }
                swap(&input, &output)
            }
            return (input.data == firstData ? first : second).makeImage()
        }
    }

    private let scope: ReaderEPUBSVGResources.Scope
    private var validated: [[Int]: Definition] = [:]
    private var unsupported: Set<[Int]> = []

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [Element]]) {
        scope = .init(chapter: chapter, css: css, children: children)
    }

    static func usesFilter(_ value: String?) -> Bool {
        value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" } ?? false
    }

    func supports(_ value: String?) -> Bool {
        !Self.usesFilter(value) || definition(value) != nil
    }

    func plan(for value: String?, bounds: CGRect, viewport: CGSize, transform: CGAffineTransform, clip: CGRect) -> Plan? {
        guard let filter = definition(value) else { return nil }
        let sheet = CGRect(origin: .zero, size: viewport)
        let basis = filter.units == .objectBoundingBox ? bounds : sheet
        let defaultRegion = basis.insetBy(dx: -0.1 * basis.width, dy: -0.1 * basis.height)
        let region = basis.isEmpty ? .null : filter.region.resolve(in: basis, units: filter.units, defaults: defaultRegion)
        let primitiveBasis = filter.primitiveUnits == .objectBoundingBox ? bounds : sheet
        let determinant = transform.a * transform.d - transform.b * transform.c
        let valid = !region.isEmpty && determinant.isFinite && determinant != 0
        let output = valid ? region.applying(transform).intersection(clip) : .null
        func dimensions(_ size: CGSize) -> CGSize {
            guard filter.primitiveUnits == .objectBoundingBox else { return size }
            guard !bounds.isNull else { return .zero }
            return CGSize(width: size.width * bounds.width, height: size.height * bounds.height)
        }
        let steps = filter.primitives.map { item -> Plan.Step in
            let operation: Operation
            switch item.operation {
            case .blur(let size): operation = .blur(dimensions(size))
            case .offset(let size): operation = .offset(dimensions(size))
            case let .shadow(offset, deviation, color):
                operation = .shadow(offset: dimensions(offset), deviation: dimensions(deviation), color: color)
            default: operation = item.operation
            }
            return Plan.Step(operation: operation, inputs: item.inputs) {
                item.region.resolve(in: primitiveBasis.isNull ? .zero : primitiveBasis,
                                    units: filter.primitiveUnits, defaults: $0)
            }
        }
        return Plan(region: region, transform: transform, steps: steps, linearRGB: filter.linearRGB, bounds: output)
    }

    private func definition(_ value: String?) -> Definition? {
        guard let value, let address = ReaderEPUBCSS.address(in: value.drop(while: \.isWhitespace)),
              address.rest.allSatisfy(\.isWhitespace), address.url.hasPrefix("#"),
              let reference = ReaderEPUBReference(href: address.url, from: scope.chapter.reference.path),
              let fragment = reference.fragment, let element = scope.chapter.element(withFragment: fragment),
              element.name == "filter", element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
        if let definition = validated[element.path] { return definition }
        guard !unsupported.contains(element.path) else { return nil }
        let result = parse(element)
        if let result { validated[element.path] = result }
        else { unsupported.insert(element.path) }
        return result
    }

    private func parse(_ element: Element) -> Definition? {
        let scope = scope
        var style = scope.properties(of: element)
        for key in ["color-interpolation-filters", "color"] where style[key] == nil || style[key] == "inherit" {
            style[key] = (0..<element.path.count).reversed().lazy
                .compactMap { scope.chapter.element(at: Array(element.path.prefix($0))) }
                .compactMap { scope.properties(of: $0)[key] }.first { $0 != "inherit" }
        }
        guard let units = Units(rawValue: style["filterUnits"] ?? style["filterunits"] ?? "objectBoundingBox"),
              let primitiveUnits = Units(rawValue: style["primitiveUnits"] ?? style["primitiveunits"] ?? "userSpaceOnUse"),
              let region = Region(style, units: units),
              style["href"] == nil, style["xlink:href"] == nil, style["{http://www.w3.org/1999/xlink}href"] == nil else { return nil }

        var primitives: [Primitive] = []
        var names: [String: Int] = [:]
        let colorSpace = style["color-interpolation-filters"] ?? "linearRGB"
        guard ["linearRGB", "sRGB", "auto"].contains(colorSpace) else { return nil }
        func input(_ name: String?) -> Input? {
            let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case nil: return primitives.isEmpty ? .graphic : .result(primitives.count - 1)
            case "SourceGraphic": return .graphic
            case "SourceAlpha": return .alpha
            default: return name.flatMap { names[$0].map(Input.result) }
            }
        }
        for child in scope.children[element.path, default: []] where !Self.descriptive(child) {
            guard primitives.count < 24, child.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
            let values = scope.properties(of: child)
            guard let region = Region(values, units: primitiveUnits),
                  values["color-interpolation-filters"].map({ $0 == colorSpace || $0 == "inherit" }) ?? true else { return nil }
            let operation: Operation
            var inputs: [Input]
            let descendants = scope.children[child.path, default: []].filter { !Self.descriptive($0) }
            if child.name == "feflood" {
                guard let color = Self.floodColor(values, inherited: style) else { return nil }
                operation = .flood(color)
                inputs = []
            } else if child.name == "femerge" {
                guard descendants.count <= 24, descendants.allSatisfy({
                    $0.name == "femergenode" && scope.children[$0.path, default: []].allSatisfy(Self.descriptive)
                }) else { return nil }
                inputs = descendants.compactMap { input(scope.properties(of: $0)["in"]) }
                guard inputs.count == descendants.count else { return nil }
                operation = .merge
            } else {
                guard let source = input(values["in"]) else { return nil }
                inputs = [source]
                switch child.name {
                case "fegaussianblur":
                    guard (values["edgeMode"] ?? values["edgemode"] ?? "none") == "none",
                          let deviation = Self.deviation(values["stdDeviation"] ?? values["stddeviation"], defaultValue: 0) else { return nil }
                    operation = .blur(deviation)
                case "feoffset":
                    guard let offset = Self.offset(values, defaultValue: 0) else { return nil }
                    operation = .offset(offset)
                case "fecomposite":
                    let modes: [String: CGBlendMode] = ["over": .normal, "in": .sourceIn, "out": .sourceOut,
                                                        "atop": .sourceAtop, "xor": .xor]
                    guard let other = input(values["in2"]), let mode = modes[values["operator"] ?? "over"] else { return nil }
                    inputs.append(other)
                    operation = .composite(mode)
                case "fedropshadow":
                    guard let offset = Self.offset(values, defaultValue: 2),
                          let deviation = Self.deviation(values["stdDeviation"] ?? values["stddeviation"], defaultValue: 2),
                          let color = Self.floodColor(values, inherited: style) else { return nil }
                    operation = .shadow(offset: offset, deviation: deviation, color: color)
                default: return nil
                }
            }
            guard child.name == "femerge" || descendants.isEmpty else { return nil }
            if let result = values["result"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !result.isEmpty, result != "SourceGraphic", result != "SourceAlpha" { names[result] = primitives.count }
            primitives.append(Primitive(operation: operation, inputs: inputs, region: region))
        }
        return Definition(units: units, primitiveUnits: primitiveUnits, region: region, primitives: primitives, linearRGB: colorSpace != "sRGB")
    }

    private static func descriptive(_ child: Element) -> Bool {
        ["title", "desc", "metadata"].contains(child.name)
    }

    private static func number(_ value: String) -> CGFloat? {
        guard let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              number.isFinite, abs(number) <= 32_768 else { return nil }
        return CGFloat(number)
    }

    private static func deviation(_ value: String?, defaultValue: CGFloat) -> CGSize? {
        guard let value else { return CGSize(width: defaultValue, height: defaultValue) }
        let parts = value.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        guard (1...2).contains(parts.count), let first = parts.first, let last = parts.last,
              let width = number(String(first)), width >= 0, let height = number(String(last)), height >= 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    private static func offset(_ values: [String: String], defaultValue: CGFloat) -> CGSize? {
        guard let width = number(values["dx"] ?? String(Double(defaultValue))),
              let height = number(values["dy"] ?? String(Double(defaultValue))) else { return nil }
        return CGSize(width: width, height: height)
    }

    private static func floodColor(_ values: [String: String], inherited: [String: String]) -> CGColor? {
        let paint = values["flood-color"] ?? "black"
        let value = paint.lowercased() == "currentcolor" ? values["color"] ?? inherited["color"] ?? "black" : paint
        guard let color = ReaderEPUBFixedPage.color(value),
              let opacity = ReaderEPUBFixedPage.length(values["flood-opacity"] ?? "1", relative: 1) else { return nil }
        return color.copy(alpha: color.alpha * min(1, max(0, opacity)))
    }
}
