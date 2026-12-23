# SwiftMVG · 共享核心接口草案

本文件规定[主设计](DESIGN.md)下一主版本的绘制输入。依赖 [SwiftGraphicsCore](../SwiftGraphicsCore/DESIGN.md) 和 [SwiftSVG](../SwiftSVG/DESIGN.md)。不保留旧接口，不建立字体身份转换表。以下是跨包调用所需的最小接口，完整提交、图片、图层、缓存和预算 API 还需在冻结前一起验证。

```swift
import SwiftGraphicsCore
import SwiftSVG

public protocol MVGContext: AnyObject {
    var transform: Affine2D { get }
    func save() throws
    func restore() throws
    func concat(_ matrix: Affine2D) throws
    func clip(_ path: [PathElement2D], rule: FillRule) throws
    func draw(path: [PathElement2D], paint: Paint) throws
    func draw(text: TextSnapshot, paint: Paint) throws
    func draw(svg: SVGScene) throws
}
public struct DisplayList: Sendable {
    public var bounds: Rect2D { fatalError() }
}
public protocol MVGRecording: MVGContext {
    init(bounds: Rect2D) throws
    func finish() throws -> DisplayList
}
```

- 记录器直接读取共享 FontID、GlyphRun、FontSnapshot、Paint 和几何值。一个文字命令覆盖同一绘制样式，复杂装饰由上游按绘制顺序拆分。不得切断字形簇。finish 强持有实际资源租约，GPU 完成前不得释放。轮廓、位图、图集和像素相位按真实面与实例键缓存。无映射的已定位字形仍可绘制。
- SwiftGraphicsCoreCT 在上游提取行。MVG 不接收 CTLine、原始字符串或 UTF-16 偏移，不再提供字体注册、塑形、行布局和 Core Text 兼容入口。文字快照的 mapping 供宿主查询，编译及 Metal 重放只使用定位几何和字体资源。绘制缓存不能代替命中数据。不同编码单位描述同一绘制输入时必须得到相同像素。
- 删除旧 Point64、Matrix64、Path64、RGBA、Stroke64、TextDrawingMode、drawGlyphs 以及本地字体、画刷和字形模型。上游直接导入共享模块。SVG 解析由 SwiftSVG 完成，取消本地 SVGDocument 包装。图片与图案仍须具备独立的不可变资源表示，不能降为实色。录制前预检完整能力，错误整组撤销，无法表达的效果报告 unsupportedFeature。
- 保留空间索引、局部重放、异步 Metal、字形图集与硬预算的行为要求。旧基准程序仅用于采集迁移前输出。新包测试须证明旧类型限定名及旧方法无法编译。迁移所有调用点后删除旧实现，不提供双轨运行开关。
