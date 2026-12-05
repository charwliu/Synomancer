import CoreGraphics

#if !READER_LIBRARY_TESTS
@main
#endif
struct ReaderPageCurlMeshTests {
    static func main() {
        precondition(MemoryLayout<ReaderPageCurlMesh.Vertex>.stride == 32)
        let viewport = CGSize(width: 1376, height: 940)
        let papers = [
            CGRect(origin: .zero, size: viewport),
            CGRect(x: 326, y: 40, width: 720, height: 860),
            CGRect(x: 48, y: 80, width: 1280, height: 780)
        ]
        var maximumError = 0.0
        var frames = 0
        for paper in papers {
            for left in [true, false] {
                let sign: CGFloat = left ? 1 : -1
                for height in [0.01, 0.25, 0.50, 0.75, 0.99] {
                    let anchor = CGPoint(x: left ? paper.minX : paper.maxX, y: paper.minY + paper.height * height)
                    let path: [CGSize] = [
                        .zero,
                        .init(width: 2, height: 1),
                        .init(width: 126, height: -65),
                        .init(width: 332, height: 97),
                        .init(width: 332, height: 97),
                        .init(width: 106, height: 72),
                        .init(width: 2, height: 0),
                        .init(width: 0, height: -57),
                        .init(width: -7, height: 17),
                        .zero
                    ]
                    for delta in path {
                        let finger = CGPoint(x: anchor.x + sign * delta.width, y: anchor.y + delta.height)
                        let mesh = ReaderPageCurlMesh(viewport: viewport, paper: paper, anchor: anchor, touch: finger)
                        precondition(!mesh.vertices.isEmpty && mesh.vertices.count.isMultiple(of: 3))
                        let drawn = mesh.vertices.filter { $0.textureCoordinate == mesh.anchorVertex.textureCoordinate }
                        precondition(!drawn.isEmpty, "The submitted mesh must contain the original material anchor")
                        for vertex in drawn {
                            let clip = vertex.positionAndNormal
                            let x = (Double(clip.x) + 1) * viewport.width / 2
                            let y = (1 - Double(clip.y)) * viewport.height / 2
                            let error = hypot(x - finger.x, y - finger.y)
                            precondition(error <= 1, "Rendered material point missed the finger by \(error) pt")
                            maximumError = max(maximumError, error)
                        }
                        if delta.width > 20 {
                            precondition(mesh.vertices.contains { $0.positionAndNormal.w < 0 })
                            precondition(mesh.vertices.contains { (0..<1).contains($0.positionAndNormal.w) })
                        }
                        frames += 1
                    }
                }
            }
        }
        let thresholds = ReaderPageTurnMotion.SlideThresholds(release: 0.35, earlyMovingRight: 0.60, earlyMovingLeft: 0.70)
        for width: CGFloat in [320, 900, 1376, 1750] {
            let release = width * thresholds.release
            let right = width * thresholds.earlyMovingRight
            let left = width * thresholds.earlyMovingLeft
            for movingRight in [true, false] {
                let early = movingRight ? right : left
                precondition(thresholds.action(distance: release.nextDown, width: width, movingRight: movingRight, released: true) == .rebound)
                precondition(thresholds.action(distance: release, width: width, movingRight: movingRight, released: true) == .complete)
                precondition(thresholds.action(distance: early.nextDown, width: width, movingRight: movingRight, released: false) == .follow)
                precondition(thresholds.action(distance: early, width: width, movingRight: movingRight, released: false) == .follow)
                precondition(thresholds.action(distance: early.nextUp, width: width, movingRight: movingRight, released: false) == .complete)
                precondition(thresholds.action(distance: early, width: width, movingRight: movingRight, released: true) == .complete)
                precondition(thresholds.action(distance: 20, width: width, movingRight: movingRight, released: true) == .rebound)
            }
            let between = (left + right) / 2
            precondition(thresholds.action(distance: between, width: width, movingRight: true, released: false) == .complete)
            precondition(thresholds.action(distance: between, width: width, movingRight: false, released: false) == .follow)
        }
        print("Page turns: \(frames) projected meshes, maximum anchor error \(maximumError) pt, and independent Mac thresholds passed")
    }
}
