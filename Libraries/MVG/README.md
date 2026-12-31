# MVG

本地包同时提供 MVG、MVGCG、MVGPresentation、SVGRenderer、PDFRenderer 和 PDFViewer。SwiftPM 解析本地依赖时需要相邻的 GraphicsCore、SVG、CSS 和 PDF 目录。MVG 核心目标只依赖 GraphicsCore 和 GraphicsCoreHB。

- `import SVGRenderer` 录制 SVG 场景。
- `import PDFRenderer` 使用 `PDFMetalDocument` 绘制 PDF 页面，不必链接 SwiftUI 阅读器。
- [MVGPresentation](DESIGN.md#shared-metal-presentation) 通过 Reader SPI 提供帧调度、透明 Metal 画布、纹理合成和实际呈现回调。
- `import PDFViewer` 使用 SwiftUI 阅读器。文档读写可单独使用 PDF 包的 `PDFCore`。

MVG 代表 Metal Vector Graphics。

独立 Swift 6 Package，支持 macOS 14 和 iOS 17 及以上。可在 Xcode 中添加本地包，也可以在宿主的 Package.swift 中使用 `.package(path: "Libraries/MVG")` 并将产品 `MVG` 加入目标依赖。运行需要 Metal 设备。

[共享核心设计](DESIGN.md) 与[九包接口契约](../GraphicsContracts.md) 规定目标接口。下文示例使用当前实现。已接入范围及差距见[实施进展](IMPLEMENTATION.md#实施进展)。

## 记录与重放

`MVGRecorder` 实现 `MVGContext`。用 `draw(text:paint:)` 传入已定位的 `GraphicsCore.TextBlob`，将运行使用的字体同时登记到页面 `ResourceTable`。用 `beginLayer(_:)` 与 `endLayer()` 包围需要一起混合的内容。`MVGLayer` 使用当前用户空间的边界，可指定组透明度、混合模式和透明度或亮度图片蒙版。

录制、裁剪、字形轮廓和描边使用 GraphicsCore 的 `[PathElement2D]`、`Point2D`、`FillRule`、`Affine2D`、`Rect2D`、`Paint` 和 `StrokeStyle`。显式声明这些类型的宿主需要添加 GraphicsCore 产品依赖并导入相应类型。点使用 `.init(x:y:)`。录制层使用 `GraphicsCore.Paint` 和 `GraphicsCore.Gradient`。底层 Scene 使用 `MVG.Paint` 和 `MVG.Gradient`，VectorPath 使用局部 Float 坐标。

```swift
import MVG
import struct GraphicsCore.Rect2D

import struct GraphicsCore.ResourceTable

func drawPage(resources: ResourceTable, renderer: MVGRenderer) async throws -> RenderedTile {
    let recorder = try MVGRecorder(bounds: Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 200, height: 100)),
                                   resources: resources)
    try recorder.draw(path: [.move(.init(x: 12, y: 12)), .line(.init(x: 180, y: 12)),
                       .line(.init(x: 96, y: 88)), .close], paint: .init(fill: .solid(.init(0, 0, 0))))
    let list = try recorder.finish()
    let scene = try await renderer.compile(list)
    let request = try RenderRequest(pageToPixels: .init(a: 2, b: 0, c: 0, d: 2, tx: 0, ty: 0),
                                    region: .init(x: 0, y: 0, width: 400, height: 200))
    return try await renderer.render(scene, request: request)
}
```

`MVGRecorder` 由单个任务使用。封存的列表和编译结果可跨视口共享。`scene.intersecting(_:)` 接收页面坐标，返回原列表中的候选命令号。改变倍率或平移时复用编译结果。

## 局部重放

整页与局部重放使用相同的页面变换。`PixelRegion` 使用全局像素坐标，可有负原点。纹理左上角对应区域原点，大小严格等于请求范围。

```swift
func drawTile(_ scene: CompiledScene, renderer: MVGRenderer) async throws -> RenderedTile {
    let request = try RenderRequest(pageToPixels: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
                                    region: .init(x: 512, y: 512, width: 488, height: 288),
                                    sampling: .msaa4, text: .automatic, output: .sRGB)
    return try await renderer.render(scene, request: request)
}
```

## 异步 Metal 提交

`render` 顺序执行准备、提交和等待。需要复用准备结果或共享票据时，显式调用以下接口。默认预算为 CPU 256 MiB、GPU 512 MiB，最多 3 个在途工作项。准备结果绑定创建它的渲染器。

```swift
import Metal

func submitTile(_ prepared: PreparedScene, renderer: MVGRenderer,
                target: (any MTLTexture)? = nil) async throws -> RenderedTile {
    let ticket = try await renderer.submit(prepared, target: target)
    return try await ticket.result()
}

func makeRenderer(device: any MTLDevice) throws -> MVGRenderer {
    let budget = try MVGBudget(cpuBytes: 128 << 20, gpuBytes: 256 << 20, inFlight: 3)
    return try MVGRenderer(device: device, budget: budget)
}
```

- `result()` 支持多个等待者和重复读取。取消单个等待任务不影响其余等待者。`ticket.cancel()` 取消整张票据的结果发布。取消后 GPU 可能仍在使用纹理。
- 外部目标应为同设备、与请求同尺寸的二维单采样 `renderTarget` 纹理。sRGB 使用 `bgra8Unorm`，线性 sRGB 与 Display P3 使用 `rgba16Float`。结果预乘透明度。宿主保证目标独占，取消后应等待相关 GPU 工作排空再复用。使用托管输出时，可直接读取 `tile.texture`。
- `await renderer.usage()` 返回逻辑计费、历史峰值和在途数。`await renderer.trim()` 清理可重建缓存。仍被调用方或 GPU 持有的对象继续计费。`busy` 表示暂时受占用限制，`capacityExceeded` 表示应缩小请求或增加预算。

## 同步绘制示例

```swift
import MVG

let renderer = try VectorRenderer()
var scene = Scene(background: .white)
var shape = VectorPath()
shape.move(to: Point(20, 100))
shape.quad(to: Point(140, 100), control: Point(80, 0))
shape.close()
let colors = MVG.Gradient([.init(0, RGBA(0, 0.3, 1)), .init(1, RGBA(0, 0.9, 0.6))])
scene.fill(shape, with: .linear(colors, from: Point(20, 0), to: Point(140, 0)))
scene.stroke(shape, with: .solid(.black), style: Stroke(width: 2, join: .round))
let texture = try renderer.render(scene, width: 160, height: 120)
let rgba = try VectorRenderer.snapshotBytes(texture)
```

若需 CGImage 快照或从 CGPath 导入路径，请额外链接并导入 MVGCG，使用 VectorRenderer.snapshot 或 VectorPath.init。

坐标原点在左上，向下为正。输入颜色使用直通 RGBA，分量范围为 0 到 1。输出为预乘透明度的 RGBA8 纹理。直接在 Metal 中采样可以省去最后一行 CPU 回读。图片画刷通过 `images` 数组索引同一设备的预乘纹理。文字用 `VectorPath.text(_:request:fonts:)` 获取单行 HarfBuzz 轮廓，以基线为原点，不包含位图字形。单独读写路径 d 属性需导入 SVGRenderer 提供的 VectorPath 扩展。整份文档使用下文的 SVGDocument。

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

## HarfBuzz 与 Metal 字形图集

用同一个字体目录解析字体请求。把塑形结果的字体租约交给录制器，确保可变字面和回退字形都能在重放时解析。

```swift
import GraphicsCore
import GraphicsCoreHB
import MVG

func recordText(_ string: String, request: FontRequest, bounds: Rect2D,
                baseline: Point2D) throws -> DisplayList {
    let source = TextIndexMap(string)
    let fonts = try HBSystemFonts.shared.fonts(for: string, families: request.descriptor.families,
                                               languages: request.language.map { [$0] } ?? [])
    let text = try fonts.shape(source.range(0..<string.utf8.count, in: .utf8), request: request)
    let table = try ResourceTable(scope: fonts.scope, images: [], fonts: text.fonts, maxImageBytes: 0)
    let recorder = try MVGRecorder(bounds: bounds, resources: table)
    try recorder.concat(.init(translationX: baseline.x, y: baseline.y))
    try recorder.draw(text: text, paint: .init(fill: .solid(.init(0, 0, 0))))
    return try recorder.finish()
}
```

将 `RenderRequest.text` 设为 `.atlas` 可按像素相位缓存覆盖率并在 Metal 批量绘制。`.outlines` 强制使用轮廓，`.automatic` 在缺少轮廓时可用字形位图。图集支持普通混合的纯色填充，单字含留边最多 1024 × 1024 像素。大倍率、描边或渐变文字使用轮廓路径。

## 静态 SVG

宿主添加本地包 SVG、MVG，链接 SVG、MVG、SVGRenderer。SVGDocument 接受静态 XML。宿主传入视口、资源和文字服务构建 SVGScene。单页客户端用 SVGMVGDocument 封存列表，直接录制可用 SVGRecorder.record(scene)。以下示例使用 HarfBuzz 和图片解码服务，在 Metal 绘制。

```swift
import Foundation
import SVG
import MVG
import SVGRenderer

func drawSVG(_ data: Data, renderer: MVGRenderer) async throws -> RenderedTile {
    let document = try SVGDocument(data: data, source: "art.svg", limits: SVGLimits())
    let page = try SVGMVGDocument(document: document, viewport: .init(width: 800, height: 600))
    let list = try await page.displayList()
    let scene = try await renderer.compile(list)
    let request = try RenderRequest(pageToPixels: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
                                    region: .init(x: 0, y: 0, width: 800, height: 600))
    return try await renderer.render(scene, request: request)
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
    let colors = MVG.Gradient([.init(0, .white), .init(1, RGBA(0.8, 0.9, 1))])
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
