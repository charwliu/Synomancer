# SwiftMVG

MVG 代表 Metal Vector Graphics。

独立 Swift 6 Package，支持 macOS 14 和 iOS 17 及以上。可在 Xcode 中添加本地包，也可以在宿主的 Package.swift 中使用 `.package(path: "Libraries/SwiftMVG")` 并将产品 `SwiftMVG` 加入目标依赖。运行需要 Metal 设备。

[V1 绘制与渲染接口设计](DESIGN.md) 已冻结绘制列表、异步 Metal 瓦片渲染和 MVGText 的源代码契约，并列出 SVG、PDF 和 EPUB 的接入计划。下文示例使用当前已实现的接口。

## 记录与重放

```swift
import SwiftMVG
import CoreGraphics

func drawPage(resources: any MVGResources, renderer: MVGRenderer) async throws -> RenderedTile {
    let recorder = try MVGRecorder(bounds: CGRect(x: 0, y: 0, width: 200, height: 100),
                                   resources: resources)
    try recorder.fill([.move(.init(12, 12)), .line(.init(180, 12)),
                       .line(.init(96, 88)), .close], paint: .solid(.black), rule: .nonZero)
    let list = try recorder.finish()
    let canvas = PixelRect(x: 0, y: 0, width: 400, height: 200)
    let options = RenderOptions(canvas: canvas, pageToPixels: .init(scaleX: 2, y: 2),
                                region: canvas, background: .white)
    return try await renderer.render(list, options: options)
}
```

创建一次 `try MVGRenderer()` 并复用。记录器由单个任务使用，封存后可把同一份列表交给多个任务。资源应独立于文档的打开状态，动态提供者实现 `MVGResourceFreezing`。整页与局部入口均自动编译，也可以提前调用 `compile`。用 `bindFragmentTexture(to:index:)` 绑定结果，保留返回值到最后一次采样完成。外部命令缓冲区及字体提取属于后续工作，详见[设计说明](DESIGN.md)。

## 局部重放

同一份列表与整页共用画布和变换，只改变请求区域及外扩量。下面的右下区域在画布边缘截断外扩，返回 490 × 290 的纹理。从纹理坐标 (2, 2) 取出 488 × 288 像素合成到 (512, 512)，避免重复叠加边缘。

```swift
import SwiftMVG
import CoreGraphics

func drawTile(_ list: DisplayList, renderer: MVGRenderer) async throws -> RenderedTile {
    let options = RenderOptions(canvas: .init(x: 0, y: 0, width: 1000, height: 800),
                                pageToPixels: .identity,
                                region: .init(x: 512, y: 512, width: 488, height: 288),
                                bleed: 2)
    return try await renderer.render(list, options: options)
}
```

用 `region` 的原点减去 `sample` 的原点即可得到有效区域在纹理中的起点。采样区和筛选后的绘制命令仍受单批容量限制。

## 同步绘制示例

```swift
import SwiftMVG

let renderer = try VectorRenderer()
var scene = Scene(background: .white)
let shape = try VectorPath(svgPath: "M20 100 Q80 0 140 100 Z")
let colors = Gradient([.init(0, RGBA(0, 0.3, 1)), .init(1, RGBA(0, 0.9, 0.6))])
scene.fill(shape, with: .linear(colors, from: Point(20, 0), to: Point(140, 0)))
scene.stroke(shape, with: .solid(.black), style: Stroke(width: 2, join: .round))
let texture = try renderer.render(scene, width: 160, height: 120)
let image = try VectorRenderer.snapshot(texture)
```

坐标原点在左上，向下为正。输入颜色使用直通 RGBA，分量范围为 0 到 1。输出为预乘透明度的 RGBA8 纹理。直接在 Metal 中采样可以省去最后一行 CPU 回读。图片画刷通过 `images` 数组索引同一设备的预乘纹理。文字用 `VectorPath.text(_:font:)` 获取单行 Core Text 轮廓，以基线为原点，不包含位图字形。SVG 接口只读写路径 d 属性，测试中的 XML 读取器仅用于样例。

首次创建渲染器会编译包内的 Metal 源码。每个串行绘制上下文复用一个渲染器，避免反复创建。VectorRenderer 同步等待 GPU 完成，建议在后台执行。输出纹理独立持有，`releaseResources()` 可清理临时缓冲区和渐变纹理。

## 抗锯齿

每次绘制可选 `.area`（默认面积覆盖）、`.msaa8` 或 `.msaa16`。同一个渲染器可以逐帧切换模式。

```swift
let texture8 = try renderer.render(scene, width: 160, height: 120, antialiasing: .msaa8)
let texture16 = try renderer.render(scene, width: 160, height: 120, antialiasing: .msaa16)
```

MSAA 沿用 mmvg/encoding/mask.h 的采样点排列。Metal 计算内核在每个采样点计算路径绕数，按非零或奇偶规则汇总覆盖率。像素只着色一次，渐变和图片不做多次采样。输出仍为单采样纹理，无需额外的多采样渲染目标。首次使用对应模式时创建并缓存管线状态。复杂边缘的计算量随采样数增加。

## 实现范围

Metal 计算内核及其着色器头文件来自 AlgorithmicTrading 的 Shaders，基准版本为 `3a45e24963e67de5b39e3d09c0147b1145041e15`。主机端使用 Swift，无 C++ 桥接和外部包依赖。Scene 记录绘制操作，Encoding 编码路径、样式和画刷，Arena 计算缓冲区布局和各阶段线程组数量，VectorRenderer 编排计算与溢出重试。

包内副本去除了主机端声明，统一了裁剪标签与载荷长度，修正了裁剪分支落入渐变逻辑、透明像素输出及瓦片分配失败后的写入。未提供 CPU 后端或完整 SVG 文档解析。

每个场景最多 65,536 条绘制指令，含裁剪起止，最多 64 张输入图片。画布按 256 × 256 像素分区，向上取整后分区总数最多 256。单个临时缓冲区受设备上限和 512 MiB 限制。超限时抛出错误。该限制不包含输出纹理与渐变纹理。

## 验证

在包目录运行 `swift test -c release`。可选的老虎图测试需要原项目的 tiger.svg，未设置路径时跳过该项。设置下方输出路径可生成 tiger.png、tiger.msaa8.png 和 tiger.msaa16.png。

```sh
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 \
MVG_TIGER="/path/to/AlgorithmicTrading/tiger.svg" \
MVG_PNG="$PWD/.build/tiger.png" swift test -c release

xcodebuild -scheme SwiftMVG -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$PWD/.build/iOS" CODE_SIGNING_ALLOWED=NO build
```
