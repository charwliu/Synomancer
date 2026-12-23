# SwiftGraphicsCore · 共享颜色与几何

**状态**　第一阶段设计草案。以下三个新包均面向 Swift 6、macOS 14、iOS 17。文档中的 Swift 片段用于检查类型和调用方向，fatalError 代表待实现的方法体。尚未创建清单或冻结接口。

## 包边界

一个包提供两个独立产品及同名 Target。SwiftGraphicsCore 仅依赖 Swift 标准库，内部按 Color、Geometry 分目录。SwiftGraphicsCoreCG → SwiftGraphicsCore、CoreGraphics，集中管理 Apple 类型转换。公共值不可变、Sendable，无设备、缓存和全局颜色环境。下表也是五包的目标依赖清单，每行列直接本地包依赖。

| 包 | 依赖 | 入口 |
| --- | --- | --- |
| SwiftGraphicsCore | 无 | 颜色、仿射与盒几何 |
| [SwiftCSS](../SwiftCSS/DESIGN.md) | SwiftGraphicsCore | CSS 语法、值、层叠 |
| [SwiftSVG](../SwiftSVG/DESIGN.md) | SwiftGraphicsCore、SwiftCSS | 静态场景、系统绘制 |
| [SwiftMVG](../SwiftMVG/DESIGN.md) | SwiftGraphicsCore、SwiftSVG | 现有 SVGDocument 入口和场景录制 |
| [SwiftEBook](../SwiftEBook/DESIGN.md) | SwiftGraphicsCore、SwiftCSS、SwiftSVG、可选 SwiftMVG | 书内环境、排版与后端选择 |

SwiftPM 以包为单位检查环。SVG 到 MVG 的转换随 SwiftMVG 分发，禁止 SwiftSVG 反向引用它。可选指 Target 链接关系，启用本地包依赖后 SwiftPM 仍可能解析清单。系统阅读客户端必须能在不链接 Metal 绘制产品的情况下构建。

## 公开接口草案

```swift
public struct Point2D: Sendable, Hashable {
    public let x, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public struct Size2D: Sendable, Hashable {
    public let width, height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}
public struct Rect2D: Sendable, Hashable {
    public let origin: Point2D
    public let size: Size2D
    public init(origin: Point2D, size: Size2D) { self.origin = origin; self.size = size }
}
public struct Affine2D: Sendable, Hashable {
    public let a, b, c, d, tx, ty: Double
    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }
}
public enum PathElement2D: Sendable, Hashable {
    case move(Point2D), line(Point2D), quad(Point2D, Point2D)
    case cubic(Point2D, Point2D, Point2D), close
}

public enum GraphicsValueError: Error { case nonFinite, outOfRange, singular }
public struct SRGBA: Hashable, Sendable {
    public let components: SIMD4<Double>
    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) throws { fatalError() }
    public func interpolated(to other: SRGBA, fraction: Double) throws -> SRGBA { fatalError() }
}
public enum Geometry64 {
    public static func compose(_ outer: Affine2D, _ inner: Affine2D)
        throws -> Affine2D { fatalError() }
    public static func inverse(_ transform: Affine2D) throws -> Affine2D { fatalError() }
    public static func fittedRadii(in size: Size2D, topLeft: Size2D, topRight: Size2D,
        bottomRight: Size2D, bottomLeft: Size2D) throws
        -> (topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) { fatalError() }
}
```

- SRGBA 表示编码后的 sRGB 直通道，分量及插值参数范围为 0…1。非有限值和越界分别报错。CSS 在调用前按属性规则裁切。插值先预乘，插值后解除预乘，零透明度输出透明黑。透明红到不透明蓝的中点为 (0,0,1,0.5)。线性光、广色域或感知色空间插值保留原空间与算法，禁止先压到 sRGB 再插值。后端按目标格式做最终量化与预乘。
- 点按 x′ = ax + cy + tx、y′ = bx + dy + ty 映射。曲线控制点在前、终点在后，路径保持 Double 精度至后端局部化。列向量 compose(A,B) 先 B 后 A。检查输入和结果有限性，求逆遇奇异矩阵抛 singular。布局的零尺寸可表示，负尺寸或负半径报 outOfRange。
- 圆角按左上、右上、右下、左下传入。统一系数取 1 和四条边长除以各自相邻半径分量之和的最小值，忽略零分母。百分比和逻辑边方向由上层先解算。100×60 的盒子四角均为 (80,20) 时得到 (50,12.5)。
- 本层不解释 currentColor、CSS 单位、viewBox、路径语法或像素倍率。渐变色标排序和重复方式、文字、布尔路径、GPU 缓冲布局留在调用方。新增共享算法需有两个相同语义的调用点及独立测试。

## SwiftGraphicsCoreCG · 平台边界

```swift
import CoreGraphics
import SwiftGraphicsCore

public enum GraphicsCG {
    public static func point(_ value: CGPoint) throws -> Point2D { fatalError() }
    public static func point(_ value: Point2D) throws -> CGPoint { fatalError() }
    public static func size(_ value: CGSize) throws -> Size2D { fatalError() }
    public static func size(_ value: Size2D) throws -> CGSize { fatalError() }
    public static func rect(_ value: CGRect) throws -> Rect2D { fatalError() }
    public static func rect(_ value: Rect2D) throws -> CGRect { fatalError() }
    public static func transform(_ value: CGAffineTransform) throws -> Affine2D { fatalError() }
    public static func transform(_ value: Affine2D) throws -> CGAffineTransform { fatalError() }
    public static func path(_ value: CGPath) throws -> [PathElement2D] { fatalError() }
    public static func path(_ value: [PathElement2D]) throws -> CGPath { fatalError() }
    public static func color(_ value: CGColor) throws -> SRGBA { fatalError() }
    public static func color(_ value: SRGBA) throws -> CGColor { fatalError() }
}
```

- 所有通用转换在此实现。拒绝非有限数、负尺寸、null 和 infinite 矩形。逐段复制不可变路径，保留闭合和子路径顺序。颜色按显式 sRGB 空间转换，无法转换或超出目标范围时报错。坐标翻转、单位和缩放由宿主提供，桥接保持数值。
- SwiftCSS 和 SwiftSVG 核心不得导入 CoreGraphics 或 SwiftGraphicsCoreCG，也不能通过 Foundation 在公开声明中泄漏 CG 类型。独立构建纯 Swift 目标并检查导出接口。禁止通过重新导出 CoreGraphics 或将 CGPoint 换个名字隐藏依赖。
- 已冻结的 CGRect、Matrix64、CGContext 等入口保留。系统绘制、Core Text 字形提取、图像解码及旧 API 兼容层可直接调用平台 API，统一使用本模块转换。绘制策略和 CGContext 生命周期留在后端。按文件核对现有直接调用，再分批隔离，完全移除旧公开类型需单独评审主版本变更。
- 双端验证点、矩形、仿射、曲线路径往返及透明色、灰度、色域外输入。无损几何逐值比较，颜色按目标通道精度比较。

## 迁移门槛

先对照现有 SwiftMVG 的 RGBA、Point64、Matrix64 和 SwiftEBook 盒模型做双端测试。覆盖透明边界、无效输入、非交换矩阵、大坐标小位移、退化盒与非对称圆角。保持既有公开类型身份与初始化行为，转换发生在适配边界。随后依次迁移 CSS 值、SVG 场景、两个绘制后端。每步对照旧路径，失败时可以独立撤回该调用点。
