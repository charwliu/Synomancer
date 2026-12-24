import CoreGraphics
@_spi(MVG) import SVG

func renderTile(_ input: CGContext, _ output: CGContext, rect: CGRect, tile: SVGTile) throws {
    let width = output.width, height = output.height
    let scaleX = Double(width) / rect.width, scaleY = Double(height) / rect.height
    let periodX = tile.input.size.width * scaleX, periodY = tile.input.size.height * scaleY
    guard periodX > 0, periodY > 0, tile.output.size.width > 0, tile.output.size.height > 0 else { return }
    guard let source = input.data?.assumingMemoryBound(to: UInt8.self),
          let target = output.data?.assumingMemoryBound(to: UInt8.self) else { throw SVGError.limitExceeded }
    defer { withExtendedLifetime((input, output)) {} }

    let originX = (tile.input.origin.x - rect.minX) * scaleX
    let originY = (tile.input.origin.y - rect.minY) * scaleY
    let left = (tile.output.origin.x - rect.minX) * scaleX
    let top = (tile.output.origin.y - rect.minY) * scaleY
    let right = left + tile.output.size.width * scaleX
    let bottom = top + tile.output.size.height * scaleY
    let sourceStride = input.bytesPerRow, targetStride = output.bytesPerRow

    func repeatCoordinate(_ point: Double, from origin: Double, period: Double) -> Double {
        let offset = (point - origin).truncatingRemainder(dividingBy: period)
        return origin + (offset < 0 ? offset + period : offset)
    }

    func rasterRange(_ lower: Double, _ upper: Double, limit: Int) -> Range<Int> {
        Int(max(0, min(Double(limit), floor(lower))))..<Int(max(0, min(Double(limit), ceil(upper))))
    }
    let columns = rasterRange(left, right, limit: width)
    for y in rasterRange(top, bottom, limit: height) {
        try Task.checkCancellation()
        let lowY = max(Double(y), top), highY = min(Double(y + 1), bottom)
        guard highY > lowY else { continue }
        let sourceY = repeatCoordinate((lowY + highY) * 0.5, from: originY, period: periodY)
        guard sourceY >= 0, sourceY < Double(height) else { continue }
        let sourceTop = floor(sourceY)
        let sourceCoverY = min(sourceTop + 1, originY + periodY) - max(sourceTop, originY)
        let sourceRow = source + Int(sourceTop) * sourceStride
        let targetRow = target + y * targetStride
        for x in columns {
            let lowX = max(Double(x), left), highX = min(Double(x + 1), right)
            guard highX > lowX else { continue }
            let sourceX = repeatCoordinate((lowX + highX) * 0.5, from: originX, period: periodX)
            guard sourceX >= 0, sourceX < Double(width) else { continue }
            let sourceLeft = floor(sourceX)
            let pixel = sourceRow + Int(sourceLeft) * 4
            if pixel[3] == 0 { continue }
            let destination = targetRow + x * 4
            let coverage = (highX - lowX) * (highY - lowY)
            // Recover the sample inside the source cell before placing it into
            // the new pixel footprint. Repeating the old coverage creates seams.
            let sourceCoverX = min(sourceLeft + 1, originX + periodX) - max(sourceLeft, originX)
            let weight = coverage / max(Double(pixel[3]) / 255, sourceCoverX * sourceCoverY)
            for channel in 0..<4 {
                destination[channel] = UInt8(min(255, (Double(pixel[channel]) * weight).rounded()))
            }
        }
    }
}
