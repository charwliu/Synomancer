# SwiftSVG · 静态 SVG 解析与场景

**状态**　第一阶段设计草案。沿用[共享层的平台与依赖约定](../SwiftGraphicsCore/DESIGN.md)。合并 [SwiftMVG 静态入口](../SwiftMVG/Sources/SwiftMVG/SVGDocument.swift) 与 [SwiftEBook 书内 SVG](../SwiftEBook/docs/SVG.md) 的共同逻辑。首版处理静态内容，禁用脚本、动画、网络及任意文件读取。

## 1. 模块与产品

| Target / 产品 | 直接依赖 | 负责 |
| --- | --- | --- |
| SwiftSVG | SwiftGraphicsCore、[SwiftCSS](../SwiftCSS/DESIGN.md)、Foundation、XML 解析服务 | 不可变文档、场景与绘制访问接口 |
| SVGSystemRenderer | SwiftSVG、SwiftGraphicsCore、SwiftGraphicsCoreCG、SwiftGraphicsCoreCT、CoreGraphics、CoreText、ImageIO | 同步系统绘制和平台资源解析 |

SwiftSVG 内部按 SVGCore（XML、ID、引用）、SVGGeometry（路径、变换、viewBox）、SVGStyles（样式、画刷）、SVGRendering（场景与交互几何）划分目录。核心不接触 CGContext、CGPath、Metal、书包或页面调度。系统后端可单独链接。[SwiftMVG](../SwiftMVG/DESIGN.md) 内的适配器读取场景，不向本包注册全局设备。两端共享同一份场景，后端不得再次解析 XML、匹配选择器或调整字形位置。

## 2. 公开接口草案

```swift
import Foundation
import SwiftGraphicsCore
import SwiftCSS

public enum SVGError: Error {
    case invalidDocument, invalidGeometry, forbiddenResource, cyclicReference
    case missingResource(String), unsupported(String), limitExceeded
}
public struct SVGResource: Sendable {
    public let bytes: Data
    public let revision: String
    public init(bytes: Data, revision: String) { self.bytes = bytes; self.revision = revision }
}
public struct SVGDocument: Sendable {
    public init(data: Data, source: String) throws { fatalError() }
    public var references: [String] { fatalError() }
    public func scene(viewport: Size2D? = nil, sheets: [CSSSheet] = [],
        resources: [String: SVGResource] = [:], text: (any SVGTextProvider)? = nil)
        throws -> SVGScene { fatalError() }
}
public protocol SVGTextProvider: Sendable {
    func layout(_ request: SVGTextRequest) throws -> TextSnapshot
}
public struct SVGTextRequest: Sendable {
    public let input: SwiftGraphicsCore.TextRange
    public let style: CSSStyle
    public let positions: [(point: SwiftGraphicsCore.TextRange, position: Point2D)]
}
public struct SVGScene: Sendable {
    public var bounds: Rect2D { fatalError() }
    public var commands: [SVGCommand] { fatalError() }
    public var resources: [String: SVGResource] { fatalError() }
    public func hitTest(_ point: Point2D) -> (node: String, link: String?)? { fatalError() }
}
public enum SVGCommand: Sendable {
    case push(Affine2D), pop
    case path([PathElement2D], paint: Paint)
    case glyphs(TextSnapshot, paint: Paint)
    case image(key: String, frame: Rect2D)
}
```

这是可独立验证的最小场景子集。下表所列载荷在替换对应入口前必须补齐并经客户端验证。新指令引入前，无法完整表示的场景抛出 unsupported，保留原实现。禁止以最小子集作为切换标准。

| 扩展 | 需冻结的语义 |
| --- | --- |
| 画刷与描边 | 共享 Paint 覆盖的值须完成录制与系统绘制对照。另补图案引用、对象包围盒映射与非缩放描边 |
| 分组与特效 | 成对入栈出栈、组透明度、裁剪规则、蒙版类型、滤镜区域与输入、marker 方向、所需离屏边界 |
| 文字与交互 | 多段 tspan、相对定位、基线、路径文字、文字装饰、源节点及实例 ID、字符簇与链接区域查询 |
| 内联与资源 | 规范化树输入、外围 XHTML 选择器上下文与继承样式、每条引用的基址、嵌套资源修订、固有尺寸查询 |

### 系统后端

```swift
import CoreGraphics
import SwiftSVG

public enum SVGSystemRenderer {
    public static func draw(_ scene: SVGScene, in context: CGContext) throws { fatalError() }
}
```

