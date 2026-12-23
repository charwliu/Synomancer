# SwiftCSS · 样式解析与计算

**状态**　第一阶段接口草案，平台与依赖见[共享基础层](../SwiftGraphicsCore/DESIGN.md)。从 [EBookStyles](../SwiftEBook/Sources/EBookStyles/EBookCSS.swift) 和 [SVGStyle](../SwiftMVG/Sources/SwiftMVG/SVGStyle.swift) 提取现有能力。支持范围以[书内 CSS 用例](../SwiftEBook/docs/CSS.md)及 SVG 回归为准。

## 1. 模块边界

首版一个 SwiftCSS 产品和同名 Target。下列分区先用目录隔离，避免客户端导入多个模块。所有分区只向下使用系统基础类型及 SwiftGraphicsCore。

| 分区 | 输入与输出 | 限制 |
| --- | --- | --- |
| CSSCore | UTF-8 文本 → token、声明、规则、来源区间 | 处理注释、转义、字符串和嵌套函数，保留未知规则以供诊断 |
| CSSValues → CSSCore | 声明 → 颜色、长度表达式、渐变、背景、边框和装饰值 | 保留单位、资源基址和未决百分比，无绘图对象 |
| CSSCascade → CSSCore、CSSValues | 样式表、元素视图、媒体环境 → 计算样式 | 按属性表处理简写、继承与初始值，无 DOM 所有权 |

[SwiftSVG](../SwiftSVG/DESIGN.md) 提供表现属性、实例树和 SVG 单位环境。[SwiftEBook](../SwiftEBook/DESIGN.md) 提供 XHTML、阅读偏好、字体注册、书包资源与分页上下文。[SwiftMVG](../SwiftMVG/DESIGN.md) 接收求值后的物理绘制参数。三者均不把宿主对象交给样式缓存。

## 2. 公开接口草案

以下为最小调用面。结果由库创建，使用者提供元素视图及资源标识。样式表按传入顺序排列。

```swift
import SwiftGraphicsCore

public enum CSSError: Error { case limitExceeded, invalidEnvironment, unsupported(String) }
public enum CSSProfile: Sendable { case xhtml, svg }
public enum CSSOrigin: Sendable { case userAgent, user, author }
public protocol CSSElementTree: Sendable {
    associatedtype ID: Hashable & Sendable
    func name(_ id: ID) -> (namespace: String?, local: String)
    func attribute(_ local: String, namespace: String?, of id: ID) -> String?
    func parent(_ id: ID) -> ID?
    func children(_ id: ID) -> [ID]
    func presentation(_ id: ID) -> [String: String]
}
public enum CSSFontSource: Sendable {
    case local(String)
    case url(reference: String, base: String, format: String?)
}
public struct CSSFontFaceRule: Sendable {
    public let family: String
    public let sources: [CSSFontSource]
    public let descriptors: [String: String]
}
public struct CSSSheet: Sendable {
    public init(_ text: String, source: String, origin: CSSOrigin = .author) throws { fatalError() }
    public func expandingImports(_ resolve: (String, String) throws -> CSSSheet?) throws -> CSSSheet { fatalError() }
    public var diagnostics: [String] { fatalError() }
    public var imports: [(reference: String, media: String, byteOffset: Int)] { fatalError() }
}
public enum CSSColor: Sendable { case currentColor, srgb(SRGBA) }
public struct CSSLength: Sendable {
    public func resolve(basis: Double, em: Double, rem: Double, viewport: Size2D)
        throws -> Double { fatalError() }
}
public struct CSSStyle: Sendable {
    public func fontDescriptor(inheriting parent: FontDescriptor) throws -> FontDescriptor { fatalError() }
    public func color(_ property: String) -> CSSColor? { fatalError() }
    public func length(_ property: String) -> CSSLength? { fatalError() }
    public subscript(_ property: String) -> (tokens: String, source: String)? { fatalError() }
}
public struct CSSCascade: Sendable {
    public init(sheets: [CSSSheet], profile: CSSProfile, viewport: Size2D) throws { fatalError() }
    public var activeFontFaces: [CSSFontFaceRule] { fatalError() }
    public func style<T: CSSElementTree>(for id: T.ID, in tree: T,
        inheriting parent: CSSStyle? = nil) throws -> CSSStyle { fatalError() }
}
```

### 求值顺序

