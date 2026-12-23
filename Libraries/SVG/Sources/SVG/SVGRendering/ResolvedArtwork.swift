import GraphicsCore

extension SVGScene {
    /// Paint-only projection of host-resolved geometry. The host retains the semantic tree.
    @_spi(EBook) public init(source: String, node: String, useChain: [String], bounds: Rect2D,
                             fills: [(path: [PathElement2D], color: SRGBA, rule: FillRule)]) throws {
        try Task.checkCancellation()
        let instance = SVGInstance(source: source, node: node, useChain: useChain)
        var commands: [SVGCommand] = [.push(instance, .identity)]
        for fill in fills {
            let paint = try Paint(fill: .solid(fill.color), rule: fill.rule)
            commands.append(.path(fill.path, paint: paint, nonScalingStroke: false))
        }
        commands.append(.pop)
        let empty = try ResourceSnapshot(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        self.init(viewport: bounds, stream: commands, snapshot: empty, regions: [], labels: [],
                  surfaceLimit: 0, table: [:])
    }
}