调用者提供已映射到左上原点、向右向下的上下文。后端通过 SwiftGraphicsCoreCG 转换值，保存并恢复绘制状态。先检查全部能力、字体和图片。需要原子发布时使用宿主离屏目标，发生错误丢弃该目标，恢复状态无法撤销已写像素。

## 3. 生命周期与安全

1. XML 解析保留节点顺序和命名空间。拒绝 DTD、实体声明、脚本和事件属性，关闭外部实体解析。ID 引用按文档隔离，use 按实例创建选择器作用域，用当前引用链判环。不同实例可重复使用同一定义。
2. source 是不透明基址。references 列出待宿主处理的引用。默认仅允许片段与受限内嵌资源。书内适配器规范化并校验基址和路径后提供只读资源表，键为相对于 source 规范化后的完整引用，嵌套资源按各自基址解析，禁止越出书包。资源先异步预取，场景构造不做 I/O。链接作为命中结果返回，不自动打开。
3. 先确定视口，按宽高、viewBox 比例及既有 300×150 缺省规则处理独立文档，再解算 preserveAspectRatio、嵌套视口和媒体条件。百分比使用属性对应的视口或对象包围盒。CSS 渐变函数由 SwiftCSS 解释，SVG 渐变节点、href 继承和坐标映射归 SwiftSVG。
4. 文字由注入的服务定位。需要文字而无服务时明确失败。SVGTextProvider 返回共享 TextSnapshot，以实际 FontID 绑定 FontSnapshot。系统回退字体也在定位后封存，禁止从图片资源表或名称重建字体。服务按请求应用 x/y，SwiftSVG 再处理锚点、基线和路径变换。服务返回的 mapping.coverage 必须等于 request.input，来源沿用原域和请求单位，命中与两个后端共用最终变换。隐藏节点保留选择器位置，命中按裁剪后的可交互几何和逆绘制顺序计算。出版物位置映射由 SwiftEBook 保存。
5. 默认独立入口沿用 16 MiB UTF-8、XML 和引用各 96 层、节点与绘制访问各 10 万、图片合计 16 Mi 像素的上限。书内路径同时受章节预算约束。图案展开、离屏像素及滤镜中间结果计入预算，分配前检查乘加溢出。长循环检查取消，失败不发布部分场景。
6. 文档缓存绑定来源与内容修订。场景键另含视口、样式与继承环境、资源和字体修订、文字服务版本。仅改变显示倍率复用场景，设备纹理按倍率另存。上层持有缓存和资源租约，场景不持有服务或上下文。

### 文字与样式适配

SVGTextRequest.input 指向空白处理后的逻辑文本。跨 tspan 的片段共用 TextIndexMap，保留 XML 节点到文本的映射。positions 用同域同单位的空范围标出可寻址字符起点，按逻辑序绑定绝对基线位置。服务通过 TextMapping 将它们映射到簇并应用一次，禁止用字形序号消费位置数组。跨簇定位无法等价表达时报告 unsupported。链接与选区通过 sources 反查并扩展到字素边界，保留双向亲和性。切片取局部字符串交给平台时只回加一次起点。SwiftSVG 负责生成请求和后续锚点、路径调整，不能再次累加已应用的位置。系统产品可使用 SwiftGraphicsCoreCT 实现服务，已排版的书内文字通过同一作用域提取。核心只接收值与字体租约。一个场景内的文字使用同一注册作用域。画刷按用户坐标绑定到路径或文字命令，不能改变快照中的字形序列。透明度组、marker 和滤镜保留场景级顺序。录制端直接使用 SVGScene、TextSnapshot 与 Paint。

## 4. 迁移验收

先提取 XML 和几何，再接 CSS 与简单场景，然后补齐书内特效、文字和系统绘制，最后切换 MVG 录制。每步分别对照原入口。macOS 和 iPad 模拟器运行以下用例。

- 独立 SVG、内联 SVG、固定页与嵌入图片分别覆盖视口变化、复用、旋转、渐变、图案、遮罩、滤镜和文字。几何、命中、字形顺序及来源逐项核对。真实 tiger.svg 配合独立路径坐标和色值断言，避免两端共享错误。
- 对同一场景比较系统与 Metal 的整页、局部输出，固定色域和倍率，逐样本记录容差、差异区域及后端。预期原生绘制的用例不得通过回退计为成功。不支持的组按[电子书回退规则](../SwiftEBook/DESIGN.md)处理。
- 恶意引用、超深嵌套、取消、字体缺失和超预算须明确失败。缓存测试分别改变视口、资源与倍率，记录解析次数、重复绘制耗时和峰值内存。独立客户端验证系统路径不导入 SwiftMVG。
