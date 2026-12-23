# MVG

MVG 代表 Metal Vector Graphics。

独立 Swift 6 Package，支持 macOS 14 和 iOS 17 及以上。可在 Xcode 中添加本地包，也可以在宿主的 Package.swift 中使用 `.package(path: "Libraries/MVG")` 并将产品 `MVG` 加入目标依赖。运行需要 Metal 设备。

[共享核心设计](DESIGN.md) 与[九包接口契约](../GraphicsContracts.md) 规定目标接口。下文示例使用当前实现。已接入范围及差距见[实施进展](DESIGN.md#实施进展)。

## 记录与重放

`MVGRecorder` 实现 `MVGContext`。用 `draw(text:paint:)` 传入已定位的 `GraphicsCore.TextSnapshot`，将运行使用的字体同时登记到页面 `ResourceSnapshot`。用 `beginLayer(_:)` 与 `endLayer()` 包围需要一起混合的内容。`MVGLayer` 使用当前用户空间的边界，可指定组透明度、混合模式和透明度或亮度图片蒙版。

录制、裁剪、字形轮廓和描边使用 GraphicsCore 的 `[PathElement2D]`、`Point2D`、`FillRule`、`Affine2D`、`Rect2D`、`Paint` 和 `StrokeStyle`。显式声明这些类型的宿主需要添加 GraphicsCore 产品依赖并导入相应类型。点使用 `.init(x:y:)`。底层 VectorPath 仍使用局部 Float 坐标。

```swift
import MVG
import struct GraphicsCore.Rect2D

import struct GraphicsCore.ResourceSnapshot

func drawPage(resources: ResourceSnapshot, renderer: MVGRenderer) async throws -> RenderedTile {
    let recorder = try MVGRecorder(bounds: Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 200, height: 100)),
                                   resources: resources)
    try recorder.draw(path: [.move(.init(x: 12, y: 12)), .line(.init(x: 180, y: 12)),
                       .line(.init(x: 96, y: 88)), .close], paint: .init(fill: .solid(.init(0, 0, 0))))
    let list = try recorder.finish()
    let canvas = PixelRect(x: 0, y: 0, width: 400, height: 200)
    let options = RenderOptions(canvas: canvas, pageToPixels: .init(a: 2, b: 0, c: 0, d: 2, tx: 0, ty: 0),
                                region: canvas, background: .white)
    return try await renderer.render(list, options: options)
}
```

创建一次 `try MVGRenderer()` 并复用。记录器由单个任务使用，封存后可把同一份列表交给多个任务。宿主按一次打开分配作用域，使用 `ResourceSnapshot` 固定图片修订与字体。先排版全部文字，再为实际用到的字体取得租约。封存后可从 `list.resources` 查看直接引用的资源，子列表独立持有各自的快照。整页与局部入口均自动编译，也可以提前调用 `compile`。用 `bindFragmentTexture(to:index:)` 绑定结果，保留返回值到最后一次采样完成。已支持外部命令缓冲区，可直接导出 Core Text 的实际字形，详见[设计说明](DESIGN.md)。

## 局部重放

同一份列表与整页共用画布和变换，只改变请求区域及外扩量。下面的右下区域在画布边缘截断外扩，返回 490 × 290 的纹理。从纹理坐标 (2, 2) 取出 488 × 288 像素合成到 (512, 512)，避免重复叠加边缘。

```swift
import MVG
import struct GraphicsCore.Rect2D

func drawTile(_ list: DisplayList, renderer: MVGRenderer) async throws -> RenderedTile {
    let options = RenderOptions(canvas: .init(x: 0, y: 0, width: 1000, height: 800),
                                pageToPixels: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
                                region: .init(x: 512, y: 512, width: 488, height: 288),
                                bleed: 2)
    return try await renderer.render(list, options: options)
}
```

用 `region` 的原点减去 `sample` 的原点即可得到有效区域在纹理中的起点。采样区和筛选后的绘制命令仍受单批容量限制。

## 异步 Metal 提交

托管 `render` 提交后异步等待 GPU 完成，默认预算为 512 MiB、3 个在途名额和最多 6 次扩容重试。可通过 `MVGRenderer(device:budget:)` 指定更小的预算。调用方持有的托管结果仍占用预算，应在最后一次采样完成后及时释放。

外部提交先用 `compile` 和 `prepare` 得到可复用计划，再在宿主独占的命令缓冲区中编码。以下示例使用独立的离屏纹理。传入同一设备上尺寸等于 `prepared.sample` 的二维单采样 RGBA8Unorm 纹理，启用 shaderWrite 和后续采样所需的 shaderRead。

```swift
import Metal
import MVG

func submitTile(_ prepared: PreparedScene, renderer: any MVGMetalRendering,
                target: any MTLTexture, queue: any MTLCommandQueue) throws -> EncodedRender {
    guard let buffer = queue.makeCommandBuffer() else { throw MVGError.invalidSubmission }
    let ticket = try renderer.encode(prepared, into: target, commandBuffer: buffer)
    buffer.commit()
    return ticket
}
```

宿主在提交后调用 `try await ticket.completion()`，确认成功且页面代次仍有效才发布结果。取消等待不代表 GPU 已完成。提交前若要放弃，调用任一票据的 `abandon()` 并丢弃整个命令缓冲区。同一缓冲区上的多个输出共用终态，每次编码独占一个名额。外部路径遇到争用立即返回 `resourceBusy`，溢出时需换新命令缓冲区重试。

`automatic` 优先使用已定位的字形轮廓，只有资源没有轮廓时才请求字形位图。`outline` 可强制矢量路径。MSAA 下的文字面积覆盖层按目标倍率绘制，再按原像素合成。

## 同步绘制示例

```swift
import MVG

let renderer = try VectorRenderer()
var scene = Scene(background: .white)
var shape = VectorPath()
shape.move(to: Point(20, 100))
shape.quad(to: Point(140, 100), control: Point(80, 0))
shape.close()
let colors = Gradient([.init(0, RGBA(0, 0.3, 1)), .init(1, RGBA(0, 0.9, 0.6))])
scene.fill(shape, with: .linear(colors, from: Point(20, 0), to: Point(140, 0)))
scene.stroke(shape, with: .solid(.black), style: Stroke(width: 2, join: .round))
let texture = try renderer.render(scene, width: 160, height: 120)
let image = try VectorRenderer.snapshot(texture)
```

坐标原点在左上，向下为正。输入颜色使用直通 RGBA，分量范围为 0 到 1。输出为预乘透明度的 RGBA8 纹理。直接在 Metal 中采样可以省去最后一行 CPU 回读。图片画刷通过 `images` 数组索引同一设备的预乘纹理。文字用 `VectorPath.text(_:font:)` 获取单行 Core Text 轮廓，以基线为原点，不包含位图字形。单独读写路径 d 属性需导入 SVGMVGRenderer 提供的 VectorPath 扩展。整份文档使用下文的 SVGDocument。

首次创建渲染器会编译包内的 Metal 源码。每个串行绘制上下文复用一个渲染器，避免反复创建。VectorRenderer 同步等待 GPU 完成，建议在后台执行。输出纹理独立持有，`releaseResources()` 可清理临时缓冲区和渐变纹理。

## 抗锯齿

每次绘制可选 `.area`（默认面积覆盖）、`.msaa8` 或 `.msaa16`。同一个渲染器可以逐帧切换模式。

```swift
let texture8 = try renderer.render(scene, width: 160, height: 120, antialiasing: .msaa8)
let texture16 = try renderer.render(scene, width: 160, height: 120, antialiasing: .msaa16)
```

MSAA 沿用 mmvg/encoding/mask.h 的采样点排列。Metal 计算内核在每个采样点计算路径绕数，按非零或奇偶规则汇总覆盖率。像素只着色一次，渐变和图片不做多次采样。输出仍为单采样纹理，无需额外的多采样渲染目标。首次使用对应模式时创建并缓存管线状态。复杂边缘的计算量随采样数增加。

## 实现范围

Metal 计算内核及其着色器头文件来自 AlgorithmicTrading 的 Shaders，基准版本为 `3a45e24963e67de5b39e3d09c0147b1145041e15`。主机端使用 Swift，依赖本地 GraphicsCore，SVG 适配器另依赖本地 SVG，无 C++ 桥接。Scene 记录绘制操作，Encoding 编码路径、样式和画刷，Arena 计算缓冲区布局和各阶段线程组数量，VectorRenderer 编排计算与溢出重试。

包内副本去除了主机端声明，统一了裁剪标签与载荷长度，修正了裁剪分支落入渐变逻辑、透明像素输出及瓦片分配失败后的写入。未提供 CPU 后端。静态 SVG 支持范围见设计文档。

每个后端批次最多 65,536 条绘制指令，含裁剪起止，最多 64 张输入图片。画布按 256 × 256 像素分区，向上取整后分区总数最多 256。单个临时缓冲区受设备上限和 512 MiB 限制。超限时抛出错误。该限制不包含输出纹理与渐变纹理。

## 验证

在包目录运行 `swift test -c release`。可选的老虎图测试需要原项目的 tiger.svg，未设置路径时跳过该项。设置下方输出路径可生成 tiger.png、tiger.msaa8.png 和 tiger.msaa16.png。

```sh
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 \
MVG_TIGER="/path/to/AlgorithmicTrading/tiger.svg" \
MVG_PNG="$PWD/.build/tiger.png" swift test -c release

xcodebuild -scheme MVG -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$PWD/.build/iOS" CODE_SIGNING_ALLOWED=NO build
```

## Core Text 与字形图集

每个文档复用一个 `CoreTextFontProvider`。在持有 CTLine 的线程提取字形，传入从行基线到页面的完整变换。下例使用向下为正的页面坐标，输入为单色正文。

```swift
import CoreText
import struct GraphicsCore.TextSnapshot
import struct GraphicsCore.ResourceSnapshot
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
import MVG

func recordText(_ line: CTLine, fonts: CoreTextFontProvider, bounds: Rect2D,
                baseline: CGPoint) throws -> DisplayList {
    let transform = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: baseline.x, ty: baseline.y)
    let text = try fonts.makeLayoutAdapter().extract(line, lineToUser: transform)
    let lease = try fonts.snapshot(for: Set(text.shaped.runs.map(\.font)))
    let snapshot = try ResourceSnapshot(scope: fonts.scope, images: [], fonts: lease, maxImageBytes: 0)
    let recorder = try MVGRecorder(bounds: bounds, resources: snapshot)
    let positioned = try TextSnapshot(drawingOnly: text.shaped.runs, fonts: lease)
    try recorder.draw(text: positioned, paint: .init(fill: .solid(.init(0, 0, 0))))
    return try recorder.finish()
}
```

对 CTFrame 使用 `extract(_:frameToUser:)`，返回的 run 已包含行原点。设置 `RenderOptions` 的 `textRasterization` 为 `.glyphAtlas` 可将轮廓覆盖率按像素相位缓存并由 Metal 批量绘制。使用上述字体资源时，`.nativeBitmap` 直接按目标位置调用 Core Text 绘制字形再送入图集。图集支持普通混合的纯色填充，单字含留边最多 1024 × 1024 像素。大倍率、描边或渐变文字使用轮廓路径。

## 静态 SVG

宿主添加本地包 SVG、MVG，链接 SVG、SVGSystemRenderer、MVG、SVGMVGRenderer。SVGDocument 接受静态 XML。宿主传入视口、资源和文字服务构建 SVGScene。单页客户端用 SVGMVGDocument 封存列表，直接录制可用 SVGRecorder.record(scene)。以下示例使用系统文字和图片服务，在 Metal 绘制。

```swift
import Foundation
import SVG
import SVGSystemRenderer
import MVG
import SVGMVGRenderer

func drawSVG(_ data: Data, renderer: MVGRenderer) async throws -> RenderedTile {
    let document = try SVGDocument(data: data, source: "art.svg", limits: SVGLimits())
    let scene = try document.scene(viewport: .init(width: 800, height: 600), text: SVGCoreTextProvider())
    let page = try SVGMVGDocument(scene: scene)
    let list = try await page.displayList()
    let canvas = PixelRect(x: 0, y: 0, width: 800, height: 600)
    return try await renderer.render(list, options: .init(canvas: canvas, pageToPixels: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0), region: canvas))
}
```

省略 viewport 时依次参考根元素的宽高、viewBox 及 300 × 150 默认值。百分比布局变化时复用已解析的 document，重新创建 scene 和列表。单纯放大、平移或分块时复用原列表，修改 pageToPixels 和 region。解析器不读取外部文件、不访问网络。能力与限制见[静态 SVG 设计](../SVG/DESIGN.md)。

设置 `MVG_TIGER` 后会运行路径与文档的像素对照。可另设 `MVG_SVG_OUTPUT` 为可写 PNG 路径查看文档入口的结果。

## CSS 盒与文字装饰

宿主完成 CSS 级联、单位换算、表格边框冲突处理和排版后，将几何交给记录器。以下示例按页面坐标绘制圆角渐变单元格与波浪下划线。

```swift
import MVG
import struct GraphicsCore.Rect2D

func drawCSSCell(_ recorder: MVGRecorder) throws {
    let colors = Gradient([.init(0, .white), .init(1, RGBA(0.8, 0.9, 1))])
    let box = CSSBox(bounds: Rect2D(origin: .init(x: 8, y: 8), size: .init(width: 160, height: 64)),
                     corners: .init(8), borders: .init(.init(width: 2, color: .black)),
                     color: .white, backgrounds: [
                        .init(.gradient(.linear(colors, angle: .pi / 2)), clip: .padding)
                     ])
    try recorder.drawCSSBox(box)
    try recorder.drawCSSTextDecoration(.init(start: .init(x: 20, y: 44), end: .init(x: 140, y: 44),
                                             offset: 4, thickness: 1, style: .wavy,
                                             color: RGBA(0.7, 0.1, 0.2)))
}
```

- 分层时分别调用 `drawCSSBackground` 与 `drawCSSBorder`。背景按 CSS 从前到后传入，底色使用最后一层的裁剪区。边框与内边距按上右下左顺序，圆角从左上起顺时针排列。
- 背景定位使用剩余空间的比例加逻辑坐标偏移。图片提供已解析的 ImageID 和目标尺寸，默认铺满定位区。可指定单轴或双轴重复。渐变的中心为图块比例，角度从正上方起顺时针计弧度。线性与锥形渐变的 span 是色带占全长或一周的比例，可搭配 Gradient 的 repeatPattern。
- 文字装饰的起点、终点与偏移由布局提供。从左往右的基线正偏移向下。上划线和下划线在字形前绘制，删除线在字形后绘制。装饰不会改变字形定位和选择范围。