1. 每份样式表独立解析命名空间和相对地址。expandingImports 按 imports 的原始位置递归展开有效导入，回调接收来源基址与引用，返回宿主预取的表或 nil（缺失并记录诊断），保留媒体条件、来源和重复出现的位置。仅当前递归链判环。宿主用展开后的表序列创建 CSSCascade，层叠器按视口判定媒体条件。字体声明、URL 和资源下载由宿主处理。
2. 匹配原始元素树，children 排除文本和注释，包含隐藏节点。支持类型、类、ID、属性、后代、子级和兄弟关系。SVG use 的实例根限定选择器作用域，继承父样式可来自实例宿主。不得用可见绘制次序替代元素次序。
3. 先展开简写并保留重要性。普通规则来源优先级从低到高为 UA、用户、作者，重要规则高于普通规则且来源逆序。同来源同重要性内先比较内联声明、选择器权重，再按源序。SVG 表现属性置于作者规则之前，权重为零。内联 style 从元素属性读取。随后处理 inherit、initial、unset、默认继承和 currentColor。color 本身的 currentColor 使用继承色。
4. 计算值仍可含相对量。CSSLength 的 basis 由属性指定，50% 在 400 宽的包含块内为 200，在 120 宽的 SVG 用户视口内为 60。缺少基准时推迟调用。绝对单位以 96 CSS px/in 换算，设备倍率不进入样式。颜色共用 SRGBA，复杂渐变保留色标、重复方式和插值空间，最终端点与色标位置到盒尺寸确定后计算。
5. 类型访问器返回 nil 表示没有该类型的值，调用方须检查原始 token，区分缺省和暂不支持的合法值。首版复杂值通过带来源的 token 交给已有适配器，后续迁移渐变、背景层、边框和文字装饰时增加类型化访问器。表格边框冲突、行盒、字体回退和绘制顺序由宿主决定。

### 样式源码与正文索引

CSSSheet.imports 的 byteOffset 仅指原样式表 UTF-8 字节位置。它和声明诊断均不进入正文坐标。需要跨模块展示源码范围时使用该表独立的 TextIndexMap 与 .utf8。转义、换行归一化和生成内容由生产者保留单独的投影。样式分段在宿主文本域中使用 TextRange，跨节点组合字符必须在完整逻辑文本上分段，不能按样式边界重新计算字素。SwiftCSS 不生成 GlyphCluster。

### 字体与画刷的交接

- activeFontFaces 按有效媒体条件及源序返回 @font-face 声明，保留 src 候选顺序、基址、格式和字重范围等描述符。宿主决定 local 访问策略，完成书内 URL 校验、解混淆、解码、字符范围筛选和作用域注册。SwiftCSS 不读取字节或持有字体实例。
- fontDescriptor 将已层叠的家族列表、相对字重、宽度、倾角和轴设置转换为共享匹配请求。根元素传入宿主默认描述。斜体与倾斜体区别、OpenType 特性和语言等未被草案字段覆盖的信息保留在原样式，无法等价转换时继续原路径。字号与行高独立计算，ex 和 ch 由宿主查实际字体度量。字体替换只使依赖它的使用值、排版与绘制失效。
- CSS 背景和边框在宿主确定物理盒、色标和单位后转换为共享 Brush、StrokeStyle 与 Paint。多层背景、边框冲突和文字装饰的绘制顺序留在上层。纯颜色变化应复用文字定位。模块不导入 SwiftGraphicsCoreCT、CoreText 或 Metal。

## 3. 失败、缓存与验收

- 非法声明按 CSS 恢复边界跳过并记录来源与偏移。未知选择器不得退化为通配符。遇影响可见输出且无法等价转换的值，适配器报告 unsupported。限制输入字节、嵌套、规则数、导入链及匹配工作量，耗尽即失败。长循环检查任务取消，禁止发布半成品。树必须有限无环，遍历仍受工作量限制。
- 宿主拥有缓存。解析键包括内容修订、来源基址和来源级别。层叠键另含有序样式表版本、树与实例修订、元素、父样式、profile、媒体视口和阅读偏好。使用值另含字体和百分比基准。仅滚动或改变绘制倍率复用计算结果。
- 先提取颜色和长度，再迁移声明、选择器及层叠，最后迁移复杂值。每步在 macOS 和 iPad 模拟器对照两套原实现。覆盖转义 URL、同名不同目录、循环导入、命名空间、隐藏兄弟、行内与重要规则、媒体切换、字体变化、渐变透明边界及超限取消。对照计算值与来源，再核对电子书页界、文字可见性、命中和 SVG 像素。差异需有明确预期和独立断言。
