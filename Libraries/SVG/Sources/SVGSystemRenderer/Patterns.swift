import CoreGraphics

extension Planner {
    func tilePattern(_ image: CGImage, cell: CGRect, in context: CGContext) {
        // Quartz's tiled-image path can round the device-space repeat step.
        // Check the destination's actual CTM, including offscreen surfaces.
        let device = context.ctm
        let steps = [cell.width * device.a, cell.width * device.b,
                     cell.height * device.c, cell.height * device.d]
        let fractional = steps.contains { abs($0 - $0.rounded()) > 1e-7 }
        let origin = cell.origin.applying(device)
        let nearGrid = abs(origin.x - origin.x.rounded()) <= 1e-7 && abs(origin.y - origin.y.rounded()) <= 1e-7
        // Aligned offscreen surfaces can introduce tiny errors when converting
        // the pixel bounds back to user space. Quartz's native repeat may skip
        // pixels at tile joins when given this nearly integral grid.
        let hasRoundoff = device.b == 0 && device.c == 0 && nearGrid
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
}

private func tileRange(_ low: CGFloat, _ high: CGFloat, origin: CGFloat, step: CGFloat) -> Range<Int>? {
    let start = floor((low - origin) / step)
    let end = ceil((high - origin) / step)
    // Also bound the integer conversion and range count under extreme transforms.
    guard abs(start) < 1e12, abs(end) < 1e12, start < end else { return nil }
    return Int(start)..<Int(end)
}
