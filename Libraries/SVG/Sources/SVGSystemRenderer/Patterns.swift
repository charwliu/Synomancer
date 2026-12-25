import CoreGraphics

extension Planner {
    func tilePattern(_ image: CGImage, cell: CGRect, in context: CGContext) throws {
        // Quartz's tiled-image path can round the device-space repeat step.
        // Check the destination's actual CTM, including offscreen surfaces.
        let device = context.ctm
        let steps = [cell.width * device.a, cell.width * device.b,
                     cell.height * device.c, cell.height * device.d]
        let fractional = steps.contains { abs($0 - $0.rounded()) > 1e-7 }
        let origin = cell.origin.applying(device)
        let nearGrid = abs(origin.x - origin.x.rounded()) <= 1e-7 && abs(origin.y - origin.y.rounded()) <= 1e-7
        let axisAligned = device.b == 0 && device.c == 0
        if axisAligned, fractional || !nearGrid,
           try drawPeriodicPattern(image, origin: origin, stepX: steps[0], stepY: steps[3],
                                   device: device, in: context) {
            return
        }
        // Aligned offscreen surfaces can introduce tiny errors when converting
        // the pixel bounds back to user space. Quartz's native repeat may skip
        // pixels at tile joins when given this nearly integral grid.
        let hasRoundoff = axisAligned && nearGrid
            && (origin.x != origin.x.rounded() || origin.y != origin.y.rounded()
                || steps[0] != steps[0].rounded() || steps[3] != steps[3].rounded())
        guard fractional || hasRoundoff else {
            blit(image, in: cell, to: context, tiled: true)
            return
        }

        let clip = context.boundingBoxOfClipPath
        guard !clip.isEmpty else { return }
        guard let columns = tileRange(clip.minX, clip.maxX, origin: cell.minX, step: cell.width),
              let rows = tileRange(clip.minY, clip.maxY, origin: cell.minY, step: cell.height),
              columns.count <= remainingPatternBlits / rows.count else {
            // Retain the native path for very dense patterns without an unbounded replay.
            blit(image, in: cell, to: context, tiled: true)
            return
        }
        remainingPatternBlits -= columns.count * rows.count

        // Flip once for the bitmap's orientation. Each origin is computed
        // from its integer grid index, so no step is rounded or accumulated.
        context.scaleBy(x: 1, y: -1)
        for row in rows {
            let y = -cell.maxY - CGFloat(row) * cell.height
            for column in columns {
                let x = cell.minX + CGFloat(column) * cell.width
                context.draw(image, in: CGRect(origin: CGPoint(x: x, y: y), size: cell.size))
            }
        }
    }

    // Sample the bitmap as one periodic image. Compositing independent
    // antialiased tile edges loses coverage, and native tiling can round the
    // phase or period, including when there are too many tiles to replay.
    private func drawPeriodicPattern(_ image: CGImage, origin: CGPoint, stepX: CGFloat, stepY: CGFloat,
                                     device: CGAffineTransform, in context: CGContext) throws -> Bool {
        let pixels = context.boundingBoxOfClipPath.applying(device).integral
        guard let width = Int(exactly: pixels.width), let height = Int(exactly: pixels.height),
              (1...32768).contains(width), (1...32768).contains(height), stepX != 0, stepY != 0,
              abs((pixels.minX - origin.x) / stepX) < 1e12, abs((pixels.maxX - origin.x) / stepX) < 1e12,
              abs((pixels.minY - origin.y) / stepY) < 1e12, abs((pixels.maxY - origin.y) / stepY) < 1e12
        else { return false }

        let inputBytes = image.bytesPerRow * image.height
        let lookupBytes = (width + height) * MemoryLayout<PatternSample>.stride
        guard inputBytes + lookupBytes <= remaining, width <= (remaining - inputBytes - lookupBytes) / 4 / height,
              let data = image.dataProvider?.data, CFDataGetLength(data) >= inputBytes,
              let bytes = CFDataGetBytePtr(data) else { return false }
        let output = try deviceSurface(pixels, transform: .identity)
        remaining -= inputBytes + lookupBytes
        guard let target = output.data else { return false }
        let source = UnsafeRawPointer(bytes)
        let columns = (0..<width).map {
            PatternSample(position: (pixels.minX + CGFloat($0) + 0.5 - origin.x) / stepX, size: image.width)
        }
        // Bitmap rows start at the top of the device bounds, even under reflection.
        let rows = (0..<height).map {
            PatternSample(position: (pixels.maxY - CGFloat($0) - 0.5 - origin.y) / stepY, size: image.height)
        }
        for (y, row) in rows.enumerated() {
            try Task.checkCancellation()
            let upper = source + row.first * image.bytesPerRow
            let lower = source + row.second * image.bytesPerRow
            let destination = target + y * output.bytesPerRow
            for (x, column) in columns.enumerated() {
                let left = column.first * 4, right = column.second * 4
                let top = column.mix(upper.loadUnaligned(fromByteOffset: left, as: SIMD4<UInt8>.self),
                                     upper.loadUnaligned(fromByteOffset: right, as: SIMD4<UInt8>.self))
                let bottom = column.mix(lower.loadUnaligned(fromByteOffset: left, as: SIMD4<UInt8>.self),
                                        lower.loadUnaligned(fromByteOffset: right, as: SIMD4<UInt8>.self))
                let value = (top &* (256 - row.weight)) &+ (bottom &* row.weight) &+ 32768
                destination.storeBytes(of: SIMD4<UInt8>(truncatingIfNeeded: value &>> 16), toByteOffset: x * 4,
                                       as: SIMD4<UInt8>.self)
            }
        }
        guard let result = output.makeImage() else { return false }
        context.concatenate(device.inverted())
        context.interpolationQuality = .none
        context.draw(result, in: pixels)
        withExtendedLifetime(data) {}
        return true
    }
}

private struct PatternSample {
    let first: Int
    let second: Int
    let weight: UInt32

    init(position: CGFloat, size: Int) {
        let phase = position - floor(position)
        let texel = phase * CGFloat(size) - 0.5
        let low = Int(floor(texel))
        first = low == -1 ? size - 1 : low
        second = low + 1 == size ? 0 : low + 1
        weight = UInt32(((texel - CGFloat(low)) * 256).rounded())
    }

    func mix(_ a: SIMD4<UInt8>, _ b: SIMD4<UInt8>) -> SIMD4<UInt32> {
        (SIMD4<UInt32>(truncatingIfNeeded: a) &* (256 - weight))
            &+ (SIMD4<UInt32>(truncatingIfNeeded: b) &* weight)
    }
}

private func tileRange(_ low: CGFloat, _ high: CGFloat, origin: CGFloat, step: CGFloat) -> Range<Int>? {
    let start = floor((low - origin) / step)
    let end = ceil((high - origin) / step)
    // Also bound the integer conversion and range count under extreme transforms.
    guard abs(start) < 1e12, abs(end) < 1e12, start < end else { return nil }
    return Int(start)..<Int(end)
}
