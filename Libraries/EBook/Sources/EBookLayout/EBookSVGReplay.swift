/**
 * @file EBookSVGReplay.swift
 * @brief 定义静态 SVG 矢量场景的构建、路径转换及同步重放任务局部回调。
 */

import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
@_spi(EBook) import SVG

/**
 * @brief 管理单次同步页面绘制（含嵌套表格与内联图像）作用域内的共享 `SVGScene` 重放与构建。
 */
package enum EBookSVGReplay {
    /// @brief 将 `SVGScene` 绘制到目标 Core Graphics 上下文的回调类型。
    package typealias Draw = @Sendable (SVGScene, CGContext) throws -> Void

    /// @brief 绑定到当前同步页面绘制任务局部作用域的 SVG 重放回调；未设置时回退到原生路径。
    @TaskLocal package static var draw: Draw?

    /**
     * @brief 使用当前任务局部的 `draw` 回调重放给定的 `SVGScene`。
     *
     * @param scene 待重放的共享矢量场景；为 `nil` 时直接返回 `false`。
     * @param context 目标 Core Graphics 绘制上下文。
     * @return 成功重放或因任务取消中止时返回 `true`；无回调、无场景或后端准备失败需回退时返回 `false`。
     */
    static func replay(_ scene: SVGScene?, in context: CGContext) -> Bool {
        guard let scene, let draw else { return false }
        do {
            try draw(scene, context)
            return true
        } catch is CancellationError {
            return true
        } catch {
            // The system backend prepares the complete plan before painting.
            return false
        }
    }

    /**
     * @brief 标识共享 `SVGScene` 对应的源文档与节点溯源信息。
     */
    struct Origin {
        /// @brief 源文档或外部 SVG 资源的规范路径。
        let source: String
        /// @brief 目标 SVG 元素在文档树中的节点标识。
        let node: String
        /// @brief 展开 `<use>` 引用链经过的节点标识序列。
        let useChain: [String]
    }

    /**
     * @brief 将 SVG `d` 路径数据字符串解析并转换为 Core Graphics `CGPath`。
     *
     * @param data SVG 路径数据文本。
     * @return 转换生成的 `CGPath`。
     * @throws 路径语法非法或几何转换失败时抛出错误。
     */
    static func path(_ data: String) throws -> CGPath {
        try GraphicsCG.path(SVGDocument.pathData(data))
    }

    /**
     * @brief 将固定版式中的纯色矢量图层尝试转换为可复用的共享 `SVGScene`。
     *
     * 描边已在页面坐标中轮廓化；转换严格保持 `vector.order` 绘制顺序，
     * 若任一部分依赖出版物自定义画刷（如渐变、图案、标记或抗锯齿开关）则整层放弃并返回 `nil`。
     *
     * @param vector 固定版式解析出的矢量绘制描述。
     * @param origin 矢量节点所属的文档与 `<use>` 引用链溯源信息。
     * @param remaining 剩余允许转换的路径指令预算，成功构建时会扣减实际消耗量。
     * @return 转换成功的 `SVGScene`；超预算或存在不兼容绘制属性时返回 `nil`。
     * @throws 路径或颜色/矩形转换为 `GraphicsCore` 表示失败时抛出错误。
     */
    static func artwork(_ vector: EBookFixedPage.Vector, origin: Origin,
                        remaining: inout Int) throws -> SVGScene? {
        guard remaining > 0, vector.markers.isEmpty, !vector.bounds.isEmpty else { return nil }
        var fills: [([PathElement2D], SRGBA, FillRule)] = []
        var budget = remaining
        for operation in vector.order {
            let part: EBookFixedPage.Vector.Paint?
            let rule: FillRule
            switch operation {
            case .fill:
                part = vector.fill
                rule = vector.fillRule == .evenOdd ? .evenOdd : .nonZero
            case .stroke:
                part = vector.stroke
                rule = .nonZero
            case .markers: continue
            }
            guard let part else { continue }
            if case .empty = part.source { continue }
            guard case .color(let color) = part.source, part.antialiasesEdges == nil else { return nil }
            let path = try GraphicsCG.path(part.path)
            guard path.count <= budget else { return nil }
            budget -= path.count
            fills.append((path, try GraphicsCG.color(color), rule))
        }
        guard !fills.isEmpty else { return nil }
        // Pad the clip so fractional antialiased edges are covered only once.
        let bounds = try GraphicsCG.rect(vector.bounds.integral.insetBy(dx: -1, dy: -1))
        let scene = try SVGScene(source: origin.source, node: origin.node, useChain: origin.useChain,
                                 bounds: bounds, fills: fills)
        remaining = budget
        return scene
    }
}
