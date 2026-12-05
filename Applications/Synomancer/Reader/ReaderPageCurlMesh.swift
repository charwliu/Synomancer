import CoreGraphics

/// Bends a paper rectangle around a cylinder with an orthographic screen projection.
struct ReaderPageCurlMesh {
    struct Vertex {
        // x, y and depth in Metal clip coordinates, followed by the surface normal's z component.
        let positionAndNormal: SIMD4<Float>
        let textureCoordinate: SIMD2<Float>
    }

    let vertices: [Vertex]
    let anchorVertex: Vertex

    init(viewport: CGSize, paper: CGRect, anchor: CGPoint, touch: CGPoint) {
        let displacement = CGVector(dx: touch.x - anchor.x, dy: touch.y - anchor.y)
        let distance = hypot(displacement.dx, displacement.dy)
        let normal = distance > 0
            ? CGVector(dx: -displacement.dx / distance, dy: -displacement.dy / distance)
            : CGVector(dx: 1, dy: 0)
        let radius = min(distance / .pi, min(paper.width, paper.height) * 0.085)
        let arcLength = CGFloat.pi * radius
        // At the grabbed point the travel along the paper is (distance + arcLength) / 2.
        // Its projection after the half-circle is arcLength - 2 * travel, exactly -distance.
        let crease = -(distance + arcLength) / 2
        let depthRange = max(viewport.width, viewport.height)
        let materialCoordinate: (CGPoint) -> CGFloat = { point in
            (point.x - anchor.x) * normal.dx + (point.y - anchor.y) * normal.dy
        }

        func vertex(_ point: CGPoint) -> Vertex {
            let coordinate = materialCoordinate(point)
            let travel = coordinate - crease
            let projected: CGFloat
            let elevation: CGFloat
            let facing: CGFloat
            if travel <= 0 || radius == 0 {
                projected = coordinate
                elevation = 0
                facing = 1
            } else if travel < arcLength {
                let angle = travel / radius
                projected = crease + radius * sin(angle)
                facing = cos(angle)
                elevation = radius * (1 - facing)
            } else {
                projected = crease + arcLength - travel
                elevation = 2 * radius
                facing = -1
            }
            let movement = projected - coordinate
            let x = point.x + normal.dx * movement
            let y = point.y + normal.dy * movement
            return Vertex(positionAndNormal: SIMD4(Float(2 * x / viewport.width - 1),
                                                  Float(1 - 2 * y / viewport.height),
                                                  Float(0.5 - elevation / depthRange), Float(facing)),
                          textureCoordinate: SIMD2(Float(point.x / viewport.width), Float(point.y / viewport.height)))
        }

        let topLeft = CGPoint(x: paper.minX, y: paper.minY)
        let topRight = CGPoint(x: paper.maxX, y: paper.minY)
        let bottomRight = CGPoint(x: paper.maxX, y: paper.maxY)
        let bottomLeft = CGPoint(x: paper.minX, y: paper.maxY)
        let outline = anchor.x == paper.minX
            ? [topLeft, topRight, bottomRight, bottomLeft, anchor]
            : [topLeft, topRight, anchor, bottomRight, bottomLeft]
        let coordinates = outline.map(materialCoordinate)
        let lower = coordinates.min() ?? 0
        let upper = coordinates.max() ?? 0
        // Slice parallel to the fold so even a very narrow bend has a well-sampled curve.
        // Zero is included as a slice, and the paper outline explicitly includes the grabbed point.
        let curve = (0...24).map { crease + arcLength * CGFloat($0) / 24 }
        let interior = Set(curve + [0]).filter { lower < $0 && $0 < upper }.sorted()
        let boundaries = [lower] + interior + [upper]
        var triangles: [Vertex] = []
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            let first = Self.clip(outline, distance: { materialCoordinate($0) - start })
            let strip = Self.clip(first, distance: { end - materialCoordinate($0) })
            guard strip.count >= 3 else { continue }
            let origin = vertex(strip[0])
            for index in 1..<strip.count - 1 {
                triangles.append(origin)
                triangles.append(vertex(strip[index]))
                triangles.append(vertex(strip[index + 1]))
            }
        }
        vertices = triangles
        anchorVertex = vertex(anchor)
    }

    private static func clip(_ polygon: [CGPoint], distance: (CGPoint) -> CGFloat) -> [CGPoint] {
        guard var previous = polygon.last else { return [] }
        var result: [CGPoint] = []
        var previousDistance = distance(previous)
        for point in polygon {
            let currentDistance = distance(point)
            if (previousDistance < 0) != (currentDistance < 0), previousDistance != 0, currentDistance != 0 {
                let fraction = previousDistance / (previousDistance - currentDistance)
                result.append(CGPoint(x: previous.x + fraction * (point.x - previous.x),
                                      y: previous.y + fraction * (point.y - previous.y)))
            }
            if currentDistance >= 0 { result.append(point) }
            previous = point
            previousDistance = currentDistance
        }
        return result
    }
}
