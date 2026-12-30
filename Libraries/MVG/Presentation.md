# EPUB 与 PDF 共享 Metal 呈现

## 最终目标架构

EPUB 与 PDF 各自解释内容，向同一套屏幕呈现服务提供页面。两端统一使用三缓冲 Metal 直接合成。排版、PDF 页面解释和用户交互留在格式层。以下为职责和数据流，箭头不代表 SwiftPM 依赖方向。

```text
       EPUB                                PDF
  EBookSession / EBookLayout          PDFView / PDFCore
             │                               │
       EBookRenderer                    PDFRenderer
             │                               │
     EBookMetalSurface                PDFMetalSurface
             └───────────────┬───────────────┘
                             ▼
                  MVGPresentation
     ┌───────────────────────────────────────────────┐
     │ MVGPageSource       页面准备与资源所有权      │
     │ MVGViewport         有序放置、代次与区域失效  │
     │ MVGTextureCache     纹理复用、预算与压力响应  │
     │ MVGFrameScheduler   三缓冲调度与呈现回调      │
     │ MVGMetalCompositor  整页、条带、补丁及预览    │
     │ MVGMetalHost        原生窗口与 drawable 生命周期 │
     └───────────────────────┬───────────────────────┘
                             ▼
                  MVG → Metal → 屏幕
```

**模块边界**　EBookRendering 提供不依赖 Metal 的协调接口。EBookRenderer 实现 EPUB 的 Metal 页面绘制。EBookRenderers 是两个后端的动态库产品。PDFRenderer 负责固定版面的解释和重放。适配器保留领域数据，EPUB 管理书脊、排版版本与文字选区，PDF 管理页框、旋转和批注。共享层不依赖 EBook、PDFCore 或书库。

**目标与当前实现的差距**　图中的 MVGTextureCache 是目标组件。第九阶段已共用分配计费和压力通知，具体缓存条目、淘汰次序和预取仍在格式侧。PDFMetalWindow 是 PDFMetalSurface 的内部页面准备对象。EBookDrawable 仍负责把 SwiftUI 更新接到 MVGMetalHost。两端仍分别决定提交触发时机和失败恢复，目标是将可复用的窗口生命周期逻辑继续收进共享宿主。当前 Reader SPI 尚未完成第十阶段冻结。

## 当前架构 · 第七至九阶段

EPUB 和 PDF 共用三缓冲 Metal 直接合成。窗口保留一张供显示，同队列连续更新最多允许两张在途。正文和补丁直接写入 drawable，不再为 EPUB 维护双缓冲 Blit 提交分支。[第一至六阶段的迁移记录](PresentationHistory.md) 保留旧版数据供比较。离屏导出、测试读回和非 Metal 内容的兼容显示不属于屏幕合成。

| 内容 | 页面准备 | 交互及挂载 |
| --- | --- | --- |
| EPUB | EBookRendering 定义协调与回退，EBookRenderer 中的 EBookMetalSurface 按布局管理正文、双页、条带和相邻页 | EBookDrawable 接收当前正文和已合成的高亮、动画补丁，按需更新 |
| PDF | PDFMetalWindow 按文档管理解释、修订、预览、可见区重放和预取 | PDFView 保留选择、批注和滚动缩放，PDFMetalSurface 合并视口并提交 |

### 第七阶段 · 页面请求与失效

[MVGViewportState](Sources/MVGPresentation/Presentation.swift) 为每个窗口独立分配标识和请求代次。新请求替换旧请求，损伤只在同一页修订与可见源区相交时失效。重挂载或更换文档使旧标识失效，迟到的回调仍须归还原提交槽位。正式帧提交后拒绝同代预览。

EPUB 使用不可变正文帧标识和补丁发布标识，重排得到新帧。已完成的纹理通过 MVGTilePageSource 同步准备。PDF 的 RasterSource 通过 MVGPageSource 异步生成条带，并同时返回下一次局部重放需要的窗口。页框、旋转、批注修订或显示模式变化会更新页标识。预览保留分数像素投影，按像素中心确定写入范围。只完成部分页面时不得计为正式帧。

### 第八阶段 · 缓存计费与压力响应

