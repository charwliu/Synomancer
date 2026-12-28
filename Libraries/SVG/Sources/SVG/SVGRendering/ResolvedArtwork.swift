/**
 * @file ResolvedArtwork.swift
 * @brief 提供从宿主已解析填充几何体直接构造纯绘制 `SVGScene` 的 SPI 初始化入口。
 */

import GraphicsCore

extension SVGScene {
    /**
     * @brief 从宿主已解析的几何路径列表构造纯绘制投影场景。
     *
     * 语义树仍由宿主保留，生成的场景仅包含单次压栈与若干纯色填充路径命令，不含命中区域或无障碍节点。
     *
     * @param source 场景来源文档标识。
     * @param node 实例对应的节点标识。
     * @param useChain `<use>` 实例引用链。
     * @param bounds 场景视口边界矩形。
     * @param fills 待绘制的纯色填充路径列表（每项包含路径元素、sRGBA 颜色与填充规则）。
     * @throws 当任务被取消或构造画笔/空资源表失败时抛出错误。
     */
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
        let empty = try ResourceTable(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        self.init(viewport: bounds, stream: commands, nearestImages: [], resourceTable: empty, regions: [], labels: [],
                  surfaceLimit: try SVGLimits().surfaceBytes, table: [:])
    }
}
