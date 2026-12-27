import GraphicsCore
import GraphicsCoreCG
import CoreGraphics
extension BookPath {
    private var native: CGPath { (try? GraphicsCG.path(elements)) ?? CGMutablePath() }
    private func converted(_ p: CGPath) -> BookPath { BookPath((try? GraphicsCG.path(p)) ?? []) }
    func flattened(threshold: Double) -> [PathElement2D] { converted(native.flattened(threshold: threshold)).elements }
    func union(_ path: BookPath) -> BookPath { converted(native.union(path.native)) }
    func intersection(_ path: BookPath) -> BookPath { converted(native.intersection(path.native)) }
    func subtracting(_ path: BookPath) -> BookPath { converted(native.subtracting(path.native)) }
    func normalized(using rule: FillRule) -> BookPath { converted(native.normalized(using: rule == .evenOdd ? .evenOdd : .winding)) }
}
