# SwiftEBook · 共享文本与定位接口草案

本文件规定[主设计](DESIGN.md)下一主版本的文本、命中与绘制输入。所有调用方直接依赖[共享核心](../SwiftGraphicsCore/DESIGN.md)。出版物层负责文档身份和原文投影，排版层生成 TextSnapshot，系统与 [MVG](../SwiftMVG/SHARED-API.md) 后端使用同一份结果。运行时源码接口与磁盘记录分开版本化。

```swift
import SwiftGraphicsCore

public struct EBookSpan: Sendable {
    public let spine: Int
    public let range: SwiftGraphicsCore.TextRange
    public init(spine: Int, range: SwiftGraphicsCore.TextRange) throws { fatalError() }
}
public enum EBookLocation: Sendable {
    case text(point: EBookSpan, affinity: TextAffinity)
    case fixed(spine: Int, normalized: Point2D)
}
public struct EBookSelection: Sendable {
    public let spans: [EBookSpan]
    public init(spans: [EBookSpan]) throws { fatalError() }
}
public struct EBookTextFragment: Sendable {
    public let text: TextSnapshot
    public let paint: Paint
    public let toPage: Affine2D
    public init(text: TextSnapshot, paint: Paint, toPage: Affine2D) throws { fatalError() }
}
public protocol EBookTextProjection: Sendable {
    func logicalRanges(for layoutRange: SwiftGraphicsCore.TextRange) throws -> [EBookSpan]
    func layoutRanges(for span: EBookSpan) throws -> [SwiftGraphicsCore.TextRange]
    func hitTest(_ pagePoint: Point2D) throws -> EBookLocation?
}
```

## 映射链

1. 文档会话按出版物修订、版本和书脊项管理逻辑 TextIndexMap。每个 EBookSpan 必须绑定该项当前的逻辑域。位置用空范围，非空选区按书脊、逻辑偏移排序，跨章分段。跨单位先精确换算，跨域必须走投影；错误修订不能复用索引。固定页归一化位置验证在单位方框内。
2. 格式层在解码实体、折叠空白和重组节点时保存双向投影，见[原文坐标](docs/PublicationCore.md)。章节逻辑域与带属性排版域可不同。排版层仅对同一文本换算单位。增删、正规化、注音、附件及合成断字需要单独的多段投影。合成字形定位到真实源锚点，不增加正文长度。CFI、KF8 和 MOBI 原始位置不可直接作为逻辑偏移。
3. Core Text 只在平台桥内读写原生 UTF-16。宿主传入排版字符串的完整映射，切片与整行分别核对基准。输出 caret、cluster 和 coverage 的单位由请求确定。跨字体连字、竖排、RTL 和同一字素跨样式均保留实际位置。显示片段强持有字体租约，交互片段必须有 mapping。
4. 点击时逆变换到文字坐标，先找实际插入点或字形簇，再投影到章节，按字素与亲和性消歧。拖选按逻辑序向外扩到完整字素。高亮反向投影到所有相交片段，经 clusters 取可见几何，不能将不连续命中合成一个包围盒。朗读、搜索、复制和无障碍共用投影。视觉顺序不能决定选区端点。
5. EBookMVGRenderer 直接将片段的 toPage、text、paint 交给 MVGContext，变换只应用一次。系统路径保持独立，后端能力不足时按完整显示单元切换系统绘制。删除旧的 EBookAffinity、裸 utf16 位置构造器、重复簇模型和旧 MVG 录制协议，禁止兼容包装、重载或别名。

## 存储与验收

新定位记录保存 schemaVersion、出版物修订与版本、spineID、原文锚点、逻辑域起算规则、单位、偏移和亲和性。固定页保存归一化点。禁止序列化映射对象、进程标识和字形序号。加载时先验证修订和书脊身份，再在同一逻辑文本上构造范围。不同修订按原文锚点和引文重新定位，歧义或失效须显式报告。

旧记录仅由存储迁移器读取。其 utf16 对应原章节逻辑域，验证合法边界后再换算。迁移成功并往返核对后才原子写入新记录，失败保留旧数据。迁移不引入旧 API。书签、高亮、笔记、朗读和续读分别测试旧记录、跨章范围、空章和内容修订变化。新客户端仅用显式单位和共享类型，负向测试确认旧源码无法通过编译。