[MVGTextureBudget](Sources/MVGPresentation/TextureBudget.swift) 按根纹理或底层 Metal 缓冲身份计费。同批页面和前后两次滚动历史中共享的分配只计一次，超预算批次整体拒绝。独立位图和布局所需的解码资源另计。计费器只在所有者持有资源期间使用，不跨文档保存裸对象标识。

保留 EPUB 144 MiB 页缓存、PDF 96 MiB 可见窗口和 8 MiB 相邻页预估、9 MiB 实际分配上限。EPUB 仍按相邻页命中和反向翻页选择淘汰次序，PDF 仍按可见性决定补绘和降级。内存警告或严重压力通过 MVGCachePressure 回到主执行器，取消预取并清理复用帧。已在途的资源随命令完成释放。测试直接调用清理入口，不模拟系统内存耗尽。

### 第九阶段 · 统一合成

[MVGMetalCompositor](Sources/MVGPresentation/MetalCompositor.swift) 按 MVGPresentationFrame 的顺序替换纹理，处理整页、跨页、条带、预览和补丁。Mac 在设备支持时使用计算管线，iPad 使用渲染管线。两端都通过 MVGMetalHost、MVGFrameScheduler 提交并以实际呈现回调确认完成。EPUB 的手动更新与 PDF 的按需重绘只决定获取 drawable 的时机。应用提交路径不读回像素。像素探针单独读回，与性能轮次分开。

### 第九阶段验收 · Release 实窗

Mac 与 iPad Pro 真机分别运行独立宿主。每本 EPUB 五次冷启动，每次连续显示 0、1、2、1、0，计时到有效呈现。PDF 每本三轮滚动、惯性和正文缩放，另加一次内容读回。下表为中位数，内存为进程峰值，包含字体和宿主。与第六阶段相同设备和输入比较，未交替跑旧版，不能把小幅变化全部归因于合成器。

| EPUB | 首张 ms | 顺翻 ms | 倒翻 ms | 峰值 MiB |
| --- | --- | --- | --- | --- |
| Mac 英文 | 61.12 | 28.20 | 23.35 | 1598.04 |
| Mac 中文 | 63.43 | 23.65 | 23.96 | 1548.49 |
| iPad 英文 | 33.18 | 31.74 | 23.46 | 176.95 |
| iPad 中文 | 32.91 | 24.17 | 23.71 | 139.38 |

每轮两次倒翻均命中缓存。iPad 英文峰值比第六阶段增加 4.51 MiB，中文增加 2.50 MiB。1280 × 1024 BGRA8 单张为 5 MiB，不能将进程峰值差额直接等同于 drawable 分配量。英文首轮出现两次零时间回调，首张 87.33 ms，有限重试成功。中英文原页和补丁的摘要与第六阶段相同。每幅 5,242,880 字节逐一对照通过。填满两个在途槽位后仍能显示最后一次更新，强制首帧恢复和重挂载通过。

| PDF | 滚动 / 惯性 / 缩放 FPS | P95 ms | 峰值 MiB |
| --- | --- | --- | --- |
| Mac《缠浪分析》 | 84.15 / 83.31 / 82.48 | 16.67 | 613.95 |
| Mac《如何阅读一本书》 | 84.98 / 86.65 / 83.32 | 16.67 | 586.59 |
| iPad《缠浪分析》 | 118.02 / 118.03 / 114.93 | 8.33 | 225.86 |
| iPad《如何阅读一本书》 | 118.12 / 118.11 / 115.77 | 8.33 | 203.06 |

iPad《缠浪分析》首轮滚动 78.11 FPS，P95 16.67 ms，缺少 46 个刷新间隔，已提交帧均呈现。追加三轮 118.85、118.02、118.01 FPS，均无缺失间隔。首轮波动原因未确定。Mac《如何阅读一本书》缩放从第六阶段的 87.48 降至 83.32 FPS，P95 不变。双端均无空白或覆盖不足，独立几何与 CID 局部重放超差像素均为 0，双页、网格、透明清屏、预取和切换文档通过。

复测入口为 `Tests/build-epub-presentation.zsh`、`Tests/epub-presentation-report.py`、`Tests/PDFSurfaceBenchmark.swift` 和 `Tests/pdf-motion-report.py`。Mac Release 定向测试覆盖 PDF 40 项、共享呈现 13 项、EPUB 12 项。第十阶段接口验收另行进行。

---
