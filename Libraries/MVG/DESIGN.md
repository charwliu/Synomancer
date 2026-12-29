# MVG · 矢量绘制与 Metal 渲染架构

MVG 将已经排版的图形和文字录成可重放的页面。一次录制可以服务多个窗口、倍率和瓦片。核心问题是让每次局部绘制与同一页的完整绘制保持相同的几何、颜色和次序，同时限制每个设备的内存占用与在途工作量。

**阅读约定**　正文规定共享核心下的设计与验收要求。标为“实现”的段落解释源码中的具体算法与限制。公开声明集中在[冻结接口](#冻结接口)，实现差距和阶段记录集中在[实施进展](#实施进展)。公开声明与 SwiftPM 产品逐符号比对，具体功能边界见文末。主机端使用 Swift，GPU 端使用 Metal，核心不持有书库、阅读会话或窗口。

[模块边界](#模块边界) · [录制与封存](#录制与封存) · [坐标与画刷](#坐标与画刷) · [文字](#文字) · [编译与瓦片](#编译与瓦片) · [编码器](#编码器) · [Metal 流水线](#metal-流水线) · [几何精度与覆盖率](#几何精度与覆盖率) · [提交与取消](#提交与取消) · [预算与缓存](#预算与缓存) · [宿主集成](#宿主集成) · [验收](#验收)

## 模块边界

| 参与方 | 负责 | 交付物或边界 |
| --- | --- | --- |
| [GraphicsCore](../GraphicsCore/DESIGN.md) | 双精度几何、颜色、画刷、描边、字体与资源作用域、文本映射 | 不可变值、字体租约和已定位字形 |
| GraphicsCoreCG、GraphicsCoreHB | 平台几何转换及字体、塑形服务 | 在适配边界完成坐标转换。原生排版对象不跨设备重放 |
| [MVG](Package.swift) | 录制、编译、空间查询、设备准备、提交与资源回收 | 自定义图形只需要核心产品。核心不解析文档或样式表 |
| [SVGRenderer](Sources/SVGRenderer/SVGRecorder.swift) | 将 SVG 场景、定义和资源转换为子列表 | 单向依赖 SVG、SVGHBText、GraphicsCore 和 MVG，系统渲染器只参与对照测试 |
| [PDFRenderer](Sources/PDFRenderer/Renderer.swift) | 将 PDFCore 页面命令录入 MVG 并重放 | 依赖 PDFCore、GraphicsCore、GraphicsCoreCG 和 MVG，无需 SwiftUI 阅读器 |
| [PDFViewer](Sources/PDFViewer/PDFViewer.swift) | 提供 SwiftUI 阅读、批注和编辑界面 | 使用 PDFCore 和 PDFRenderer |
| 宿主 | 资源授权、样式求值、分页、交互、窗口调度和最终呈现 | 持有内容代次、可见范围和设备，决定何时替换旧帧 |

[CSS](../CSS/DESIGN.md) 提供求值结果。[SVG](../SVG/DESIGN.md) 负责 XML、样式继承、定义、视口和文本定位。[EBook](../EBook/DESIGN.md) 持有页界与原文位置。[PDF](../PDF/DESIGN.md) 的独立 Metal 对照路径与 PDFRenderer 分别验收。

### 数据流与所有权

```text
路径、文本绘制对象、图片引用、子列表 + 资源表
                 │
           MVGRecorder.finish
                 ↓
           DisplayList  ── compile ──→  CompiledScene
                                              │
                            RenderRequest ── prepare
                                              ↓
                                         PreparedScene
                                              │
                          可选目标纹理 ── submit
                                              ↓
                                          MVGTicket ── result ──→ RenderedTile
```

| 对象 | 可共享范围 | 持有到何时 |
| --- | --- | --- |
| MVGRecorder | 一个录制任务，禁止并发写入与封存重入 | 成功封存或调用方放弃 |
| DisplayList | 多个只读消费者，可重复放置 | 最后一个列表使用者释放，其子列表与资源各自保活 |
| CompiledScene | 同一内容的整页、相邻瓦片和不同倍率 | 持有不可变编译计划。不能包含某次提交的可写缓冲区 |
| PreparedScene | 同一渲染器、设备和请求 | 准备数据被释放或由在途任务接续持有 |
| MVGTicket | 多个等待者 | 逻辑结果只能确定一次。GPU 使用的资源另由完成回调持有 |
| RenderedTile | 只读消费，宿主负责代次核对 | 最后一个消费者和 GPU 读操作结束后才能复用存储 |

录制只描述内容。编译把不随视口变化的工作移出滚动路径。准备才决定本次可见几何、采样、纹理槽和离屏计划。提交前分配设备资源，完成后恢复可复用状态。宿主可以丢弃过期结果，无需重新排版仍然有效的正文。

## 录制与封存

### 状态栈与绘制顺序

初始变换是单位矩阵，裁剪从列表边界开始。每个绘制命令捕获当时的变换与绘制状态。save 保存状态，restore 只恢复匹配的保存点。beginLayer 创建独立的分组边界，endLayer 完成组内合成并恢复进入前状态。跨层恢复、栈下溢和未闭合分组均为 invalidState。顶层有效裁剪在封存时补齐结束标记。

- clip 在调用时把路径、变换和填充规则固定下来，与已有裁剪取交。后续变换不能移动既有裁剪。空裁剪抑制绘制，但仍需处理配对的结束命令。
- 普通路径先填充再描边。作者指定不同次序时，适配器按实际次序发出独立操作。图片、文字、子列表和透明组严格按记录次序叠放。
- 隔离组先在透明背景内完成内部重叠，再按组边界映射图片蒙版，最后应用组透明度和混合。两块不透明图形组成 50% 透明组，重叠区仍应是 50%。逐个图形涂成 50% 会使重叠区达到 75%。
- 子列表可多次放置。每次各有变换、透明度与裁剪，内部命令和资源保持共享。递归检查沿当前祖先链判环，兄弟位置复用同一子列表合法。实现对嵌套列表限制为 64 层，格式适配器可采用更紧的预算。

`MVGContext` 是路径、图片、文字和子列表共用的录制入口。`MVGLayer.bounds` 在进入时按当前变换固定，兼作裁剪边界与蒙版图片的目标矩形。无蒙版时直接使用栅格分组。有蒙版时，[封存逻辑](Sources/MVG/LayerEffects.swift) 按配对边界生成内容和蒙版子列表，保留父级裁剪。重放按同一采样区域取透明度或亮度，再由外层执行一次组混合。`MVGBlend` 支持正常、正片叠底、滤色、叠加、变暗和变亮。非隔离组显式拒绝。

[录制实现](Sources/MVG/Recorder.swift) 对多命令操作保存命令数、图案修正位置、图形状态、栈层级与深度。任何一步失败都回滚本次追加。对于无法等价合成的分组，必须在发布前报告 unsupportedFeature，禁止默默忽略蒙版或改变混合方式。

### 资源表与原子发布

1. 宿主先构建 [ResourceTable](../GraphicsCore/Sources/GraphicsCore/Resource/ResourceTable.swift)。同一次打开的图片与字体使用同一作用域。图片由作用域、键和修订识别。重复标识必须具有相同像素、行跨度、格式、方向和色彩信息。累计字节数用溢出检查计算。
2. finish 校验状态栈，按类型收集直接引用，包含图片画刷、图案、蒙版、文字字体和被裁掉的内容。当前视口不能决定哪些依赖可以省略。子列表继续持有自己的资源表，禁止把两个出版物的同名键合并。
3. 逐项检查作用域、修订和可用性。未驻留的轮廓或位图必须能从固定的字体租约重建。晚生成的彩色字形同样受该字体作用域约束。关闭文档后，重放不能再读取源文件、访问页面视图或查询可变注册表。
4. 检查取消并一次发布列表。关闭先于租约取得且依赖已不可用时，拒绝发布。封存失败释放临时资源并允许修正后重试。成功后任何修改或再次封存均失败。

[资源表实现](Sources/MVG/ResourceTable.swift) 在封存时检查所有直接引用。录制时直接展开为轮廓的文字描边在展开前检查字体租约，完成后无需保留该字体引用。作用域不符或资源缺失返回 `invalidResource`，同键但所请求的修订不存在返回 `staleResource`。只有经过验证的图片才会转换为绘制资源。发布的 `DisplayList.resources` 只保留直接使用的图片，按原始行跨度计费，无文字引用时不保留字体租约。外部字体租约作为不可拆分的整体持有。资源表字节数只统计源图片和色彩配置，不含平台图片、字形缓存与 GPU 分配。

[HarfBuzz](../GraphicsCore/Sources/GraphicsCoreHB/HBFonts.swift) 按字体目录或显式文件集分配作用域。塑形结果保留实际字体实例，录制使用同一作用域内的字体和图片。重放直接读取轮廓或内嵌位图，无需重新选字。

父列表仅替换某一子列表时，重录包含替换位置的祖先，复用其余不变子树。编译缓存按内容身份区分版本，不能以文件路径、页号或命令数量推断内容相同。

## 坐标与画刷

### 共享核心接入

[几何运算](Sources/MVG/SharedGeometry.swift) 用 `Geometry64.compose(outer, inner)` 表示先应用内层，再应用外层。`Affine2D` 和 `Rect2D` 贯穿录制、索引与重放。录制入口拒绝非有限值和不可逆变换，像素区域仍使用整数。只有调用平台路径或字体服务时才桥接到平台几何。

[录制器](Sources/MVG/Recorder.swift) 按填充、描边的顺序展开一次 `draw(path:paint:)`。任何一步失败都撤销本次命令和待解析图案引用，并恢复绘制状态。[画刷转换](Sources/MVG/Ink.swift) 将共享画刷转为内部栅格参数。单位变换直接复用路径。画笔坐标与画刷坐标不同时，先在画笔空间按 `StrokeStyle` 展开虚线和轮廓，再映射到画刷空间，避免渐变变换改变线宽。图案保留 `ImageID`，封存时依据资源表中的实际像素尺寸换算重复步长。

[输入颜色转换](Sources/MVG/InputColor.swift)接收 sRGB、线性 sRGB、Display P3 与可转换的 RGB ICC。色标源空间与渐变插值空间分别指定。双圆支持扩张与收缩。超出支持范围的颜色会显式报错。SVG 将文字填充和描边分别交给同一字形入口。

### 坐标空间

原点在左上，Y 轴向下。采用列向量，concat 右乘。设局部点为 p，当前列表变换为 C，从当前列表到根页面的祖先组合为 A，页面到设备像素的变换为 P，扩展采样区域左上角为 s。

```text
页面点       = A × C × p
全局像素点   = P × A × C × p
局部采样点   = Translate(−s.x, −s.y) × P × A × C × p
目标纹理坐标 = 局部采样点 − (请求区域原点 − s)
```

先用 Double 完成组合与大坐标抵消，再把足够靠近采样区域的几何转成 Float。无穷、非数值、需要求逆却不可逆的矩阵及溢出的像素范围必须显式失败。不得用单位矩阵替代失败的逆变换。

[路径实现](Sources/MVG/Geometry.swift) 直接存储 Point2D 与 PathElement2D，使用控制点包围盒做保守估计。单位变换复用原数组。[局部化](Sources/MVG/LocalPath.swift) 对远离原点的曲线在双精度像素空间二分。只有整个控制多边形位于同一外侧半平面时，才可用弦替代。保留闭合边与绕数，描边另计端帽和斜接。局部化后检查投影误差，超过 1/256 像素时拒绝错误结果。

### 路径、描边和采样空间

- FillRule 的非零绕数与奇偶规则同时用于填充和裁剪。描边保留开放子路径，填充需要闭合的轮廓不能反过来改变描边端帽。
- 在画笔空间计算宽度、连接、斜接限制、端帽、虚线和相位。奇数长度数组重复一次得到完整周期。虚线先在完整子路径上展开，随后才做瓦片裁剪。非缩放描边先转换到规定的画笔空间，再把轮廓映回画刷空间。
- 画刷采样点由画刷到用户空间的逆变换确定。几何与画刷不能重复应用同一个变换。渐变保留相同偏移色标的顺序、插值空间和延伸方式。焦点径向渐变需保留内圆，锥形渐变需保留角度起点。
- 图片按固有方向解释像素与行跨度，映射到指定逻辑矩形。在准备阶段才分配批内稠密纹理槽。批次切换只能改变槽号，不能改变图片版本或图案相位。
- 颜色按声明的源空间解释，插值和混合各遵守对应空间。直通与预乘分量在明确边界转换一次，零透明度避免除零。无法支持的色域或转换显式失败。

### 图片封存与方向

[封存转换](Sources/MVG/ResourceTable.swift)只处理实际引用的图片。原始资源表仍保存源尺寸、方向和行跨度。以左上为原点，八种方向各自映射一次，左右旋转及其镜像交换宽高。后续图案步长与直接绘制都使用正向尺寸，瓦片原点不参与方向换算。方向为 up 且行跨度按像素对齐时省去重排。

- alpha8 只提供覆盖率。RGBA8 保留直通或预乘标志。预乘 RGBA16Float 按小端半精度读取，逐行跳过填充，非有限值或 Alpha 越界在封存时失败。
- 图片保留源 RGB 配置，半精度图片使用扩展范围的内建色彩空间。上传时由 Core Graphics 按请求转入预乘 sRGB8 或扩展线性 sRGB 浮点工作面。画刷录制保留扩展分量，准备时才选择工作面。无法构造 RGB 配置时显式失败。

## 文字

### 塑形、映射与重放

宿主负责选字、回退、分行、双向排序、连字、注音及竖排。MVG 消费 TextBlob 中的 runs 和 fonts，不接收字符串重新排版。仅绘制时可通过 `TextBlob(drawingOnly:fonts:)` 省略文本映射。需要选区、搜索或朗读时，由宿主保留原文域、索引单位、字素边界和字形簇的映射。不得将字形编号、数组偏移或某一种编码的长度当作原文位置。

`draw(text:paint:)` 校验所有实际字体已在页面资源域登记，并检查运行与逐字形变换可逆。录制命令共享 `PositionedGlyph` 数组，持有 `text.fonts` 提供的租约，用于后续轮廓解析或位图读取。页面与文本绘制对象中同一 FontID 必须表示同一字体实例。录制器不复制原文映射。SVG 和 MVG 使用同一份 HarfBuzz 字形位置与资源。

填充和描边可有独立画刷变换。先对全部运行填充，再对全部运行描边。画刷有变换时在用户空间展开描边轮廓，再转换到画刷空间。任一运行录制失败都撤销整次文字绘制并恢复原状态。封存时从保留的路径和文字命令收集图案引用，按正向图片尺寸将单位平铺单元转换成纹理坐标。不同字形、运行和瓦片沿用同一用户空间原点。

自动策略优先使用矢量轮廓。仅有位图时，彩色填充保留原像素，单通道实色填充直接着色。单通道渐变和图案在字形与瓦片相交的整数像素框内绘制画刷，再用原始覆盖率做一次 alpha 蒙版。描边在目标字号读取位图，以峰值 alpha 的一半为阈值，沿像素格边追踪闭环并保留孔洞。空位图跳过，斜角相邻的岛各自闭合。这是随分辨率变化的近似边界，不能还原字体曲线。每个字形最多追踪 50 万条边，重放器只保留最近一份轮廓。画刷变换不影响线宽。

路径需要展开且首尾端帽不同时，先在完整中心线上划分虚线，对每个开放段生成平头轮廓，再沿两端切向分别补圆头或方头。具有有效切向的闭合子路径不补端帽，裁剪不会增加端帽。

每个字形使用实际字体实例和基线位置。对归一化到 1 em 的轮廓，依次应用字号、逐字形变换、字形位置平移、运行到用户空间的矩阵，再应用列表和页面变换。位置是绝对偏移，推进量供度量使用，禁止再次累加。组合符允许零推进，双向文本位置可以不单调。字体坐标翻转只做一次，已定位的竖排字形不能再次旋转。

### 轮廓与图集

| 情况 | 处理 |
| --- | --- |
| 大倍率、渐变、描边或复杂变换 | 优先复用归一化轮廓，沿路径管线绘制。轮廓为空表示已知无墨迹 |
| 高频小字号纯色正文 | 缓存覆盖率，按相邻绘制次序批量提交实例。颜色由本次画刷决定 |
| 彩色或仅有位图的字形 | 保留基线偏移、颜色和透明度，不用普通文字颜色覆盖彩色像素 |
| 强制模式无法满足 | 明确失败。自动模式仅在能保持语义时切换，不能漏字或重新塑形 |

[字形缓存](Sources/MVG/GlyphAtlas.swift) 按资源域、实际字体与字形、线性变换、亚像素相位、栅格策略和抗锯齿配置区分。整数平移可复用相同覆盖率。变体轴或字体修订变化必须产生新的字体身份。实现使用 1024 像素边长的图集页，单页最多 65,536 个实例。单色与彩色分开，遇到非文字操作、组边界或不兼容状态时结束批次。淘汰缓存不得使已提交的纹理槽失效。

[轮廓准备](Sources/MVG/GlyphCompute.swift) 在设备坐标下将二次和三次曲线细分为有向边，省略水平边，并闭合各个子路径。单字形限制为 1024 × 1024 像素、65,536 条边。精确相位和四分之一像素相位使用同一个 [Metal 核函数](Sources/MVG/Kernels/glyph_atlas.metal)。每组 32 × 4 个线程处理一个槽的四行，在宽度为 32 的 SIMD 组内共享扫描线交点。每个像素累加裁到该像素的有向梯形面积，取绝对值后限幅写入 R8。字形有重叠轮廓时，面积累加与精确求轮廓并集可能有差异。已有位图字形按图像绘制，包含这种图像的文字组不复用整组实例。

[常驻图集](Sources/MVG/ResidentGlyphCache.swift) 由每个 Metal 后端独立持有，按最近使用顺序淘汰，最多 24 张，纹理目标上限为 24 MiB 和 GPU 预算四分之一中的较小值。轮廓图集用 GPU 私有纹理。使用字体位图时，单色取 Alpha 字节存为 R8，彩色保留预乘 RGBA8。每个 CPU 字形样本带唯一标识，准备好的批次只记录样本和实例索引。提交时先查找全部命中的图集，再试排缺失字形，全部放得下才写入对应矩形并生成实例纹理坐标。不同批次可共享只读图集，禁止写入仍被在途命令持有的纹理。

字形实例缓冲优先按 Metal 实测分配量记账。驱动返回零时，取共享缓冲的堆分配估值与实际长度的较大者，按系统页向上取整，再检查单图集限制与全局 GPU 预算。复用同一缓冲不重复计费。

每张图集最多 4096 个槽，独立计入 CPU 元数据与 GPU 纹理预算，单张纹理最多占 GPU 预算的八分之一。准入时保留单帧纹理的回退空间，命中后释放未使用的预留。清理缓存只移除持有关系，最后一个提交释放引用时归还预算。常驻和临时图集均在采样前用同一命令缓冲区生成缺失的覆盖率，按最坏情况预留任务头和有向边缓冲。写入中的图集在命令完成后才对其他提交可见，取消或失败的写入不发布。跟踪中的 hits、misses 统计 CPU 字形缓存，computedGlyphs 统计编码到 GPU 的槽数，atlasBytes 仅统计从 CPU 上传的位图字节，不含轮廓和实例缓冲。

字体实例保存不可变度量。HarfBuzz 字面按作用域和实例共享图集，其他提供方按显示列表隔离修订。竖排方向由原始字形变换决定。字形样本表轮换与定位结果分开，单色、彩色样本合计最多 32768 项，有向边和像素合计上限为 24 MiB 和 CPU 预算八分之一中的较小值。

同一不可变列表中连续文字命令按首条选中命令、完整变换、画布、索引方式、栅格策略和文字抗锯齿方式复用实例，不跨裁切或非文字命令，不舍入亚像素相位。最多 64 组，含所引用字形按保守值计费，不超过 32 MiB 和 CPU 预算八分之一中的较小值。每张图集独立保存最多 32 个实例缓冲（不超过 1 MiB 和 GPU 预算的 1/32），键为冻结批次标识。换图集需要重新解析纹理坐标；在途提交保留旧缓冲和预算租约。预算不足时使用已预留的单帧缓冲，清理时释放缓存持有的引用。

#### EPUB 轮廓图集对照

macOS Release 以 `ff016a3f` 的 Quartz 图集为基线，交替运行五轮 `testMatchedProseProfile` 和 `testRealBookSinglePageProfile`。下表使用默认四分之一像素相位，各列依次列出基线与 Compute 结果。首次绘制取五次中位数，重绘取每轮后三次共十五次中位数。误差按同一 HB 快照的系统绘制计算，单位为 8 位通道值。

| 页面 | CPU 字形准备 ms | 首次绘制 ms | 重绘 ms | RGBA 平均绝对误差 |
| --- | --- | --- | --- | --- |
| 英文样书单页 | 7.130 → 3.998 | 12.402 → 12.702 | 1.765 → 1.737 | 0.915 → 0.920 |
| 中文样书单页 | 8.757 → 5.151 | 17.720 → 16.910 | 1.689 → 1.663 | 0.608 → 0.640 |
| 英文等版心正文 | 4.008 → 2.173 | 8.472 → 11.433 | 1.304 → 1.306 | 0.509 → 0.512 |
| 中文等版心正文 | 5.939 → 4.377 | 11.258 → 13.058 | 1.403 → 1.381 | 0.622 → 0.625 |

两种等版心正文首次绘制均未上传字形位图，重绘均无新增栅格化。首次绘制时等待 GPU 启动和执行的时间增加，抵消了部分或全部 CPU 收益。独立 HB 三个样书章节共 58 页，逐章最差页灰度平均绝对误差从 2.075、1.635、0.609 变为 2.088、1.793、0.612。保留原阈值 3。以上数据只覆盖本机，未在 iPad 实机测时。

## 编译与瓦片

### 从列表建立空间索引

[编译器](Sources/MVG/Compiler.swift) 递归编译子列表和效果输入，共享相同子树。一次编译在临时表中完成，全部成功后才发布缓存。编译产物保留页面坐标的命令、轮廓、资源依赖和空间层次，不保存固定倍率的曲线展平结果、可写设备缓冲区或纹理槽。

[空间索引](Sources/MVG/SpatialIndex.swift) 以页面墨迹范围建包围盒层次结构。沿较长轴对中心点做三向分区，只定位中位边界，不在每一层对子树完整排序。连续 16 次未能定位时只排序剩余区间。叶节点至多包含八个条目。完整覆盖至少 1024 条命令且无文字和嵌套裁剪的请求按命令序号标记可见项，局部查询仍遍历层次索引。一个文字命令可有多个字形条目。子列表的每次放置各有父级范围，进入子列表后复用它自己的索引。

- 描边先在局部空间扩大端帽与斜接范围，再变换包围盒。斜切和非等比缩放下，直接给设备矩形增加半个线宽会漏掉尖角。
- 轮廓、图片、效果和裁剪分别计算保守范围。无法证明安全时退到包含它的组或页面。只有确定无墨迹的条目才能排除。
- intersecting 返回按原始绘制序排列、去重的零基命令号。字形子集供内部重放。父链接和匹配结束位置用于补回裁剪及分组，不能按索引树遍历顺序直接绘制。

### 局部请求的等价性

1. 校验 PixelRegion 的正宽高与坐标加法。请求矩形按半开区间解释。整页请求与局部请求使用相同算法。
2. 从目标区域向外扩展覆盖率、采样和效果需要的邻域。逆变换扩展矩形的四角，向外取保守页面范围。遇到旋转或斜切时，两个对角点不够。
3. 查询候选，补齐祖先开闭命令。逐个放置逆变换到子列表空间，分别计算裁剪。多个窗口、重复图案或双页对同一列表的放置不能共享可变裁剪状态。
4. [重放](Sources/MVG/PageReplay.swift) 保留原顺序和组边界。效果输出与目标相交时，反查其输入需要的完整范围。模糊依赖核半径内的邻域，偏移需要反向平移，引用前一结果的滤镜需保留相应中间面。
5. 只交付请求区域。假设请求为横向 [256, 512)，左侧需额外两个像素，则采样从 254 开始，输出从局部第 2 列复制 256 列。邻瓦片独立取得自己的边界样本，不能把重叠列重复混合。

实现对整页可采用顺序扫描，对局部区域使用索引。两条路径的可见结果必须相同。针对不相交的透明组可以整体跳过，不能只跳过开头而让结束命令落入外层。

## 编码器

### 职责与边界

编码分两步。**场景编码**把单个光栅批次转换成内核可扫描的数据流。资源预算获准后，主机先把数据写入共享缓冲区和纹理。**命令编码**再按纹理依赖将各个计算或绘制步骤组织成 GPU 工作。前者决定内核读到哪些数据，后者决定这些数据何时可读、结果写到哪里。二者都是渲染器内部实现，宿主通过 prepare 和 submit 使用，不能直接修改标签或提交半个批次。

| 边界 | 输入 | 输出与所有权 |
| --- | --- | --- |
| [批次规划](Sources/MVG/RasterPlan.swift) | 局部重放选中的有序命令、采样窗口和资源表 | 解析组依赖，生成批内图片槽、生成层标识、目标和前序输入。文字与特效在此之前或规划过程中转换为路径、图集或离屏任务 |
| [场景编码](Sources/MVG/Encoding.swift) | 批内 Scene、按槽排列的图像尺寸、生成层集合 | 每批独立生成 Encoding，交回计划持有。编码过程中不访问文件、选择字体、分配 Metal 对象或修改原列表 |
| [缓冲布局](Sources/MVG/Arena.swift) | 流长、目标尺寸、背景、覆盖模式和容量增长系数 | 为该批确定段表、配置、临时区容量与执行顺序。固定流和可变工作区分别计算 |
| [命令编码](Sources/MVG/MetalWork.swift) | 计划、已分配资源、管线及命令缓冲区 | 按依赖顺序写入命令。提交、取消、完成回调和资源归还由[提交层](#提交与取消)负责 |

共享几何保留双精度到局部化边界。编译与重放先组合页面、实例和采样窗口变换，再生成批内浮点几何。必须在转换后再次检查有限性及可逆性。相同源路径在不同窗口下可能得到不同控制点和变换。编码流不是持久化文档格式，也不能作为跨设备的资源身份。以下常量描述当前 Swift 与 Metal 的内部二进制约定，不增加冻结接口。

### 路径与状态流

编码器按绘制顺序单向遍历。每批从未知变换、未知样式、零裁剪深度和空渐变表开始。连续相同的状态只写一次，变化时先写状态标签及对应值，再写几何。绘制顺序不能按画刷重排。状态复用只看当前批次，前批留下的纹理不能提供路径状态。

[路径扫描约定](Sources/MVG/Kernels/pathtag.h)以一个字节表示一个标签，每四个字节组成一个扫描字。路径与绘制分别做前缀扫描，通过路径序号对应。

| 标签 | 含义 | 关联数据 |
| --- | --- | --- |
| 0x20 | 切换变换 | 六个 Float32 位模式，依次为两个基向量和原点的 x、y |
| 0x40 | 切换样式 | 两个字，依次为 flags 和 Float32 线宽。填充线宽为零 |
| 0x09、0x0A、0x0B | 直线、二次、三次 | 低两位给出新增点数，0x08 表示 Float32，每点两个字。起点在子路径首段前写一次 |
| 0x04 | 与末段按位或，标记子路径结束 | 扫描时额外计入一个点，抵消子路径起点。相邻段共享端点 |
| 0x10 | 结束一条路径 | 对齐一条绘制命令。可含多个子路径，也可用于无几何的裁剪结束 |
| 0x00 | 扫描填充 | 不推进状态、点或路径游标 |

填充按位 30 区分奇偶与非零绕数。描边置位 31，位 29–28 保存连接，27–26 保存起始端帽，25–24 保存结束端帽，低 16 位保存 Float16 斜接限制。线宽必须为正且有限，斜接限制在 1 至 65,504 之间。虚线在进入该流前展开，标签不携带虚线数组。

- move 结束前一轮廓，首次有效段才写起点。没有起点的线段报错。若控制点和终点全部等于当前点则跳过该段，不能仅因终点回到起点而丢掉曲线。
- 填充自动闭合。显式闭合的描边在需要时补回起点的直线。为让 [flatten](Sources/MVG/Kernels/flatten.metal) 区分连接和端帽，闭合描边再写直线哨兵及首个有效方向点，开放描边写二次哨兵及起点、方向点。结束位加在哨兵上。普通哨兵不产生额外可见边。含显式线段或曲线且所有端点、控制点重合的子路径只写一个开放二次哨兵，三个点均为原点位置。此时零切向表示在画笔空间沿 X 轴分别绘制起止半端帽。仅 move 不生成哨兵。
- 空路径的普通画刷操作不写绘制标签。空裁剪仍改变作用域。裁剪起止都占一条路径和一条绘制命令，结束时无需重写变换或样式。若全批没有绘制，编码器改用透明单位矩形，使背景仍走同一覆盖管线。

### 绘制流与画刷

[绘制标签](Sources/MVG/Kernels/drawtag.h)同时标识操作和游标增量。每个非零标签推进一条路径，`tag & 1` 推进裁剪事件数，`(tag >> 2) & 7` 给出输入载荷字数，`(tag >> 6) & 15` 给出 GPU 派生信息字数。输入由 CPU 写入，派生区只预留容量，具体内容由 [draw_leaf](Sources/MVG/Kernels/draw_leaf.metal) 生成。下表一个点占两个字。

| 操作 | 十进制标签 | 输入字数 | 派生字数 | 输入顺序 |
| --- | ---: | ---: | ---: | --- |
| 实色 | 68 | 1 | 1 | 普通路径为预乘 RGBA8（低字节为红），高精度路径为颜色表索引 |
| 线性渐变 | 276 | 5 | 4 | 色带标识、起点、终点 |
| 双圆径向渐变 | 668 | 7 | 10 | 色带标识、焦点、圆心、内半径、外半径 |
| 扫描渐变 | 596 | 5 | 9 | 色带标识、中心、起止角各除以 2π |
| 图片 | 652 | 3 | 10 | 图像原点或浮点透明度、宽高打包字、采样字 |
| 模糊圆角矩形 | 724 | 5 | 11 | 与实色相同的颜色字、宽、高、受短边一半限制的圆角半径、标准差 |
| 开始裁剪或混合组 | 73 | 2 | 1 | 混合与合成模式、透明度 |
| 结束裁剪或混合组 | 33 | 0 | 0 | 无载荷 |

**渐变。** 共享层的 `GraphicsCore.Paint` 将填充、描边和规则交给录制器。`Brush.gradient` 携带 `GraphicsCore.Gradient`，Ink 将其几何、变换和颜色转换到底层场景。`MVG.Paint` 是 Scene 的着色源，`MVG.Gradient` 保存设备色带与采样参数。批内相等的渐变只编码一次。缓存键包括插值空间、Alpha 插值规则和延展方式。色标非空、位置在闭区间 [0, 1] 内且不递减。共享画刷先把直通色标转换到声明的插值空间。普通录制按两端 Alpha 加权，解除预乘后转换到工作空间，再预乘。SVG 录制将直通 RGB 和 Alpha 分别插值，保留全透明端点的原色，在转换到工作空间后才预乘。此规则同时适用于 512 点色带、分段色带、文字及离屏子列表。零 Alpha 写透明黑。MVG 的 CSS 背景保留原始位置并指定 sRGB 插值，重复平铺沿用相同规则。直接构造的设备色带沿用直通 sRGB 插值。

[色带编码](Sources/MVG/Encoding.swift)和[精细采样](Sources/MVG/Kernels/fine.metal)共用一个 32 位标识。低两位指定延展方式，位 31 区分以下两条路径。线性、双圆径向、扫描渐变的命令长度不变。

- **均匀色带**　仅两个色标且位置恰为 0 和 1 时，位 30–2 是纹理行号。每行 512 点，位置为 i / 511。普通路径读取最近 RGBA8，高精度路径对相邻 RGBA32Float 手动插值。纹理单独上传。
- **分段色带**　其余渐变置位 31，位 30–2 为相对 `knot_base` 的字偏移。表头低 31 位记录样本数。录制与透明度变换保留 Double 偏移。如果所有原始位置都能精确表示为 Float32，每项只写一个位置字。否则表头置位 31，每个位置写 Float32 高位和剩余差值的 Float32 近似。位置后跟一个预乘 RGBA8 字或四个预乘线性 Float32 字。预算使用对应的实际步长。
- **采样成本**　工作空间内的预乘线性插值只需端点。底层直通插值还要求两端 Alpha 相等，普通路径还要求颜色无需裁剪。常色段和零长段保留原始端点。其余变色段按 `max(32, ceil(511 × 段长))` 等分，丢弃舍入后重合的内部点。录制复用相邻同源空间的转换器，ICC 分段建表最多缓存 512 个直通色值对应的已转换颜色位置，按表释放。
- **边界语义**　先计算延展后的参数，再二分查找首个严格大于它的位置。首点之前取首色，末点之后取末色。命中同位置色标时取该组最后一个颜色，左侧逼近该组首色。高位相等时按残差相对零的位置判定左右。包围采样点的两端高位相同时，直接用残差求比例，避免两个近似值加回高位后相减丢失差值。只有两个不同位置之间允许插值。查找成本随样本数对数增长，不保证任意颜色空间下的解析精度。
- **几何**　三类渐变都在像素中心求值。线性投影使用逐像素融合乘加，按实际周期取小数部分，保留末端窄段。同心圆使用半径差计算参数，重合等半径圆在录制时处理。异心圆按终圆半径归一化，以起点圆心为原点，求解 `|p − t·Δc|² = (r₀ + t·Δr)²`。二次项为零时解线性方程，否则用根的乘积恢复较小绝对值的根，取半径非负的最大有效参数。无解区域透明，所有圆的公共切点取扩张起色或收缩末色。先将负参数截为零，再应用延展方式。扫描渐变用 atan2 求角度，圆心角度取零。

**图片。** [图片解码](Sources/MVG/Kernels/fine.h)从两个字的高、低 16 位分别读取 (x, y) 和 (宽, 高)。采样字的位 31 表示外部纹理，位 30–16 为批内索引（当前只用 0 至 63），位 15 为像素格式，位 14 为预乘标志，位 13–12 为采样质量，位 11–10 和 9–8 分别为横纵扩展模式，低八位为普通路径透明度。高精度路径中外部纹理原点固定为零，首字改传 Float32 透明度位模式，避免再次量化。普通图片与生成层统一选择采样质量。单位基向量加整数平移直接读取像素（0），其余变换按目标像素中心逆映射（2）。缩小和原尺寸使用线性权重，放大轴按源像素足迹从线性平滑过渡到单调三次权重。重排输入表必须同时重编码图片槽，不能只替换纹理绑定。

### 布局与偏移示例

[Config](Sources/MVG/Kernels/config.h) 的 27 个 UInt32 记录瓦片与目标尺寸、底色、路径与裁剪计数、分箱起点、六段基址、工作区容量、续批标志、输出原点、颜色表和分段色带基址。Arena 首部的槽偏移以**字节**计，各槽按 256 字节对齐。scene 槽内部的基址以相对该槽起点的 **UInt32 字**计。路径标签补零到 1,024 字节的整数倍才换算为字，余下各段紧接排列，无逐段 256 字节对齐。

高精度批次在样式段后追加预乘线性颜色表。第 26 字 color_base 为表的起始字偏移，值为零时使用普通路径。第 0 项为背景，其后每项占 4 字。精细内核用 packed_float4 读取，允许表首仅按 4 字节对齐。粗处理只透传索引，标签和命令步长保持一致。

第 27 字 `knot_base` 指向颜色表后的分段色带区。普通路径的颜色表长度为零。每批分段色带最多 2²⁴ 字（64 MiB），超限返回 capacityExceeded。[准备计划](Sources/MVG/RasterPlan.swift)按数组容量计算 CPU 用量，[Arena](Sources/MVG/Arena.swift)按实际字数扩大场景段并参与 GPU 准入。两个上限分别检查。

例如普通路径首次用单位变换和非零填充绘制红色三角形，路径依次为 A(0,0)、B(2,0)、C(0,2)、闭合。编码结果如下。

```text
tags        20 40 09 09 0D 10     十六进制字节，随后补 1,018 个零字节
points      A B C A               4 点，共 8 字
draws       68                    1 字
data        0xFF0000FF            1 字
transforms  1 0 0 1 0 0           6 个 Float32
styles      0 0                   2 字
```

六段基址依次为 0、256、264、265、266、272。场景占 274 字，即 1,096 字节。派生信息另占 1 字，裁剪事件为零。继续绘制相同样式和变换的三角形时，首两个状态标签可以省略。拆成新批次后必须重新写入。该例同时校验闭合点、结束位、标签补齐和两种偏移单位。

### Metal 命令编码与失败边界

1. 按计划准备图集、色带、图片、效果面和临时缓冲。上传段表、配置、六段流及可选的颜色表和分段色带，清零分配计数器。大路径扫描另清理补齐的归约区。其余临时区由生产内核覆盖，不能依赖池中上一次留下的值。
2. 先用渲染命令编码器生成所需字形图集。随后按批次顺序执行该批依赖的效果，再执行 [Arena 的计算编码](Sources/MVG/Renderer.swift)。每个计算步骤单独开始和结束编码，路径计数与瓦片化读取前序步骤写入的间接调度参数。
3. 计算缓冲槽 0 绑定整个 Arena。精细覆盖阶段的纹理槽 0、1、2 分别绑定目标、色带、前批结果，槽 3 至 66 绑定最多 64 张输入纹理。无前批或未占用的输入槽用色带占位，实际读取受续批标志及有效索引约束。精细覆盖线程组为 4 × 16，其余这些计算步骤为 256 × 1。
4. 编码结束仅表示命令已记录。编码中途失败时，不得提交只含前半段的结果。提交后按[预算与缓存](#预算与缓存)保留所有输入与工作区，到 GPU 完成后读取容量反馈，再决定发布或重新准备。

**限制与验收。** 单批最多 2²⁴ 个补齐前的路径标签、65,536 条绘制命令、16,384 个唯一渐变，裁剪嵌套深度最多 255。裁剪事件数按起止累计，不能用最大深度代替。每次改变标签或载荷时同步核对 Swift 写端、Metal 读端和 Arena 容量公式。验收至少包括以下三层。

- 字节级核对上述三角形、连续同状态、空场景、开放与闭合描边、同位置色标、空裁剪和嵌套组。检查输入载荷总字数、派生区总字数及路径数与绘制数一致。
- 调度级覆盖标签长度 1,024 字节边界、256 KiB 前后的小扫描与分级扫描、超过 256 个裁剪事件、纹理换槽和续批。故意输入无效几何、失配裁剪和过量资源，确认失败不发布。
- 像素级对照整页与局部重放、单批与跨批、直接像素读取与缩放重采样。复用工作区后重复执行，确认结果不受上批内容影响。

## Metal 流水线

### 准备与编码

[设备准备](Sources/MVG/PageRenderer.swift) 在渲染器的串行执行域中复用编译器、字形缓存与容量反馈。按设备和内核配置复用管线。准备期间检查取消，构造本次采样区域的光栅计划，预热所需管线。异步等待期间仍须维护工作项的独立身份，不能假设 actor 跨挂起点独占所有状态。

无纹理输入且不超过 65,536 条绘制命令的场景直接进入编码器，省去纹理槽重映射和整批复制。直线、二次和三次段按原顺序写入点流，跳过全退化段，保留首个非零切向与闭合标记。

**构建期预算。** [RasterPlan](Sources/MVG/RasterPlan.swift) 从 CPU 上限扣除自身大小，再按批次扣除已经编码的数组容量。无纹理直接编码、纹理重映射、嵌套效果及分条渲染共用这份余额。[Encoding](Sources/MVG/Encoding.swift) 在生成 512 点色带、分段色标和非线性插值样本之前，检查所需新增字数。点流容量达到 65,536 个 UInt32 后，扩容时预留约四分之一的余量。色带和分段数组使用相同的增长策略。每次预留至少满足当前写入，且请求值不能超过余额。分配器可能向上取整，编码每 256 条绘制命令、单路径每 4,096 条指令同时检查取消和容量，末尾补齐标签后再按实际容量检查一次。

构建期检查只对单份计划的命令流做提前拒绝。完整计划仍经资源池统一计费，包括批次元数据、图集、图片引用及上传暂存需求。单个计划超过硬上限返回 `capacityExceeded`，已有租约占用造成的竞争仍走清理和 `busy` 路径。提前拒绝不得预热或提交该计划的 GPU 工作，不得发布部分缓存。

公开 RenderRequest 入口仅缓存最近一次满足条件的不可变准备结果。要求单批次、无额外表面、至少 1024 条编码绘制命令，计划容量不超过 CPU 预算的四分之一。列表身份、矩阵、像素区域、采样、文字模式和目标颜色空间全部相同才复用。未命中时先释放旧条目，再按现有预算准入。缓存与调用者共享同一 CPU 租约，不重复计费。每次提交独立分配工作区和输出，不复用已绘制像素。

| 步骤 | 输入与处理 | 产物 |
| --- | --- | --- |
| [编码](Sources/MVG/Encoding.swift) | 按绘制次序编码路径标签、控制点、变换、画刷、裁剪和图片槽 | 紧凑的只读绘制流 |
| [空间分配](Sources/MVG/Arena.swift) | 检查加法、乘法、对齐、设备单缓冲区限制和线程组数量 | 本次提交的分段缓冲布局 |
| 路径与命令扫描 | 标签归约与前缀扫描，计算各段偏移，曲线展平，求绘制范围和裁剪层次 | 线段、边界和裁剪信息 |
| 分箱与粗处理 | 将命令分配到相交区域，计数并分配瓦片段，计算背景绕数 | 各瓦片保持顺序的局部命令 |
| 精细覆盖与着色 | 按填充规则求覆盖率，在画刷空间采样，合成图像、文字和分组 | 预乘像素和中间效果面 |
| [提交工作](Sources/MVG/MetalWork.swift) | 执行各批次与依赖的计算内核，裁掉外扩区，检查容量反馈 | 单采样输出纹理 |

[粗处理内核](Sources/MVG/Kernels/coarse.metal)将分箱后的绘制命令编排为瓦片指令，供精细覆盖阶段消费。主机编码的标签、结构跨度和资源绑定必须与内核一致。GPU 计数超过预留范围时置溢出标志，禁止越界写。即使命令缓冲区正常结束，仍要检查容量标志才能发布。

PDF 工作区重试按批次读取 [GPU 计数](Sources/MVG/Kernels/bump.h)。分箱、瓦片、曲线展开和路径计数分别使用 binning、tile、lines 和 seg_counts，包含本轮未能写入的槽位。路径计数失败时，后续 coarse 尚未生成 segments，不能用它估算需求。每个阶段独立取历次最大值，不随其他阶段的重试倍增。缺少有效计数时保留有界扩容。反馈按显示列表、采样区域、变换和渲染设置隔离，不进入跨页面形状缓存。首轮仍按几何规模估算，单工作区 512 MiB 上限和请求预算都继续生效。

[提交测试](Tests/MVGTests/SubmissionTests.swift)用 1536 × 1536 的 512 根柱条验证一次重试和 16 MiB 请求预算。逐像素核对不透明柱条、透明间隔、重复提交及非对齐视口裁切。该预算包含输出纹理，属于合成图表回归条件，不能代表所有页面的峰值内存。

### PDF 高倍率可见区域分块

阅读器把旋转后的整页像素尺寸与左上原点的可见矩形交给 [Viewport](Sources/PDFRenderer/Viewport.swift)。整页超过 16,000,000 像素，或超过 4,194,304 像素且可见面积小于一半时，按页面原点对齐网格，仅取相交块。各轴默认步长 512 像素，可见长度达到 1536 像素时该轴采用 1024 像素以减少提交次数。末行与末列收至页边。其余页面沿用单次视口绘制和水平 128、垂直 256 像素滚动余量。整页尺寸参与页面变换，局部重放只申请块大小的输出纹理。该策略约束绘制工作区与输出，不限制整页解析和源图解码内存。

只有同一文档实例、页码、页面框、旋转和整页像素尺寸才可借用上一帧相同位置与大小的纹理。串行准备区域以共享已编译场景，最多并行提交两块。新帧完成后整体发布，按块与视口交集拷贝至同一 drawable。取消或失败的请求不发布部分结果。阅读器的手势更新在同一网格覆盖范围内复用在途任务。

[视口回归](Tests/PDFProgramTests/ViewportTests.swift)以解析几何逐像素核对矩形、跨块平移、整图裁切和超大页右下角，另对比旧视口路径与分块路径各 11 次热平移的中位耗时。峰值使用 MVG 资源池的 GPU 记账，包含测试持有的输出，不包含系统合成和应用进程的其他分配。

### 有序分批

[光栅计划](Sources/MVG/RasterPlan.swift) 将绘制流划为顺序单元。每批重新映射输入纹理，后批以先前结果为背景。仅第一批清空目标。所有中间面都必须避免同时作为未同步的读写目标。

- 当前每批最多 64 张输入图片、65,536 条绘制指令，包含裁剪起止。优先在完整命令或完整组边界拆批。普通无混合、单位透明度的裁剪可在每个子批重新建立。
- 透明组、蒙版、隔离混合和跨命令滤镜必须保持整体语义。能先离屏合成时将结果视为一个输入，否则不可拆单元超限返回 capacityExceeded。不能跨过图片或效果命令合并两个文字批次。
- 分区按 256 × 256 像素计算，一次后端计划最多 256 个分区。大请求可按条带组织，保持统一的页面原点与跨界采样。单个临时缓冲区同时受设备上限与 512 MiB 限制。单项限制不替代总预算。
- [临时缓冲](Sources/MVG/Arena.swift)按点流和瓦片命令分别估算。点流超过 524,288 个 32 位字时，线段、计数及细分段初始槽位各按每点两个估算，命令区的可增长部分至少覆盖点流字数。溢出仍按倍数重试，分配前检查设备和总预算。
- 输入耗尽时可切换批次。数据相关的段数溢出只有在反馈给出更大的有效容量、预算允许且重试有界时才可重新准备。不能以减小画质、丢弃尾部命令或发布半张纹理解决。

### 采样与输出

`RenderRequest.output` 使用 `GraphicsCore.ColorSpace` 指定输出色彩空间，与画刷自身的插值空间独立。

冻结接口区分解析覆盖与四样本覆盖。多样本用于几何覆盖，输出解析成单采样纹理。覆盖率与画刷着色分开，不能把四个覆盖样本解释成四次图片解码。设备不支持指定策略时显式拒绝。[覆盖率内核](Sources/MVG/Kernels/fine.metal) 使用四个子像素位置计算绕数。八样本和十六样本仍供底层矢量绘制使用。

| 请求 | 目标契约 |
| --- | --- |
| sRGB | bgra8Unorm，预乘透明度 |
| 线性 sRGB 或 Display P3 | rgba16Float，预乘透明度，按请求的空间解释 |
| 其他未实现的色彩转换 | unsupportedFeature，不得直接重标色域 |
| 宿主提供的目标 | 同一设备，尺寸等于 region，格式相符，单采样，具备 renderTarget 用途。计算写入另需可写中间面或目标能力 |

[绘制请求](Sources/MVG/RenderRequest.swift) 先在双精度下减去区域原点，再用局部像素坐标生成重放计划。输出阶段使用[全屏三角形](Sources/MVG/Kernels/glyph_atlas.metal)逐像素读取计算结果，写入托管或外部目标。扩展线性 sRGB 输出保留负分量和大于 1 的分量，限制在半精度有限范围内。Display P3 输出在最后一步解除预乘，按 D65 原色矩阵转换，在目标色域裁切、编码并重新预乘。零透明度写透明黑。宿主只需提供可渲染目标。外部目标本身不计入引擎预算，中间面照常计费。

### 广色域与精度传递

同一 CompiledScene 可分别准备不同输出。依据 RenderRequest.output 选择工作面，PreparedScene 固定该选择。普通 sRGB 保留既有编码空间合成。线性 sRGB 和 Display P3 请求均在扩展线性 sRGB 下预乘合成，预期与编码空间混合的中间色调不同。宿主按请求解释纹理并匹配显示层色彩空间。

- [光栅计划](Sources/MVG/RasterPlan.swift) 将高精度图片上传、文字离屏面、蒙版、滤镜、分批续绘与主工作面设为 RGBA32Float。Alpha 蒙版读取覆盖率，亮度蒙版按线性 RGB 加权。颜色矩阵只限制 Alpha，偏移按透明边界手动双线性采样。
- [精细覆盖](Sources/MVG/Kernels/fine.metal) 的浅层裁剪保存浮点背景，深层溢出区按每像素 16 字节分配，普通路径仍按 4 字节计。溢出计数保持以像素为单位。
- [字形图集](Sources/MVG/Kernels/glyph_atlas.metal) 保留字形原生覆盖率与彩色位图精度。按实例解码着色值，在 RGBA16Float 目标中混合，避免依赖设备的 32 位浮点混合能力。管线缓存按目标格式区分。
- [分配计划](Sources/MVG/MetalWork.swift) 按实际纹理描述符和 Arena 尺寸准入。CPU 统计包括颜色表、色带及最大单张上传暂存，增长提示区分两种精度。超预算时返回错误，禁止自动降为 8 位。

## 几何精度与覆盖率

第 297 阶段评审提出以下内部改造方案。现有公开接口、默认抗锯齿模式及验收阈值保持不变。实测反例见文末。后续暂停按滤镜组合扩展几何精度分支。

### P0　先按填充规则求覆盖面积

[面积内核](Sources/MVG/Kernels/fine.metal) 用 64 位整数累计 Q30 有向面积，减少线段顺序对求和的影响。随后对非零规则取绝对值并饱和，对奇偶规则按周期 2 折叠。若像素内绕数只取 0 和 1 或 0 和 −1，这样计算成立。绕数可达 2 或同时出现正负区域时，先积分再应用规则会丢失空间分布。例如两个完全重合的同向轮廓覆盖 3/4 像素，绕数积分为 1.5，奇偶规则折叠得到 0.5，实际应为 0。第 297 阶段检查的 folded_coverage 和 paired_coverage 仅在非零规则的部分斜边情形触发，无法覆盖纯竖边和一般多重交叠。增加累加位数或细分线段均无法恢复丢失的信息。

1. 先建立独立 CPU Double 直线多边形对照。按像素边界、线段端点、线段与像素边界交点及段间交点的 y 坐标分带。带内从左侧初始绕数开始，按 x 有序扫描，合并同点的有向事件，按非零或奇偶谓词选择跨度，再积分梯形面积。端点使用半开区间。必须保留像素外轮廓贡献的初始绕数，不能只统计像素内的交点。
2. GPU 保留可证明简单的快速路径。用保守条件筛出需复算的像素，覆盖同向、反向、重合、短边、轴对齐边、自交与瓦片左侧绕数变化。候选不足以证明简单时进入复算。优先对少量边用固定容量分带扫描，溢出交给分批处理，限制相交事件数并计入请求预算。不得截断事件、静默回到有向面积或自动切换 MSAA。
3. 同一绘制命令内检验绕数。不同绘制命令的半透明叠绘仍按顺序混合。覆盖填充、裁剪及展开后的描边，验证反向轮廓抵消、子路径重排、跨瓦片、局部重放和预算不足。MSAA 是交叉检查，任意斜边的真值仍由独立面积计算给出。

#### 第 298 阶段的填充与裁剪实现

面积模式对每个像素记录是否出现至少两项分数贡献，包括只跨部分行的边和瓦片左侧的绕数变化。至多一项时，绕数只能在相邻整数之间变化，继续使用 Q30 积分。其余候选由 [winding_coverage](Sources/MVG/Kernels/fine.metal) 复算。

- 在像素坐标内按顶点、瓦片入口和左右边界交点分带。按半开区间选取活动边，以带起点和终点的横坐标为排序键，同一键的绕数变化合并。像素左侧的边压到左边界，连同瓦片背景提供初始绕数。
- 每带按横向顺序累计满足填充规则的跨度。相邻边可能交换次序时，只积分到最早交点，然后重排。带内跨度是线性函数，梯形积分不依赖固定采样点。简单绕数范围仍采用原 Q30 值。复算像素的半字节舍入只在浮点误差邻域向偶数方向微调，不把中间面量化成字节。
- 分带扫描直接复用瓦片线段表，按需重复扫描选取下一组边，不建立固定长度事件数组，不截断轮廓。额外存储为常数，执行成本随瓦片边数、分带数和带内不同边数增长。极密集交叉路径的时间预算和分批调度仍需专项验证。
- [编码器](Sources/MVG/Encoding.swift) 的样式位 21 表示已展开的描边或字形轮廓。原生描边、已展开描边和字形轮廓经 draw_flags 的位 1 进入已有的四字 CMD_STROKE，保留原轮廓积分与折返处理。普通填充和裁剪使用 CMD_FILL。两者的 MSAA 样本规则不变。此边界不按滤镜、画刷或文件名选择。

### P1　以设备像素误差决定曲线细分

第 297 阶段评审时，[图层规划](Sources/MVG/LayerEffects.swift) 通过 usesPageInputPrecision 分析滤镜列表和替换输入位置，[重放](Sources/MVG/PageReplay.swift) 传递页面、覆盖输入及图案标识。[编码器](Sources/MVG/Encoding.swift) 再按画刷、透明组和裁剪选择分支。圆形识别依赖闭合四段三次曲线、控制柄比例及变换后的弦长，存在 16、160、224 像素等分界。同一几何换渐变画刷、加入离屏层或改变等价路径的分段方式都可能改变精度。即使颜色表面使用浮点格式，滤镜仍会读到不同的源 Alpha。

当时[细分内核](Sources/MVG/Kernels/flatten.metal) 的一般填充、图案与长椭圆分别传入 1/4、1/64、1/128 像素容差。圆角和扁椭圆的专用分支在 1/4096 网格取整，按设备空间相邻控制点二阶差分的最大模 m 取 ceil(sqrt(24m)) 或 ceil(sqrt(8m)) 段，上限 100。对取整后的控制点定义的三次曲线，等参数分成 n 段时的弦误差上界为 3m/(4n²)。该界不含控制点吸附与输出顶点再次取整的误差。超过上限后不能再由此保证 1/32 或 3/32 像素目标。弦误差、原始圆转三次曲线的误差、像素覆盖率误差和最终字节误差需要分开测量。

- 在进入画刷编码前，按设备变换、采样网格和几何角色生成内部细分计划。相同几何在相同采样网格下的直接填充、渐变、裁剪、蒙版和滤镜源共享精度决策。保留滤镜依赖分析用于输入选择、采样范围和表面格式。描边单独计入偏移曲线、尖点、端帽与连接误差。字形图集和位图重采样保持各自的精度契约。
- 先用 1/32 像素作为一般填充候选弦误差做对照，保留已有更严格的目标。超过单段容量时用 de Casteljau 二分再计算，退化、近折返和非等比变换按设备空间复核。特殊形状识别只用于加速，必须通过同一误差检查。同步校验 Swift 与 [Metal 标志位](Sources/MVG/Kernels/pathtag.h) 的布局。
- 将几何决策和颜色决策分开验证。固定网格时不透明纯色与不透明渐变比较 Alpha，不比较不同的 RGB。相同画刷与等价透传滤镜比较预乘 RGBA 全图。显式圆用解析圆面积，任意三次曲线用独立高精度积分，分别定位形状转换和细分误差。

#### 第 299 阶段的设备空间细分

[编码器](Sources/MVG/Encoding.swift) 在画刷编码前只读路径、几何角色和变换。图案瓦片、页面、裁剪、蒙版、透明组、滤镜原图与替换输入不再传递精度开关。滤镜仍负责输入选择、采样范围、表面格式与合成。[样式位](Sources/MVG/Kernels/pathtag.h) 删除图案填充和扁椭圆标记，其他位不移位。

- 一般三次曲线和较大二次曲线在设备空间按 Bernstein 基求值。二次曲线先升阶。相对于起点所在像素取整控制点和输出点，网格为 1/4096 像素。采用上文的二阶差分界，普通曲线用系数 48，圆形与圆角专用路径用 24，对应 1/64 和 1/32 像素的弦误差目标。扁椭圆不再使用系数 8。
- 当估算超过 100 段，参数区间每次对半分，二阶差分上界缩到四分之一。各区间使用同一保守段数，在原曲线上求值，避免子区间端点分别舍入。一次预留全部线段，容量不足沿用溢出检查。长椭圆和浅弧保留 1/128 像素 Euler 容差，填充的单区间超过 100 段时继续二分。
- 字形、展开描边和紧凑二次段保留原 Euler 方案。紧凑二次段按升阶后控制点和终点相对起点在设备两轴的最大偏移不超过 32 像素判定。此分支仍为 1/4 像素容差，不适用 Bernstein 弦误差界。原生描边的偏移、端帽与连接算法不变。几何策略一致不代表不同栅格、不同坐标降精度或颜色空间下的最终字节必然相等。

### P2　稳定重放并限定成本

第 298 阶段完成填充与裁剪覆盖率修复，第 299 阶段统一设备空间细分。第 300、301 阶段处理投影精度后，第 302 阶段将整页与局部重放统一到同一设备瓦片网格。性能与容量的专项测量仍需继续。

[局部路径](Sources/MVG/LocalPath.swift) 先用双精度处理远端控制点和局部平移。[渲染请求](Sources/MVG/RenderRequest.swift) 在平移之前保留窗口原点模 16 的余量。几何在瓦片坐标中光栅化。画刷默认在窗口坐标中求值，线性渐变、径向渐变与高质量位图使用同一有界设备坐标计算逆变换和像素中心。[瓦片切分](Sources/MVG/Kernels/path_tiling.metal) 对所有线段从原始端点独立求进出交点。比较整图与局部输出时，先使用相同线段检查端点、求交及覆盖率，再加入离屏采样和颜色转换。

按请求统计生成线段数、复杂像素比例、每像素最大事件数、临时缓冲峰值、重新分配次数及 GPU 时间。将细分与复算容量纳入 Arena 预估、硬预算和取消检查。用 tiger、paris-30k、中文整页和密集自交路径比较前后分布。每批在 macOS 和 iPad 模拟器上运行系统与 Metal 的 resvg 严格集及全集，逐项检查判定、均差、超差比例和独立对照。固定 PNG 和像素阈值不变，不能用通过总数相同代替逐项比较。

## 提交与取消

submit 是共享接口中唯一的异步提交入口。render 顺序执行 prepare、submit 和票据等待。调用方负责保证提交期间目标没有其他写者。准备结果绑定设备与渲染器，另一实例不得拿它直接提交。设备不匹配与目标不合法分别报 deviceMismatch 和 invalidTarget。

### 两条生命周期

| 事件 | 结果状态 | 资源状态 |
| --- | --- | --- |
| 预检或准入失败 | 返回错误，不交付可用结果 | 释放已取得的临时预留 |
| 已获准，尚未交给 GPU | 可取消或放弃 | 不再提交时立即归还资源和名额 |
| 已提交，等待 GPU | 等待者可挂起，允许取消发布 | 所有输入、输出、图集页、临时面及缓冲区继续保活 |
| GPU 完成且所有检查通过 | 若尚未取消则原子发布成功 | 归还工作资源，输出租约转给结果 |
| GPU 失败或溢出无法恢复 | 禁止发布，唤醒全部等待者 | 完成回调回收本批占用，失败目标不可读取 |
| 提交后取消 | 票据不再发布成功 | 仍等 GPU 完成才能回收，外部目标也不能提前重写 |

[票据](Sources/MVG/Ticket.swift) 在首次编码和提交成功后返回。准入、设备和格式错误直接由提交入口抛出。一个独立任务等待完成并负责有限扩容重试。重试前释放失败输出。票据终态只决定一次。成功和取消竞争时先确定的终态获胜。cancel 幂等，result 可多次等待同一结果。取消某一个共享等待者只结束该等待，取消拥有整个 render 的任务则传播至其票据。CPU 取消不能证明 GPU 已经停止。宿主若需要立即复用外部目标，必须等设备完成的可验证信号，不能仅依据等待者退出。

[提交记录](Sources/MVG/Submission.swift) 和 [Metal 提交实现](Sources/MVG/MetalSubmission.swift) 处理命令缓冲区的生命周期。多个工作项共享一次完成回调时，先统一归还名额与工作租约，再唤醒等待者，避免排队者看到仅归还了一部分的状态。唤醒与用户回调在锁外完成。

### 错误与恢复

| 情形 | 宿主处理 |
| --- | --- |
| invalidState、invalidGeometry | 修正命令配对、数值或范围，不重复提交相同无效输入 |
| staleResource | 依据同一出版物修订重新获取快照，丢弃旧准备结果 |
| unsupportedFeature | 在宿主允许时对同一内容代次整体切换后端 |
| capacityExceeded | 缩小请求区域或重新划分语义独立的组。不可切分时明确失败 |
| busy | 释放不可见输出或等待已有任务完成。合并被新视口覆盖的请求 |
| abandoned、任务取消 | 终止对应工作，保留最后一张有效画面，不触发质量降级 |
| gpuFailure | 丢弃输出并记录设备错误。重建设备资源后才可重试 |

## 预算与缓存

### 预算准入

MVGBudget 分别限制 CPU 字节、GPU 字节与在途数。所有值为正。每一类内存按唯一分配计费，资源被多个列表或命令引用时增加租约，不重复增加物理分配大小。共享内存设备仍要区分引擎的逻辑预算与操作系统报告的物理占用。

- CPU 计入编译计划、索引、可重建字形、输入转换和上传暂存。GPU 计入引擎持有的输入、图集、设备缓冲、离屏面、抗锯齿开销以及仍在被读取的输出。宿主自有目标单列，其引发的中间分配仍计入引擎。
- 对每个池分别计算本次新增峰值。先检查单项与整批是否能独立装入，再检查现有不可回收占用。先预留，后分配。分配失败回滚全部预留。增长重试必须计入新旧存储重叠的时间段。
- 区分永久超限和暂时占用。若单批需要 90 MiB、预算为 80 MiB，空池也无法满足。若需要 50 MiB、宿主仍持有 40 MiB 输出且没有工作将自动释放，返回 busy。只有独立完成的在途工作能腾出空间时，才允许有界等待。
- [资源池](Sources/MVG/ResourcePool.swift) 在取消排队、提交失败和完成回调中必须恰好释放一次。trim 仅清理无租约的可重建对象。usage 的当前值反映仍持有的分配，峰值从实例创建开始累计，不能因 trim 重置。

### 使用量的计量范围

`usage()` 同时读取两类当前值、峰值和在途数。CPU 按不可变计划的主要数组容量、索引、轮廓、图集及上传位图计费。同一编译子计划只有一个租约。同一 CGImage 被重复放置或跨瓦片引用时按对象身份计一次，最后一份租约释放才扣除。串行上传按最大单张位图预留转换空间。GPU 先按设备分配对齐要求预留，若全部资源提供可用的分配大小，再归还差额。托管输出将租约绑定到纹理，单独持有纹理仍会保留计费。

`trim()` 清空编译缓存、最近的准备结果、图集印模、容量提示和可重建管线。持有编译结果、准备结果或输出会延长对应租约。重新提交存活的准备结果可按需重建管线。缓存清理与 GPU 资源释放互相独立。

### 缓存身份与失效

以下是各层必须区分的输入，宿主可按相同规则复用结果。缓存未命中不能改变绘制内容。

| 对象 | 关键输入 | 可复用与失效条件 |
| --- | --- | --- |
| 编译计划 | 列表身份、传递资源版本和编译规则 | 平移、倍率、请求优先级变化不重编译。引用修订变化重建受影响的祖先 |
| 路径与字形轮廓 | 路径内容，或字体实例、变体轴与字形号 | 不含画刷颜色。轮廓与设备采样结果分别缓存 |
| 图片与覆盖率 | 图片作用域、键和修订，或字形身份、变换和相位 | 区分方向、采样方式、颜色表示与设备。禁止同名跨书复用 |
| 管线与临时分配 | 设备、内核配置、格式与容量 | 设备切换重新创建。容量提示只预测空间，不证明内容相同 |
| 宿主瓦片 | 内容代次、完整像素变换、区域、采样、文字策略和输出空间 | 请求顺序不影响结果。涉及背景的混合还需区分所依赖的背景 |

实现中编译器保留最近 16 项计划。字形印模缓存采用 8 MiB 和 4096 项清理阈值。准备阶段最多保存 128 项增长提示，不借此保留整张纹理。上述局部阈值不能替代 CPU 和 GPU 总峰值统计。


## 宿主集成

### SVG 场景与效果

SVGRecorder.record 从已求值的 SVGScene 生成独立 DisplayList。先验证引用、定义、资源与效果支持范围，再在临时列表中录制。任何子树失败都丢弃本次结果。适配器不重新解析 XML、不重新匹配 CSS，也不把文字交回系统塑形。宿主可以将成功的列表放入页面多次。

1. [SVG 录制](Sources/SVGRenderer/SVGRecorder.swift) 直接使用场景的资源表、图片和字体标识。子列表按直接引用封存，沿用宿主作用域。保留逐字位置、局部变换和运行矩阵。彩色位图由字体租约按目标倍率提供。
2. [画刷转换](Sources/MVG/Ink.swift) 对齐画笔与画刷空间。支持线性、双圆径向和锥形渐变。保留场景指定的色标空间、插值空间、重复、反射和边缘延伸。径向渐变保留焦点、内半径和圆锥外透明区域。变换可包含斜切和非等比缩放。
3. 图案按定义坐标、平铺范围和目标裁剪展开。无效果的单路径裁剪直接进入裁剪栈。复杂裁剪按并集求覆盖，不能把并集误写为多次连续取交。
4. [离屏合成](Sources/MVG/LayerEffects.swift) 分开录制内容、裁剪与蒙版。[效果内核](Sources/MVG/Kernels/layer_effect.metal) 按依赖顺序执行双轴高斯模糊、偏移、非预乘颜色矩阵及局部填色和引用已有结果的七种滤镜混合。随后应用裁剪并集、Alpha 或亮度蒙版，最后应用组透明度。相交的效果组需要保留完整输入，不能先截掉瓦片外的滤镜源。

**实现限制**　适配器的临时列表递归深度上限为 32，图案与效果共用 10 万条命令预算，重复实例按展开成本计入。虚线数组最多 4096 项，控制多边形长度与子路径重启次数估算的上限为 50 万段。效果层单轴最多 16,384 像素，还受分区上限约束。高斯滤镜以三倍标准差向上取整确定核范围，每轴最多 2.56 亿次采样或等价的前缀和读写。直接卷积路径支持单轴标准差不超过 256 设备像素，宽核路径受表面和工作量预算约束。无法保持语义时报告 unsupportedFeature，超过容量报告 capacityExceeded。

### CSS 盒与装饰

宿主提供最终盒范围、边距、背景定位区、圆角、边框和字形基线。按共同缩放因子约束相邻圆角，内外曲线采用同一盒坐标。背景色先绘制，多层背景按从后到前的顺序分别定位、平铺与裁剪。用完整定位区计算渐变和图案起点，不能以可见瓦片重新设置起点。

[背景](Sources/MVG/CSSBackground.swift)、[边框](Sources/MVG/CSSBorder.swift)和[文字装饰](Sources/MVG/CSSTextDecoration.swift)转换为普通绘制命令。装饰随基线方向和局部变换定位，跨片段的相位由宿主保持。宿主明确下划线、上划线、文字和删除线的前后次序。图形装饰不能产生额外的文本范围。

### 电子书页面、交互与呈现

[EBook 页面契约](../EBook/DESIGN.md#冻结接口) 决定布局、文字映射、图片、公式与矢量子树。每叶可录制为独立列表，双页组合只增加叶到整组的变换与裁剪。跨章左右页各自保持资源域。RTL 影响叶的放置顺序，不能改变原文顺序。表格滚动偏移只扣除一次。

- 视图命中按窗口、整组、叶、局部片段的逆变换回到排版空间，再由宿主查询文字映射、链接和无障碍节点。跨页选择按原文域分段。设备像素和字形序号不能充当书签或 CFI。
- 把可以独立合成的纸张、底层高亮、正文和顶层标记分别缓存。更改选区或朗读范围只替换动态片段。若混合需要下层像素，则重放受影响的最小完整组，不得把底层高亮直接改画到正文上方。
- 窗口为内容、布局和视口维护代次。发布前核对代次与目标区域，双页两叶必须属于同一显示请求。过期结果可以释放，不能覆盖新画面。阅读器在下一组就绪前继续显示已完成的一组。
- 前向预取服从可见区域预算。换向时保留仍可见和刚离开的内容，撤销过期预取。设备呈现时间由宿主采集，GPU 回调时间只能证明渲染工作完成。
- 对允许回退的错误，宿主可将同一快照的整个显示单元交给独立系统后端一次。禁止左、右叶混用不同代次，禁止遇到取消或失效快照时重新启动回退。MVG 核心不打开书包、不管理窗口，也不自行切换后端。

## 验收

下表是设计门槛。每份报告要记录设备、系统、样本、字体、构建、预算、倍率、采样、冷热状态、样本数、失败数及跳过原因。像素比较统一方向、色域和预乘表示。不得用两个共享错误的实现互相证明正确。

| 项目 | 输入与判定 |
| --- | --- |
| 精度和接缝 | 原点及 ±8,388,608 偏移下分别测 0.25、0.5、0.75 像素位置。局部投影误差 ≤ 1/256 像素。平移等价图及确定性拼接逐通道差 ≤ 1，另测十亿量级的曲线控制点 |
| 索引与复用 | 对同一页完整扫描和索引重放，覆盖旋转、斜切、负坐标、裁剪、虚线、图案与透明组。预热后两个倍率交替查询 100 个瓦片，新增解析、布局和编译次数均为 0 |
| 有序分批 | 63、64、65、129 张独立纹理与跨界裁剪组，和等价参考图逐通道差 ≤ 1。不可切分的超限组发布数为 0 |
| SVG 对照 | 同一场景分别检查位图导出与 Metal 整页和中央半宽半高区域。8 位通道平均绝对误差 < 3，任一通道差超过 32 的像素占比 < 5.5%。Metal 局部与自身整页对应区平均误差 < 0.5。另查内部采样点与外部虎图的已知几何 |
| 文字与字体 | 使用 HarfBuzz 字面和独立几何对照核对中英文、阿拉伯文、连字、组合符、竖排、注音和 Emoji。两书同名字体交替 100 次，错误命中为 0。强制图集淘汰并维持三帧在途，检查槽位和颜色 |
| 封存与关书 | 模拟关闭与封存竞争、缺图、失效修订、不同作用域同名资源、重复子树和环。失败不得留下半成品，成功快照在文档关闭且设备缓存淘汰后仍能重放 |
| 并发与资源 | 三窗口，三个在途名额，1,000 次提交。覆盖错误设备、提交前后取消、等待者退出、乱序完成、GPU 失败及有界溢出重试。CPU、GPU 峰值各自不越预算，释放结果并排空后在途数和未归还租约数均为 0 |
| 阅读交互 | 跨章双页、RTL、图片页和表格局部坐标往返误差 ≤ 0.01 逻辑点。页界、原文域、合法插入点和书签往返保持一致。静态层可独立复用时更新高亮 100 次，正文不重编码，无旧标记残留 |
| 持续呈现 | 固定滚速预热后每次 30 秒，重复三次。按实际刷新档位分段，目标为新内容呈现帧数 ≥ 目标帧数的 99%，P95 帧间隔 ≤ 1.1 个刷新周期。重复提交不计为新帧 |

单页冷渲染、热缓存、连续拖动、反向翻页分别报告 P50、P95、资源峰值和在途峰值。持续滚动另报每秒屏高、预取命中、重复帧和丢帧。120 Hz 的 8.33 ms 是呈现周期，不能直接用作所有复杂页冷渲染的时限。模拟器可验功能，设备吞吐与内存门槛需要真机实测。

### 验证入口

- [整页](Tests/MVGTests/WholePageTests.swift)、[瓦片](Tests/MVGTests/TileTests.swift)、[多样本](Tests/MVGTests/MSAATests.swift)、[文字](Tests/MVGTests/HarfBuzzTests.swift)、[CSS](Tests/MVGTests/CSSDrawingTests.swift)和[提交](Tests/MVGTests/SubmissionTests.swift)分别验证录制、重放和资源生命周期。
- [SVG 对照](Tests/SVGRendererTests/ComparisonTests.swift)、[场景](Tests/SVGRendererTests/SVGTests.swift)和[路径](Tests/SVGRendererTests/SVGPathTests.swift)验证系统与 Metal 输出。外部 tiger.svg 由宿主提供，缺少时显式记录跳过。
- [resvg 上游参考图](../SVG/DESIGN.md#resvg-参考图对照)分开核对系统和 Metal 输出。用 `python3 Tests/run-resvg.py --survey --prefix masking/` 调查蒙版与裁剪，去掉 `--survey` 后对选定范围严格断言。
- 在包目录运行下列命令。模拟器样本应随测试资源提供或通过可访问的测试路径传入。九包脚本在仓库根目录运行，检查接口指纹、依赖和客户端边界，不能代替 Metal 像素测试。

```sh
MVG_TIGER="$TIGER_SVG" swift test
TEST_RUNNER_MVG_TIGER="$TIGER_SVG" xcodebuild -scheme MVG-Package \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test
```

## 冻结接口

MVG 核心通过 VectorRenderer.snapshotBytes 返回纹理字节。需要 CGImage 的调用者导入 MVGCG，使用 [VectorRenderer.snapshot 和 VectorPath 的 CGPath 初始化器](Sources/MVGCG/Quartz.swift)。[SVGMetalCanvas](Sources/MVGCG/SVGMetalCanvas.swift) 负责同步位图导出。桥接扩展随 MVGCG 的实际符号图一同冻结。

以下两段声明是[九包验证脚本](../../Tests/verify-shared-contracts.py)读取的唯一 MVG 接口来源。函数体占位仅供类型检查。接口变更须依照[统一契约](../GraphicsContracts.md)评审，文档移动不改变声明指纹。

录制、文档与页面、场景、提交和资源管理构成跨包主接口。底层矢量场景与同步绘制、已求值 CSS 参数、字体与排版适配同样公开，分别在声明中分组。两层一起冻结。SVG 桥还公开了定义在外部类型 `VectorPath` 上的初始化器和路径读取属性。新增公开扩展必须与主模块声明一起评审。

`invalidResource` 表示资源缺失或域不匹配，`missingGlyph` 表示请求的字形不可取得，`invalidSubmission` 表示提交状态或命令缓冲不符合约束。列表身份由 `DisplayList.id` 生成，编译后保留为 `CompiledScene.listID`。提交隔离按 Swift 6.2 及以上编译器的 `nonisolated(nonsending)` 分支冻结，调用方可以从主执行器传入纹理。旧编译器的显式 isolation 参数不在本次验证范围。声明模型中转调初始化器的预算仅用于表达委托关系，实际预算由产品设置。

### MVG

```swift
// Module: MVG
import GraphicsCore
import Metal
import Foundation
import GraphicsCoreHB

public typealias Point = SIMD2<Float>
public struct RGBA: Sendable, Hashable {
    public init(_ red: Float, _ green: Float, _ blue: Float, _ alpha: Float = 1) { fatalError() }
    public static let clear = RGBA(0, 0, 0, 0)
    public static let black = RGBA(0, 0, 0)
    public static let white = RGBA(1, 1, 1)
}
public struct Gradient: Sendable, Hashable {
    public struct Stop: Sendable, Hashable {
        public init(_ offset: Float, _ color: RGBA) { fatalError() }
    }
    public enum Extend: UInt32, Sendable { case pad, repeatPattern, reflect }
    public init(_ stops: [Stop], extend: Extend = .pad) { fatalError() }
}
public enum Paint: Sendable {
    case solid(RGBA)
    case linear(Gradient, from: Point, to: Point)
    case radial(Gradient, center: Point, radius: Float)
    case sweep(Gradient, center: Point, startRadians: Float, endRadians: Float)
    case image(Int, opacity: Float = 1, extend: Gradient.Extend = .pad)
}
public enum MVGError: Error, Sendable {
    case invalidResource, missingGlyph, invalidSubmission
    case invalidState, invalidGeometry, staleResource, unsupportedFeature, deviceMismatch
    case invalidTarget, capacityExceeded, busy, abandoned, gpuFailure
}
public enum MVGBlend: Sendable { case normal, multiply, screen, overlay, darken, lighten }
public enum MVGMask: Sendable { case alpha(ImageID), luminance(ImageID) }
public struct MVGLayer: Sendable {
    public init(bounds: Rect2D, opacity: Double, blend: MVGBlend = .normal,
        mask: MVGMask? = nil, isolated: Bool = true) throws { fatalError() }
}
public protocol MVGContext: AnyObject {
    var transform: Affine2D { get }
    func save() throws
    func restore() throws
    func concat(_ matrix: Affine2D) throws
    func clip(_ path: [PathElement2D], rule: FillRule) throws
    func beginLayer(_ layer: MVGLayer) throws
    func endLayer() throws
    func draw(path: [PathElement2D], paint: GraphicsCore.Paint) throws
    func draw(text: TextBlob, paint: GraphicsCore.Paint) throws
    func draw(image: ImageID, in frame: Rect2D) throws
    func draw(list: DisplayList, transform: Affine2D, opacity: Double) throws
}
public protocol MVGDocument: Sendable {
    var pageCount: Int { get }
    func page(at index: Int) async throws -> any MVGPage
}
public protocol MVGPage: Sendable {
    var bounds: Rect2D { get }
    func displayList() async throws -> DisplayList
}
public struct DisplayList: Sendable {
    public let id: UUID
    public let bounds: Rect2D
    public let resources: ResourceTable
    public let commandCount: Int
}
public final class MVGRecorder: MVGContext {
    public init(bounds: Rect2D, resources: ResourceTable) throws { fatalError() }
    public var transform: Affine2D { fatalError() }
    public func save() throws { fatalError() }
    public func restore() throws { fatalError() }
    public func concat(_ matrix: Affine2D) throws { fatalError() }
    public func clip(_ path: [PathElement2D], rule: FillRule) throws { fatalError() }
    public func beginLayer(_ layer: MVGLayer) throws { fatalError() }
    public func endLayer() throws { fatalError() }
    public func draw(path: [PathElement2D], paint: GraphicsCore.Paint) throws { fatalError() }
    public func draw(text: TextBlob, paint: GraphicsCore.Paint) throws { fatalError() }
    public func draw(image: ImageID, in rect: Rect2D) throws { fatalError() }
    public func draw(list child: DisplayList, transform matrix: Affine2D, opacity: Double) throws { fatalError() }
    public func drawCSSBox(_ box: CSSBox) throws { fatalError() }
    public func drawCSSBackground(_ box: CSSBox) throws { fatalError() }
    public func drawCSSBorder(_ box: CSSBox) throws { fatalError() }
    public func drawCSSTextDecoration(_ line: CSSTextDecoration) throws { fatalError() }
    public func finish() throws -> DisplayList { fatalError() }
}
public struct MVGBudget: Sendable {
    public let cpuBytes, gpuBytes, inFlight: Int
    public init(cpuBytes: Int, gpuBytes: Int, inFlight: Int) throws { fatalError() }
}
public enum MVGSampling: Sendable { case analytic, msaa4 }
public enum MVGTextMode: Sendable { case automatic, outlines, atlas }
public struct PixelRegion: Hashable, Sendable {
    public let x, y, width, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) throws { fatalError() }
}
public struct RenderRequest: Sendable {
    public let pageToPixels: Affine2D
    public let region: PixelRegion
    public let sampling: MVGSampling
    public let text: MVGTextMode
    public let output: ColorSpace
    public init(pageToPixels: Affine2D, region: PixelRegion, sampling: MVGSampling = .analytic,
        text: MVGTextMode = .automatic, output: ColorSpace = .sRGB) throws { fatalError() }
}
public struct CompiledScene: Sendable {
    public let listID: UUID
    public let bounds: Rect2D
    public func intersecting(_ bounds: Rect2D) throws -> [Int] { fatalError() }
}
public struct PreparedScene: Sendable {
    public let request: RenderRequest
}
public struct RenderedTile: Sendable {
    public let region: PixelRegion
    public var texture: any MTLTexture { fatalError() }
}
public protocol MVGTicket: Sendable {
    func cancel()
    func result() async throws -> RenderedTile
}
public struct MVGUsage: Sendable {
    public let cpuBytes, gpuBytes, peakCPUBytes, peakGPUBytes, inFlight: Int
}
public actor MVGRenderer {
    public nonisolated var unownedExecutor: UnownedSerialExecutor { fatalError() }
    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else { throw MVGError.deviceMismatch }
        try self.init(device: device, budget: .init(cpuBytes: 1, gpuBytes: 1, inFlight: 1))
    }
    public init(device: any MTLDevice, budget: MVGBudget) throws { fatalError() }
    public func compile(_ list: DisplayList) async throws -> CompiledScene { fatalError() }
    public func prepare(_ scene: CompiledScene, request: RenderRequest) async throws -> PreparedScene { fatalError() }
    public nonisolated(nonsending) func submit(_ prepared: PreparedScene, target: (any MTLTexture)? = nil)
        async throws -> any MVGTicket { fatalError() }
    public func render(_ scene: CompiledScene, request: RenderRequest) async throws -> RenderedTile { fatalError() }
    public func usage() -> MVGUsage { fatalError() }
    public func trim() { fatalError() }
}

// MARK: - 底层场景与同步绘制
public struct Transform: Sendable, Equatable {
    public init(_ a: Float = 1, _ b: Float = 0, _ c: Float = 0, _ d: Float = 1, _ tx: Float = 0,
        _ ty: Float = 0) { fatalError() }
    public static let identity: Transform = Transform()
    public static func translation(_ x: Float, _ y: Float) -> Transform { fatalError() }
    public static func scale(_ x: Float, _ y: Float) -> Transform { fatalError() }
    public static func rotation(_ radians: Float) -> Transform { fatalError() }
    public func apply(_ p: Point) -> Point { fatalError() }
    public static func * (l: Transform, r: Transform) -> Transform { fatalError() }
}
public struct VectorPath: Sendable {
    public init() { fatalError() }
    public mutating func move(to p: Point) { fatalError() }
    public mutating func line(to p: Point) { fatalError() }
    public mutating func quad(to p: Point, control c: Point) { fatalError() }
    public mutating func cubic(to p: Point, control1 c: Point, control2 d: Point) { fatalError() }
    public mutating func close() { fatalError() }
    public mutating func append(_ path: VectorPath) { fatalError() }
    public static func rect(_ x: Float, _ y: Float, _ width: Float, _ height: Float,
        radius: Float = 0) -> VectorPath { fatalError() }
    public static func ellipse(center: Point, radii: Point) -> VectorPath { fatalError() }
    public static func text(_ string: String, request: FontRequest, fonts: HBFonts? = nil) throws -> VectorPath { fatalError() }
}
public struct Stroke: Sendable, Equatable {
    public enum Join: UInt32, Sendable { case bevel, miter, round }
    public enum Cap: UInt32, Sendable { case butt, square, round }
    public var width: Float
    public var join: Stroke.Join
    public var startCap: Stroke.Cap
    public var endCap: Stroke.Cap
    public var miterLimit: Float
    public init(width: Float, join: Stroke.Join = .miter, cap: Stroke.Cap = .butt,
        miterLimit: Float = 4) { fatalError() }
}
public enum Blend: UInt32, Sendable {
    case normal
    case multiply
    case screen
    case overlay
    case darken
    case lighten
    case colorDodge
    case colorBurn
    case hardLight
    case softLight
    case difference
    case exclusion
    case hue
    case saturation
    case color
    case luminosity
    case clip = 128
}
public struct Scene: Sendable {
    public var background: RGBA
    public init(background: RGBA = .clear) { fatalError() }
    public mutating func fill(_ path: VectorPath, with paint: Paint, rule: FillRule = .nonZero,
        transform: Transform = .identity) { fatalError() }
    public mutating func stroke(_ path: VectorPath, with paint: Paint, style: Stroke,
        transform: Transform = .identity) { fatalError() }
    public mutating func blurredRect(center: Point, size: Point, radius: Float, standardDeviation sigma: Float,
        color: RGBA, transform: Transform = .identity) { fatalError() }
    public mutating func beginClip(_ path: VectorPath, rule: FillRule = .nonZero, transform: Transform = .identity,
        blend: Blend = .clip, opacity: Float = 1) { fatalError() }
    public mutating func endClip() { fatalError() }
}
public enum VectorError: Error, Equatable {
    case unavailable
    case allocation
    case invalidSize
    case invalidGeometry
    case invalidPaint
    case invalidClip
    case missingKernel(String)
    case capacityExceeded
    case gpu(String)
}
public enum Antialiasing: Sendable, CaseIterable {
    case area, msaa4, msaa8, msaa16
}
public final class VectorRenderer {
    public static func snapshotBytes(_ texture: any MTLTexture) throws -> Data { fatalError() }
    public let device: any MTLDevice
    public var scratchBytes: Int { fatalError() }
    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws { fatalError() }
    public func releaseResources() { fatalError() }
    public func render(_ scene: Scene, width: Int, height: Int, images: [any MTLTexture] = [],
        antialiasing: Antialiasing = .area) throws -> any MTLTexture { fatalError() }
}

// MARK: - 已求值的 CSS 绘制参数
public enum CSSGradient: Sendable {
    case linear(Gradient, angle: Double, span: Double = 1)
    case radial(Gradient, center: Point2D = .init(x: 0.5, y: 0.5), radii: Size2D? = nil)
    case conic(Gradient, center: Point2D = .init(x: 0.5, y: 0.5), from: Double = 0, span: Double = 1)
}
public struct CSSBackground: Sendable {
    public enum Source: Sendable { case image(ImageID), gradient(CSSGradient), none }
    public enum Repetition: Sendable { case none, x, y, both }
    public var source: CSSBackground.Source
    public var origin: CSSBox.Area
    public var clip: CSSBox.Area
    public var size: Size2D?
    public var position: Point2D
    public var offset: Point2D
    public var repetition: CSSBackground.Repetition
    public init(_ source: CSSBackground.Source, origin: CSSBox.Area = .padding, clip: CSSBox.Area = .border,
        size: Size2D? = nil, position: Point2D = .init(x: 0, y: 0), offset: Point2D = .init(x: 0, y: 0),
        repetition: CSSBackground.Repetition = .both) { fatalError() }
}
public struct CSSEdges<Value: Sendable>: Sendable {
    public var top: Value
    public var right: Value
    public var bottom: Value
    public var left: Value
    public init(top: Value, right: Value, bottom: Value, left: Value) { fatalError() }
    public init(_ all: Value) { fatalError() }
}
public struct CSSCorners: Sendable {
    public var topLeft: Size2D
    public var topRight: Size2D
    public var bottomRight: Size2D
    public var bottomLeft: Size2D
    public init(topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) { fatalError() }
    public init(_ radius: Double = 0) { fatalError() }
}
public struct CSSBorder: Sendable, Equatable {
    public enum Style: Sendable { case none, hidden, solid, double, dotted, dashed, inset, outset, groove, ridge }
    public var width: Double
    public var style: CSSBorder.Style
    public var color: RGBA
    public init(width: Double, style: CSSBorder.Style = .solid, color: RGBA) { fatalError() }
}
public struct CSSBox: Sendable {
    public enum Area: Sendable { case border, padding, content }
    public var bounds: Rect2D
    public var corners: CSSCorners
    public var borders: CSSEdges<CSSBorder>
    public var padding: CSSEdges<Double>
    public var color: RGBA
    public var backgrounds: [CSSBackground]
    public init(bounds: Rect2D, corners: CSSCorners = .init(),
        borders: CSSEdges<CSSBorder> = .init(.init(width: 0, color: .clear)), padding: CSSEdges<Double> = .init(0), color: RGBA = .clear,
        backgrounds: [CSSBackground] = []) { fatalError() }
}
public struct CSSTextDecoration: Sendable {
    public enum Style: String, Sendable { case solid, double, dotted, dashed, wavy }
    public var start: Point2D
    public var end: Point2D
    public var offset: Double
    public var thickness: Double
    public var style: CSSTextDecoration.Style
    public var color: RGBA
    public init(start: Point2D, end: Point2D, offset: Double, thickness: Double,
        style: CSSTextDecoration.Style = .solid, color: RGBA) { fatalError() }
}

```

### SVGRenderer

```swift
// Module: SVGRenderer
import SVGHBText
import GraphicsCore
import SVG
import MVG

public enum SVGRecorder {
    public static func record(_ scene: SVGScene) throws -> DisplayList { fatalError() }
}
public struct SVGMVGDocument: MVGDocument, MVGPage {
    public let pageCount: Int
    public var bounds: Rect2D { fatalError() }
    public init(document: SVGDocument, viewport: Size2D? = nil, resources: [String: SVGResource] = [:], text: SVGHarfBuzzProvider = .init()) throws { fatalError() }
    public init(scene: SVGScene) throws { fatalError() }
    public func page(at index: Int) async throws -> any MVGPage { fatalError() }
    public func displayList() async throws -> DisplayList { fatalError() }
}
extension VectorPath {
    public init(svgPath: String) throws { fatalError() }
    public var svgPath: String { fatalError() }
}
```

## 实施进展

### 核心迁移

| 阶段 | 状态 | 范围与验收 |
| --- | --- | --- |
| 1 · 点、路径和填充规则 | 已接入 | 核心、SVG、字形轮廓与 CSS 绘制直接使用 Point2D、PathElement2D 和 FillRule。验证大坐标、单位变换与完整及局部像素 |
| 2 · 变换、矩形、画刷与描边 | 已接入 | 共享 Affine2D、Rect2D、Paint、Brush、StrokeStyle 和 ImageID。覆盖组合顺序、奇异输入、虚线相位、图案尺寸和整页及局部绘制 |
| 3 · 资源表 | 已接入 | 录制与封存统一到 ResourceTable，验证作用域隔离、修订固定、关闭注册表后重放与图集重建 |
| 4 · 文字和录制接口 | 已接入 | MVGContext 直接接收 TextBlob 和字体租约，MVGLayer 统一组边界、混合与图片蒙版，子列表按变换和透明度放置 |
| 5 · 提交和验收 | 接口已接入 | RenderRequest、MVGBudget、MVGTicket、usage 和 trim 已通过包级功能验证。持续呈现与真机内存验收单列 |
| 6 · 图片与画刷输入 | 已接入 | 八种图片方向、四种像素格式、RGB 色域转换、预乘渐变插值与像素中心采样 |
| 7 · 广色域与高精度 | 已接入 | 扩展线性浮点合成、Display P3 与线性 sRGB 半精度输出，覆盖图片、画刷、文字、组、特效和预算 |
| 8 · 渐变硬边与窄色段 | 已接入 | 双端点快速路径、非均匀色标表、同位置硬边、像素中心、同心圆与扫描角、重复背景和资源计费 |
| 9 · 接口一致性 | 已接入 | 双 SDK 对照 MVG、SVGRenderer 的主图与跨模块扩展图，实际 SwiftPM 客户端验证文档、列表身份和提交隔离，macOS 与 iPad 模拟器分别运行包测试 |
| 10 · 渐变边界与成本 | 已接入 | Double 色标残差、重复与反射、异心收缩双圆、工作空间端点插值、ICC 转换复用及分块对照 |
| 11 · 文字与描边 | 已接入 | 文字图案相位、单通道蒙版、位图覆盖边界描边、独立端帽、失败回滚与瓦片对照 |
| 12 · 大型 SVG | 已接入 | 路径数值解析、同级样式复用、索引中位分区、直接编码、单项准备缓存与巴黎地图对照 |

### 实现与契约的差距

- **资源**　字形支持 alpha8 和预乘 sRGBA8。alpha8 展开为预乘白色覆盖率，每张最多 16,777,216 像素。
- **文字**　已有 HarfBuzz 塑形、轮廓、图集与彩色位图。自动模式支持图案文字与位图覆盖边界描边。强制轮廓模式遇到无轮廓字形会报错。
- **设备输出**　已支持解析与四样本覆盖、BGRA8 和半精度输出。高精度路径保留输入可用的色域和精度，无法恢复源图片或字形本身已丢失的颜色。分段色带在 Float32 采样位置上区分相邻 Double 色标的左右关系。几何投影仍用 Float32，残差下溢或色段没有覆盖采样中心时，细节仍可能丢失。自定义 ICC 输出显式拒绝。
- **提交与预算**　计费范围为引擎的逻辑资源。编码过程先检查各批命令流，编译和准备结束仍按最终容量准入，构建过程中的短期 Swift 分配、宿主原始列表、系统字体缓存和 Metal 驱动内部开销未计入。逻辑峰值不能代替进程物理内存或设备实测。

### 后续缺口与验收顺序

下表区分实现缺口、当前明确拒绝的功能与验证缺口。优先级用于安排后续工作，不修改上面的冻结声明。

| 优先级 | 现状与证据 | 后续验收 |
| --- | --- | --- |
| P1 · SVG 路径文字 | text/textPath 目录中 38 项匹配，4 项仅白底合成后在阈值内，2 项标注为未定义行为 | 拉伸尚未支持多子路径和纯位图字形。另见 text/writing-mode 下两个仍超差的竖排旋转 UB 样本 |
| P1 · 预算与真机 | [准备阶段](Sources/MVG/PageRenderer.swift) 已对命令流做分批预算检查，临时重放场景和扩容时新旧数组共存的峰值仍待实测。当前模拟器像素结果不能说明真机带宽、物理峰值或帧率 | 在真实多窗口中测构建期物理峰值、取消延迟、回收后占用。分别在 Mac 和 iPad 真机记录实际提交、呈现和丢帧，按设备和刷新率报告 |
| P2 · 合成能力 | [图层](Sources/MVG/Contracts.swift) 只接受隔离组。[滤镜混合](Sources/MVG/RasterPlan.swift) 支持 normal、multiply、screen、darken、lighten、color-burn、hue。公开 MVG 图层提供六种模式，SVG 适配器可单独录制 16 种 CSS 组混合模式 | 已覆盖填色、填色子区域、原图混合、原生投影、feComposite 的六种操作、feComponentTransfer 的逐通道变换、feMorphology 的腐蚀与膨胀和 feMerge 的有序合并。已统一颜色矩阵、混合和高斯模糊的插值空间。继续核对文字滤镜边界、长路径和描边的离屏范围、嵌套蒙版及跨批次的背景依赖。未支持的模式继续显式拒绝 |
| P2 · 输出色域 | [请求](Sources/MVG/RenderRequest.swift) 允许标准三种输出，RGB ICC 输入可转换，ICC 目标尚未接入 | 给目标配置文件定义身份、转换失败和预算语义，对照系统色彩转换验证透明边缘、超色域和外部纹理 |

### 格式适配记录

| 工作 | 已验证范围 | 尚需区分 |
| --- | --- | --- |
| SVG 第六阶段 | 共享场景录制、虚线、复杂裁剪、蒙版、滤镜与特殊渐变的整页及局部 Metal 对照 | 只承诺有对照样本和明确支持的效果，不能推断任意滤镜均可用 |
| SVG 第七阶段 | [单页适配](Sources/SVGRenderer/SVGMVGDocument.swift) 在构造时录制一次，重复取页复用列表。独立路径属性复用 SVG 的有界扫描器。补齐嵌套视口与文字装饰 | 文档解析属于 SVG 包。宿主更新视口或资源后重新构建对应场景 |
| SVG 第八阶段 | EBook 系统绘制接入共享场景，保留书内交互与文字定位 | 电子书整页通过 MVG 提交和宿主持续呈现需独立验收 |

核心迁移第一阶段在 macOS 和 iPad 模拟器各通过 58 项核心与 30 项 SVG 适配测试，包含外部虎图、双精度路径、奇偶裁剪和单位变换数组复用。独立资源测试与九包契约验证通过。上述记录不包含真机持续帧率与内存验收。

核心迁移第二阶段在 macOS 和 iPad 模拟器各通过 61 项核心与 30 项 SVG 适配测试。新增 [共享几何与画刷测试](Tests/MVGTests/WholePageTests.swift) 覆盖变换顺序、无效输入、填描回滚、奇数虚线、负相位、渐变与图片描边像素。包外调用测试覆盖共享矩形、图片 ID 和 Paint 录制。

核心迁移第三阶段在 macOS 和 iPad 模拟器各通过 66 项核心与 30 项 SVG 适配测试。覆盖跨作用域同名图片、同键不同修订、空裁剪下的无效引用、未使用图片剔除、透明度字形着色、渐变描边转轮廓前的字体校验、字体租约隔离、关闭提供者并清空图集后的像素重建。

核心迁移第四阶段在 macOS 和 iPad 模拟器各通过 72 项核心与 30 项 SVG 适配测试。新增[文字和图层对照](Tests/MVGTests/WholePageTests.swift)覆盖带映射的连字与组合符、绝对位置和逐字形变换、填描失败回滚、六种组混合、嵌套透明度与亮度蒙版、带行填充的 alpha8 以及局部与整页像素一致性。包外调用测试使用 MVGContext 录制文字、图片、图层与子列表。

核心迁移第五阶段在 macOS 和 iPad 模拟器各通过 82 项核心与 30 项 SVG 适配测试。[提交测试](Tests/MVGTests/SubmissionTests.swift) 使用三路并发共享一份 32 × 32 的准备结果，CPU 预算 8 MiB、GPU 预算 32 MiB、在途上限 3，共提交 1,000 次，每 17 次尝试取消一次。两端排空和清理后，CPU、GPU 计费及在途数均为零。另测多等待者、纹理独立持有、外部目标重试、颜色转换、预算拒绝与蒙版命令编号。[SVG 对照](Tests/SVGRendererTests/ComparisonTests.swift) 通过公开接口比较整页与局部结果，含外部虎图。上述结果不涵盖真机持续帧率。

核心迁移第六阶段在 arm64 macOS 和 iPad Pro 13 英寸（M5）模拟器的 Debug 构建各通过 89 项核心与 30 项 SVG 测试，无失败或跳过。[输入测试](Tests/MVGTests/InputColorTests.swift)覆盖非方形像素排列、旋转图案局部相位、奇数行跨度、非法半精度、图片与实色对照、透明色标、P3 与 ICC 渐变。外部虎图通过。64 × 32 图案与图片样本在两端相对系统绘制的整页及局部平均通道误差分别为 0.234375 和 0.46875，超差像素占比与局部拼接误差均为零。未测真机持续呈现。

核心迁移第七阶段在 arm64 macOS 和 iPad Pro 13 英寸（M5）模拟器 Debug 构建各通过 98 项核心与 30 项 SVG 测试，包含外部虎图，无失败或跳过。[广色域像素测试](Tests/MVGTests/WideColorTests.swift)使用 32 × 32 合成页和单位变换，核对 P3 原色、半精度图片跨 65 个纹理、七层组、解析与 MSAA4、蒙版与局部重放、字形图集和轮廓、颜色矩阵及分数偏移、长渐变与外部目标。GPU 预算比计算需求少 1 字节时拒绝提交并检查在途与计费归零。验收读取目标纹理，未测物理面板显示或持续帧率。

核心迁移第八阶段在 arm64 macOS 与 iPad Pro 13 英寸（M5）模拟器 Debug 构建各通过 103 项核心与 30 项 SVG 测试，包含外部虎图，无失败或跳过。[高精度测试](Tests/MVGTests/WideColorTests.swift)覆盖 4096 像素色轴首个采样间隔内的硬边与渐变、解析及 MSAA4、局部重放、2,048 个色标和 GPU 预算少 1 字节。[底层测试](Tests/MVGTests/RenderingTests.swift)核对窄圆环、窄扇区与同批色带复用，[CSS 测试](Tests/MVGTests/CSSDrawingTests.swift)核对透明硬边重复平铺及瓦片相位。未测真机持续呈现。

### 第十阶段验收与整页基准

macOS arm64 和 iPad Pro 13 英寸（M5）模拟器各通过 107 项核心和 30 项 SVG 测试，含外部虎图。[渐变边界测试](Tests/MVGTests/WideColorTests.swift)对照 Double 相邻值、周期末端、反射、同心和异心收缩双圆、相切与双解，检查整页和局部结果。保留 GPU 预算少一字节时拒绝且无在途占用的测试。冻结公开声明未变。

[渐变成本测试](Tests/MVGTests/SubmissionTests.swift)用 256 × 256 的 RGBA8 外部目标，预热一次后取五次中间值。表大小含采样数据与表头，不含数组空余容量和纹理对齐。GPU 时间取命令缓冲时间戳。三组 128 × 128 局部重放与整页对应区域均无不同像素。下表为独立串行 Release 复测，时间单位为毫秒。

| 样本 | 表字节 | Mac 准备 / GPU | 模拟器准备 / GPU |
| --- | ---: | ---: | ---: |
| 两端点 sRGB | 2048 | 0.018 / 0.192 | 0.028 / 0.053 |
| 1025 个交替 sRGB 色标 | 8204 | 0.068 / 0.390 | 0.079 / 0.043 |
| 65 个交替 ICC 色标 | 16396 | 0.171 / 0.480 | 0.201 / 0.052 |

同一密集样本原表为 262156 字节，现减少 96.9%。ICC 样本重复使用相同颜色，转换缓存收益不代表所有 ICC 内容。不同设备的 GPU 时间不可由模拟器推算。

[中文整页测试](Tests/MVGTests/HarfBuzzTests.swift)使用八段合成正文、中文标题和英文斜体副标题，共 689 个字符、27 行、4 个字体实例。页面 768 × 1024 点，2 倍输出，默认文字策略。计时从已构造的富文本开始，到离屏 GPU 工作完成为止，不含文件读取、屏幕呈现、像素读回和 PNG 编码。设置环境变量 `MVG_BOOK_PNG` 或模拟器的 `TEST_RUNNER_MVG_BOOK_PNG` 为文件名可选导出临时 PNG。下表为 Release 预热后重复同一页 20 次的 P50 / P95（毫秒）。

| 测量范围 | Mac | iPad 模拟器 |
| --- | ---: | ---: |
| 重新排版、录制、编译、准备并绘制 | 8.22 / 11.40 | 14.16 / 17.36 |
| 复用编译场景，重新准备并绘制 | 3.81 / 4.56 | 10.06 / 11.69 |
| 复用已准备页面，提交到完成 | 1.90 / 3.50 | 4.63 / 7.01 |
| 单独测外部 RGBA8 命令缓冲的 GPU 时间 | 0.50 / 1.94 | 2.01 / 2.20 |

外部命令缓冲不含公开请求的 BGRA 输出转换，不能直接从其他行扣除。修改 Metal 源码后首次测试，Mac 和模拟器分别耗时 531 和 709 毫秒，其中准备阶段占 511 和 683 毫秒。同一构建再次启动时首张分别为 35 和 63 毫秒。驱动缓存状态未强制清空，不能将单次首张结果视作稳定冷启动指标。

### 第十一阶段验收与大型地图

[文字与端帽回归](Tests/MVGTests/WholePageTests.swift)检查跨字形图案相位、多运行填描顺序、透明度、彩色字形保色、非等比画刷下的描边宽度、孔洞与斜角孤岛、虚线端帽、局部重放、字体租约释放及失败回滚。macOS 和 iPad Pro 13 英寸（M5）模拟器各通过 113 项 MVG 核心、31 项适配器及 55 项 SVG 包测试。

[巴黎地图测试](Tests/SVGRendererTests/ComparisonTests.swift)读取环境变量 `MVG_PARIS` 指定的外部 `paris-30k.svg`，可用 `MVG_PARIS_PNG` 指定整图输出路径。原图 19,311,813 字节，50,690 条路径，地图标注也是路径。显式指定 24 MiB 输入、25 万次访问及 200 万个路径元素，使用默认 MVG 预算。按 1096 × 1060 整图及中心 548 × 530 瓦片分别对照系统绘制。整图每通道平均绝对差约 0.604（满值 255），任一通道差超过 32 的像素占 0.172%，瓦片与整图对应区域的平均差低于 0.001。

Release 分开运行，单位为毫秒。解析、场景构建、录制、编译和首次准备及提交各测一次，后两种复用方式各取 10 次中位数。计时不含文件读取、像素读回、PNG 写入和屏幕合成。两端均运行在同一台 M4 Max 上，模拟器不能代表 iPad 真机。

| 1096 × 1060 地图 | Mac | iPad 模拟器 |
| --- | ---: | ---: |
| XML 与路径解析 | 1023.83 | 1053.30 |
| 场景构建 | 752.54 | 779.70 |
| 录制 | 38.45 | 44.42 |
| 编译 | 223.10 | 144.64 |
| 首次准备及提交到完成 | 110.93 | 133.98 |
| 复用编译场景，重新准备及绘制 | 82.90 | 103.07 |
| 复用准备结果，提交到完成 | 6.88 | 10.76 |

整图首次提交后 MVG 统计的 GPU 资源峰值为 166.16 MiB，不含应用其他分配。单次提交时间含排队与完成通知，不能直接推算持续平移的屏幕帧率。

### 第十二阶段大型 SVG 验收

沿用第十一阶段的巴黎地图、输入配额、默认资源预算和 1096 × 1060 画幅。在 M4 Max 上依次运行 macOS 和 iPad Pro 13 英寸（M5）模拟器的 Release 测试，各启动三次。表中为各轮中位数，单位为毫秒。重复绘制每轮先对 10 次调用取中位数。首次总耗时逐轮累加解析、构建、录制、编译和首次准备及提交，再取中位数，不含文件读取、系统对照、像素读回和屏幕合成。

| 测量范围 | Mac | iPad 模拟器 |
| --- | ---: | ---: |
| XML 与路径解析 | 328.47 | 346.93 |
| 场景构建 | 165.28 | 167.32 |
| 录制 | 38.46 | 45.05 |
| 空间索引与编译 | 17.37 | 17.59 |
| 首次 Metal 准备 | 42.94 | 57.34 |
| 首次准备及提交到完成（含上一行） | 63.45 | 85.92 |
| 首次总耗时 | 614.53 | 663.28 |
| 逐次清除准备缓存，重新准备并绘制 | 34.13 | 56.60 |
| 相同请求命中准备缓存并绘制 | 6.64 | 12.53 |
| 直接提交已准备结果 | 6.81 | 10.38 |
| 中心瓦片重新准备并绘制 | 12.91 | 23.51 |

首次整图 GPU 资源统计峰值仍为 166.16 MiB。三轮 Mac 整图对第十一阶段 PNG 的每通道最大差为 1/255。两端均通过系统绘制和中心瓦片对照，分别通过 115 项 MVG 核心、31 项适配器及 58 项 SVG 包测试。模拟器计时不能代表真机。平移或缩放改变请求参数，评估这类场景应参考重新准备的成本。

### 第十三阶段命令流预算与大型地图验收

本阶段优先处理构建期预算。沿用第十二阶段的巴黎地图、设备、画幅和 Release 统计方法，每端独立运行三轮。CPU 和 GPU 峰值来自首次整图提交后的资源池计费，单位为 MiB。耗时单位为毫秒。

| 测量范围 | Mac 第十二阶段 | Mac 第十三阶段 | iPad 模拟器第十二阶段 | iPad 模拟器第十三阶段 |
| --- | ---: | ---: | ---: | ---: |
| CPU 计费峰值 | 21.53 | 18.91 | 21.53 | 18.41 |
| GPU 计费峰值 | 166.16 | 166.16 | 166.16 | 166.16 |
| 首次 Metal 准备 | 42.94 | 44.53 | 57.34 | 60.27 |
| 首次总耗时 | 614.53 | 614.21 | 663.28 | 676.05 |
| 清除准备缓存后重新准备并绘制 | 34.13 | 35.60 | 56.60 | 55.46 |
| 命中准备缓存并绘制 | 6.64 | 6.55 | 12.53 | 11.65 |

整图点流有效数据均为 9,051,584 字节。实际预留容量随分配器变化，三轮 Mac 和模拟器分别为 9,830,368 与 9,306,080 字节。降低容量余量后首次准备时间有所增加。两端均通过系统绘制和中心瓦片对照，Mac 三轮整图相对第十二阶段首轮 PNG 的最大通道差为 1/255。

[巴黎地图测试](Tests/SVGRendererTests/ComparisonTests.swift)另用独立渲染器共享同一编译结果，并发请求三个 548 × 530 区域，左上角分别位于 (0, 0)、(32, 32)、(64, 64)。限制 CPU 96 MiB、GPU 512 MiB、在途 3。六轮均在请求完成并清理后回到零计费、零在途。此项覆盖多视口请求，不测系统窗口合成或真机显示。

[编码测试](Tests/MVGTests/RenderingTests.swift)覆盖 1,024 个不同色带的两种精度、分段插值扩展及十万段轮廓，利用非法尾部检查预算拒绝早于遍历完成。[广色域测试](Tests/MVGTests/WideColorTests.swift)在 1 MiB CPU 预算下拒绝 512 个不同的浮点渐变，验证未分配 GPU 工作区、未增加 CPU 租约，并用同一渲染器完成下一次绘制。macOS 与 iPad Pro 13 英寸（M5）模拟器各通过 118 项核心、31 项适配器测试。

### 第十四阶段 · SVG 透明渐变、亮度蒙版与非缩放描边

[录制器](Sources/SVGRenderer/SVGRecorder.swift)为 SVG 选择直通插值，普通共享画刷与 CSS 背景仍使用预乘插值。图案子列表接收包含祖先和图案放置的累计变换。缓存键使用实例和矩阵的线性部分，平移只影响平铺位置。固定描边在视口空间展开，嵌套图案继续累计变换。

[图层内核](Sources/MVG/Kernels/layer_effect.metal)直接使用 Alpha 蒙版的透明度。默认亮度取预乘 RGB 与 (0.2126, 0.7152, 0.0722) 的点积。对指定 linearRGB 的蒙版，sRGB 表面先解除预乘、线性化，再计算亮度并乘一次 Alpha。线性浮点表面直接取点积。透明白到不透明黑的中点覆盖率在 Alpha、默认亮度、线性亮度下分别约为 0.5、0.25、0.107。SVG 的 hard-light 组使用已有混合内核，不扩展公开图层枚举。

[像素测试](Tests/SVGRendererTests/ComparisonTests.swift)对两种色带检查中点、整页与局部结果，并对图案放大、父级非均匀缩放和嵌套平铺逐行检查线宽。两倍放大后宽 2 的描边由 4 像素恢复到 2 像素。固定版 resvg 没有非缩放描边样本，此项单独验收。

[双后端调查](../SVG/DESIGN.md#resvg-参考图对照)中，原来仅 Metal 超差的 12 个 mask 样本在两端均恢复匹配。simple-case.svg 的 Metal 平均通道差从 10.219 降至约 0.054。全部 1,679 项中两端 Metal 各新增 21 项匹配，系统后端各新增 3 项，未丢失已有匹配。

### 第十五阶段 · SVG 图层混合与隔离

[场景构建](../SVG/Sources/SVG/SVGRendering/Effects.swift)保留普通分组的背景。只有显式隔离、非普通混合、组透明度小于 1 或需要组效果时才建立独立图层。子项在隔离组内从透明背景开始绘制，整组完成后与父级背景合成。裁剪定义不参与背景混合。

[SVG 适配器](Sources/SVGRenderer/SVGRecorder.swift)将共享场景的 16 种 CSS 混合模式逐个映射到已有的底层 Blend。简单分组在结束图层时一次应用透明度和混合。复杂蒙版或滤镜先执行子列表效果和组透明度，非普通混合再使用单位透明度的外层与背景合成。公开 MVGLayer 和滤镜 feBlend 的模式集合不变。[Metal 混合函数](Sources/MVG/Kernels/blend.h)修复 color-burn 绿色通道误取源蓝色的问题。

[回归测试](Tests/SVGRendererTests/ComparisonTests.swift)检查半透明红色背景上蓝色正片叠底的预乘结果、显式与隐式隔离、蒙版与透明度的执行顺序、整页与局部重放。另用局部纹理读取单独核对 color-burn 和 color-dodge 的绿色通道。

固定版 resvg 的 painting/mix-blend-mode 与 painting/isolation 共 22 项，在 macOS 和 iPad 模拟器上 Metal 各匹配 22 项，系统后端各匹配 21 项。相对第十四阶段，两端全量调查中 Metal 各新增 16 项匹配，系统后端各新增 15 项，原先的匹配全部保留。详见[参考图对照](../SVG/DESIGN.md#resvg-参考图对照)。

### 第十六阶段 · 零长度子路径的描边端帽

[编码器](Sources/MVG/Encoding.swift)分别记录是否见过绘制指令和是否找到有效切向。连续重合的指令只产生一对端帽。普通路径内的重复点不新增端帽，控制点离开起点的曲线仍按曲线处理。[Metal 展平](Sources/MVG/Kernels/flatten.metal)在归一化前识别点轮廓，复用端帽生成逻辑，避免引入微小线段改变边界。两个平头不产生覆盖，两个圆头形成圆，两个方头形成与画笔坐标轴对齐的正方形。

[轮廓展开](Sources/MVG/Geometry.swift)对含点轮廓的方头描边使用平头主体和独立半端帽，避免 Quartz 在无方向时给方头引入对角旋转。独立起止端帽沿用相同方向约定。[整页测试](Tests/MVGTests/WholePageTests.swift)覆盖重复线段、退化二次和三次曲线、只移动不绘制、不同起止端帽、混合普通线段和索引瓦片重放。

固定版 resvg 的 painting/stroke-linecap 共 9 项，macOS 和 iPad 模拟器的双后端均匹配。两端 Metal 的零长圆头平均通道差从 3.002292 降至 0.034895，方头从 3.833956 降至 0.003956。全量 1,679 项中 Metal 各新增 2 项匹配，无原有匹配退回超差。系统绘制后端保持不变。

### 第十七阶段 · 路径文字与引导曲线

固定版 resvg 中原先仅 Metal 超差的 4 项都包含可见的路径描边。[独立曲线测试](Tests/SVGRendererTests/ComparisonTests.swift)移除字形后仍能复现弧线折成直线的问题。对[偏移曲线展平](Sources/MVG/Kernels/flatten.metal)的变曲率分支，令偏移为 d、曲率为 k，代换 u = −1 − 2dk 后，√|k(1+dk)| = √|u²−1| / (2√|d|)。直接用 1/(2√|d|) 归一化，避免反求峰值时用错斜率与截距，或截距为零时出现除零。小偏移仍走原分支。

[共享场景](../SVG/Sources/SVG/SVGText/TextScene.swift)负责路径坐标、嵌套内容、法线偏移和放大后的弧长采样。两个后端复用相同的字形变换。macOS 和 iPad 模拟器上，嵌套路径、text 坐标、textPath 坐标和首段 middle 基线的 Metal 平均通道差分别从 3.730、3.558、3.469、3.919 降至 0.611、0.653、0.528、2.272。微小坐标及基线偏移另新增两项双后端匹配。

两端各调查 1,679 项，相比第十六阶段，Metal 各新增 6 项匹配，系统各新增 2 项，原有匹配全部保留。严格集从 55 项扩至 66 项，阈值不变。详见[参考图对照](../SVG/DESIGN.md#resvg-参考图对照)。

### 第十八阶段 · 反向路径与基本图形文字

[共享文字场景](../SVG/Sources/SVG/SVGText/TextScene.swift)在传入排版服务前处理 SVG 2 基本图形和反向路径。系统与 Metal 读取同一组已定位字形，无需在录制或重放阶段镜像轮廓。没有引导路径的无效片段在字符收集阶段跳过，避免中断整页录制或改变后续字符定位。新增独立几何与命中测试，覆盖多子路径、闭合边、曲线控制点及反向文字。

固定版 resvg 在 macOS 和 iPad 模拟器上各调查 1,679 项。两端各后端新增 4 项匹配，无原有匹配回退。新增严格样本为 invalid-link、invalid-textPath-in-the-middle、no-link 和 side=right。反向路径的 Metal 平均通道差为 0.222539。严格集共 70 项。矩形路径能绘制，但参考图的底色不同，保留原始 RGBA 超差记录。[对照测试](Tests/SVGRendererTests/ResvgSuiteTests.swift)另报白底合成误差，详见[验收明细](../SVG/DESIGN.md#resvg-参考图对照)。

### 第十九阶段 · 竖排与混合文字

由 [SVG 排版层](../SVG/Sources/SVG/SVGText/Positioning.swift)统一直立字形、侧转文字及路径基线。MVG 和系统绘制共用定位结果，录制时保留原始字体和运行矩阵。[双后端测试](Tests/SVGRendererTests/ComparisonTests.swift)同时覆盖直线与曲线上的混排，并检查两个区域都有可见墨迹。[几何测试](../SVG/Tests/SVGTests/TextTests.swift)验证组合字符不被拆分、跨样式锚定、装饰线方向、选区和命中。

macOS 与 iPad 模拟器各调查 1,679 项，系统和 Metal 各有 26 项从场景拒绝进入绘制，其中 17 项匹配、9 项像素超差，已有匹配无回退。日文路径文字 writing-mode=tb 的平均通道差分别为 1.335559 和 1.374100。严格集由 70 项扩至 86 项，原始 RGBA 阈值不变。剩余差异包括旧式竖排基线、位移和标为 UB 的旋转样本，详见[参考图对照](../SVG/DESIGN.md#resvg-参考图对照)。

### 第二十阶段 · 路径文字的字形拉伸

[共享场景](../SVG/Sources/SVG/SVGText/TextWarp.swift)将 `method="stretch"` 的字形轮廓按路径弧长和法线逐点映射，生成可直接录制的矢量路径。普通 `align` 仍走字形录制。弯曲后的路径参与边界计算和局部重放，文字命中和选区由 SVG 保留。细分受路径元素预算和取消检查约束。

macOS 和 iPad 模拟器各调查 1,679 项，两个后端均只有 method=stretch 从场景拒绝变为匹配。系统与 Metal 平均通道差分别为 0.695297 和 0.734144，严格集由 86 项增至 87 项，原始 RGBA 阈值不变。该参考图与 simple-case 相同，因此[双后端回归](Tests/SVGRendererTests/ComparisonTests.swift)另用 字号为 90 的 Helvetica，在二次曲线上居中绘制 H，检查左右两侧均有刚性布局范围外的墨迹，并比较整页和局部重放。两端整页和局部的平均通道差分别为 0.000755 和 0.001875，Metal 局部与整页对应区域的平均差均为零。[交互测试](../SVG/Tests/SVGTests/TextTests.swift)覆盖弯曲选区、命中、反向引导线、跨样式装饰和预算拒绝。

### 第二十一阶段 · 旧式竖排基线与书写模式回退

[SVG 定位](../SVG/Sources/SVG/SVGText/Positioning.swift)保留 text 元素的书写模式，在侧转字形上区分旧式 tb、tb-rl 与现代竖排的基线。直立字形使用原有竖排度量。相对位移、跨片段的游标和旋转后的选区共用同一定位结果。[CSS 层叠](../CSS/Sources/CSS/CSSCascade/Cascade.swift)在 SVG 中忽略非法字面量，保留低优先级有效声明。变量展开后无效时继承父级模式。

macOS 和 iPad 模拟器各调查 1,679 项，两个后端各新增 6 项匹配，原有匹配无回退。严格集由 87 项扩至 93 项。tb.svg 在系统和 Metal 上的平均通道差从约 3.35 和 3.36 降至 0.080187 和 0.090139。两个标为 UB 的组合旋转样本保留超差记录。[几何测试](../SVG/Tests/SVGTests/TextTests.swift)另查旋转矩阵、命中与选区，[绘制测试](Tests/SVGRendererTests/ComparisonTests.swift)核对带下划线的旋转字形、第二段横向位移和局部重放。

### 第二十二阶段 · SVG 滤镜填色与原图复用

[SVG 滤镜编译](../SVG/Sources/SVG/SVGRendering/Filters.swift)沿用已有路径、颜色矩阵和位移命令。首步独立填色可编译成裁切后的矩形，纯位移链逐步求交，避免每一步生成中间纹理。若 feBlend 的 in2 需要 SourceGraphic，保留原表面，整区 sRGB 填色改用常量矩阵。系统和 [Metal](Sources/MVG/RasterPlan.swift) 对零位移保留结果索引，复用不可变输入，不分配复制表面。多步骤链中的局部填色和非 sRGB 矩阵填色仍有限制，详见 [SVG 设计](../SVG/DESIGN.md#resvg-参考图对照)。

[双后端测试](Tests/SVGRendererTests/ComparisonTests.swift)在透明区和红色原图上叠加半透明蓝色，检查预乘通道、整页以及局部重放。macOS 和 iPad 模拟器的整页与局部平均通道差均为零。严格集从 93 项增至 120 项，阈值不变。全量 1,679 项的系统与 Metal 匹配数在两端分别为 1,006、1,008，已有匹配无回退。渲染改动新增 27 项匹配。[参考图解码修正](Tests/SVGRendererTests/ResvgSuiteTests.swift)另外消除了模拟器上 27 项既有的索引 PNG 重复预乘误差。

### 第二十三阶段 · 滤镜混合空间与局部填色

[场景编译](../SVG/Sources/SVG/SVGRendering/Filters.swift)按 feBlend 原语解析混合空间，允许交换对称模式的两个输入以复用线性步骤链。非对称模式仍按声明顺序处理。[录制器](Sources/SVGRenderer/SVGRecorder.swift)通过组内步骤索引区分普通颜色矩阵和局部填色，沿用现有 SVGFilter 公开接口。

[光栅计划](Sources/MVG/RasterPlan.swift)按离屏表面的实际原点和比例换算填色范围。[效果内核](Sources/MVG/Kernels/layer_effect.metal)按像素与矩形的交叠面积计算覆盖率。RGBA8 表面存储 sRGB，浮点表面存储线性 RGB。空间不一致时对直通道执行传递函数，复用 [blend_mix](Sources/MVG/Kernels/blend.h) 计算重叠颜色，再合成两侧未重叠的贡献。透明像素避免除零。滤镜混合独立于 CSS 组混合。

[双后端测试](Tests/SVGRendererTests/ComparisonTests.swift)验证灰色 screen 的默认线性结果与显式 sRGB 结果、逐步覆盖继承值、半透明输入和局部重放。macOS 与 iPad 模拟器的 screen 平均通道差分别在系统后端从 4.000988 降至 0.160988、在 Metal 从 4.003036 降至 0.163036。两端严格集扩至 128 例，feBlend 目录 10 例全部匹配。1,679 例全量调查中系统匹配 1,014 例，Metal 匹配 1,016 例，均新增 8 例且无已匹配项退化。尚未覆盖全部 SVG 混合模式和任意滤镜分支。

### 第二十四阶段 · SVG 颜色矩阵与滤镜插值

[SVG 场景](../SVG/Sources/SVG/SVGRendering/Filters.swift)将 matrix、saturate、hueRotate、luminanceToAlpha 展开为同一种矩阵，沿用现有公开命令。每个原语的 color-interpolation-filters 与 feBlend 共享继承和覆盖规则。局部填色仍通过步骤索引识别，直接生成颜色，避免将填色常量误作线性矩阵系数。

[光栅计划](Sources/MVG/RasterPlan.swift)按工作表面和原语空间选择转换方向。[Metal 内核](Sources/MVG/Kernels/layer_effect.metal)先解预乘并转换 RGB，再用同一输入计算四行。Alpha 不执行传递函数。输出 RGB 在预乘前转换回工作空间。浮点表面保留扩展 RGB，仅限制 Alpha。RGBA8 表面限制四个通道。每个矩阵只需一次计算，不增加中间表面。

[对照测试](Tests/SVGRendererTests/ComparisonTests.swift)对半透明白色执行带偏置的矩阵。默认 linearRGB 和显式 sRGB 的预乘通道分别为 94 和 64，线性浮点输出分别约为 0.25 和 0.107。整页和局部重放均与系统后端一致。另有[极值测试](Tests/MVGTests/WideColorTests.swift)验证单位矩阵与半像素偏移保留负值和超过 1 的值。

macOS 与 iPad 模拟器的严格集从 128 例增至 139 例，阈值不变。全量 1,679 例中系统匹配 1,023 例，Metal 匹配 1,025 例，各新增 9 例，无原有匹配回退。未写 type 的矩阵样例平均通道差在系统后端由 31.757438 降至 0.108013，在 Metal 由 31.779636 降至 0.084036。五个无效或越界样例保留在全量调查中，详见 [SVG 设计](../SVG/DESIGN.md#resvg-参考图对照)。

### 第二十五阶段 · 高斯模糊的插值空间与 CSS blur

[场景编译](../SVG/Sources/SVG/SVGRendering/Filters.swift)将 feGaussianBlur 的插值空间与原语步骤绑定，默认 linearRGB，可显式指定 sRGB。[CSS 单个 blur()](../SVG/Sources/SVG/SVGRendering/Effects.swift)固定使用 sRGB。两者都沿用公开的 blur 命令。只执行标准差大于零的轴，保持零模糊的命名结果可引用。

[光栅计划](Sources/MVG/RasterPlan.swift)仅在工作空间与滤镜空间不同时增加一次输入转换。转换在直通道上计算，卷积使用重新预乘的颜色和线性 Alpha。[效果内核](Sources/MVG/Kernels/layer_effect.metal)在最后一个有效轴写回前完成反向转换，避免逐个采样点重复转换。普通输出的转换面和轴间表面使用 RGBA16Float，宽色域路径保持 RGBA32Float。临时纹理按实际描述符计入 Metal 预算，沿用已有在途资源保护。

[专项测试](Tests/SVGRendererTests/ComparisonTests.swift)对黑白交界使用标准差为 2 的卷积。黑侧相邻像素的白色贡献约为 40%，默认线性模糊输出约 170，显式 sRGB 和 CSS blur 均约 102。对应线性浮点值约为 0.400 和 0.133。另测局部重放、半透明红色边缘、零轴、长度单位、无效参数和工作平面预算。

macOS 与 iPad 模拟器的严格集从 139 例增至 152 例，阈值不变。全量 1,679 例中系统匹配 1,027 例，Metal 匹配 1,029 例，均新增 4 例，原有匹配无回退。该阶段尚未支持非透明边缘扩展和 CSS 多函数链，详见 [SVG 设计](../SVG/DESIGN.md#resvg-参考图对照)。

### 第二十六阶段 · CSS 滤镜链与浮点输出

[SVG 场景编译](../SVG/Sources/SVG/SVGRendering/Filters.swift)将八种颜色调整与 blur() 顺序编译为已有的颜色矩阵和高斯模糊步骤。CSS saturate 可超过 1，SVG feColorMatrix 的 saturate 保留原范围校验。各步独立标记 sRGB，避免继承 SVG 原语默认的 linearRGB。单个简单填充路径可以收紧离屏范围，模糊边距逐步累加。场景测试中 40×20 的矩形经过标准差 2 和 1 的两次模糊及两次颜色调整，五份 58×38 表面合计预算 44,080 字节，少一字节即拒绝。

[录制器](Sources/SVGRenderer/SVGRecorder.swift)把 CSS 矩阵的截断要求传给[绘制计划](Sources/MVG/RasterPlan.swift)。浮点目标也对 CSS 的每一步使用核模式 2，保留普通广色域矩阵的模式 7。连续矩阵之间的截断不可省略。[整页及局部重放测试](Tests/SVGRendererTests/ComparisonTests.swift)对白色先加倍亮度再减半，反向执行作对照。模糊后叠加 50% 透明度，中心预乘 sRGB8 通道分别约为 64 和 128，线性浮点约为 0.107 和 0.5。

macOS 和 iPad 模拟器严格集各 166 例，两后端全部通过。全量 1,679 例中系统匹配 1,041 例，Metal 匹配 1,043 例，各增加 14 例，无既有匹配回退。该阶段尚未支持 drop-shadow 和多引用组合，详见 [SVG 设计](../SVG/DESIGN.md#resvg-参考图对照)。

### 第二十七阶段 · CSS 投影与曲线离屏范围

[场景编译](../SVG/Sources/SVG/SVGRendering/Filters.swift)把 drop-shadow() 展开为已有滤镜步骤。保留当前输入表面，按需执行高斯模糊和偏移。颜色矩阵忽略输入 RGB，使用指定的 sRGB 颜色，将输入 Alpha 与颜色 Alpha 相乘。最后把原输入叠在阴影上。SVG 内部按步骤标记前景索引，系统绘制（历史实现）与 [Metal 计划](Sources/MVG/RasterPlan.swift)据此绑定两张输入表面，复用 normal 混合运算。普通 feBlend 的操作数顺序保持不变。

[离屏范围](../SVG/Sources/SVG/SVGRendering/Effects.swift)对短填充路径纳入贝塞尔控制点。参考图 drop-shadow-function-filter-region 的圆直径为 120，标准差为 30，局部范围从 380×380 缩至 300×300。按 2.5 倍绘制时，每轴卷积的采样数从 950²×451 降至 750²×451，落在原有的 256,000,000 次上限内。描边与多命令组仍使用保守范围。

[回归测试](Tests/SVGRendererTests/ComparisonTests.swift)验证原图覆盖阴影、第二次投影包含第一次投影、半透明颜色、整页与局部重放和线性浮点输出。macOS 与 iPad 模拟器各通过 175 例双后端严格回归。全量 1,679 例中系统匹配 1,050 例，Metal 匹配 1,052 例，各新增 9 例，无原有匹配回退。该阶段多 URL 和 URL 与函数混排仍待实现，详见 [SVG 设计](../SVG/DESIGN.md#resvg-参考图对照)。

### 第二十八阶段 · 多 URL 与 CSS 混合滤镜

[SVG 场景编译](../SVG/Sources/SVG/SVGRendering/Effects.swift)把每个本地滤镜引用与连续 CSS 函数段分别编译为隔离组，按声明顺序由内向外执行。复用 [SVGRecorder](Sources/SVGRenderer/SVGRecorder.swift) 的嵌套图层和 Metal 离屏绘制路径。每组独立维护区域、步骤索引和颜色空间，上一组的裁剪结果作为下一组的源图。元素整体透明度等合成属性只应用一次。跨组的原语数和离屏成本在场景构建时累计，录制与重放仍执行各自的深度、内存检查。无需新增 Metal 核或公开接口。

[像素回归](Tests/SVGRendererTests/ComparisonTests.swift)在反色与半透明之间两次引用同一偏移，确认图元累计移动 16 像素，叠加元素透明度后预乘 RGBA8 为 (0, 64, 64, 64)。反向偏移不能恢复前段已裁掉的像素。另测独立填色替换、线性模糊后执行 sRGB 灰度、整页与局部重放。

macOS 和 iPad 模拟器严格集各 176 例，系统与 Metal 全部通过。全量 1,679 例分别匹配 1,051 和 1,053 例，各新增 1 例，无既有匹配回退。重复 URL 的 UB 参考图和灰度差异仍计作超差，详见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第二十九阶段 · SVG 原生投影与偏移量

[滤镜编译器](../SVG/Sources/SVG/SVGRendering/Filters.swift)将 feDropShadow 和 CSS drop-shadow() 共用的步骤集中在 appendShadow。复用输入表面，依次按需模糊和偏移，使用常量矩阵着色，最后把输入放在阴影前方。合成后的结果可供后续原语引用。跳过零模糊及零偏移，展开后的步骤计入跨段 64 步预算。两个后端复用原有滤镜执行路径，公开接口保持不变。

SVG 投影在 filter 区域内裁剪，按 primitiveUnits 分轴缩放。feOffset 与 feDropShadow 的百分比偏移分别回到 0 和 2。CSS 投影沿用长度单位及外扩边界。SVG 默认在线性 RGB 中合成，允许指定 sRGB。[整页和局部重放测试](Tests/SVGRendererTests/ComparisonTests.swift)以半透明红色覆盖蓝色投影，验证两种空间的预乘通道、线性浮点输出以及半透明着色与裁剪。

macOS 和 iPad 模拟器各通过 192 例双后端严格回归。全量 1,679 例中系统匹配 1,060 例，Metal 匹配 1,062 例，各新增 9 例，原有匹配无回退。投影和偏移共 17 例全部匹配。其余差异见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十阶段 · SVG 双输入合成

SVG 录制器通过内部步骤元数据区分 feComposite 与 feBlend，保持公开接口不变。原图由零偏移引用保留，两个操作数独立索引本段中已经生成的结果。SourceAlpha 与原图共用纹理，在读取后清零 RGB。录制时保留操作数顺序，生成绘制计划时校验两个下标。合成输出沿用滤镜中间表面的预算和生命周期。

[layer_effect](Sources/MVG/Kernels/layer_effect.metal) 的操作码 12 接收合成方式、传递函数方向、两个透明度输入标志、四个系数和像素裁剪范围。先解预乘并转换到原语指定的 linearRGB 或 sRGB，再以预乘值计算 over、in、out、atop、xor。arithmetic 逐通道计算 `k1·A·B + k2·A + k3·B + k4`，包括透明度。系数缺省为零，允许负数。结果截到 [0, 1]，RGB 不超过结果透明度。常数项可在两个输入都透明时产生颜色，必须覆盖整个有效子区域。转换回工作空间后按子区域与像素的相交面积缩放预乘值，再交给后续步骤。

[像素回归](Tests/SVGRendererTests/ComparisonTests.swift) 用半透明红蓝输入核对六种操作、非相邻命名结果和预乘截断，交换 SourceAlpha 与原图检查浮点局部重放，并在常数填色后偏移检查裁剪顺序。macOS 与 iPad Pro 13 英寸（M5）模拟器的系统和 Metal 后端各通过 210 例严格对照。全量 1,679 例中分别匹配 1,078 和 1,080 例，新增的 18 例均为 feComposite，原有匹配无回退。其余差异见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十一阶段 · SVG 逐通道变换

[滤镜编译器](../SVG/Sources/SVG/SVGRendering/Filters.swift) 将 feComponentTransfer 的四个函数保存在对应步骤的内部元数据中。沿用颜色矩阵的单输入步骤位置，[录制器](Sources/SVGRenderer/SVGRecorder.swift) 在矩阵处理前识别该步骤并生成专用图层指令。公开接口保持不变。

系统和 Metal 均以原始透明度解预乘，在原语指定的 linearRGB 或 sRGB 中对直通 RGB 和线性 Alpha 分别计算 identity、table、discrete、linear 或 gamma。输入透明时以零作为直通颜色，仍执行全部通道，允许常量产生可见像素。输出通道限制到 [0, 1]，颜色转换回表面工作空间后乘以新透明度。后续步骤可按名称读取结果。

[绘制计划](Sources/MVG/RasterPlan.swift) 将四通道打包到一次计算。操作码 13 和转换方向占两个浮点数，四个描述符各占四个浮点数，表数据用起始位置和长度定位。四通道合计最多 1,000 个表值，含头部最多 4,072 字节，低于单次 setBytes 的 4 KiB 上限。每个原语只新增一张预算内的输出表面。解析和绘制计划分别检查表容量。

[像素回归](Tests/SVGRendererTests/ComparisonTests.swift) 覆盖混合函数、重复声明、半透明输入、透明区域常量输出、命名结果、满容量表的右端点及浮点局部重放。macOS 和 iPad Pro 13 英寸（M5）模拟器两后端均通过 232 例严格回归。全量 1,679 例中系统匹配 1,100 例，Metal 匹配 1,102 例。新增匹配均来自 feComponentTransfer 的 22 例，既有匹配无回退。剩余差异见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十二阶段 · SVG 形态学滤镜

[编译器](../SVG/Sources/SVG/SVGRendering/Filters.swift) 通过内部步骤元数据标记腐蚀或膨胀，沿用双轴数值载荷。录制器生成独立的形态学指令。每个原语消费一个步骤，命名结果指向完成两轴处理后的图像。公开接口保持不变。

[绘制计划](Sources/MVG/RasterPlan.swift) 将半径换算到离屏像素。两个半径均为零时复用输入。腐蚀窗口在任一轴长于整张表面时，所有位置均包含透明黑，直接清空新表面。膨胀的有效半径最多为轴长减一。非空扫描每轴限制为 2.56 亿次像素采样，超限显式拒绝。中间纹理计入原有表面预算。

[Metal 操作码 14](Sources/MVG/Kernels/layer_effect.metal) 分轴处理矩形邻域。单像素采样数从窗口宽高的乘积降到两轴有效窗口长度之和。首轴之前按需转换颜色，保留预乘值，在浮点中间表面逐通道计算极值，末轴完成后才转换回输出空间。透明边界参与腐蚀。系统后端用单调队列独立计算同一窗口，并与高斯模糊共享浮点平面及颜色转换逻辑。

[像素测试](Tests/SVGRendererTests/ComparisonTests.swift) 逐像素检查非等半径、单轴、零半径与超大半径的边界。相邻半透明红块和不透明蓝块膨胀时，重合区的 Alpha 为 1。sRGB 插值的红色通道约为 128，linearRGB 约为 188。测试同时检查命名结果偏移、局部重放和线性浮点输出。

macOS 和 iPad Pro 13 英寸（M5）模拟器均通过 246 例双后端严格对照。全量 1,679 例中系统匹配 1,114 例，Metal 匹配 1,116 例，原有匹配无回退。模拟器并行运行两份同路径测试包时曾出现着色器资源读取失败，以上数据取单独运行的完整报告。全量调查与边缘误差见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十三阶段 · SVG 分支输入与有序合并

[场景编译器](../SVG/Sources/SVG/SVGRendering/Filters.swift) 在同一滤镜段内解析原图和已命名的中间结果。单输入步骤切换到更早的结果时，通过内部元数据标记引用。系统绘制器重新选择已有位图上下文，[录制器](Sources/SVGRenderer/SVGRecorder.swift) 生成 reference 指令，[绘制计划](Sources/MVG/RasterPlan.swift) 校验结果索引后切换输入表面。引用不复制纹理，不启动计算，也不改变先前结果。沿用原有在途资源保护和公开接口。

feMerge 的 N 个节点按从底到顶的顺序组成 N−1 次源覆盖（N ≥ 2）。首个节点作为背景，后续节点依次作为前景。每次合成复用 feComposite 的操作码 12，保留各输入的 Alpha 视图和合并原语的插值空间。所有缺省输入绑定合并前的结果。子区域仅作用于最后一次合成，防止重复应用边缘覆盖率。单节点按需直接引用或通过算术恒等式执行 Alpha 提取和裁剪。空合并使用全零颜色矩阵。每次实际合成都计入现有表面预算，节点总数受整条滤镜链的共享配额限制。

[回归测试](Tests/SVGRendererTests/ComparisonTests.swift) 覆盖原图与命名分支、多次缺省输入、半透明叠加顺序、空合并、Alpha 提取、裁剪后偏移以及局部重放。macOS 与 iPad Pro 13 英寸（M5）模拟器各通过 250 例双后端严格对照。全量 1,679 例中系统匹配 1,118 例，Metal 匹配 1,120 例，两端各后端均新增 4 例，原有匹配无回退。详见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十四阶段 · SVG 文档局部恢复

[共享解析器](../SVG/Sources/SVG/SVGGeometry/Shapes.swift) 在构建场景前保留路径与点列的完整前缀，按首个 ID 解析引用，隔离外来命名空间子树。两个后端复用同一份恢复后的几何、实例与资源表。独立的路径扫描接口保持严格，渲染器不重试无效输入。资源访问、配额和 XML 安全检查仍然生效。

macOS 和 iPad Pro 13 英寸（M5）模拟器各通过 271 例双后端严格对照。全量 1,679 例中，解析通过数从 1,621 增至 1,646，系统匹配 1,139 例，Metal 匹配 1,141 例，均新增 21 例。另 4 个已能绘制的 context 画刷样例仍超差，详见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十五阶段 · 受限图片与滤镜图源

[图片场景](../SVG/Sources/SVG/SVGRendering/Images.swift)将静态 SVG 与 SVGZ 展开为有视口裁剪的矢量子场景。feImage 可将首个滤镜输入替换为位图或矢量命令流。两条后端共用图片定位、资源限制及裁剪区域。PNG、JPEG 和单帧 GIF 按格式签名解码。远程图片不加载。

[录制器](Sources/SVGRenderer/SVGRecorder.swift)按图片 ID 读取最近邻标记。绘制状态、局部重放和资源槽位重映射传递该标记，[编码器](Sources/MVG/Encoding.swift)对显式 optimizeSpeed 使用直接纹素读取，默认采样仍按像素网格对齐情况选择。两种采样方式分别缓存，不改变公开绘制接口。

在 macOS 和 iPad Pro 13 英寸（M5）模拟器上，26 例受限资源均通过解析，24 例匹配。另 7 例同步恢复匹配，严格集增至 302 例。全量 1,679 例中系统匹配 1,170 例，Metal 匹配 1,172 例。两例网络图片仍超差，详见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十六阶段 · SVG 滤镜的片段与模板引用

同文档 feImage 片段复用场景展开。引用节点按自身样式、变换和 primitiveUnits 定位于原语子区域，再由原语和滤镜区域裁剪。展开产生的绘制命令进入滤镜，交互区域仍来自原对象。引用当前展开祖先时使用透明输入，避免递归重放。

[滤镜解析](../SVG/Sources/SVG/SVGRendering/Filters.swift)按本地优先顺序合并模板区域及单位，使用链上首个包含原语的定义。缺失或类型不符的模板目标终止继承，循环及外部模板引用会被拒绝。SourceAlpha 从保留的源图提取，独立于中间结果。显式高斯模糊子区域在保存中间结果前裁剪，后续步骤无法取回已裁去的像素。两条后端复用已有合成与资源预算。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例全量对照。滤镜场景失败由 196 降至 163，24 个新匹配纳入严格集，另有 9 个已能构建但仍超差。严格集共 326 例。全量系统匹配 1,194 例，Metal 匹配 1,196 例。详见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十七阶段 · SVG 漫反射与镜面照明

[共享解析器](../SVG/Sources/SVG/SVGRendering/Lighting.swift)编译远距光、点光和聚光参数，允许滤镜读取原图、SourceAlpha 或已有中间结果。按滤镜单位映射光源坐标和采样距离，光色随 CSS 层叠及滤镜插值空间求值。

系统绘制（历史实现）和 [Metal 内核](Sources/MVG/Kernels/layer_effect.metal)从 Alpha 高度图计算法线，分别输出漫反射和 Blinn–Phong 镜面反射。在保存结果前应用子区域裁剪。Metal 使用一次计算提交和一张受预算约束的目标表面。分块重放沿用完整滤镜范围，避免分块边界截断光照输入。

在 macOS 和 iPad Pro 13 英寸（M5）模拟器上，50 个照明样例均通过场景构建，47 个在系统和 Metal 路径匹配，严格集扩至 373 例。全量 1,679 例中系统匹配 1,241 例、Metal 匹配 1,243 例。3 个镜面样例仍有预乘 RGBA 差异，详见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十八阶段 · SVG 矩阵卷积

[解析器](../SVG/Sources/SVG/SVGRendering/Convolution.swift)按 SVG 核顺序、目标点及默认除数生成归一化权重，明确区分无效核的输入传递和超限核的拒绝。重复、循环和透明三种边界延伸使用相同的输入图像范围，显式核间距通过双线性采样支持非整数设备像素距离。Metal 独立计算整数像素坐标和小数偏移，避免远距离循环采样丢失像素位置。

系统路径（历史实现）逐像素转换输入并复用工作缓冲。[Metal 路径](Sources/MVG/Kernels/layer_effect.metal)需要变换插值空间时复用已有的颜色转换步骤，随后以计算着色器执行卷积。两条路径都在输出加入 bias、按 preserveAlpha 处理通道、转换回工作色彩空间并裁剪到原语子区域。分块渲染保留完整滤镜输入。核大小、实际采样总量及中间表面分别计入资源限制。

在 macOS 和 iPad Pro 13 英寸（M5）模拟器的全量 1,679 例对照中，25 个卷积用例均进入绘制。10 个双后端匹配并纳入严格集，严格集增至 383 例。滤镜场景失败由 113 降至 88，系统和 Metal 分别匹配 1,251 和 1,253 例。剩余卷积图像差异见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第三十九阶段 · SVG 湍流和分形噪声

[SVG 场景](../SVG/Sources/SVG/SVGRendering/Turbulence.swift)按种子生成置换与四通道梯度表，编译滤镜坐标、倍频层、周期和子区域。两条后端共用同一份梯度数据。系统路径逐像素生成噪声，Metal 直接向预算内的中间纹理写入结果，一次计算提交完成各层叠加。结果按所选的滤镜插值空间解释，转换回工作空间后预乘并裁剪，可供后续原语引用。分块重放使用固定采样原点和周期。分割绑定的梯度表每块不超过 4 KiB，资源规划核算输出表面并限制实际像素与倍频层的乘积。

macOS 和 iPad Pro 13 英寸（M5）模拟器的全量 1,679 例调查中，19 个湍流用例均进入绘制，17 个双后端匹配并纳入严格集，严格集增至 400 例。滤镜场景失败由 88 降至 69，全量系统与 Metal 分别匹配 1,268 和 1,270 例，其余既有判定与第三十八阶段一致。对象包围盒和拼接样例的两项参考差异见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第四十阶段 · SVG 滤镜平铺

SVG 场景保留平铺输入声明的子区域，以此确定二维回绕的原点和周期。引用命名结果沿用已有的中间表面，feTile 输出裁剪在自己的子区域内。系统绘制（历史实现）和 [Metal](Sources/MVG/Kernels/layer_effect.metal)逐目标像素采样，在一张受预算约束的输出表面中完成平铺。分数像素边界移除已记录的输入裁剪覆盖，再应用目标覆盖率。Metal 局部重放保持整张滤镜表面的平铺原点和周期。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例全量调查。7 个 feTile 用例恢复场景构建，滤镜场景失败由 69 降至 62。3 例双后端匹配进入严格集，严格集共 403 例。全量系统匹配 1,271 例，Metal 匹配 1,273 例。剩余四处参考差异见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第四十一阶段 · SVG 滤镜输入与命名结果

SVG 以原语执行前的结果作为缺省输入，对前向和未解析名称使用同一规则。重名结果引用最近的前置定义。前景与背景分别解析并保持顺序。合成和合并可以直接读取 Alpha 视图，其他需要 Alpha 图的步骤复用按输入表面提取的结果。画刷、背景和分支 feImage 作为滤镜局部坐标下的输入定义，系统后端直接重放，Metal 将定义编译为受现有配额管理的离屏输入。背景快照只重放当前隔离范围内已完成的绘制，Metal 局部重放沿用整张滤镜区域。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例调查。滤镜场景失败由 62 降至 28，新增 26 例双后端参考图匹配，严格集共 429 例。全量系统匹配 1,297 例，Metal 匹配 1,299 例。8 个新恢复绘制的超差样例见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第四十二阶段 · SVG 滤镜参数和区域容错

共享 SVG 场景在录制前验证整条 CSS 滤镜声明。语法错误和缺失的本地滤镜令整条声明失效，保留对象的绘制及原组合成。SVG 原语以初始值、输入传递或透明结果分别处理非法类型、非法数列和空子区域。透明结果保留步骤索引与名称，后续仍可选择原图或其他中间结果。两个后端沿用已有的裁剪、合成和滤镜步骤预算。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例调查。滤镜场景失败由 28 降至 3，新增 21 例双后端匹配，严格集共 450 例。全量系统匹配 1,318 例，Metal 匹配 1,320 例。超大区域和模板循环保持现有保护，四个参考图差异见 [SVG 对照记录](../SVG/DESIGN.md#resvg-参考图对照)。

### 第四十三阶段 · SVG 滤镜参考图差异复核

共享 SVG 解析将 `feColorMatrix` 的负饱和度和大于 1 的饱和度编译为标准颜色矩阵。System Renderer 与 Metal 复用已有直通 RGBA 矩阵求值、通道裁剪和资源限制。缺失滤镜引用仍使整条链失效，原对象按其颜色和透明度绘制。[像素回归](Tests/SVGRendererTests/SVGTests.swift)验证两个矩阵样例，以及单独和混合滤镜列表中的缺失引用。上游参考图和规范之间的差异见 [SVG 对照记录](../SVG/DESIGN.md#mvg-第四十三阶段滤镜差异复核)。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例参考图调查，并通过 450 例双后端严格对照和专项像素回归。每个用例的双后端判定与第四十二阶段一致，系统匹配 1,318 例，Metal 匹配 1,320 例。只有两个饱和度用例的误差数值发生变化。

### 第四十四阶段 · SVG 滤镜场景恢复

滤镜模板解析先确定引用链，再合并属性和原语。遇到循环时，在进入循环的节点停止继承，保留该节点与非循环前缀的定义。超大离屏区域仅在能确定单条填充路径墨迹和单个高斯模糊范围时缩减，按原预算重新预检，并保留声明的原语裁剪。系统和 Metal 共用这两项场景处理。超大表面与正常表面的像素对照涵盖原语裁剪、模糊外沿和局部重放。详见 [SVG 对照记录](../SVG/DESIGN.md#mvg-第四十四阶段滤镜场景恢复)。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例参考图调查。剩余滤镜场景构建失败由 3 例降至 0 例，三个样本在两个后端均匹配并纳入 453 例严格集。全量系统匹配 1,321 例，Metal 匹配 1,323 例。其余样本的判定和指标均与第四十三阶段一致。超大高斯半径用例仍触发绘制预算。

### 第四十五阶段 · 大半径高斯模糊

[共享核计划](../GraphicsCore/Sources/GraphicsCore/Image/GaussianKernel.swift)沿用小核的量化权重。直接卷积达到半径或工作量上限时，截取能读到实际表面的距离，将降序高斯权重近似为最多 48 个嵌套盒核的加权和。盒核取样用同一轴的前缀和求差，按完整截断高斯的积分近似归一化。区域外的透明输入仍计入核质量。原语的裁剪和颜色空间继续按原声明执行。

系统后端按轴复用一条前缀和缓冲区。Metal 为每个宽核轴生成一张计入 GPU 预算的 RGBA32Float 前缀和表面，再执行逐像素求差和加权。参考用例的每轴读取上界由约 34.6 亿直接卷积采样降到约 2,235 万次，包括构造前缀和时的输入读取。详情见 [SVG 对照记录](../SVG/DESIGN.md#mvg-第四十五阶段宽高斯核)。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例调查、453 例双后端严格对照和宽核像素回归。只有 `huge-stdDeviation.svg` 从绘制失败变为参考图差异，其余用例的判定及误差数值一致。

### 第四十六阶段 · 超大高斯半径的参考图诊断

[resvg 对照测试](Tests/SVGRendererTests/ResvgSuiteTests.swift)为固定用例输出空间采样点、历史 PNG Alpha、实际后端 Alpha 和独立离散高斯预期。样点覆盖中心、边缘和滤镜区域外。历史图的中心 Alpha 为 197/255，使用原声明标准差的独立计算、系统后端、Metal 和当前 resvg 发行版均为 1/255。调查沿用原 PNG 的差异判定。[参考图历史和采样表](../SVG/DESIGN.md#mvg-第四十六阶段参考图溯源)

macOS 与 iPad Pro 13 英寸（M5）模拟器的双后端各通过 9 个解析 Alpha 样点和 453 例严格对照。全量 1,679 例的参考图判定与误差指标均与第四十五阶段一致。

### 第四十七阶段 · 空区域 SVG 蒙版

[场景构建](../SVG/Sources/SVG/SVGRendering/Effects.swift)解析蒙版区域，提前消除空蒙版下的视觉内容。命中和裁剪约束照常生成，系统与 Metal 均无需为零宽或零高区域构造表面。正面积的用户坐标蒙版继续应用于描边，保留区域和内容各自的坐标系。[SVG 蒙版对照记录](../SVG/DESIGN.md#mvg-第四十七阶段水平线蒙版)

macOS 和 iPad Pro 13 英寸（M5）模拟器各通过 454 例双后端严格对照。全量 1,679 例中，仅水平线蒙版用例从系统绘制失败和 Metal 录制失败转为参考图匹配。系统匹配 1,322 例，Metal 匹配 1,324 例。其余用例的判定与误差指标均与第四十六阶段一致。

### 第四十八阶段 · SVG 蒙版引用和属性恢复

SVG 场景把缺失或类型错误的本地蒙版目标映射为透明黑，沿用空蒙版的视觉消除与命中路径。循环检测使用当前定义展开链，忽略闭合循环的蒙版应用，保留已展开的其他层和兄弟内容。CSS 级联在排序前丢弃非法 mask-type 字面量，胜出的变量值失效后回到初始亮度模式。两个后端共用场景结果，外部资源与展开预算仍受既有检查约束。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例调查和 457 例双后端严格对照。蒙版组共 39 例，场景构建失败由 6 降至 0，36 例匹配参考图。全量系统匹配 1,325 例，Metal 匹配 1,327 例。其余用例的判定和误差指标与第四十七阶段一致。[三项参考图差异](../SVG/DESIGN.md#mvg-第四十八阶段蒙版引用恢复)

### 第四十九阶段 · SVG 渐变场景恢复

共享 [SVG 渐变解析](../SVG/Sources/SVG/SVGStyles/Gradient.swift) 截断缺失、类型错误和循环的本地模板引用，按每个入口保留有效属性和色标。非法单位、扩展方式、变换语法和色标偏移使用各自的缺省值。不可逆的变换或负半径取消该画刷，保留描边与相邻图形。变换与扩展方式随定义缓存，坐标继续按对象绑定。外部模板、访问预算和定义深度保留原有约束。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例全量调查和 476 例双后端严格对照。场景构建失败由 167 降至 143，新增 19 例双后端参考图匹配。系统匹配 1,344 例，Metal 匹配 1,346 例。恢复绘制的 24 例中，5 例仍与固定 PNG 有差异。其余 1,655 例的判定及像素指标与第四十八阶段一致。[保留的参考图差异和失败分布](../SVG/DESIGN.md#mvg-第四十九阶段渐变场景恢复)

### 第五十阶段 · SVG switch 与条件处理

[SVG 共享场景](../SVG/Sources/SVG/SVGRendering/Scene.swift)按文档顺序选择 `switch` 的首个有效分支，再应用其可见性样式。首选语言、扩展与旧式特性条件由构建器处理，嵌入 SVG 复用相同偏好。跳过的分支不生成绘制命令、文本字符位置或命中区域。裁剪定义里的 `switch` 不贡献形状。系统与 Metal 后端沿用同一份场景。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例全量调查和 500 例双后端严格对照。场景构建失败由 143 降至 129，另有 3 例语言条件用例从像素差异转为匹配。系统匹配 1,361 例，Metal 匹配 1,363 例。其余 1,662 例的判定和像素指标与第四十九阶段一致。[条件处理验证记录](../SVG/DESIGN.md#mvg-第五十阶段-switch-与条件处理)

### 第五十一阶段 · SVG 矩形、半径与字体相对长度

[共享形状构建](../SVG/Sources/SVG/SVGGeometry/Shapes.swift)跳过无有效尺寸的形状。圆角和椭圆半径按 auto 补齐有效轴，圆角随后逐轴钳制。字体相对长度沿场景继承链确定字号与行高，并通过现有字体塑形能力提供 `ex`、`ch`、`cap` 和 `ic` 所需的度量。系统和 Metal 从同一份形状路径绘制。

macOS 和 iPad Pro 13 英寸（M5）模拟器各完成 1,679 例全量调查和 520 例双后端严格对照。构建失败由 129 降至 112，包含 16 个基本形状用例和 1 个标记内矩形用例。系统匹配 1,381 例，Metal 匹配 1,383 例。两端新增 20 例匹配，2 例字体单位恢复绘制后仍有参考图差异。[几何验证及参考图差异](../SVG/DESIGN.md#mvg-第五十一阶段基本形状与长度)

### 第五十二阶段 · SVG use 引用恢复

[共享场景](../SVG/Sources/SVG/SVGRendering/Scene.swift)在展开 `use` 前检查目标类型和当前节点链。循环边与无效目标产生空实例。有效兄弟实例保留选择器作用域、命中身份和几何，系统与 Metal 共用这一结果。外部文件引用仍按现有资源规则拒绝。

macOS 和 iPad Pro 13 英寸（M5）模拟器各验证 1,679 例全量调查和 532 例双后端严格对照。场景构建失败由 112 降至 100，系统匹配由 1,381 增至 1,393，Metal 匹配由 1,383 增至 1,395。新增 12 个严格用例包含 10 个 `use` 用例及 2 个非绘制内容用例。[SVG 验证记录](../SVG/DESIGN.md#mvg-第五十二阶段-use-引用恢复)

### 第五十三阶段 · SVG 裁剪与标记容错

共享场景局部恢复循环 `clipPath` 和 `marker` 引用，保留有效裁剪交集与合法的标记嵌套。无效裁剪引用省略该次裁剪，空裁剪同步约束绘制和命中。标记宽高非正时省略放置，未知单位沿用初始值。系统和 Metal 共用场景恢复结果。[SVG 验证记录](../SVG/DESIGN.md#mvg-第五十三阶段裁剪与标记容错)

macOS 和 iPad Pro 13 英寸（M5）模拟器各跑完 1,679 例全量调查和 545 例双后端严格回归。场景构建失败由 100 降至 87，系统匹配由 1,393 增至 1,406，Metal 匹配由 1,395 增至 1,408。其余 1,666 例的判定和像素指标保持一致。剩余构建失败主要集中在文字（40 例）与绘制（30 例），其中 `textLength` 及其调整有 16 例，`tref` 有 12 例。另有 7 例在文档解析阶段停止。

### 第五十四阶段 · SVG 文字长度与字形调整

[共享文字定位](../SVG/Sources/SVG/SVGText/TextLength.swift)按视觉字形簇计算 `textLength` 约束。`spacing` 调整簇间推进量，`spacingAndGlyphs` 同时调整行内缩放。内层约束先于外层求解，调整后的字形、锚点、选区和装饰由系统和 Metal 共用。[SVG 验证记录](../SVG/DESIGN.md#mvg-第五十四阶段文字长度与字形调整)

macOS 和 iPad Pro 13 英寸（M5）模拟器各调查 1,679 例并通过 560 例双后端严格回归。场景构建失败由 87 降至 71，系统匹配由 1,406 增至 1,421，Metal 匹配由 1,408 增至 1,423。1 个恢复绘制的竖排样本仍有横向基线差异，其余 1,663 例的判定和像素指标与第五十三阶段一致。

### 第五十五阶段 · SVG tref 文字引用

[共享文本收集](../SVG/Sources/SVG/SVGText/TextReference.swift)展开目标的原始字符数据，随后按引用位置的样式和几何完成塑形。外部 `.svg` 来源由宿主通过只读资源表供给，按独立 ID 索引查找目标。两种绘制后端共用文字布局、命中、选区及无障碍文本。[SVG 验证记录](../SVG/DESIGN.md#mvg-第五十五阶段-tref-文字引用)

macOS 和 iPad Pro 13 英寸（M5）模拟器各调查 1,679 例并通过 572 例双后端严格回归。场景构建失败由 71 降至 59，系统匹配由 1,421 增至 1,433，Metal 匹配由 1,423 增至 1,435。其余 1,667 例的判定和像素指标与第五十四阶段一致。

### 第五十六阶段 · SVG 图案引用与参数容错

[SVG 共享场景](../SVG/Sources/SVG/SVGRendering/Patterns.swift)保留循环模板链上可用的属性和内容。图案内容再次引用活动定义时，使用该次引用的备用画刷。无有效尺寸、坐标空间或变换的单元在分配离屏表面前回退。单位映射同时保留单元和内容坐标系的比例，内容原点以单元位置为基准。系统和 Metal 重放共享场景命令。[SVG 验证与参考图差异](../SVG/DESIGN.md#mvg-第五十六阶段图案引用与参数容错)

macOS 和 iPad Pro 13 英寸（M5）模拟器各调查 1,679 例，严格双后端测试扩至 585 例。场景构建失败由 59 降至 48，系统匹配由 1,433 增至 1,446，Metal 匹配由 1,435 增至 1,451。其余 1,662 例的判定和像素指标保持一致。

### 第五十七阶段 · SVG 图案分数像素平铺

SVG 系统后端（历史实现）根据实际目标 CTM 检测分数像素周期，按图案原点和可见行列放置同一张位图，避免重复步长取整引起累计漂移。设备整像素周期和超出逐单元放置配额的图案使用原生平铺。[SVG 验证记录](../SVG/DESIGN.md#mvg-第五十七阶段图案分数像素平铺)

macOS 和 iPad Pro 13 英寸（M5）模拟器各调查 1,679 例。系统匹配由 1,446 增至 1,450，Metal 仍为 1,451 例。严格双后端回归由 585 扩至 589 例，场景和解析失败分别维持 48 例和 7 例。

### 第五十八阶段 · SVG 图案视口与变换原点

共享场景按图案单元在用户空间中的宽高比计算 viewBox 映射，再换回单元坐标。显式 transform-origin 按 patternUnits 选择参考空间，然后应用于 patternTransform。两个后端复用同一布局结果。[SVG 验证与剩余差异](../SVG/DESIGN.md#mvg-第五十八阶段图案视口与变换原点)

macOS 和 iPad Pro 13 英寸（M5）模拟器各调查 1,679 例。三个图案用例转为双后端匹配，系统匹配增至 1,453 例，Metal 匹配增至 1,454 例，严格集由 589 扩至 592 例。其余图案差异涉及固定集占位图和 `<use>` 上下文画刷，单独记录原因及验证范围。

### 第五十九阶段 · SVG use 上下文图案

共享场景在 `<use>` 宿主空间绑定图案填充与描边。需要对象包围盒时先测量实例，再按子元素的逆变换换算图案采样位置。嵌套上下文转发保留原宿主的相位和备用色。系统绘制和 Metal 录制共用这组命令。[SVG 验证与参考图差异](../SVG/DESIGN.md#mvg-第五十九阶段-use-上下文图案)

macOS 和 iPad Pro 13 英寸（M5）模拟器各调查 1,679 例，严格集扩至 594 例。两个 `<use>` 图案用例与另外十二个默认视口变换原点用例转为双后端匹配，系统匹配增至 1,467 例，Metal 匹配增至 1,468 例。对象包围盒用例另用 resvg 0.51.0 参考图对照。

### 第六十阶段 · SVG 绘制声明容错

SVG 级联忽略非法填色、描边参数和绘制顺序。失效的同文档画刷引用按备用色规则处理。
系统和 Metal 共用恢复后的场景与绘制顺序。[SVG 验证与保留差异](../SVG/DESIGN.md#mvg-第六十阶段填色描边与绘制顺序容错)

两端对照的 1,679 例中，场景构建失败由 48 降至 24。21 个恢复用例匹配两种渲染器，
新增 19 例严格回归。系统与 Metal 分别匹配 1,488 和 1,489 例。

### 第六十一阶段 · SVG 文字图案与 marker 上下文画刷

文字填充和描边在共享场景用字形 Alpha 覆盖图案，保留两个文字后端的塑形结果。
对象框图案按声明文字节点的字形范围绑定，marker 复用宿主填色和描边的图案坐标。
系统绘制与 Metal 录制继续使用相同的图案、蒙版和合成命令。
[SVG 图案设计与验证](../SVG/DESIGN.md#mvg-第六十一阶段文字与-marker-的上下文图案)

两端各对照 1,679 例，系统和 Metal 的匹配数分别增至 1,493 和 1,494，场景构建失败由 24
降至 20，解析失败仍为 7。严格双后端回归扩至 621 例，HarfBuzz 与 Core Text 均通过。

### 第六十二阶段 · SVG 场景构建收尾

共享场景补齐圆形裁剪、无效变换和渐变引用回退、外部 SVG 片段引用、递归 SVG 图片、
字号与字素定位容错。系统与 Metal 消费相同的图形、裁剪和文本命令。
[SVG 实现范围和参考图差异](../SVG/DESIGN.md#mvg-第六十二阶段收尾场景构建失败)

macOS 与 iPad 模拟器各对照 1,679 例，场景构建失败由 20 降至 0。系统和 Metal 匹配数
分别增至 1,506 和 1,507。严格集共 637 例，保留 3 个白底 PNG 的原始 RGBA 判定并另行
验证白底像素。尚有 7 个文档解析失败用例。

### 第六十三阶段 · SVG 文档解析收尾

共享 SVG 入口处理有边界的内部字面实体、声明为 Windows-1251 的文档和显式非正根视口。
系统和 Metal 继续复用同一份场景。非正根视口作为透明场景交给两个后端。
[SVG 解析规则和验证记录](../SVG/DESIGN.md#mvg-第六十三阶段文档解析收尾)

macOS 与 iPad 模拟器各对照 1,679 例，两端的 7 个文档解析失败全部恢复并匹配，
严格集增至 644 例。系统和 Metal 分别匹配 1,513、1,514 例。

### 第六十四阶段 · 文字定位与参考图差异

SVG 先对齐字素簇范围，再在有效绝对坐标处切分塑形片段，避免被忽略的坐标改变字偶距及像素。
固定套件的四个文字差异补充了显式坐标或样式的等价像素对照。
[SVG 根因与回归约束](../SVG/DESIGN.md#mvg-第六十四阶段文字像素差异)

macOS 和 iPad 模拟器均通过 648 例严格回归。全量 1,679 例中四个等价检查在系统和 Metal
各自逐字节匹配，固定 PNG 的原始判定保持一致。

### 第六十五阶段 · 像素差异归类与曲线虚线

对系统和 Metal 的固定参考图差异按用例去重，将占位图、白底和滤镜 Alpha 差异与
可定位的渲染行为分别记录。优先修复圆与椭圆的虚线起点及字体相对单位，系统与 Metal
共用校正后的场景。[SVG 差异归类及回归记录](../SVG/DESIGN.md#mvg-第六十五阶段像素差异归类与曲线虚线)

macOS 和 iPad 模拟器各对照 1,679 例，14 个虚线用例转为双后端匹配，严格集增加至
662 例。系统匹配 1,527 例，Metal 匹配 1,528 例。

### 第六十六阶段 · 滤镜透明度与合成

平铺滤镜图中的 `feOffset` 按离屏表面的实际比例换算，在插值前取整偏移。系统和
Metal 重复同一像素周期，保持输入裁剪、固有透明度、输出裁剪和局部重放。
新增正负半像素偏移的双后端测试。3 个平铺用例按固定 RGBA 对照，13 个参考 Alpha
差异用例额外检查白底合成与实际透明度。[SVG 根因及采样记录](../SVG/DESIGN.md#mvg-第六十六阶段滤镜透明度与合成)

macOS 和 iPad 模拟器的 HarfBuzz 与 Core Text 配置均完成 1,679 例调查和 678 例严格
回归。系统匹配 1,530 例，Metal 匹配 1,531 例。两端的命名输入、正负半像素偏移、
局部重放和宽色域分数偏移回归通过。

### 第六十七阶段 · 点光源镜面反射采样

SVG 为点光源镜面反射选择用户空间默认法线采样。Metal 将离屏像素的 X、Y 间距传入
现有灯光内核，用于归一化高度图差分。两个后端共用场景选择，显式步长继续优先。
固定参考图、独立 Alpha 采样、等价 SVG 重放及 resvg 0.51.0 重绘同时参与验证。
[SVG 采样规则与验证记录](../SVG/DESIGN.md#mvg-第六十七阶段点光源镜面反射采样)

macOS 与 iPad 模拟器分别完成 1,679 例全量对照和 678 例严格回归。两个点光源样例
均与新版重绘匹配。其余用例的原始指标一致。跨包公开接口校验通过。

### 第六十八阶段 · 光照差异核查与聚光镜面反射

系统和 Metal 共用点光源、聚光灯镜面反射的默认步长选择，沿离屏表面的两轴将相邻
像素距离换算为用户空间步长。三个聚光样例复用显式步长对照，两个固定图超差样例
补充斜面 Alpha 样点。漫反射、远光源镜面反射和原有异常参数处理走原路径。
[SVG 光照对照及差异记录](../SVG/DESIGN.md#mvg-第六十八阶段光照差异核查与聚光镜面反射)

macOS 与 iPad 模拟器各完成 1,679 例固定套件对照和 678 例严格回归，原判定一致。
三个聚光镜面用例的新版重绘误差均下降，五个位置光源镜面用例通过双后端专项回归。

### 第六十九阶段 · 默认法线尺度与非等比采样

系统与 Metal 的栅格相对法线用实际像素的两轴间距校正斜率，用同面积正方形像素
保留等比缩放的已有光照强度。显式步长和位置光源镜面反射继续使用用户空间间距。
非等比回归覆盖 XY 轴互换，以及远光源和聚光灯两类光照。
[SVG 默认尺度与独立重绘对照](../SVG/DESIGN.md#mvg-第六十九阶段默认法线尺度与非等比采样)

macOS 和 iPad 模拟器各完成 1,679 例固定套件对照和 678 例严格回归，固定图判定
一致。16 张经尺度换算的参考图在两个后端均匹配。

### 第七十阶段 · 包围盒光照坐标与退化图形

将 resvg 的包围盒点光源与聚光灯用例纳入逐像素等价验证，并用独立用户空间重绘
核对固定图差异。共享 SVG 场景在滤镜区域使用用户空间、原语包围盒宽或高为零时
跳过该段，系统和 Metal 均保留描边及其余滤镜段。新增非等比包围盒和退化描边的
双后端回归。
[SVG 包围盒换算及参考图对照](../SVG/DESIGN.md#mvg-第七十阶段包围盒光照坐标与退化图形)

macOS 与 iPad 模拟器均通过 resvg 的 678 例严格回归和 1,679 例全量对照。
系统与 Metal 的固定参考图像素指标与上一阶段一致，九包接口冻结检查通过。

### 第七十一阶段 · 剩余 SVG 光照差异与无效聚光焦度

四个固定光照差异在 resvg 0.51.0 的独立重绘上均匹配。补充负聚光焦度和越界
镜面指数的显式等价测试。共享 SVG 场景将非法聚光焦度恢复为默认值 1，
系统与 Metal 的漫反射和镜面反射均能继续绘制。
[SVG 光照归因、指数对照与回归](../SVG/DESIGN.md#mvg-第七十一阶段剩余光照差异与无效聚光焦度)

macOS 和 iPad 模拟器均完成 50 例独立光照重绘、3 例指数对照、678 例严格回归和
1,679 例全量对照。系统与 Metal 的固定图像素指标逐例与第七十阶段一致。

### 第七十二阶段 · 剩余像素差异归因与 use 上下文画刷

按固定图证据和 resvg 0.51.0 独立重绘归类 150 例。共享 SVG 场景为同文档的 `<use>`
统一绑定纯色、渐变和图案。嵌套引用转发原画刷，渐变沿用宿主坐标，文字装饰按
声明处的绑定绘制。七个用例纳入严格回归，另以像素采样验证相邻图元的渐变连续性及
消费端透明度。
[SVG 分类、修复与验证记录](../SVG/DESIGN.md#mvg-第七十二阶段剩余像素差异归因与-use-上下文画刷)

macOS 和 iPad 模拟器分别完成 685 例严格回归与 1,679 例全量对照，覆盖 HarfBuzz
与 Core Text。系统与 Metal 分别匹配 1,536 和 1,537 例，新增的 7 例以外的
原始像素指标保持一致。

### 第七十三阶段 · 隐藏内容的包围盒与裁剪

共享 SVG 场景在裁剪前合并 `visibility="hidden"` 和 `visibility="collapse"` 的
几何范围。两个后端接收按完整对象框映射的裁剪命令。隐藏内容本身无绘制，隐藏的
裁剪子图元也不发射轮廓。新增形状、文字和图片裁剪回归。
[SVG 可见性边界与裁剪验收](../SVG/DESIGN.md#mvg-第七十三阶段隐藏内容的包围盒与裁剪)

macOS 与 iPad 模拟器均完成 688 例严格回归和 1,679 例全量对照。系统匹配
1,538 例，Metal 匹配 1,539 例。除三例包围盒测试外，其余像素指标一致。

### 第七十四阶段 · 裁剪路径与渐变的变换原点

共享 SVG 场景在各定义的单位空间内应用变换原点，再将裁剪轮廓和渐变画刷映射到
图元所在的用户空间。系统和 Metal 使用相同的结果。回归测试比较显式变换矩阵的
像素输出、验证裁剪命中，并覆盖归一化包围盒和带偏移的嵌套视口。
[SVG 变换原点与坐标空间](../SVG/DESIGN.md#mvg-第七十四阶段裁剪路径与渐变的变换原点)

macOS 与 iPad 模拟器均完成 692 例严格回归及 1,679 例全量对照。四个坐标差异用例
在双后端转为匹配。系统匹配 1,542 例，Metal 匹配 1,543 例，其他用例无回退。

### 第七十五阶段 · 裁剪与蒙版像素差异

裁剪轮廓只接受 `<use>` 直接引用的图形和文字。定义根上的显示属性不阻止裁剪或蒙版被
引用，蒙版根不施加自身透明度和滤镜。两种后端共用新的场景结果，分别检查裁剪命中、
蒙版子图元透明度和依旧生效的普通 `<use>`。
[SVG 裁剪与蒙版核查](../SVG/DESIGN.md#mvg-第七十五阶段裁剪与蒙版像素差异)

macOS 和 iPad 模拟器均通过 695 例严格回归。1,679 例全量对照中，三个裁剪用例
从超差转为匹配，系统与 Metal 分别匹配 1,545 和 1,546 例。其余用例无回退。

### 第七十六阶段 · 结构与视口映射

共享 SVG 场景统一处理静态视口的自动溢出和 `symbol` 内容参考点。Metal 和系统后端
使用同一套视口与裁剪矩阵。回归比较显式的等价变换，验证嵌套视口、实例尺寸、像素
与命中的一致性，并覆盖非法内嵌样式表类型。
[SVG 结构与视口映射](../SVG/DESIGN.md#mvg-第七十六阶段结构与视口映射)

macOS 和 iPad 模拟器的 698 例严格回归均通过。1,679 例全量对照中，三个目标用例
在两种后端转为匹配，其他用例无回退。

### 第七十七阶段 · 形状与长度单位

共享 SVG 场景分别使用文档初始视口与局部 SVG 百分比基准，按计算后的书写轴求
`vi` 和 `vb`。基本形状和线段共用字体度量，几何表现属性仅在适用元素上进入级联。
系统和 Metal 使用同一份求值后的形状路径。
[SVG 形状与长度单位](../SVG/DESIGN.md#mvg-第七十七阶段形状与长度单位)

macOS 和 iPad 模拟器均通过 699 例严格回归。1,679 例全量对照中，无效坐标继承
用例在双后端转为匹配，其余用例无回退。

### 第七十八阶段 · 文字基线与竖排长度

共享 SVG 布局累积文本子元素的 `baseline-shift`，并根据塑形器提供的行内轴计算
竖排 `textLength`。系统和 Metal 复用同一份字形变换与交互几何。
[SVG 文字基线、竖排长度与参考图核查](../SVG/DESIGN.md#mvg-第七十八阶段文字基线与竖排长度)

macOS 和 iPad 模拟器均通过 701 例严格回归。在各自的 1,679 例全量对照中，两例嵌套
基线转为匹配，系统和 Metal 分别匹配 1,551 和 1,552 例，已有匹配用例无回退。

### 第七十九阶段 · 路径文字接缝与旋转

共享 SVG 布局在单闭合路径按弧长绕回接缝，保留块锚点和一圈可见范围。系统和 Metal
对照等价的展开路径检查基线偏移与旋转，覆盖刚性放置、轮廓变形和背景透明度。
四例白底固定参考加入合成严格回归。[SVG 路径文字验证记录](../SVG/DESIGN.md#mvg-第七十九阶段路径文字定位与参考图)

macOS 和 iPad 模拟器均通过 705 例严格回归。1,679 例全量对照的原始像素指标保持一致。

### 第八十阶段 · SVG 基线对齐与旧式主基线

共享 SVG 布局用塑形字面的度量确定横排和路径文字的基线，在偏移字形的同时更新插入符与命中。
六张 UB 占位参考图纳入使用显式坐标的严格回归，系统和 Metal 分别验证逐像素相等。
[SVG 基线度量与对照](../SVG/DESIGN.md#mvg-第八十阶段基线对齐与旧式主基线)

macOS 和 iPad 模拟器均通过 711 例严格回归与 1,679 例全量对照。两种后端的 29 个原匹配
用例平均像素误差下降，已有匹配用例无回退。

### 第八十一阶段 · 竖排基线与 OpenType BASE

GraphicsCore 从实际塑形字体面提供分轴、分脚本的 `BASE` 名义坐标。SVG 在共享场景中确定
横排、直立竖排和侧转字形的位置，同时更新插入符与选区。缺表或缺少所需坐标时，使用合成度量。
系统与 Metal 继续消费同一份定位结果。
[SVG 基线映射和回退](../SVG/DESIGN.md#mvg-第八十一阶段竖排基线与-opentype-base) ·
[基线对照字体](Tests/SVGRendererTests/Fixtures/BaselineMetrics.md)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 711 例严格回归，并完成 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例，已有匹配用例无回退。

### 第八十二阶段 · 旧式竖排基线与文字长度

共享 SVG 排版在 `tb` 和 `tb-rl` 中固定横向基线，在文字行内轴缩放旋转后的字形。
直立字形装饰线与排版共用原生推进量。系统与 Metal 使用同一场景，对照独立的 SVG 变换和
以显式基线为原点旋转的横排长度样例。
[SVG 竖排长度与参考图核查](../SVG/DESIGN.md#mvg-第八十二阶段旧式竖排基线与文字长度)

macOS 和 iPad 模拟器分别用 Core Text、HarfBuzz 通过 712 例严格回归，完成 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例，已有匹配判定无回退。

### 第八十三阶段 · 竖排旋转与装饰线

两例旧式竖排旋转使用独立轮廓和线段作为几何对照，原套件占位 PNG 仍保留原始像素判定。
共享 SVG 场景续接共线装饰线的虚线相位，按压缩后的推进量缩短旋转下划线。
[几何对照及阈值](../SVG/DESIGN.md#mvg-第八十三阶段竖排旋转与装饰线)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 714 例严格回归和 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例，已有匹配判定无回退。

### 第八十四阶段 · 竖排 RTL 锚点与路径字距

共享 SVG 排版按行内方向选择竖排文字块的起止锚边，将字距纳入路径上的字形簇推进。
系统与 Metal 共用定位结果。旧式 RTL 用例对照显式列底锚定，闭合圆形路径用例对照独立计算的
字形原点、切向、轮廓和装饰线。
[几何对照及回归](../SVG/DESIGN.md#mvg-第八十四阶段竖排-rtl-锚点与闭合路径字距)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 716 例严格回归和 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例，已有匹配判定无回退。

### 第八十五阶段 · 路径文字的字形方向与旋转

共享 SVG 排版以字形两端的连线定向，弧长中点决定位置，基线沿法线偏移后再应用字符旋转。
系统与 Metal 共用最终字形变换。三角形路径用例保留套件原始占位图的差异判定，另以解析几何和显式轮廓验收。
[几何对照及回归](../SVG/DESIGN.md#mvg-第八十五阶段路径文字的基线偏移与旋转)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 717 例严格回归，完成 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例。逐例与第八十四阶段比较，已有匹配判定无回退。

### 第八十六阶段 · 文字滤镜包围盒与字距

系统与 Metal 使用同一 SVG 文字对象框解析滤镜区域。对象框包含完整字形单元，
常规文字和路径文字共用字距推进。两个滤镜用例以及阿拉伯连写和混排用例加入严格对照。
[参考图核查与回归](../SVG/DESIGN.md#mvg-第八十六阶段文字滤镜包围盒与字距)

macOS 和 iPad 模拟器分别用 Core Text、HarfBuzz 通过 721 例严格回归，完成 1,679 例全量对照。
系统匹配 1,553 例，Metal 匹配 1,554 例。逐例对照第八十五阶段，既有匹配无回退。

### 第八十七阶段 · 字体简写、字号调整与旧式字偶距

SVG 在共享场景中展开字体简写、根据实际字面度量调整字号，并将旧式字偶距纳入簇间推进。
三个文字用例以显式长写、度量换算字号和用户单位间距作为独立像素对照。
[固定图核查与回归](../SVG/DESIGN.md#mvg-第八十七阶段字体简写字号调整与旧式字偶距)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 725 例严格回归并完成 1,679 例全量对照。
Core Text 的系统与 Metal 分别匹配 1,554 和 1,555 例，HarfBuzz 分别匹配 1,553 和 1,554 例。
逐例对照第八十六阶段，既有匹配无回退。两端 SVG 包分别通过 175 项测试，macOS CSS 包通过 32 项。

### 第八十八阶段 · 坐标列表、透明度与负间距

共享排版按绝对坐标分块并保留锚定前游标，将词距纳入字形推进，逆向推进时按字形跨度对齐。
三个用例保留原始 PNG 判定，独立核对字形原点及系统与 Metal 的像素。坐标列表另查白底合成和空白处 Alpha。
[固定图核查与回归](../SVG/DESIGN.md#mvg-第八十八阶段坐标列表透明度与负间距)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 728 例严格回归并完成 1,679 例全量对照。
Core Text 的系统与 Metal 分别匹配 1,554 和 1,555 例，HarfBuzz 分别匹配 1,553 和 1,554 例。
逐例对照第八十七阶段，既有匹配无回退。两端 SVG 包各通过 177 项测试，macOS CSS 包通过 32 项。

### 第八十九阶段 · 粗斜体选面与日文回退

系统与 Metal 共用 HarfBuzz 所选字面及轮廓。套件缺少粗斜体时保留真实斜体的定位和字距，
在独立字体实例里增厚轮廓。同版本真实粗斜体可用时优先选用。日文共用标点进入地区回退，
未标语言的含假名片段可选日文字面。补充字体分别以显式 PostScript 字面和显式 CJK 字族对照。
[固定图核查与回归](../SVG/DESIGN.md#mvg-第八十九阶段粗斜体选面与日文回退)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 728 例严格回归并完成 1,679 例全量对照。
Core Text 的系统与 Metal 分别匹配 1,554 和 1,555 例，HarfBuzz 分别匹配 1,553 和 1,554 例。
逐例对照第八十八阶段，既有匹配无回退。

包级对照中的可变字面、显式轴和静态回退测试两端均通过。`testExpansionLimits` 的大半径模糊
容量断言在两端仍失败，macOS 上用第八十八阶段提交 `e34c1ca2` 的隔离构建重现。

### 第九十阶段 · 文字差异归因与彩色字体补充

系统和 Metal 共用补充字面的字形、原始位图和放置坐标。Core Text 无法注册套件中的
Noto Color Emoji 时，显式请求该字体且受支持的片段使用 HarfBuzz 塑形，并在同一场景中
保留其他 Core Text 字面的资源。独立参考以字体推进量定位普通 emoji，以显式基线定位复合
emoji，验证历史 PNG 差异及实际选面。
[差异分组与独立对照](../SVG/DESIGN.md#mvg-第九十阶段文字差异归因与补充彩色字体)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 完成 729 例严格回归及
1,679 例全量对照。Core Text 的系统与 Metal 匹配数各增加一例，分别为 1,555 和 1,556。
HarfBuzz 分别为 1,553 和 1,554。逐例对照第八十九阶段，已有匹配无回退。

SVG 包在两端各通过 177 项测试。跨包接口检查在 macOS 的 GraphicsCore 符号图中报告
`localizedDescription` 附加声明，隔离的第八十九阶段提交 `a4af66c3` 重现同一报告。

### 第九十一阶段 · 文字定位与度量

继承的旧式字偶距在文字片段之间传递已解析的用户单位，竖排 `textLength` 与字符坐标
共用 `ex` 度量。Core Text 与 HarfBuzz 分别以显式字形原点、横排到竖排的几何变换、
实际字体 x 高对照三个历史 PNG 的差异。系统与 Metal 还验证嵌套字偶距和竖排列长度的
新增用例，独立重绘和固定参考均保留各自的像素判定。
[坐标推导、原图核查与独立对照](../SVG/DESIGN.md#mvg-第九十一阶段文字定位与度量对照)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 729 例严格回归，完成 1,679 例
全量系统与 Metal 对照。逐例比较第九十阶段，所有固定图判定一致。两端 SVG 包各通过
179 项测试，其中包含字号变化和零字号祖先的字偶距继承，以及混合百分比和 `ex` 的竖排长度。

### 第九十二阶段 · 文字透明度与白底合成

文字中的 `opacity` 合成层覆盖整个内联元素及其后代。绝对坐标和嵌套样式产生的布局片段
继续按原顺序绘制，元素级透明度在关闭合成层时应用一次。四例路径文字、字号调整和
坐标列表锚点都用不透明固定 PNG、独立透明重绘与白底合成进行对照。
[Alpha 样点、参考图及不透明度回归](../SVG/DESIGN.md#mvg-第九十二阶段文字透明度与白底合成)

macOS 和 iPad 模拟器分别使用 Core Text 与 HarfBuzz 塑形，运行系统和 Metal 双后端。
每种组合通过 729 例严格回归，并完成 1679 例全量扫描。逐例对照第九十一阶段，
固定图的匹配判定一致。两端 SVG 包各通过 179 项测试。

### 第九十三阶段 · 文字差异归类与混排基线

剩余文字差异以 15 例共用的占位图为主，报告分别记录固定图比较和独立几何对照。基线组
使用显式坐标重新生成透明参考图。混排文字的 `use-script` 按元素确定 OpenType BASE
主脚本，在横排、竖排和路径文字中一致使用。系统和 Metal 共用这套布局结果。
[根因归类、坐标推导及回归](../SVG/DESIGN.md#mvg-第九十三阶段文字差异归类与混排基线)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 运行系统与 Metal 双后端。每种组合
通过 729 例严格回归，完成 1,679 例全量扫描。逐例对照第九十二阶段，固定参考图的
匹配判定一致。两端 SVG 包各通过 179 项测试。

### 第九十四阶段 · 竖排与路径文字的后续定位

路径后的直排或竖排文字继续使用路径终点，单一闭合路径用 `startOffset` 调整绕回位置。
系统与 Metal 共用相同的续排坐标，后续字形和插入符一起定位。两例开放路径的混排用例
加入严格对照；闭合圆周示例用解析坐标独立定位尾文。
[用例归类与几何对照](../SVG/DESIGN.md#mvg-第九十四阶段竖排与路径文字的后续定位)

macOS 和 iPad 模拟器分别用 Core Text 与 HarfBuzz 验证系统和 Metal 双后端。每种组合
匹配 7 张独立透明参考图，通过 731 例严格回归，完成 1,679 例全量扫描。逐例对照
第九十三阶段，固定图的匹配判定一致。两端 SVG 包各通过 180 项测试。

### 第九十五阶段 · 粗斜体与地区选面

HarfBuzz 对实际覆盖字素的备用斜体应用合成字重，并识别 Noto 独立地区字族名。系统和
Metal 共用选面后的轮廓和推进量。使用同版本 Noto Sans Bold Italic 与三种实际地区字面
做独立重绘，分别记录固定 PNG 与独立参考图判定。
[字体来源、独立对照与回归](../SVG/DESIGN.md#mvg-第九十五阶段粗斜体与地区选面)

macOS 和 iPad 模拟器以 Core Text 与 HarfBuzz 分别完成系统和 Metal 双后端的 731 例
严格回归及 1,679 例全量扫描。逐例对照第九十四阶段，固定参考图的匹配判定一致。
粗斜体与地区选面的专项测试均通过，两端 SVG 包各通过 180 项测试。

### 第九十六阶段 · 非文字差异归类与渐变边界

复核 99 个固定参考图差异后，优先修复可独立复现的渐变边界问题。SVG 将线性渐变起点外的
常色段、同心重合圆的透明画刷和同心收缩圆规范化为系统与 Metal 共用的场景。固定 PNG 与
独立参考图分别验收。新增 3 个固定图严格匹配用例，以及 1 个按外框独立几何通过的占位图用例。
[归类、独立对照与具体用例](../SVG/DESIGN.md#mvg-第九十六阶段非文字像素差异与渐变边界)

macOS 和 iPad 模拟器分别用 Core Text 和 HarfBuzz 验证系统与 Metal 双后端，每组通过 735 个
严格用例并完成 1,679 个全量用例。逐例比较第九十五阶段，已有匹配均通过，固定图的非文字
差异并集从 99 例降至 96 例。四个渐变用例的独立参考图最大平均通道误差为 0.084，六个画刷
输入对照的最大平均通道误差为 0.307，单位均为 8 位通道值。

### 第九十七阶段 · 无效引用、循环引用与绘制回退

复核 13 个与滤镜、蒙版和绘制服务回退有关的差异。空滤镜现在从共享场景清除图像输入，
后续滤镜原语仍可生成图像。其余 12 例匹配独立参考，固定图仍有差异。全部 13 例纳入严格
回归，同时验证固定 PNG 判定及独立像素对照。
[用例归类与对照构造](../SVG/DESIGN.md#mvg-第九十七阶段无效引用循环引用与绘制回退)

macOS 和 iPad 模拟器分别使用 Core Text 与 HarfBuzz，验证系统和 Metal 双后端。每组通过
748 个严格用例，并完成 1,679 个全量用例。逐例比较第九十六阶段，只有 `no-children.svg`
的固定图判定从差异转为匹配，其余用例的平均通道误差和超差像素比例一致。

### 第九十八阶段 · 长度、视口与 CSS 几何

为八个字体长度、逻辑视口、CSS 几何属性和默认根尺寸用例增加独立坐标对照。独立 SVG
场景使用级联后的根几何尺寸，两后端读取同一份视口和命令。用显式尺寸和坐标验收根 CSS
声明、字体相对长度、竖排视口单位以及宿主提供的视口。
[用例归类和根尺寸规则](../SVG/DESIGN.md#mvg-第九十八阶段字体长度逻辑视口与根尺寸)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 完成系统与 Metal 双后端验证。每组通过
756 个严格用例，并完成 1,679 个全量用例。逐例比较第九十七阶段，固定图判定和像素误差一致。
八个独立参考图均通过，最大平均 RGBA 通道误差为 0.074，单位为 8 位通道值。固定图的非文字
差异并集为 95 例，本阶段核查后还剩 10 例待独立对照。

### 第九十九阶段 · 裁剪、滤镜和实例的坐标映射

为六个裁剪、图块、噪声与实例用例建立显式几何对照。无 `viewBox` 的 marker 参考点百分比
使用引用方视口，内部图形继续使用 marker 视口。有 `viewBox` 时按其宽高换算参考点。
系统和 Metal 共用修正后的放置矩阵。
[用例归类与坐标对照](../SVG/DESIGN.md#mvg-第九十九阶段裁剪滤镜和实例的坐标映射)

macOS 和 iPad 模拟器分别用 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过 761 个
严格用例并完成 1,679 个全量用例。逐例比较第九十八阶段，只有 `marker/percent-values.svg` 的
固定图判定由差异转为匹配，其余用例的像素误差一致。非文字固定图差异并集从 95 例降至 94 例，
尚待独立核查的用例从 10 例降至 4 例。

### 第一百阶段 · 背景继承、颜色回退、外部引用与色彩减淡

为余下四个非文字用例建立独立对照。`enable-background/inherit`、缺失 ICC 配置和外部
`<use>` 的固定图差异保留独立判定。系统后端修复半透明 `color-dodge`，在已有合成域内按
预乘源上公式混合，只为需要计算的区域分配额外表面。根域需要访问背景时按设备像素离屏合成，
表面计入现有预算，失败前保留宿主图形状态。
[独立对照与系统合成](../SVG/DESIGN.md#mvg-第一百阶段背景继承颜色回退外部引用与色彩减淡)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组验证 763 个
严格用例，以及 1,679 个全量用例。与第九十九阶段逐例比较，只有系统后端的 `color-dodge`
从固定图超差变为匹配。余下非文字固定图差异并集为 93 例，此前待核查的 4 例均通过独立对照。

### 第一百零一阶段 · 大半径高斯模糊预算回归

[`testExpansionLimits`](Tests/SVGRendererTests/ComparisonTests.swift) 使用双轴
`stdDeviation="1000"` 核对两张 RGBA32Float 前缀和表面。按当前 Metal 设备的分配计划
设置 GPU 字节预算。预算等于计划值时，验证浮点输出的中心 Alpha、滤镜区域外的透明像素、
GPU 峰值及完成后的在途数。预算低 1 字节时，准备成功，提交返回 `capacityExceeded`，
GPU 驻留用量、峰值和在途数均为零。原有极密虚线展开限制同样纳入测试。

macOS 和 iPad 模拟器均通过这组预算边界测试。中心 Alpha 约为 0.000164，
使用浮点输出可检验该值，避免 8 位 Alpha 舍入为零。

两端分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过 763 个严格用例并完成
1,679 个全量对照。逐例比较第一百阶段报告，两种后端的判定、像素误差和独立对照结果均一致。

### 第一百零二阶段 · 固定参考图差异复核与外部样式

重绘上一阶段的 93 个非文字差异。对六个重绘引擎未支持的画刷输入另作显式坐标对照，
并核查其余已知对照。确认 `external-CSS.svg` 的末尾导入被错误丢弃。在共享 CSS 样式表
解析中恢复合法的文件末尾 `@import`。SVG 测试同时比较固定参考图和内联等价规则。
[重绘归类与导入验证](../SVG/DESIGN.md#mvg-第一百零二阶段非文字固定参考图复核与样式表导入)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过 770 个
严格用例并完成 1,679 个全量对照。与第一百零一阶段逐例比较，只有 `external-CSS.svg`
的固定图像素判定和误差改变，两后端均由超差转为匹配。非文字固定图差异并集从 93 降至 92。

### 第一百零三阶段 · SVG 圆弧描边连接

SVG 的 `arcs` 使用 GraphicsCoreCG 的共享描边轮廓，沿曲率延伸外缘并按平分圆弧剪裁。MVG
在录制路径、处理变换画刷或展开字形描边时，先生成填充轮廓，再交给 Metal。系统后端使用
相同的轮廓构建逻辑。固定套件的占位图判定保持独立，严格验收包含显式圆弧及 Alpha 采样。
[几何构造和独立对照](../SVG/DESIGN.md#mvg-第一百零三阶段曲率连续的描边连接)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过 771 个
严格用例并完成 1,679 个全量对照。与第一百零二阶段逐例比较，只有 `arcs.svg` 的像素误差改变。
该用例的两后端均通过独立几何和 Alpha 采样，固定占位图保留原始差异判定。

### 第一百零四阶段 · SVG 尖角裁切

系统和 Metal 在同一描边坐标系内按外角平分线裁切 `miter-clip` 的尖角。共享轮廓保留
虚线边界、封闭段和端帽语义，Metal 继续把轮廓作为填充绘制。新增独立像素对照以及
固定 resvg 用例的裁切区和透明区采样。
[尖角裁切几何与独立对照](../SVG/DESIGN.md#mvg-第一百零四阶段尖角裁切)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统和 Metal 双后端。每组通过
772 个严格用例并完成 1,679 个全量对照。与第一百零三阶段逐例比较，只有
`miter-clip.svg` 的输出发生变化，固定参考图和独立多边形对照均通过。

### 第一百零五阶段 · 描边差异复核

零尺寸对象包围盒使渐变无法绑定时，系统和 Metal 共用场景的备用色处理。系统后端
将零长度子路径展开成方形端帽，与其余描边轮廓一起填充。负线宽和圆弧连接分别用显式
矩形环及圆弧对照验收，固定占位图保留原始像素判定。
[描边差异归因与独立几何](../SVG/DESIGN.md#mvg-第一百零五阶段描边差异复核)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过
773 个严格用例和 1,679 个全量对照。与第 104 阶段逐例比较，像素指标仅在渐变备用色
用例的两个后端和方形端帽用例的系统后端发生变化。负线宽用例新增独立对照，固定图
的差异判定保持一致。

### 第一百零六阶段 · SVG marker 顶点和视口

SVG 共享场景按整条路径选择起点与终点标记，切向角在各子路径内计算。基础图形从等价路径
生成标记，圆弧内部和圆角图形补写的关闭命令不产生额外标记。参考点关键字先求内容坐标，
再应用视口变换和裁剪。新增的显式几何对照同时用于系统和 Metal。
[marker 归因与独立几何](../SVG/DESIGN.md#mvg-第一百零六阶段-marker-顶点和视口复核)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过
782 个严格用例并完成 1,679 个全量对照。与第 105 阶段逐例比较，既有严格用例的
像素指标一致。全量对照中只有 7 个 marker 用例的像素指标变化，已有匹配用例继续匹配。

### 第一百零七阶段 · 渐变和图案的宿主包围盒

SVG 共享场景把叶子路径直接投影到 `<use>` 宿主空间，再合并紧包围盒。曲线计算复用
GraphicsCore 的双精度极值求解，不展平曲线。系统与 Metal 继续读取同一套宿主渐变位置、
图案周期和相位。独立对照包含嵌套上下文转发、绝对图案几何及两个固定占位图用例。
[渐变与图案差异归因](../SVG/DESIGN.md#mvg-第一百零七阶段渐变与图案包围盒)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过
785 个严格用例并完成 1,679 个全量对照。与第 106 阶段逐例比较，只有上下文对象框图案
用例的像素指标变化，已有严格用例与其他全量用例的像素指标一致。

### 第一百零八阶段 · 嵌套图案与分数像素采样

SVG 系统和 Metal 共用矩形图案的有界展开逻辑。单元边缘与目标矩形先在用户坐标中
求交。系统后端直接绘制裁剪后的矩形，Metal 录制同一批矢量路径，避免目标像素上的
分数边界被重复采样或重复乘入覆盖率。
[固定参考图采样与独立几何对照](../SVG/DESIGN.md#mvg-第一百零八阶段嵌套图案与分数像素采样)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过
785 个严格用例并完成 1,679 个全量对照。与第 107 阶段逐例比较，10 个用例的像素
指标变化，原先匹配的用例均继续匹配。SVG 包在两个平台各通过 182 项测试。

### 第一百零九阶段 · 图案固定参考差异

两张 UB 占位图继续参与哈希和像素差异检查。奇异变换以独立描边几何要求逐字节相等。
图案溢出用例以显式平铺及圆角目标裁剪验证，单独收紧系统绘制边缘的误差上限。
专项测试也核对奇异画刷的备用色、反射变换及带非零原点的单元裁剪。
[固定参考图溯源与重绘结果](../SVG/DESIGN.md#mvg-第一百零九阶段图案固定参考差异复核)

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 通过 785 个严格用例，并完成 1,679 个
全量用例的系统与 Metal 对照。与第 108 阶段逐例比较，固定图的判定和像素指标均一致。
两端各通过 182 个 SVG 包测试，两个新增几何用例通过整页和局部重放对照。

### 第一百一十阶段 · 卷积与滤镜列表像素对照

15 个卷积用例按固定输入几何与核系数计算预期像素。透传用例要求逐字节一致，其余
用例核对 Alpha、偏置与边缘采样。重复滤镜 URL 和模糊后灰度另用显式滤镜链及 sRGB
源画刷对照。严格回归保留固定 PNG 判定，并新增独立对照。
[用例归类与像素证据](../SVG/DESIGN.md#mvg-第一百一十阶段卷积与滤镜列表的独立像素对照)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 验证系统与 Metal 双后端。每组通过
801 个严格用例并完成 1,679 个全量对照。与第 109 阶段逐例比较，固定参考图的判定
及像素指标一致。两个平台的 SVG 包各通过 182 项测试。

### 第一百一十一阶段 · 滤镜占位图的独立像素对照

带蒙版的背景输入按原对象框和扩大后的蒙版各验证一次。越界饱和度按公式计算，
极大系数的偏差另核对源渐变量化区间。噪声用固定格点验证拼接周期，根 SVG 的模糊用
显式分组及 Alpha 样点验证。五个用例的原始参考图为同一张 UB 占位图。
[几何、像素与参考图证据](../SVG/DESIGN.md#mvg-第一百一十一阶段背景蒙版饱和度噪声拼接与根滤镜)

macOS 和 iPad 模拟器各用 Core Text、HarfBuzz 跑完 806 个严格用例与 1,679 个全量
系统和 Metal 对照。固定参考图的判定和像素指标与第 110 阶段逐例一致。整个滤镜目录的
47 个固定图差异均有独立证据，其中 37 个有整图对照，10 个有独立 Alpha 采样。
SVG 包在两个平台各通过 182 项测试。

### 第一百一十二阶段 · 裁剪和蒙版的独立对照

用未裁剪的原 PNG、圆和矩形的显式交集路径、直接填充的星形，分别校验旧式
`clip`、`circle() view-box` 和无显式尺寸的根 SVG 裁剪。8 个固定参考图差异均有
整图对照和 Alpha 样点。两个递归蒙版分别用同轴和正交轴的亮度与透明度乘积验证。
固定 PNG 继续参与差异判定，无显式尺寸的根 SVG 用例另外核对 UB 占位图哈希。
[独立几何与 Alpha 证据](../SVG/DESIGN.md#mvg-第一百一十二阶段裁剪与蒙版的几何和-alpha-对照)

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 完成 808 个严格用例及 1,679 个全量
用例的系统与 Metal 对照。逐例比较第 111 阶段结果，固定参考图判定及原始和白底合成
像素指标均一致。8 个裁剪与蒙版差异全部通过独立几何和 Alpha 检查。

### 第一百一十三阶段 · 结构与嵌入图片的坐标映射

剩余 10 个结构参考图差异补齐独立几何对照，覆盖分数尺寸、自动尺寸、离线图片、
渐变引用与文档 ID。保留固定 PNG 判定，8 个占位图另外校验哈希。macOS 和 iPad
模拟器的系统与 Metal 后端均逐字节匹配新增对照。
[结构用例与几何依据](../SVG/DESIGN.md#mvg-第一百一十三阶段结构与变换的几何对照)

嵌入 SVG 只由外层 `<image>` 决定等比适配，子文档根 `viewBox` 按轴映射到图片视口。
原实现会在固有尺寸和 `viewBox` 比例不同时重复留白。专项用例在两个后端逐字节对照
显式矩形，覆盖等比适配与拉伸，并比较 Metal 整页和局部重放。

macOS 和 iPad 模拟器各用 Core Text、HarfBuzz 通过 818 个严格用例并完成 1,679 个
全量用例的系统与 Metal 对照。与第 112 阶段逐例比较，固定参考图判定、原始像素指标和
白底合成指标一致。结构目录中 15 个固定参考图差异均通过独立对照。

### 第一百一十四阶段 · 形状与视口长度单位

形状目录的 5 个固定参考图差异沿用显式坐标对照。两个滤镜包围盒长度用例新增
用户空间整图对照，`0.5` 和 `50%` 均映射为 80 用户单位。对照逐字节匹配系统及
Metal 输出，固定 PNG 的白底和 Alpha 检查继续执行。
[形状与长度的坐标依据](../SVG/DESIGN.md#mvg-第一百一十四阶段形状与视口长度对照)

嵌套 SVG 的位置及其自身视口尺寸使用共享字体度量。混合字体单位、视口单位和百分比的
回归用显式矩形核对两后端，全页像素、视口裁剪和命中结果均匹配预期。

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 通过 818 个严格用例，完成 1,679 个全量
用例的系统与 Metal 对照。与第 113 阶段逐例比较，固定参考图判定、原始像素指标与白底
合成指标一致。形状目录的 133 个用例和两个包围盒长度的专项对照也全部完成。

### 第一百一十五阶段 · 滤镜子区域与离屏像素网格

7 个固定参考图差异补齐整图对照，验证模板继承、显式负坐标、滤镜范围交集和半像素
覆盖。既有白底和 Alpha 判定继续执行。独立回归以显式裁剪核对后续高斯模糊读取隐式
及命名输入时的子区域，修复已裁剪边界外的像素泄漏。
[滤镜坐标与 Alpha 证据](../SVG/DESIGN.md#mvg-第一百一十五阶段滤镜模板与子区域对照)

系统和 Metal 的轴对齐滤镜表面复用已对齐的整数宽高，避免用户坐标往返后的取整扩大
表面。滤镜裁剪在设备像素网格上与显式边界一致，消除了额外重采样导致的跨列覆盖。

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 通过 818 个严格用例，完成 1,679 个全量
用例的系统与 Metal 对照。与第 114 阶段逐例比较，固定参考图判定一致。5 个带滤镜的用例
共 9 条后端记录的像素指标变化。其中系统后端的 `drop-shadow-function-mm-values.svg`
平均通道误差由 0.300031 升至 0.329376，仍满足原阈值。两端各通过 397 个滤镜专项用例
的回归核对及 182 项 SVG 包测试。

### 第一百一十六阶段 · 非文字 SVG 的整图像素对照

`huge-stdDeviation.svg` 用独立的离散高斯求和计算整图的预乘 RGBA，保留九个
Alpha 样点。两个后端的中心 Alpha 均为 1，历史参考图为 197。
`rgb-int-int-int.svg` 用显式色值和矩形设备坐标计算整图，另检查矩形两侧边界和
中心的 Alpha。固定图哈希与 UB 占位图一致，矩形内部缺少填色。
[坐标、色值和 Alpha 对照](../SVG/DESIGN.md#mvg-第一百一十六阶段非文字像素对照)

两例均逐字节匹配计算结果，继续以原固定 PNG 报告差异。新增严格回归覆盖这两个
固定参考图差异。

macOS 和 iPad 模拟器以 Core Text、HarfBuzz 各通过 820 个严格用例，完成 1,679 个
全量用例的系统与 Metal 对照。与第 115 阶段逐例比较，固定参考图判定、原始像素指标和
白底合成指标均一致。全量结果中的非文字固定图差异均已有独立整图对照。两端均通过
大半径高斯模糊质量与局部重放回归及 182 项 SVG 包测试。

### 第一百一十七阶段 · HarfBuzz 日文字面回退

为 `text/text/xml-lang=ja.svg` 的默认字体配置补齐整图对照，并将补充 Apple 地区
字面的对照改为显式轮廓与坐标。逐字比较编号、轮廓和原点。套件默认下三行均使用
Mplus，系统和 Metal 的输出分别与独立轮廓逐字节一致。补充地区字面后三行分别使用
苹方简体、Hiragino W3 和苹方繁体，双后端通过固定图阈值与独立整图验收。
[地区字面、坐标和像素证据](../SVG/DESIGN.md#mvg-第一百一十七阶段日文地区字面的独立整图对照)

macOS 和 iPad 模拟器以 Core Text、HarfBuzz 各通过 820 个严格用例，完成 1,679 个
全量用例的系统与 Metal 对照。逐例比较第 116 阶段，固定 PNG 判定、原始像素指标和
白底合成指标均一致。全量结果中的固定图差异均已有独立整图对照。两端的 SVG 包各通过
182 项测试。

### 第一百一十八阶段 · 固定参考图复核与平铺后的半像素偏移

重绘 119 个仍与固定 PNG 有差异的 SVG，按占位图、重绘和独立对照、离线资源及字体
配置记录证据。平铺滤镜的专项用例复现了后续偏移的整数吸附。共享场景只为实际平铺
之前的偏移设置采样对齐标记，平铺后的半像素移动通过系统和 Metal 的显式矩形对照。
[参考图归类与 Alpha 证据](../SVG/DESIGN.md#mvg-第一百一十八阶段固定图差异复核与平铺后偏移)

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 通过 820 个严格用例并完成 1,679 个
全量用例的系统与 Metal 对照。与第 117 阶段逐例比较，固定图判定、原始像素及白底
合成指标一致。119 例重绘在两端判定一致。两端也通过整数平铺接缝、平铺后半像素平移
和 Metal 局部重放回归，SVG 包各通过 182 项测试。

### 第一百一十九阶段 · resvg 重绘差异与变换原点长度

复核与 resvg 0.51.0 原样重绘有差异的 42 例。将其中 24 例的独立几何、裁剪、
画刷和文字对照交给 resvg 再绘制，macOS 和 iPad 模拟器的两种塑形器和两个绘制后端
均匹配。复查长度单位时发现变换原点没有使用元素书写模式及实例继承的字号。共享
场景使用图形长度的求值环境，两个后端与显式矩形逐字节一致，命中和 Metal 局部重放
回归通过。
[重绘分类与坐标依据](../SVG/DESIGN.md#mvg-第一百一十九阶段现行重绘复核与变换原点长度)

全集重绘得到 1,676 张可比较 PNG，99 例在至少一个配置下超出阈值，其中 57 例
原本匹配固定 PNG。两端的逐例重绘判定一致。固定 PNG 的 820 个严格用例和 1,679 个
全量用例与第 118 阶段的判定、像素指标及独立对照逐例一致。两端的 SVG 包各通过
182 项测试。

### 第一百二十阶段 · 背景滤镜输入与原样重绘差异

复核原本匹配固定 PNG 的 57 个重绘差异。42 个滤镜用例中，17 例的 resvg 0.51.0
日志明确报告缺少 `BackgroundImage` 或 `BackgroundAlpha` 输入。以显式复制已绘制的图形
和 Alpha 轮廓作为对照，另以显式灯位、法线尺度、透明区域及单轴腐蚀复核其余 25 例。
补充 8 个非文字整图对照及 7 个文字用例的重绘诊断。
[逐组证据与背景滤镜语义](../SVG/DESIGN.md#mvg-第一百二十阶段背景滤镜作用域与重绘对照)

共享场景修复 CSS `enable-background` 的关键字及容器适用范围。系统和 Metal 对同一
显式几何的整图 RGBA 逐字节一致，Metal 局部重放与整图裁切一致。

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 通过 50 个独立整图对照、820 个严格
用例，完成 1,679 个全量用例的系统与 Metal 验证。和第 119 阶段逐例比较，固定 PNG
判定、原始像素指标、白底合成指标及独立对照均一致。57 例与 resvg 原样重绘的判定及
像素指标也逐例一致。两端的 SVG 包各通过 182 项测试。

### 第一百二十一阶段 · 内联文字滤镜与旧式竖排基线

为 7 个文字重绘差异增加严格像素对照。两例内联模糊改用显式滤镜组作为对照，五例旧式竖排
改用原字面、横向塑形和显式旋转、平移，覆盖继承、别名、居中锚点和第二列的横向偏移。
[逐例对照与诊断](../SVG/DESIGN.md#mvg-第一百二十一阶段内联文字滤镜与旧式竖排对照)

修复内联滤镜在文字被拆成子片段时遗漏输入的问题。共享场景按声明元素收集字形单元并合成
滤镜，两种后端通过显式偏移组的整图对照，Metal 局部重放通过。原有的 `tb` 与 `tb-rl`
基线几何保持原样。

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 通过 7 例逐字节独立对照、822 个严格用例，
并完成 1,679 个全量用例的系统与 Metal 验证。与第 120 阶段逐例比较，固定 PNG 判定、像素
指标及白底合成指标一致。7 例的 resvg 原样重绘差异继续记录。两端的 SVG 包各通过 182 项测试。

### 第一百二十二阶段 · 画刷模糊边界与剩余显式重绘

对第 119 阶段余下的 18 个差异补齐 resvg 0.51.0 的显式对照。16 个固定 PNG 为 UB 占位图，
另外 2 个涉及 Noto Sans 粗斜体与日文地区字面配置。几何和字体轮廓对照分项复核。
[逐组对照与诊断](../SVG/DESIGN.md#mvg-第一百二十二阶段占位图字体配置与画刷模糊)

6 个画刷输入用例复现模糊前裁切的问题。独立的 `feGaussianBlur` 直接读取 `FillPaint` 或
`StrokePaint` 时，先在包含高斯核采样范围的离屏表面绘制画刷，再按滤镜域及原语子区域裁切输出。
两后端以实色边界、显式渐变和图案图层验证结果，Metal 局部重放回归通过。

macOS 和 iPad 模拟器均通过这 18 个显式重绘对照。两端各以 Core Text、HarfBuzz 通过
822 个严格用例，并完成 1,679 个全量用例的系统与 Metal 验证。与第 121 阶段逐例比较，
只有 6 个画刷输入用例的像素指标发生变化，所有用例的固定 PNG 判定与回归结论一致。
两端的 SVG 包各通过 182 项测试。

### 第一百二十三阶段 · 多原语画刷模糊、命名结果与裁切

多原语滤镜为直接读取 `FillPaint` 或 `StrokePaint` 的模糊单独扩展采样面。裁切后的输出
作为不可变结果供后续原语复用，父滤镜及 `SourceGraphic` 使用逻辑滤镜域。分别对各采样面
计入离屏预算。原语子区域继续约束移位、合并和后续输出。
[独立对照与边界规则](../SVG/DESIGN.md#mvg-第一百二十三阶段多原语画刷模糊与命名结果)

实色对照验证了多次画刷读取、命名复用、移位裁切和空子区域。渐变与图案对照验证包围盒单位、
不同的两轴高斯核及滤镜色彩空间。两个对照同时验证 Metal 整图与局部重放。

macOS 与 iPad 模拟器各以 Core Text、HarfBuzz 通过 822 个严格用例，并完成 1,679 个
全量用例的系统与 Metal 验证。逐例比较第 122 阶段，固定 PNG 判定、像素指标及 Alpha 和
独立对照记录均一致。16 个外部显式重绘的判定及像素指标也一致。两端的 SVG 包各通过
183 项测试，包含按字节核验隔离采样面和命名结果复用的预算测试。

### 第一百二十四阶段 · 非等比画刷模糊、分数像素裁切与局部重放

共享场景标记推迟裁切的画刷输入，由原语输出确定分数像素覆盖率。录制层保留命名结果的
边缘像素，已裁切的最终结果复用原有覆盖率。局部重放沿用整图的设备像素网格。实色面积
对照恢复了普通合成和 `color-dodge` 合成中被重复裁切的 Alpha，条纹对照以独立离散
高斯卷积验证非等比采样。四个场景各校验三个局部矩形，Metal 局部重放像素逐字节匹配
整图裁切。
[独立对照与边界规则](../SVG/DESIGN.md#mvg-第一百二十四阶段非等比采样与分数像素边界)

macOS 与 iPad 模拟器各以 Core Text 和 HarfBuzz 通过 822 个严格用例，并完成 1,679 个
全量用例的系统与 Metal 验证。与第 123 阶段逐例比较，固定 PNG 判定、像素指标和独立像素
对照记录均一致。16 个外部显式重绘的结果也一致。两端各通过 183 项 SVG 包测试。

macOS 完整 MVG 测试中的 `testInvalidOrUnsupportedContent` 仍有两条过时的 `use` 断言。
缺失目标和自引用按现行规则输出空内容。隔离构建第 123 阶段源码复现了同样的两条断言失败。

### 第一百二十五阶段 · 叠绘图案的高斯模糊采样

系统后端对包含舍入误差的近整数设备网格复用有界逐块绘制，消除 Quartz 原生位图平铺产生
的透明接缝。普通源图模糊、直接读取画刷的多原语滤镜共用这条平铺路径。独立条纹卷积及
Alpha 对照覆盖两种输入，Metal 局部重放与整图裁切逐字节一致。
[接缝诊断与像素对照](../SVG/DESIGN.md#mvg-第一百二十五阶段叠绘图案与高斯模糊)

macOS 和 iPad 模拟器分别以 Core Text 和 HarfBuzz 通过 822 个严格用例，并完成 1,679 个
用例的系统和 Metal 全量验证。逐例记录和 16 个显式重绘的像素指标均与第 124 阶段一致。
两端各通过 183 项 SVG 包测试和 6 项定向像素测试。macOS 完整 MVG 回归复现了同样的两条
`use` 旧断言失败。

### 第一百二十六阶段 · 分数像素图案与稠密平铺

系统后端在轴对齐的分数像素图案上按原始相位和有符号步长采样，跨图块边界插值预乘
RGBA。稠密图案的采样成本取决于裁剪内的设备像素数。分数平移、镜像、半透明图块和稠密
场景均使用独立像素对照，对齐镜像场景也核对了 Metal 局部重放。
[周期采样与接缝诊断](../SVG/DESIGN.md#mvg-第一百二十六阶段分数像素图案与稠密平铺)

macOS 和 iPad 模拟器以 Core Text 和 HarfBuzz 各通过 822 个严格用例，并完成 1,679 个
用例的系统与 Metal 全量验证。与第 125 阶段相比，5 个系统图案用例的像素误差下降，
所有固定参考图判定一致，Metal 的逐例记录一致。两端各通过 8 项定向像素测试和 183 项
SVG 包测试。macOS 完整 MVG 回归复现了已有的两条 `use` 断言失败。

### 第一百二十七阶段 · Metal 周期图案与稠密平铺

逐图块矢量重放改为单个图块的 Metal 栅格化和周期采样。图案的目标路径仍以原填充规则
绘制，预乘纹素在接缝处连续插值。图块的 CPU 录制成本与出现次数无关，GPU 表面随
重放分辨率分配并纳入资源预算。分数平移、镜像、半透明和稠密用例用独立像素核对两种
后端，Metal 局部重放与整图裁切逐字节一致。
[录制、采样和预算规则](../SVG/DESIGN.md#mvg-第一百二十七阶段-metal-周期图案)

macOS 和 iPad 模拟器分别以 Core Text 和 HarfBuzz 通过 822 个严格用例，并完成 1,679 个
用例的系统和 Metal 全量对照。固定参考图判定均与第 126 阶段一致，系统后端逐例指标一致。
Metal 的 14 个变化用例中，10 个固定图平均误差下降，3 个用例的均值上升至多 0.000149。
已有固定参考差异的上下文图案用例与独立对照的均值从 0.158264 降至 0.114974。
16 个显式重绘的结果一致。两端各通过 10 项定向测试和 183 项 SVG 包测试。
macOS 完整 MVG 回归复现了已有的两条 `use` 断言失败。

### 第一百二十八阶段 · 仿射图案采样与超大图块预算

旋转、斜切、非等比缩放和奇数纹素宽度的镜像通过独立周期采样对照。超大图块的矢量回退
按逆变换可见范围的行条带筛选图块，并对嵌套内容计费。回放在剩余命令预算内进行，GPU
资源仍走原有的申请与回收流程。
[仿射采样与条带预算](../SVG/DESIGN.md#mvg-第一百二十八阶段仿射图案与超大图块裁剪)

macOS 和 iPad 模拟器各通过 14 项定向测试，46 个 Metal 局部重放区域与整图裁切逐字节
一致。两端分别以 Core Text 和 HarfBuzz 通过 822 个 resvg 严格用例。1,679 个全量用例和
16 个显式重绘的系统与 Metal 逐例指标均与第 127 阶段一致。两端各通过 183 项 SVG 包
测试，Mac 完整 MVG 回归复现了已有的两条 `use` 断言失败。

### 第一百二十九阶段 · 嵌套图案的可见范围与共享预算

超大图块的矢量回退按裁剪栈和父图块边界收窄条带查询。Metal 在一次绘制准备中累计
输出分片、周期图块与离屏输入的回退命令成本。混合偶奇孔洞和多图元并集的场景使用独立
预乘像素验证，嵌套图案验证整图 21 条、局部 7 条的精确计费，离屏裁剪与直接绘制验证
共用 16 条时通过、15 条时拒绝。
[可见范围、预算和像素对照](../SVG/DESIGN.md#mvg-第一百二十九阶段嵌套图案与裁剪预算)

macOS 和 iPad 模拟器各通过 17 项定向测试与 183 项 SVG 包测试。49 处 Metal
局部重放与整图裁切逐字节一致。两端的 Core Text 和 HarfBuzz 均通过 822 个 resvg
严格用例。1,679 个全量用例和 16 个显式重绘的系统与 Metal 逐例指标与第 128 阶段
一致。macOS 完整 MVG 回归复现了已有的两条 `use` 断言失败。

### 第一百三十阶段 · 蒙版与滤镜的离屏采样

离屏重放先检查图层的可见输出。轴对齐且无滤镜的蒙版沿原像素网格分配局部离屏表面，
并保留双线性采样的边缘纹素。滤镜按完整输入范围重放，蒙版、内容和命名输入共同消耗
当前请求的超大图块预算。独立像素对照覆盖 Alpha 和亮度蒙版、边界外高斯采样与偏移。
[离屏采样和预算验收](../SVG/DESIGN.md#mvg-第一百三十阶段蒙版与滤镜的离屏采样)

macOS 和 iPad 模拟器各通过 20 项定向测试与 183 项 SVG 包测试。56 处 Metal
局部重放与整图裁切逐字节一致。Core Text 和 HarfBuzz 在两端均通过 822 个 resvg
严格用例。1,679 个全量用例与 16 个显式重绘的系统和 Metal 逐例指标与第 129 阶段
一致。macOS 完整 MVG 回归复现了两条已有的 `use` 断言失败。

### 第一百三十一阶段 · 仿射蒙版的局部重放

无滤镜的旋转和斜切蒙版从逆映射后的可见区域确定局部纹素范围。离屏采样保留原网格及
插值邻域。内容和蒙版按裁切后的范围累计超大图块回退预算，滤镜保留完整输入范围。
[仿射采样和预算验收](../SVG/DESIGN.md#mvg-第一百三十一阶段仿射蒙版的局部离屏采样)

macOS 和 iPad 模拟器各通过 21 项定向测试与 183 项 SVG 包测试。三种仿射用例在
两端均与独立参考逐字节一致，65 处 Metal 局部重放与整图裁切逐字节一致。Core Text
和 HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个全量用例与 16 个显式重绘的系统
和 Metal 逐例指标与第 130 阶段一致。macOS 完整 MVG 回归复现了两条已有的 `use`
断言失败。

### 第一百三十二阶段 · 仿射蒙版滤镜的局部扩展采样

旋转和斜切蒙版叠加有限采样范围的滤镜链时，在原纹素网格上按直接高斯核、偏移和输出
插值扩大可见区域。超限离屏滤镜可沿用同一局部采样规则。内容、蒙版与命名滤镜输入
共同消耗请求级超大图块预算。
[扩展采样和共享预算](../SVG/DESIGN.md#mvg-第一百三十二阶段仿射蒙版叠加滤镜的扩展采样)

macOS 和 iPad 模拟器各通过 22 项定向测试与 183 项 SVG 包测试。四种滤镜和仿射
蒙版组合在两端均与独立参考逐字节一致，77 处 Metal 局部重放与整图裁切逐字节一致。
Core Text 和 HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个全量用例与 16 个显式
重绘的系统和 Metal 逐例指标与第 131 阶段一致。macOS 完整 MVG 回归复现了两条已有
的 `use` 断言失败。

### 第一百三十三阶段 · 仿射蒙版的累计盒式高斯采样

局部重放用未裁切尺寸确定高斯核，以实际采样表面的像素数检查计算预算。扩展范围覆盖
累计盒式核的有效半径，并在原图层边界截断。内容和蒙版共同使用超大图块回退预算。
[盒式高斯采样与预算验收](../SVG/DESIGN.md#mvg-第一百三十三阶段仿射蒙版的大半径高斯采样)

macOS 和 iPad 模拟器各通过 24 项定向测试与 183 项 SVG 包测试。84 处 Metal 局部
重放与整图裁切逐字节一致，另有 5 处只在 8 位通道半级舍入点相差 1。Core Text 和
HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个全量用例和 16 个显式重绘的系统及
Metal 逐例指标与第 132 阶段一致。macOS 完整 MVG 回归复现了两条已有的 `use`
断言失败。

### 第一百三十四阶段 · 仿射盒式高斯的输出舍入

8 位仿射蒙版图层在累计盒式高斯处理后使用固定步长的输出插值权重。局部重放和整图裁切
共同使用这条路径，覆盖第 133 阶段出现差异的五个区域。
[舍入规则与独立像素对照](../SVG/DESIGN.md#mvg-第一百三十四阶段仿射盒式高斯的像素舍入)

macOS 和 iPad 模拟器各通过 24 项定向测试与 183 项 SVG 包测试。此前相差 1 LSB 的
五处区域全部逐字节一致，89 处 Metal 局部重放均与整图裁切相同。旋转和斜切的 Metal
结果与独立参考最多相差 1 LSB，系统结果与各自参考逐字节一致。Core Text 和 HarfBuzz
均通过 822 个 resvg 严格用例。1,679 个全量用例与 16 个显式重绘的系统和 Metal 逐例
指标与第 133 阶段一致。macOS 完整 MVG 回归复现了两条已有的 `use` 断言失败。

### 第一百三十五阶段 · 宽色域盒式高斯的局部重放

旋转和斜切蒙版的宽色域路径用 1/4096 的插值权重网格稳定仿射重采样。累计盒式
高斯的每个扫描轴保留一张 RGBA32Float 前缀残差表面，计算区间和时同时扣除上下端点
的主值和残差。这样可以在局部重放改变扫描起点时保住累加低位，尤其是转换到
Display P3 后接近零的分量。残差表面随离屏表面一起计入请求的内存预算。
8 位路径使用 1/256 的权重网格和单表面前缀累加。
[浮点采样和整图像素对照](../SVG/DESIGN.md#mvg-第一百三十五阶段宽色域浮点仿射盒式高斯)

macOS 和 iPad 模拟器各通过 25 项定向测试。两端修复前各有 14 处浮点局部区域与
整图裁切不同，最大通道差为 0.00048828125。修复后，两端的 24 处 RGBA16Float
局部区域均与整图裁切逐位一致，89 处 8 位局部区域也逐字节一致。对独立双精度参考，
两端的最大通道绝对误差均为 0.00049312。

两端各通过 183 项 SVG 包测试。Core Text 和 HarfBuzz 均通过 822 个 resvg 严格用例。
1,679 个全量用例与 16 个显式重绘在系统和 Metal 双后端的逐例指标均与第 134 阶段
一致。macOS 完整 MVG 回归复现了两条已有的 `use` 断言失败。

### 第一百三十六阶段 · 宽色域双轴盒式高斯

宽色域仿射蒙版同时使用横向和纵向累计盒式高斯时，离屏采样范围先覆盖两轴的滤镜
读区和插值边界，再向外对齐到原纹素网格的 16 × 16 栅格瓦片。这样，共享的蒙版和
内容边缘能在相同的瓦片内计算覆盖率。对齐范围受原图层边界和离屏尺寸限制。

最终合成从未裁切图层的仿射映射生成带 40 位小数的坐标。局部重放通过整数平移换算
源纹理与目标的原点，再按 1/4096 的网格计算插值权重。坐标超出定点可表示范围时，
使用浮点采样。两条轴顺序派发，每次扫描的残差在该轴的盒式求和结束后即可覆写，所以
每次双轴高斯只需一张 RGBA32Float 残差纹理。该纹理和其余离屏表面一同计入请求预算。
[双轴像素与预算对照](../SVG/DESIGN.md#mvg-第一百三十六阶段宽色域双轴盒式高斯)

macOS 基线中有 6 处双轴局部区域与整图裁切不同，共 91 个通道值出现差异。修复后，
macOS 和 iPad 模拟器的 12 处双轴浮点区域均逐位一致，独立双精度对照的最大通道
绝对误差为 0.000495。旋转和斜切预算用例只计入一张残差纹理，分别为 672 KiB
和 864 KiB，均通过精确预算和少 1 字节的边界检查。

两端各通过 26 项定向测试和 183 项 SVG 包测试。Core Text 和 HarfBuzz 均通过 822 个
resvg 严格用例。系统和 Metal 后端的 1,679 个全量用例与 16 个显式重绘的逐例指标
均与第 135 阶段一致。macOS 完整 MVG 回归复现了两条已有的 `use` 断言失败。

### 第一百三十七阶段 · 宽色域双轴混合高斯

宽色域旋转或斜切蒙版下，只要同一高斯的两个轴都参与滤波且有一轴使用累计盒式核，
局部重放就使用共同的离屏瓦片和合成坐标网格。离屏读区由未裁切参考图层选出的两轴核
决定。只将采样起点向下对齐到 16 × 16 瓦片原点，另一侧保留滤镜和插值需要的读区终点。
轴间结果使用 RGBA32Float，累计盒式轴的前缀残差占用一张 RGBA32Float 表面。
[混合轴独立像素与预算对照](../SVG/DESIGN.md#mvg-第一百三十七阶段宽色域双轴混合高斯)

macOS 基线中有 7 处混合轴的局部区域与整图裁切不同，共 99 个通道值出现差异。
修复后，macOS 和 iPad 模拟器的 24 处混合轴浮点区域均逐位一致。独立双精度对照的
最大通道绝对误差为 0.000956，出现在大于 1 的扩展线性通道，位于其半精度容差内。
四个预算用例的残差表面占 192 至 288 KiB，精确预算时均可渲染，少 1 字节时均在
分配前拒绝。相较基线，斜切且横向直接卷积的用例因采样原点对齐增加了 224 KiB
请求预算，其余三个用例的预算相同。

两端各通过 27 项定向测试和 183 项 SVG 包测试。Core Text 和 HarfBuzz 均通过 822 个
resvg 严格用例。系统和 Metal 后端的 1,679 个固定 PNG 全量用例与 16 个显式重绘，
逐例指标均与第 136 阶段一致。macOS 完整 MVG 回归复现了两条已有的 `use` 断言失败。

另以 resvg 0.51.0 原样重绘的 1,676 张可比较 PNG 复核。Core Text 有 98 例超过
像素阈值，HarfBuzz 有 97 例，两平台和两绘制后端的差异名单一致。合计 98 例中有
53 例属于滤镜，18 例的 resvg 日志明确报告缺少 `BackgroundImage` 或
`BackgroundAlpha` 支持。固定 PNG 和原样重绘都出现差异的用例共有 42 例。

### 第一百三十八阶段 · 混合高斯中间表面复用

同一宽色域高斯先直接卷积，再进行补偿盒式滤波时，直接卷积的 RGBA32Float 中间表面
只被前缀扫描读取。扫描写入独立的前缀与残差表面，后续盒式求和可以把输出写回已用完
的直接卷积表面。该中间结果不会发布为命名滤镜结果。扫描和盒式求和在同一命令缓冲区
内以独立编码器顺序执行。GPU 预算按实际分配的纹理计入这张表面一次。

采样原点仍对齐到参考纹素瓦片，滤镜读区、轴间精度与仿射权重保持原样。
[混合滤波的像素和表面寿命对照](../SVG/DESIGN.md#mvg-第一百三十八阶段混合高斯中间表面复用)

macOS 和 iPad 模拟器上，斜切且先横向直接卷积的用例仍使用 51 × 259 纹素离屏采样。
请求预算由 3,280 KiB 降到 2,992 KiB，收回上一阶段增加的 224 KiB，并比对齐前再省
64 KiB。旋转且先横向直接卷积的用例节省 224 KiB。四个混合轴预算用例都通过精确预算
及少 1 字节的边界检查，24 处混合轴局部重放全部与整图裁切逐位一致。

两端各通过 27 项定向测试和 183 项 SVG 包测试。Core Text 和 HarfBuzz 均通过 822 个
resvg 严格用例。两端系统与 Metal 后端的 1,679 个固定 PNG 用例、16 个显式重绘和
1,676 张 resvg 0.51.0 原样重绘图的逐例指标均与第 137 阶段一致。macOS 完整 MVG
测试复现了两条已有的 `use` 断言失败。

### 第一百三十九阶段 · 混合高斯残差表面复用

同一宽色域高斯先执行补偿盒式滤波、再直接卷积时，盒式求和读完前缀和残差表面后，
两个表面都已完成其扫描用途。第二轴直接卷积读取独立的盒式输出，将结果写回
RGBA32Float 残差表面。残差与最终输出使用相同的尺寸和格式，按一张物理纹理计入
GPU 请求预算。复用范围限于同一次高斯的两条轴，卷积结束后才发布最终滤镜结果。
[残差复用与独立像素对照](../SVG/DESIGN.md#mvg-第一百三十九阶段混合高斯残差表面复用)

macOS 和 iPad 模拟器上，旋转与斜切的先盒式、后直接卷积用例各少分配一张
RGBA32Float 表面，请求预算均从 2,608 KiB 降到 2,416 KiB。两种轴顺序的预算用例均
通过精确预算和少 1 字节的提交检查，24 处混合轴局部重放与整图裁切逐位一致，独立
双精度对照的逐区误差与第 138 阶段一致。

两端各通过 27 项定向测试和 183 项 SVG 包测试。Core Text 和 HarfBuzz 均通过 822 个
resvg 严格用例。系统与 Metal 后端的 1,679 个固定 PNG 用例、16 个显式重绘和
1,676 张 resvg 0.51.0 原样重绘图的逐例指标均与第 138 阶段一致。macOS 完整 MVG
测试复现了两条已有的 `use` 断言失败。

### 第一百四十阶段 · 双轴盒式滤波前缀表面复用

同一高斯的两个轴均使用累计盒式核时，第一轴求和读完 RGBA32Float 前缀后，第二轴
以独立的第一轴结果为输入，覆写同一张前缀表面。补偿路径的两轴继续共用残差表面，
前缀和残差分别使用独立纹理。普通路径使用相同的前缀复用规则。扫描和求和依次编码，
求和结束后其前缀才可被下一轴写入。复用限于同一次高斯，保留轴间输出及两轴核的精度。
[前缀表面与独立像素对照](../SVG/DESIGN.md#mvg-第一百四十阶段双轴盒式滤波前缀表面复用)

macOS 和 iPad 模拟器的旋转用例从 6,672 KiB 降到 6,000 KiB，斜切用例从
8,240 KiB 降到 7,376 KiB，分别收回 672 和 864 KiB 的前缀纹理预算。两例均通过
精确预算与少 1 字节的提交检查。12 处双盒式局部重放和整图裁切逐位一致，独立
双精度参考的逐区误差与第 139 阶段一致。混合轴仍通过既有的精确预算和像素回归。

两端各通过 29 项定向测试和 183 项 SVG 包测试。Core Text 和 HarfBuzz 均通过 822 个
resvg 严格用例。系统与 Metal 后端的 1,679 个固定 PNG 用例、16 个显式重绘和
1,676 张 resvg 0.51.0 原样重绘图的逐例指标均与第 139 阶段一致。macOS 完整 MVG
测试复现了两条已有的 `use` 断言失败。

### 第一百四十一阶段 · 闭合路径填充与图片最近邻采样

SVG 系统后端构造 Quartz 路径时，紧随闭合命令的线段或曲线从已闭合子路径的起点
显式开启下一条子路径。Metal 最近邻采样将目标像素中心映射到源纹素网格、应用边界
规则后直接读取纹素。普通图片和 `feImage` 共用这条采样路径，整数对齐时仍读取原纹素。
[闭合命令、采样坐标与独立对照](../SVG/DESIGN.md#mvg-第一百四十一阶段闭合路径填充与图片最近邻采样)

两端均与显式子路径逐字节一致。普通图片和 `feImage` 在三种倍率的整图 RGBA 与独立
参考相同，Metal 局部重放也与整图裁切逐字节一致。固定 PNG 对照的每通道平均误差中，
系统的 `M-L-Z-L-L.svg` 从 1.053043 降为 0.002738。Metal 的 `on-feImage.svg` 从
2.532622 降为 1.402753，`optimizeSpeed.svg` 从 2.605257 降为 2.331946。

macOS 和 iPad 模拟器各通过 31 项定向测试和 183 项 SVG 包测试。Core Text 和
HarfBuzz 均通过系统与 Metal 后端的 822 个 resvg 严格用例。1,679 个固定 PNG、
16 个显式重绘和 1,676 张 resvg 0.51.0 原样重绘图的逐例判定与第 140 阶段一致，
仅上述三个用例的像素指标改善。macOS 完整 MVG 测试仍复现相同的两条 `use` 断言失败。

### 第一百四十二阶段 · SVG 图片采样模式的样式继承

将 `optimizeSpeed` 用例的图片采样提示改用内联和继承的 CSS 表达。旧路径只读图片
元素自身的表现属性，两种 CSS 写法都会走默认插值。SVG 场景现在从计算样式选择
采样模式，普通图片和 `feImage` 共用解析后的结果。图像节点缓存按采样模式区分，
使同一图片的多个 `use` 实例能按各自的继承值绘制。
[样式来源及独立像素对照](../SVG/DESIGN.md#mvg-第一百四十二阶段-svg-图片采样模式的样式继承)

macOS 和 iPad 模拟器各通过 32 项定向测试、183 项 SVG 包测试和 33 项 CSS 包测试。
普通图片和 `feImage` 的六种声明对照在两端系统与 Metal 后端均与独立参考逐字节一致。
Core Text 和 HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式
重绘和 1,676 张 resvg 0.51.0 原样重绘图的逐例像素指标与第 141 阶段一致。
macOS 完整 MVG 测试仍复现两条已有的 `use` 断言失败。

### 第一百四十三阶段 · SVG crisp-edges 位图采样

将已支持的 `optimizeSpeed` 与 `crisp-edges` 映射到同一最近邻路径。普通图片与
`feImage` 使用相同的计算样式和资源缓存规则。独立 RGBA 对照覆盖非整数放大、镜像、
表现属性、内联声明和祖先继承。Metal 另以整图裁切核对局部重放。
[采样规则及独立对照](../SVG/DESIGN.md#mvg-第一百四十三阶段-svg-crisp-edges-位图采样)

macOS 和 iPad 模拟器各通过 32 项定向测试和 183 项 SVG 包测试。系统和 Metal 后端
的八个 `crisp-edges` 用例均与独立 RGBA 参考逐字节一致。Core Text 和 HarfBuzz
均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式重绘和 1,676 张 resvg
0.51.0 原样重绘图的逐例像素指标与第 142 阶段一致。macOS 完整 MVG 测试仍复现
两条已有的 `use` 断言失败。

### 第一百四十四阶段 · feImage 分数像素子区域裁剪

将图像输入的裁剪范围与滤镜表面范围分别传给系统和 Metal 栅格化。按原语声明范围
计算图像放置，以原语子区域与滤镜域的交集裁剪输入。图像放置已经约束范围时沿用其
自身覆盖率。终点图像及经命名结果、零偏移透传的图像在最后合成时保留这次覆盖率。
[裁剪规则与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百四十四阶段-feimage-分数像素子区域裁剪)

两端各通过 34 项定向测试和 183 项 SVG 包测试。六个独立 RGBA 对照中，Metal
逐字节一致，系统后端的 Alpha 样点与参考最多相差 1。Core Text 和 HarfBuzz 均通过
822 个 resvg 严格用例，1,679 个固定 PNG、16 个显式重绘和 1,676 张 resvg 0.51.0
原样重绘图的逐例判定与第 143 阶段一致。

只有 `link-on-an-element-with-complex-transform.svg` 的像素指标改变。系统后端对
固定 PNG 的平均误差由 0.055423 增至 0.065248，对新版重绘由 0.063899 降至
0.061414。Metal 对两种参考的平均误差均下降。两端用显式平行四边形核查子区域与斜切，
系统和 Metal 的平均误差分别为 0.045099 和 0.021185。回归测试保留显式几何对照。
macOS 完整 MVG 测试仍复现
两条已有的 `use` 断言失败。

### 第一百四十五阶段 · feComposite 分数像素输出覆盖率

沿用已裁剪图像结果的处理，将显式 `feComposite` 子区域写入的覆盖率保留到最终合成。
编译后的命名结果，以及零偏移和零半径模糊的透传步骤，沿用对应输入的覆盖率。
省略子区域且原语没有裁剪时，最终合成仍按滤镜域裁剪。
[独立 Alpha、算术合成与局部重放对照](../SVG/DESIGN.md#mvg-第一百四十五阶段-fecomposite-分数像素输出覆盖率)

macOS 和 iPad 模拟器各通过 35 项定向测试和 183 项 SVG 包测试。五个独立 RGBA
对照中，两端系统和 Metal 后端的边界 Alpha 与参考最多相差 1，Metal 局部重放与
整图裁切逐字节一致。Core Text 和 HarfBuzz 均通过 822 个 resvg 严格用例。
1,679 个固定 PNG、16 个显式重绘及 1,676 张 resvg 0.51.0 原样重绘图的逐例像素
指标均与第 144 阶段一致。macOS 完整 MVG 测试仍复现两条已有的 `use` 断言失败。

### 第一百四十六阶段 · feFlood 分数像素输出覆盖率

首个 `feFlood` 的替换源轮廓和后续 `feFlood` 的填色步骤分别写入分数像素覆盖率，
命名引用和零半径模糊保持这次覆盖率。可折叠的纯填色或偏移链保留场景中的滤镜区域，
无附加效果时直接绘制矩形，保留实际合成时也只应用一次填色覆盖率。
[独立 Alpha 与整图对照](../SVG/DESIGN.md#mvg-第一百四十六阶段-feflood-分数像素输出覆盖率)

macOS 和 iPad 模拟器各通过 36 项定向测试和 183 项 SVG 包测试。九组独立 RGBA
对照在系统与 Metal 后端的边界 Alpha 均在 1 LSB 容差内，Metal 局部重放与整图裁切
逐字节一致。两端的 Core Text 和 HarfBuzz 均通过 822 个 resvg 严格用例。
对照第 145 阶段，1,679 个固定 PNG 和 1,676 张 resvg 0.51.0 重绘图各有 5 个用例的像素
指标变化，系统和 Metal 合计 9 条结果，匹配状态均一致。16 个显式对照的指标一致。
固定 PNG 中 `with-opacity-on-target-element.svg` 的 Metal 平均误差由 0.142956 变为
0.143436，对照新版重绘时由 0.003510 降到 0.003030，独立 Alpha 对照覆盖了元素不透明度。
macOS 完整 MVG 测试仍复现两条已有的 `use` 断言失败。

### 第一百四十七阶段 · 滤镜原语输出裁剪

将高斯模糊和共用原语裁剪生成的步骤标记为已写入覆盖率。最终合成允许命名结果及零半径
透传沿用已经裁剪的输出。后续生成新像素覆盖率的原语仍按自身子区域处理。
[滤镜差异核查与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百四十七阶段滤镜原语输出裁剪)

macOS 和 iPad 模拟器各通过 37 项定向测试和 183 项 SVG 包测试。六组独立 RGBA 对照的
边缘 Alpha 误差均不超过 1 LSB。Metal 局部重放与整图裁切逐字节一致。两端的 Core Text
和 HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的逐例指标均与第 146 阶段一致。macOS 完整 MVG 测试仍复现两条
已有的 `use` 断言失败。

### 第一百四十八阶段 · feMerge 输出裁剪

`feMerge` 的最后一个合成步骤记录子区域覆盖率。命名引用或零半径模糊传递结果时，
最终合成沿用已经应用的覆盖率。隐式区域的多分支合并仍由滤镜域裁剪，空合并保持透明。
[合并裁剪与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百四十八阶段-femerge-输出裁剪)

macOS 和 iPad 模拟器各通过 41 项定向测试和 183 项 SVG 包测试。六组独立 RGBA 对照的
边缘 Alpha 误差均不超过 1 LSB，Metal 局部重放与整图裁切逐字节一致。两端的 Core Text
和 HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的逐例指标均与第 147 阶段一致。macOS 完整 MVG 测试仍复现两条
已有的 `use` 断言失败。

### 第一百四十九阶段 · feConvolveMatrix 输出裁剪

卷积步骤及带显式区域的恒等回退记录已应用的子区域覆盖率。命名结果及零半径模糊透传该
覆盖率，最终合成直接使用。省略子区域或后续原语生成新覆盖率时，按对应输出区域裁剪。
[卷积参考图核查与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百四十九阶段-feconvolvematrix-输出裁剪)

macOS 和 iPad 模拟器各通过 43 项定向测试和 183 项 SVG 包测试。六组独立 RGBA 对照的
边缘 Alpha 误差均不超过 1 LSB，Metal 局部重放与整图裁切逐字节一致。两端的 Core Text
和 HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的逐例指标均与第 148 阶段一致。macOS 完整 MVG 测试仍复现两条
已有的 `use` 断言失败。

### 第一百五十阶段 · 光照输出裁剪

将 `feDiffuseLighting` 和 `feSpecularLighting` 的显式子区域记录为已应用覆盖率。
最终合成、命名结果和零半径模糊透传沿用已裁剪的输出。隐式区域、无效指数和后续
重新生成覆盖率继续采用各自的处理逻辑。
[光照差异核查与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百五十阶段光照输出裁剪)

macOS 和 iPad 模拟器各通过 47 项定向测试和 183 项 SVG 包测试。六组独立 RGBA 光照
对照的 Alpha 误差均不超过 1 LSB，Metal 局部重放与整图裁切逐字节一致。两端的
Core Text 和 HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式
对照和 1,676 张 resvg 0.51.0 重绘图的逐例指标均与第 149 阶段一致。macOS 完整
MVG 测试仍复现两条已有的 `use` 断言失败。

### 第一百五十一阶段 · feTurbulence 输出裁剪

噪声生成器已计算可见子区域的覆盖率，最终合成直接使用该结果。显式和默认区域的噪声，
以及命名引用和零半径模糊透传，均沿用已裁剪的像素。
[噪声差异核查与独立对照](../SVG/DESIGN.md#mvg-第一百五十一阶段-feturbulence-输出裁剪)

macOS 和 iPad 模拟器各通过 50 项定向测试和 183 项 SVG 包测试。七组独立 RGBA 对照的
Alpha 误差均不超过 1 LSB，Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定均与第 150 阶段一致。只有 `feTurbulence/complex-transform.svg`
的像素指标发生变化。固定 PNG 的系统与 Metal 平均通道误差分别从 0.321575、0.315489
增至 0.325563、0.317047。新版重绘的误差分别从 0.309487、0.298555 降至
0.279997、0.271221，两端结果一致。iPad 模拟器 HarfBuzz 固定图首轮被终止，单独复跑
完成全部用例。macOS 完整 MVG 测试仍复现两条已有的 `use` 断言失败。

### 第一百五十二阶段 · feTile 输出裁剪

实际平铺的 `feTile` 在最终合成时沿用已应用的子区域覆盖率，命名结果和零半径模糊
可以继续透传。等范围的原样传递继续沿用原有覆盖率判断。
[平铺差异核查与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百五十二阶段-fetile-输出裁剪)

macOS 和 iPad 模拟器各通过 54 项定向测试和 183 项 SVG 包测试。六组独立 RGBA 对照的
Alpha 误差均不超过 1 LSB，Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 个 resvg 严格用例。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定均与第 151 阶段一致。只有 `feTile/complex-transform.svg`
的像素指标发生变化。固定 PNG 和独立图案的平均通道误差增幅均小于 0.001，独立图案仍
通过。新版重绘的系统与 Metal 误差分别从 4.458050、4.467419 降至 4.457846、4.467267，
两端结果一致。macOS 完整 MVG 测试仍复现两条已有的 `use` 断言失败。

### 第一百五十三阶段 · 零半径高斯模糊子区域裁剪

共享 SVG 场景在零半径模糊的显式子区域完整包含已裁剪输入时，沿用输入像素的覆盖率。
两种后端使用相同的滤镜链决策，命名结果和局部重放也保留分数像素边缘。
[滤镜链差异核查与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百五十三阶段-零半径高斯模糊保留子区域覆盖率)

macOS 和 iPad 模拟器各通过 55 项定向测试和 183 项 SVG 包测试。七组独立 RGBA 对照的
误差不超过 1 LSB，14 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均和第 152 阶段一致。macOS 完整 MVG 测试仍
复现 `testInvalidOrUnsupportedContent` 中两条已有的 `use` 断言失败。

### 第一百五十四阶段 · 零半径形态滤镜子区域裁剪

SVG 场景构建让两轴半径均为零的 `feMorphology` 沿用完全包含于当前子区域的输入覆盖率，
避免再次乘上同一分数像素边缘的 Alpha。单轴膨胀和新子区域仍应用所需裁剪。
[形态滤镜差异核查与独立 Alpha 对照](../SVG/DESIGN.md#mvg-第一百五十四阶段-零半径形态滤镜保留子区域覆盖率)

macOS 和 iPad 模拟器各通过 56 项定向测试和 183 项 SVG 包测试。七组独立 RGBA 对照的
误差不超过 1 LSB，14 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 153 阶段一致。macOS 完整 MVG 测试仍
复现 `testInvalidOrUnsupportedContent` 中两条已有的 `use` 断言失败。

### 第一百五十五阶段 · Alpha 保持型颜色矩阵的子区域裁剪

`feColorMatrix` 的 Alpha 行保持原值，且当前子区域包含已裁剪输入时，共享 SVG 场景
复用输入的覆盖率。RGB 变换仍照常执行，命名结果可继续将该覆盖率传给后续滤镜。
[颜色矩阵差异核查与独立 RGBA 对照](../SVG/DESIGN.md#mvg-第一百五十五阶段-颜色矩阵保留输入覆盖率)

macOS 和 iPad 模拟器各通过 57 项定向测试和 183 项 SVG 包测试。七组独立 RGBA 对照的
误差不超过 1 LSB，14 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 154 阶段一致。macOS 完整 MVG 测试仍
复现 `testInvalidOrUnsupportedContent` 中两条已有的 `use` 断言失败。

### 第一百五十六阶段 · Alpha 保持型分量传递的子区域裁剪

`feComponentTransfer` 的 Alpha 函数等价于恒等映射，且当前子区域包含已裁剪输入时，
共享 SVG 场景复用已有覆盖率。颜色矩阵和分量传递经同一段逻辑传递裁剪范围，RGB 变换
和会改变 Alpha 的函数沿用原有行为。
[分量传递差异核查与独立 RGBA 对照](../SVG/DESIGN.md#mvg-第一百五十六阶段-分量传递保留输入覆盖率)

macOS 和 iPad 模拟器各通过 58 项定向测试和 183 项 SVG 包测试。九组独立 RGBA 对照的
误差不超过 1 LSB，18 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 155 阶段一致。macOS 完整 MVG 套件
通过，0 失败，6 项外部素材测试按默认配置跳过。resvg 已按专用脚本另行验证。

### 第一百五十七阶段 · 零位移的子区域裁剪

当前子区域包含已裁剪输入时，零位移 `feOffset` 复用已有覆盖率。后续非零位移仍按原有
滤镜步骤处理。继承 `feFlood` 子区域的位移链继续使用矩形折叠。
[位移差异核查与独立几何、Alpha 对照](../SVG/DESIGN.md#mvg-第一百五十七阶段-零位移保留输入覆盖率)

macOS 和 iPad 模拟器各通过 59 项定向测试和 183 项 SVG 包测试。八组独立 RGBA 对照的
误差不超过 1 LSB，16 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 156 阶段一致。macOS 完整 MVG 套件
0 失败，6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百五十八阶段 · feMerge 的分支输入裁剪

`feMerge` 的当前可见子区域包含所有分支已知的裁剪范围时，共享 SVG 场景沿用分支覆盖率，
并记录这些范围的并集。范围未知或需要更窄裁剪的分支继续按原有规则合成。
[合并差异核查与独立几何、Alpha 对照](../SVG/DESIGN.md#mvg-第一百五十八阶段-femerge-保留各分支的输入覆盖率)

macOS 和 iPad 模拟器各通过 60 项定向测试和 183 项 SVG 包测试。七组独立 RGBA 对照的
误差不超过 1 LSB，14 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 157 阶段一致。macOS 完整 MVG 套件
0 失败，6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百五十九阶段 · feComposite 的输入覆盖率

共享 SVG 场景按 `feComposite` 算子的输入依赖确定输出范围。可证明输出已包含在当前
子区域时沿用输入覆盖率。更窄的子区域、作用范围未知的输入和可生成新 Alpha 的常数项
继续使用原有裁剪。命名结果传递已证明的裁剪范围。
[合成差异核查与独立几何、Alpha 对照](../SVG/DESIGN.md#mvg-第一百五十九阶段-fecomposite-保留输入覆盖率)

macOS 和 iPad 模拟器各通过 61 项定向测试和 183 项 SVG 包测试。十三组独立 RGBA 对照的
误差不超过 1 LSB，26 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 158 阶段一致。macOS 完整 MVG 套件
0 失败，6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十阶段 · feBlend 的输入覆盖率

`feBlend` 的可见子区域包含前景和背景各自已知的裁剪范围时，复用输入覆盖率，并记录两者
裁剪范围的并集。混合模式继续计算 RGB，命名结果传递已知的输出范围。需要更窄裁剪或
存在未证明范围的输入时，继续应用原有裁剪。
[混合差异核查与独立几何、Alpha 对照](../SVG/DESIGN.md#mvg-第一百六十阶段-feblend-保留输入覆盖率)

macOS 和 iPad 模拟器各通过 62 项定向测试和 183 项 SVG 包测试。八组独立 RGBA 对照的
误差不超过 1 LSB，16 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 159 阶段一致。macOS 完整 MVG 套件
0 失败，6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十一阶段 · feDropShadow 的输入覆盖率

零位移、零模糊的投影及全透明投影都不会超出输入的裁剪范围。`feDropShadow` 在当前子区域
完整包含已裁剪输入时沿用该范围，并继续按原规则着色和合成。可见投影的非零位移、模糊和
更窄的输出区域继续应用所需裁剪。
[投影差异核查与独立几何、Alpha 对照](../SVG/DESIGN.md#mvg-第一百六十一阶段-fedropshadow-保留输入覆盖率)

macOS 和 iPad 模拟器各通过 65 项定向测试和 183 项 SVG 包测试。八组独立 RGBA 对照的
误差不超过 1 LSB，16 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 160 阶段一致。macOS 完整 MVG 套件
0 失败，6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十二阶段 · feConvolveMatrix 的输入覆盖率

恒等卷积、保留 Alpha 的卷积和无效核透传可沿用已裁剪输入的像素覆盖率。场景构建在当前
子区域完整包含已裁剪输入时记录该范围。系统与 Metal 保留原有卷积颜色计算，对确实需要裁剪
的输出继续使用卷积的子区域。
[卷积差异核查与独立 RGBA 对照](../SVG/DESIGN.md#mvg-第一百六十二阶段-feconvolvematrix-保留输入覆盖率)

macOS 和 iPad 模拟器各通过 66 项定向测试和 183 项 SVG 包测试。八组独立 RGBA 对照的
误差不超过 1 LSB，16 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 161 阶段一致。macOS 完整 MVG 套件
174 项，0 失败，6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十三阶段 · feMorphology 腐蚀的输入覆盖率

腐蚀窗口包含中心像素，输出范围受输入覆盖率限制。共享 SVG 场景构建在当前子区域完整
包含已裁剪输入时沿用该范围。系统与 Metal 按原有窗口计算腐蚀像素，较窄的子区域和
可能扩大覆盖范围的膨胀继续应用所需裁剪。
[形态滤镜差异核查与独立 RGBA、Alpha 对照](../SVG/DESIGN.md#mvg-第一百六十三阶段-femorphology-腐蚀保留输入覆盖率)

macOS 和 iPad 模拟器各通过 69 项定向测试和 183 项 SVG 包测试。八组独立 RGBA 对照的
误差不超过 1 LSB，16 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和
HarfBuzz 均通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张
resvg 0.51.0 重绘图的匹配判定与像素统计均与第 162 阶段一致。macOS 完整 MVG 套件
175 项，0 失败，6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十四阶段 · Alpha 变换与位移图

颜色矩阵和分量传递在透明输入依旧透明时共用覆盖率判断。Metal 位移图在同一步骤读取两路
结果，地图按选定色彩空间解码，来源保持预乘并在透明边界双线性采样。局部采样把整数像素
位置与分数位移分开，避免在图块边界改变采样相位。
[SVG 滤镜设计与独立像素对照](../SVG/DESIGN.md#mvg-第一百六十四阶段-alpha-变换与位移图)

macOS 和 iPad 模拟器各通过 71 项定向测试和 183 项 SVG 包测试。22 组独立 RGBA 对照误差
不超过 1 LSB，44 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和 HarfBuzz 均
通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张 resvg 0.51.0
重绘图的匹配判定与像素统计均与第 163 阶段一致。macOS 完整 MVG 套件 177 项，0 失败，
6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十五阶段 · Alpha 滤镜的子区域交集

颜色矩阵和分量传递在透明输入依旧透明时，通过共享 SVG 场景传递已应用的输入裁剪与
交集范围。System 与 Metal 的裁剪步骤用交集覆盖率除以已应用的输入覆盖率，保留共边
像素的预乘 RGBA，并将同像素内相接的空交集清为透明。
[SVG 子区域交集与独立像素对照](../SVG/DESIGN.md#mvg-第一百六十五阶段-alpha-滤镜的子区域交集)

macOS 和 iPad 模拟器各通过 72 项定向测试和 183 项 SVG 包测试。十组独立 RGBA 对照误差
不超过 1 LSB，20 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和 HarfBuzz 均
通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张 resvg 0.51.0
重绘图的匹配判定与像素统计均与第 164 阶段一致。macOS 完整 MVG 套件 178 项，0 失败，
6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十六阶段 · 单输入滤镜的子区域交集

单分支合并、零位移和只按正系数缩放单个输入的算术合成共用 Alpha 滤镜的裁剪交集。
共享场景保留已有输入覆盖率和交集范围，系统与 Metal 复用原有的像素覆盖率裁剪步骤。
[单输入滤镜交集与独立像素对照](../SVG/DESIGN.md#mvg-第一百六十六阶段-单输入滤镜的子区域交集)

macOS 和 iPad 模拟器各通过 73 项定向测试和 183 项 SVG 包测试。十组独立 RGBA 对照误差
不超过 1 LSB，20 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和 HarfBuzz 均
通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张 resvg 0.51.0
重绘图的匹配判定与像素统计均与第 165 阶段一致。macOS 完整 MVG 套件 179 项，0 失败，
6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十七阶段 · 零位移与零半径的裁剪交集

零位移、零半径高斯模糊和零半径形态滤镜共用透传结果的裁剪交集。系统与 Metal 只应用
输入尚未包含的裁剪比例，并保留交集范围供后续命名结果使用。
[零位移与零半径的独立几何、Alpha 对照](../SVG/DESIGN.md#mvg-第一百六十七阶段-零位移与零半径的裁剪交集)

macOS 和 iPad 模拟器各通过 74 项定向测试和 183 项 SVG 包测试。十五组独立 RGBA 对照误差
不超过 1 LSB，30 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和 HarfBuzz 均
通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张 resvg 0.51.0
重绘图的匹配判定与像素统计均与第 166 阶段一致。macOS 完整 MVG 套件 180 项，0 失败，
6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十八阶段 · 投影的子区域交集

零位移且零模糊的投影和全透明投影复用共享的输入覆盖率交集。系统与 Metal 维持投影
着色及源上合成，输出只乘上交集相对已有输入裁剪仍保留的比例。
[投影子区域与独立像素对照](../SVG/DESIGN.md#mvg-第一百六十八阶段-投影的子区域交集)

macOS 和 iPad 模拟器各通过 75 项定向测试和 183 项 SVG 包测试。七组独立 RGBA 对照误差
不超过 1 LSB，14 次 Metal 局部重放与整图裁切逐字节一致。两端的 Core Text 和 HarfBuzz 均
通过 822 项 resvg 严格验收。1,679 个固定 PNG、16 个显式对照和 1,676 张 resvg 0.51.0
重绘图的匹配判定与像素统计均与第 167 阶段一致。macOS 完整 MVG 套件 181 项，0 失败，
6 项外部素材测试按默认配置跳过。resvg 已用专用脚本另行验证。

### 第一百六十九阶段 · 统一竖排列基线

`tb`、`tb-rl` 和 `vertical-rl` 共用 SVG 文字列基线。独立测试覆盖混合直立与侧转字形、
逐字旋转和下划线端点。六个用例通过既有 resvg 重绘参考和独立列坐标对照。
[竖排列基线与验收用例](../SVG/DESIGN.md#mvg-第一百六十九阶段-统一竖排列基线)

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 跑完 1,679 例。系统与 Metal 的逐例
判定一致，原有匹配无回退。每端 Core Text 剩 92 例超差，HarfBuzz 剩 94 例。全量报告按
825 例严格验收规则复核，未出现意外判定。两端的 SVG 包各通过 184 项测试。
Core Text 沿用既有的彩色 Emoji 字体回退，HarfBuzz 的套件字体全部可用。

### 第一百七十阶段 · 竖排 RTL 锚点与片段续排

从列顶开始的竖排文字块只锚定一次，后续片段改变方向时继续从上一片段的行内末端排版。
显式位置开启的新块独立锚定。上游单块 RTL 用例继续按既有重绘差异记录。
[竖排 RTL 锚点与独立对照](../SVG/DESIGN.md#mvg-第一百七十阶段-竖排-rtl-锚点与片段续排)

macOS 和 iPad 模拟器的系统与 Metal 后端均与独立坐标对照逐字节一致。两端各通过
185 项 SVG 测试。Core Text 和 HarfBuzz 的 1,679 例逐例匹配判定及像素统计均与
第 169 阶段一致，用 825 例严格验收规则复核全量结果，未出现意外判定。171 张重绘
参考图的摘要与上一阶段一致，像素阈值沿用原值。

### 第一百七十一阶段 · 文字视口单位与嵌套视口

文字位置、排版长度和路径起点使用初始视口求值 CSS 视口单位，保留各自的百分比基准。
独立几何与像素对照覆盖横排、竖排和路径文字。
[文字视口单位与验收用例](../SVG/DESIGN.md#mvg-第一百七十一阶段-文字视口单位与嵌套视口)

macOS 和 iPad 模拟器各通过 187 项 SVG 测试，系统与 Metal 的新增像素对照均逐字节一致。
Core Text 和 HarfBuzz 的 1,679 例在两端的逐例判定与像素统计均与第 170 阶段一致，
825 例严格验收规则复核通过。原 resvg 矩形用例仍记录为重绘差异，其独立坐标对照
继续通过。171 张重绘参考图的摘要与上一阶段一致，像素阈值沿用原值。

### 第一百七十二阶段 · 异心收缩径向渐变

SVG 的异心 `pad` 径向渐变保留起止圆的半径。解析中心线、透明区域和显式圆盘
对照覆盖内含及部分相交的收缩圆。
[径向渐变与独立像素对照](../SVG/DESIGN.md#mvg-第一百七十二阶段-异心收缩径向渐变)

macOS 和 iPad 模拟器通过独立渐变像素对照及各自的 187 项 SVG 测试。Core Text 和 HarfBuzz 的 1,679 例在两端
系统与 Metal 后端的逐例判定和像素统计均与第 171 阶段一致。825 例严格验收规则复核
通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百七十三阶段 · 圆形裁剪的默认参考盒

带描边的 SVG 图元在省略 `circle()` 参考盒时使用描边包围盒。裁剪几何与描边框计算
共用 SVG 参考盒映射。独立圆形对照验证裁剪边界、命中和系统、Metal 的像素。
[圆形裁剪参考盒与验收用例](../SVG/DESIGN.md#mvg-第一百七十三阶段-圆形裁剪的默认参考盒)

macOS 和 iPad 模拟器各通过 188 项 SVG 测试。新增圆形裁剪用例在系统和 Metal 后端
分别与独立对照逐字节一致。Core Text 和 HarfBuzz 的 1,679 例在两端的逐例判定和像素
统计均与第 172 阶段一致。825 例严格验收规则复核通过，171 张重绘参考图的摘要一致，
像素阈值沿用原值。

### 第一百七十四阶段 · 光照默认法线与垂直远光源

复核 16 个默认法线尺度差异。独立 Alpha 平面覆盖等比、非等比、负高度和三种光照
响应。共享 SVG 场景生成精确的垂直光向量，消除向下远光源在两个渲染后端产生的
额外镜面高光。
[默认法线与独立像素对照](../SVG/DESIGN.md#mvg-第一百七十四阶段-光照默认法线与垂直远光源)

macOS 和 iPad 模拟器各通过 8 项光照回归和 188 项 SVG 包测试。默认字体配置下，Core Text 和 HarfBuzz 的
1,679 例在系统与 Metal 后端的逐例判定和像素统计均与第 173 阶段一致，每端仍分别有
92 例和 94 例超差。825 例严格验收规则复核通过，171 张重绘参考图的摘要一致，
像素阈值沿用原值。

### 第一百七十五阶段 · 单线段圆形裁剪参考盒

SVG 场景按线段方向和线帽求描边包围盒，再生成系统和 Metal 共用的圆形裁剪路径。
独立几何对照覆盖三种线帽、虚线和零长度线段，整图及 Alpha 对照核对显式圆的结果。
[单线段描边框与验收用例](../SVG/DESIGN.md#mvg-第一百七十五阶段-圆形裁剪的单线段描边框)

macOS 和 iPad 模拟器各通过 189 项 SVG 测试及两项圆形裁剪像素对照。Core Text 和
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定和像素统计均与第 174 阶段一致。
825 例严格验收规则复核通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百七十六阶段 · 非缩放单线段圆形裁剪参考盒

单线段的非缩放线帽在视口坐标中求形状，再将描边边界投影回图元坐标。
几何与 Alpha 对照覆盖非等比缩放、斜切、镜像和零长度方端线段。
[非缩放单线段描边框与验收用例](../SVG/DESIGN.md#mvg-第一百七十六阶段-非缩放单线段的圆形裁剪)

macOS 和 iPad 模拟器各通过 190 项 SVG 测试和三项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定和像素统计均与第 175 阶段一致。
825 例严格验收规则复核通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百七十七阶段 · 非缩放圆与椭圆的圆形裁剪

圆与椭圆的描边参考盒使用视口画笔投影回图元坐标后的轴向半径，与圆形线帽共用
画笔投影计算。几何和 Alpha 对照覆盖非等比缩放、斜切和镜像。
[圆与椭圆描边框的验收用例](../SVG/DESIGN.md#mvg-第一百七十七阶段-非缩放圆与椭圆的圆形裁剪)

macOS 和 iPad 模拟器各通过 191 项 SVG 测试和四项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定和像素统计均与第 176 阶段一致。
825 例严格验收规则复核通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百七十八阶段 · 非缩放矩形的圆形裁剪

矩形和圆角矩形的描边参考盒复用视口画笔投影。独立几何和 Alpha 对照覆盖非等比
缩放、斜切与镜像。
[矩形描边框的验收用例](../SVG/DESIGN.md#mvg-第一百七十八阶段-非缩放矩形的圆形裁剪)

macOS 和 iPad 模拟器各通过 192 项 SVG 测试和五项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定和像素统计均与第 177 阶段一致。
825 例严格验收规则复核通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百七十九阶段 · 独立线段子路径的圆形裁剪

由独立开放线段组成的路径按各段的线帽和方向求描边框，再对结果取并集。几何与 Alpha
对照覆盖三种线帽、不同子路径方向和非等比变换下的非缩放描边。
[独立线段描边框的验收用例](../SVG/DESIGN.md#mvg-第一百七十九阶段-独立线段子路径的圆形裁剪)

macOS 和 iPad 模拟器各通过 193 项 SVG 测试和六项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定和像素统计均与第 178 阶段一致。
825 例严格验收规则复核通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百八十阶段 · 容器与 use 的圆形裁剪

从 `circle-shorthand-with-stroke-box.svg` 的参考盒差异扩展到容器和同文档 `<use>`。
独立对照复现了共享场景遗漏后代描边、令圆内像素变透明的问题。场景按需汇总后代的
描边盒，并沿实例坐标系传播。对照覆盖嵌套子组平移、描边与未描边图元的并集、
`fill-box` 和显式裁剪圆。系统与 Metal 后端分别验证整图 RGBA 和圆内外的 Alpha。
[容器和 use 的参考盒与验收用例](../SVG/DESIGN.md#mvg-第一百八十阶段-容器与-use-的圆形裁剪)

macOS 和 iPad 模拟器各通过 194 项 SVG 测试和 7 项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定及像素统计均与第 179 阶段
一致。两种文字后端各有 92 和 94 例原有参考图差异。825 例严格验收规则复核通过，171 张
重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百八十一阶段 · 仿射后代线段的圆形裁剪

容器与同文档 `<use>` 的圆形裁剪在目标容器坐标系内计算独立线段描边框。旋转圆端和
斜切非缩放描边分别用显式裁剪圆对照整图 RGBA 与 Alpha。场景验证嵌套引用分别使用
各自的局部参考盒。
[仿射后代线段的参考盒与验收用例](../SVG/DESIGN.md#mvg-第一百八十一阶段-仿射后代线段的圆形裁剪)

macOS 和 iPad 模拟器各通过 195 项 SVG 测试和 8 项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定、像素统计和 Alpha 样点均与
第 180 阶段一致。两种文字后端分别有 92 和 94 例原有参考差异。825 例严格验收规则复核
通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百八十二阶段 · 仿射后代圆与椭圆的圆形裁剪

容器与同文档 `<use>` 的描边参考盒直接计算圆与椭圆在容器坐标系的轴向投影，合入
相同参考系的描边画笔。独立对照覆盖旋转描边、镜像斜切下的非缩放描边和无描边的
斜切圆，并用显式裁剪圆核对几何、整图 RGBA 和圆内外 Alpha。
[仿射圆与椭圆的参考盒和验收用例](../SVG/DESIGN.md#mvg-第一百八十二阶段-仿射后代圆与椭圆的圆形裁剪)

macOS 和 iPad 模拟器各通过 196 项 SVG 测试和 9 项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定、像素统计和 Alpha 样点均与
第 181 阶段一致。两种文字后端原有参考差异分别为 92 和 94 例。825 例严格验收规则复核
通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百八十三阶段 · 仿射后代圆角矩形的圆形裁剪

容器与同文档 `<use>` 的圆形裁剪复用路径生成时解析出的圆角半径，在参考盒坐标系分别
投影内矩形、椭圆圆角和描边画笔。独立对照覆盖旋转描边、镜像斜切下的非缩放描边以及
圆角半径钳制后的填充矩形。
[仿射圆角矩形的参考盒和验收用例](../SVG/DESIGN.md#mvg-第一百八十三阶段-仿射后代圆角矩形的圆形裁剪)

macOS 和 iPad 模拟器各通过 197 项 SVG 测试和 10 项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定、像素统计和 Alpha 样点均与
第 182 阶段一致。两种文字后端原有参考差异分别为 92 和 94 例。825 例严格验收规则复核
通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百八十四阶段 · 仿射后代直角矩形的描边连接与圆形裁剪

容器与同文档 `<use>` 的圆形裁剪按直角矩形的连接样式求描边外缘，再映射到裁剪参考系。
独立对照覆盖斜角、圆角、完整尖角、超限尖角回退、裁切尖角、直边 `arcs`，以及镜像
斜切下的非缩放描边。显式裁剪圆验证几何、整图 RGBA 和圆内外的 Alpha。
[直角矩形描边连接与验收用例](../SVG/DESIGN.md#mvg-第一百八十四阶段-仿射后代直角矩形的描边连接与圆形裁剪)

旋转直角矩形使用普通圆角连接和完整尖角连接时，Metal 的原生描边在整图与局部重放中
曾产生不同的 Alpha。录制时沿用既有的描边轮廓展开，将发生轴混合的规范直角矩形转为
固定轮廓。圆角和尖角用例的局部重放平均通道差分别从 4.3103、4.3119 降至 0.0014、
0.0030，沿用已有的 0.5 阈值。两处独立覆盖率样点均与系统后端一致。

macOS 和 iPad 模拟器各通过 198 项 SVG 测试和 11 项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定、像素统计和 Alpha 样点均与
第 183 阶段一致。两种文字后端原有参考差异分别为 92 和 94 例。825 例严格验收规则复核
通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。macOS 的 MVG 默认套件共运行
316 项入口，零失败，6 项按配置跳过外部夹具，其中 resvg 已由全集脚本独立验收。

### 第一百八十五阶段 · 仿射后代折线与多边形的圆形裁剪

在裁剪参考系内按开放端帽或闭合连接计算折线、多边形的连续描边框，复用直角矩形尖角
限值计算。独立对照覆盖四种开放折线连接与端帽组合，以及镜像斜切的非缩放多边形，用
显式裁剪圆验证几何、整图 RGBA 和圆内外 Alpha。
[折线、多边形描边与验收用例](../SVG/DESIGN.md#mvg-第一百八十五阶段-仿射后代折线与多边形的圆形裁剪)

macOS 和 iPad 模拟器各通过 199 项 SVG 测试和 12 项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定、像素统计和 Alpha 样点均与
第 184 阶段一致。两种文字后端原有参考差异分别为 92 和 94 例。825 例严格验收规则复核
通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。

### 第一百八十六阶段 · 仿射后代贝塞尔路径的圆形裁剪

SVG 共享场景计算曲线描边在裁剪参考系的轴向边界，合并端帽和曲线接头的外缘。旋转
二次曲线及镜像斜切的非缩放三次曲线使用独立坐标，核对两后端各自的整图 RGBA
和圆内外 Alpha。平端二次曲线在修复前的裁剪直径为 102.56，修复后为 20.5355。
[贝塞尔描边参考盒和验收用例](../SVG/DESIGN.md#mvg-第一百八十六阶段-仿射后代贝塞尔路径的圆形裁剪)

粗描边下的 120 段共线二次曲线曾触发场景访问超限。细分判据补充曲率叉积上界后，
该用例在原访问预算内生成直径 6000.8 的裁剪圆，与直线描边的独立投影一致。

macOS 和 iPad 模拟器各通过 201 项 SVG 测试和 13 项圆形裁剪像素对照。Core Text 与
HarfBuzz 的 1,679 例在两端系统与 Metal 后端的逐例判定、像素统计和 Alpha 样点均与
第 185 阶段一致。两种文字后端原有参考差异分别为 92 和 94 例。825 例严格验收规则复核
通过，171 张重绘参考图的摘要一致，像素阈值沿用原值。macOS 的 MVG 默认套件共 318 项，
零失败，6 项因配置外部夹具而跳过，其中 resvg 通过全集脚本独立验收。

### 第一百八十七阶段 · 仿射后代贝塞尔路径的圆弧连接

系统与 Metal 的描边展开和 SVG 的裁剪参考盒共同使用 GraphicsCore 的连接轮廓。
镜像斜切用例的裁剪圆直径从 96 修正为约 30.2386，圆外样点 Alpha 从 255 降为 0。
独立对照覆盖非缩放描边、旋转缩放后的等价三次曲线和同文档 `<use>`。
[圆弧连接几何与对照](../SVG/DESIGN.md#mvg-第一百八十七阶段-仿射后代贝塞尔路径的圆弧连接)

macOS 和 iPad 模拟器各通过 202 项 SVG 测试与 14 项圆形裁剪像素对照。系统与 Metal
各自的整图 RGBA 与显式裁剪圆逐字节一致，Metal 局部重放平均通道差为 0。
Core Text 与 HarfBuzz 的 1,679 例逐例结果与第 186 阶段一致，分别保留 92 和 94 例
既有参考差异。825 例严格规则复核通过，171 张重绘参考图摘要一致，沿用原像素阈值。
macOS 的 MVG 默认套件共 319 项，6 项外部夹具测试跳过，零失败，resvg 另由全集脚本运行。

### 第一百八十八阶段 · 仿射贝塞尔路径中的独立零长度子路径

SVG 在计算容器与同文档 `<use>` 的圆形裁剪时，分开投影曲线描边和独立零长度子路径。
旋转用例中，平端、圆端和方端的裁剪直径从统一的 102.56 分别修正为 27、32 和 34。
镜像斜切的非缩放方端直径从 102 修正为 32。四组用例在两端的系统与 Metal 后端各自
与显式裁剪圆的整图 RGBA 逐字节一致，圆外样点 Alpha 从 255 降至 0。Metal 局部重放
对整图裁切的最大平均通道差为 0.0003125，出现在旋转方端用例。
[独立点的投影与对照](../SVG/DESIGN.md#mvg-第一百八十八阶段-仿射贝塞尔路径的独立零长度子路径)

macOS 与 iPad 模拟器各通过 203 项 SVG 测试和 15 项圆形裁剪像素对照。两端的系统与
Metal 后端各运行 1,679 例，Core Text 与 HarfBuzz 的逐例记录均与第 187 阶段一致，
分别保留 92 和 94 例参考差异。825 例严格规则复核通过，171 张重绘参考图摘要一致，
沿用原像素阈值。macOS MVG 默认套件 320 项，零失败，6 项外部夹具测试跳过，
其中 resvg 由全集脚本另行运行。

### 第一百八十九阶段 · 旋转方端的 Metal 局部重放

第 188 阶段旋转方端的居中窗口在 `(66,54)` 和 `(66,55)` 各有蓝色和 Alpha 相差 1 LSB。
去掉圆形裁剪仍可复现。将窗口改为 `(17,19,92,61)`，带裁剪时有 150 个像素不同，
包括方端外的额外填色。录制时对无虚线、两端均为方端且包含独立描边点的路径复用
GraphicsCoreCG 的方端轮廓，在画笔坐标中固定方向，再将整个轮廓作为一次非零填充。
这样各窗口无需从转换到局部 Float 坐标后的退化曲线推导端帽方向。

仅固定轮廓后，纵移窗口的 `(58,57)` 和 `(59,57)` 仍相差 1 LSB。对于两端为整像素、
横纵跨度均不超过一个瓦片的跨瓦片斜边，Metal 在确定瓦片归属之后先减去瓦片原点，
再计算进出边界的交点。这样交点的小数精度不受窗口内绝对坐标大小影响。
保留原有瓦片遍历、绕数和覆盖率积分规则。
[显式方端与覆盖率计算](../SVG/DESIGN.md#mvg-第一百八十九阶段-旋转方端局部重放)

macOS 与 iPad 模拟器各通过 203 项 SVG 测试和 15 项圆形裁剪对照。旋转方端的四种
重放窗口均与整图裁切逐字节一致，显式多边形及独立 Alpha 断言通过。两端分别用
Core Text 和 HarfBuzz 在系统与 Metal 后端各跑 1,679 例，13,432 条结果均与第 188
阶段一致，每组分别保留 92、94 例已知差异。825 例严格规则通过，171 张重绘参考图
摘要不变，沿用原像素阈值。macOS MVG 默认套件 320 项零失败，6 项外部夹具测试跳过，
其中 resvg 另跑全集。

### 第一百九十阶段 · Quartz 组合路径的方端覆盖率

使用原生 Core Graphics 对照复现第 189 阶段留下的两处 1 LSB 差异。旋转方端
与无交集的描边主体合并填充时，边缘蓝色和 Alpha 为 95。显式多边形和独立
面积积分都得到 96。GraphicsCoreCG 共享描边展开结果，系统后端在设备像素
不相交的条件下分开填充纯色方端。Metal 保留原来的合并轮廓与局部重放路径。
[方端面积积分与像素相交判定](../SVG/DESIGN.md#mvg-第一百九十阶段-quartz-独立方端覆盖率)

两端各通过 15 项圆形裁剪对照。系统后端在有无裁剪时的方端区域均与独立多边形
逐字节一致，两处解析样点的预乘 RGBA 均为 `[0,0,96,96]`。半透明重叠和 1/4 像素
间隙样点的 Alpha 分别为 128、96。四个窗口的 Metal 局部重放与整图裁切仍逐字节一致。

macOS 与 iPad 模拟器各通过 203 项 SVG 测试。两端各用 Core Text 和 HarfBuzz
在系统与 Metal 后端分别跑 1,679 例，13,432 条记录与第 189 阶段逐项一致。
每组复核 825 例严格规则，171 张重绘参考图摘要未变，未调整像素阈值。
macOS GraphicsCore 44 项通过，MVG 默认套件 320 项零失败，6 项外部夹具测试跳过，
其中 resvg 已单独跑全集。

### 第一百九十一阶段 · 直线路径与等价图元的裁剪一致性

从固定参考差异中的 `circle-shorthand-with-stroke-box.svg` 进一步检查不同路径表示。
原用例的矩形已有显式圆对照。本轮独立构造的直线路径在场景阶段使用保守描边范围，
旋转方端折线的裁剪直径为 104，改用轮廓投影后为 42.8。直接裁剪路径时直径从 64
修正为 34，双子路径从 24 修正为 22。
[局部与祖先参考盒的投影规则](../SVG/DESIGN.md#mvg-第一百九十一阶段-直线路径的圆形裁剪参考盒)

系统与 Metal 后端分别核对直接裁剪和五组同文档 `use` 实例，覆盖斜角、圆角、
方端斜接、裁切斜接及镜像斜切的非缩放闭合轮廓。整图 RGBA 在各后端内与显式圆
对照逐字节一致，五组实例的圆外样点 Alpha 从 255 修正为 0，圆内仍为 255。
Metal 局部重放与整图裁切的最大平均通道差为 0.00265625，与等价折线相同。

macOS 和 iPad 模拟器各通过 204 项 SVG 测试与 15 项圆形裁剪对照。两端的 Core Text
和 HarfBuzz 配置分别在系统与 Metal 后端各跑 1,679 例，13,432 条记录与第 190 阶段
逐项一致。每组 825 例严格规则通过，171 张重绘参考图摘要和像素阈值不变。macOS
MVG 默认套件 320 项零失败，6 项外部夹具测试跳过，其中 resvg 已另跑全集。

### 第一百九十二阶段 · 旋转直线描边的覆盖率舍入

旋转折线与等价直线路径在局部原点变化时，边缘覆盖率的浮点尾差会跨过 8 位输出的
半整数。斜角连接的居中窗口有 15 个像素的蓝色和 Alpha 相差 1，四个窗口累计 55 次。
在直线两侧按三角形面积独立计算，42.5 与 212.5 应分别取偶到 42 和 212。
[独立几何与局部重放检查](../SVG/DESIGN.md#mvg-第一百九十二阶段-旋转折线与等价路径的逐像素重放)

录制时保留由描边展开成填充的标记，覆盖裁切斜接。普通精度下，只有两个局部基向量
都投影到屏幕双轴的纯色直线描边才启用专用颜色命令，单轴斜切仍走原路径。
绘制标签的第 10 位不参与路径、裁剪、场景和信息
计数。细光栅阶段按字节值的 8.8 定点精度识别半整数，仅对命中的覆盖率显式取偶后
再混合。其他覆盖率沿用原浮点值。普通填充、曲线路径、渐变与宽色域输出不启用此规则。

macOS 与 iPad 模拟器各通过 204 项 SVG 测试和 15 项圆形裁剪对照。每端五组轮廓、
三种表示、四个窗口共 60 次 Metal 局部重放与整图裁切的 RGBA 总差均为零。
两端 Core Text 和 HarfBuzz 各跑 1,679 例，系统与 Metal 共 13,432 条结果与第 191
阶段逐项一致。每组 825 例严格规则通过，171 张重绘参考图摘要及阈值不变。
macOS 默认 MVG 套件 320 项，零失败，6 项外部夹具测试跳过，resvg 另跑全集。

### 第一百九十三阶段 · 无描边图元的仿射投影与圆形裁剪

从固定图的圆形裁剪差异扩展出两组独立几何对照。问题在 SVG 场景构建中，
系统和 Metal 接收到同一个错误的裁剪圆。旋转三角形的圆从 (64,45)、半径 24
修正为 (64,36)、半径 16，像素 (46,36) 的 Alpha 从 255 变为 0。斜切二次曲线的
圆心从 (70,40) 移至 (60,40)，半径保持 10，像素 (54,36) 和 (72,36) 的 Alpha
从 0、255 变为 255、0。[投影与极值计算](../SVG/DESIGN.md#mvg-第一百九十三阶段-无描边路径的祖先圆形裁剪)

在两个后端内，简写与显式圆的整图 RGBA 分别逐字节一致。另测 Metal 居中 64×50
窗口相对自身整图裁切的平均通道差，曲线为零，三角形为 0.00046875，显式圆和
简写结果相同。该局部重放差异仍待定位，第 192 阶段的取偶规则仅用于描边。

macOS 与 iPad 模拟器各通过 205 项 SVG 测试和 16 项裁剪对照。系统与 Metal
各跑 1,679 例，Core Text 仍有 92 例固定图差异，HarfBuzz 仍有 94 例。四组共
13,432 条记录与第 192 阶段逐项一致，每组 825 例严格规则通过，171 张重绘参考图
摘要与像素阈值不变。macOS 默认 MVG 套件 321 项，零失败，6 项外部夹具测试
跳过，resvg 已另跑全集。

### 第一百九十四阶段 · 旋转直线填充的局部重放

第 193 阶段的三角形在 (32,25) 原点的窗口内有 3 个像素与整图裁切不同，
在 (17,19) 原点下另有 5 个。两组蓝色和 Alpha 均相差 1，且偏差方向相反。
显式圆也能复现。独立面积计算表明，局部和整图都可能在半整数处向上舍入，
因此除比较两份输出，还要核对理论 RGBA。
[三角形覆盖率与样点](../SVG/DESIGN.md#mvg-第一百九十四阶段-旋转三角形的独立覆盖率对照)

第 192 阶段的覆盖率取偶规则扩展到顶点落在整数像素网格上的纯色直线填充。
两个基向量均投影到屏幕双轴、路径仅含移动、直线和闭合命令且使用普通精度时，
检查已变换到设备空间的填充顶点。整数窗口平移保持网格对齐。任一顶点含分数时
保留原覆盖率，避免对字形轮廓等亚像素几何中接近半整数的覆盖率提前取偶。
保留展开描边标志和原描边规则。曲线路径、单轴斜切、渐变、图片与宽色域不变。

macOS 和 iPad 模拟器的九个独立样点全部通过。每端两种几何、两种裁剪表示、
四个窗口共 16 次局部重放与整图裁切的 RGBA 总差为零。两端各通过 205 项 SVG
测试和 16 项裁剪对照。macOS 默认 MVG 套件 321 项零失败，6 项外部夹具测试跳过，
其中 resvg 另跑全集。两端 Core Text 与 HarfBuzz 的系统和 Metal 双后端共 13,432
条结果与第 193 阶段逐项一致，每组 825 例严格规则通过，171 张重绘参考图摘要
与像素阈值不变。

### 第一百九十五阶段 · 仿射填充参考盒与嵌套圆形裁剪

沿着固定图的圆形裁剪差异检查显式填充参考盒。两端共用的场景构建器过去将
旋转三角形的空角计入祖先参考盒，裁剪直径从应有的 32 扩大到 48。斜切曲线
的裁剪圆心也从 (60,40) 偏到 (70,40)。现按祖先分别投影几何或描边。
[嵌套参考盒和独立几何计算](../SVG/DESIGN.md#mvg-第一百九十五阶段-仿射后代的填充参考盒)

对宽 8 的圆角描边和同色填充，系统与 Metal 各自比较显式圆与填充参考盒的
整图 RGBA。三角形 (46,36) 的 Alpha 从 255 修正为 0，曲线 (54,36)、(72,36)
分别从 0、255 修正为 255、0。两端各新增 16 次 Metal 局部重放，均与自身整图
裁切逐字节一致。保留原无描边测试及其九个独立面积样点。

macOS 与 iPad 模拟器各通过 206 项 SVG 测试及 17 项裁剪对照。macOS 默认 MVG
套件 322 项零失败，6 项外部夹具测试跳过，resvg 已单独跑全集。两端 Core Text
与 HarfBuzz 在系统和 Metal 各跑 1,679 例，13,432 条记录与第 194 阶段逐项一致。
每组 825 例严格规则通过，171 张重绘参考图摘要和像素阈值不变。

### 第一百九十六阶段 · 对象包围盒裁剪的投影和命中

从固定图中的裁剪变换差异扩展出两例具有显式坐标的对照。将旋转三角形上半框
与斜切曲线左半框的单位矩形分别换算成用户空间矩形。此前局部包围盒的空角
将下边界由 36 推到 45，右边界由 60 推到 70。两后端的 (64,39) 和 (64,36)
分别误显为不透明蓝色，命中测试也选中了裁剪外的图元。
[对象包围盒投影与样点](../SVG/DESIGN.md#mvg-第一百九十六阶段-仿射后代的对象包围盒裁剪)

复用填充投影后，目标样点 RGBA 均为全零，内部样点仍为不透明蓝色。两端系统与
Metal 分别与显式矩形整图逐字节一致，每端 8 次 Metal 局部重放相对整图裁切的
RGBA 总差为零。命中测试还覆盖外层描边圆形裁剪和父级平移。

以第 195 阶段提交加本轮代码和测试隔离验证，排除并行的字体与模块迁移。
macOS 与 iPad 模拟器各通过 207 项 SVG 测试及 18 项裁剪对照。macOS 默认 MVG
套件 323 项零失败，6 项外部夹具测试跳过。单独运行 resvg 全集，两端 Core Text
与 HarfBuzz 在系统与 Metal 各跑 1,679 例，13,432 条记录与第 195 阶段逐项一致，
每组 825 例严格规则通过，171 张重绘参考图摘要和像素阈值不变。

### 第一百九十七阶段 · 对象包围盒蒙版区域与内容映射

从固定图的蒙版差异扩展出独立几何对照。旋转三角形上半框的底边应在 y=36，
斜切曲线左半框的右边应在 x=60。变换局部外接矩形会把它们分别推到 45 和 70。
分别测试默认对象单位区域配用户空间内容，以及用户空间区域配对象单位内容。
两种设置在修复前都把 (64,39) 或 (64,36) 误画为不透明蓝色。
[蒙版投影与描边裁剪](../SVG/DESIGN.md#mvg-第一百九十七阶段-仿射后代的对象包围盒蒙版)

修复后与用户空间显式矩形分别比较系统和 Metal 的整图 RGBA。外部样点应为
全零，内部 (64,33) 或 (56,36) 应为不透明蓝色。两个图形、三种表示各检查两个
不同原点的 Metal 重放窗口，要求与整图裁切逐字节一致。

基于第 196 阶段提交隔离验证，未混入并行字体迁移。macOS 与 iPad 模拟器各通过
208 项 SVG 测试及 19 项裁剪与蒙版对照，每端新增的 12 次 Metal 局部重放差值为零。
macOS 默认 MVG 套件 324 项零失败，6 项外部夹具测试跳过。单独运行 resvg 全集，
两端 Core Text 与 HarfBuzz 在系统与 Metal 各跑 1,679 例，13,432 条记录与第 196
阶段逐项一致，每组 825 例严格规则通过，171 张重绘参考图摘要和像素阈值不变。
每个后端仍有 92 例 Core Text 和 94 例 HarfBuzz 固定图差异。Core Text 环境与
基线一样缺少 NotoColorEmoji.ttf。

### 第一百九十八阶段 · 仿射变换下的对象包围盒滤镜

沿用裁剪与蒙版的旋转三角形和斜切二次曲线，分别给默认对象单位滤镜设置
半框区域，或给用户空间全画布滤镜内的 `feFlood` 设置对象单位半框子区域。
[滤镜区域与原语映射](../SVG/DESIGN.md#mvg-第一百九十八阶段-仿射后代的滤镜区域与原语单位)

独立对照只绘制蓝色矩形，三角形对应 [40,88]×[20,36]，曲线对应 [40,60]×[30,50]。
修复前两种单位设置在两个后端都将 (64,39) 或 (64,36) 误画为不透明蓝色。
逐后端要求整图 RGBA 与对应矩形完全一致，外部样点透明，内部样点 (64,33)
或 (56,36) 不透明。每种绘制另取两个 Metal 局部窗口与整图裁切逐字节比较。

以第 197 阶段提交和本轮改动隔离验证。macOS 与 iPad 模拟器各通过 209 项 SVG
测试和 20 项裁剪、蒙版及滤镜对照，新增的 12 次 Metal 局部重放在每端均无差异。
macOS 默认 MVG 套件 325 项零失败，6 项外部夹具测试跳过。另跑 resvg 全集，
每端 Core Text 和 HarfBuzz 在系统与 Metal 各测 1,679 例。13,432 条记录与第 197
阶段逐项一致，每组 825 例严格规则通过，171 张重绘参考图摘要与像素阈值不变。
每后端固定图差异仍为 Core Text 92 例、HarfBuzz 94 例。Core Text 环境仍缺
NotoColorEmoji.ttf。此次越界填色由新增的独立矩形对照检出。

### 第一百九十九阶段 · 圆弧投影与上下文图案相位

[上下文画刷几何](../SVG/DESIGN.md#mvg-第一百九十九阶段-仿射圆弧与-use-上下文画刷)
对半径 4 的圆应用矩阵 `matrix(5 12 -12 5 64 64)`，宿主范围应是两轴 [12,116]。
修复前的近似轮廓让宽高增至 104.02713，起点提前约 0.01356 像素。即使圆本身
不着色，内部矩形使用 `context-fill` 时也会出现错误的条纹覆盖率。

独立对照从透明的 128×128 RGBA 缓冲开始，在 [16,112) 的正方形内按投影范围
生成蓝色条纹。旋转圆和镜像椭圆的起点为 12，周期为 26。斜切圆角矩形的内矩形
半宽高为 4 和 2，两轴各增加 68，投影半径为 120，起点为 −56，周期为 60。
每个周期仅前半段写入不透明蓝色。三种图形分别逐字节核对系统和 Metal 的整图，
再将每种图形两个不同原点的 Metal 局部重放窗口与整图裁切比较。原 resvg 用例没有圆弧，
固定图差异与新增的条纹误差分别统计。

以 `62968016` 加本轮改动隔离验证。macOS 和 iPad 模拟器各通过 210 项 SVG 测试
和 21 项专项对照，条纹整图和两个局部窗口误差为零。macOS 默认 MVG 套件 326 项
零失败，6 项外部夹具测试跳过。单独运行 resvg 全集，每端 Core Text 和 HarfBuzz
在系统和 Metal 各跑 1,679 例，13,432 条判定与第 198 阶段一致，各组 825 例严格
规则通过。171 张重绘参考图摘要和阈值未变。每后端 Core Text 仍有 92 例固定图
差异，HarfBuzz 94 例。Core Text 环境仍缺 NotoColorEmoji.ttf。

第 198 阶段的隔离基线早于字体迁移。与其比较，仅 7 个 HarfBuzz 文字用例的
误差数值变化。另在未应用本轮修复的 `62968016` 上复测全部 356 个文字用例，
两端两套文字引擎和两个绘制后端共 2,848 条记录均与修复版逐项一致。

### 第二百阶段 · SVG 图形的填充框变换原点

从 `structure/transform-origin/on-shape.svg` 的视口原点对照扩展到偏离视口中心
的图形。修复前指定 `fill-box` 或 `content-box` 会跳过原点计算。两个后端都未
通过独立矩形对照，显式视口坐标对照通过。修复位于[共享场景的局部变换](../SVG/DESIGN.md#mvg-第二百阶段-图形的填充参考盒与变换原点)。

在 128×96 画布中，将左上角 (40,24)、宽高 32×24 的矩形绕 (56,36) 放大两倍。
直接向透明 RGBA 缓冲的 [24,88)×[12,60) 写入不透明蓝色。分别测试表现属性的
填充框中心、内联 CSS 内容框的百分比和显式视口原点。系统、Metal 整图均须与
独立缓冲逐字节一致，每种设置另核对两个 Metal 局部窗口与整图裁切。

在 `9f900164` 加本轮改动的隔离副本上，macOS 和 iPad 模拟器各通过 211 项 SVG
测试及 22 项专项对照。三种原点设置的整图和每端 6 次局部重放均无差异。macOS
默认 MVG 套件共 327 项，零失败，6 项外部夹具测试跳过。单独运行 resvg 全集，
两端 Core Text 和 HarfBuzz 在系统与 Metal 各测 1,679 例，13,432 条记录与第 199
阶段逐项一致。各组 825 例严格规则通过，171 张重绘参考图摘要及像素阈值不变。
每后端固定图差异仍为 Core Text 92 例、HarfBuzz 94 例。Core Text 环境与基线
一样缺少 NotoColorEmoji.ttf。填充参考盒问题由新增对照检出。

### 第二百零一阶段 · 图片填充框原点与实际着色范围

`structure/transform-origin/on-image.svg` 的图片中心与视口中心重合。独立对照将
正方形资源放入偏心的 32×16 目标框，按[图片布局框](../SVG/DESIGN.md#mvg-第二百零一阶段-图片的填充参考盒与变换原点)
中心 (56,32) 放大两倍。修复前，两个后端在位图 `meet`、位图 `slice` 和嵌入
SVG 三种设置下均偏离独立像素对照。

在透明的 128×96 RGBA 缓冲中，左上对齐的 `meet` 只给 [24,56)×[16,48)
写入不透明红色，居中裁切的 `slice` 填满 [24,88)×[16,48)。逐字节比较系统和
Metal 整图，每种设置再取两个不同原点的 Metal 局部窗口与整图裁切比较。

以 `aead5df0` 加本阶段改动隔离验证。macOS 和 iPad 模拟器各通过 213 项 SVG
测试，三组独立 RGBA 对照与各端六次 Metal 局部重放均零差异。macOS 默认 MVG
套件共 328 项，6 项依赖外部夹具或专用入口而跳过，零失败。iPad 模拟器另通过
23 项专项测试。单独运行 resvg 全集，两端 Core Text 与 HarfBuzz 的系统和 Metal
后端各跑 1,679 例，13,432 条结果与第 200 阶段逐项一致，每组 825 例严格检查
通过，171 张重绘参考图摘要不变。每后端与固定 PNG 的差异仍为 Core Text 92 例、
HarfBuzz 94 例。Core Text 环境与基线一样缺少 NotoColorEmoji.ttf。

### 第二百零二阶段 · 描边参考盒与实例变换原点

固定图 `masking/clipPath/circle-shorthand-with-stroke-box.svg` 检查圆形裁剪，
没有覆盖图元自身的变换原点。独立对照使用水平路径 M40 32H60、线宽 4、
两倍缩放，省略原点。修复前系统与 Metal 的三组整图均偏离预期。
[描边框原点](../SVG/DESIGN.md#mvg-第二百零二阶段-图元的描边参考盒与变换原点)
修复后，手算不透明红色像素范围如下，其余像素为透明黑。

| 画笔 | x | y |
| --- | --- | --- |
| 方端 | [38,86) | [30,38) |
| 非缩放方端 | [39,83) | [31,35) |
| 平端 | [40,80) | [30,38) |

另给图片声明宽 8 的描边和 `border-box`，验证布局框不外扩。四组整图逐字节
对照 RGBA，Metal 各从 (13,8) 和 (43,33) 局部重放，检查跨边界的 Alpha。

在 `1fe7b23a` 加本阶段改动的隔离副本中，macOS 与 iPad 模拟器各通过 214 项
SVG 测试，四组整图对照与每端八次局部重放均零差异。macOS MVG 默认套件 329 项
零失败，6 项外部夹具或专用入口测试跳过。iPad 模拟器 24 项专项测试通过。
独立运行 resvg，系统和 Metal 在两端、两种字体配置下各跑 1,679 例，13,432 条
记录与第 201 阶段逐项一致，每组 825 例严格检查通过，171 张重绘参考图摘要不变。
固定图差异每后端仍为 Core Text 92 例、HarfBuzz 94 例，Core Text 仍缺 NotoColorEmoji.ttf。

### 第二百零三阶段 · 容器和文字的变换原点

[局部测量](../SVG/DESIGN.md#mvg-第二百零三阶段-容器与文字自身的变换参考盒)
使用两个分离的矩形验证。填充并集的外框为 [32,64)×[24,40)，绕中心 (48,32)
放大两倍，只有 [16,32) 与 [64,80) 两列在 y∈[16,48) 内为不透明红色。
第二组将上一阶段的非缩放方端变换移至父组，仍应覆盖 [39,83)×[31,35)。
两组均逐字节检查透明间隙、Alpha 和颜色。

文字对照把 AB 居中于 x=48，横向放大两倍，用显式矩阵 (2,0,0,1,-48,0)
作为各后端的独立定位对照，不用字形墨迹中心估计字宽。额外验证首个内联片段
线宽 4 时，x=20 的文字起点对应描边框左边界 x=18。修复前两组容器及居中文字
在系统和 Metal 后端均与对照不符，链接内矩形的左上角为 (40,20)，应为 (12,7)。

以 `c5ab1aab` 加本阶段改动隔离验证。macOS 与 iPad 模拟器各通过 217 项 SVG 测试。
容器整图与手算 RGBA 一致，文字在各自后端与显式矩阵逐字节相同。文字跨后端
整图平均差约 0.0282，与显式矩阵相同。新增 Metal 局部重放与整图裁切差值为零。
macOS MVG 默认套件 330 项零失败，6 项外部夹具或专用入口测试跳过，iPad 模拟器
另通过 25 项专项对照。独立 resvg 全集按平台、字体配置和后端各跑 1,679 例，
13,432 条记录与第 202 阶段逐项一致，每组 825 例严格检查通过，171 张重绘参考图
摘要不变。每后端固定图差异仍为 Core Text 92 例、HarfBuzz 94 例。Core Text
环境与基线一样缺少 NotoColorEmoji.ttf。

### 第二百零四阶段 · 内联描边回退与文字变换原点

`text/tspan/transform.svg` 要求忽略片段自身的斜切。
[内联文字参考盒](../SVG/DESIGN.md#mvg-第二百零四阶段-内联文字与父级参考盒)
对照还在嵌套片段加入 CSS 零缩放，验证选区、后续字符和链接不受片段变换影响。

父级从 x=40 开始横向放大两倍。首段描边宽 8，有效画笔的左边界为 36，
矩阵平移量为 −36，首字单元从 x=44 开始。缺失目标无备用色时应取 −40，
首字从 x=40 开始。修复前该分支在两个后端都多平移了 4 个单位，后续字符
也偏移 4，x=41 漏命中。独立对照移除片段变换和 URL，用显式矩阵与无描边
或红色描边生成控制图，在每个后端逐字节比较 RGBA。两后端原本会一起偏移，
只比较系统和 Metal 之间的误差无法检出该问题。

在 `6c2a6406` 加本阶段改动的隔离副本中，macOS 与 iPad 模拟器各通过 218 项
SVG 测试。三组 RGBA 均与各自后端的显式矩阵对照一致，Metal 局部重放差值为零。
macOS 默认 MVG 套件 331 项零失败，6 项外部夹具或专用入口测试跳过。iPad 模拟器
另通过 26 项专项对照。单独运行 resvg 全集，两端 Core Text 与 HarfBuzz 的系统
和 Metal 后端各跑 1,679 例，13,432 条结果与第 203 阶段逐项一致。每组 825 例
严格检查通过，171 张重绘参考图摘要不变。固定图差异每后端仍为 Core Text 92 例、
HarfBuzz 94 例，Core Text 环境仍缺 NotoColorEmoji.ttf。

### 第二百零五阶段 · 无画刷的本地描边引用

从负半径、渐变变换和图案类固定图差异出发，独立核查
[描边参考盒](../SVG/DESIGN.md#mvg-第二百零五阶段-描边画刷可用性与参考盒)。
构造位于 (40,24) 的 16×16 红色矩形，按描边框左上角放大两倍。手算整图对照
在无画笔时仅把 [40,72)×[24,56) 写为不透明红色。有宽 8 的红色画笔时改为
[36,84)×[20,68)，其余字节一律为零。

修复前，空色标、不可逆渐变变换、负焦半径、零宽图块四种设置的图元在系统与
Metal 后端均偏离手算结果。回归另用继承色标和图案备用红色验证正常画笔，
图案两例将缩放放在父组上，覆盖后代描边测量。文字选区另测空模板循环、
负半径、空图案、图案备用色、全透明色标和零半径。

以 `0132fe72` 加本阶段改动隔离验证。macOS 与 iPad 模拟器各通过 219 项 SVG
测试，六组整图 RGBA 与手算结果一致，Metal 局部重放与整图裁切差值为零。
macOS 默认 MVG 套件 332 项零失败，6 项依赖外部夹具或专用入口而跳过。
iPad 模拟器另通过 27 项专项测试。单独运行 resvg 全集，两端 Core Text 与
HarfBuzz 的系统和 Metal 后端各跑 1,679 例，13,432 条结果与第 204 阶段逐项一致。
每组 825 例严格检查通过，171 张重绘参考图摘要不变。每后端固定图差异仍为
Core Text 92 例、HarfBuzz 94 例，Core Text 环境仍缺 NotoColorEmoji.ttf。

### 第二百零六阶段 · use 上下文画刷与描边原点

从 `painting/context/with-pattern-objectBoundingBox-in-use.svg` 的固定图差异出发，
独立核查[上下文描边](../SVG/DESIGN.md#mvg-第二百零六阶段-use-上下文描边与变换参考盒)。
以红色 16×16 矩形为引用目标，位置 (40,24)，宽 8 的描边取宿主通道。缩放两倍
分别放在图元和宿主上。存在红色画笔时手算整图仅 [36,84)×[20,68) 不透明红色；
没有画笔时仅 [40,72)×[24,56) 不透明红色，其他字节均为零。

旧实现的纯色描边、填色转描边、渐变和对象框图案在两个后端都偏离手算 RGBA。
另用无描边与空渐变检查回退。嵌套实例的文字对照在旧实现上从 x=40 开始，
比预期提前 4 个单位，链接错误覆盖 x=43。

在 `ff9fbd3b` 加本阶段改动的隔离副本中，macOS 与 iPad 模拟器各通过 220 项 SVG
测试，六组整图 RGBA 与手算结果一致，Metal 局部重放与整图裁切差值为零。
macOS 默认 MVG 套件 333 项零失败，6 项依赖外部夹具或专用入口而跳过。
iPad 模拟器另通过 28 项专项测试。单独运行 resvg 全集，两端 Core Text 和
HarfBuzz 的系统与 Metal 后端各跑 1,679 例，13,432 条结果与第 205 阶段逐项一致。
每组 825 例严格检查通过，171 张重绘参考图摘要不变。上述对象框图案用例仍与
固定 PNG 不同，独立等价图对照通过。每后端固定图差异仍为 Core Text 92 例、
HarfBuzz 94 例，Core Text 环境仍缺 NotoColorEmoji.ttf。

### 第二百零七阶段 · 水平线上下文画刷的描边参考盒

复核固定图差异时，`painting/context/with-pattern-objectBoundingBox-in-use.svg`
的等价像素对照仍通过。另构造[宿主填充框有面积、接收线段高度为零](../SVG/DESIGN.md#mvg-第二百零七阶段-退化线段与宿主画刷)
的嵌套实例，外层填色经内层描边转发。对象框渐变和图案各检查外层与内层
`stroke-box` 两倍缩放。原先两个后端彼此一致，但在四组场景中都未通过手算整图。

`testContextStrokeLineOrigin` 在 128×96 透明画布上逐字节核对不透明红色矩形
[40,72) × [28,44)，同时比较 Metal 局部重放与整图裁切。SVG 场景测试另对
路径自身缩放后的图案矩阵做数值断言，避免纯色平铺掩盖图案原点或比例偏差。

以 `5b441c91` 加本阶段代码和测试独立验证，排除并行的 Metal 提交统计改动。
macOS 与 iPad 模拟器各通过 221 项 SVG 测试，四组手算 RGBA 和局部重放差值均为零。
iPad 模拟器通过 29 项专项。macOS 默认 MVG 共 334 项，零失败，跳过 6 项，
其中 3 项 tiger 另行通过，resvg 单独运行，Paris 与 Noto Serif CJK 可变字体未提供。

两端各跑 Core Text 和 HarfBuzz，系统与 Metal 每后端各 1,679 例。13,432 条记录与
第 206 阶段逐项一致，每组 825 个严格用例通过，171 张重绘图摘要不变。每后端
Core Text 保留 92 个差异、HarfBuzz 保留 94 个差异，其中滤镜均占 53 个。
Core Text 环境缺少 NotoColorEmoji.ttf。未调整参考图和阈值。

### 第二百零八阶段 · 隐藏描边与祖先圆形裁剪

从 `masking/clipPath/circle-shorthand-with-stroke-box.svg` 的既有固定图差异出发，
联合核查 `painting/visibility/bbox-impact-1.svg` 和 `bbox-impact-2.svg`。
新增[隐藏图元与祖先描边裁剪框](../SVG/DESIGN.md#mvg-第二百零八阶段-隐藏图元与祖先描边裁剪框)
对照。原先场景构建在可见性检查处跳过隐藏图元的描边，两种隐藏方式均造成角部
点击丢失，Quartz 和 Metal 共四条整图 RGBA 断言失败。

`testHiddenStrokeClipBox` 将 20×20 的矩形实例放大两倍，继承宿主蓝色画笔，
保持线宽 24。描边框为 [8,72] × [8,72]，内切圆半径 32，大于红色正方形
半对角线 20√2。故 80×80 画布中仅 [20,60) × [20,60) 应为不透明红色，
其余像素四通道均为零。手算期望值独立于两个后端的裁剪和抗锯齿实现。

隔离验证基于 `3e391919` 和本阶段改动。macOS、iPad 模拟器各通过 222 项 SVG 测试，
两端两种可见性下系统和 Metal 整图与手算 RGBA 一致，Metal 局部重放误差为零。
iPad 模拟器通过 30 项专项。macOS 默认 MVG 335 项零失败，跳过 3 项，其中 resvg
单独执行，Paris 和 Noto Serif CJK 可变字体夹具未提供。

两端 Core Text 和 HarfBuzz 各运行 1,679 个 resvg 用例，系统和 Metal 合计 13,432 条
结果与第 207 阶段逐条一致。每组 825 个严格用例通过，171 张重绘图摘要不变。
两例 bbox-impact 匹配，stroke-box 简写仍与固定图不同，显式圆形对照通过。
每后端固定图差异仍为 Core Text 92 例、HarfBuzz 94 例，Core Text 环境缺少
NotoColorEmoji.ttf。未更改参考图或比较阈值。

### 第二百零九阶段 · 文字描边与圆形裁剪

复核 `masking/clipPath/circle-shorthand-with-stroke-box.svg` 时，补测
[内联文字描边框](../SVG/DESIGN.md#mvg-第二百零九阶段-文字与祖先圆形裁剪的描边框)。
原实现只在变换原点测量中计入文字描边。旧版中文字自身与父组的裁剪圆
直径都少了线宽 12，隐藏文字对照还出现两次角部命中丢失及四条 RGBA 断言失败。

`ComparisonTests.testTextStrokeClipBox` 在 (40,40) 放置字号 8 的 H，
内联描边宽 80，分别设置 `hidden` 和 `collapse`。文字单元包含基线起点，
其描边框足以让裁剪圆覆盖整个红色正方形。与第 208 阶段共用手算的
80×80 整图，只有 [20,60) × [20,60) 为不透明红色。点 (21,21) 应命中
可见矩形，隐藏文字不留下蓝色像素或无障碍标签。

基于 `4a759373` 和本阶段改动隔离验证。macOS 和 iPad 模拟器各通过 223 项 SVG
测试。两端 Quartz 和 Metal 整图与手算 RGBA 逐字节相同，Metal 局部重放差值为零。
iPad 模拟器通过 31 项专项。macOS 默认 MVG 338 项零失败，跳过 3 项，其中 resvg
独立执行，未提供 Paris 和 Noto Serif CJK 可变字体夹具。

两端 Core Text 和 HarfBuzz 各执行 1,679 例，系统与 Metal 的 13,432 条结果和
第 208 阶段逐项一致。每组 825 个严格用例通过，171 张重绘图摘要不变。
每后端 Core Text 保留 92 个差异、HarfBuzz 保留 94 个差异，原有描边框简写的
显式圆形对照通过。Core Text 环境缺少 NotoColorEmoji.ttf。参考图与阈值未变。

### 第二百一十阶段 · 仿射文字片段与祖先裁剪

继续核查 `masking/clipPath/circle-shorthand-with-stroke-box.svg` 的相关场景。
[多段文字参考盒](../SVG/DESIGN.md#mvg-第二百一十阶段-仿射变换下的多段文字参考盒)
独立对照中，两个隐藏 H 的基线起点分别取 (0,0) 与 (40,40) 或 (24,32)。
斜切矩阵的第一行是 (1,−1)，旋转矩阵的第一行是 (0.8,−0.6)，两者均将
两点映射至相同横坐标，再平移 (40,20)。原先斜切使裁剪直径从 40 增至 60，
圆外像素 (40,18) 的 Alpha 从预期的 0 变成 255，旋转也产生多余覆盖。

`testAffineTextClipBox` 对旋转和斜切各检查 `fill-box`、`stroke-box`。
参考图只画红色矩形和显式圆形裁剪，不依赖文字或参考盒求解。系统、Metal
各自比较整图 RGBA，另核对 (40,18) 和 (40,22) 的 Alpha 分别为 0 和 255。
场景测试独立检查圆的范围、矩形命中以及实例缩放后的无障碍范围。

基于 `0e8da96d` 和本阶段改动隔离验证，macOS 与 iPad 模拟器各通过 224 项 SVG 测试。
四组图像各自与同后端显式圆形 RGBA 逐字节一致，Metal 局部重放差值为零。
两后端间整图平均差为 0.377109375，与显式圆形相同。iPad 模拟器通过 32 项专项。
macOS 默认 MVG 341 项零失败，跳过 3 项，其中 resvg 独立运行，未提供 Paris 与
Noto Serif CJK 可变字体夹具。

两端 Core Text 和 HarfBuzz 各执行 1,679 例，系统与 Metal 的 13,432 条结果
与第 209 阶段逐项一致，每组 825 个严格用例通过，171 张重绘图摘要不变。
每后端仍有 Core Text 92 例、HarfBuzz 94 例差异。描边框简写的固定图差异仍在，
显式几何对照通过。Core Text 环境缺少 NotoColorEmoji.ttf。未改参考图及阈值。

### 第二百一十一阶段 · 单段文字的仿射投影

[文字单元参考盒](../SVG/DESIGN.md#mvg-第二百一十一阶段-单段文字的仿射投影)
对相对定位的同段字符逐单元投影，避免用排版片段的空角扩大祖先裁剪和移动
`<use>` 缩放原点。以 `ec5f769a` 隔离复现，斜切填充框的裁剪圆直径为 60，
显式几何期望为 40，Quartz 与 Metal 在 (40,18) 的 Alpha 均为 255，期望为 0。

修复后旋转和斜切分别覆盖填充框与描边框。整图 RGBA 与各后端显式圆形
逐字节一致，圆外和圆内 Alpha 分别为 0 和 255。macOS 上两后端整图平均差
为 0.377109375，与显式圆形相同，Metal 局部重放差值为零。

macOS 和 iPad 模拟器各通过 225 项 SVG 测试，模拟器另通过 33 项像素专项。
macOS 默认 MVG 共 342 项，零失败、3 项跳过。resvg 已单独运行，另缺 Paris
和 Noto Serif CJK 可变字体夹具。两端 Core Text、HarfBuzz 每组 1,679 例，
系统与 Metal 合计 13,432 条结果与第 210 阶段逐项一致，各组 825 个严格用例
通过，171 张重绘图摘要不变。每后端仍有 Core Text 92 例、HarfBuzz 94 例
固定图差异，Core Text 环境缺少 NotoColorEmoji.ttf。未改参考图及阈值。

### 第二百一十二阶段 · 自定义文字几何的仿射投影

[文字几何与选区轮廓](../SVG/DESIGN.md#mvg-第二百一十二阶段-自定义文字几何的仿射投影)
用公开协议转发同一组文字单元，隔离字体、塑形与参考图差异。在 `603f1ad5`
上复现斜切填充框裁剪圆直径从 40 变为 60，系统和 Metal 的圆外采样点
(40,18) 均从透明变为不透明，实例缩放原点也出现偏移。现在局部测量与
祖先投影复用同一组选区轮廓，渲染后端和公开接口不变。

macOS 和 iPad 模拟器各通过 226 项 SVG 测试。macOS 默认 MVG 共 343 项，
零失败、3 项跳过，resvg 另行运行，缺少 Paris 和 Noto Serif CJK 可变字体夹具。
iPad 模拟器通过 34 项像素专项。旋转和斜切下两类参考盒均与各后端显式圆形
整图 RGBA 逐字节一致，圆外和圆内 Alpha 分别为 0、255，Metal 局部重放差值为零。

两端 Core Text、HarfBuzz 各运行 1,679 例，系统与 Metal 共 13,432 条记录与
第 211 阶段逐项一致。每组 825 个严格用例通过，171 张重绘图摘要不变。
每后端固定图差异仍为 Core Text 92 例、HarfBuzz 94 例，Core Text 环境缺少
NotoColorEmoji.ttf。未更改参考图或像素阈值。

### 第二百一十三阶段 · 无选区轮廓的字形路径投影

[字形路径投影](../SVG/DESIGN.md#mvg-第二百一十三阶段-无选区轮廓时的字形路径投影)
在 `85d1d23c` 上保留字形和定位，只让公开选区查询返回空数组。原先字形
路径测量后只传递局部矩形，斜切填充框的裁剪圆直径从预期 40 扩大到 60，
Quartz 和 Metal 在 (40,18) 的 Alpha 都是 255，预期为 0。斜切填充框的
实例横向放大后，左边界从预期 20 偏到约 39.93。现在混轴投影直接计算已有
字形路径在目标空间的极值，祖先裁剪和实例测量使用相同的几何。

基于上述提交隔离验证。macOS 与 iPad 模拟器各通过 227 项 SVG 测试。
macOS 默认 MVG 共 346 项，零失败，跳过 3 项。resvg 单独运行，另外两项
缺少 Paris 和 Noto Serif CJK 可变字体夹具。
iPad 模拟器另通过 35 项像素专项。四组无选区对照分别与同后端的显式圆形
整图 RGBA 逐字节一致，内外 Alpha 为 255 和 0，Metal 局部重放差值为零。

两端 Core Text、HarfBuzz 每组 1,679 例，系统与 Metal 合计 13,432 条结果
与第 212 阶段逐项一致。每组 825 个严格用例通过，171 张重绘图摘要未变。
每后端固定图差异仍为 Core Text 92 例、HarfBuzz 94 例，Core Text 环境缺少
NotoColorEmoji.ttf。未修改参考图或像素阈值。

### 第二百一十四阶段 · 文字非缩放描边与祖先裁剪

[非缩放文字画笔](../SVG/DESIGN.md#mvg-第二百一十四阶段-文字的非缩放描边与参考盒)
在 `1568059f` 上复现：文字放大两倍和缩小一半时，宽度 8 的非缩放描边都让
局部裁剪直径增加 8，期望分别为 4 和 16。缩小至四分之一后，祖先圆形裁剪
错误排除了 (21,21)，系统与 Metal 的 Alpha 均为 0，期望为 255，命中也丢失。
现在场景把画笔投影到参考系，矢量文字描边复用非缩放路径，填充保留原有绘制方式。

基于上述提交隔离验证。macOS 与 iPad 模拟器各通过 228 项 SVG 测试。
macOS 默认 MVG 共 347 项，零失败、3 项跳过。resvg 单独运行，另缺 Paris
和 Noto Serif CJK 可变字体夹具。
iPad 模拟器另通过 36 项像素专项。两端三种变换下，祖先裁剪结果均与独立
生成的红方块 RGBA 逐字节一致，可见描边内外 Alpha 采样分别为 255 和 0。
可见描边的系统与 Metal 整图平均差最大为 0.145078125，Metal 局部重放差值为零。

两端 Core Text、HarfBuzz 各运行 1,679 例，系统和 Metal 共 13,432 条记录
与第 213 阶段逐项一致，各组 825 个严格用例通过，171 张重绘图摘要未变。
每后端仍有 Core Text 92 例、HarfBuzz 94 例固定图差异。Core Text 环境缺少
NotoColorEmoji.ttf。未修改参考图或像素阈值。

### 第二百一十五阶段 · 内联文字的裁剪范围与命中

[内联裁剪参考盒](../SVG/DESIGN.md#mvg-第二百一十五阶段-内联文字裁剪与描边参考盒)
在 `dc90d972` 上，坐标列表拆分的两个 H 生成了两个裁剪圆，嵌套子段则
没有生成外层裁剪圆。左半幅裁剪测试中，右上方的 H 仍可命中，20 × 20
区域 Alpha 总和在系统和 Metal 上分别为 15,974 和 16,182，预期均为零。
现在同一内联元素的片段共用裁剪组，普通与非缩放画笔按各自局部范围计入
描边参考盒。兄弟元素不继承已结束的裁剪约束。

基于上述提交隔离验证。macOS 和 iPad 模拟器各通过 229 项 SVG 测试。
macOS 默认 MVG 共 348 项，零失败、3 项跳过。resvg 独立运行，另外两项
缺少 Paris 和 Noto Serif CJK 可变字体夹具。
iPad 模拟器另通过 37 项像素专项。两端各后端均与显式省略右上方 H 的参考
整图 RGBA 逐字节一致，裁掉区域 Alpha 总和为零，Metal 局部重放差值为零。
合入文字批处理的 `7e228bcd` 加上本阶段改动后另通过 23 项 macOS 文字专项。

两端 Core Text 和 HarfBuzz 各运行 1,679 例，系统与 Metal 合计 13,432 条
结果与第 214 阶段逐项一致。各组 825 个严格用例通过，171 张重绘图摘要未变。
每后端仍有 Core Text 92 例、HarfBuzz 94 例固定图差异。Core Text 环境缺少
NotoColorEmoji.ttf。未修改参考图或像素阈值。

### 第二百一十六阶段 · 内联文字蒙版与对象包围盒

[内联文字蒙版](../SVG/DESIGN.md#mvg-第二百一十六阶段-内联文字蒙版与对象包围盒)
在 `649fac29` 上，坐标列表拆分的两个 H 各自应用半幅蒙版，嵌套子段则漏掉
父级蒙版。预期完全透明的右上区域，系统与 Metal 的 Alpha 总和分别为
7,994 和 8,099（直接文字）、15,974 和 16,182（嵌套文字）。现在按内联
元素合并填充框并只应用一次蒙版。蒙版外的兄弟文字照常显示，被遮文字
仍可命中。

macOS 与 iPad 模拟器各通过 230 项 SVG 测试。macOS 默认 MVG 共 350 项，
零失败、3 项跳过。resvg 另行运行，Paris 与 Noto Serif CJK 可变字体未提供
外部夹具。
iPad 模拟器另通过 38 项像素专项。两端各后端的独立整图 RGBA 对照均逐字节
一致，遮挡区 Alpha 总和为零，Metal 局部重放与整图裁切一致。

两端分别以 Core Text 和 HarfBuzz 运行 1,679 例，系统与 Metal 合计 13,432 条
结果与第 215 阶段逐项一致。每组 825 个严格用例通过，171 张重绘图摘要未变。
每后端仍有 Core Text 92 例、HarfBuzz 94 例固定图差异，Core Text 缺少
`NotoColorEmoji.ttf`。其中蒙版的无效引用和两种循环引用共 3 例均通过等价
像素对照。内联蒙版缺口由新增用例复现。未修改参考图或像素阈值。

### 第二百一十七阶段 · 内联文字混合与隔离

[内联混合与隔离](../SVG/DESIGN.md#mvg-第二百一十七阶段-内联文字混合与隔离)
在 `446e9c84` 上，只有嵌套子段的父级丢失了滤色或隔离效果，坐标列表
还可能使同一元素按片段分别合成。蓝底红字的两组独立对照中，系统和
Metal 每组分别有 260 和 262 个通道值与显式填色不符。文字现在复用
普通图层的分组判断，在父级范围内合成一次，保留兄弟元素的原有背景。

两端 SVG 各通过 231 项测试，覆盖坐标列表、嵌套子段、普通与无效混合模式
及几何命中。macOS 默认 MVG 共 351 项，零失败、3 项跳过。resvg 单独运行，
另两项缺少 Paris 与 Noto Serif CJK 可变字体夹具。
iPad 模拟器另通过 39 项像素专项。两端各后端的两组整图 RGBA 与显式填色
逐字节一致，Metal 局部重放与整图裁切一致。

两端分别以 Core Text 和 HarfBuzz 运行 1,679 例，系统与 Metal 的 13,432 条
结果与第 216 阶段逐项一致。每组 825 个严格用例通过，171 张重绘图摘要
未变。22 个混合与隔离用例均匹配固定图。每后端仍有 Core Text 92 例、
HarfBuzz 94 例固定图差异，其中 `text/` 下分别为 5 和 7 例，均通过等价
像素对照。Core Text 环境缺少 `NotoColorEmoji.ttf`。未修改参考图或像素阈值。

### 第二百一十八阶段 · 内联文字滤镜的背景输入

[文字背景范围](../SVG/DESIGN.md#mvg-第二百一十八阶段-内联文字滤镜的背景输入)
在 `a49b2ce4` 上，隔离的 `tspan` 内用背景输入向右复制已有字形时副本缺失。
与显式字形相比，系统与 Metal 的 `BackgroundImage` 分别有 260、262 个
RGBA 通道值不符，`BackgroundAlpha` 分别有 130、131 个。现在从最近的内联
隔离组读取已完成的命令，排除仍然打开的父组。两组逐字节对照均通过，
组外蓝色矩形在偏移位置的 Alpha 为零。

非隔离半透明组另用两种对照。Quartz 与直接画出副本一致。macOS Metal
直接绘制和经过滤镜的结果有 72 个通道值不同，矩形边缘可见 127 与 128
的量化差别。保留相同离屏步骤，改由显式 `SourceGraphic` 提供矩形和字形，
不读取背景，两后端分别与各自对照逐字节一致。Metal 另断言副本内部
Alpha 为 128。直接绘制与滤镜之间的量化差异仍存在。

macOS 和 iPad 模拟器各通过 231 项 SVG 测试，iPad 另通过 40 项像素专项。
macOS MVG 共 352 项，零失败、3 项跳过。resvg 单独运行，另两项缺少
Paris 与 Noto Serif CJK 可变字体夹具。两端 Core Text 和 HarfBuzz 各跑
1,679 例，系统与 Metal 共 13,432 条结果与第 217 阶段逐项一致。每组
825 个严格用例通过，171 张重绘图摘要未变。每后端 Core Text 仍有 92 例
差异，HarfBuzz 94 例，Core Text 环境缺少 `NotoColorEmoji.ttf`。
23 个 `enable-background` 用例中 6 例匹配，另 17 例均已标记为 resvg 重绘
不支持背景输入。未修改参考图或像素阈值。

### 第二百一十九阶段 · 半透明组的直接绘制与滤镜量化

在 `559ccd10` 的 macOS Metal 路径上，直接绘制矩形和文字与通过
`BackgroundImage` 偏移复制的整图相差 72 个通道值。蓝色矩形右边缘
(57, 6) 的 Alpha 为 127，预期为 128。直接绘制将浮点覆盖率一直保留到
组透明度相乘，滤镜输入则先写入预乘 UNORM8 表面。即使边缘覆盖率只比
1 略小，乘以 0.5 后也可能落到 127.5 的另一侧。

在 8 位输出的普通 source-over 半透明组结束时，细光栅化内核先将组内
预乘 RGBA 按 UNORM8 打包并解包，再乘裁剪覆盖率与组透明度，模拟相同的
离屏存储边界，不分配额外纹理。浮点输出、完全不透明组、特殊混合和亮度
蒙版沿用原有计算。该规则作用于整组，可能改变抗锯齿和渐变的末位舍入。

保留第 218 阶段的显式滤镜对照，恢复直接绘制与背景滤镜的整图逐字节断言。
另以 64 × 32 透明画布上的半透明蓝色矩形构造独立预乘 RGBA 数组。横向
范围 [18.25, 42.25) 的首列、内部、末列蓝色与 Alpha 分别为 96、128、32，
其余通道及外部像素为零。直接绘制和向右偏移 16 像素的滤镜分别对照该数组。

macOS 与 iPad 模拟器在隔离副本上验证。原例的 72 个通道差异归零，边缘
Alpha 为 128。独立矩形两条路径的 RGBA 与计算值逐字节一致，系统后端
与 Metal 的矩形输出和 Metal 局部重放均无差异。两端 SVG 各通过 231 项，
iPad 另通过 41 项像素专项。macOS MVG 共 353 项，零失败、3 项跳过。
resvg 独立运行，另两项缺少 Paris 与 Noto Serif CJK 可变字体夹具。

两端以 Core Text 和 HarfBuzz 各运行 1,679 例，系统与 Metal 共 13,432 条
结果的判定与第 218 阶段一致，每组 825 个严格用例通过，171 张重绘图
摘要未变。系统后端各项数值不变。每组 Metal 有 66 例平均误差改变，
18 例降低、48 例升高，最大增幅为 `painting/mix-blend-mode/opacity-on-group.svg`
的 0.013599（0.151187 到 0.164786），仍通过原阈值。每后端 Core Text
仍有 92 例参考图差异，HarfBuzz 94 例。Core Text 环境缺少
`NotoColorEmoji.ttf`。未修改参考图或像素阈值。

### 第二百二十阶段 · 半透明渐变与抗锯齿的单次舍入

以第 218 阶段为基准，逐名筛出第 219 阶段 Metal 平均误差升高的 48 例。
其中 marker 36 例、marker 溢出 4 例、组透明度 3 例、填充透明度 2 例、
`use` 2 例、混合模式与渐变 1 例。参考图的平均误差用于定位，边缘的正确性
由覆盖面积和预乘颜色独立验证。

第 219 阶段把整个组提前转为 UNORM8，分数覆盖率会发生两次舍入。对
`[8.4375,32.625)` 的矩形，首末列覆盖率分别为 9/16 和 10/16。组不透明度
为 0.75 时，乘 255 后应舍入为 108 和 120，旧路径为 107 和 119。测试用
纯蓝色与蓝到红的渐变，两个端点落在这两列像素中心，分别检查预乘 RGBA，
再将左移四像素的图形用 `feOffset` 移回原位，逐字节检查整图。

8 位普通半透明组保留浮点颜色到合成，只把距 1 不超过 0.000002 的预乘
分量归一，抵消整数边界在瓦片求交时的微小位移。浮点输出不走这个分支。
对普通半透明组内无额外裁剪或蒙版、仅含偏移和结果引用的滤镜，规划器
跟踪图层深度与图像槽，使用 RGBA32Float 存储输入与偏移结果，沿用浮点
偏移采样器。这里仍是编码后的 sRGB，不切换到线性工作空间。单张相关表面
从每像素 4 字节增至 16 字节，按实际纹理描述符纳入原 GPU 硬预算。
其他滤镜链仍沿用各自的表面策略。

基于 `484d05a2` 隔离验证。四组的目标 48 例均为 42 例改善、6 例不变，
34 例恢复第 218 阶段的平均误差。`painting/mix-blend-mode/opacity-on-group.svg`
从 0.164786 降至 0.152234，第 218 阶段为 0.151187。全集另有 13 例的
平均误差回到第 218 阶段水平，相对第 219 阶段最大增幅为 0.000348。
系统后端数值未变。新旧独立对照在两端均通过，直接绘制与偏移滤镜
的整图 RGBA 逐字节一致，原有 72 个通道差异未重现。

macOS 与 iPad 模拟器各通过 231 项 SVG 测试，iPad 另通过 42 项像素专项。
macOS MVG 共 354 项，零失败、3 项跳过。resvg 独立运行，另两项缺少
Paris 和 Noto Serif CJK 可变字体夹具。两端各以 Core Text 与 HarfBuzz
执行 1,679 例，系统和 Metal 共 13,432 条判定与第 219 阶段一致，每组
825 个严格用例通过，171 张重绘图摘要未变。每后端仍有 Core Text 92 例、
HarfBuzz 94 例参考图差异，Core Text 环境缺少 NotoColorEmoji.ttf。
未修改参考图或放宽像素阈值。

### 第二百二十一阶段 · 半透明组的完整覆盖与非原色分量

第 220 阶段相对第 219 阶段均差升高的 13 例在四组调查中相同，均为
`match`，均差与第 218 阶段相同。10 例含标记（9 例 marker 和
`path-with-marker.svg`），其余为 `group-opacity.svg`、
`with-opacity.svg` 和 `content-outside-the-canvas-2.svg`。
在 macOS Core Text 下固定第 220 阶段表面规划，仅替换第 219、220 阶段的
组量化内核即复现这 13 例各自的历史均差。两组原始 RGBA 共 2,827 个
通道值不同，其中 Alpha 占 1,318 个，最大差为 1 LSB。当前内核这 13 例
的整图字节与第 220 阶段一致。

独立对照使用与 marker 相同的蓝色三角形，半宽 6、高 20。尖端左右像素
各覆盖 0.15，乘 0.75 组透明度后蓝色和 Alpha 均应为 29。两版内核在该点都
得到 29，单靠尖端无法判断是否提前量化。继续用第 220 阶段的 9/16 和
10/16 覆盖率区分两者，预期值仍为 108 和 120。

另一项对照发现整数右边界的微移会同时影响非原色分量。半透明组内
`#7f3fff` 矩形的完整覆盖像素乘 0.5 后预乘 RGBA 应为 [64, 32, 128, 128]，
修复前右边一列为 [63, 31, 128, 128]。8 位普通源上合成的半透明组仅在
输入 Alpha 距 1 不超过 0.000002 时，恢复距最近字节格点不超过该值的
分量。保留其他分量的精度，浮点目标不变。两种图形同时检查直接绘制
与左移四像素后经 feOffset 复位的整图字节一致性。

基于 `601ed051` 隔离验证。macOS 与 iPad 模拟器各通过 231 项 SVG 测试，
iPad 另通过 43 项像素专项。macOS MVG 共 355 项，零失败、3 项跳过
（resvg 另跑，Paris 与 Noto Serif CJK 可变字体夹具未配置）。
两端各用 Core Text 和 HarfBuzz 跑 1,679 例，系统与 Metal 的 13,432 条
结果与第 220 阶段逐项比较，指标和分类均未变化。每组 825 个严格用例
无意外结果，171 张重绘图摘要不变。每后端仍有 Core Text 92 例、
HarfBuzz 94 例参考差异，Core Text 缺 NotoColorEmoji.ttf。
未改参考图或放宽像素阈值。

### 第二百二十二阶段 · 嵌套组背景的覆盖率精度

复核半透明嵌套组与背景输入时，用不读取 BackgroundImage 的场景单独
检查背景保存精度。先画蓝色矩形，再以 0.5 透明度画内缩红色矩形。
红色矩形与蓝色边缘同瓦片，但不覆盖边缘。旧内核在进入红色组时把
整块背景转为 8 位，导致后续父组透明度作用于已经舍入的蓝色和 Alpha。

独立对照取蓝色两侧的覆盖率 9/16、10/16，乘以 255 和父组透明度 0.75，
最后舍入得到 108、120。外加五层透明度 0.9 的组时再乘以 0.9 的五次方，
得到 64、71。两种深度修复前分别为 107、119 和 63、70。重叠区的预乘
RGBA 应为 [96, 0, 96, 191] 和 [56, 0, 56, 113]。另将蓝色矩形左移
四像素后通过 `feOffset` 复位，两条路径逐字节比较整图。

Metal 前四层直接保留原有片上 float4。更深的背景栈也按 float4 存取，
粗分箱与容量反馈继续按像素槽计数。8 位输出的深层溢出槽从 4 字节增至
16 字节，Arena 按实际步长纳入预算。最多四层的批次保持原预留字节数，
宽色域输出的存储精度与预算不变。

基于 `078ec5e1` 隔离验证。macOS 与 iPad 模拟器各通过 231 项 SVG 测试，
iPad 另通过 44 项像素专项。macOS MVG 共 357 项，零失败、3 项跳过
（resvg 另跑，Paris 和 Noto Serif CJK 可变字体夹具未配置）。

两端各用 Core Text 与 HarfBuzz 运行 1,679 例，系统和 Metal 共 13,432 条
分类与第 221 阶段相同，每组 825 个严格用例无意外结果，171 张重绘图
摘要未变。系统后端指标不变。四组 Metal 均有 35 例均差降低、32 例升高，
最大增幅 0.000065。macOS Core Text 切换两版背景保存逻辑复现这 67 例的
均差，全部仍为 match。共 3,670 个通道值变化，其中 Alpha 1,769 个，
差值绝对值均为 1 LSB。每后端仍有 Core Text 92 例、HarfBuzz 94 例参考图
差异，Core Text 缺 NotoColorEmoji.ttf。未改参考图或放宽像素阈值。

### 第二百二十三阶段 · 标记与裁剪组之前的偏移背景

第 222 阶段均差升高的 32 例在两端、两套文字配置中相同。macOS Core Text
原始图中，29 例含 marker，改变 2,189 个通道值，其中 Alpha 1,052 个。
另三例为 opacity 的 `bBox-impact` 和 visibility 的两例 `bbox-impact`，
每例只改变八个对称位置的 Alpha（144 到 143）。所有变化均为 1 LSB。

对 `marker-on-line.svg` 按 500 × 500 输出坐标单独裁切斜线的描边四边形
和两个标记三角形，取与单位像素格的相交面积。设线段覆盖率为 g，蓝色
三角形覆盖率乘 0.75 为 m。预乘 RGBA 的字节值为
`[0, 128g(1−m), 255m, 255(m+g(1−m))]`，最终取最近偶数舍入。
例如 (101, 99) 的 g 为 (1.25√2−1)²/2，绿色为 9.43，舍入到 9。
第 222 阶段这 34 个变化像素全部符合几何对照，保留浮点背景栈。
此对照只验证该直线用例，不把其他曲线的采样误差归为同一原因。

独立测试让蓝色背景经 feOffset 复位，再叠加 25% 红色标记、两层 50%
透明度的标记或 objectBoundingBox 裁剪组。蓝色覆盖率为 b 时，蓝色为
0.75b，Alpha 为 0.25 + 0.75b。原有规划器只识别半透明组内部的偏移，
后续组用作背景的偏移结果已量化。三种场景在 b 为 3/8 时 Alpha 均从
应有的 135 变为 136，在 9/16、10/16 时蓝色从 108、120 变为 107、119。

规划器现在也标记后续还有组开始命令的图像槽。沿用纯偏移及结果引用链的
RGBA32Float 表面和 sRGB 采样，仍排除自身带裁剪或蒙版的滤镜。判定按绘制
顺序，不推断几何相交，因此不相交的后续组也可能使相关表面从每像素
4 字节增至 16 字节，按实际分配计入原有预算。测试同时检查红色单独覆盖、
蓝色完整覆盖及三种分数覆盖，并逐字节比较直接绘制与偏移复位的整图。

基于 `88a4ae18` 隔离验证。两端新对照的三种前景均与偏移复位逐字节一致。
macOS 与 iPad 模拟器各通过 231 项 SVG 测试，iPad 另通过 45 项像素专项。
macOS MVG 358 项，零失败、3 项跳过（resvg 独立运行，Paris 和 Noto Serif CJK
可变字体夹具未配置）。两端各用 Core Text 与 HarfBuzz 运行 1,679 例，
系统与 Metal 共 13,432 条指标和分类均与第 222 阶段一致。每组 825 个严格
用例无意外结果，171 张重绘图摘要不变。每后端仍有 Core Text 92 例、
HarfBuzz 94 例参考差异，Core Text 缺 NotoColorEmoji.ttf。未修改参考图
或放宽像素阈值。

### 第二百二十四阶段 · 普通填充叠绘与嵌套偏移的覆盖率

第 223 阶段两套文字配置的 Metal 参考差异中，各有相同的 19 个 SVG
含 feOffset。18 个涉及重绘端不支持的背景输入，另一个
`filters/feTile/complex-transform.svg` 已通过独立对照。为排除背景输入
与图块坐标的干扰，单独测试无分组的普通填充叠绘，不变更这 19 例的归因。

旧规划器根据组命令识别透明合成，遗漏了仅使用 fill-opacity 的普通图形。
设蓝色边缘覆盖率为 b。在其上绘制 20% 红色时，预乘 RGBA 为
`[0.2, 0, 0.8b, 0.2+0.8b]`。把蓝色画在 80% 红色之上时，结果为
`[0.8(1−b), 0, b, 0.8+0.2b]`。取 b = 9/16，最后乘 255 舍入，
分别得到 [51, 0, 115, 166] 和 [89, 0, 143, 233]。修复前将背景或
前景偏移复位后，分别得到 [51, 0, 114, 165] 和 [90, 0, 143, 233]。
单次偏移与两层嵌套偏移均复现。测试还检查 11/16 覆盖和完全覆盖，
并将两条偏移路径分别与直接绘制做整图逐字节比较。

规划器移除按组深度扫描和图像槽集合，直接判断当前场景是否还要合成。
透明底上仅有一个不额外调制透明度的图像命令时，跟随目标表面的精度，
避免内层偏移在写入浮点父表面之前量化。其他场景为可能参与合成的纯偏移
及结果引用链保留浮点覆盖率。仍排除滤镜自身带裁剪或蒙版的情形。
对新增覆盖的多图元场景，即使图形不相交也可能分配 RGBA32Float 表面，
每像素从 4 字节增至 16 字节，计入现有预算，工作色彩空间不变。

基于 `c38d40a1` 隔离验证。两端均通过两种绘制顺序的独立 RGBA、Alpha
及单次和嵌套偏移的整图字节对照。macOS 与 iPad 模拟器各通过 231 项 SVG
测试，iPad 另通过 46 项像素专项。macOS MVG 共 359 项，零失败、3 项跳过
（resvg 另跑，Paris 和 Noto Serif CJK 可变字体夹具未配置）。

两端各用 Core Text 与 HarfBuzz 运行 1,679 例，系统与 Metal 共 13,432 条
分类与第 223 阶段一致。每组 825 个严格用例无意外结果，171 张重绘图摘要
不变。系统指标未变。Metal 的 4 个 feImage、3 个 feOffset 用例仍全部匹配，
5 例均差降低，2 例升高。升高的是 feImage/with-subregion-3.svg（0.000004）
和 feOffset/complex-transform.svg（0.000449）。macOS Core Text 单独重放
这 7 例，修复前后共 10,279 个通道值变化，其中 Alpha 1,409 个，绝对差
均为 1 LSB。每后端仍有 Core Text 92 例、HarfBuzz 94 例参考差异，
Core Text 缺 NotoColorEmoji.ttf。未修改参考图或放宽像素阈值。

### 第二百二十五阶段 · 仿射偏移与图片子区域的单次采样

复核第 224 阶段 Metal 均差上升的两例。以 500×500 透明底核对第 223、
224 阶段的原始像素，两次结果间的变化均只有 1 LSB，但几何对照显示
两例的成因不同。

- `feImage/with-subregion-3.svg` 的 28 个变化均为 RGB，位于 x=98、101。
  50% 宽度对应 250 像素，图片范围为 [70,320) × [125,375)。16×16 色块
  放大时，以像素中心计算线性权重 t，再按 1−(16/250)² 混入平滑三次权重。
  黑色描边覆盖 1/4，保留 3/4 的颜色，在最终输出舍入。上下两端共 64 个
  采样点与第 224 阶段逐字节相同，Alpha 均为 255，保留现有合成精度。
- `feOffset/complex-transform.svg` 的 449 个变化中有 224 个 Alpha。
  偏移和滤镜区域求交得到 [40,130) × [60,130)，斜切不改变 y。
  第 224 阶段在 x=200 的第 149、150 行 Alpha 为 54、202，应为 0、255。
  局部栅格化后再按斜切矩阵采样，导致原本清晰的水平边界扩散。

SVG 场景在滤镜解析和预算检查后，对带非对角变换、无额外裁剪或蒙版、
正常混合且不透明度为 1 的单命令组做两种化简。单次非零偏移的纯色无描边
矩形先裁输入，再平移并裁输出，直接使用交集轮廓。已完整落在子区域内的
单幅位图若仅用零偏移承载，直接按图片框映射。结果引用、独立输入、图块
对齐偏移和多原语链保留原路径。旋转或斜切下均避免重复插值。

以 `894b40d2` 为基线隔离验证，同一新增测试在旧代码上复现偏移边缘及
旋转图片的差异。修复后斜切矩形的 Metal 整图与显式交集逐字节相同，
旋转图片在系统与 Metal 上分别与直接放置的同尺寸位图逐字节相同。
与固定 PNG 相比，仅以下两例指标变化，均保持匹配。

| 用例 | 系统均差 | Metal 均差 |
| --- | --- | --- |
| feOffset/complex-transform.svg | 0.106307 → 0.069863 | 0.113704 → 0.071338 |
| feImage/with-subregion-5.svg | 0.740321 → 0.824411 | 0.592591 → 0.593627 |

macOS 和 iPad 模拟器各通过 231 项 SVG 测试，iPad 通过 47 项像素专项。
macOS MVG 共 360 项，零失败、3 项跳过（resvg 另跑，Paris 与 Noto Serif
CJK 可变字体夹具未配置）。两端各用 Core Text 与 HarfBuzz 跑 1,679 例，
系统与 Metal 共 13,432 条分类不变，每组 825 例严格检查无意外结果，
171 张重绘图摘要不变。每后端仍有 Core Text 92 例、HarfBuzz 94 例差异，
Core Text 缺 NotoColorEmoji.ttf。未改参考图或放宽阈值。

### 第二百二十六阶段 · 旋转图片的颜色采样与边界覆盖率

以 `cc76fd5e` 为基线复核 `filters/feImage/with-subregion-5.svg`。将外框和
描边移出独立对照，按源图的蓝底、绿色方环构造 16×16 图片。500×500 画布中，
200×200 的正方形绕中心旋转 45°。令 x、y 为像素中心相对画布中心的坐标，
d = 100√2 − |x| − |y|。当 |d| < 1 时，截下的直角三角形面积为
(1 − |d|)² / 2。在外侧取此面积，在内侧取其补集。该公式独立于系统后端
的多边形裁切。源纹素间距为 12.5 设备像素，按逆旋转后的四邻域权重
计算预乘 RGBA，乘覆盖率后舍入。

- 在 |x| + |y| 为 141、142 的两圈，理论 Alpha 分别为 212、23。
  固定 PNG 内圈有 205、215、223，外圈为 0，内部绿色通道也有超过
  源图最大值 208 的样本。Metal 与独立整图逐字节相同，保留原采样。
- Quartz 原生旋转位图的两圈 Alpha 为 181 和 38 或 53，存在可复现的
  覆盖率偏差。系统后端将设备像素面积和颜色插值分开计算。两端的直接
  图片与滤镜图片各自对照全部 1,000,000 个通道值。另用非对称四色图
  检查镜像、半透明像素被对角线切半及零表面预算下的原生绘制。

两端 Core Text 和 HarfBuzz 各运行 1,679 例。与第 225 阶段相比，系统后端仅
下列三例均差变化，Metal 指标全部不变。固定图还包含两层描边，整例均差与
上面的独立位图对照分别统计。

| 用例 | 系统均差 | 系统异常像素占比 | Metal 均差 |
| --- | --- | --- | --- |
| filters/feImage/with-subregion-5.svg | 0.824411 → 0.591515 | 1.078% → 0.0128% | 0.593627 |
| structure/image/with-transform.svg | 0.684709 → 0.393850 | 0.4556% → 0 | 0.395989 |
| structure/transform-origin/on-image.svg | 0.460681 → 0.326726 | 0.1532% → 0 | 0.328672 |

macOS 与 iPad 模拟器各通过 231 项 SVG 测试，iPad 通过 48 项像素专项。
macOS MVG 共 361 项，零失败、3 项跳过（resvg 另跑，Paris 与 Noto Serif CJK
可变字体夹具未配置）。13,432 条分类不变，每组 825 例严格检查无意外结果，
171 张重绘图摘要不变。每后端保留 Core Text 92 例、HarfBuzz 94 例差异，
Core Text 缺 NotoColorEmoji.ttf。未修改参考图或放宽像素阈值。

### 第二百二十七阶段 · 分数像素图框与轴互换

第 226 阶段的旋转位图对照覆盖了斜边，仍需检查变换后四边平行于设备轴的
图框。以 `6fe06fd7` 为基线，用 2×2 半透明四色位图分别直接绘制和通过
`feImage` 绘制，目标范围为 [8.25,40.25) × [6.5,30.5)。原 Quartz 在
(40,7) 的不透明绿色只剩 63，右下白色像素的四通道均为 31。按 1/4 和
1/8 覆盖率，最终舍入应得 64 和 32。两后端在中心 24×24 区域的通道
均差为 4.495226，说明除边界量化外还有放大插值差异。

系统后端按实际设备图框选择路径。四边落在整数网格的轴对齐图片仍由原生
接口绘制。对分数边界的双轴放大图，按设备像素与图框的相交宽高计算面积，
反变换采样时保留方向，复用第 226 阶段的预乘插值和预算检查。无需为直边
逐像素裁切多边形。最近邻与缩小路径不变。

测试分别覆盖原方向、水平镜像和 90° 旋转。每个方向比较直接绘制与滤镜
原点为 (2,2)、(2.25,2.25) 的整图字节，同时检查内部插值、四边、角点和
图框外的预乘 RGBA。跨后端逐探针核对，同一后端逐字节核对三种绘制路径。

修复后原方向和镜像的中心区域均差为 0.001736，90° 旋转为 0。与第 226
阶段相比，系统后端的 4 个 feImage 和 9 个普通图片用例的均差及异常像素
占比均下降。以下为部分固定 PNG 对照结果。

| 用例 | 系统均差 | 系统异常像素占比 |
| --- | --- | --- |
| filters/feImage/embedded-png.svg | 1.526988 → 1.111189 | 0.764% → 0.0008% |
| filters/feImage/preserveAspectRatio=none.svg | 1.151308 → 0.894696 | 0.8848% → 0.0224% |
| structure/image/float-size.svg | 2.155390 → 1.681355 | 0.9368% → 0.412% |
| structure/image/raster-image-and-size-with-odd-numbers.svg | 1.721731 → 1.108357 | 1.1728% → 0.0036% |

macOS 与 iPad 模拟器各通过 231 项 SVG 测试，iPad 通过 49 项像素专项。
macOS MVG 共 363 项，零失败、3 项跳过（resvg 另跑，Paris 和 Noto Serif
CJK 可变字体夹具未配置）。两端各用 Core Text、HarfBuzz 跑 1,679 例，
双后端共 13,432 条分类不变，Metal 指标不变。每组 825 例严格检查无意外
结果，171 张重绘图摘要未变。每后端仍有 Core Text 92 例、HarfBuzz 94 例
差异，Core Text 缺 NotoColorEmoji.ttf。未修改参考图或放宽像素阈值。

### 第二百二十八阶段 · 整数像素图框的位图放大

以 `153d43a8` 隔离核查。第 227 阶段之后，普通 PNG、JPEG、GIF 和部分
feImage 的系统均差仍高于 Metal。共同特征是设备图框四边对齐整数像素，
系统直接使用原生插值。边界覆盖率为 1 并不意味着内部不需要插值。

独立对照将 2×2 半透明四色图放大到 [8,40) × [8,40)，横纵两轴的纹素
中心均为 16 和 32。按像素中心到两个纹素中心的距离计算夹紧权重 t，
以 (t + 255t²(3 − 2t)) / 256 作为放大权重，分别从四个角的预乘分量
推导 RGBA。直接绘制和滤镜原点为 (2.25,2.25) 的 feImage 均对照 48×48
透明画布的全部 9,216 个通道值。修复前 Quartz 两条路径各有 1,940 个
通道值不符，首处为 (16,8) 的绿色通道 0 而预期为 1。Metal 没有差异。

系统后端对整数图框复用已有的放大采样器，轴对齐图框完全包含设备输出
网格时直接使用单位覆盖率。对齐整数边界的单纹素图仍交由原生绘制。新增
采样范围需要按可见设备网格为每像素分配 4 字节，沿用场景预算和预算不足
时的原生绘制路径。最近邻、缩小和 Metal 实现不变。

修复后两条路径在两个后端均与独立整图逐字节一致，中心 24×24 区域的
后端间均差从 5.660156 降至 0，局部重放与整图裁切一致。与第 227 阶段
相比，系统后端 20 个普通图片、3 个 feImage 和 3 个裁剪或蒙版用例均差
下降。以下为部分固定 PNG 对照结果。

| 用例 | 系统均差 | 系统异常像素占比 |
| --- | --- | --- |
| structure/image/external-png.svg | 1.794388 → 1.157461 | 1.2584% → 0.0036% |
| structure/image/external-jpeg.svg | 2.013356 → 1.356434 | 1.2652% → 0.0084% |
| structure/image/embedded-gif.svg | 1.792475 → 1.202669 | 1.4852% → 0.1948% |
| filters/feImage/with-subregion-3.svg | 1.078758 → 0.851434 | 0.7504% → 0.0224% |
| masking/clip/simple-case.svg | 2.080020 → 1.499285 | 1.568% → 0.3912% |

macOS 和 iPad 模拟器各通过 231 项 SVG 测试，iPad 通过 50 项像素专项。
macOS MVG 共 366 项，零失败、3 项跳过（resvg 另跑，Paris 和 Noto Serif
CJK 可变字体夹具未配置）。两端各用 Core Text、HarfBuzz 运行 1,679 例，
双后端共 13,432 条分类不变，Metal 指标不变。每组 825 例严格检查无意外
结果，171 张重绘图摘要不变。每后端仍有 Core Text 92 例、HarfBuzz 94 例
差异，Core Text 缺 NotoColorEmoji.ttf。未修改参考图或放宽像素阈值。

### 第二百二十九阶段 · 单轴位图放大

以 `b24888af` 为基线。第 228 阶段的整图对照只覆盖双轴放大。系统后端
要求两个源轴的采样足迹均小于 1，导致仅拉宽或拉高时绕过统一采样器。
当两轴足迹均不超过 1 且至少一轴小于 1 时，现在按轴使用原有权重函数。
足迹为 1 的方向，三次项权重为零，保留线性插值。双轴原尺寸、任一轴缩小、
最近邻及预算不足时仍走原生路径，Metal 不变。

独立对照将 2×2 半透明四色图分别置于 32×2 和 2×32 图框。长轴按 16 倍
放大的两个纹素中心计算插值。短轴从 8.25 开始时，连续三个像素的覆盖率为
3/4、1、1/4，第二个纹素的插值权重分别为 0、3/4、1。先求预乘颜色与
Alpha，再乘覆盖率，一次舍入。另测短轴从 8 开始的整数对齐情况。每种
摆放分别对照直接绘制和原点为 (2.25,2.25) 的 feImage，逐字节检查 48×48
画布。修复前 8 组 Quartz 结果中，整数对齐每组 66 个通道值不符，分数
平移每组 244 个不符。纵向放大且短轴平移时，(9,8) 红色分量为 16，
独立计算为 128 × 1/4 = 32。Metal 修复前已与独立对照相同。

修复后两端所有 8 组的系统与 Metal 输出都与独立整图逐字节一致，局部
重放与整图裁切相同。macOS 和 iPad 模拟器各通过 231 项 SVG 测试，iPad
通过 51 项像素专项。macOS MVG 共 368 项，零失败、3 项跳过（resvg 另跑，
Paris 和 Noto Serif CJK 可变字体夹具未配置）。

两端各用 Core Text、HarfBuzz 运行 1,679 例，系统及 Metal 共 13,432 条
分类与像素指标均与第 228 阶段相同。新增专项覆盖的修复未改变固定测试集
通过数。每组 825 例严格检查无意外结果，171 张重绘图摘要不变。每后端仍有
Core Text 92 例、HarfBuzz 94 例差异，Core Text 缺 NotoColorEmoji.ttf。
未修改参考图或放宽像素阈值。

### 第二百三十阶段 · 原尺寸位图的分数像素平移

以 `9cfe817b` 为基线。固定集中的外部图片 URL 与循环引用涉及资源解析，
不能作为插值的像素真值。沿用上一阶段的半透明四色图，取消长轴放大，
分别将图框左上角放在 (8.25, 8)、(8, 8.25) 和 (8.25, 8.75)。两轴
采样足迹都为 1 时，Quartz 原生绘制在前两种摆放各有 11 个通道值与
独立计算不符，第三种有 22 个。普通图片和 feImage 均能复现。第一种
摆放中 (9, 8) 完全位于图框内，红色分量应为 128 × 1/4 = 32，实测
16。第三种摆放的同一像素只覆盖 1/4，红色分量应为 8，实测 4。

系统后端现在只对轴对齐且边界落在整数像素的原尺寸图保留原生快速路径。
分数平移时，按像素中心双线性插值预乘 RGBA，再乘图框覆盖率。独立对照
按各轴连续三格的覆盖率 (1−s, 1, s) 和第二个纹素的权重 (0, 1−s, 1)
构造 48×48 整图，s 为该轴的小数偏移。两条绘制路径分别逐字节核对。

修复后，macOS 与 iPad 模拟器上 6 组新增整图对照、8 组单轴放大对照
在 Quartz 和 Metal 均为零差异。Metal 局部重放除中央区域外，新增覆盖
图框左上角的 (7, 7, 6, 6) 区域，两处均要求与整图裁切逐字节相同。
两端 SVG 各 231 项通过，iPad 像素专项 52 项通过。macOS MVG 两个测试
目标共执行 370 项，零失败、3 项跳过（resvg 单独运行，Paris 和
Noto Serif CJK 可变字体夹具未配置）。

两端各以 Core Text、HarfBuzz 运行 1,679 例，系统与 Metal 共 13,432 条
记录的分类和像素指标均与第 229 阶段相同。每组 825 例严格检查无意外
结果，171 张重绘参考图摘要不变。每后端保留 Core Text 92 例、HarfBuzz
94 例已知差异，Core Text 缺 NotoColorEmoji.ttf。参考图及阈值未修改。

### 第二百三十一阶段 · 原尺寸位图斜切

以 `c76f55de` 为基线。Core Text 的 92 个固定差异中，图片相关的三例
feImage 循环恢复、两例外部 URL 和一例 BackgroundImage 输入均不能直接
判断位图插值精度。另用原尺寸半透明四色图检查横向与纵向斜切。

横向映射 (x + y/2, y) 保持面积，两条边长为 √1.25 和 1，但逆变换
第一行的长度平方为 1.25。旧判断因此绕过统一采样器。对映射后面积
和两边长度均至少为 1 的纹素，Quartz 现在也按设备网格计算覆盖率，
并将三次项权重限制在非负范围，与 Metal 一致。最近邻、缩小与预算
不足的原生路径保持不变。

独立对照按行求两个边缘梯形的面积，第一行为 3/4 和 1/4，第二行反向。
中央像素完全覆盖，右侧纹素权重依次为 3/4、1/4。纵向斜切转置坐标，
同时交换绿蓝通道。普通图片与 feImage 在修复前的 Quartz 整图中各有
15 个通道值不符，两种方向的左上角红色均为 85，预期 128 × 3/4 = 96。

修复后 macOS 和 iPad 模拟器的 4 组斜切整图均与独立 RGBA 逐字节相同，
Metal 两处局部重放与整图裁切一致。两端 SVG 各 231 项通过，iPad 像素
专项 53 项通过。macOS MVG 共 371 项，零失败、3 项跳过（resvg 单独运行，
Paris 和 Noto Serif CJK 可变字体夹具未配置）。

两端各用 Core Text 与 HarfBuzz 跑 1,679 例。系统与 Metal 共 13,432 条
记录的分类及像素指标与第 230 阶段完全相同，每组 825 例严格检查无意外
结果，171 张重绘参考图摘要不变。每后端仍有 Core Text 92 例和 HarfBuzz
94 例已知差异，Core Text 缺 NotoColorEmoji.ttf。参考图与阈值未修改。

### 第二百三十二阶段 · 位图单轴放大与另一轴压缩

以 `48b1daef` 为基线。两种字体配置中，名称含 image 的六个固定差异仍为
三例循环引用、两例外部 URL 和一例背景输入。本阶段另用 2×2 半透明
四色图检查 32×1 和 1×32 的混合缩放。长轴沿用 16 倍放大对照，短轴
起点为 8+s，s 取 0 或 1/8。两个纹素中心在 8.25+s、8.75+s，首个像素
采样第二个纹素的权重为 1/2−2s，覆盖率为 1−s，下一像素取末端纹素，
覆盖率为 s。按此构造整张预乘 RGBA 图，普通图片和 feImage 分别核对。

Quartz 原生采样使整数和分数位置每组分别出现 39 和 217 个通道差异。
例如 s=1/8 时，左上角红色应为 128 × 3/4 × 7/8 = 84，原为 56。
若一轴足迹小于一个纹素、另一轴不超过两个纹素，系统后端现在按轴
分别插值，再乘覆盖率。双轴缩小和超出该范围的轴对齐压缩仍走原生路径。

Metal 在整数位置横向放大每组 10 个、纵向放大每组 48 个通道不符。
仅恢复整数端点扰动造成的覆盖率损失后，两种方向每组仍有 8 个差异，
包括半透明红色与不透明蓝色等权混合后的 Alpha 191.5 写成 191。
对普通高质量 8 位混合缩放，按瓦片两边各 1e−6 的端点扰动恢复接近 1
的覆盖率。仅在完整覆盖且通道值恰好处于两字节值中点时，将归一化值
向上推进一个浮点间距，避免合成前量化整个像素。浮点输出、周期图案、
固定采样和最近邻不走此分支。

修复后两端 8 组混合缩放的普通图片和 feImage 均与独立整图逐字节相同，
两处 Metal 局部重放与整图裁切一致。macOS 和 iPad 模拟器各通过 231 项
SVG 测试，iPad 通过 54 项像素专项。macOS MVG 372 项零失败、3 项跳过
（resvg 另跑，Paris 和 Noto Serif CJK 可变字体夹具未配置）。

在上述基线加本阶段修改的隔离副本中，两端各用 Core Text 与 HarfBuzz
运行 1,679 例，系统与 Metal 共 13,432 条分类及像素指标与第 231 阶段
相同。每组 825 例严格检查无意外结果，171 张重绘参考图摘要不变。每
后端仍有 Core Text 92 例和 HarfBuzz 94 例已知差异，Core Text 缺
NotoColorEmoji.ttf。未修改参考图或放宽阈值。

### 第二百三十三阶段 · 单轴与双轴位图缩小

以 `044e2cb5` 为基线，包含已合入的字形图集实现。固定集中涉及 image
的六个已知差异仍涉及循环引用、背景输入和外部 URL。为独立检查采样，
将 2×2 半透明四色图缩到 1×2、2×1 和 1×1，每个缩小轴分别取整数起点
和 1/8 像素偏移。普通图片和 feImage 共 12 组。每轴按纹素中心位置
计算线性权重，再将两轴覆盖率相乘，每个预乘 RGBA 通道只舍入一次。
例如整数对齐的 1×1 像素等权混合四个纹素，Alpha 为
(128 + 255 × 3) / 4 = 223.25，应写入 223。

原 Quartz 在该点写入 224，分数位置单轴和双轴分别有 12 和 16 个通道
值不符。系统采样器现在允许两轴逆变换足迹各自达到两个纹素，沿用
第 231 阶段的斜切判据。更强的轴对齐缩小仍交给 Quartz。原 Metal 在
整数位置的三种尺寸分别有 4、3、2 个通道值不符，包括 127.5 写成 127。
将第 232 阶段的完整覆盖率恢复与中点舍入从混合缩放推广至任一轴足迹
大于一个纹素的普通高质量 8 位采样，浮点和最近邻等路径保持不变。

macOS 与 iPad 模拟器的 12 组整图均与独立 RGBA 逐字节相同，Metal 两处
局部重放与整图裁切一致。两端各通过 231 项 SVG 测试，iPad 通过 55 项
像素专项。macOS MVG 共 373 项，零失败、3 项跳过（resvg 另跑，Paris
和 Noto Serif CJK 可变字体夹具未配置）。

与第 232 阶段保存的报告逐项比较，两端各用 Core Text、HarfBuzz 运行
1,679 例，系统与 Metal 共 13,432 条分类不变。四组中仅 Metal 的
`transform-on-shape-with-filter-region.svg`、`transform-on-shape.svg`
和 `emojis.svg` 均差分别降低 0.000004、0.000006 和 0.000002，无指标
升高。上轮隔离测试未包括字形图集改动，故不将这些微小变化单独归因于
采样修复。每组 825 例严格检查无意外结果，171 张重绘图摘要不变。
每后端仍有 Core Text 92 例、HarfBuzz 94 例已知差异，Core Text 缺
NotoColorEmoji.ttf。未修改参考图或放宽阈值。

### HarfBuzz 与 Metal 统一入口

MVG 使用 GraphicsCoreHB 字形租约、轮廓及 Metal 图集。
SVGMVGDocument 可直接接收 SVGDocument，默认用共享字体目录塑形，也可指定独立字体文件集。
常规入口不再注册系统字体或请求平台文字栅格化。历史记录中的 Core Text 数据仅供追溯。

macOS 和 iPad 模拟器各通过 231 项 SVG 测试和 367 项 MVG 包测试。包测试另有
3 项依赖外部输入，resvg 单独执行，未运行 Paris 30k 和 Noto Serif CJK 可变字体专项。
两端均通过 825 例严格检查。每个绘制后端的 1,679 例中，1,585 例匹配、94 例为已知差异。
逐例比较第 233 阶段 HarfBuzz 结果，状态、均差、超差像素比例和独立对照判定均未改变。

### 第二百三十四阶段 · 强缩小位图的透明中心

第 233 阶段的系统采样器在逆变换足迹超过两个纹素时仍可能交回 Quartz。
用九个不同预乘 RGBA 值组成 3×3 图像，缩至 1×3、3×1、1×1 时，
目标像素中心分别落在中列、中行和透明中心。按源纹素直接列出期望值，
其余画布全部透明。修复前普通图片与 feImage 在系统后端各有 11、11、4
个通道值不符，双轴缩小时透明中心的红通道为 75；Metal 与期望一致。

系统后端去掉足迹上限，沿用像素中心插值和图框覆盖率，保留原生最近邻、
整数对齐原尺寸快路径和离屏预算检查。强缩小时采用与 Metal 一致的中心
采样，细节可能出现混叠。此项不提供面积降采样。

macOS 和 iPad 模拟器各 6 组整图 RGBA 逐字节匹配，Metal 两处局部重放
均与整图裁切一致。两端各通过 825 例严格检查。全量 1,679 例中每个后端
匹配 1,585 例，已知差异 94 例。与 HarfBuzz 统一入口的报告相比，6,716 条
记录的状态、均差和超差比例不变。未改参考图或阈值。

macOS SVG 包 231 项通过，MVG 包 373 项中 367 项通过、6 项跳过，随后
补跑通过 3 项 Tiger 和独立 resvg。iPad 模拟器 ComparisonTests 通过
179 项，跳过 Paris 和 Tiger。未运行 Mac 的 Paris 与 Noto Serif CJK
可变字体专项。

### 第二百三十五阶段 · 最近邻位图的分数像素边缘

第 234 阶段报告中，三个 feImage 差异涉及循环引用恢复，两个
structure/image 差异涉及离线资源。它们没有覆盖最近邻位图的分数像素
边缘。另用已知预乘 RGBA 的 3×3 位图检查普通 image 和直接替换输入的
feImage，分别指定 crisp-edges 与 optimizeSpeed。

两轴同时平移 1/4 像素时，四列及四行各取源索引 [0,1,2,2]，覆盖率
[3/4,1,1,1/4]。平移 3/4 像素则取 [0,0,1,2] 和 [1/4,1,1,3/4]。
直接将对应纹素的四通道乘行列覆盖率，四舍五入后写入透明画布作为对照。
修复前 macOS Quartz 每组分别有 2、7 个通道值不符。例如右上角蓝色
纹素的覆盖率为 3/16，255 × 3/16 应舍入到 48，实际蓝通道为 47。

系统后端复用图框覆盖率计算。最近邻只读一个纹素，像素中心在图框外
但有覆盖时钳制到边界纹素。颜色和 Alpha 在计入覆盖率后统一舍入。
四边对齐整数像素的轴对齐最近邻图片仍走原生绘制，离屏预算不变。

首轮全量检查中，仅 Quartz 的 painting/image-rendering/on-feImage.svg
均差从 1.393729 升为 1.398857。该图在 2.5 倍设备变换下，滤镜图框
边长由 143.99999999999997 变为 359.99999999999994，翻转后原点
残留约 5.68×10⁻¹⁴ 像素。对于轴对齐且各轴长度至少一个像素的最近邻
图框，若两端距整数均不超过该轴长度的一个浮点间隔，保留原生绘制。
这一判断只用于采样路径选择，不改变像素验收阈值。

最终 macOS 和 iPad 模拟器各 8 组整图 RGBA 逐字节匹配，Metal 两处
局部重放与整图裁切完全相同。on-feImage.svg 的 Quartz 均差恢复为
1.393729。两端各通过 825 例严格检查，1,679 例全量每后端匹配
1,585 例，已知差异 94 例。与第 234 阶段比较，6,716 条记录的状态、
均差与超差比例不变。未修改参考图、验收分类或像素阈值。

macOS SVG 包 231 项通过，MVG 包 371 项通过、3 项跳过（resvg 已单独
运行，Paris 和 Noto Serif CJK 可变字体未配置）。iPad 模拟器
ComparisonTests 通过 180 项，跳过 Paris 和 Tiger。

### 第二百三十六阶段 · 最近邻图片的纹素交界

第 235 阶段每后端的 94 例差异分布为滤镜 53、形状与结构各 8、
文字 7、蒙版与裁剪、绘制服务和绘制属性各 6。沿用独立图片对照，
检查参考图未覆盖的边界。将 2×2 预乘 RGBA 图片绘制到边长
1、3、5、7、9、11 的正方形。中间行与列的像素中心恰好对应源坐标 1，
等距时取上行和左列。测试直接按行列生成 48×48 的预期字节，
覆盖普通 image、feImage 和两块 Metal 局部重放。另对 3×3 图片增加
两轴平移半像素的 crisp-edges 与 optimizeSpeed 对照。

修复前 macOS 的 3×3 用例两个后端相差 14 个通道。11×11 时，
Metal 直接绘制和 feImage 在等距处选取不同纹素，相差 54 个通道。Quartz 在可能有交界
的整数图框上改用显式取样。若源宽和目标宽之比约分后分子为偶数，
分母必为奇数，目标中心可命中内部纹素边界。高度同理。接近整数但
不构成精确整数比的图框保留第 235 阶段的原生路径判断。

Metal 的 draw_leaf 对双轴 pad、最近邻、无交叉项的变换保存正向比例与
原点。fine 先减原点，再按方向求距离，用相邻纹素边界复核商的取整，
避免逆矩阵平移项和缩放项分别舍入。单位比例只需减原点。重复与镜像
平铺、带交叉项的变换和插值采样仍用原有逆矩阵。

等距规则通过独立计算确定。首版取较大索引时，两端 optimizeSpeed.svg
的 Quartz / Metal 均差从 1.658381 / 2.331946 升至 2.440016 / 2.441848。
解码其 64×64 原图，按 400×400 图框映射像素中心。以 i 表示从零开始
的目标列或行，令 n = (2i + 1) × 64。比较 n 整除 800 的位置，分别用
floor(n / 800) 和 floor((n − 1) / 800) 取样。在图框内计算预乘 RGBA
绝对误差，按 500×500 全画布归一化，前者为 0.969448，后者为 0.187812。
因此在两候选纹素距离相等时统一取较小索引。未改已有参考图或误差阈值。

以 37cc69b5 和本阶段改动在隔离目录验证，排除并行颜色管理改动。
macOS 和 iPad 模拟器各 12 组奇数边长和 4 组半像素平移的整图 RGBA
逐字节匹配，Metal 两处局部重放与整图裁切一致。两端各通过 825 例严格
检查，1,679 例全量每后端匹配 1,585 例，已知差异 94 例。对比第 235 阶段
6,716 条记录，分类均不变，Quartz 指标不变。两端仅以下 Metal 指标变化。

| 图片 | 均差 | 超差像素比例 |
| --- | --- | --- |
| optimizeSpeed.svg | 2.331946 → 1.660213 | 1.6940% → 0.8912% |
| on-feImage.svg | 1.402753 → 1.397625 | 2.0108% → 2.0824% |

后者超差比例上升 0.0716 个百分点，与 Quartz 比例一致。保留统一的等距
规则。macOS SVG 包 231 项通过，MVG 包 372 项通过、3 项跳过（resvg 已
单独运行，Paris 与 Noto Serif CJK 可变字体未配置）。iPad 模拟器
ComparisonTests 181 项通过，跳过 Paris 和 Tiger。

### 第二百三十七阶段 · feImage 参考图归因与非整数纹素宽度

`painting/image-rendering/on-feImage.svg` 的 120 单位正方形使用默认
滤镜区，两侧各扩展 12 单位。在 500×500 画布上，64×64 的内嵌 PNG
覆盖 [70,430)²。独立对照直接解码内嵌 PNG，以图框内的列或行 i 计算
`((2i + 1) × 64 − 1) div 720`，逐通道核对 129,600 个预乘 RGBA 像素。
另外用相同外框和显式 144 单位图片替换滤镜，比较整个画布的字节。
两项断言独立于原有参考图判定。

**第 236 阶段净增的 179 个超差像素**。固定 PNG 的图框全部不透明，
源图投影有 528 个半透明像素，其中 264 个 Alpha 差值超过 32。两种
等距取舍都保留这些 Alpha。只为诊断，将源图合成到白底后比较，按较大
索引和较小索引分别有 807、986 个像素的峰值差超过 32，后者新增 983
个、消除 804 个。净增 179 / 250,000，即 0.0716 个百分点。
每轴等距位置为 22 + 45k，k 从 0 到 7。前四处取较小索引、后四处取
较大索引时，白底最大通道差为 1。这解释了参考图的取样特征，不能据此
推断其生成器的实现。绘制和验收都保留透明度，不按图片位置改变取舍。

**独立复现的取样错误**。将第 236 阶段的 2×2 四色图每个纹素复制为
7×7 色块。目标中线仍应取上行或左列。修复前，17×17 的 Quartz
与 31×31 的 Metal 在普通图片和 feImage 中分别错 84 和 154 个通道。
Quartz 先乘源尺寸再除以完整有向图框跨度，避免 8.5 / (17 / 14)
变成 7.000000000000001。Metal 在整数中心网格上从正向比例恢复
设备跨度，允许一个 Float 间隔的乘法舍入。目标跨度 1 至 65535、源轴
最多 16384 纹素时，使用两倍中心距离的无符号整数商，减 1 处理等距。
其他位置沿用原有边界复核。原尺寸整数平移仍走快速路径。

**双端验收**。macOS 和 iPad 模拟器的 Quartz、Metal 均通过
on-feImage 整图直接绘制对照和图框内 129,600 像素独立 RGB、Alpha 检查。
两个新尺寸的普通图片与 feImage 各自匹配独立整图，Metal 局部重放与裁切
逐字节一致。未修改参考图或阈值。

- 复用第 236 阶段隔离基线（37cc69b5 加第 236 阶段采样改动），仅叠加
  本阶段代码和测试。两端各通过 825 例严格检查，全量每后端 1,679 例，
  1,585 匹配、94 已知差异。6,716 条记录的分类、均差和超差比例均未改变。
  macOS MVG 372 项通过、3 项跳过（resvg 另跑，Paris 与可变字体未配置），
  iPad ComparisonTests 181 项通过、2 项跳过（Paris、Tiger）。
- 在 41a9301a 上叠加本阶段改动，两端全量每后端仍为 1,585 匹配、94
  已知差异。严格检查均有一个意外结果，Metal 的 stroke-linejoin/arcs.svg
  独立几何和 Alpha 对照失败。另有圆弧连接、贝塞尔点端帽、宽色域混合
  高斯三项测试共 23 处断言失败。未加入本阶段改动的 41a9301a 在两端
  都复现这些失败。Mac 完整 SVG 包 231 项通过。以上两组结果分开统计。

### 第二百三十八阶段 · 圆弧连接与宽色域混合高斯回归

第 237 阶段在并行代码上记录的四项失败分两组处理。

- `7a123bdc` 在描边展开时保留曲线端点的切向与曲率，独立零长度方端
  由一个正方形生成。以此为基线，除原有六组圆弧连接与仿射点端帽对照外，
  新增同一路径的联合检查。二次曲线终点 (64,64) 的曲率半径为 20，
  半描边宽 8，外边界为圆心 (64,84)、半径 28 的圆弧。放大四倍后用设备
  像素中心到圆心的距离判定内外，避开跨界像素。方端单独按半开矩形
  [176,240) × [16,80) 验证，Quartz 与 Metal 均检查预乘 RGBA 和 Alpha。
- 斜切蒙版下先盒式滤波再纵向直接卷积时，Display P3 局部重放与整图
  裁切已逐位一致，但相对独立卷积的误差达到 0.00087328。原先两套
  分别取整的 D50 矩阵使 P3 纯蓝转线性 sRGB 后带入约 0.00001489
  的红分量。内置空间共享 D65，直接以原色和白点构成的 RGB → XYZ
  矩阵换算。涉及 ICC 的路径仍使用 D50。新增原色、白点与透明度对照，
  保留原卷积、重放和预算断言。

**Metal 覆盖率与细分**。端点修复后 `arcs.svg` 的 Alpha 已为 [255,0]，
但原生 bevel 主体加独立圆弧与展开轮廓的均差仍为 0.050078，超差比例
0.001720。单独把 CPU 展平容差从 0.025 收紧到 0.00625，均差反升至
0.052911，故不采用。Metal 对偏移描边的三次曲线拟合和欧拉螺线细分
统一采用 1/32 设备像素的几何容差，填充保持 1/4 像素。曲线描边可能
生成更多线段，原有容量检查不变。独立对照均差降至 0.006349、超差比例
0.000088。原图明确未定义圆弧预期，仍同时记录重绘差异和独立对照。

联合对照还暴露出完整贯穿瓦片左侧的竖边会被向内偏移，导致方端第一列
64 个半透明红像素的 R、A 为 127。此类边不跨越左右边界，直接保留
有向的精确瓦片边界段，其余边继续走常规求交。修复后该列均为
[128,0,0,128]。宽色域斜切用例的最大误差为 0.00048843，裁切差异为零。

**双端验收**。基于 7a123bdc 隔离运行。macOS 与 iPad 模拟器各 825 例
严格检查，双后端合计 1,462 匹配、188 已知差异、0 意外结果。全集每端
每后端 1,679 例，1,585 匹配、94 已知差异。相对第 237 阶段并行基线，
系统均差不变，Metal 每端 140 例均差降低、12 例升高，升高的均仍匹配。
最大升幅为 arcs.svg 的 0.013721，独立圆弧检查恢复通过。未改参考图
或验收阈值。macOS GraphicsCore 71 项、SVG 231 项通过，MVG 374 项
通过、3 项跳过（resvg 单跑，Paris 与可变字体未配置）。iPad 模拟器
ComparisonTests 183 项通过、2 项跳过（Paris、Tiger）。

### 第二百三十九阶段 · 圆端帽、圆连接与 12 项均差复核

**复核口径**。相对第 237 阶段并行基线，筛出第 238 阶段 Metal 参考图
均差升高的 12 例。在 95e963cd 的隔离目录中保留端点曲率修复，单独换回
旧的细分与瓦片求交内核，再比较 500×500 预乘 RGBA。另用 Quartz 将同一
场景按四倍宽高绘制，按 4×4 面积平均，作为独立栅格化对照。该对照共享
SVG 场景和字体，不用于判定解析、选面或极短控制柄的几何正确性。

| 用例 | 旧内核 → 第 238 阶段，对四倍 Quartz 的 RGBA 均差 | 归因 |
|---|---|---|
| feImage/svg | 0.215836 → 0.127518 | 内嵌 SVG 描边颜色覆盖变化，Alpha 不变 |
| fill-opacity/with-opacity | 0.001354 → 0.001053 | 仅 x=400 的 300 个像素改变，显式验证见下 |
| marker/on-ArcTo | 0.038801 → 0.012341 | 弧线描边，Alpha 均差也从 0.100221 降至 0.029716 |
| paint-order/on-text、on-tspan | 0.046990 → 0.026423、0.037838 → 0.011672 | 字形描边抗锯齿 |
| stroke-linejoin/arcs | 0.031696 → 0.031696 | 主体变化来自先前曲率修复，沿用第 238 阶段独立圆弧与 Alpha 验收 |
| stroke/control-points-clamping-1 | 0.512060 → 0.508610 | 六条曲线的终点转向，另核对法线轮廓 |
| stroke/control-points-clamping-2 | 0.025760 → 0.026009 | 圆端与连接欠覆盖，本阶段修复后为 0.008639 |
| stroke/line-as-curve-1、2 | 0.375028 → 0.378348、0.282363 → 0.278706 | 短控制柄的端点法线，见下 |
| transform-origin/on-text-path | 0.060482 → 0.009340 | 变换后弧线抗锯齿 |
| text-decoration/tspan-decoration | 0.097174 → 0.061462 | 文字描边抗锯齿 |

**独立对照**。对 line-as-curve 的两条三次曲线直接以 Double 求值，
沿单位法线加减半线宽，参数域均匀采样并在两端按对数加密，闭合偏移
轮廓。每像素取 32 条水平扫描线，按非零绕数积分。在起点的
[20,80) × [370,430) 窗口，Alpha 峰值误差分别由 95、91 降至 10、9。
同法检查 clamping-1 的六个转角，六处窗口均差都下降，但最粗两条在
折返处仍各有一个像素与绕数积分相差 55，旧内核也有同等量级偏差。
保留短控制柄方向，不按参考图强制拉直。透明矩形去掉测试外框后，
以 70,000 个黑描边像素和 90,000 个绿色填充像素独立构造预乘整图，
两端预期分别为 [0,0,0,128] 和 [0,32,0,64]，图形外部全透明。

**圆弧修复**。此前圆端和圆连接仍按 1/4 像素弓高细分，且只用起始半径
估计放大率。现按仿射线性部分最大奇异值约束整个圆弧，采用与偏移曲线
一致的 1/32 设备像素弓高，用半角公式避免大半径相消。按总转角均分弦段，
从初始向量求每个点，避免长弧连续旋转累积误差。保留精确末点与原有
最小步角。大半径或非等比放大时可能产生更多线段。
对 clamping-2 起点圆端和两个可见圆连接窗口按每行 512 条横切线独立
积分，Metal Alpha 峰值误差 76、68、72 降至 10、9、8。另测横向放大
六倍的左右椭圆端帽。新增边界通道检查由弓高乘像素对角线推导，内部
和外部整像素精确比较，不修改 resvg 参考图和既有阈值。

**双端验收**。以 95e963cd 隔离本阶段修改，使用原始测试脚本和参考图。
macOS 与 iPad 模拟器各跑 825 例严格检查，系统与 Metal 合计每端
1,462 匹配、188 已知差异，零意外结果。全集每端每后端 1,679 例，
1,585 匹配、94 已知差异。逐项与第 238 阶段比，分类不变，系统均差
和超差比例不变。Metal 三项圆端帽、round 连接和 clamping-2 的均差
与超差比例均下降，其他用例不变。clamping-2 参考均差由 0.041805
降至 0.039457。macOS MVG 376 项通过、3 项跳过（Paris、可变字体
未配置，resvg 单跑），iPad ComparisonTests 185 项通过、2 项跳过
（Paris、Tiger 未配置）。圆连接用例中央局部重放与整图裁切的通道
均差为 0.000004，尚非逐字节一致。

### 第二百四十阶段 · 圆连接路径的局部重放精度

**定位**。第 239 阶段的 500×500 合成图复用 control-points-clamping-2
的路径，中央 250×250 窗口只包含两段长斜线。整图在 (223,365) 的绿色
通道为 2，窗口为 3，故通道均差为 1 / 250,000。将裁切原点改到 (21,19)
后另有 9 个通道相差 1。对出射直线，用两个端点求斜率 m，将下边界
平移半线宽乘 hypot(1,m)，设其在像素左边的相对高度为 t。取
F(u) = max(0,u)² / 2，则覆盖面积为
[F(t+m) − F(t) − F(t+m−1) + F(t−1)] / m。
这是对单位方格内直线下方面积的积分，与曲线细分、瓦片求交无关。
该点绿色为 2.500218，Alpha 为 4.98090，预乘 RGBA 应为 [0,3,0,5]。

**重放规则**。纯色圆连接描边在控制点绝对值经矩阵各项绝对值投影
并加上平移后两轴都不超过 16,384 时，保留原始笔坐标，把窗口平移放在
绘制变换中。更大的坐标继续使用视口附近的原点，避免损失 Float 精度。
仅改变笔坐标仍有 3 个通道不一致。对于圆连接的非零直线，当前段和
相邻段均从原始端点差求切向，直接生成两条有向偏移边，避免通过升阶
三次曲线的三分点反推方向。复用 LineSoup 的四字节填充位标记这两条边，
结构步长仍为 24 字节。跨瓦片的斜边在瓦片局部坐标内求交，避免先在
窗口坐标中舍入再减去瓦片原点。圆弧、曲线和零长度端帽保留原有细分。

**独立回归**。保留圆端与圆连接的横切线积分，补充出射边 7 个像素的
独立 RGBA 和 Alpha 精确断言。中央、非对齐扩大窗口、圆连接和起点端帽
四个窗口分别与整图裁切逐字节比较，累计 1,122,640 字节。沿用原有
显式重放窗口的零差异要求，不调整参考图与像素阈值。

**双端验收**。以 a26ad8cf 隔离验证，macOS 与 iPad 模拟器四个窗口
均与整图裁切逐字节一致。当前工作区另跑 macOS 圆连接专项也通过。
每端 resvg 严格检查 825 例，双后端合计 1,462 匹配、188 已知差异、
零意外结果。全集每端每后端 1,679 例，1,585 匹配、94 已知差异。
对比第 239 阶段，只有 Metal control-points-clamping-2.svg 的参考图
均差变化，由 0.039457 降至 0.039454。分类和超差比例均未变。
macOS MVG 376 项通过、3 项跳过（Paris 和可变字体未配置，resvg
单跑），iPad ComparisonTests 185 项通过、2 项跳过（Paris、Tiger
未配置）。

### 第二百四十一阶段 · 折返描边的非零绕数覆盖率

**复现**。以 `painting/stroke/control-points-clamping-1.svg` 的六条曲线
按 500×500 设备网格绘制。曲线末端的短控制柄令内侧偏移轮廓折返，
与回程水平边在像素内相交。旧解析覆盖率对整个像素累加带符号面积后
才取绝对值并限幅，重叠区的绕数为 2 或 −2 时，其多计的面积会填入
像素内原本透明的部分。前两处 Alpha 各偏高 55。

**几何对照**。以 Double 直接计算三次贝塞尔点和单位法线，得到内侧
偏移曲线。回程边上方取 128 条水平切线，每条用二分法在入弯段求
交点并积分可见宽度。下方已经由回程边覆盖，只计一次。按预乘绿色
[0,128,0,255] 分别计算四个通道。下表为原方向峰值所在的像素，
绕图心旋转 180° 后同样检查对应像素。新增检查限定 G、Alpha 与独立
积分各相差至多 1，R、B 必须精确为零。

| 线宽 | 像素 | 积分 G/A | 修复前 G/A | 修复后 G/A |
|---:|---|---|---|---|
| 20 | (412,412) | 91/180 | 118/235 | 91/181 |
| 10 | (337,337) | 91/182 | 119/237 | 91/182 |
| 5 | (293,281) | 102/203 | 121/240 | 102/203 |
| 2.5 | (246,234) | 83/166 | 90/179 | 84/167 |
| 1 | (211,198) | 100/199 | 121/241 | 100/199 |
| 0.5 | (174,161) | 81/162 | 88/175 | 81/162 |

**实现边界**。Metal 解析填充对每个像素记录完全横跨该像素的最上方
水平边。只有非零绕数路径同时存在部分覆盖的斜边时，才重扫
该瓦片中当前路径的线段，按水平边高度积分上部面积，计入原始背景绕数
与左边界修正。下部面积由原始总量相减得到。确认在像素内相交且有一侧
的绕数面积超过该侧面积时，才分别限幅、相加。沿用 30 位小数定点累加，
不依赖线段写入顺序。此修复限于水平切分，不覆盖任意方向的多重自交。
奇偶填充、MSAA、系统绘制、参考图和既有测试阈值均保持不变。

**参考图与几何的区别**。固定 PNG 六点的 Alpha 依次为 191、191、
208、143、208、159。第四处修复后与 PNG 相差 24，但与独立积分
仅差 1。保留两种比较，不能把固定 PNG 当作连续面积积分的精确值。
初版把竖边也纳入重算，影响了大量用例共用的矩形边框。用相同源码
替换回原着色器复核后，将重算限定到斜边与水平边相交的情况。

**全集对照**。macOS 和 iPad 模拟器各跑 resvg 1,679 例，每端系统和
Metal 各 1,585 匹配、94 已知差异。对比第 240 阶段，逐例分类不变，
系统误差不变。Metal 目标图均差由 0.159708 降至 0.159485，超差
像素从 497 降至 493。全集 Metal 均差下降 87 例、上升 19 例，
超差比例下降 14 例、上升 5 例。五个上升项均为嵌入或外链 SVG
图像，均差从 0.154456 到 0.155140，超差像素各增加 2 个，仍匹配。

**严格验收**。基于 97c7a11b 隔离并行改动，每端 825 例双后端合计
1,462 匹配、188 已知差异，无意外结果。macOS MVG 379 项通过，
3 项跳过（Paris、可变字体未配置，resvg 单跑）。iPad 模拟器
ComparisonTests 186 项通过，2 项跳过（Paris、Tiger 未配置）。
当前工作区另跑 macOS 折返专项通过。

### 第二百四十二阶段 · 图标内角的曲线弦误差

**逐像素复核**。在同一版程序中切换第 240、241 阶段的覆盖率内核，
导出 19 例的预乘 RGBA，与未修改的固定 PNG 逐点比较。只有五种图像
加载方式新增了超差像素。按实际变化位置分为三组。

- 8 个裁剪相关用例与 1 个 marker 用例共用同一个五角星。仅
  (203,187)、(296,187) 两点发生变化。每个像素的未覆盖梯形高
  1/2、两底宽 9/32 和 1/8，预乘 RGBA 应为 (0,115,0,229)。
  第 241 阶段符合解析面积，固定 PNG 为 (0,128,0,255)。
- 5 个文字装饰用例各变化 10 或 11 点，均未增加超差像素。抽查
  Noto Sans Regular 的 e 字腔。用字形二次轮廓、T 的塑形推进量
  486/1000 em、120 px 字号和 1.25 px 描边半宽积分，单层绿色
  在 (202,210)、(232,210) 的 Alpha 约为 226、223。两例单行非法
  装饰列表的实测为 227、225，固定 PNG 为 255、255。该抽查仅覆盖
  单层描边，不把嵌套装饰、渐变或字形其他边缘判为已逐点证明。
- 5 个嵌入与外链 SVG/SVGZ 用例共用 image.svg 图形。第 241 阶段
  每例变化 13 点，新增超差均在 S 和 V 的内角。图标背景不透明，
  原图 Alpha 均为 255，故另以透明底黑描边检查覆盖率，再以白底
  检查灰度。独立对照不依赖图像解码、参考 PNG 或系统光栅化。

**几何与修复**。100 单位图标映射至 [50,450]²，半线宽 1.007 px。
S 的 (176,307) 对三次曲线法向偏移做 128 行二分求交，白底灰度
72.76，透明底 Alpha 182。第 241 阶段灰度 78，固定 PNG 为 22。
V 的 (262,420) 由斜边平行偏移与水平边围成梯形，灰度 62.40，
透明底 Alpha 193。第 241 阶段灰度 62 正确，固定 PNG 为 0。
保留非零绕数面积修复。对相邻切向点积非正的三次曲线端点，由叉积
确定内侧，仅在原有多弦细分的首段或末段插入三个参数节点。保留原
内部节点、精确端点和原有输出预算检查。前段查询不跨越子路径标记。

**双端验证**。基于 c0ae329a 隔离并行改动。macOS MVG 381 项通过、
3 项跳过（Paris、可变字体未配置，resvg 单跑），iPad 模拟器
ComparisonTests 187 项通过、2 项跳过（Paris、Tiger 未配置）。
工作区另跑 macOS 内角与五角星专项通过。每端 resvg 全集 1,679 例，
系统、Metal 各 1,585 匹配、94 已知差异。严格 825 例双后端合计
1,462 匹配、188 已知差异。逐例状态、验收分类和超差比例均与第 241
阶段相同。系统均差不变，Metal 9 例下降、5 例上升（最大 0.000030）。
五个目标图标的均差均从 0.155140 降到 0.155122。没有修改参考图或
既有阈值。
macOS 最终整图回读确认五份 RGBA 逐字节相同，S、V 灰度为 73、62。
两点仍超出固定 PNG 阈值，均符合独立几何，未把它们改判为参考图匹配。

### 第二百四十三阶段 · 曲线末端节点与斜边折返

**复核范围**。切换第 241、242 阶段内核，比较 Metal 预乘 RGBA。
两个 orient=auto 用例的变化集中在绿色描边，M-C-C-3 有 9 个变化像素，
M-L-C 有 7 个。optimizeSpeed-on-SVG、no-height-on-svg、no-width-on-svg
在同版本下输出逐字节相同，各有 14 个变化像素。三份固定 PNG 的
图像比较结果不能替代图标原始几何。

**末端细分**。设原来的最后一个区间为 [n−1,n]。第 242 阶段为它
增加三个节点，却只对最后三次输出重映射参数，依次得到 n、n−0.5、
n−0.25、n。提前到达终点再折返会改变绕数面积。把第一次输出也
纳入重映射，从 n−0.75 开始，保持节点总数与精确终点不变。
以图标 G 的上部弯角正反向描边，用 Double 二分求三次曲线法线
偏移与扫描线的交点，每像素积分 512 行。白底 (388,306)、(388,307)
的灰度由 168、123 变为 174、127，积分为 174.41、127.46。
另测透明底预乘绿色与 Alpha。S 的 (201,306) 由 221 变为 227，
积分 227.54，固定值 191。三例各新增一个超差像素，仍计入统计。

**交点覆盖率**。非零绕数填充中，若沿相反方向贯穿像素行的两条
边交换左右顺序，在交换高度切分后分别限幅，再合并覆盖率。两边
均须进入本列，交点本身可在列外。单一水平回线仍走原来的切分，
多余交叉边或只跨部分行的边不走新分支。保留定点面积累加。
M-L-C 的 (248,153) 由直线与曲线内侧偏移求未覆盖宽度，描边
Alpha 约 202，叠加半透明蓝色 marker 后 RGBA 约 (0,51,128,229)。
M-C-C-3 的 (249,116)、(250,116) 位于标记外，按两条曲线之间
的空隙积分，Alpha 均约 253。测试同时检查有无 marker 的结果。

**回读**。M-L-C 该点由 (0,53,128,234) 变为 (0,51,128,228)，
固定 PNG 为 (0,46,127,219)。M-C-C-3 两点由 255 变为 253，
固定 PNG 为 255。两个用例的均差分别由 0.032255、0.047361
降至 0.032247、0.047359。三个图标仍逐字节相同，optimizeSpeed
均差从 1.697122 到 1.697155，两个缺省尺寸用例从 0.335142 到
0.335175。保持固定参考图和原阈值。

**附加核查**。marker-on-polygon 另有两个新增超差像素 (249,247)、
(250,252)，关于 (250,250) 中心对称，位于两条描边交叉处，远离
标记。在 y=247 处两条内边界为 L=251−1.25√10/3、R=247+1.25√2，
间距随 y 增加按 4/3 缩小。裁去列外三角形后覆盖面积为
1−3(L−R)²/8+(249−R)²/2 ≈ 0.713269，对应 (0,91,0,182)。
实测由 (0,100,0,199) 变为该值，固定 PNG 为 (0,114,0,228)。

**验收**。以 6bc03d91 为基线隔离并行修改，同一源码树先后测量两版
内核，避免把此前图像解码变化算入本阶段。macOS MVG 383 项通过、
3 项跳过（Paris、可变字体未配置，resvg 另跑），iPad 模拟器
ComparisonTests 188 项通过、2 项跳过（Paris、Tiger 未配置）。
每端 resvg 全集 1,679 例，系统与 Metal 各 1,585 匹配、94 已知差异。
严格 825 例双后端合计 1,462 匹配、188 已知差异，无新增验收失败。
逐例分类不变，系统误差不变。Metal 均差下降 87 例、上升 39 例，
超差比例下降 14 例、上升 4 例，后者共增加上述 5 个像素。

### 第二百四十四阶段 · 同向边的非零绕数覆盖率

**复核范围**。第 243 阶段两端 Metal 均差上升的 39 例，按前后
RGBA 差分图去重得到 21 组。超差像素增多的 4 例分为两组。

- marker-on-polygon 的两个新增超差点 Alpha 182 与两条描边的
  并集面积吻合，固定 PNG 为 228。将检查扩大到中心 10×10 像素，
  在每行取 512 个中点独立积分，另找到四处重复累计覆盖率。
  (248,249) 及其中心对称点的 Alpha 从 255 修正到 248，
  (251,249) 及其中心对称点从 199 修正到 143。后两点参考值为
  228，因此相对 PNG 多出两个超差点。正反点序分别验证。
- optimizeSpeed-on-SVG、no-height-on-svg、no-width-on-svg
  复用同一图标。S 的 (201,306) 仍为 227，独立估算约 227.54，
  固定 PNG 为 191。另用 V 两条直线的单位法向量推算外边界，
  在白底验证 (248,353)、(248,354)、(250,354) 的 RGB 分量
  分别由 65、77、0 变为 67、120、29，Alpha 保持 255。

**非零填充**。两条同向边跨越像素行时，将有符号面积按边方向归一，
减去两条边各自右侧的面积，还原左侧整数绕数。自左至右三个区域
的绕数依次为 n、n+1、n+2，只累计绕数非零区域的面积。两边在行内
交换次序时按交点分段，交点横坐标取两边计算结果的平均值。
侧边被瓦片截短时沿原直线恢复行端交点，避免圆连接 (159,248)
因重放原点不同出现 Alpha 244 与 217 的差异。保留奇偶规则、
水平折返和复杂多边情形的原处理。

**裁剪对照**。五角星交点取两条直线中先进入填充区的边，
逐行积分得到 (173,282) 和 (326,282) 的 Alpha 约 184.97。
实测由不透明变为 (0,93,0,185)，固定 PNG 为不透明绿色。

**验收**。在 213b9512 的隔离副本上仅替换本阶段内核和测试。
macOS MVG 386 项通过、3 项跳过（Paris、可变字体未配置，resvg
另跑）。iPad 模拟器 ComparisonTests 190 项通过、2 项跳过
（Paris、Tiger 未配置）。圆连接四块局部重放与整图裁切逐字节相同。
每端 resvg 全集 1,679 例，系统与 Metal 各 1,585 匹配、94 已知差异。
严格集 825 例双后端共 1,462 匹配、188 已知差异，逐例验收分类不变。
保持原参考图和阈值。

同基线对照，系统误差不变。Metal 的 39 例中均差下降 6 例、
上升 21 例、不变 12 例。三个图标各少一个超差像素，多边形由
2 个增至 4 个。全集均差下降 93 例、上升 51 例，超差比例下降
64 例、上升 26 例。下一步优先复核 open-path-with-round.svg，
均差由 0.010299 上升至 0.012249，超差像素从 1 个增至 9 个，
尚未独立判定其原因。

### 第二百四十五阶段 · 开放路径首尾重合的圆端帽

**定位**。open-path-with-round.svg 的开放路径回到起点，没有 Z。
500×500 设备坐标中，两枚半径 25 的端帽圆心均为 (375,125)。
第 244 阶段的同向边修正只在两条边跨越整行时生效。相对固定
PNG 新增的 8 个超差点都在右上弧，Alpha 均更接近圆的面积积分。
但相邻像素可能包含弧的细分节点，仍会先累加两份覆盖率再饱和。
例如 (383,101) 的理论 Alpha 为 130，原值 244，固定图 231，
修复后 122。(398,116) 的理论值也是 130，三个阶段依次为
245、123、122，固定图 248。

**实现**。在 Metal 平坦化解码开放子路径的端帽标记时，保留末点
与起点精确相等且起始切向非零的判定。仅当两端均为圆帽时，由末段
向首段切向生成一次外圆弧及内侧连接，跳过起始半圆。其他节点仍用
各自的连接样式，未把开放路径改为闭合路径。独立点保留两半圆。
未改动通用绕数积分、参考图和验收阈值。

**独立对照**。右上象限不含三角形填充或直线段主体。将每个像素
拆成全高条带和部分覆盖条带，使用 √(625−x²) 的原函数直接积分，
再乘以 (51,153,221,255) 得到预乘 RGBA。625 点中，固定 PNG、
第 244 阶段和修复版的各通道最大绝对偏差分别为 (24,71,103,118)、
(23,69,100,114)、(2,5,7,8)。沿用圆弧弓高 1/32 像素的误差上界。

**验收**。沿用第 244 阶段隔离副本，仅替换 flatten.metal 与
ComparisonTests.swift。正向、反向及独立零长度点的几何检查通过，
三块局部重放与整图裁切逐字节一致。macOS MVG 387 项通过、
3 项跳过（Paris、可变字体未配置，resvg 另跑），iPad 模拟器
ComparisonTests 191 项通过、2 项跳过（Paris、Tiger 未配置）。
两端 resvg 全集各 1,679 例，每后端 1,585 匹配、94 已知差异，
严格集各 825 例双后端合计 1,462 匹配、188 已知差异。
逐例验收分类不变。系统后端及其余 1,678 个 Metal 用例的均差和
超差比例均不变。目标例 Metal 对固定 PNG 均差从 0.012249 升至
0.017347，超差像素从 9 增至 33（系统后端为 32），仍匹配。
独立圆面积积分下 Alpha 偏差超过 12 的点从 25 降至 0。

### 第二百四十六阶段 · 闭合路径的虚线首尾边界

**定位**。从第 245 阶段全集按 Metal 与系统后端相对固定 PNG
的均差之差筛查。painting/stroke-dasharray/n-0.svg 的矩形边长
120，虚线序列为 40、0，四个顶点均为实段端点。零间隔不消除
两个相邻平端之间的断点。此前共享虚线展开只按首尾坐标判断是否
拼接，将已经结束的末段接回首段，在左上角额外生成斜接。
500×500 回读中，[75,100)×[75,100) 的 625 个像素均为
(0,128,0,255)，独立几何、系统绘制及固定图均为透明。

**实现**。GraphicsCore 的 dashedPath 在收尾前检查是否还有尚未
结束的实段。仅此时才允许跨闭合点连接首尾或恢复完整闭合轮廓。
保留原相位、间隔和展开预算。几何测试覆盖整周恰好一段、超过
一周的实段、多个实段及非零间隔。

**独立对照**。以四条宽 50 的轴对齐矩形条带求并集。相位为 0
时外角留空，偏移 20 时四个角均落在实段内部，补齐四个 25×25
的斜接区域。逐字节核对两个后端的预乘 RGBA，并单独核对跨过
左上角的 Metal 局部重放。

**系统后端**。半段偏移的独立对照发现 Quartz 原生虚线在闭合处
仍切断了连续实段，少画左上角的 625 个像素。SVGCGRenderer
对含零间隔和闭合轮廓的直线路径，在描边坐标系中用共享算法分段，
再交给 Quartz 生成描边。含曲线的路径、纯开放路径及已有的专用
连接和点轮廓处理仍走原分支。

**验收**。沿用第 245 阶段隔离副本。两端两个相位的整图 RGBA
均与独立几何逐字节一致，局部重放误差为零。macOS GraphicsCore
79 项通过，MVG 388 项通过、3 项跳过（Paris、可变字体未配置，
resvg 另跑）。iPad 模拟器 ComparisonTests 192 项通过、2 项跳过
（Paris、Tiger 未配置）。两端 resvg 全集各 1,679 例，每后端
1,585 匹配、94 已知差异。严格集各 825 例双后端合计 1,462 匹配、
188 已知差异。逐例分类不变。n-0.svg 的 Metal 均差由 0.242411
降至 0.003036，超差像素从 625 降至 0。其余 1,678 例 Metal 及
全部系统后端均差和超差比例不变，未修改参考图或阈值。

### 第二百四十七阶段 · 周期图块曲线填充精度

**定位**。第 246 阶段全集中，Metal 相对固定 PNG 的均差超过系统
后端最多的是 paint-servers/pattern/tiny-pattern-upscaled.svg。
2×2 图块放大 10 倍后，按 2.5 倍视口映射为 50×50 像素。普通
填充的 1/4 像素细分容差使圆弧内接折线损失面积，同一误差在各个
周期重复出现。取 [200,250)×[200,250) 内的完整图块，按半径 25
的圆逐像素积分。理论面积 625π ≈ 1963.50，Metal 的 Alpha 总和
除以 255 从 1941.09 提高至 1961.95，系统后端为 1960.98。

**实现**。首次按整个图块切换精度时，text-child.svg 的 Metal
均差由 0.683913 上升至 0.724564。改为仅在周期纹理重放时标记
图形填充路径，排除字形、裁剪与已展开的描边轮廓。分批和纹理
槽位重映射保留路径标记。编码器在样式字中使用位 16 表示图块填充。
Metal 对这些曲线以 1/64 设备像素控制欧拉螺线拟合和弦细分，
普通填充仍用 1/4，描边仍用 1/32。更密的折线会增加曲线图块的
线段开销，保留既有容量限制和纹理复用机制。

**独立对照**。复用第 245 阶段圆面积原函数，将像素映射到第一
象限。对照预乘 RGBA，单图块各通道最大绝对偏差由 (0,33,0,67)
降至 (0,2,0,4)，系统为 (0,4,0,7)，固定 PNG 为 (0,20,0,41)。
测试覆盖 3×2 个图块及跨越横纵周期边界的 Metal 局部重放。

**验收**。沿用第 246 阶段隔离副本。macOS MVG 389 项通过、
3 项跳过（Paris、可变字体未配置，resvg 另跑），iPad 模拟器
ComparisonTests 193 项通过、2 项跳过（Paris、Tiger 未配置）。
两端图块局部重放和整图裁切逐字节相同。两端 resvg 全集各
1,679 例，每后端 1,585 匹配、94 已知差异。严格集各 825 例
双后端合计 1,462 匹配、188 已知差异。逐例分类不变。
tiny-pattern-upscaled.svg 的 Metal 均差从 0.523237 降至
0.126195，超差像素从 4,936 降至 142。含 text-child.svg 在内的
其余 1,678 例 Metal 和全部系统后端均差、超差比例均未变动。
未修改参考图或像素阈值。

### 第二百四十八阶段 · 偏置卷积的输入精度

**定位**。第 247 阶段全集按两个后端对固定 PNG 的均差之差排序，
filters/feConvolveMatrix/bias=-0.5.svg 的 Metal 均差超过系统
后端最多。对两块不透明度为 0.75 的矩形，单层 Alpha 应为 0.75，
重叠处为 0.9375。常色区域的九点均值不变，减去 0.5 后量化到
8 位应为 64 和 112。此前图块和卷积源在偏置前已写入 8 位纹理，
读回值为 63 和 111。偏差只有一个色阶，超差比例不能揭示它。

**独立对照**。按整数坐标生成蓝色与黄色条块，先在 sRGB 合成，
再转线性 RGB，求 3×3 均值、施加偏置并转回预乘 sRGB。
对 [10,490)² 区域逐通道核算，第 247 阶段 RGBA 不同值数量为
(27614,27614,27608,64414)。输入改为 RGBA16Float 后剩余 368
个蓝色通道相差 1；RGBA32Float 对照四通道均无差异。固定 PNG
有 736 个蓝色通道与独立计算相差 1。自动测试去掉外围黑框，
复用 ConvolutionReference 逐字节比较整图，并核查跨图块局部重放。

**实现**。RasterPlan 从负偏置且不保留输入 Alpha 的卷积逆向追踪命名引用和零位移
透传，仅提升所读取的源图形或附加矢量输入及其递归图块的存储精度。
不穿过有实际运算的中间原语，不改变工作色彩空间、卷积核、输出
格式或无关分支。原为 RGBA8 的受影响表面每像素增加 12 字节，
纳入既有表面预算。

**验证**。初测同时提升正偏置输入精度时，bias=0.5.svg 的独立
对照均差由 0.007806 降至 0.000403，但固定 PNG 均差由 0.004712
升至 0.011459。该路径不涉及减小 Alpha，本阶段保留其原始精度。
macOS 包测试 390 通过、3 跳过（Paris、可变字体未配置，resvg 另跑），
iPad 模拟器 ComparisonTests 194 通过、2 跳过（Paris、Tiger 未配置）。
两端新增整图和局部重放误差均为零。resvg 每端全集 1,679 例，
系统与 Metal 各 1,585 匹配、94 已知差异；严格集每端 825 例，
每后端 731 匹配、94 已知差异。相对第 247 阶段，负偏置用例
Metal 固定 PNG 均差从 0.151016 降至 0.003766，独立对照均差从
0.147250 降至零。其余 Metal 和全部系统用例均差不变，所有用例
超差比例与分类不变。未改参考图或阈值。

### 第二百四十九阶段 · 大跨度圆弧填充覆盖率

**定位**。第 248 阶段 Metal 相对系统后端的固定 PNG 均差增量
以 rx-attribute-clamping.svg 和 ry-attribute-clamping.svg 最大。
两个圆角矩形的半径钳制后都得到圆。去掉重叠的红色底图与边框，
直接比较半径 200 设备像素的圆和等价矩形，仍能复现边缘覆盖不足。
普通填充按 1/4 像素拟合并细分，长弦切入圆盘使边缘偏透明。

**实现**。编码器用样式位 17 标记不透明纯色的大椭圆填充。只检查
四段三次曲线首尾相接的单个闭合轮廓，不扫描复杂路径。
四分之一椭圆的首尾切向控制向量之和等于弦向量的 4 tan(π/8)/3 倍。
该关系经仿射变换保持，作为细分提示使用，不改写控制点。
当四段向量残差均不超过各自弦长的万分之一且设备弦长均至少 256 像素
（16 个瓦片宽）时，将拟合与细分容差降至 1/128 设备像素。
更多弦段仍受原线段容量限制。短曲线、描边、裁剪与周期图块
沿用原策略。试验中对所有跨度和裁剪统一加密会改变阴影及
circle-shorthand-with-view-box.svg 的裁剪结果，未采用。
仅按弦长筛选普通填充时，混合子路径 M-L-Z-A.svg 与带模糊的半透明圆
content-outside-the-canvas-2.svg 固定图均差上升，因此先限定在
独立面积对照覆盖的完整不透明轮廓。

**独立对照**。按圆盘面积原函数逐像素计算预乘 RGBA，区分弦段
内切与标准三次曲线外凸（半径的约 0.0273%）。两种图形的 Metal
各通道最大负偏差绝对值由 (15,44,64,74) 降至 (1,1,2,2)，最大
正偏差为 (3,8,12,14)。系统对应为 (4,11,16,18) 与 (2,8,11,14)。

**验收**。编码器记录最外层半透明组的深度，离组后恢复判断。
两端混合子路径和模糊用例均恢复第 248 阶段指标。圆与钳制后的
矩形均通过独立 RGBA 对照，局部重放与整图裁切逐字节相同。
macOS 包测试 391 通过、3 跳过（Paris、可变字体未配置，resvg
单独运行），iPad 模拟器 ComparisonTests 195 通过、2 跳过
（Paris、Tiger 未配置）。两端 resvg 全集各 1,679 例，每后端
1,585 匹配、94 已知差异。严格集各 825 例，每后端 731 匹配、
94 已知差异。两端 Metal 均有 27 例均差和超差比例同时下降，
其余 Metal 与全部系统用例两项指标不变。rx、ry 钳制两例各自
均差由 0.239594 降至 0.141266，超差像素由 1,278 降至 753。
逐例分类不变，未改参考图或像素阈值。

### 第二百五十阶段 · 非等轴椭圆填充覆盖率

**定位**。shapes/ellipse/simple-case.svg 映射到 500×500 后，
半轴为 200 和 150，四段弦长均为 250 设备像素，未进入第 249
阶段的精细细分。去掉红色底图和边框，单独绘制不透明椭圆，
原 Metal 输出相对解析面积的最大 Alpha 偏差仍为 93，
局部重放与整图裁切还有 1 个通道相差 1。

**实现**。将编码器选择精细细分的最小弦长从 16 个瓦片宽调至
14 个（224 设备像素）。仍要求四段都满足弦长及控制向量条件，
保留完整闭合、不透明纯色和父组透明度检查。新增范围使用已有
1/128 像素细分，可能产生更多线段，沿用原容量限制。裁剪、描边、
周期图块和混合子路径的处理不变。

**独立对照**。将像素按椭圆中心折回第一象限，按上下边与椭圆的
交点分出完全覆盖和部分覆盖两段，后者对椭圆上缘积分并扣除底部
矩形面积。以该面积预乘填色 #39d 的四通道值。Metal 的 RGBA
最大绝对偏差由 (19,56,81,93) 降至 (3,8,12,14)，系统后端为
(4,9,13,14)。跨瓦片的 105×98 区域逐字节对照整图裁切。

**验收**。隔离副本中 macOS 包测试 392 通过、3 跳过（Paris、可变
字体未配置，resvg 单独运行），iPad 模拟器 ComparisonTests 196
通过、2 跳过（Paris、Tiger 未配置）。两端局部重放误差均为零。
两端 resvg 全集各 1,679 例，每后端 1,585 匹配、94 已知差异。
严格集各 825 例，每后端 731 匹配、94 已知差异。相对第 249
阶段，Metal 的 simple-case.svg 均差从 0.163844 降至 0.104842，
超差像素从 995 降至 640。省略 cx、cy 或两者的三个椭圆用例
两项指标也同时下降。其余 Metal 和全部系统用例两项指标不变，
所有分类不变。未改参考图或像素阈值。

### 第二百五十一阶段 · 大圆裁剪和直线相交的短圆弧

**定位**。circle-shorthand.svg 与 circle-shorthand-with-stroke-box.svg
在系统后端也与固定 PNG 有明显差异。为分离参考盒和光栅化因素，
保留对应的圆心与半径，用单层不透明矩形排除描边叠绘影响。
第 250 阶段的精细细分只用于填充，同样的圆作为裁剪路径时仍按
1/4 像素拟合。独立圆盘面积积分确认半径 200、175 时 Metal 预乘
RGBA 最大绝对偏差分别为 (15,44,64,74)、(15,46,66,77)。

**实现**。纯裁剪且不透明的完整大椭圆复用已有 1/128 像素细分。
仅提高裁剪精度时，view-box 圆与矩形相交的显式轮廓仍用粗弦，
对照超差比例升到 0.000384。该轮廓由直线和小圆心角的弧组成。
对不透明纯色闭合轮廓，编码器在设备空间检查两端控制向量的长度、
横向分量抵消及沿弦投影。圆心角为 θ 的三次圆弧，控制柄长与弦长
之比为 2/(3(1+cos(θ/2)))。两柄合计的归一化投影加上两倍该比值
等于 4/3。只对不超过 16 条命令的单轮廓检查，要求所有曲线均为
弦长至少 32 像素、扫角不超过 60° 的近似圆弧。这些条件仅选择
细分精度，不改控制点、绕向和资源上限。保留半透明父组、描边
和图案的原策略。

**对照**。以像素面积乘填色 #39d 的 RGBA。修复后两个半径的
Metal 峰值分别为 (3,8,12,14)、(3,7,11,13)。另用 150、200、250
直角三角形给出视口圆与正方形的交点，将圆形裁剪和显式相交路径
分别对照解析面积，最大 Alpha 偏差为 4、3。四例独立检查整图
与跨瓦片局部重放。

**验收**。在隔离副本中，macOS 包测试 393 通过、3 跳过（Paris、
可变字体未配置，resvg 另跑），iPad 模拟器 ComparisonTests 197
通过、2 跳过（Paris、Tiger 未配置）。两端四例的局部重放均与
整图裁切逐字节一致。resvg 全集每端 1,679 例，每后端 1,585
匹配、94 已知差异。严格集每端 825 例，每后端 731 匹配、94
已知差异。相对第 250 阶段，Metal 的三个圆形裁剪、一个透明度及
两个可见性用例均差与超差比例同时下降，其余 Metal 和所有系统
用例两项指标不变。view-box 的显式轮廓均差从 0.008744 降至
0.000696，超差像素从 24 降至零。默认与 stroke-box 圆形裁剪
仍与固定 PNG 有明显差异，保留已知差异分类。参考图、像素阈值
与所有用例的验收分类均未改动。

### 第二百五十二阶段 · 长轴较长的扁椭圆覆盖率与局部重放

**定位**。rx-and-ry-attributes-clamping-order.svg 的半轴映射为
200 和 100 设备像素，四分之一弧的弦长约 223.61，略低于 224。
percent-values.svg 的半轴为 200 和 50，弦长约 206.16。长轴
不变，缩短短轴使这两种椭圆都走了普通填充路径。去掉叠绘和
外框，独立积分复现 Metal 边缘偏差。直接复用大圆的欧拉螺线
细分后，两例局部重放仍各有 1 个通道与整图裁切相差 1。

**实现**。保留完整四段曲线、控制向量、不透明纯色、非半透明组
等条件。原先四段弦长均达标的椭圆仍用原有算法。对其余轮廓，
在设备空间检查两对相对顶点。若较长直径达到弦长 224 对应的
圆直径（224√2），编码器设置样式位 18。裁剪、描边及图案不变。

Metal 以每段起点所在像素为局部原点，控制点和输出顶点落到
1/4096 像素网格，瓦片内求交。令 m 为三次曲线两项二阶差分的
最大模长，二阶导数模长不超过 6m，等参数 n 段的弦误差上界为
3m/(4n²)。取 n 为 √(8m) 向上取整，在 1 至 100 段范围内以
3/32 像素为目标，触及上限时不保证该界。线段仍计入已有预算。

**独立对照**。沿用椭圆面积积分和原通道断言，保留第 250 阶段
4∶3 场景，增加钳制后的 2∶1 矩形和百分比尺寸的 4∶1 椭圆。
对固定 percent-values.png 的椭圆区域单独积分，参考图自身的
Alpha 与理论覆盖率最大相差约 57，因此单独检查参考图与解析
几何两套指标。

**验收**。两端 2∶1、4∶1 的 Metal 预乘 RGBA 最大绝对偏差分别由
(13,40,58,67)、(12,38,55,63) 降至 (5,13,19,22)、(4,14,19,22)。
三种椭圆的局部重放均与整图裁切逐字节一致。沿用第 251 阶段
隔离副本，macOS 包测试 393 通过、3 跳过（Paris、可变字体未配置，
resvg 另跑），iPad 模拟器 ComparisonTests 197 通过、2 跳过
（Paris、Tiger 未配置）。每端 resvg 全集 1,679 例，每后端
1,585 匹配、94 已知差异；严格集 825 例，每后端 731 匹配、
94 已知差异。Metal 半径钳制用例均差 0.130085 → 0.085045，
百分比用例 0.052374 → 0.051566，超差比例均下降。其他 Metal
与全部系统用例的两项指标及所有验收分类不变。未改参考图和阈值。

### 第二百五十三阶段 · 虚线圆的径向端帽与局部重放

**定位**。stroke-dashoffset/default.svg 使用半径 70、线宽 10、
虚线序列 10 20 的圆。先展平再沿弦长切分会累积弧长误差，
平端帽又垂直于弦，在圆弧端点偏离半径方向。移除外框并改用
非原色纯色，在 500 × 500 设备像素下复现边缘偏差。

**实现**。在画笔空间校验四段顺时针三次曲线的相对顶点和控制点，
只处理内半径为正、两端均为 butt 的标准虚线圆。把周长展开为
线段，沿用原有虚线相位、周期与预算检查。按弧长除以半径得到
角度，沿外弧正向、内弧反向构成环扇形，端帽沿半径连接。
角步长不大于 1/√(32R)，R 为外半径，弓高在画笔空间不超过
1/256 单位，轮廓扩展另限 500,000 条命令。椭圆、非标准曲线、
非平端帽和宽度达到直径的描边沿用通用处理。

**局部重放**。设备空间顶点在转为 Float 前对齐 1/4096 像素网格。
仅对齐顶点仍有一个通道相差 1。用样式位 19 标记已细分的环扇形，
直边直接写入线段缓冲，跨瓦片时在瓦片局部坐标内求交。

**独立对照**。在半径 162.5 至 187.5 的圆环内对每像素取 32 × 32
个子样本，以极角乘 175 后对 75 取余，小于 25 即着色。
预乘 RGBA 峰值偏差从 (14,43,63,72) 降至 (1,3,4,5)，
局部重放的逐字节绝对差总和从 19 降为 0。沿用原通道误差界。

**验收**。沿用第 252 阶段隔离副本。macOS 包测试 391 通过、
6 跳过，其中 Tiger 3 项单独补跑通过，resvg 另跑，Paris 和
可变字体未配置。iPad 模拟器 ComparisonTests 198 通过、2 跳过
（Paris、Tiger 未配置）。当前更名后的模块另在 macOS 跑通专项测试。
两端每后端 1,679 例中 1,585 匹配、94 已知差异，严格集 825 例
中 731 匹配、94 已知差异。Metal 14 个虚线圆用例均差和超差比例
均下降，默认偏移超差像素 806 → 648，毫米虚线 940 → 667。
其余 Metal 与全部系统用例两项指标不变，验收分类无变化。
未修改参考图或阈值。

### 第二百五十四阶段 · 圆角矩形填充覆盖率与局部重放

**定位**。shapes/rect/em-values.svg 与 percentage-values-2.svg
在设备空间分别为 400 × 400、400 × 200 的矩形，圆角半径分别为
100、50。按显式坐标积分，偏差集中在四角。直边与四分之一弧
交替的轮廓不符合完整椭圆的判定，原先按普通曲线容差展平。

**实现**。仅对不透明纯色填充检查闭合的四组直边与三次曲线。
每组要求入射控制柄与直边同向平行、两端控制向量之和满足
四分之一椭圆的弦比例，四角的设备弦长均不小于 32 像素。
样式位 20 让曲线复用第 252 阶段的 1/4096 像素局部网格与
瓦片内求交。按二阶差分上界 m 取 √(24m) 向上取整，以
1/32 像素为弦误差目标，仍限制每段最多 100 条线段。
直边与原扁椭圆的细分策略不变。

**独立对照**。去掉外框，以 #39d 填色。由已知边界和半径将
四角折叠至第一象限，按四分之一圆的面积原函数对像素积分，
另检查直边、内部和外部。沿用原 RGBA 通道误差界，对非瓦片
对齐区域逐字节比较整图裁切。

**验收**。两端 em 与百分比用例的预乘 RGBA 最大绝对偏差分别从
(14,41,60,69)、(15,43,61,71) 降至 (2,5,6,7)、(2,4,6,7)。
局部重放与整图裁切逐字节一致。第 253 阶段隔离环境中，macOS
包测试 392 通过、6 跳过（Tiger 三项、Paris、可变字体、单跑的
resvg），iPad 模拟器 ComparisonTests 199 通过、2 跳过（Paris、
Tiger）。当前工作区 macOS 另跑圆角专项和三项 MVG Tiger 均通过。
两端每后端 1,679 例中 1,585 匹配、94 已知差异，严格集 825 例中
731 匹配、94 已知差异。所有验收分类和系统后端指标不变。
Metal 16 例均差及超差比例下降，包括 8 例嵌入或外链 SVG。
em 用例超差像素从 346 降至 1，百分比用例从 129 降至 15。

**参考差异**。仅 shapes/rect/ex-values.svg 的 Metal 重绘对照
均差上升（10.624190 → 10.643377，超差像素 28,611 → 28,639）。
resvg 重绘中间行的形状横向区间为 [50,450)，Noto Sans 的
x 高度 536/1000 则给出 [53.6,482.4)，半径 107.2，已有显式坐标
对照仍等价。macOS 另用相同坐标，在直边插入共线点以强制通用
细分，每行取 256 个子行积分圆角横截面。通用与新细分相对理论
Alpha 的峰值偏差分别为 68、8，整图绝对差总和为 26,276、1,872。
保留字体度量与原验收标准，不改参考图。

### 第二百五十五阶段 · 圆角矩形裁剪覆盖率与局部重放

**定位**。masking/clipPath/clipPathUnits=objectBoundingBox.svg
将归一化的 (0.2, 0.2, 0.6, 0.6) 和半径 0.1 映射至 500 × 500
设备像素。第 254 阶段只对填充启用圆角精细细分，裁剪仍走普通
曲线展平。去掉外框后用同一轮廓分别测试包围盒坐标和用户坐标，
以区分坐标换算问题与边缘覆盖率问题。

**实现**。编码器在普通裁剪和不透明纯色填充间共用曲线样式选择，
让符合第 254 阶段条件的圆角裁剪复用样式位 20、瓦片局部求交及
原有细分上限。保留原有大椭圆判定，扁椭圆与短圆弧的专用处理
仍仅用于填充。未改变蒙版、半透明组及系统绘制逻辑。

**独立对照**。在 200 × 200 用户坐标中显式指定 (40,40,120,120)
与半径 20。要求两套坐标的整图 RGBA 逐字节相同，并按设备空间
[100,400) × [100,400) 和半径 50 独立积分。左右两个非瓦片对齐
区域覆盖四角，局部重放逐字节对照各自的整图裁切。原填充测试
共用同一积分函数，保留原坐标、通道阈值和局部对照。

**适用边界**。第一轮对所有圆角裁剪启用精细细分，
clip-path-with-transform-on-text.svg 的超差像素由 3,038 增至
3,040。非正方形文字包围盒会把归一化圆角映射成椭圆角。
最终版对裁剪另检查四角在设备空间中的两个控制柄是否等长且正交，
平方长度差和点积绝对值均以较长柄平方长度的 1e-4 为限。
等比旋转与镜像保留此性质，非圆形裁剪继续走原路径。
此条件不限制第 254 阶段的填充。

**验收**。macOS 上用第 254 阶段编码器复现两套坐标的预乘 RGBA
峰值偏差 (15,43,61,71)。修复后两端均为 (2,4,6,7)，两套坐标
整图相同，四角局部重放逐字节一致。沿用上一阶段隔离副本，
macOS 包测试 393 通过、6 跳过（Tiger 三项、Paris、可变字体、
另跑的 resvg），iPad 模拟器 ComparisonTests 200 通过、2 跳过
（Paris、Tiger）。当前工作区 macOS 另跑圆角、圆与椭圆、Tiger
共 7 项通过。

两端每后端 1,679 例中 1,585 匹配、94 已知差异，严格集 825 例
中 731 匹配、94 已知差异。Metal 的 clipPathUnits=objectBoundingBox、
clip-path-with-transform 和 on-clippath-objectBoundingBox 超差比例
分别从 0.0928%、0.0776%、0.1260% 降至 0，均差均下降。文字裁剪
恢复到第 254 阶段数值。其余 Metal 与所有系统用例均差、超差比例
及全部验收分类不变。未改参考图或阈值。

### 第二百五十六阶段 · 多圆裁剪并集覆盖率与局部重放

**定位**。masking/clipPath/overlapped-shapes-with-evenodd.svg 的
三个圆是同级裁剪图元。evenodd 分别作用于每条路径，三个区域
取并集。去掉外框并改填 #39d，独立计算每行 128 个子行的水平弦，
按左端点排序，合并重叠区间后按像素累加。以此对照预乘 RGBA，
区分边缘覆盖率误差和重叠区域错误挖空。

**细分**。多图元裁剪以离屏图层合成，同级圆走独立填充路径。
只在裁剪输入中标记非描边的填充轮廓。复用第 255 阶段设备空间
等长、正交的控制柄判定，要求四段闭合、每段符合四分之一弧比例且
弦长至少 32 像素。已有大椭圆分支优先，其余满足条件的圆复用
圆角细分与瓦片局部求交。普通内容、蒙版和滤镜输入不带该标记。

**离屏网格**。缩放 2.5 倍后，局部区域从 x = 77 开始时，
反向变换左右边界再求宽度会得到 200.00000000000003，乘回
设备尺度并向上取整将 500 列误扩为 501 列。轴对齐且含离屏裁剪
时直接沿用对齐后的整数设备尺寸，与滤镜路径一致。保留原有反向
映射的逻辑区域及非轴对齐变换处理。上下两块非瓦片对齐区域
分别核对局部重放与整图裁切的每个通道。

**无效子节点**。第一轮 g-is-not-a-valid-child.svg 的 Metal
超差像素由 1,992 增至 2,008，原因是场景遍历将 clipPath 直属
g 的后代错误并入裁剪轮廓，细分改变了多余圆的边缘覆盖率。共享场景
在裁剪遍历时跳过直属 g，保留节点和 ID。双后端以显式矩形的
RGBA 检查剩余合法轮廓，并在裁剪外用 use 引用组内圆验证引用仍有效。

**独立验收**。macOS 旧版三圆并集的预乘 RGBA 最大绝对偏差为
(14,41,60,69)，下方局部区域与整图裁切的字节绝对差总和为
25,820。只改细分时，整图偏差降至 (2,4,6,7)，下方局部差值
仍为 60,400。修正离屏尺寸后两端整图偏差均为 (2,4,6,7)，
两个区域与整图裁切均逐字节一致。

**回归**。沿用第 255 阶段隔离工程，避开并行模块更名。核对本阶段
渲染源码与工作区一致。macOS 和 iPad 模拟器的系统与 Metal 后端
各跑 1,679 例，1,585 匹配、94 存在差异。严格集各 825 例，
731 匹配、94 已知差异。逐项对比第 255 阶段，分类无变化，
均差和超差比例均无上升。未修改参考图或阈值。

| 裁剪用例 | 后端 | 均差变化 | 超差像素变化 |
| --- | --- | --- | --- |
| overlapped-shapes-with-evenodd | Metal | 0.097081 → 0.046243 | 774 → 377 |
| multiple-children | Metal | 0.013998 → 0.008057 | 82 → 0 |
| g-is-not-a-valid-child | Metal | 0.749383 → 0.005944 | 1,992 → 0 |
| g-is-not-a-valid-child | 系统 | 0.755089 → 0.004026 | 2,006 → 6 |

隔离工程 macOS 401 项中跳过 6 项，iPad 模拟器 ComparisonTests
204 项中跳过 2 项，均无失败。跳过项涉及 Paris、Tiger、可变字体
和单独执行的 resvg 套件。当前工作区另跑 macOS SVG 232 项及
本阶段两项裁剪对照，全部通过。

### 第二百五十七阶段 · 单圆裁剪的设备空间细分

**复现**。从 masking/clipPath/nested-clip-path.svg 提取外层圆，
去掉星形内裁剪与边框，以 #39d 矩形覆盖整幅画布。在 2.5 倍下
圆心为 (250, 250)，半径 150，每段四分之一弧的弦长约 212.13
像素，低于大椭圆路径的 224 像素门槛。单个轮廓直接编码为裁剪
命令，未经过第 256 阶段的离屏裁剪输入，导致同一个圆的边缘
精度取决于是否存在同级轮廓。

**处理**。直接裁剪和离屏裁剪填充共用设备空间圆弧判定。
四段闭合、控制柄等长正交、弦长至少 32 像素的标准圆使用精细
细分。保留大椭圆优先级、普通填充和非等轴椭圆的既有分支。

**独立像素对照**。用圆弧解析积分计算 500 × 500 全图的预乘
RGBA，完全在圆外的像素先返回零，避免反正弦越界。修复前
Metal 在圆的外接正方形内峰值误差为 (14,43,62,71)，修复后
全图为 (2,6,8,9)，系统后端为 (3,8,12,14)。双后端整图通道均差
从 0.095151 降至 0.010321，超差像素从 544 降至 0。局部区域
(319,57,113,92) 与整图裁切逐字节一致。

**固定参考图复核**。对 clip-path-on-child 和 clip-path-on-self，
分别把同一个圆裁剪放到星形路径和父 clipPath 上。只检查像素中心
与半径之差小于 0.71 像素、中心位于星形奇偶填充区且像素方块
不触及任一星边所在直线的 314 个像素。此时圆盘是唯一影响覆盖率
的边界。两张固定 PNG 的文件内容相同，在这组像素中，93 个
Alpha 与几何值相差超过 32。最大偏差位于 (340,369)，PNG 为
92，几何值为 159。
两种写法在该点均得到系统 155、Metal 157。独立对照沿用圆形
裁剪的各通道误差界，保留原参考图和阈值。

**双端回归**。使用第 256 阶段的隔离工程核对 macOS 和 iPad
模拟器，渲染改动与当前工作区一致。每端每后端 1,679 例中
1,585 匹配、94 有差异。严格集 825 例中 731 匹配、94 已知差异。
逐例分类无变化。系统后端指标不变。Metal 有 7 例变化，其中
5 例改善，nested-clip-path 均差从 0.039128 降至 0.025378，
超差像素从 233 降至 157。上述两例相同 PNG 的均差均从
0.015954 升至 0.019653，超差像素从 46 增至 100。按独立几何
结果保留细分，不以拟合这两张图为目标。

隔离工程 macOS 包测试 395 通过、6 跳过，iPad 模拟器
ComparisonTests 202 通过、2 跳过。跳过项涉及 Tiger、Paris、
可变字体和另行执行的 resvg。全量回归后补充的星形裁剪专项
在当前工作区 macOS 和隔离工程 iPad 模拟器单独验证。

### 第二百五十八阶段 · 圆形亮度蒙版与局部离屏网格

**复现**。从 masking/mask/with-clip-path.svg 和 on-a-small-object.svg
去掉边框，目标填色改为 #39d。第一例用灰度 128 的圆形蒙版叠加
方形裁剪，第二例在 objectBoundingBox 坐标内使用灰度 211 的圆。
两例映射到 500 × 500 画布后圆心均为 (250,250)，半径分别为
150、125。圆弧解析积分给出像素覆盖率，乘以中性灰亮度和目标
预乘通道值，再与系统、Metal 整图逐通道比较。两例都只在设备
坐标 [125,375) × [125,375) 内保留覆盖率，范围外验证透明黑。

**实现**。把离屏裁剪填充标记扩展到蒙版输入。只有未描边且
非描边展开的路径得到标记，沿用不透明纯色填充的编码条件和
设备空间四段圆弧判定。普通内容与滤镜输入不设置标记。蒙版
仍按自身的亮度或 Alpha 规则合成，几何细分不改变颜色换算。

**局部重放**。轴对齐蒙版与滤镜、裁剪共用已取整的设备尺寸，
避免将边界逆变换后再次放大并向上取整。例如局部原点 x = 77，
设备区间 [100,400) 以 2.5 倍反算再换回像素可能得到
300.00000000000006，额外的一列会改变采样位置。保留原有
旋转和斜切蒙版的局部轴与扩展采样处理。

**独立对照**。两端的预乘 RGBA 峰值绝对误差如下。

| 几何 | Metal 修复前（macOS） | Metal 修复后 | 系统 |
| --- | --- | --- | --- |
| 半径 150，灰度 128 | (7,22,32,36) | (1,3,3,4) | (2,5,7,8) |
| 半径 125，灰度 211 | (11,34,49,56) | (2,4,6,7) | (2,5,8,9) |

每例在 (77,98,139,191) 与 (303,251,132,157) 检查局部重放。
修复前第二例第一个区域与整图裁切的通道绝对差之和为 16,874，
修复后两端四个区域均逐字节一致。系统与 Metal 双后端整图均差
分别从 0.011609、0.062767 降至 0.001485、0.006145。

**参考图与回归**。沿用第 257 阶段隔离工程，核对本次改动的
四个渲染源文件与工作区相同。macOS 和 iPad 模拟器每端每后端
1,679 例中 1,585 匹配、94 有差异。严格集 825 例中 731 匹配、
94 已知差异。没有修改参考图或阈值，逐例分类不变。

系统指标不变。两端 Metal 均有 4 例改善。with-clip-path 的
超差像素从 71 降至 8，文字图案填充、描边和带图案的旋转下划线
也有改善。on-a-small-object 对固定 PNG 的均差从 0.027034
升至 0.027444，超差像素从 134 增至 139。对原图目标方框内的
Alpha 独立积分，固定 PNG 有 116 个像素误差超过 32，其中
(289,131) 的 Alpha 为 60，解析值约 125.44。独立测试的 Metal
整图 Alpha 峰值偏差从 56 降至 7，保留几何修复。

隔离工程 macOS 包测试 397 通过、6 跳过，iPad 模拟器
ComparisonTests 204 通过、2 跳过。跳过项包括 Tiger、Paris、
可变字体和另行运行的 resvg。当前工作区 macOS 另跑圆形蒙版、
单圆、星形和多圆裁剪 4 项，均通过。

### 第二百五十九阶段 · 半透明组内的圆盘覆盖率

**定位**。painting/opacity/group-opacity.svg 中三个圆的填色均
不透明，父组设置 0.5 透明度。原先进入半透明组后跳过全部圆弧
精细细分。第 221 阶段的量化核查只对比了组混合的舍入行为，
无法发现两版共同存在的圆弧逼近误差。

**编码**。区分普通填充、直接裁剪和半透明组内的填充。对组内
不透明纯色的四段闭合路径，在设备空间检查四分之一弧的控制柄
比例、等长与正交条件。每段弦长至少 32 像素且未触发 224 像素
大椭圆分支时，采用已有的精细细分与瓦片局部求交。组内其余
椭圆、非圆轮廓、描边和裁剪沿用原处理。保留第 249 阶段对大圆
模糊用例的处理，不改变组透明度、量化或混合公式。

**独立对照**。移除外框后在 500 × 500 画布上逐像素解析积分。
三个半径 100 的圆心依次为 (250,150)、(175,250)、(325,250)。
设红、绿、蓝三圆覆盖率为 r、g、b，按绘制顺序在透明背景上
叠绘，组内预乘 RGB 为 (r(1−g)(1−b), g(1−b), b)，Alpha 为
三个分量之和。最后四通道统一乘以 0.5 并量化，避免把组透明度
分别施加到三个圆上。

macOS 修复前 Metal 的 RGBA 峰值绝对偏差为 (35,34,34,34)，
修复后两端均为 (4,4,4,4)，系统为 (5,5,5,5)。去框用例的
双后端整图通道均差从 0.050598 降到 0.003390。局部区域
(93,69,318,145) 和 (77,211,342,176) 各自与整图裁切的字节
绝对差总和均从 2 降至 0。

**逐例复核**。沿用第 258 阶段的隔离工程，编码器与当前工作区
一致。两端系统后端指标不变。两端 Metal 各有 5 例均差和超差
比例同时下降，未发现上升。group-opacity 的均差从 0.237299
降至 0.192647，超差像素从 456 降至 112。painting/overflow
下的 auto-on-marker、inherit-on-marker-without-parent、
inherit-on-marker 和 visible-on-marker 均差均从 0.036091
降至 0.031995，超差像素从 70 降至 15。带模糊的大圆
content-outside-the-canvas-2 指标保持不变。

隔离工程 macOS 包测试 398 通过、6 跳过，iPad 模拟器
ComparisonTests 205 通过、2 跳过。跳过项涉及 Tiger、Paris、
可变字体及单独运行的 resvg。当前工作区 macOS 的组内三圆、
圆形蒙版、单圆裁剪、组透明度量化与半透明边缘 5 项专项通过。
macOS 和 iPad 模拟器的系统与 Metal 后端各运行 1,679 例，
1,585 匹配、94 有差异。严格集各 825 例，731 匹配、94 已知
差异。逐例分类不变，未修改参考图或放宽阈值。

### 第二百六十阶段 · 嵌套 SVG 与平移实例的圆盘填充

**定位**。structure/use/xlink-to-svg-element-with-x-y-on-use.svg
在嵌套 SVG 内绘制一个圆，再通过 use 平移复制。两个圆不重叠。
第 259 阶段已经对半透明组中的中等尺寸圆盘细分，但同样的圆在
普通不透明填充中仍使用较粗的折线，颜色与 Alpha 偏差集中在圆周。

**独立对照**。去掉边框，填色改为 #39d。在 500 × 500 画布中，
两个圆的半径均为 100，圆心分别是 (125,125) 和 (375,375)。
上下半幅各自用圆弧解析积分计算像素覆盖率，乘以 (51,153,221,255)
后逐通道核对。分别取 (37,17,191,154) 和 (287,267,191,154)
验证两处局部重放。macOS 修复前 Metal 的 RGBA 峰值绝对偏差为
(14,41,60,69)，第二块局部区域还与整图裁切相差一个通道的 1 LSB。

**范围核查**。首次将精细细分推广到所有普通不透明圆形填充后，
两端 Metal 各有 27 例均差和超差比例同时升高。包括 23 例原生与
CSS 投影、1 例 feImage、2 例省略单轴半径的椭圆和 1 例嵌套
视口。保留滤镜离屏输入原先的采样方式，并限制新增细分的尺寸。

**处理**。在 RasterPlan 创建的页面重放中仅标记直接记录的形状，
包含子显示列表内的形状。字形、原生描边、描边展开、离屏图案
和滤镜输入不设置页面填充标记。仅对不透明纯色的完整四段圆盘
复用设备空间弧段判定。标准四分之一圆三次曲线的最大径向外凸约为
0.000273 R。为使该项小于 1/32 像素，新增分支限定设备弦长
32 到 160 像素，对应最大半径约 113.14 像素。保留原有大椭圆、
蒙版、裁剪与半透明组的细分条件。

**验收**。两端新用例的 Metal 峰值绝对偏差为 (2,5,6,7)，系统为
(3,6,8,9)。双后端整图通道均差从 0.114981 降至 0.008556，
超差像素从 672 降至 0。两个区域分别与整图裁切逐字节一致。

沿用第 259 阶段隔离工程，macOS 包测试 399 通过、6 跳过，
iPad 模拟器 ComparisonTests 206 通过、2 跳过。跳过项涉及
Tiger、Paris、可变字体与另行执行的 resvg。当前工作区 macOS
另跑平移实例、圆形蒙版、单圆裁剪、半透明组三圆、组透明度量化
和半透明边缘 6 项，均通过。

**逐例复核**。核对隔离工程四个渲染源文件与当前工作区一致。
macOS 和 iPad 模拟器的系统与 Metal 各运行 1,679 例，1,585
匹配、94 有差异。严格集各 825 例，731 匹配、94 已知差异。
与第 259 阶段相比，两端系统指标不变，Metal 各 14 例均差下降，
其中 6 例超差比例也下降。平移实例的固定图均差从 0.049476
降至 0.041112，超差像素从 321 降至 198。首轮升高的 27 例
两项指标均恢复到第 259 阶段。逐例分类不变，没有均差或超差
比例上升的用例，未修改参考图或放宽阈值。

### 第二百六十一阶段 · 半透明小圆标记与离屏像素网格

**复现**。从 `painting/shape-rendering/path-with-marker.svg` 保留
五角星的顶点、标记视口与 2.5 倍映射，移除星形填充和外框，
改用不等通道的 `#39d` 和组透明度 0.8。五个圆的设备半径为 15，
纵向圆心落在半像素。每行独立积分 128 条水平圆弦，计算与单位
像素的相交长度，生成 500 × 500 预乘 RGBA 整图。逐通道检查
峰值，另对顶部与底部两个区域逐字节核对 Metal 局部重放。

**处理**。Metal 的四分之一圆弦长约 21.21 像素，未触发原来
32 像素起的圆弧细分。仅对半透明组内不透明纯色的四段圆弧，
把启用精细细分的最短设备弦长降到 16 像素。页面普通填充和
裁剪沿用原条件。Quartz 单独加密曲线仍有 21 级 Alpha 偏差。
轴对齐组先在设备空间取整，再经用户坐标反算高度，51 像素会
变成 51.00000000000001，向上取整到 52 再缩回 51。无滤镜组
也直接复用已对齐的设备尺寸，无需额外采样表面。

**验收**。独立整图对照的 RGBA 峰值绝对偏差，系统从
(6,15,20,24) 降到 (1,2,3,3)，Metal 从 (8,22,33,38) 降到
(1,3,4,6)。两端双后端整图通道均差从 0.030975 降到 0.001460，
两个 Metal 局部重放区域与整图裁切逐字节一致。

沿用第 260 阶段隔离工程，适配模块名称。macOS 包测试 400
通过、6 跳过，iPad 模拟器 ComparisonTests 207 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体与另行执行的 resvg。
当前工作区 macOS 另跑 7 项专项测试，全部通过。

**逐例复核**。macOS 与 iPad 模拟器的系统和 Metal 各跑 1,679
例，1,585 匹配、94 有差异。严格集各 825 例，731 匹配、94
已知差异。相对第 260 阶段，两端系统各 32 例均差下降、15 例
超差比例下降，Metal 各 2 例均差下降、1 例超差比例下降。
`path-with-marker.svg` 系统均差从 0.180314 降至 0.167932，
Metal 从 0.185246 降至 0.170876，Metal 超差比例从 0.4424%
降至 0.4152%。逐例分类不变，两项指标均无上升。参考图和像素
阈值未变。

### 第二百六十二阶段 · 小圆标记的普通填充与填充透明度

**复现**。沿用第 261 阶段从 `path-with-marker.svg` 提取的五个
半像素圆心和半径 15 的独立几何。在同一场景分别设置不透明填充、
`fill-opacity="0.8"` 与 `opacity="0.8"`。原始参考图使用第三种
写法，前两种为独立构造的变体。每个变体按实际透明度计算预乘
RGBA 期望值，复用每行 128 条圆弦的积分及原有通道误差公式。

**处理**。不透明页面圆盘的四分之一圆弦长约 21.21，低于原先的
32 像素细分起点。设置填充透明度后，纯色本身带 Alpha，编码器
跳过了不透明纯色分支。页面圆盘的设备弦长范围改为 16 至 160
像素，保留四段三次曲线闭合、控制柄与设备空间正交等长检查。
半透明纯色填充仅启用圆盘细分，不启用大椭圆或短弧的其他标记。
保留组透明度、裁剪、图案及描边各自的分支。

**独立对照**。不透明填充的 Metal 峰值绝对偏差从 (10,28,40,46)
降到 (1,4,6,7)，填充透明度变体从 (8,23,33,38) 降到 (1,4,4,6)。
组透明度变体保持 (1,3,4,6)。与系统后端相比，前两种整图通道
均差分别从 0.03547 和 0.02899 降至 0.00192 和 0.00166。
三种写法的两个 Metal 局部区域均与整图裁切逐字节一致。

**双端回归**。当前工作区 macOS 9 项专项测试通过。沿用第 261
阶段的隔离工程，适配模块名。macOS 包测试 402 通过、6 跳过，
iPad 模拟器 ComparisonTests 209 通过、2 跳过。跳过项涉及
Tiger、Paris、可变字体与单独执行的 resvg。两端系统与 Metal
各跑 1,679 例，1,585 匹配、94 有差异。严格集各跑 825 例，
731 匹配、94 已知差异。与第 261 阶段相比，逐例分类、均差与
超差比例均未变化。固定图差异仍集中在滤镜（53 例），本次两项
修复由独立变体检出，未改变固定参考图或放宽像素阈值。

### 第二百六十三阶段 · 小圆裁剪与半透明组

**复现**。从仍有固定图差异的 `circle-shorthand.svg` 和
`circle-shorthand-with-stroke-box.svg` 构造半径 15 的小尺寸对照。
在 64 × 64 画布上分别裁剪边长 30 的矩形、边长 26 加 4 像素同色
描边的矩形，并用显式圆形 `clipPath` 裁剪铺满画布的矩形。三者
预期均为圆心 (32,32) 的同一圆盘。分别设置组透明度 1 和 0.8，
按圆与单位像素相交面积的解析积分核对整图预乘 RGBA，并逐字节
对照跨越圆边的 26 × 29 局部重放与整图裁切。

**处理**。圆形裁剪的四分之一圆弦长约 21.21 像素，落在此前
页面填充和裁剪的两个细分起点之间。将裁剪的最短设备弦长从
32 调整为 16 像素，保留离屏填充的原判定。半透明组内原来跳过
了纯裁剪的曲线判定，现对不透明裁剪复用组内的四段圆弧检查，
不改变透明度合成、其他混合模式或非圆形轮廓的细分方式。

**独立对照**。三种写法的 Metal 峰值绝对偏差相同。不透明时
从 (12,36,52,59) 降至 (1,4,6,6)，组透明度 0.8 时从
(10,29,41,48) 降至 (1,3,4,5)。系统后端分别为 (1,2,3,4)
和 (1,2,3,3)。六组局部重放均与整图裁切逐字节一致。

**双端验收**。当前工作区 macOS 12 项专项测试通过。沿用第 262
阶段隔离工程并核对编码器和适配模块名后的对照测试。macOS 包测试
403 通过、6 跳过，iPad 模拟器 ComparisonTests 210 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体和另行执行的 resvg。两端系统与
Metal 各运行 1,679 例，1,585 匹配、94 有差异。严格集各 825 例，
731 匹配、94 已知差异。逐例分类、均差和超差比例与第 262 阶段
一致。修复由小尺寸变体检出，原尺寸两例仍计入固定图差异。
未修改参考图或放宽像素阈值。

### 第二百六十四阶段 · 小圆亮度与 Alpha 蒙版

**定位**。第 263 阶段 `masking/mask` 的固定图差异为
`invalid-FuncIRI.svg`、`recursive-on-child.svg` 和
`recursive-on-self.svg`。这些用例涉及失效或循环引用，不能据此
推断圆边的覆盖率。另从已匹配的 `on-a-small-object.svg` 缩小到
设备半径 15，检查裁剪与蒙版作为离屏输入时的边缘精度。

**实现**。不透明圆形蒙版的四分之一圆弦长约 21.21 像素，低于
原来的 32 像素细分起点。把蒙版和离屏裁剪输入的起点统一到
16 像素。半透明纯色原本只有页面填充才参与圆盘判定，现也覆盖
这两类输入。保留设备弦长 160 像素的半透明圆盘上限、不透明大
椭圆的原有分支及普通滤镜输入的细分条件。

**独立对照**。用 `userSpaceOnUse` 和 `objectBoundingBox` 分别
定位同一圆盘。复用第 263 阶段的解析面积积分，对照整图预乘
RGBA。浅灰亮度蒙版按 211/255 计算，黑色 Alpha 蒙版只使用
透明度，另测填充透明度 0.8 的白色亮度蒙版与黑色 Alpha 蒙版。
两种坐标系的 Metal 峰值绝对偏差一致，浅灰从 (10,29,43,49)
降至 (1,4,6,6)，不透明黑色从 (12,35,51,59) 降至 (1,4,6,6)，
两种半透明输入从 (10,29,41,48) 降至 (1,3,4,5)。八组局部
重放均与整图裁切逐字节一致。

**双端验收**。当前工作区 macOS 13 项专项测试通过。沿用第 263
阶段隔离工程，核对编码器与适配模块名后的测试源码。macOS 包测试
404 通过、6 跳过，iPad 模拟器 ComparisonTests 211 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体及单独执行的 resvg。两端系统
与 Metal 各运行 1,679 例，1,585 匹配、94 有差异。严格集各 825
例，731 匹配、94 已知差异。逐例分类、均差、超差比例与第 263
阶段完全一致。未修改固定参考图或放宽像素阈值。

### 第二百六十五阶段 · 纯偏移滤镜的圆盘填充精度

**定位**。第 264 阶段的滤镜固定图差异里，五例含圆形的
`FillPaint` 或 `StrokePaint` 用例还涉及画刷输入。为单独核对
源图形边缘，构造只平移 `SourceGraphic` 的变体。64 × 64 画布上
直接绘制半径 15 的圆盘，另把圆心预先逆移，再通过一层或两层
`feOffset` 每层平移 (5, −3)。三者的最终圆心都是 (32,32)。
整数位移没有改变采样位置相对圆心的关系，但偏移层创建的重放器
没有沿用页面填充的曲线细分精度。

**实现**。把偏移浮点表面的滤镜链判定提取为 `isOffsetChain`。
仅当没有附加裁剪、蒙版或独立输入槽，且链中只含偏移或结果
引用、至少一项偏移非零时，离屏源采用页面填充精度。将重放器
的 `isPage` 更名为
`usesPageFillPrecision`，保留描边展开和字形的原有处理。
不改变采样器、表面格式或其他滤镜的精度策略。

**独立对照**。按圆与单位像素相交面积核对预乘 RGBA。两种偏移
深度下，不透明填充的 Metal 峰值绝对偏差从 (12,36,52,59)
降至 (1,4,6,6)，填充透明度 0.8 时从 (9,29,41,48) 降至
(1,3,4,5)。两种透明度下，单层与嵌套偏移的 Metal 整图分别与
直接绘制逐字节一致，六组局部重放也分别与整图裁切逐字节一致。

**回退核查**。首轮两端 `filters/feImage/svg.svg` 的 Metal 均差
从 2.249458 升至 2.249760，超差像素增加 1 个。仅排除独立输入
槽仍会复现。链首的 `feImage` 直接替换源并保留零偏移占位，要求
存在非零偏移后，均差与超差比例均恢复到第 264 阶段水平。

**双端验收**。当前工作区 macOS 20 项专项测试通过。沿用第 264
阶段隔离工程，核对三个实现文件与适配模块名后的测试源码。macOS
包测试 405 通过、6 跳过，iPad 模拟器 ComparisonTests 212 通过、
2 跳过。跳过项涉及 Tiger、Paris、可变字体和单独执行的 resvg。
双端系统与 Metal 各跑 1,679 例，1,585 匹配、94 有差异。严格集各
825 例，731 匹配、94 已知差异。逐例分类、均差和超差比例均与
第 264 阶段一致。未修改参考图或放宽像素阈值。

### 第二百六十六阶段 · 逐像素颜色滤镜的圆盘填充精度

**核查**。第 265 阶段 94 个固定图差异中有 53 个滤镜用例。
`feColorMatrix` 目录的 16 例和 `feComponentTransfer` 目录的
22 例在两端双后端已匹配。继续用独立变体核查源图形覆盖率，
发现单独交换红蓝通道或应用恒等 Alpha 传递也会使小圆边缘内缩。
原因是进入颜色滤镜后，离屏源图形没有采用页面绘制的圆弧细分。

**实现**。无附加裁剪、蒙版和独立输入槽时，非空且仅包含颜色
矩阵和通道传递的链采用页面填充精度。纯偏移链仍要求存在非零
位移，保留 `feImage` 零偏移占位的处理。包含空间采样的混合链
仍按原策略处理。颜色运算、表面格式及像素比较阈值保持不变。

**独立对照**。在 sRGB 中将 `#d93` 的红蓝通道交换为 `#39d`，
分别测试单独的矩阵、恒等 Alpha 传递和两者串联。以直接绘制
`#39d` 为对照，另按设备半径 15 的圆与单位像素相交面积核对
预乘 RGBA。三条滤镜路径的不透明峰值绝对偏差从 (12,36,52,59)
降至 (1,4,6,6)，填充透明度 0.8 时从 (9,29,41,48) 降至
(1,3,4,5)。六个滤镜输出与相应的 Metal 直接绘制整图逐字节
一致，含两组直接绘制的八组局部重放均与整图裁切逐字节一致。

**双端验收**。当前工作区 macOS 25 项专项测试通过。沿用第 265
阶段隔离工程，核对实现与适配模块名后的测试源码。macOS 包测试
406 通过、6 跳过，iPad 模拟器 ComparisonTests 213 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体与另行执行的 resvg。两端系统
与 Metal 各运行 1,679 例，1,585 匹配、94 有差异。严格集各 825
例，731 匹配、94 已知差异。逐例分类、均差和超差比例均与第 265
阶段一致。本次修复由独立变体检出，未修改参考图或放宽像素阈值。

### 第二百六十七阶段 · 偏移与逐像素颜色滤镜混合链

**问题与修复**。单独平移和逐像素调色都能保留页面圆弧细分精度，
但两者串联时，Metal 离屏源图形会回到较粗的细分，圆边向内收缩。
在无独立输入槽、裁剪和蒙版的情况下，允许颜色矩阵和通道传递
之间或两端出现非零偏移。混合链中的零偏移仍可能是 `feImage`
占位，保留原处理。纯偏移链与其他空间滤镜的策略不变。

**独立对照**。将半径 15 的圆心预置于 (27,35)，经 (5,−3) 平移后
与直接绘制的 (32,32) 圆重合。分别验证红蓝交换、恒等 Alpha 传递
在偏移之前和之后的四种排列，以及偏移位于两者之间的三步链。
按圆与单位像素的相交面积核对预乘 RGBA。Metal 不透明圆的峰值
绝对偏差从 (12,36,52,59) 降至 (1,4,6,6)，填充透明度 0.8 时从
(9,29,41,48) 降至 (1,3,4,5)。十组新增输出均与对应的 Metal
直接绘制逐字节相同，局部重放也与整图裁切逐字节相同。

**双端验收**。当前工作区 macOS 25 项专项通过。沿用第 266 阶段的
隔离工程，核对实现和适配模块名后的测试源码。macOS 包测试 406
通过、6 跳过，iPad 模拟器 ComparisonTests 213 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体及另行执行的 resvg。两端系统
与 Metal 每组全量 1,679 例，1,585 匹配，严格集 825 例，731 匹配。
两套测试均保留 94 个已知差异。与第 266 阶段逐例比较，匹配状态、
验收分类、均差和超差像素比例均无变化。新增变体独立检出本问题，
未修改参考图或放宽阈值。

### 第二百六十八阶段 · 零位移与滤镜占位步骤

**归因**。第 267 阶段的 94 个固定图差异中有 53 个滤镜用例，
其中 3 个涉及 `feImage`。复核图像输入时发现，真实的零位移
`feOffset` 和编译器为图像等输入保留的零偏移槽使用同一数值表示。
只看偏移量会让真实零位移的源圆退回较粗的离屏细分。

**实现**。SVG 在编译 `feOffset` 时按实际步骤索引记录零位移，
包括省略 dx、dy 的情况。录制时把该标记传给 Metal 的图层精度
判定。纯偏移链中有真实偏移，或逐像素颜色链中的偏移均为真实
偏移时，沿用页面填充精度。保留原有独立输入、裁剪与蒙版限制，
不改变合成占位槽、像素网格对齐、采样边界或表面格式。

**独立对照**。分别检查显式和默认零偏移、零偏移与红蓝交换或
恒等 Alpha 传递的四种前后排列、两种颜色操作之间的零偏移。
对圆心 (32,32)、半径 15 的圆按单位像素相交面积计算预乘 RGBA。
七种排列的不透明 Metal 峰值绝对偏差从 (12,36,52,59) 降至
(1,4,6,6)，填充透明度 0.8 时从 (9,29,41,48) 降至 (1,3,4,5)。
14 组结果与 Metal 直接绘制逐字节一致，局部重放与整图裁切一致。

**双端验收**。当前工作区 macOS 25 项专项通过。沿用第 267 阶段
隔离工程，核对五份实现文件和适配模块名后的测试源码。macOS 包测试
406 通过、6 跳过，iPad 模拟器 ComparisonTests 213 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体与另行执行的 resvg。两端系统和
Metal 各跑全量 1,679 例，1,585 匹配，严格集 825 例，731 匹配。
两套均有 94 个已知差异，逐例分类、均差和超差比例与第 267 阶段
一致。两端 `filters/feImage/svg.svg` 的 Metal 均差保持 2.249458。
三例 feImage 固定图差异均为递归引用，未将其计作零偏移修复。
参考图和像素阈值不变。

### 第二百六十九阶段 · 命名结果与 SourceGraphic 回读

**核查**。第 268 阶段剩余的 53 个滤镜固定图差异中有 19 个包含
`feOffset`，没有直接声明命名结果的用例。为隔离输入选择和图形
覆盖率，在独立圆盘对照中先交换红蓝通道，再绕过该结果读取
已保存的表面。原实现能恢复圆心颜色，但 Metal 圆边向内收缩。

**实现**。颜色矩阵、通道传递与平移串联时，读取已有结果的
`reference` 步骤只切换输入，不重新采样。SVG 编译器显式标识
为复用 `SourceGraphic` 保留的首槽，录制器将它和真实零位移
都标为透传。两种回读均可沿用页面圆弧细分精度。仍检查整条
滤镜链，保留独立输入、蒙版、裁剪及图像替换占位的原处理。

**独立对照**。保存零位移或 (5,−3) 平移结果后回读、回读后再
交换红蓝通道、恢复原图及恢复后平移，共五种路径。两种透明度
下都按半径 15 的圆与单位像素相交面积核对预乘 RGBA。Metal 的
不透明峰值绝对偏差从 (12,36,52,59) 降至 (1,4,6,6)，透明度
0.8 时从 (9,29,41,48) 降至 (1,3,4,5)。10 组整图均与直接绘制
逐字节一致，局部重放与整图裁切也逐字节一致。

**双端验收**。工作区 macOS 专项 25 项通过。沿用第 268 阶段隔离
工程，核对四份实现文件及适配模块名后的测试源码。macOS 包测试
406 通过、6 跳过，iPad 模拟器 ComparisonTests 213 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体和单独执行的 resvg。两端系统
与 Metal 各运行 1,679 例，1,585 匹配。严格集各 825 例，731 匹配。
两套均保留 94 个已知差异。与第 268 阶段相比，逐例匹配状态、
验收分类、均差与超差像素比例均未改变。未修改参考图或放宽阈值。

### 第二百七十阶段 · SourceAlpha 提取与复用

**核查**。第 269 阶段的 94 个固定图差异中，直接写入 `SourceAlpha`
的两例是 `feSpecularLighting/specularExponent=0.svg` 和
`feSpecularLighting/with-feDistantLight.svg`。二者均对径向渐变
矩形施加光照。另用纯色圆盘隔离 Alpha 提取，发现 Metal 虽然正确
清除了 RGB，仍因提取步骤被当作一般合成而降低了源圆的细分精度。

**实现**。仅识别从同一已保存表面读取、只取前景 Alpha、算术
系数为 (0,1,0,0) 且无原语区域及输入裁剪的合成步骤。该操作
保留源几何，允许与逐像素调色、平移和结果回读共用页面填充精度。
仍检查整条链和图层的输入、蒙版及裁剪条件。光照、一般双输入
合成和滤镜本身的计算均未改变。

**独立对照**。对不透明及填充透明度 0.8 的彩色圆盘，分别测试
零位移提取、平移 (5,−3)、恒等通道传递、清空当前 Alpha 后恢复
和重复读取已保存的 Alpha。按半径 15 的圆与单位像素相交面积
计算预乘 RGBA，要求 RGB 各通道严格为零。Metal 的 Alpha 峰值
绝对偏差分别从 59、48 降至 6、5，系统后端分别为 4、3。
10 组滤镜输出均与直接绘制黑色圆盘逐字节一致，两组直接绘制
和 10 组滤镜的 Metal 局部重放均与整图裁切逐字节一致。

**双端验收**。工作区 macOS 专项 26 项通过。沿用第 269 阶段隔离
工程，核对实现与适配模块名后的测试源码。macOS 包测试 407 通过、
6 跳过，iPad 模拟器 ComparisonTests 214 通过、2 跳过。跳过项涉及
Tiger、Paris、可变字体和另行执行的 resvg。两端系统与 Metal 各跑
全量 1,679 例，1,585 匹配，严格集 825 例，731 匹配。均保留 94 个
已知差异，含上述两例光照。逐例匹配状态、验收分类、均差和超差
比例均与第 269 阶段一致。未修改参考图或放宽像素阈值。

### 第二百七十一阶段 · feComposite 单输入算术复制

**核查**。第 270 阶段剩余的 94 个固定图差异中，原始 SVG 均未
直接声明 `feComposite`。从上一阶段的 Alpha 提取扩展到独立双槽
对照后发现，虽然算术系数仅选择一个输入，Metal 仍因另一槽指向
不同表面而降低源圆细分精度。复制完整颜色时也能复现。

**实现**。无原语区域和输入裁剪时，算术系数恰为 (0,1,0,0) 或
(0,0,1,0) 的步骤复制前景或背景。允许所选槽读取完整颜色或仅取
Alpha，未选槽无需与所选槽相同。整条滤镜链仍须保留几何，图层
仍排除额外输入、蒙版和裁剪。未修改合成公式和其他系数的处理。

**独立对照**。先清空 Alpha 得到透明的命名表面，再让两个输入槽
分别接收该表面和原图或原图 Alpha。交换输入顺序并相应选用 k2
或 k3，确保误选输入会在圆心暴露。按半径 15 的圆与单位像素相交
面积计算预乘 RGBA。Metal 复制彩色圆盘时，不透明峰值绝对偏差
从 (12,36,52,59) 降至 (1,4,6,6)，填充透明度 0.8 时从
(9,29,41,48) 降至 (1,3,4,5)。仅复制 Alpha 的峰值偏差也分别从
59、48 降至 6、5，RGB 严格为零。8 组滤镜输出与直接绘制逐字节
一致，含 4 组直接绘制的 12 组局部重放均与整图裁切逐字节一致。

**双端验收**。工作区 macOS 专项 27 项通过。沿用第 270 阶段隔离
工程，核对实现及适配模块名后的测试源码。macOS 包测试 408 通过、
6 跳过，iPad 模拟器 ComparisonTests 215 通过、2 跳过。跳过项涉及
Tiger、Paris、可变字体及单独执行的 resvg。两端系统与 Metal 各跑
全量 1,679 例，1,585 匹配，严格集 825 例，731 匹配。均保留 94 个
已知差异，逐例匹配状态、验收分类、均差和超差比例均与第 270 阶段
一致。未修改参考图或放宽像素阈值。

### 第二百七十二阶段 · feComposite 单输入衰减

**核查**。第 271 阶段保留的 94 个固定图差异中，28 份 SVG 含
opacity 字样，无一直接声明 `feComposite`。将单输入复制对照扩展
到 k2 或 k3 为 0.5 时，Metal 源圆退回粗细分。恢复页面精度后，
过早量化输入仍会影响边缘。改用浮点输入后，透明度 0.8 的彩色
圆盘在两种输入顺序下各有 640 个蓝色通道值为 88，组透明度对照
为 89。单输入衰减不改变非预乘颜色，去掉色彩空间往返转换后，
这些位于量化中点的舍入差异消失。

**实现**。无额外子区域和输入裁剪、k1 和 k4 均为零、k2 与 k3
中一个为零且另一个在 (0,1] 时，保留源几何精度。仅对小于 1 的
权重沿选中输入的引用及零位移追溯，将源栅格表面纳入已有浮点
预算，并直接按权重缩放预乘 RGBA。单位复制沿用第 271 阶段的
存储和转换路径。保留整链、额外输入、蒙版和裁剪检查。

**独立对照**。对照保持相同的源填充透明度，栅格化后施加组透明度，
避免预先降低填充透明度改变画刷量化。另以圆和单位像素的相交面积
乘源透明度与权重核对预乘 RGBA。半权重时，Metal 不透明源圆的峰值
绝对偏差从 (6,18,26,30) 降至 (1,2,3,4)，透明度 0.8 时从
(4,14,21,24) 降至 (1,2,3,3)。仅取 Alpha 时 RGB 严格为零，
Alpha 峰值同样降到 4 和 3。保留单位权重断言，新增 8 组半权重
输出与组透明度对照逐字节一致。

**双端验收**。工作区 macOS 专项 27 项通过。沿用第 271 阶段隔离
工程，核对两份实现与适配模块名后的测试源码。macOS 包测试 408
通过、6 跳过，iPad 模拟器 ComparisonTests 215 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体及另行执行的 resvg。两端各
24 组 Metal 局部重放均与整图裁切逐字节一致。系统和 Metal 各跑
全量 1,679 例，1,585 匹配，严格集 825 例，731 匹配。均保留 94
个已知差异。逐例匹配状态、验收分类、均差及超差比例均与第 271
阶段一致。未修改参考图或放宽像素阈值。

### 第二百七十三阶段 · feComposite 串联衰减与结果回读

**核查**。第 272 阶段仍有 94 个固定图差异，其中 53 个属于滤镜，
没有直接声明 `feComposite` 的样本。独立对照中一次 0.25 衰减与
组透明度输出一致，两次 0.5 衰减却在第一步写回 8 位表面时丢失
精度。交换 k2、k3 的顺序或插入单位复制都能复现。每种排列下，
不透明彩色源圆有 1,400 个通道值相差 1，其中 Alpha 16 个；
填充透明度 0.8 时有 1,376 个，其中 Alpha 24 个。仅取 Alpha 时
分别有 16 和 24 个差异，RGB 均为零。

**实现**。从需要精确输入的步骤沿所选输入反向追踪，穿过单位
复制、命名引用和零位移。需要保留精度的单输入算术合成结果使用
已有表面预算管理的 RGBA32Float，每像素 16 字节，普通 RGBA8
表面每像素 4 字节。单位复制在该路径也跳过非预乘颜色往返转换。
没有下游精度要求的末端复制仍沿用原来的输出格式与颜色转换。

**独立对照**。对两种源透明度和 SourceGraphic、SourceAlpha
分别验证一次 0.25 衰减的两个输入方向，以及两次 0.5 衰减的
前后景互换、中间单位复制、切换至透明分支再经零位移回读命名结果。
保留单位和半权重断言，以圆和单位像素相交面积核对预乘 RGBA，
并与 0.25 组透明度逐字节比较。16 组串联结果均与对照一致。

**双端验收**。工作区 macOS 专项 27 项通过。沿用第 272 阶段
隔离工程，核对实现与适配模块名后的测试源码。macOS 包测试
408 通过、6 跳过，iPad 模拟器 ComparisonTests 215 通过、2 跳过。
跳过项涉及 Tiger、Paris、可变字体及另行执行的 resvg。两端各
52 组 Metal 局部重放与整图裁切逐字节一致。系统与 Metal 各跑
全量 1,679 例，1,585 匹配，严格集 825 例，731 匹配。均保留 94
个已知差异，逐例匹配状态、验收分类、均差和超差比例与第 272
阶段一致。未修改参考图或放宽像素阈值。

### 第二百七十四阶段 · 串联衰减中的平移与共享输入

**核查**。第 273 阶段的 94 个固定图差异里，19 个 SVG 含
`feOffset`，分布在 enable-background（15）、filter（3）和
feTile（1），均未直接声明 `feComposite`。在两次半权重衰减之间
插入 (5,−3) 和 (−5,3) 两次平移，圆盘始终位于滤镜区域内。
原先只有零位移会继续向前追踪精度需求，非零位移会将中间值
写回 8 位表面。普通往返、经命名结果回读和经单位复制的 12 组
对照均出现 1 级偏差。每种排列下不透明彩色圆有 1,400 个通道值
不同，含 16 个 Alpha。填充透明度 0.8 时为 1,376 个，含 24 个
Alpha。仅取 Alpha 时分别有 16 和 24 个差异。

**实现**。精度需求沿偏移步骤回溯到其输入。对有精度需求的非零
平移，输出沿用表面预算管理的 RGBA32Float。零位移仍复用已有
表面。依据实际输入表面的浮点标记选择已有的手动线性采样路径，
让末端平移也能正确读取其他分支所需的浮点表面。保留原有像素
对齐规则和最终输出格式。

**独立对照**。另将源圆心置于 (27,35)，单向移动至 (32,32)，
防止往返抵消方向错误。共享输入对照先让另一分支继续衰减，
再偏移原先保存的半权重结果。新增 20 组均以圆与单位像素相交
面积核对预乘 RGBA，并与等效组透明度整图逐字节比较。整数
平移后的结果完全一致。分数平移涉及插值，不作无损往返假设。

**双端验收**。工作区 macOS 专项 27 项通过。沿用第 273 阶段隔离
工程，核对实现与适配模块名后的测试源码。macOS 包测试 408 通过、
6 跳过，iPad 模拟器 ComparisonTests 215 通过、2 跳过。跳过项涉及
Tiger、Paris、可变字体和另行执行的 resvg。两端各 72 组 Metal
局部重放与整图裁切逐字节一致。系统和 Metal 各运行 1,679 例，
1,585 匹配，严格集各 825 例，731 匹配。均保留 94 个已知差异。
相较第 273 阶段，逐例匹配状态、验收分类、均差和超差比例均未
变化。未修改参考图或放宽像素阈值。

### 第二百七十五阶段 · 背景输入平移的圆形边缘覆盖率

**差异定位**。第 274 阶段的 94 个固定图差异中，19 例含
`feOffset`，其中 16 例读取 BackgroundImage，2 例读取
BackgroundAlpha。背景读取与平移同时出现，单看固定图无法区分
背景范围和曲线细分误差。用隔离组左侧的半径 15 圆作为背景，
右侧红色矩形只输出平移后的背景。修复前 Metal 整数平移时，
不透明圆的背景副本有 432 个通道值与原图不同，仅取 Alpha
时有 108 个。两者对解析面积的 Alpha 峰值误差均为 59。

**输入精度**。原先只要存在独立输入，所有表面都关闭页面填充
精度。现在分别判断主内容和独立输入。独立输入替换所在槽的
占位步骤，按该槽之后的滤镜判断几何是否保持。仅无附加裁剪与
蒙版、单独立输入且后续步骤保持几何时使用页面精度。主内容的
条件不变，空后缀、多输入和空间扩散仍按原策略处理。

**独立对照**。两种背景输入分别测不透明和 80% 填充。整数平移
(64, 0) 对照左侧原图，取 Alpha 时另要求 RGB 为零。分数平移
(64.5, 0) 和 (64.5, −0.5) 按圆与单位像素相交面积，分别平均
相邻两格和四格的预乘 RGBA。修复后整数平移逐字节一致，Metal
三种位移的 Alpha 峰值误差分别为 6、5、3。

**双端验收**。工作区 macOS 专项 28 项通过。沿用第 274 阶段隔离
工程，同步实现及适配模块名后的测试。macOS 包测试 409 通过、
6 跳过，iPad 模拟器 ComparisonTests 216 通过、2 跳过。跳过项涉及
Paris、Tiger、可变字体及单独执行的 resvg。两端新增的 12 组 Metal
局部重放均与整图裁切逐字节一致。两端系统与 Metal 各运行全集
1,679 例，1,585 匹配，严格集各 825 例，731 匹配。94 个已知
差异仍保留，不能归因于上述独立复现的问题。与第 274 阶段逐例
比较，匹配状态、验收分类、均差和超差比例均未变化。未修改
参考图或放宽像素阈值。

### 第二百七十六阶段 · 背景平移与原图合并时的圆形覆盖率

**定位**。第 275 阶段的 94 个固定图差异中没有显式的
`feMerge` 或 `feComposite`。从背景输入用例派生独立对照，
在 `feOffset` 之后用 `feMerge` 合并平移结果和 SourceGraphic。
Metal 将逐点的 source-over 合成判为改变几何，又将独立输入的
占位步骤算入原图分支，使两个分支都失去页面曲线细分精度。

**实现**。无原语子区域和输入裁切的 over 合成可保持几何。对无
附加裁剪与蒙版、单独立输入、末步为 over 的滤镜链，在输入槽
前后分别检查保留的原图和后续步骤。占位步骤不参与判断。两段
都保持几何时原图采用页面精度，独立输入仍按槽后步骤判断。
空间扩散、多独立输入的限制保留。

**独立对照**。在 192 × 64 隔离组的三列依次放置原始背景、
平移 64 像素的背景副本、参与合并的前景。三圆半径均为 15，
互不相交。分别读取 BackgroundImage 和 BackgroundAlpha，
覆盖不透明和 80% 填充。用圆与像素交叠面积核算预乘 RGBA，
另对照左列逐字节检查中、右列，纯 Alpha 副本要求 RGB 为零。
修复前 Metal 彩色副本与前景各有 432 个通道值不同，纯 Alpha
副本有 108 个。修复后均为零，两种透明度的 Alpha 峰值误差
分别从 59、48 降至 6、5。此对照不推断重叠区域的混合结果。

**双端验收**。当前工作区 macOS 专项 29 项通过。沿用第 275 阶段
隔离工程，核对实现和适配模块名后的测试源码。macOS 包测试
410 通过、6 跳过，iPad 模拟器 ComparisonTests 217 通过、2 跳过。
跳过项涉及 Paris、Tiger、可变字体和另行执行的 resvg。两端新增
4 组 Metal 局部重放均与整图裁切逐字节一致。两端系统和 Metal
各跑全集 1,679 例，1,585 匹配，严格集各 825 例，731 匹配，
均保留 94 个已知差异。与第 275 阶段逐例比较，匹配状态、验收
分类、均差与超差比例均未变化。未修改参考图或放宽像素阈值。

### 第二百七十七阶段 · 背景平移与 feBlend 的圆形覆盖率

**定位**。第 276 阶段的 94 个固定参考图差异中，19 例包含
`feOffset`，没有显式的 `feBlend`。从背景平移派生独立测试，
将末步换为原图与背景副本的混合。Metal 只识别了无裁切的
source-over 合成，未识别同样逐点计算的混合步骤。修复前用
normal 和 multiply 交换输入次序，彩色背景副本与原图各有
432 个通道值不同，纯 Alpha 副本有 108 个。系统绘制无此偏差。

**实现**。滤镜链和原图分支共用逐点合成判断。混合模式影响
采样点的颜色，不移动采样点，因此允许两支保留页面填充精度。
保留 over 的子区域和输入裁切限制，沿用单独立输入、无附加
蒙版与裁剪、分段检查几何的条件。不改混合公式。

**独立对照**。复用第 276 阶段的三个不相交圆，覆盖 normal、
multiply、screen、darken、lighten、color-burn 和 hue。交叉测试
两种输入顺序、BackgroundImage 与 BackgroundAlpha、不透明和
80% 填充，共 56 组。逐像素核对解析面积对应的预乘 RGBA 和
直接绘制副本。纯 Alpha 副本另要求 RGB 为零。对照只验证另一
输入透明时的覆盖率，不据此判断相交区域的混色。

**双端验收**。当前工作区 macOS 专项 30 项通过。沿用第 276 阶段
隔离工程，核对实现和适配模块名后的测试源码。macOS 包测试
411 通过、6 跳过，iPad 模拟器 ComparisonTests 218 通过、2 跳过。
跳过项涉及 Paris、Tiger、可变字体和单独执行的 resvg。两端新增
56 组直接绘制对照与 Metal 局部重放均逐字节一致。Metal 不透明
和 80% 填充的 Alpha 峰值误差分别为 6、5，修复前 normal 和
multiply 实测为 59、48。两端系统与 Metal 各跑全集 1,679 例，
1,585 匹配，严格集各 825 例，731 匹配，均保留 94 个已知差异。
相较第 276 阶段，逐例匹配状态、验收分类、均差和超差比例均
未变化。未修改参考图或放宽像素阈值。

### 第二百七十八阶段 · 背景平移与 feComposite 的圆形覆盖率

**定位**。第 277 阶段剩余的 94 个固定图差异中有 19 例包含
`feOffset`，没有显式的 `feComposite`。从背景平移派生独立对照，
将平移结果与原图做 Porter-Duff 合成。Metal 对 over 保留了
页面填充精度，对 in、out、atop 和 xor 却降低了曲线细分精度。
修复前，受影响的彩色圆每个有 432 个通道值与直接绘制不同，
纯 Alpha 圆有 108 个，系统绘制和 over 对照正常。

**实现**。五种 Porter-Duff 操作都在同一像素位置读取输入，
因此在没有原语子区域和输入裁切时共用逐点合成判断。保留
滤镜链的分支检查和独立输入数量限制。算术合成仍单独判断
单输入衰减，不改合成公式。

**独立对照**。over、out、atop、xor 各交换前后景。圆不相交时，
out 只保留前景，atop 只保留背景，over 与 xor 保留两圆。
in 改用覆盖平移副本的不透明矩形作为第二输入，避免空交集
掩盖边缘误差。交叉测试 BackgroundImage 和 BackgroundAlpha、
不透明和 80% 填充，共 36 组。可见列逐像素核对圆与单位格的
相交面积、预乘 RGBA 和直接绘制副本，剔除列所有通道必须为零。

**双端验收**。当前工作区 macOS 专项 31 项通过。沿用第 277 阶段
隔离工程，核对实现和适配模块名后的测试源码。macOS 包测试
412 通过、6 跳过，iPad 模拟器 ComparisonTests 219 通过、2 跳过。
跳过项涉及 Paris、Tiger、可变字体和单独执行的 resvg。两端新增
36 组直接绘制对照和 Metal 局部重放均逐字节一致。不透明和
80% 填充的 Metal Alpha 峰值误差从 59、48 降至 6、5。两端系统
与 Metal 各跑全集 1,679 例，1,585 匹配，严格集各 825 例，731
匹配，均保留 94 个已知差异。与第 277 阶段逐例比较，匹配状态、
验收分类、均差和超差比例均未变化。未修改参考图或放宽像素阈值。

### 第二百七十九阶段 · 背景平移与双输入算术合成的圆形覆盖率

**定位**。第 278 阶段的 94 个固定参考图差异中有 19 例包含
`feOffset`，没有显式的 `feComposite`。从背景平移派生的算术
合成对照显示，Metal 在两路输入参与运算时降低了页面曲线细分
精度。修复前每个受影响的彩色圆有 432 个通道值与直接绘制
不同，纯 Alpha 圆有 108 个。系统绘制与直接绘制一致。

**实现**。算术合成在同一像素取两路输入。当常数项 k4 为零，
且乘积项 k1 非零或两个线性项 k2、k3 均非零时，允许两路输入
使用页面填充精度。保留原语子区域、输入裁切和分支检查。
常数项可在两路输入均透明的位置产生颜色，继续沿用原路径。
单输入衰减仍由 `scaledInput` 处理。不改算术公式或表面格式。

**独立对照**。令 k2、k3 均为 1，两个不相交圆相加应各自保留
原有覆盖率。令 k1 为 1，平移后的圆与不透明白色矩形逐通道
相乘应完整保留该圆。其余系数均为零。交换输入顺序，交叉
测试 BackgroundImage、BackgroundAlpha 和 100%、80% 填充，
共 16 组。用圆与单位像素的相交面积核对预乘 RGBA，逐字节
比较直接绘制结果，另检查乘积范围外的透明列。

**双端验收**。当前工作区 macOS 专项 32 项通过。沿用第 278 阶段
隔离工程，核对实现和适配模块名后的测试源码。macOS 包测试
413 通过、6 跳过，iPad 模拟器 ComparisonTests 220 通过、2 跳过。
跳过项涉及 Paris、Tiger、可变字体和另行执行的 resvg。两端新增
16 组直接绘制对照与 Metal 局部重放均逐字节一致。两档透明度
下 Metal Alpha 峰值误差分别从 59、48 降至 6、5。两端系统和
Metal 各跑全集 1,679 例，1,585 匹配，严格集各 825 例，731 匹配，
均保留 94 个已知差异。与第 278 阶段逐例比较，匹配状态、验收
分类、均差和超差比例均未变化。未修改参考图或放宽像素阈值。

### 第二百八十阶段 · 形态学滤镜的输入覆盖率

**定位**。复核第 279 阶段固定图差异中的
`filters/feMorphology/radius=10-0.svg`。该例是矩形上的径向渐变，
按 SVG 设计中既有的单轴规则只执行水平腐蚀，不以跳过两轴
来匹配参考图。保持该半径，换用半径 15 的圆后，独立对照复现
了另一处偏差。Metal 在极值运算前降低了输入曲线细分精度，
边缘误差被采样窗口传播。修复前横向和纵向腐蚀各有 240 个
通道值不同，膨胀各有 592 个。双轴半径 (3, 5) 对应 304 和
560 个。系统后端与直接绘制的窗口极值相符。

**实现**。将填充精度判定命名为 `usesPageInputPrecision`。
形态学运算改变轮廓，但输出通道的极值取自输入样本，因此
输入曲线采用页面精度。保持原有离屏采样边界、分轴顺序、
零半径规则、裁切与预算检查。

**独立对照**。在 sRGB 下组合半径 (10, 0)、(0, 10)、(3, 5)，
腐蚀与膨胀、100% 与 80% 填充。利用圆心对齐像素网格且覆盖
面积沿每轴向外递减的性质，选取窗口内离圆心最远或最近的
像素，按圆与单位格交叠面积计算预乘 RGBA。另以各后端直接
绘制的图像为输入，遍历完整二维窗口，逐通道取最小或最大值，
越界读透明黑，要求整图逐字节一致。

**双端验收**。当前工作区重新构建后 macOS 专项 33 项通过。
沿用第 279 阶段隔离工程，核对实现及适配模块名后的测试源码。
macOS 包测试 414 通过、6 跳过，iPad 模拟器 ComparisonTests
221 通过、2 跳过。跳过项涉及 Paris、Tiger、可变字体和另行
运行的 resvg。两端 12 组窗口极值对照及 Metal 局部重放均逐
字节一致。Metal 不透明和 80% 填充的 Alpha 峰值误差从 59、
48 降至 6、5。两端系统与 Metal 各跑全集 1,679 例，1,585 匹配，
严格集各 825 例，731 匹配，均保留 94 个已知差异。与第 279
阶段逐例比较，匹配状态、验收分类、均差和超差比例均未变化。
未修改参考图或放宽像素阈值。

### 第二百八十一阶段 · 平移背景的高斯模糊输入覆盖率

**定位**。第 280 阶段的 94 个固定图差异中有 12 例包含
`feGaussianBlur`。参照 `filters/filter/in=BackgroundAlpha.svg`
的隔离组、背景平移与双轴标准差 4，改用半径 15 的圆检查曲线
覆盖率。原固定图的输入是矩形，不能据此将固定图差异归因于
曲线精度。独立对照显示，Metal 在卷积前降低了输入细分精度，
单轴标准差 1 时不透明和 80% 填充的 Alpha 峰值误差分别为
34 和 27，双轴标准差 4 时均为 3。

**实现**。高斯卷积对已有输入样本加权。将高斯步骤纳入页面
输入精度判断，沿用原有滤镜链、裁剪、蒙版和分支限制。保持
高斯核、卷积方向、采样扩展、表面格式和资源预算不变。

**独立对照**。在 128 × 64 透明画布左侧直接绘制圆，向右平移
64 像素后对 BackgroundImage 或 BackgroundAlpha 做 sRGB 模糊。
从左半幅提取预乘 RGBA，独立计算三倍标准差范围内的双精度
指数权重并归一化，越界补零，不调用渲染器的核规划代码。
最大采样半径为 12，输入圆的四边留白均大于该值。组合两档
透明度与 (1, 0)、(0, 1)、(4, 4) 三种标准差，共 12 组。逐像素
检查右半幅，核权重量化与输出舍入允许 1 个通道级差，纯 Alpha
输入的 RGB 必须为零。局部重放仍要求逐字节匹配整图裁切。

**双端验收**。当前工作区 macOS 专项 34 项通过。沿用第 280 阶段
隔离工程，核对实现和适配模块名后的测试源码。macOS 包测试
415 通过、6 跳过，iPad 模拟器 ComparisonTests 222 通过、2 跳过。
跳过项涉及 Paris、Tiger、可变字体和另行执行的 resvg。两端
单轴模糊与独立卷积逐字节一致，双轴各通道最大误差为 1。
新增 12 组 Metal 局部重放与整图裁切逐字节一致。两端系统与
Metal 各跑全集 1,679 例，1,585 匹配，严格集各 825 例，731 匹配。
保留 94 个已知差异。与第 280 阶段逐例比较，匹配状态、验收
分类、均差和超差比例均未变化。未修改参考图或放宽像素阈值。

### 第二百八十二阶段 · 漫反射与镜面反射的输入覆盖率

**定位**。第 281 阶段的 94 个固定图差异中，18 例使用漫反射，
2 例使用镜面反射，施加光照滤镜的图元均为矩形。参照
`filters/feDiffuseLighting/single-light-source.svg` 的 sRGB、
高度倍率 10、方位角与仰角各 45°，换用圆形输入检查曲线边缘。
Metal 离屏绘制时降低了输入曲线细分精度。光照对相邻 Alpha
求差，将边缘覆盖率偏差放大为法线和亮度偏差。该问题由扩展
用例复现，不能据此解释原矩形用例与固定图的差异。

**实现**。将光照步骤纳入页面输入精度判断。保留滤镜链及
独立输入限制，不改变默认法线尺度、显式采样步长、光源坐标、
光照公式、离屏采样范围或预算。

**独立对照**。先用圆与单位格相交面积核对直接绘制结果。
以各后端直接绘制的 Alpha 作为高度场，用双精度 Sobel 差分
独立计算法线。圆与边界间的透明留白大于采样范围。漫反射取
法线与光向量的非负点积，Alpha 为 255。镜面反射取仰角
67.5° 的半角向量，与法线点积截负后取四次方，白光下 Alpha
等于灰度。逐字节核对 64 × 64 全图。不透明和 80% 填充的
Metal 漫反射 RGB 峰值误差原为 90、96，镜面反射 RGBA 峰值
误差原为 106、105。系统后端原已匹配。

**双端验收**。当前工作区 macOS 专项 35 项通过。沿用第 281 阶段
隔离工程，核对实现和适配模块名后的测试源码。macOS 包测试
416 通过、6 跳过，iPad 模拟器 ComparisonTests 223 通过、2 跳过。
跳过项涉及 Paris、Tiger、可变字体和另行执行的 resvg。两端
新增 4 组光照结果与独立对照的 RGBA 峰值误差均为零，Metal
局部重放与整图裁切逐字节一致。两端系统与 Metal 各跑全集
1,679 例，1,585 匹配，严格集各 825 例，731 匹配。保留 94 个
已知差异。与第 281 阶段逐例比较，匹配状态、验收分类、均差
和超差比例均未变化。未修改参考图或放宽像素阈值。

### 第二百八十三阶段 · 偏移子区域与平铺的输入覆盖率

**定位**。第 282 阶段 94 个固定图差异中的
`filters/feTile/complex-transform.svg` 使用矩形填色、偏移和
平铺。该例已有显式几何对照，固定图为占位图。保留偏移与
平铺的顺序，改用圆形输入并去除外部变换，独立复现 Metal
边缘误差。原位平铺时有 3,072 个通道值与直接绘制样本不同，
跨两条图块边界时有 2,588 个。仅将平铺步骤纳入页面输入精度
判断未能消除偏差，原因是偏移的显式子区域还会生成裁剪复制。

**实现**。平铺重复读取源图块。对平铺及原语子区域的恒等复制
保留页面输入精度。后者要求算术合成有输出区域、两个输入
索引相同、前景不提取 Alpha 且系数为 (0, 1, 0, 0)。该判断只影响
曲线细分，仍执行原有裁剪，不改变图块原点、周期或偏移取整。

**独立对照**。在 128 × 96 画布中使用圆心 (64, 48)、半径 15 的圆，
图块原点 (43, 27)，周期为 40 × 40。对每个像素先按图块原点取模，
再撤销 (0, 0) 或 (5, −8) 的位移。后一组圆超出图块右侧和上侧。
逐字节对比直接绘制的对应样本，并独立计算圆与单位格交叠面积
核对预乘 RGBA。覆盖 100% 和 80% 填充，局部重放跨越图块接缝。

**双端验收**。当前工作区 macOS 的 SVG 专项 40 项通过。沿用
第 282 阶段隔离工程，核对实现和适配模块名后的测试源码。
macOS 包测试 417 通过、6 跳过，iPad 模拟器 ComparisonTests
224 通过、2 跳过。跳过项涉及 Paris、Tiger、可变字体和另行
执行的 resvg。两端新增 4 组平铺对照与 Metal 局部重放均逐字节
一致，Metal 两档填充的 Alpha 峰值误差从 59、48 降至 6、5。
两端系统与 Metal 各跑全集 1,679 例，1,585 匹配，严格集各 825
例，731 匹配。保留 94 个已知差异。与第 282 阶段逐例比较，
匹配状态、验收分类、均差和超差比例均未变化。未修改参考图
或放宽像素阈值。

### 第二百八十四阶段 · 卷积子区域与平铺的输入覆盖率

**归因**。第 283 阶段剩余的 94 个固定参考图差异中，平铺涉及
`feTile/complex-transform.svg`，没有单独的卷积差异。用等价卷积
替换上一阶段的偏移后，Metal 未沿用直接绘制时的曲线细分精度，
平铺又重复了源圆边缘的覆盖率误差。原位、右上和左下三种取样
分别有 3,072、2,588 和 2,876 个通道值与直接绘制不同。系统后端
三组均一致。

**实现**。将 `feConvolveMatrix` 与高斯模糊同样纳入页面填充精度
判断。只调整滤镜输入的曲线细分，保留卷积权重、核翻转、颜色
空间、原语裁剪和图块采样规则。

**独立对照**。沿用上一阶段的圆与图块，3 × 3 卷积核仅中心、
右上或左下单个权重为 1，步长 (5, 8)。核翻转后分别等效于
(0, 0)、(5, −8)、(−5, 8) 平移。按周期回绕并反向平移，逐字节
核对直接绘制的预乘 RGBA，另用单位像素与圆的交叠面积计算
各通道期望值。覆盖 100% 和 80% 填充以及跨图块的 41 × 39
局部重放。

**双端验收**。当前工作区 macOS 的 SVG 专项 45 项通过。沿用
第 283 阶段的隔离工程，核对实现及适配模块名后的测试源码。
macOS 包测试 418 通过、6 跳过，iPad 模拟器 ComparisonTests
225 通过、2 跳过。两端新增 6 组对照与 Metal 局部重放均逐字节
一致，Metal 两档填充的 Alpha 峰值误差从 59、48 降至 6、5。
系统与 Metal 在两端各跑全集 1,679 例，1,585 匹配，严格集
825 例，731 匹配。94 个已知差异保留。逐例对比第 283 阶段，
匹配状态、验收分类、均差和超差比例均未变化。未修改参考图
或放宽像素阈值。

### 第二百八十五阶段 · 已知差异的独立整图对照与误差上限

**验收口径**。严格集的 825 项验收包含原始像素匹配和有独立证据
的已知差异。第 284 阶段后者有 94 项，其中 50 项随测试运行独立
对照，另 44 项的专项实验结果未接入日常验收。本阶段将这 44 项
转成可重复生成的全图对照。原样重绘、显式对照分别生成到测试
临时目录，保留原始参考图、状态和指标。两个后端各绘制一次
被测场景，以同一份预乘 RGBA 分别比较两张图。

| 对照 | 数量 | 独立构造规则 |
| --- | ---: | --- |
| 背景图与背景 Alpha | 17 | 逐例指定可见的先前矩形，平移 100 用户单位，Alpha 输入改绘黑色轮廓。保留父级变换、透明度、裁剪与后续模糊。 |
| 光照 | 16 | 在独立的 resvg 0.51.0 绘制中按 200 单位视口与 500 像素输出的比例显式折算法线高度，验证默认尺度差异。 |
| 循环引用与非法参数 | 4 | 三个循环 feImage 与负八度噪声仅保留有效边框或轮廓，检查内部透明度。 |
| 单轴腐蚀 | 1 | 横向半径 10 的径向渐变最小值由两侧偏移径向渐变和中间纵向线性渐变构造。 |
| 长度、裁剪及填色 | 6 | 按 Noto Sans 零字宽、根字号与物理单位显式定位矩形，用圆、分离的透明度和有效渐变替代简写或备用色。 |

**自动回退检查**。默认字体配置下，Tests/resvg-known-limits.json
按用例和后端保存第 284 阶段的两项上限，依次为通道绝对误差
均值和超差像素比例。两端该基线逐项相同。独立对照通过仍须
满足两项上限，任一变差或缺项均标为 unexpected。严格运行失败，
调查模式仅报告。自定义字体不套用默认字体的误差上限。新对照
沿用通道差大于 32 计为超差、均差小于 3 且超差比例小于 5.5%
的判定，不替代原样重绘，也不自动更新基线。

**双端验收**。沿用第 284 阶段隔离工程，在 macOS 与 iPad 模拟器
分别运行系统与 Metal 后端。全集各 1,679 例，1,585 匹配，严格集
各 825 例，731 匹配，94 项已知差异均通过独立对照，非预期为零。
与第 284 阶段逐项比较，状态、验收分类、均差、超差比例均未变化。
当前工作区两端也复跑了严格集。新增 44 项独立对照中，系统与
Metal 最大均差分别为 1.261173 和 0.929283，最大超差比例分别为
0.448% 和 0.432%，均出现在光照组。此次未复现需修改渲染器的问题。

隔离工程 macOS 包测试通过 418 项、跳过 6 项，iPad 模拟器
ComparisonTests 通过 225 项、跳过 2 项。脚本测试通过 18 项。
在两端严格集报告的内存副本上，逐项分别提高两项指标，752 次
模拟回退全部被拒绝。

### 第二百八十六阶段 · 位移映射与平铺的输入覆盖率

**复现**。第 285 阶段已知差异中的 `feTile/complex-transform.svg`
已通过独立对照。沿用图块边界实验，在平铺前加入位移映射，
发现非零位移使 Metal 改用较粗的离屏曲线细分。两个方向分别
有 1,892 和 2,428 个通道值偏离直接绘制。零位移和系统后端
没有这个偏差。该扩展场景与原始参考图的变换差异分别验收。

**实现**。把 `feDisplacementMap` 纳入页面填充精度判断，让采样
边界扩展前后的源圆保持相同覆盖率。位移通道选择、插值、原语
子区域裁剪和图块周期不变。

**独立对照**。以 SourceGraphic 为输入，取 SourceAlpha 的红、
绿通道作为位移图。两通道恒为零，故采样坐标在两轴均减去
scale 的一半。对 0、16、−16 三个 scale，先回绕到原点 (43, 27)
的 40 × 40 图块，分别反向扣除 0、8、−8 像素的平移。逐字节
核对直接绘制样本，并用半径 15 的圆与单位像素的交叠面积计算
预乘 RGBA。分别验证 100% 和 80% 填充以及跨接缝的 41 × 39
局部重放。

**双端验收**。两端 6 组位移平铺均与各自的直接绘制逐字节一致，
Metal 局部重放与整图裁切一致。非零位移的 Metal Alpha 峰值误差
从 59、48 降至 6、5。macOS Release 包测试通过 569 项、跳过
8 项，iPad 模拟器 ComparisonTests 通过 226 项、跳过 2 项。
跳过项涉及 Paris、Tiger、可变字体、PDF 样书和另行执行的 resvg。
两端系统与 Metal 各验收严格集 825 项，731 匹配，94 项已知差异
均通过独立对照。全集各 1,679 项，1,585 匹配。与第 285 阶段逐项
比较，原始判定、验收分类、均差、超差比例及独立对照结果均未变化。
未修改参考图、误差上限或像素阈值。

### 第二百八十七阶段 · 纯色位移图与平铺的原图覆盖率

**复现**。第 286 阶段已知差异中的 `feTile/complex-transform.svg`
通过独立对照。固定测试集的 `feDisplacementMap/simple-case.svg`
只有外框。将上一阶段的 SourceAlpha 位移图替换为半透明红色
feFlood 命名结果，正负两个 scale 下，Metal 分别有 2,212、2,108
个通道值偏离直接绘制，系统后端均一致。

**实现**。feFlood 生成常量颜色，不读取源曲线。后续位移步骤
仍可同时读取 SourceGraphic 和该命名结果。让填充精度判断
保留原图的页面级细分，其他步骤仍各自检查。保留原有位移
通道、颜色转换、裁剪与图块周期。

**独立对照**。半透明红色还原成非预乘颜色后，R、G 分别为
1、0。scale 为 16 和 −16 时，图像分别移动 (−8, 8) 和 (8, −8)。
先回绕到 40 × 40 图块再撤销平移，分别与直接绘制的预乘 RGBA
字节和圆与单位像素的交叠面积对照。验证不透明和 80% 填充，
局部重放区域为跨过接缝的 41 × 39 像素。

**双端验收**。当前工作区 macOS 的 SVG 专项通过 50 项。为隔离
并行 PDF 改动，沿用第 285 阶段的隔离工程，核对 LayerEffects
和适配模块名后的对照测试源码。macOS 包测试通过 420 项、跳过
6 项，iPad 模拟器 ComparisonTests 通过 227 项、跳过 2 项。
跳过项涉及 Paris、Tiger、可变字体和另行运行的 resvg。两端新增
4 组对照与局部重放均逐字节一致，Metal 两档 Alpha 峰值误差
从 59、48 降至 6、5。

两端系统与 Metal 各验收严格集 825 项，731 匹配、94 项已知差异
通过独立对照。全集各 1,679 项，1,585 匹配。与第 286 阶段逐项
比较，原始判定、验收分类、均差、超差比例及独立对照结果均未变化。
未修改参考图、误差上限或像素阈值。

### 第二百八十八阶段 · 噪声位移图与平铺的原图覆盖率

**复现**。第 287 阶段的 feTurbulence 负八度数、包围盒单位和
feTile 复杂变换三个已知差异均通过独立对照。进一步把分形噪声
作为平铺前的位移图输入。系统后端与直接绘制一致，Metal 正向
和反向分别有 1,892 和 2,428 个通道值不同。平铺重复了原图
离屏细分不足造成的边缘误差。

**实现**。feTurbulence 和 feFlood 都独立生成像素，不采样原图。
后续原语仍能读取 SourceGraphic，生成噪声的步骤不应降低原图的
填充精度。精度判断显式列举所有滤镜，保留混合步骤的逐点处理，
新增原语须明确选择精度策略。未调整噪声、位移、裁剪或平铺算法。

**独立对照**。固定种子 7，以双轴频率 (0.07, 0.11) 生成两层
分形噪声，再用 luminanceToAlpha 得到只有 Alpha 的命名结果。
R 和 G 通道均为零，scale 为 ±16 时图像沿两轴各平移 ±8。
对 40 × 40 图块回绕后撤销位移，逐字节比较直接绘制样本，
同时以半径 15 的圆与单位像素的交叠面积核对预乘 RGBA。
覆盖 100% 和 80% 两档填充与跨接缝的 41 × 39 局部重放。

**双端验收**。当前工作区 macOS 的 SVG 专项通过 54 项，Release
包测试通过 580 项、跳过 8 项，iPad 模拟器 ComparisonTests 通过
228 项、跳过 2 项。跳过项涉及 Paris、Tiger、可变字体、PDF 样书
及另行运行的 resvg。两端新增 4 组对照与局部重放均逐字节一致。
Metal 两档 Alpha 峰值误差从 59、48 降至 6、5。

两端系统与 Metal 各验收严格集 825 项，731 匹配，94 项已知差异
均通过独立对照。全集各 1,679 项，1,585 匹配。与第 287 阶段逐项
比较，原始判定、验收分类、均差、超差比例及独立对照结果均未变化。
未修改参考图、误差上限或像素阈值。

### 第二百八十九阶段 · 引用图形位移图与平铺的原图覆盖率

**复现**。第 288 阶段的三个 feImage 循环引用和 feTile 复杂变换
已知差异均通过独立对照。另用 feImage 引用同文档矩形，作为
feDisplacementMap 的第二输入，再平铺位移后的原图。正负两个
scale 下，Metal 分别有 2,108 和 2,212 个通道值偏离直接绘制，
系统后端均一致。

**实现**。引用图形占用一个替换输入槽。此前仅当末步逐点合并
分支时，才单独检查替换槽前后的精度。末步平铺会漏掉上游
位移映射对两路输入的读取。对无裁剪和蒙版、只有一个替换输入
的图层，检查后续位移步骤是否同时读取该槽和槽前的结果。
两个分段都符合页面填充精度条件时，原图沿用页面细分。保留
替换槽的占位语义和原有采样、裁剪、平铺规则。

**独立对照**。引用的亮绿色矩形覆盖 128 × 96 画布，R、G 分别
为 0、1。scale 为 16 和 −16 时，圆分别移动 (8, −8) 和 (−8, 8)。
先按 40 × 40 图块回绕再撤销平移，逐字节核对直接绘制样本，
另以半径 15 的圆与单位像素的交叠面积核对预乘 RGBA。覆盖
100% 和 80% 两档填充及跨接缝的 41 × 39 局部重放。

**双端验收**。macOS 的 SVG 专项通过 55 项，Release 包测试通过
582 项、跳过 8 项，iPad 模拟器 ComparisonTests 通过 229 项、
跳过 2 项。跳过项涉及 Paris、Tiger、可变字体、PDF 样书和另行
执行的 resvg。两端新增 4 组对照与局部重放均逐字节一致，
Metal 两档 Alpha 峰值误差从 59、48 降至 6、5。

两端系统与 Metal 各验收严格集 825 项，731 匹配，94 项已知差异
均通过独立对照。全集各 1,679 项，1,585 匹配。与第 288 阶段逐项
比较，原始判定、验收分类、均差、超差比例及独立对照结果均未变化。
未修改参考图、误差上限或像素阈值。

### 第二百九十阶段 · 滤镜处理后的图形位移图与原图覆盖率

**复现**。复核第 289 阶段的三个 feImage 循环引用和 feTile
复杂变换差异，均通过独立对照。扩展位移图实验，在同文档引用
与位移之间加入颜色矩阵。系统后端仍与直接绘制一致，Metal
正负两个 scale 分别有 2,212 和 2,108 个通道值不同。

**实现**。位移映射读取保留的原图时，另一输入可以是经过处理的
命名结果。要求另一输入的索引等于替换槽会漏掉中间的颜色矩阵。
对于无裁剪、无蒙版且只有一个替换输入的图层，检查位移步骤的
任一操作数是否直接读取替换槽之前的结果。仍要求槽前后两个
分段都符合页面填充精度条件。保持实际输入索引、颜色转换、
位移采样、原语裁剪和平铺周期不变。

**独立对照**。用 feColorMatrix 交换亮绿色矩形的 R、G 通道，
命名结果的两通道分别为 1、0。若误读原始矩形，两轴位移都会
反向。对 scale 为 16 和 −16 的情况，分别按 (−8, 8) 和 (8, −8)
计算图像平移。按 40 × 40 图块回绕后撤销平移，逐字节核对
直接绘制样本，另以圆与单位像素的交叠面积核对预乘 RGBA。
覆盖 100% 和 80% 两档填充及跨接缝的 41 × 39 局部重放。

**验证**。macOS Release 三组共通过 585 项、跳过 8 项，iPad
模拟器 ComparisonTests 通过 230 项、跳过 2 项。跳过项涉及
Paris、Tiger、可变字体、PDF 样书和单独运行的 resvg。两端
四组位移与透明度组合均与各自的直接绘制逐字节一致，Metal
局部重放与整图裁切一致。相对独立面积积分，Metal 两档 Alpha
峰值误差从 59、48 降至 6、5。

macOS 和 iPad 模拟器的系统与 Metal 后端分别运行 resvg。
严格集各 825 项，731 匹配，94 项已知差异均通过独立对照。
全集各 1,679 项，1,585 匹配。逐项对比第 289 阶段，判定、
验收分类、均差、超差比例和独立对照结果均未变化。未修改
参考图、误差上限或像素阈值。

### 第二百九十一阶段 · 图形输入合成后平移与平铺的原图覆盖率

**复现**。第 290 阶段的三个 feImage 循环引用和 feTile 复杂变换
用例仍与固定图有差异，独立对照均通过。另用 feImage 引用覆盖
整幅画面的不透明绿色矩形，让原图以 feComposite 的 in 运算
与矩形合成，再经 feOffset 平移并用 feTile 重复。矩形的 Alpha
恒为 1，合成应完整保留原图。系统输出符合预期，Metal 两个
平移方向分别有 2,212 和 2,108 个通道值与直接绘制不同。

**修复**。原先仅在末步为逐点合成时识别这条输入路径，后续平移
和平铺使原图使用了较粗的离屏曲线细分。对无蒙版和裁剪且只有
一个替换输入的图层，检查中间逐点合成的前景和背景索引。
若其中之一读取替换槽之前的结果，且槽前后都允许页面填充精度，
则原图沿用直接绘制精度。保留原有的子区域、采样和合成计算。

**对照**。半径 15 的圆分别采用 100% 和 80% 填充，平移量取
(−8, 8) 和 (8, −8)。逐像素回绕到原点为 (43, 27) 的 40 × 40
图块并撤销平移，与直接绘制的预乘 RGBA 逐字节比较，同时以圆和
单位像素交叠面积独立计算各通道期望值。另比较跨图块接缝的
41 × 39 Metal 局部重放与整图裁切。

**验证**。以第 290 阶段提交 3c5a8346 为基线，隔离并行 PDF
编辑，仅叠加本阶段实现和测试。macOS Release 三组通过 586 项、
跳过 8 项，含补齐仓库字体 cmunrm.otf 后重跑的 PDFProgramTests。
iPad 模拟器 ComparisonTests 通过 231 项、跳过 2 项。两端各四组
直接绘制与滤镜输出逐字节一致，Metal 局部重放均与整图裁切一致。
两档填充的 Metal Alpha 峰值误差由 59、48 降至 6、5。

两端 resvg 系统与 Metal 后端严格集各 825 项，731 项匹配，
94 项已知差异均通过独立对照。全集各 1,679 项，1,585 项匹配。
逐项对比第 290 阶段，判定、验收分类、均差、超差比例及独立
对照结果均不变。未改动参考图、误差上限或像素阈值。

### 第二百九十二阶段 · 图形输入混合后平移与平铺的原图覆盖率

**复现**。第 291 阶段的三个 feImage 循环引用及 feTile 复杂变换
用例仍通过独立对照。另以 feImage 引用左上角 12 × 12 的绿色
矩形，将原图分别作为 feBlend multiply 的前景和背景，然后用
feOffset 平移并由 feTile 平铺。矩形在两种平移下都不进入取样
区，混合时另一输入透明，应保留原圆的预乘颜色和 Alpha。
两种顺序下系统均符合预期，Metal 沿 (−8, 8) 与 (8, −8) 平移
分别有 2,212 和 2,108 个通道值偏离直接绘制。

**修复**。feBlend 读取当前表面和按索引保存的表面。原图作为
前景时可由前置 reference 恢复，作为背景时可以由混合步骤直接
索引。检查替换槽之后的这两种读取，若使用槽之前的结果，即使
后续仍有平移和平铺，也保留原图的页面填充精度。仍限于无蒙版、
无裁剪、单一替换输入且前后两段均满足精度要求的图层，不改变
混合顺序、色彩空间、原语子区域和图块坐标。

**独立对照**。两种输入顺序、两种平移和 100% 与 80% 两档填充
组成八组。将输出坐标回绕到 (43, 27) 起始的 40 × 40 图块，
撤销平移后逐字节比较直接绘制结果，并以半径 15 的圆与单位像素
的交叠面积核对 RGBA。另比较跨接缝的 41 × 39 Metal 局部重放
与整图裁切。

**验证**。工作区 macOS Release 三组通过 589 项、跳过 8 项，
iPad 模拟器 ComparisonTests 通过 232 项、跳过 2 项。跳过项涉及
Paris、Tiger、可变字体、PDF 样书和另行运行的 resvg。两端八组
滤镜输出均与各自的直接绘制逐字节一致，Metal 局部重放无差异。
相对独立几何对照，Metal 两档 Alpha 峰值误差由 59、48 降至 6、5。

两端系统与 Metal 后端分别跑 resvg 严格集 825 项，731 项匹配，
94 项已知差异均通过独立对照。全集各 1,679 项，1,585 项匹配。
与第 291 阶段逐项对比，判定、验收分类、均差、超差像素比例
和独立对照结果均无变化。参考图、误差上限及像素阈值保持不变。

### 第二百九十三阶段 · 多个图形输入参与合成与混合时的原图覆盖率

**复现**。复核第 292 阶段的滤镜差异，三个 feImage 循环引用和
feTile 复杂变换均通过独立对照。另将两张同文档图形作为独立的
feImage 输入。feComposite in 用整幅不透明矩形保留原圆，再用
feBlend multiply 混入只占左上角 12 × 12 的红色矩形。feOffset
平移后，feTile 的采样区不包含红色矩形。系统输出符合预期，
Metal 在两个方向分别有 2,212 和 2,108 个通道值偏离直接绘制。

**修复**。原先输入数超过一时，原图直接使用较粗的离屏细分。
现在按最早的替换槽划分滤镜链，精度判断跳过后续安装输入表面的
占位步骤，保留真实操作数的原始索引。多输入链需要显式读取首个
替换槽之前的结果，不能仅凭末步是逐点合成就推断它读取了原图。
仍要求无蒙版、无裁剪且前后两段均允许页面填充精度。此改动仅
涉及原图精度，未改变替换图形自身的栅格化策略或滤镜执行顺序。

**独立对照**。分别以 (−8, 8) 和 (8, −8) 平移半径 15 的圆，
覆盖 100% 和 80% 两档填充。将每个像素回绕到起点为 (43, 27)
的 40 × 40 图块，撤销平移后逐字节比较直接绘制的 RGBA，并用
圆与单位像素的交叠面积独立核对预乘颜色及 Alpha。另对照跨接缝
的 41 × 39 Metal 局部重放和整图裁切。

**验证**。工作区 macOS Release 三组通过 592 项、跳过 8 项，
iPad 模拟器 ComparisonTests 通过 233 项、跳过 2 项。跳过项涉及
Paris、Tiger、可变字体、PDF 样书及另行运行的 resvg。两端四组
输出与各自的直接绘制逐字节一致，Metal 局部重放无差异。相对
独立几何对照，Metal 两档 Alpha 峰值误差由 59、48 降至 6、5。

两端系统与 Metal 后端的 resvg 严格集各 825 项，731 项匹配，
94 项已知差异均通过独立对照。全集各 1,679 项，1,585 项匹配。
较第 292 阶段，逐项判定、验收分类、均差、超差像素比例与独立
对照结果均未变化。未修改参考图、误差上限或像素阈值。

### 第二百九十四阶段 · 多个 feImage 输入中替换图形的圆边覆盖率

**复现**。第 293 阶段报告中，三个 feImage 循环引用和 feTile
复杂变换仍通过独立对照。进一步交换圆与不透明矩形的角色，
让圆来自同文档 feImage，SourceGraphic 为整幅不透明绿色矩形。
用 feComposite in 保留圆，再以 feBlend multiply 混入左上角的
红色矩形。平移后的采样区与红色矩形不相交，因此平铺结果应与
直接绘制的圆按同样坐标取样一致。两种 feImage 声明顺序下，
系统均符合预期，Metal 在两个平移方向分别有 2,212 和 2,108 个
通道值偏离直接绘制。

**修复**。第 293 阶段只处理了原图精度，多个替换输入仍统一
使用较粗的离屏细分。现在原图和替换输入共用后续操作筛选逻辑。
每个输入按自身所在位置检查后续实际滤镜，跳过安装其他表面的
占位步骤，保留命名结果的索引。无蒙版和裁剪且后续操作允许
页面填充精度时，替换图形也沿用该精度。原图读取条件不变。

**独立对照**。分别将圆排在两个 feImage 的首位和末位，保持
命名引用不变。结合 (−8, 8)、(8, −8) 两种平移和 100%、80%
两档填充共八组。按 40 × 40 图块回绕并撤销平移后，逐字节
比较预乘 RGBA，另以半径 15 的圆和单位像素交叠面积验证各通道。
跨接缝的 41 × 39 Metal 局部重放单独与整图裁切比较。

**验证**。macOS Release 三组通过 599 项、跳过 8 项。iPad 模拟器
首次编译受并行 PDF 改动影响，使用随后成功构建的 resvg 测试包
补跑 ComparisonTests，通过 234 项、跳过 2 项。跳过项涉及 Paris、
Tiger、可变字体、PDF 样书及另行运行的 resvg。两端八组滤镜输出
均与各自的直接绘制逐字节一致，Metal 局部重放与整图裁切一致。
Metal 两档 Alpha 峰值误差由 59、48 降至 6、5。

两端系统与 Metal 后端的 resvg 严格集各 825 项，731 项匹配，
94 项已知差异均通过独立对照。全集各 1,679 项，1,585 项匹配。
与第 293 阶段逐项比较，判定、验收分类、均差、超差像素比例和
独立对照结果均未变化。未修改参考图、误差上限或像素阈值。

### 第二百九十五阶段 · 输出裁剪下的多输入滤镜圆边覆盖率

**复现**。第 294 阶段报告中的背景输入裁剪、三个 feImage 循环引用
及 feTile 复杂变换均通过独立对照。另在多输入滤镜组上添加矩形
clipPath，使右边界 x = 103 穿过重复的圆，且不与原始图块相交。
分别让半径 15 的圆来自 SourceGraphic 和同文档 feImage。另一输入
为整幅不透明矩形，feComposite in 保留圆，feBlend multiply 混入
的左上角红色矩形位于平铺采样范围外。系统输出符合预期，Metal
在 (−8, 8) 和 (8, −8) 两种平移下分别有 1,736 和 1,752 个通道值
偏离直接绘制。

**修复**。输出裁剪在滤镜执行后才生效，原先仅因存在 clipPath
就降低了滤镜输入的曲线细分精度，导致裁剪内部的圆边也发生变化。
现在原图和各替换图形沿用无输出裁剪时的精度判断。保留蒙版限制、
原语输入裁切、命名结果索引及输出裁剪的执行顺序。

**独立对照**。两种圆形来源、两个平移方向和 100%、80% 两档填充
组成八组。x ≥ 103 的像素要求四通道全零，其余像素按 40 × 40
图块回绕并撤销平移，逐字节比较直接绘制结果，另用圆与单位像素
的交叠面积核对预乘 RGBA。41 × 39 的 Metal 局部重放区域同时跨过
图块接缝和裁剪边界，与整图裁切单独对照。

**验证**。macOS Release 三组通过 603 项、跳过 8 项，iPad 模拟器
ComparisonTests 通过 235 项、跳过 2 项。跳过项涉及 Paris、Tiger、
可变字体、PDF 样书及另行运行的 resvg。两端八组输出与按上述
坐标取样并裁剪的直接绘制逐字节一致，Metal 局部重放无差异。
相对独立面积计算，两档填充的 Metal Alpha 峰值误差由 59、48
降至 6、5。

两端系统与 Metal 后端严格集各 825 项，731 项匹配，94 项已知
差异均通过独立对照。全集各 1,679 项，1,585 项匹配。与第 294
阶段逐项比较，判定、验收分类、均差、超差像素比例及独立对照
结果均未变化。未修改参考图、误差上限或像素阈值。

### 第二百九十六阶段 · 输出蒙版下的多输入滤镜圆边覆盖率

**复现**。第 295 阶段报告中的三个无效或循环蒙版引用、三个
feImage 循环引用及 feTile 复杂变换均通过独立对照。将第 295
阶段的矩形裁剪分别替换为 Alpha 和亮度蒙版。在可见区内，无论
圆来自 SourceGraphic 还是同文档 feImage，Metal 在 (−8, 8) 和
(8, −8) 两种平移下均分别有 1,736 和 1,752 个通道值偏离直接绘制。
系统后端没有该偏差。

**修复**。Metal 在滤镜链完成后才应用输出蒙版。此前蒙版的存在
使原图和替换图形都退回较粗的曲线细分，即使蒙版完全透过也会
改变圆边。现在由实际滤镜操作和输入引用决定填充精度，与输出
蒙版和裁剪无关。蒙版本身仍独立绘制，覆盖率、亮度转换、原语
子区域及合成顺序保持不变。

**独立对照**。Alpha 蒙版在左侧绘制不透明黑色，右侧透明。
亮度蒙版在黑色底上绘制同尺寸白色矩形。两者都应在 x < 103 时
完整保留平铺结果，其余像素四通道为零。交换蒙版模式会改变
预期可见区。两种蒙版、两种圆形来源、两个平移方向和两档填充
组成 16 组。逐像素回绕图块并撤销平移，与直接绘制逐字节比较，
另以圆与单位像素交叠面积核对预乘 RGBA。41 × 39 的局部重放
同时跨越图块接缝和蒙版边界。保留原有 clipPath 对照。

**验证**。macOS Release 三组通过 604 项、跳过 8 项，iPad 模拟器
ComparisonTests 通过 236 项、跳过 2 项。跳过项涉及 Paris、Tiger、
可变字体、PDF 样书和另行运行的 resvg。两端 16 组蒙版输出均与
按上述坐标取样和遮挡的直接绘制逐字节一致，Metal 局部重放与
整图裁切一致。相对独立几何计算，Metal 两档 Alpha 峰值误差由
59、48 降至 6、5。

两端系统与 Metal 后端分别运行 resvg，严格集各 825 项，731 项
匹配，94 项已知差异均通过独立对照。全集各 1,679 项，1,585 项
匹配。与第 295 阶段逐项比较，判定、验收分类、均差、超差像素
比例与独立对照结果均未变化。未修改参考图、误差上限或像素阈值。

### 第二百九十七阶段 · Metal 几何精度与覆盖率评审

本阶段只做设计评审和 macOS Metal 底层诊断。两次使用 VectorRenderer 在 64 × 64 透明目标上测量，结果一致。未经过 SVG 解析或滤镜。以下均为 8 位 Alpha，坐标按像素左上角计。

同一次填充中，同向矩形从 (8.25, 8) 开始，宽高均为 32。检查像素 (8, 16)。嵌套对照的内矩形从 (8.5, 9) 开始，宽高均为 30。独立期望直接由该行区间长度乘 255 后就近取整得到。

| 轮廓 | 非零期望 | 非零面积实测 | 奇偶期望 | 奇偶面积实测 |
| --- | ---: | ---: | ---: | ---: |
| 单矩形 | 191 | 191 | 191 | 191 |
| 重复两次 | 191 | 255 | 0 | 128 |
| 重复三次 | 191 | 255 | 191 | 64 |
| 两条边相距 1/4 像素 | 191 | 255 | 64 | 191 |

4、8、16 样本 MSAA 在这四组轴对齐对照中均符合期望。最后一行证明仅去除重复轮廓仍会留下错误。

第二组固定圆心 (32, 32)，同一条由四段三次贝塞尔曲线组成的圆路径开启 pageFill，分别以不透明白色和两端均不透明的红白线性渐变绘制。独立约束是只改变 RGB 时覆盖率不变。

| 半径 | Alpha 不同的像素数 | 最大绝对差 |
| ---: | ---: | ---: |
| 11 | 0 | 0 |
| 12 | 92 | 54 |
| 15 | 108 | 53 |
| 24 | 184 | 51 |

关闭 pageFill 的普通纯色路径在四档下均与渐变的 Alpha 全图一致。半径 11 到 12 跨过四分之一圆弦长 16 的分界。该对照证明画刷参与了几何精度选择，不能据此认定任一结果为理想圆真值。

这两组诊断与第 296 阶段的 94 项固定参考差异尚未建立逐例对应关系。本阶段没有修改渲染实现或重新运行双端全集。实施顺序见[几何精度与覆盖率](#几何精度与覆盖率)。

### 第二百九十八阶段 · 多轮廓填充和奇偶裁剪

第 297 阶段的两组问题分开处理。本阶段修复面积模式的绕数积分，保留原有曲线细分策略。实现见[几何精度与覆盖率](#几何精度与覆盖率)。

[独立几何测试](Tests/MVGTests/WindingCoverageTests.swift) 使用未经瓦片裁切的原始 Double 顶点，预先枚举边与边、边与像素侧边的交点，按分带中线的跨度计算面积。GPU 从瓦片内线段出发，按相邻边交换顺序的时机分带。两种算法独立构造事件与积分，不读取固定 PNG 或另一后端的结果。

- 初版 9 组几何分别用非零和奇偶规则填充，修复前有 14 组整图不一致。单个、重复两次和三次的矩形在 (8,16) 的非零 Alpha 均应为 191，奇偶 Alpha 分别为 191、0、191。两条边相距 1/4 像素时分别应为 191、64。跨瓦片自交点 (16,16) 应从 96 恢复为 128。
- 加入同向与反向嵌套三角形后共 11 组几何。每组两种规则各测直接填充和裁剪，以不透明品红检查 48 × 48 全图预乘 RGBA，包括 1/6 覆盖率对应的 42.5 字节舍入。另按 resvg 星形填充与裁剪的两套坐标，检查五个自交点及落在像素边界的左右两侧。
- 首轮将所有轮廓统一复算时，两个递归 feImage 用例的外框和 font/simple-case 的平均误差超出既有上限。保留原生笔画及字形的轮廓积分后恢复。非缩放描边在笔空间展开后也须保留描边标记，避免密集偏移轮廓进入普通填充的重复扫描。

macOS 和 iPad 模拟器 Release 均通过新增整图、星形交点及原有轮廓重排测试。MVGTests 各 141 项，Mac 全部通过，模拟器因线性目标能力跳过 1 项。ComparisonTests 各 238 项，首轮缺少 Paris 和 Tiger 输入，指定 SVG 包的 tiger.svg 后双端补测通过，Paris 未运行。补齐非缩放描边标记后，Mac 的 ComparisonTests 从首轮 73.0 秒降至 28.1 秒，模拟器从 64.6 秒降至 26.4 秒，均为整套测试墙钟时间。

对比第 296 阶段，双端系统与 Metal 各自严格集 731/825 匹配，全集 1,585/1,679 匹配，94 个固定差异均通过独立验收。逐项判定、验收分类和独立对照通过状态无变化。两端均差与超差比例一致，系统后端两项数值保持原样。Metal 全集均差升高 11 项、降低 3 项，超差比例升高 11 项、降低 2 项。严格集仅 painting/fill-rule/evenodd.svg 均差增加 0.000314，超差增加 4 像素，仍通过。

11 项升高集中于星形奇偶填充与裁剪。独立检查 masking/clip-rule/clip-rule=evenodd.svg 的 500 × 500 网格，(296,187)、(250,341)、(326,282) 的几何与 Metal Alpha 分别为 108、164、99，固定 PNG 分别为 160、205、240。painting/fill-rule/evenodd.svg 的 (326,294) 为 128，固定 PNG 为 176。保留按实际绕数求出的面积，参考图、误差上限及像素阈值不变。

### 第二百九十九阶段 · 按设备空间选择曲线细分

实现见[几何精度与覆盖率](#几何精度与覆盖率)。本阶段删除了原图、替换输入和图案的精度传递链，保留颜色、滤镜采样和合成逻辑。停止为新增滤镜组合维护曲线细分白名单。

[几何对照](Tests/MVGTests/CurvePrecisionTests.swift) 在相同网格下用纯色、线性、径向、扫描渐变、图片和裁剪绘制圆、圆角矩形、二次与三次曲线，分别检查单位变换和带斜切的非等比变换。不同画刷的 Alpha 全图相同，白色直接填充与白色裁剪逐字节相同。独立求积使用 x = 8 + 48t、y = 8 + 144t(1−t)，对每列求曲线下面积，升阶前后整图相同，最大列误差 0.013971 像素。第二条曲线 x = 960t、y = 2880t(1−t)，旧上限 100 段时仅弦近似就会造成超过 0.07 像素的列误差。本次 216 段，实测最大列误差 0.018076 像素，两条均小于 1/32 像素。

[SVG 对照](Tests/SVGRendererTests/ComparisonTests.swift) 使用半径 11、12、15、24 的圆。纯色与不透明渐变 Alpha 相同，通过零位移、填色和算术合成取回命名原图时，预乘 RGBA 与直接绘制逐字节相同。相对独立圆面积的最大通道误差依次为 5、5、6、6。试验中，通用 Euler 细分使半径 150 的圆形裁剪在局部重放出现 3 个通道值差异，稳定网格求值后归零。单独改动显式字形路径会破坏 4 项独立对照，连同字形改用更小的 Euler 容差又会使 6 项超过已锁定的误差上限，因此保留紧凑二次段和字形的原策略。

macOS 与 iPad 模拟器 Release 各跑 MVGTests 142 项，另补测大曲线并复跑跨画刷对照。Mac 无跳过，模拟器因线性目标能力跳过 1 项。两端 ComparisonTests 各 239 项，Tiger 通过，Paris 缺输入跳过，均无失败。模拟器 resvg 首次构建受并行 PDF 接口变更阻塞，重新构建后以 test-without-building 运行同一套 Release 测试。

两个平台的系统和 Metal 后端各自严格集 731/825 匹配，全集 1,585/1,679 匹配。相对第 298 阶段逐例状态、验收分类和独立对照通过状态不变，94 项已知差异的均差和超差比例均无增加。两端逐项均差与超差比例一致，系统后端数值未变。未改参考图、已知差异上限或像素阈值。

Metal 全集均差增加 37 项、降低 32 项，超差比例增加 35 项、降低 28 项。严格集两项指标均为增加 26 项、降低 17 项。均差增幅最大的是 drop-shadow-function-mm-values.svg（+0.064166），超差比例最大增幅为 0.2132 个百分点。37 项中 23 项为投影。对 missing-rx-attribute.svg 与 missing-ry-attribute.svg 的 500 × 500 固定 PNG 直接解码调色板 Alpha，排除外框后在 (286,395) 读到 34，半径 150 的解析圆面积对应 125。同尺寸圆形裁剪独立测试的 Metal 最大 Alpha 偏差为 10，局部重放逐字节相同。此对照只解释圆形边缘与参考图的分歧，不能据此判定所有投影及图案的合成误差均来自参考图。

### 第三百阶段 · 圆形投影与中间表面量化

按第 298、299 阶段全集的相同相对路径配对，筛选 Metal 均差严格增加的 37 项。全部原已匹配固定参考图，与 94 项已知差异分开统计。

| 类别 | 数量 | 复核依据 |
| --- | ---: | --- |
| feDropShadow | 8 | 锐利偏移、模糊、裁切、百分比回退、颜色及透明度 |
| CSS 投影 | 15 | 9 个有效函数。另 6 个逗号分隔、参数不足、参数过多或百分比非法的样本只绘原图，包括两个非法投影串联 |
| 裁剪、蒙版与显示 | 6 | 星形子级与自身裁剪、文字变换裁剪、小对象蒙版、display 与 visibility 的参考盒 |
| 图案 | 2 | 小圆平铺放大、图案与圆角矩形反向旋转 |
| 形状与嵌套视口 | 5 | 省略单轴半径的两个圆、百分比椭圆、闭合后圆弧、嵌套 SVG |
| 其他滤镜 | 1 | 画布外圆的高斯模糊 |

#### 固定图与解析面积

23 项投影都是 500 × 500 网格上以 (250,250) 为中心、半径 150 的实心圆。逐张解码固定 PNG 的 Alpha，在圆周两侧 0.72 像素带内用圆的解析积分求像素面积。普通投影在原图后方合成，最终 Alpha 为 a + b(1−a)，不能小于原图覆盖率 a。上述滤镜区域均包含原圆。每张参考图都有违反此下界的像素，各图最大缺额为 42 至 91 级。只画原图的 6 项在 (286,395) 为 34，几何值为 125。with-flood-opacity 在 (215,104) 为 189，原圆已应达到 244。这一检查不依赖模糊核、投影颜色或两个渲染后端。

另 14 项按图元和变换核对。两个省略半径的圆也出现 34 对 125。按 500 × 250 视口把百分比椭圆换算为半轴 200 和 50，(382,87) 的参考 Alpha 为 59，解析值为 116。小圆图案内部的 (229,200) 则为 191 对 150。星形与圆交叠处沿用独立星形交点与圆面积测试。上述边缘误差不能证明其余文字、裁剪和离屏合成均正确，未依据固定 PNG 反调细分参数。

#### 合成前的量化

[整图对照](Tests/SVGRendererTests/ComparisonTests.swift) 用红色半像素直边和蓝色半透明投影隔离几何与合成。原图覆盖率 1/2，零偏移无模糊时可见投影为 1/8，Alpha 为 5/8，乘 255 得 159.375。旧 Metal 把原图先取整到 128，再经投影着色和混合，输出 [128,0,32,160]。零偏移与水平平移 8 像素两组都出现 1 级偏差。

[表面规划](Sources/MVG/RasterPlan.swift) 由保存前景的混合步骤向前标记两个操作数，沿着色矩阵、高斯、平移和引用回溯。原图、需要复用的混合结果和末轴卷积输出按需使用浮点表面，继续由原预算机制计费。颜色空间转换、裁剪与几何细分都不变。两组 Metal 整图现与独立预乘 RGBA 逐字节一致。系统后端仍按字节表面合成，半像素直边允许观察到量化差异，未将其作为真值。

同尺寸圆以红色和蓝色分离前景与投影，分别测试偏移 (15,15) 的锐利投影与偏移 (25,50)、标准差 15 的模糊投影。对解析覆盖率作双精度分轴高斯卷积，独立计算可见投影与预乘颜色。两组系统后端 RGBA 峰值误差均为 [14,0,7,14]，Metal 均为 [10,0,5,10]，四组 Metal 局部重放与整图裁切均逐字节一致。

#### 双端回归

macOS 和 iPad 模拟器 Release 使用相同输入。MVGTests 各 143 项，Mac 全部通过，模拟器跳过 1 项线性渲染目标能力测试。ComparisonTests 各 241 项，均因缺少 Paris 输入跳过 1 项，其余通过。复用各自已构建的测试包跑 resvg。系统和 Metal 各自严格集 731/825 匹配，全集 1,585/1,679 匹配，94 项固定差异均通过既有验收。相对第 299 阶段，逐例状态、验收分类和独立对照通过状态未变。双端均差与超差比例逐例一致。未修改参考图、阈值和已知差异上限。

23 个投影的 Metal 均差算术平均从 0.189434 降至 0.186467，仍高于第 298 阶段的 0.140719。7 项降低、8 项不变、8 项升高，最大增幅 0.000080。累计超差像素从 10,553 降至 10,539，其中 5 项增加，最多增加 4 个像素。其余 14 项及全集另外 1,642 项的 Metal 均差和超差比例均不变，系统后端全部不变。没有为贴近旧参考图而切回按滤镜选取几何精度的方案。

### 第三百零一阶段 · 投影两轴卷积之间的精度

#### 八例归因

第 299 到 300 阶段下列 Metal 用例均差略升。下表均差增量按百万分之一计，超差数为像素增量。坐标从左上角零起算，Alpha 三列依次为半径 150 的圆与单位像素相交面积、双精度投影合成结果、原始固定 PNG 读数，均换算为 8 位。

| 用例 | 均差增量 | 超差数 | 坐标 | 前景 | 合成 | PNG |
|---|---:|---:|---|---:|---:|---:|
| only-stdDeviation | 80 | +2 | 215,104 | 244 | 248 | 202 |
| stdDeviation=0 | 63 | −9 | 286,104 | 125 | 125 | 47 |
| with-flood-color | 59 | +2 | 215,104 | 244 | 248 | 202 |
| with-offset-clipped | 62 | −5 | 286,104 | 125 | 125 | 47 |
| with-offset | 79 | −5 | 286,104 | 125 | 125 | 47 |
| with-percent-offset | 80 | +2 | 215,104 | 244 | 248 | 202 |
| drop-shadow-function-em-values | 34 | −1 | 286,104 | 125 | 125 | 47 |
| drop-shadow-function-filter-region | 80 | +4 | 288,394 | 243 | 248 | 199 |

源在上合成满足 A = F + (1 − F) S ≥ F。上述 PNG 样点低于理想前景覆盖率，包含圆边栅格化差异，仅靠改变投影舍入无法解释。testShadowReferenceDiskProfiles 用红色前景分离黑色或蓝色投影，先纵后横做双精度离散卷积，按原语工作色域合成。在 y = 104、215、250、395、430 检查共 20,000 点，包括裁切边界。两端各通道最大绝对差为 (12, 0, 12, 9)，局部重放与整图裁切一致。

#### 隔离轴间舍入

testShadowGaussianAxisPrecision 将蓝色投影与红色矩形分离，选取纵向核完全落在矩形内的一行，直接从水平几何范围和归一化高斯权重求值。σ = 15 时，修复前 x = 242、333 的蓝色及 Alpha 为 227，预期 228，x = 243、332 为 230，预期 231。以 x = 242 为例，双精度值 227.5273，使用量化核约 227.5264，写入半精度后约 227.4829，跨过最终字节的舍入分界。

RasterPlan 将已有的精确输出要求传递到高斯输入色彩转换及轴间暂存，直接卷积与累计盒式路径均保留单精度。每张由 RGBA16Float 提升为 RGBA32Float 的表面每像素增加 8 字节，按实际格式计入原有预算。普通半精度路径保持原策略。σ = 15、16 的 448 个样点逐字节匹配，局部重放通过。

#### 双端回归

macOS 与 iPad 模拟器 Release 各跑 MVGTests 143 项、ComparisonTests 243 项，零失败。两端缺少 Paris 输入各跳过 1 项，模拟器另因线性目标能力跳过 1 项。系统与 Metal 各自严格集匹配 731/825，全集匹配 1,585/1,679，94 项固定差异均通过既有验收。与第 300 阶段逐例比较，判定、验收分类、独立对照均未回退。两端数值一致。未改参考图、像素阈值或误差上限。

8 项投影的 Metal 均差平均值从 0.2529105 升至 0.25333225，5 升、2 降、1 不变，超差像素从 2,581 降至 2,580。全集 Metal 均差 11 升、2 降，最大增幅 0.000976。em-values 少 1 个超差像素，with-flood-opacity 多 1 个，其余超差比例不变。系统后端数值全部不变。

### 第三百零二阶段 · 设备瓦片原点、求交与共享端点

#### 坐标和舍入

- 页面按 16 × 16 设备像素分块。请求原点和条带起点的低四位决定首个瓦片中应跳过的行列。负原点也用相同取模规则。离屏层使用未裁切纹素网格中的采样起点，独立周期纹理从自身原点起算。分批、续绘和深层拆分保留网格余量。Arena、容量反馈及 256 个分箱的条带上限计入首端余量，输出纹理尺寸保持请求大小。
- 窗口原点在各轴 [0,4096) 内时保留该轴完整偏移，超过范围或为负时只保留瓦片余量，避免大坐标抵消。纯色路径和裁剪在缩窄到 Float 前还原设备坐标。flatten 在变换中加回偏移，细分完成后扣除整瓦片部分，fine 在画刷采样、背景读取和写回前减去余量。左上方的无效像素先转有符号整数，再通过无符号边界检查剔除。共享顶点只有在距整数小于 16 像素处一个 Float ULP 时才吸附，避免仿射往返使同一边落入不同瓦片。将所有点强制取整到 1/4096 的试验使圆端描边 7 个精确样点发生变化，未采用。
- Bernstein 二次曲线从原始控制点在局部坐标升阶，避免先在大坐标中计算三分之一再平移。最后一段直接使用已舍入的终点。所有边均在瓦片内从上端点独立求交，出口不再沿已裁切的入口二次插值。两端均落在 1/4096 网格时保留交点浮点值，避免透明三角形二次舍入。其余交点按 1/32768 像素取最近偶数。删除逐线段求交开关，LineSoup 步长仍为 24 字节。

- 径向渐变先恢复设备平移再求逆并按半径归一化，防止收缩渐变选根时放大平移误差。高质量位图也在求逆前恢复平移，采样时先以整数还原像素位置，再加半像素。轴对齐或单轴斜切先计算线性部分再加平移，双轴耦合时使用嵌套乘加。最近邻、周期和定点纹理保留各自的坐标约定。

#### 独立几何对照

testDeviceGridReplay 在 1024 × 400 画布上构造两条水平跨度为 960 像素、斜率相反的分数坐标边。以双精度积分每列的单位像素覆盖率，检查 7,680 个边缘样点的预乘 RGBA，单通道误差上限为 1。再将三次曲线、直边和二次曲线连接成闭合轮廓。三幅图各从 (47,13)、(319,101)、(512,160) 重放，逐字节比较整图裁切。第 301 阶段内核的正斜率边前两窗通道绝对差之和为 6、3，混合路径第二窗为 3。仅对齐瓦片后，混合路径在 (343,235) 的绿、蓝和 Alpha 仍各差 1，局部升阶消除了该差异。

第 301 阶段在两端各有 51 个按标签和区域去重的局部窗口与整图裁切不同。统一几何坐标后剩余 4 个收缩径向渐变窗口及 1 个斜切 feImage 窗口。同步采样坐标后均归零。ComparisonTests.compare 对默认窗口也要求所有 RGBA 字节绝对差之和为 0，替代原先的平均差小于 0.5。此结果限于已测窗口，尚未证明超出有界坐标范围的任意窗口一致。

#### 回归结果

macOS 和 iPad 模拟器 Release 各执行 244 项 ComparisonTests 和 143 项 MVGTests，零失败。两端均未配置 MVG_PARIS，模拟器另因不支持线性渲染目标跳过 testSharedPageBandsAndPadding。resvg 使用 HarfBuzz 默认字体，系统与 Metal 各自严格集匹配 731/825，全集匹配 1,585/1,679。94 项已知差异、逐例匹配状态、独立对照判定和验收分类均与第 301 阶段相同。两端逐例均差和超差比例一致。未改参考图和验收阈值。

系统后端指标未变。Metal 全集均差降低 178 项、升高 165 项，最大增量为 paint-servers/pattern/self-recursive.svg 的 0.001376。超差比例降低 7 项、升高 3 项，painting/stroke 下的 linear-gradient-on-text.svg、radial-gradient-on-text.svg 及 text/tspan/mixed-xml-space-2.svg 各增加 0.000004。三例仍匹配固定图，局部与整图的一致性不代表对固定图的误差全部下降。

### 第三百零三阶段 · 轴对齐交点与渐变文字

#### 差异复核

第 302 阶段相对第 301 阶段，Metal 全集均差上升的 165 例按目录分为 painting 63、text 47、masking 20、structure 15、shapes 11、filters 6、paint-servers 3。74 例增量不超过 0.00001，85 例介于 0.00001 和 0.0001 之间，6 例超过 0.0001。另查超差比例上升的三例，其中 linear-gradient-on-text 均差从 0.109832 降至 0.109792，所以并集为 166 例。

在相同的测试程序、字体和输入下分别加载两版内核，165 例的均差均复现。逐字节比较两版输出，其中 159 例的最大通道差为 1。其余 6 例为径向渐变文字、三例递归图案、feImage/svg 和 indirect-with-multiple-colors，加上线性渐变文字，最大通道差为 17 至 46。仅改变图像采样的乘加顺序不能消除这些差异。保留轴对齐交点的常量坐标后，166 例与第 301 阶段内核相比，14 例逐字节相同，152 例最大通道差为 1。这项对照用于定位变化，旧内核不作为几何真值。

#### 修复与独立对照

- 水平边在瓦片侧边求交时，只有裁切端被舍入到 1/32768 像素，另一端保留原值。人为产生的斜率会让描边覆盖率计算漏掉水平折返。crossing 在两个端点的待求坐标完全相等时直接返回该值，交换坐标后同样处理垂直边。斜边仍走原求交和舍入规则。
- 两例渐变描边的超差像素均位于 (276,199)。按 Noto Sans 字母 x 的斜率 138/202，向内平移 5 像素，水平条覆盖上部 0.6 像素，余下部分为直角三角形。双精度面积对应 Alpha 154.497，固定 PNG 为 128，Metal 从 200 修正为 154。线性和径向的预乘灰度分别从 81、108 改为 62、84。固定图仍有采样差异。
- mixed-xml-space-2 在 (249,230) 的红色字形横条覆盖 0.26，灰色辅助线覆盖 0.625。独立 source-over 结果乘 255 为 (125.5,59.2,59.2,184.2375)。红通道从 126 到 125，Alpha 均为 184。与固定图红通道 93 的差从 33 到 32，属于半整数舍入跨越统计边界，未调整空白处理或排版。
- testAxisAlignedStrokeReturnAcrossTile 用显式斜边及红蓝渐变验证上述面积和预乘 RGBA。另发现线性渐变在两个局部窗口的通道绝对差之和为 56、52。与径向渐变相同，求逆前恢复有界设备平移，采样时在同一坐标系计算像素中心。两个窗口都要求与整图裁切逐字节相同。

#### 第 303 阶段验收

macOS 和 iPad 模拟器 Release 各运行 245 项 ComparisonTests 和 143 项 MVGTests，零失败。两端缺少 MVG_PARIS，模拟器另跳过线性渲染目标能力测试。常规局部重放及新增窗口的 RGBA 字节差均为零。使用第 302 阶段求交内核反测，两例真实渐变文字均触发独立 Alpha 断言，修复后均通过。

两端 resvg 系统、Metal 各自严格集匹配 731/825，全集匹配 1,585/1,679。94 例已知差异不变，原验收分类及独立对照判定无变化。两端逐例均差和超差比例一致。未改固定图、像素阈值和已知差异上限。

相对第 302 阶段，目标 165 例中 18 例均差下降、147 例持平，三个文字目标均各减少一个超差像素。系统全集数值不变。Metal 全集均差下降 19 例、上升 63 例，最大增量 0.000497 来自 structure/svg/no-size.svg，均差回到 32.856326。对这 63 例切换第 301 阶段内核复核，逐通道差不超过 1。另有 6 例超差像素各增加 1 个，分别为 fill-opacity/on-text、mix-blend-mode/color-dodge、paint-order/on-text、paint-order/on-tspan、image/image-with-float-size-scaling 和 text-decoration/tspan-decoration。其中 5 例回到第 301 阶段的超差比例，paint-order/on-tspan 比第 301 阶段少 1 个。这 6 例仍匹配固定图。

### 第三百零四阶段 · 描边内角与颜色减淡

#### 逐像素复核

在同一测试程序与字体配置下切换第 302、303 阶段内核，复现 63 项均差升高记录。按目录分为 text 45、painting 12、structure 3、masking 2 和 paint-servers 1。两版整图逐通道比较，40 例峰值只有 1，23 例峰值为 5 至 189。这里比较的是相邻两版，第 303 阶段与第 301 阶段的比较不能代替这一步。例如 structure/svg/no-size.svg 只有 497 个通道各差 1，而 color-dodge.svg 仅三个像素发生变化，绿色通道却可相差 189。

超差数净增 1 不一定表示只改变了一个像素。颜色减淡在 (110,100) 恢复正确，却在 (268,100) 与 (269,100) 新增两个黑点。装饰文字也同时有超差像素增加与减少。图片用例的超差落在 (7,492) 的描边内角，距位图很远。

#### 实现边界

- color-dodge 非预乘源色在恢复饱和通道时可能略大于 1。背景为零仍优先返回零，正背景遇到大于等于 1 的源色直接返回 1，避免负分母。对透明白到黄色渐变覆盖不透明绿色的首行检查 300 个像素，预期为 (0,128+127t,0,255)，t 取设备像素中心在渐变轴上的比例。
- 原先只有斜边触发水平折返积分。现在编码器遇到同一子路径中连续的绘制段时，标记原生描边可能有连接。通过 STYLE_FLAGS_JOINED、DRAW_INFO_FLAGS_JOINED_BIT 和 CMD_JOINED_STROKE 传到面积内核，指令长度保持四个字。仅由独立单段子路径组成的十字线不触发新增逻辑。标志按绘制命令设置，混合多段与独立线段时尚无逐连接归属信息。
- 水平边横跨像素且垂直边穿过该切分高度时，按上、下两段分别限幅后相加。新增正交修正只覆盖原始有符号面积绝对值大于半个像素的情形。两个正交条带宽度之和不超过 0.5 时，重叠面积最多为 1/16，仍沿用原积分，未消除这部分偏差。全量改用绕数积分的试验改变了独立十字线的相交语义及稀疏边缘，未通过现有严格集上限。斜边原有判据保留。

#### 独立几何与预乘 RGBA

按固定 Noto Sans 字面和像素比例计算 T 的横竖条带在单位像素内的宽度 u、v，覆盖率为 1−(1−u)(1−v)。装饰文字用黄色 n 上红描边未覆盖的面积独立计算绿色通道。新测试另用显式方框和渐变，不依赖字库或参考 PNG，检查两处非整瓦片窗口的局部重放。

| 用例 | 位置 | 第 303 阶段 | 独立计算 | 修复后 |
|---|---|---|---|---|
| fill-opacity/on-text | (149,199) G/A | 125/250 | 97.984/195.203 | 98/195 |
| paint-order/on-text 与 on-tspan | (137,154) B/A | 255/255 | 248.753/248.753 | 249/249 |
| tspan-decoration | (217,249)、(219,249) G | 7、26 | 53.072、64.547 | 53、65 |
| image-with-float-size-scaling | 外框四个内角 A | 255 | 191.25 | 191 |
| color-dodge | (268,100)、(269,100) G | 0、0 | 189.141、189.504 | 189、189 |

#### 双端验收与剩余差异

- 第 303 阶段内核在六例独立对照中触发 14 处断言，修复后全部通过。按上表顺序分别统计两种 paint-order，六例超差像素从 20、3012、2741、1738、4、2 降至 18、3011、2740、1729、0、0。局部重放窗口的预乘 RGBA 与整图裁切逐字节一致。
- 相对第 303 阶段，63 例 Metal 均差下降 60、持平 3。超差比例下降 15、持平 45、上升 3，后三例为 text/text-decoration 下的 all-types-inline、all-types-inline-comma-separated 和 all-types-inline-no-spaces，各增加 2 个超差像素。
- macOS 与 iPad 模拟器各执行 246 项图像对照和 143 项 MVG 测试，零失败。两端均跳过未配置的 Paris 大图，模拟器另跳过不支持的线性渲染目标。resvg 两端各后端严格集 731/825 匹配、94 项已知差异，全集 1585/1679 匹配。两端的均差、超差比例和分类一致，系统后端指标与第 303 阶段相同，未更换参考图或调整阈值。
- 全集 Metal 均差下降 1335、持平 38、上升 306，超差比例下降 33、持平 1607、上升 39。均差增量最大的是 pattern/self-recursive.svg 和 pattern/self-recursive-on-child.svg，均为 0.002816。没有新增失配或触发已知差异指标回退，仍需单独核查这些数值上升的用例。

### 第三百零五阶段 · 分数周期描边网格与超差像素归因

#### 第 303 至 304 阶段逐像素复核

在同一程序中分别使用两版内核，导出预乘 RGBA 与固定参考图逐像素比较。超差比例增加的 39 例包含 35 个 structure/image、1 个 masking/clip 和 3 个 text/text-decoration。另查均差增量最大的两个递归图案，它们的超差比例未增加。按原判据统计，39 例新增的 133 个超差像素全部符合独立几何计算，保留第 304 阶段内角修复。

| 位置 | 新增像素 | 几何对照与第 304 阶段输出 |
|---|---:|---|
| 80 单位视口的外框内角 | 75 | 内边界在 9.375，两个 0.375 宽条带的并集给出 A=155。固定图同一对称外框的不同角可为 192、160、111 |
| preserveAspectRatio 的横向图框 | 48 | 两条带宽度 0.25 与 0.75，黑色覆盖 0.8125。透明底 24 点 A=207，蓝底 24 点 B=48、A=255 |
| recursive-2 内层框 | 4 | 内边界在 57.5，面积 0.75，A=191 |
| 三个 all-types-inline 变体 | 6 | Noto Sans 每字身 120 像素，半线宽 1.25。T 的左下内角和 e 的右下内角由字形坐标换算得到 G=89、77，A 均为 255 |

#### 分数周期网格

self-recursive.svg 与 self-recursive-on-child.svg 的循环填色被截断后仍有沿单元边界的绿色描边。两版每例改变 228 个像素，其中 4 个在外框，224 个在网格。原周期纹理把 100 × 62.5 像素单元栅格化到 100 × 63，再插值回设备网格。以 (98,61) 为例，像素内竖条宽 0.25、横条高 0.75，覆盖率应为 0.8125。第 304 阶段 G/A 为 92/183，固定 PNG 为 114/227，按面积计算为 104/207。

SVGRecorder 在图案定义只含一个沿单元边界的实线纯色矩形描边时，将重复网格录制为外框与内部孔洞组成的奇偶填充路径。目标轮廓单独裁剪，外围多取一圈单元，避免外框和目标边界重合。单次最多 512 格，同时扣减图案和录制预算。虚线、非缩放描边、复杂内容、非轴对齐的图案映射及超限网格继续使用原平铺流程。

独立对照在 x∈[105,395)、y∈[55,445) 按像素计算两条周期带的并集，避开目标圆角与深蓝描边。每例 113,100 个像素，第 304 阶段有 4,576 个像素至少一通道误差大于 1，峰值 32。新增测试还将递归填色与显式无填色进行整图比较，检查两处非整瓦片窗口。

#### 第 304 阶段验收

- 两个递归用例的 Metal 内部采样区各 113,100 个像素均与独立 RGBA 逐字节一致。合成测试的递归与无填色整图相同，所有已测局部重放与整图裁切相同。两例对固定 PNG 的均差均从 0.439913 升至 0.499277，超差比例保持 0.000688。例如 (98,61) 的固定图 A=227，与几何值 207 相差 20。独立对照不覆盖圆角和深蓝描边，不能据此判断全部参考差异。
- macOS 和 iPad 模拟器逐例指标一致。系统与 Metal 各自严格集匹配 731/825，全集匹配 1585/1679，94 个已知差异不变。相对第 304 阶段，系统指标及 Metal 其余 1677 例指标不变。参考图、超差阈值和已知差异上限均未调整。
- 每端执行 247 项图像对照和 143 项 MVG 测试，零失败。两端均未配置 Paris 大图，模拟器另因 GPU 能力跳过线性渲染目标测试。

### 第三百零六阶段 · 嵌套描边网格与平移原点

第 305 阶段覆盖了自引用填色退化后的单层矩形描边。paint-servers/pattern/recursive-on-child.svg 中两个图案相互引用，截断循环后，内层矩形的描边仍作为外层矩形的填色参与合成。两层不透明描边重合时，先各自求覆盖率再合成会把同一块面积计入两次。单层图案的 x/y 也会产生平移命令，旧的恒等变换检查让它回到周期纹理插值。

- 合成用例中 (198,55) 仅有 1/4 像素被绿色覆盖。旧值 (0,56,0,112) 接近两次叠加的覆盖率 1−(1−0.25)²，独立计算为 (0,32,0,64)。平移一整个周期后，(105,60) 应透明，旧值为 (0,16,0,32)。
- 识别边界描边时通过栈累计纯平移，按单元原点反算矩形局部坐标。仅当先绘制的内层网格与外层周期和原点相同、内层描边不宽于外层、后绘制的外层描边完全不透明时，才可消去被覆盖的内层。内层填色的路径裁剪只会缩小其可见范围。反例保留更宽、透过半透明外层或错位后仍可见的红色描边。
- 网格识别最多检查 8 层，每层最多 32 条命令和一个内层图案，沿用单次 512 格与共享录制预算。超限或无法证明覆盖时走原有录制流程。
- resvg 套件中的互引用图案按上下两个矩形分别检查 x∈[105,395)、y∈[55,220) 或 [280,445)，共 95,700 个预乘 RGBA 像素。合成用例另查整周期和负向分数平移，按各轴相位计算像素与条带交集，再按并集求覆盖率。

#### 双后端复核

仅修改 Metal 时，三个局部窗口与 Quartz 比较的超差比例超过原上限 0.055。两端分别对照几何后，将网格判定和孔洞路径统一到 SVG 的 PatternGeometry，Quartz 和 Metal 均按原目标路径裁剪。合成测试的两个检查点分别恢复为 (0,32,0,64) 和全透明。固定 recursive-on-child.svg 的相同位置 A 为 89 和 12。该用例 Metal 两个内部区域共 95,700 个像素逐字节符合独立几何，不据此推断未采样的外框。

| 固定 PNG 对照 | 第 305 阶段均差 → 当前均差 | 超差像素数变化 |
|---|---|---|
| recursive-on-child，Metal | 0.495731 → 0.543007 | 3076 → 2164 |
| recursive-on-child，Quartz | 0.493635 → 0.543823 | 3072 → 2164 |
| self-recursive、self-recursive-on-child，Quartz 各例 | 0.436839 → 0.498889 | 154 → 154 |

macOS 与 iPad 模拟器每个后端严格集匹配 731/825，全集匹配 1585/1679。逐例均差、超差比例与分类跨平台一致。除表中四项外，全集其余指标未变，94 个已知差异不变，未修改参考图或放宽阈值。

macOS 的 SVG 包 232 项测试全部通过。MVG 与图像对照每端共 392 项，macOS 跳过 1 项，iPad 模拟器首次启动图像测试被终止，串行复测跳过 2 项，均零失败。两端均未配置 Paris 大图，模拟器另缺少线性渲染目标所需的 GPU 能力。所有已测 Metal 局部窗口与整图裁切逐字节一致。

### 第三百零七阶段 · 非等比缩放与镜像网格

第 306 阶段全集的 94 项 Metal 固定图差异中，pattern 目录仅有 invalid-patternTransform.svg 与固定 PNG 不同。其奇异矩阵回退与已有显式对照均差为 0。out-of-order-referencing.svg 虽有 2.303952 的固定图均差，独立对照均差仅 0.004354。两者都没有证据支持改变回退规则。本阶段用合成几何检查固定图库未覆盖的单元边界描边。

#### 复现与修复

原网格识别只接受平移。内容经 viewBox 或分组非等比缩放后，即便矩形映射后仍恰好沿单元边界，两个后端都会改用纹理平铺。分数周期插值会让相邻透明像素染色。横向放大两倍的 viewBox 与水平镜像在 (105,60) 都得到预乘 RGBA (0,16,0,32)，该位置应全透明。纵向镜像缩小一半时，(105,61) 得到 (0,40,0,79)，几何交集只有 0.125 像素，应为 (0,16,0,32)。

Quartz 与 Metal 共用 SVGScene 的图案几何。内容变换按栈合成，先将矩形映射到单元坐标，再验证完整边界。水平和垂直半线宽分别乘以轴向缩放的绝对值，使用两者生成网格孔洞。对嵌套图案还要把子单元和两个半线宽映射到同一坐标系。任一方向仍有底层描边可见时保留原平铺，拒绝合并时不扣除网格展开预算。混轴变换、非缩放描边及虚线继续使用原流程。

#### 独立对照

三组 500 × 500 测试使用 100 × 62.5 像素周期。前两组半线宽为 (2.5,1.25)，纵向缩小组为 (1.25,0.625)。在每组 113,100 个内部像素上分别计算两条带的交集宽度 u、v，以 u+v−uv 得到覆盖率。另在 Quartz 检查透明间隙、直边和交点，并在两个非整瓦片窗口检查 Metal 局部重放。嵌套测试覆盖横向放大和纵向镜像放大，分别验证底层被完全遮住或仅一个方向露出时的判定和预算。

#### 第 305 阶段验收

macOS 和 iPad 模拟器的三组合成用例各端合计 339,300 个 Metal 内部像素与几何值逐字节相同，Quartz 抽查通道误差不超过 1，所有已测局部重放与整图裁切逐字节一致。系统和 Metal 各自严格集 731/825、全集 1585/1679 匹配，94 个已知差异不变。相对第 306 阶段，两端逐例均差、超差比例及分类均未变化，参考图与阈值未调整。

macOS SVG 包 233 项全部通过。每端 250 项图像对照和 143 项 MVG 测试零失败。两端均未配置 Paris 大图，模拟器另跳过需要 Apple GPU family 4 的线性渲染目标测试。

### 第三百零八阶段 · 直角旋转和轴互换网格

第 307 阶段的 94 项固定图差异中，图案目录的 invalid-patternTransform.svg 与显式对照均差为 0。继续检查固定图库没有覆盖的轴互换。原实现只识别对角矩阵，转置后的矩形网格会退回纹理插值。另一个原因是 rotate(90) 经三角函数计算后余弦留有尾差，即使矩形恰好贴合单元也无法通过精确边界检查。

Quartz 和 Metal 共用图案网格判定。每个输出轴只取一个不同的输入轴，允许线性矩阵为对角或反对角。内容描边和嵌套底层的半线宽 (u,v) 统一映射为 (|a|u+|c|v, |b|u+|d|v)。整张图案旋转时在图案空间逆映射目标范围，生成孔洞后沿原矩阵绘制。只对精确的直角倍数消除三角函数尾差。带旋转中心的 450° 和 −270° 对照同一矩阵，90° 两侧相差十亿分之一度的输入仍走原平铺。嵌套底层仅在两个方向均被遮住时合并并扣除 16 格预算。

独立对照覆盖内容旋转 90°、转置镜像、外层图案旋转 −90° 三种情形，均叠加非等比缩放。设备周期为 100 × 62.5，半线宽为 2.5 和 1.25 像素。修复前三组 Metal 在透明间隙 (105,60) 均得到预乘 RGBA (0,16,0,32)。按水平和垂直条带的像素交集求并集面积，预期为全透明。每组逐字节检查 113,100 个内部像素，另取 5 个 Quartz 样点和 2 个非整瓦片的 Metal 局部窗口。

首轮全局改动使 Quartz 的 masking/mask/recursive-on-self.svg 均差从 8.621420 增至 8.621569，触发严格检查。渐变上下文与路径文字也出现末位变化。最终仅在 patternTransform 和图案定义展开期间对直角使用精确矩阵，其他场景保持原三角函数计算。

最终 macOS 与 iPad 模拟器每端 339,300 个 Metal 内部像素均与独立 RGBA 计算逐字节一致，Quartz 抽查误差不超过 1，所有已测 Metal 局部重放与整图裁切逐字节一致。系统与 Metal 各自严格集 731/825、全集 1585/1679 匹配，94 个已知差异不变。与第 307 阶段相比，逐例分类、均差、超差比例和独立对照指标均未变化。参考图和阈值未改。

macOS SVG 包 235 项全通过。两端各 251 项图像对照与 143 项 MVG 测试零失败，两端均跳过未配置的 Paris 大图，模拟器另跳过需要 Apple GPU family 4 的线性渲染目标测试。

### 第三百零九阶段 · 仿射平铺的解析面积与原样重绘

以 `filters/feTile/complex-transform.svg` 为例。套件固定 PNG 为 UB 占位图，当前验收使用 resvg 0.51.0 重绘。另用双精度面积积分核对两端的实际几何，独立于两套渲染器和原有的显式图案对照。

#### 从原语到设备像素

- 目标框为 (40,30,90,75)，默认滤镜区域向四周扩展 10%，得到 [31,139] × [22.5,112.5]。feFlood 声明的单元为 [28,38]²，可见部分为 [31,38] × [28,38]。先平移 (5,5)，再按继承的原语子区域裁切，保留 [36,38] × [33,38]。feTile 重复的是整个 10 × 10 单元，不能以剩余色块的宽高为周期。
- 与输出相交的矩形左上角为 (36+10i,23+10j)，i 从 0 到 10，j 从 0 到 8。每块宽 2 高 5，99 块均完整落入滤镜区域。
- 先旋转 30° 再水平斜切 30°，乘 500/200 后，X = 5x/√3，Y = 5x/4 + 5√3 y/4。列步长为 (28.867513,12.5)，行步长为 (0,21.650635)。首块左上角为 (103.923048,94.796461)，末块右下角为 (398.371686,406.326859)。行列式为 6.25，总面积为 99 × 10 × 6.25 = 6187.5 平方像素。
- 设备空间上下边满足 Y = mX + b，其中 m = √3/4。将每个像素的横区间与色块相交，沿相交区间积分 clamp(mX+b−j,0,1)，j 为像素行号。上下边积分之差即像素覆盖率。将覆盖率乘以预乘前的 (46,139,87,255) 后逐通道四舍五入。单测去掉两个黑框以隔离图块，完整用例的离线统计保留相同黑框，Alpha 面积只统计框内图案。

#### 双后端修复与浏览器实测

原路径先把平移量舍入到离屏像素，重复已栅格化的单元后再仿射采样。对只有首步纯色填充、平移、原语裁切和最终平铺的链，SVG 在用户空间先求平移后的可见矩形。按声明周期枚举与输出相交的重复项，将每块裁切后合为一条路径，交由 Quartz 或 Metal 在目标设备空间计算覆盖率。保留命中区域。只在混轴变换且没有额外蒙版、裁剪、组透明度和混合时启用。单次最多 512 块并计入路径元素预算，无法展开时走原滤镜路径。

500 × 500 原始用例的黑框另有抗锯齿差异。以下均差以渲染结果的黑框与 resvg 黑框共同纳入比较，框内图块由解析积分给出，外框沿用 resvg。超差按任一通道偏差大于 32 统计。

| 实现 | 图块 Alpha 面积 | 相对解析图的 RGBA 均差 | 超差像素比例 |
| --- | ---: | ---: | ---: |
| resvg 0.51.0 重绘 | 7260.510 | 4.555145 | 4.4464% |
| Quartz 原路径 | 5905.290 | 0.429359 | 0.8680% |
| Metal 原路径 | 5937.882 | 0.405053 | 0.9304% |
| Quartz 矢量展开 | 6187.294 | 0.008002 | 0% |
| Metal 矢量展开 | 6187.627 | 0.003759 | 0% |

Firefox 无头截图和本机 WebKit 的 SVG 图像画布均为 500 × 500，均出现 15 列。首末列左边缘约为 103 到 398、103 到 393，平均列距约 21.07 和 20.71 像素。直接用裁剪后的 7 单位作周期得到 20.21 像素，不能精确解释浏览器输出。这里依据 [Filter Effects §9.4](https://www.w3.org/TR/filter-effects-1/#FilterPrimitiveSubRegion) 与 [§9.20](https://www.w3.org/TR/filter-effects-1/#feTileElement) 区分原语子区域和离屏裁切，保持声明周期。浏览器观察仅作实现对比。

#### 验收结果

macOS 与 iPad 模拟器系统及 Metal 后端各自严格集匹配 731/825，全集匹配 1585/1679。**严格检查失败**。已有 94 项差异中，93 项仍在旧上限内，仅本例在两个后端均触发均差与超差比例检查。相对原样重绘，Quartz 从 4.457846、4.1420% 变为 4.555547、4.4456%，Metal 从 4.467206、4.2884% 变为 4.558902、4.4464%。相对显式图案对照，Quartz 均差从 0.425273 降至 0.000232，Metal 从 0.401296 降至 0，两端超差比例均降至 0。其余 1678 项的指标和分类不变。未改参考图和阈值。

macOS SVG 包 236 项全通过。两端各 252 项图像对照和 143 项 MVG 测试零失败。两端未配置 Paris 大图，模拟器另跳过需要 Apple GPU family 4 的线性渲染目标。无框解析测试中，Quartz 与 Metal 的百万通道绝对误差之和分别为 6292 和 5。所有已测局部重放与整图裁切逐字节一致。

### resvg-test-suite 专项结项

第 309 阶段结束本轮逐例差异排查。保留现有测试、参考图、阈值和回归入口，后续按渲染改动需要复测。结项时 Quartz 与 Metal 各有 94 个参考差异，含 `filters/feTile/complex-transform.svg` 一例严格检查失败。该例的独立几何验收与原样重绘结果分别记录，详见上节。

### 第 310 阶段 · W3C SVG 1.1 静态像素基线

采用 [W3C SVG 1.1 Second Edition 20110816](https://www.w3.org/Graphics/SVG/Test/20110816/) 原包。Tests/run-w3c-svg.py 固定归档 SHA-256 和 HarfBuzz 使用的 resvg 字体提交。归档、资源、清单、排除原因、日志与逐例结果均留在本地 .build。首次运行可用 `python3 Tests/run-w3c-svg.py --fetch`，仅盘点加 `--inventory`，模拟器运行加 `--ipad <UDID>`。下载只用于准备固定输入，渲染只使用随包资源。

按 svg 与 png 目录同名配对，共 525 个 SVG 和 1 个 SVGZ。以 htmlObjectApproved 为准排除 93 个未获批用例。对 433 个获批用例按测试目的和文档内容互斥排除动画 74、脚本或 DOM 37、交互或浏览历史 37、旧 fonts 专题 13。保留静态文字、altGlyph、带 SVG 备用字体声明的图形、无交互的链接容器和根 SVGZ。SVGZ 只在筛选时解压，解析器收到原始字节。此子集检验静态出图，不代表完整规范符合性。

使用 PNG 原尺寸作为视口，英语语言偏好，HarfBuzz 字体配置与 resvg 默认组相同。共享 ResvgSuiteTests 的 PNG 解码、预乘 sRGB RGBA8 读回和比较函数。全图通道绝对均差须小于 3，任一通道差大于 32 的像素占比须小于 5.5%。保留页框与版本文字。白底、Alpha、上部 300/360 区域和两后端间的均差仅作诊断。Tests/w3c-svg11-baseline.json 逐例保存初始状态，四组共用。缺行、重复行、匹配退化、已有差异无法出图和异常阶段变化会报错。状态检查不把已知差异计入匹配，也不限制同状态内均差波动。

macOS 与 iPad Pro 13 英寸 M5 模拟器分别运行 Quartz 与 Metal。每组 272 例均得到记录，114 匹配、148 超差、3 解析失败、7 场景构建失败。四组逐例状态完全一致。两个平台的同后端逐例指标一致，Quartz 和 Metal 的整图通道均差最大为 0.963（pservers-pattern-02-f）。没有修改渲染器、参考图或容差。

未出图的 10 例按输入定位。conform-viewers-01-t 是根 SVGZ，text-tref-02/03 含内部 ATTLIST。struct-image-05 引用的完整 rects.svg、struct-use-04/05 与 text-tref-01 引用的外部文档含无内部子集的 PUBLIC DOCTYPE，当前受限解析器会拒绝。text-altglyph-01/02 报不支持 altGlyph，struct-image-07 的 xml:base 未将 smiley.png 解析到 images。后续修复 DTD 时保持禁用外部实体和网络加载。

148 例像素差异按以下诊断顺序分流。分组用于定位，仍需用独立几何、字体或色值对照确认具体实现缺陷。

| 主要证据或待查方向 | 数量 | 判断依据 |
| --- | ---: | --- |
| 透明背景与参考底色 | 8 | Alpha 均差超过 128，白底均差低于原值四分之一。仅 filters-light-02-f 白底两项同时达到原阈值 |
| 环境相关 | 2 | color-prop-04-t 使用系统颜色，struct-cond-02-t 依赖系统语言 |
| 文字与字体 | 32 | 剩余 text 专题，需区分字体可用性与排版 |
| 文字附近超差集中 | 58 | 用同一文档追加隐藏 text 的诊断样式，取 Quartz 两次输出变化区及四像素邻域。超过一半超差像素在该范围，含文字裁剪和版本标签，不能直接归咎于字体 |
| 其余按测试目标待查 | 48 | 绘制与描边 11、几何 9、滤镜 8、结构与资源 6、渐变与图案 5、合成 4、样式与颜色 2、裁剪与蒙版 2、视口 1 |

优先复核 struct-image-16-f 的两级外链 SVG 与百分比尺寸（预期全绿、无红色），以及 color-prop-05-t 的 currentColor 继承。两例都能脱离具体字体构造纯色区域断言。

### 第 311 阶段 · 恢复 W3C SVG 1.1 静态子集全部出图

沿用第 310 阶段 272 例、官方 PNG、字体和全图原始 RGBA 阈值。macOS 与 iPad Pro 13 英寸 M5 模拟器的 Quartz 和 Metal 四组均为 116 匹配、156 超差、0 解析失败、0 场景失败。原有 262 例的 1,048 条诊断记录与第 310 阶段逐项一致。逐例状态基线只收紧以下 10 例，恢复绘制的 8 个超差用例继续记为差异。

| 用例 | 处理与剩余差异 |
| --- | --- |
| conform-viewers-01-t | 根 SVGZ 有界解压，超差像素比例仍高于 5.5% |
| struct-image-05-b、07-t | 剥离无内部子集的标准 PUBLIC 声明，05 达标。07 恢复 xml:base 图片，仍超差 |
| struct-use-04-b、05-b | 外部 SVG 支持 ISO-8859-1，04 同时接入本地 CSS 处理指令。两例仍超差，05 优先检查宿主渐变跨文档继承 |
| text-tref-01/02/03-b | 01 恢复外部文字，02 支持受限 ID 声明和惰性文字片段，03 恢复嵌套文字并达标 |
| text-altglyph-01/02-b | 采用原文字符回退，仍与 SVG Fonts 指定字形不同 |

受限输入与资源规则见 [SVG 设计](../SVG/DESIGN.md)。此次保留双后端对照。EBookSystemRenderer 的流式正文和固定版式仍直接使用 SVGCGRenderer，移除前需迁移这两条调用路径。

### SVG 单后端与阅读页呈现

移除 SVG 的 Quartz 绘制与参考实现。SVGRenderer 使用 SVGHBText 的字形和图片资源，录制后统一交给 MVG。MVGCG 的 SVGMetalCanvas 仅为同步导出与预览提供画布适配，独立于阅读页的 MTKView 呈现。导出位图直接读取内部 RGBA8 表面，阅读页使用发布的 BGRA8 纹理。

官方 PNG、解析几何、RGBA、Alpha 和局部重放继续作为验收依据。位图与纹理的一致性只验证输出桥接，不能当成独立渲染器对照。W3C 静态集在 macOS 和 iPad 模拟器各出图 272 张，116 张匹配，156 张保留差异。文字归因用隐藏文字的 Metal 结果定位，不改变判定像素。既有双后端报告保留为历史数据。

### 第 312 阶段 · W3C SVG 1.1 外部字形解析与差异归因

第 311 阶段的 156 例均有 Metal 输出。检查 XML 和资源解析后发现，测试文件在 defs 中引用了 SVGFreeSans.svg 的 ascii 字面，原管线只收集引用，实际排版使用了回退字体。用相同的 272 个输入、字体目录、官方 PNG 和原始判据对照，仅接入外部字形与字距解析后，macOS 和 iPad 模拟器均从 116 例匹配增至 190 例，无新增失败。新增的 74 例中，原诊断为标签区域 45、文字排版 11、描边和几何各 5、滤镜和合成各 2、资源、视口、裁剪和环境各 1。按归因实验提升状态基线，未排除用例或调整像素阈值。

其余 82 例按可观测证据分组，归类只指导排查，不影响验收。

| 线索 | 数量 | 判据或后续核查 |
| --- | ---: | --- |
| 文字区域 | 28 | 隐藏文字复绘后，超过半数超差像素在文字附近。文字专项 21，其他标签 7 |
| 透明底与白底合成 | 8 | Alpha 均差超过 128 且白底均差低于原值四分之一 |
| 滤镜、裁剪与合成 | 13 | 滤镜 9，裁剪蒙版 2，组混合 2 |
| 资源与结构 | 9 | 条件、外部图片与引用实例 |
| 画刷与描边 | 11 | 渐变和图案 5，标记、描边与渲染提示 6 |
| 几何及视口 | 6 | 路径和形状 4，单位或视口 2 |
| 文字文件中未集中于文字的差异 | 4 | text-intro-02-b、05-t、09-b 及 text-tspan-01-b |
| 样式、颜色与环境 | 3 | CSS 和颜色 2，环境 1 |

全集均差降低 266 例、升高 3 例，其余持平。升高的 pservers-grad-17-b、18-b、20-b 中 18-b 仍匹配。超差比例升高的为 pservers-grad-18-b、text-intro-03-b 和 text-intro-05-t。保留这几项波动，不把剩余诊断线索视为已证实的渲染缺陷。

### 第 313 阶段 · W3C 文字字面、定位与间距

按第 312 阶段的原始差异记录选出隐藏文字后超差像素在文字附近占比大于 50% 的 28 例。复现了两个问题。同族首次加载的字面覆盖了所有后续字重和样式，内嵌 font 的轮廓与推进量也未进入定位。SVG 层按声明来源复用字面，将实际选中的推进量、字偶距和字形路径交给原有定位与 Metal 绘制流程。独立合成字形验证右锚点、常规与粗斜体的字宽、显式关闭字偶距、字距、词距和绝对 x 列表。没有对特定用例调整坐标或替换测试字体。

macOS 与 iPad 模拟器均完成 272 例，逐项指标一致。原 190 例匹配全部保留，新增 4 例匹配，剩余 78 例差异。与第 312 阶段相比，13 例均差和超差比例同时降低，259 例不变。沿用原始 PNG、均差小于 3 和超差比例小于 5.5% 的判据，只提升新增匹配项的状态基线。

| 28 例中的新增匹配项 | 均差变化 | 超差像素比例变化 |
| --- | ---: | ---: |
| masking-mask-01-b | 4.194 → 1.384 | 8.171% → 4.380% |
| text-altglyph-02-b | 3.606 → 1.737 | 9.233% → 5.064% |
| text-fonts-203-t | 4.530 → 2.546 | 8.877% → 5.021% |
| text-text-04-t | 4.865 → 1.362 | 9.743% → 4.211% |

剩余 24 例按下一步排查方向分组，不能仅凭 PNG 确定原因。

- 3 例已有改善但仍超差。text-align-04-b 和 text-text-03-b 分别涉及跨片段锚点、字面与装饰线，text-altglyph-01-b 仍需核对替换字形。text-altglyph-02-b 达标仅验证受测图像，不能推断已实现完整 altGlyph。
- 15 例应先控制字体环境和回退。filters-color-01-b、filters-composite-02-b、painting-fill-02-t、pservers-grad-11-b、pservers-pattern-01-b、text-align-06-b、text-fonts-01-t、02-t、202-t、text-intro-01-t、04-t、text-path-01-b、text-spacing-01-b、text-text-08-b、11-t。特别是 text-spacing-01-b 的正文指定 Arial，需在相同字面下分离自然字宽和额外间距。
- 6 例使用声明的轮廓字体，继续核对 pservers-grad-08-b 的文字渐变、text-align-02-b 的基线偏移、text-align-03-b 的锚点和空格、text-deco-01-b 的装饰线、text-path-02-b 的路径定位及 text-text-01-b 的长度调整。

另有 6 例在原 28 例之外同步改善，分别是 render-groups-01-b、03-t、styling-css-05-b、text-text-05-t、06-t 和 text-tspan-01-b。最后一项超差像素比例从 6.115% 降至 5.589%，仍记为差异。

### 第 314 阶段 · 15 例字体环境与竖排回退核查

以第 313 阶段的 24 个文字邻域差异为起点。macOS 诊断只向固定目录末尾添加本机可用的 Arial、Verdana、Georgia、Times New Roman、Courier New、Arial Unicode 等字面，核对每段 OpenType 字形的字体实例和文件序号。两列均为修复后同一输入、同一 Metal 程序和官方 PNG 的均差与超差像素百分比。额外字体只在临时清单中使用，不随项目分发，也不用于通过基线。

| 用例 | 固定字体 | 补字体对照 | 观察 |
| --- | ---: | ---: | --- |
| filters-color-01-b | 4.120 / 9.46 | 2.033 / 5.57 | Amiri → Verdana，仍超比例 |
| filters-composite-02-b | 3.611 / 7.84 | 2.088 / 4.99 | Amiri → Verdana，对照达标 |
| painting-fill-02-t | 3.698 / 9.12 | 1.176 / 3.97 | Amiri → Arial，对照达标 |
| pservers-grad-11-b | 12.789 / 13.60 | 2.866 / 5.98 | Amiri → Arial，仍超比例 |
| pservers-pattern-01-b | 7.480 / 13.22 | 2.346 / 7.07 | Amiri → Arial，仍超比例 |
| text-align-06-b | 3.942 / 7.53 | 4.233 / 7.88 | Amiri → Arial，另有竖排问题 |
| text-fonts-01-t | 4.993 / 10.57 | 4.323 / 9.18 | 通用族和混排回退，新增 Arial、Georgia、Courier New |
| text-fonts-02-t | 6.218 / 10.57 | 1.138 / 3.59 | Noto Serif Regular → Georgia 常规和粗体，对照达标 |
| text-fonts-202-t | 7.264 / 11.80 | 7.264 / 11.80 | 两组均无 ZalamanderCaps，回退 Noto Serif |
| text-intro-01-t | 3.173 / 8.77 | 1.625 / 5.15 | 缺字字面回退到 Georgia 与 Arial Unicode，对照达标 |
| text-intro-04-t | 4.578 / 12.06 | 3.417 / 9.65 | 多语种回退改用 Arial 与 Arial Unicode |
| text-path-01-b | 4.700 / 11.46 | 2.183 / 6.64 | Amiri → Arial 与 Georgia |
| text-spacing-01-b | 9.288 / 19.18 | 4.129 / 9.84 | Amiri → Arial，不能仅据此调整字距 |
| text-text-08-b | 24.438 / 23.63 | 6.969 / 12.16 | Amiri → Verdana，描边与透明度仍待隔离 |
| text-text-11-t | 6.218 / 16.35 | 6.218 / 16.35 | sans-serif 固定映射到 Noto Sans |

补字体使 4 例单独达标、8 例改善但仍超差、1 例变差、2 例选面不变。临时副本分别强制将 text-fonts-202-t 与 text-text-11-t 改用 Georgia、Arial，均差为 7.371、6.916，无法证明替代字体就是官方字面。保留既有回退顺序。

text-align-06-b 的拉丁字形应按显式 0° 直立。保留 Arial 的独立对照中，自动侧转、仅修正方向、再修正缺表字格三者均差依次为 4.377、3.641、4.233。采用独立推进量和基线几何验证。Amiri 与 Arial 均缺 vmtx，24 像素字号原合成推进分别为 42.1875、26.8125，导致 Amiri 的末字越界。统一缺表字格后均为 24，原生竖排字面不改。

正式 W3C Metal 在 macOS 与 iPad 模拟器均出图 272 例，逐项结果一致。194 例匹配，78 例差异，文字邻域仍占 24 例。与第 313 阶段相比，text-align-05-b、text-align-06-b、text-intro-03-b 的均差及超差比例均降低，其余 269 例不变。最后一例仍有显著透明底差异。两端另通过无 vmtx 的合成可变字面测试。参考图、阈值和状态基线不变。

### 第 315 阶段 · 9 例文字定位与字距对照

从第 313 阶段的 24 例中排除第 314 阶段复核的 15 例。macOS 诊断只在临时副本改写待测属性，使用原字体资源和相同 Metal 输出尺寸。独立按字体文件中的 horiz-adv-x、hkern 和 units-per-em 求自然字宽，按锚点减去全宽或半宽。spacing 的每个间隙增加 (目标宽 − 自然宽) / (字形数 − 1)。9 份对照与修复后原始 SVG 的 480 × 360 整图 RGBA 逐字节一致。表中均差和超差比例仍相对于官方 PNG。

| 用例 | 独立对照范围 | 均差 | 超差比例 |
| --- | --- | ---: | ---: |
| pservers-grad-08-b | Blocky 渐变填色和描边两行改用逐字 x 列表 | 2.734 | 6.33% |
| text-align-02-b | 7 和 −70% 改用 dy −7 和 21，续排恢复基线 | 4.568 | 8.85% |
| text-align-03-b | end、middle 改用显式起点，保留中段两端空格 | 3.548 | 5.62% |
| text-align-04-b | 常规与粗体跨段居中改显式起点，tref 展开为原文 | 3.422 | 7.37% |
| text-altglyph-01-b | 三行分别展开为页面坐标路径，字号 60、em 8，普通推进 37.5、SS 推进 45 | 4.558 | 9.74% |
| text-deco-01-b | Normal text 的逐字 x 列表，末行跨段缩进改成单空格 | 2.670 | 6.88% |
| text-path-02-b | 路径起始 dx −240 与 60 改成等值 startOffset | 3.174 | 7.47% |
| text-text-01-b | 宽度 65 的拉长与压缩分别改为逐字 x 或显式横向缩放 | 5.941 | 8.78% |
| text-text-03-b | FreeSerif 常规、斜体、粗体分别按各自字宽显式定位 | 2.984 | 6.95% |

text-altglyph-01-b 原来忽略了替换字形和 SS 连字，且换行引入多余间距。修复后均差由 12.178 降至 4.558，超差比例由 14.22% 降至 9.74%。对照将控制点直接换算到页面坐标。若保留路径缩放和反向换算的描边宽度，有 817 个通道相差 1，其中 357 个为 Alpha。另在临时字体目录补入 Arial 等字面后，均差 3.809、超差比例 8.30%，标题字体只解释部分差异。其余八例在所测定位替换下未复现错误。对照无法排除装饰线、字形光栅化、基线约定或参考图生成环境的影响，不将它们标记为通过。

macOS 和 iPad 模拟器各完成 W3C Metal 272 例，194 匹配、78 差异，两端逐项一致。对第 314 阶段，1 例均差和超差比例同时降低，271 例完全不变。两端另以 100 × 40 合成字体整图核对替换、连字、跨段居中、基线偏移、字距、词距和 textLength。保持正式字体清单、参考 PNG、像素阈值与状态基线不变。

### 第 316 阶段 · W3C 文字邻域之外的 54 例

第 315 阶段 78 例未达标中，24 例超差像素过半位于隐藏文字前后发生变化的区域附近。其余 54 例仍可能含有漏绘、错位的文字或文字裁剪。以下按首要诊断线索互斥归类。先识别具体的引用或条件分支错误，再排查底色、外框，最后按内部误差区域和源图语义分组。只有独立对照能复现的问题才视为已证实缺陷。

| 优先线索 | 数量 | 用例 |
| --- | ---: | --- |
| 定义引用、嵌套视口与条件选择 | 5 | struct-use-10-f、11-f，painting-marker-07-f，struct-image-16-f，struct-cond-03-t |
| 透明画布与不透明底图 | 8 | filters-light-02-f、filters-turb-02-f，struct-image-13-f、14-f、15-f，text-intro-03-b、06-t、07-t |
| 参考外框采样敏感 | 18 | coords-units-03-b，filters-blend-01-b、example-01-b、morph-01-f、overview-01-b，painting-render-01-b、stroke-06-t，paths-data-19-f，pservers-grad-17-b、20-b、pattern-02-f，render-groups-01-b，shapes-polygon-02-t、polyline-02-t、rect-03-t，struct-use-04-b，styling-css-04-f，text-tspan-01-b |
| 滤镜输入、原语运算与空输出 | 5 | filters-composite-03-f、comptran-01-b、displace-01-f、felem-01-b、turb-01-f |
| 系统色、继承、合成及图片色彩 | 5 | color-prop-04-t、05-t，painting-render-02-b，struct-image-03-t、09-t |
| 渐变焦点、边界与外链画刷归属 | 3 | pservers-grad-13-b、21-b，struct-use-05-b |
| 视口、裁剪、描边与叠绘边界 | 6 | coords-viewattr-03-b，masking-path-07-b，painting-marker-03-f、04-f，render-groups-03-t，struct-group-03-t |
| 文字裁剪、双向排版与字体 | 4 | masking-path-04-b，text-intro-02-b、05-t、09-b |

透明底组要求 Alpha 均差大于 128 且白底合成均差小于原来的四分之一。外框敏感性只用于解释差异，按原图像素总数计算最外两圈之外的误差贡献。19 例的内部贡献单独低于两项上限，其中 painting-marker-07-f 仍有明确漏画，优先归入第一组。验收始终计算所有像素。

以 (1,1) 起、尺寸 478 × 358 的单位宽黑框为例，每个像素的面积为与外矩形 [0.5,479.5] × [0.5,359.5] 的交面积减去与内矩形 [1.5,478.5] × [1.5,358.5] 的交面积。直边相邻两列 Alpha 均为 128，内外角分别为 191 与 64。19 例中 17 例的两圈共 3344 个边界像素与独立预乘 RGBA 计算逐字节相同，参考图可见 0 和 255 的硬边。coords-units-03-b 和 pservers-pattern-02-f 的底层分别有白底和图案，不按透明底核算。保留面积覆盖率，不对齐到整数硬边。

第一组可通过纯色矩形、实例选择器与显式视口独立复现。修复作用域、定义根显示、嵌套尺寸与文字能力判断后，两端 80 × 20 合成图的 RGBA 与 Alpha 逐字节符合预期。

| 用例 | 均差变化 | 超差像素比例变化 | 核查结果 |
| --- | ---: | ---: | --- |
| struct-use-10-f | 4.599 → 1.084 | 10.13% → 3.26% | 源父组的子代规则可匹配，实例从宿主继承 |
| struct-use-11-f | 8.717 → 0.715 | 14.80% → 2.07% | 恢复后代、子代、相邻兄弟选择器 |
| painting-marker-07-f | 3.410 → 0.640 | 4.95% → 2.02% | 恢复被引用的隐藏定义，Alpha 均差 9.938 → 2.559 |
| struct-image-16-f | 40.712 → 0.671 | 33.33% → 2.10% | 两层无固有比例的百分比图像填满视口 |
| struct-cond-03-t | 62.598 → 22.695 | 65.35% → 33.76% | 下半区 BasicText 修复。上半区参考图选择 SVGDOM，静态引擎不提供该能力，仍未匹配 |

macOS 与 iPad 模拟器 W3C Metal 均出图 272 例，198 匹配，74 差异。与第 315 阶段逐项相比，5 例均差和超差比例同时下降，267 例记录不变。原 194 例匹配全部保留，只提升四项新增匹配的状态要求。未调整参考 PNG、像素阈值、字体目录及用例筛选。下一步优先核对 struct-use-05-b 跨文档画刷归属与 filters-felem-01-b 空滤镜的显式输出。

### 第 317 阶段 · 跨文档渐变与 SVG 1.1 无效滤镜引用

| W3C 用例 | RGBA 均差 | 超差像素比例 | Alpha 均差 |
| --- | ---: | ---: | ---: |
| struct-use-05-b | 20.713 → 1.628 | 20.60% → 3.38% | 3.326 → 3.326 |
| filters-felem-01-b | 4.533 → 0.830 | 5.65% → 2.70% | 6.520 → 3.286 |

第一例左上矩形继承宿主渐变时误选外部同名定义。第二例的两个空滤镜原先就正确清空输出，右上角缺失的本地滤镜引用却透传红色源图。独立 64 × 32 对照按矩形坐标生成预乘 RGBA，检查硬色标两侧、外部显式画刷、currentColor、备用色，以及透明黑和露出的绿色底图。macOS 与 iPad 模拟器 Metal 均逐字节通过。

两端 W3C 静态集 272 项记录逐项一致，200 匹配，72 差异。相对第 316 阶段仅上表两例改变，均转为匹配。基线只收紧这两项，保留原参考 PNG、像素阈值与筛选规则。

### 第 318 阶段 · 跨文档 use 图案与资源转移

Metal 继续读取共享场景中的图案定义和图像资源，无需按文档切换渲染器。独立对照以 48 × 16 整图检查三段输出。左段继承宿主嵌套图案，每个 8 × 8 图块左上是由宿主目录单像素 PNG 放大的红块，左下为蓝块，右半透明度为零。中段显式引用外部文档的同名绿色图案，右段使用空图案的蓝色备用色。按坐标生成预乘 RGBA，macOS 和 iPad 模拟器逐字节相等。解码额度为一个像素时成功，零像素时返回 limitExceeded。

两端 W3C SVG 1.1 Metal 静态集均出图 272 例，200 匹配、72 差异。两端及第 317 阶段的逐项指标完全相同。新增场景由独立回归覆盖，不调整 W3C 基线、参考图或像素阈值。

### 第 319 阶段 · W3C 色彩差异复核与 currentColor 继承

按第 318 阶段的 72 项差异记录复核，诊断分组为字体排版 22、滤镜 8、透明底与白底合成 8、文字邻域 6、绘制与描边 5、渐变与图案 5、结构与资源 5、几何 4、视口 2、裁剪与蒙版 2、合成 2、样式与颜色 2、环境 1。分组用于定位问题，不改变整图验收规则。

- color-prop-05-t 的 150 × 150 矩形仅在父组声明 fill="currentColor"。父组为 lime，子图元将 color 改为 red。修复前 [120,270) × [60,210) 的 22,500 个像素均为红色，官方要求与参考 PNG 均为绿色。
- styling-css-04-f 的六列应依次为蓝、绿、橙、金、紫、银。复查已有像素记录，18 个方块各取内部 64 × 64，绘制与参考的 73,728 个像素均符合显式 RGBA，未发现选择器造成的填色错误，仍保留整图差异。
- color-prop-04-t 允许平台系统色与参考不同，尚需单独检查系统色支持及可读性。未从 PNG 反推调色板。

另构造 64 × 16 透明画布，在四个 16 像素宽的分区各绘制 12 × 12 矩形，分别检查继承的绿色、显式重设的红色、use 实例继承的绿色和 URL 备用蓝色。macOS 与 iPad 模拟器 Metal 的全部 4096 个 RGBA 字节与独立计算一致。

两端 W3C 静态集各 272 项出图，201 匹配，71 差异。color-prop-05-t 的 RGBA 均差 17.268514 → 0.666952，超差比例 15.1314% → 2.1105%，Alpha 均差保持 2.667807。其余 271 项记录与第 318 阶段相同，基线仅将该用例提升为必须匹配，参考图与阈值保持不变。

### 第 320 阶段 · W3C 系统色与可读性

第 319 阶段保留的 71 项差异按诊断分组为字体排版 22、滤镜 8、透明底 8、文字邻域 6、绘制与描边 5、渐变与图案 5、结构与资源 5、几何 4、视口 2、裁剪与蒙版 2、合成 2、环境 1、样式与颜色 1。按白底合成均差检查，color-prop-04-t 排在首位。旧输出在 [10,470) × [10,310) 的 138,000 个像素均为不透明黑色。系统色被当成无效画刷丢弃，导致文字和背景不可区分。

静态 SVG 选用确定的浅色调色板，不从 W3C 图像取色。独立测试在 48 × 16 画布上绘制四个 12 × 12 底色块和对应的 8 × 4 前景条，底部四行透明。按整数几何计算预乘 RGBA，排除字形栅格化干扰。另以相对亮度检查九组文字与背景的对比度，最低 7.91∶1。该用例把 HighlightText 放在 ThreeDFace 上，使用深蓝前景时为 9.55∶1。

macOS 与 iPad 模拟器 Metal 独立色块对照的 3072 个字节全部一致。W3C 两端均为 272 项出图、201 匹配、71 差异。相对第 319 阶段，color-prop-04-t 的 RGBA 均差 73.043617 → 39.180531，超差比例 81.27% → 55.45%，Alpha 均差保持 2.836869。官方允许系统颜色因环境而异，固定 PNG 仍按原阈值计入差异。其余 271 项记录不变。未改动参考图、阈值或基线。

### 第 321 阶段 · 灰度 PNG 的 gAMA 校正

复核 71 项差异时，struct-image-03-t 的五条灰阶带在同一横坐标处呈现不同明度。输入分别以 0.30、0.45、0.56、1.0 和 2.0 编码，旧解码路径只处理 iCCP。GraphicsCore 在预乘前将独立灰度指数转换到 sRGB。首轮纯幂转换使 struct-image-10-t 的均差从 0.667 升至 0.743，采用 45455 的 sRGB 兼容策略后该项全部指标恢复。参考图始终由独立的 ImageIO 路径解码。

独立 4 × 3 对照按三个编码指数计算灰度，覆盖不透明、半透明、暗部及透明像素。macOS 和 iPad 模拟器 Metal 各 48 个 RGBA 字节与预期一致。两端 W3C 272 项结果相同，202 匹配、70 差异。与第 320 阶段相比，struct-image-03-t 的均差 16.405770 → 1.515735，超差比例 28.1082% → 2.4022%，Alpha 均差保持 3.057037。struct-image-13-f、14-f、15-f 的均差与超差比例均下降，仍存在透明底差异。其余 268 项记录相同。只将 struct-image-03-t 提升为必须匹配，参考图与阈值不变。

### 第 322 阶段 · 彩色 PNG 的 gAMA 与色彩配置优先级

第 321 阶段仅处理灰度。独立 RGB8 样本的线性 (128, 64, 1) 曾原样进入纹理，正确的 sRGB 为 (188, 137, 13)。GraphicsCore 现在在预乘前转换真彩色和索引色，按声明处理原色与白点，并在读取完色彩块后选择单一转换路径。macOS 和 iPad 模拟器的 Metal 输出与独立计算的 15 个像素、60 个 RGBA 字节完全一致，含 tRNS、暗部、半透明和透明像素。

两端 W3C 272 项逐项指标相同。第 321 阶段的 202 项匹配均保留，struct-image-09-t 均差 4.502106 → 0.929580，render-groups-03-t 均差 3.864734 → 2.950994，两项提升为必须匹配。现为 204 匹配、68 差异。filters-displace-01-f 的均差 20.338838 → 6.466743，Alpha 均差 13.917610 → 4.399670，仍有差异。

256 项记录不变，13 项均差下降。使用 gAMA 45000 的 filters-blend-01-b、filters-conv-01-f、masking-path-04-b 均差分别升高 0.095755、0.004365、0.428238，超差像素分别增加 0、30、8 个。独立 0.45 指数样本通过，保留声明的幂次转换。render-groups-01-b 的 sign.png 声明非 sRGB 原色，转换后均差 3.465346 → 3.022927，超差像素增加 3 个。上述变化未改变匹配状态，无 Alpha 均差升高。未修改参考图或像素阈值。

### 第 323 阶段 · 彩色 PNG 对照与负权重卷积精度

以第 322 阶段为基线，复核均差增加的 3 项和额外增加超差像素的 1 项。独立预转换 PNG 的整图对照见 SVG 设计文档。校正后的原图与预转换输入经同一渲染器得到相同结果，但共同的卷积误差仍须用独立算法检测。

filters-conv-01-f 含 6 个 50 × 63 图框。用双精度从源 PNG 按 gAMA 还原颜色，舍入到 sRGB8 再解码到线性 RGB，按反向核计算每个图框无需边界延拓的 48 × 61 个内部像素。半精度转换表面使锐化、浮雕核分别有 15 和 1 个颜色通道偏差超过 1 级，最大偏差分别为 5 和 2。两个核的正负项相消时，接近黑色的结果对输入舍入尤为敏感。

RasterPlan 对需要颜色空间转换且含负权重的卷积使用 RGBA32Float 转换表面。普通输出下该临时表面由每像素 8 字节增至 16 字节，沿用现有纹理预算。正权重平滑核、无转换路径与宽色域原有精度不变。修复后锐化和浮雕内部像素的 RGBA 均逐字节一致，零和核保持全透明，三个平滑核各通道偏差至多 1 级。回归测试另用 3 × 3 合成图验证重复边界和中心相消，并用含半透明像素的异原色 PNG 验证转换与预乘顺序。

macOS 与 iPad 模拟器各通过 7 项专项测试，W3C Metal 272 项记录两端相同，204 匹配、68 差异。相对第 322 阶段，270 项完全不变，filters-conv-01-f 固定图均差 1.970543 → 1.970657，filters-conv-02-f 为 1.213336 → 1.213076。两项仍匹配，全部用例超差比例与 Alpha 均差不变。保留独立卷积验证更准确的结果，未更改基线、参考图或阈值。

### 第 325 阶段 · 圆周焦点的 Metal 求根

SVG 1.1 将圆外点焦点投影到圆周后，渐变方程的二次项应为零。以圆心 (16, 16)、半径 10、焦点方向 (1, 3) 为例，按单精度重建焦点再相减归一化，二次项可变为 1.19209 × 10⁻⁷。像素中心 (16.5, 16.5) 的两个计算根约为 0.46891 和 15716134，取较大根会错误采到末色。

编码器在双精度归一化偏移转为 Float 之前识别点焦点相切，单位长度容许 8 个 Double 舍入单位。通过保留的负内半径编码传递相切状态，归一化后为 −1。着色器还原零内半径并直接使用一次方程。正焦半径和一般双圆仍走原求根逻辑。

独立对照用圆周焦点 F、终圆心 C 和像素中心 P，按 |P−F|² / (2 × (P−F)·(C−F)) 求渐变进度。红色由不透明衰减到透明，在背向半平面及圆外预期为透明。四组方向逐通道检查 32 × 32 像素的预乘 RGBA，另核对 16 × 16 局部重放与整图裁切逐字节相同。

macOS 与 iPad 模拟器各通过 3 项渐变专项测试，包含异心收缩双圆。W3C Metal 两端 272 项记录一致，205 匹配、67 差异。相对第 324 阶段，271 项完全不变，pservers-grad-13-b 均差从 10.608426 降至 5.707925，超差占比从 20.9821% 降至 15.2633%，Alpha 均差从 5.991111 微升至 5.992118，仍列差异。无版本的 pservers-grad-21-b 保持原行为，仅在另建的显式 1.1 对照中均差从 2.744941 降至 1.548206、超差占比从 7.9080% 降至 3.8015%，未计入正式匹配。参考图、基线和阈值均沿用上阶段。

### 第 326 阶段 · 位移图的中间表面精度

复查上阶段 67 项差异，按验收脚本分类为文字 22、滤镜 8、底色 8、标签区域 6、画刷服务 5、绘制与描边 4、几何 4、结构资源 3、视口 2、裁剪蒙版 2、环境及合成和样式颜色各 1。选取 filters-displace-01-f 的 scale=64 核查坐标误差。位移量为 scale × (通道值 − 0.5)，所以 0.5 在八位表面写为 128/255 后，会在两轴各引入 32/255 像素的偏移。双线性采样时，原本完全覆盖的矩形角点仅剩 (223/255)² 覆盖率。

在 RasterPlan 中从位移原语的 map 索引反向标记浮点需求。沿用命名引用、偏移和矩阵的依赖追踪，补充通道传递的前驱，以及填色和通道传递的浮点输出。精度由现有离屏表面预算计费，保持原工作色彩空间和源图采样规则。仅作为位置采样源的图像不因该位移原语额外提精度。

独立整图对照在 44 × 40 画布放置 16 × 8 红色矩形。半透明填色的 Alpha 和矩阵生成的中性 R/G 均应保持原位。通道传递将 Alpha 减半到 0.25 后，scale=−16 应使图形向左上各移 4 像素。修复前，首例右下角预乘红与 Alpha 均为 195，第三例左上角均为 247，理论值均为 255。检查位图接口和 Metal 纹理的每个通道，并逐字节核对两个局部重放区域。

macOS 和 iPad 模拟器各通过 7 项专项测试。W3C Metal 两端 272 项逐项一致，205 匹配、67 差异。相对第 325 阶段，271 项记录完全不变。仅以原图或其 Alpha 作为位移图的 filters-displace-02-f 均差从 1.963934 降至 1.963850，Alpha 均差从 5.502367 升至 5.502708，超差占比保持 4.4306%，仍匹配。参考图、阈值和基线未调整。

filters-displace-01-f 的外部位图在进入滤镜前已转换为八位 sRGB，均差仍为 6.466743。独立计算两张 gAMA=1.0 位移图从线性样本转八位 sRGB 再转回线性时的坐标误差，rotate20 和 sphere 的单通道平均绝对偏移分别约 0.091 和 0.089 像素。即使直接使用原始线性值，以 2 × 2 均值缩小棋盘源图并双线性采样，球面区域与固定图仍有差异。该估算不能将整例误差归因于中间表面精度。

### 第 327 阶段 · 外部线性 PNG 位移图

第 326 阶段的浮点滤镜表面无法还原已在解码或上传时丢失的坐标。SVG feImage 保留无冲突色彩配置的线性 RGB(A)8 原始样本后，RasterPlan 在精度敏感的线性图片输入上区分存储格式和工作色彩空间。普通 sRGB 请求用 RGBA32Float 上传未量化的 sRGB 预乘值，继续按原工作空间采样。位移原语按需解预乘并转回线性通道。宽色域请求保持线性工作空间。上传暂存和纹理按实际浮点格式计费。

独立测试用两张外部 1 × 1 PNG，R=128、G=153，分别不透明和 Alpha=93。scale=64 时，矩形的左移量为 32/255 像素，上移量为 6.4 像素。逐像素计算移动后矩形和单位像素的交面积，核对预乘 RGBA。修复前两例最大通道误差分别为 46 和 132。修复后均通过原有 1 级通道误差检查，两块局部重放各与整图裁切逐字节一致。

macOS 和 iPad 模拟器各通过 12 项专项测试，W3C Metal 两端 272 项逐项一致。filters-displace-01-f 的均差从 6.466743 降至 6.366030，超差占比从 10.1100% 降至 9.6487%，Alpha 均差从 4.399670 降至 4.381204，仍未匹配。其余 271 项记录不变，总计 205 匹配、67 差异。保留原参考图、阈值和基线。

### 第 328 阶段 · 棋盘缩小与位移插值

filters-displace-01-f 将 256 × 256 棋盘缩至 128 × 128。16 像素方格与 2 × 2 采样区域完全对齐，缩小后每格宽 8 像素。用方格奇偶性构造源图，按线性 PNG 的原始 R、G 通道分别计算 64 × (通道值 / 255 − 0.5) 的位移，在像素中心用双精度双线性插值，越界取透明黑。两端 Metal 的原图前 97 行、旋转图避开蓝色方框的 12,036 个像素及球面图全部 16,384 个像素，预乘 RGBA 最大误差均为 0。整张参考图比较仍包含方框和文字。

球面图左上角 R、G 均为 128，两个方向均向内采样 32/255 像素，四个采样点均为不透明白色。官方 PNG 该点 Alpha 为 35，Metal 与独立计算均为 255。诊断中将两轴各减半像素能降低两块区域的参考均差，但仍不能复现参考图。保留像素中心约定，不据此推断参考图生成算法。

另用 48 × 48 的不透明红与透明棋盘，每格宽 3 像素，缩小一半后部分纹素覆盖率为 1/2。先量化到八位会使首像素的红色和 Alpha 从 194 变成 195，576 个像素中有 48 个偏差。RasterPlan 将位移源与坐标图都标记为精度敏感输入，沿用浮点表面与预算计费，保留分数覆盖率至四点插值。修复后独立面积与插值对照逐字节一致，局部重放与整图裁切一致。

macOS 和 iPad 模拟器各通过 13 项专项测试。W3C Metal 两端 272 项记录与第 327 阶段逐项一致，205 匹配、67 差异。filters-displace-01-f 仍为差异，均差 6.366030，超差占比 9.6487%，Alpha 均差 4.381204。未调整参考图、阈值或基线。

### 第 329 阶段 · 渐变输入的分量传递精度

复核第 328 阶段 67 个差异项的逐例报告。诊断分组包括文字 22、滤镜 8、底色 8、标签区域 6、画刷服务和绘制描边各 5、几何 4、结构资源 3、视口和裁剪蒙版各 2、环境与合成及样式颜色各 1。选择 filters-comptran-01-b 验证同一渐变经四种分量传递后的结果，避免把字体和标签差异当成滤镜错误。

按内嵌视口原点 (15, 5) 和缩放 5/7 将像素中心反投影到用户空间。将 x 从 [10, 590] 归一化，在 sRGB 中按 0、0.33、0.67、1 四个色标插值，转线性光计算恒等、查表、线性和 Gamma 函数，再转回 sRGB。独立检查四条色带的 45,843 个完整像素，整图验收仍包含边缘与文字。

查表与 Gamma 代表两种对量化敏感的运算。RasterPlan 对查表、离散分档、Gamma 和斜率绝对值大于 1 的线性转换保留浮点输入，沿用现有预算和反向依赖传播。只提高表面精度仍会让两色渐变在 512 点色带最近邻查找时选错档位。精度敏感的窄色域输入改用已有分段色标插值，普通渐变和宽色域路径保持原策略。384 × 12 独立渐变测试的 RGBA 峰值误差从 [128, 2, 3, 0] 降至全零。

固定 PNG 与解析结果存在差异。查表色带 x=136 的绿色线性值约 0.667495，高于 2/3，查表应得 0。若先舍入为 213/255，再转线性光则得到约 0.665387，查表并编码后约为 12。参考图该列为 42，提前舍入使差值偶然落入 32 以内。独立复算 y=84 至 111 的 28 个像素可解释超差数增加，保留原判定。

直通 RGB 恒定且仅透明度变化时，预乘颜色与 Alpha 都是线性函数。此时直接插值工作空间的端点，避免中间八位色标改变 Alpha 分档。独立红色透明度渐变的错误像素由 12 降至 0，两项渐变的局部重放均与整图裁切逐字节一致。

macOS 和 iPad 模拟器各通过 18 项专项测试。四条色带修复前中心行通道峰值误差依次为 1、26、1、2，修复后全部完整像素峰值依次为 1、1、1、0。W3C Metal 两端 272 项记录一致，205 匹配、67 差异，既有匹配全部保留。与第 328 阶段相比 271 项记录不变，filters-comptran-01-b 仍为差异，固定 PNG 均差从 3.715395 升至 3.715690，超差占比从 9.1470% 升至 9.1632%，Alpha 均差仍为 12.492731。本阶段未改变参考图、阈值或基线。

### 第 330 阶段 · 颜色矩阵输入与色相旋转精度

复查第 329 阶段 67 个差异项，8 个滤镜分组用例中选取 filters-color-01-b。该用例的渐变从用户坐标 20 延伸至 760，矩形右边到 780。按内嵌视口居中映射后的原点 (8, 5) 和比例 0.58 反推像素中心，渐变末端按最后一个色标延展。独立用双精度计算 sRGB 色标插值、线性光矩阵、输出编码与 Alpha 预乘。按实际 saturate 参数 0.25 计算，图中文字写的是 0.4。未过滤、灰度、饱和度、90° 色相旋转及亮度转 Alpha 五条色带各检查 440 × 22 个完整像素，原整图比较保留文字和边缘。

色相旋转蓝通道等于 −0.574R + 1.43G + 0.144B，正负分量相消后，提前量化的影响在暗部明显。独立模拟八位输入可复现 x 为 77、277、279、280、356 的五列偏差，共 110 个通道值误差超过 1。以 (77, 201) 为例，渐变编码值约为 (144.555, 83.394, 144.555)，提前舍入后蓝通道输出为 6，保留精度计算应为 13，固定 PNG 为 0。固定图与数学结果的差异仍按原标准记录。

RasterPlan 对每行四个通道系数取绝对值之和，忽略不影响输入误差放大倍率的常数列。任一行大于 1 时向上游请求浮点输入，沿用现有分段色标、命名结果依赖和表面预算。其余矩阵仍传递下游精度请求。工作色彩空间和最终八位输出格式保持不变。

两端色相旋转的 RGBA 峰值误差从 [0, 1, 7, 0] 降至全零，全部 48,400 个完整像素的通道误差均不超过 1。另用 384 × 12 的黑白渐变和含正负增益、偏置及 Alpha 转换的矩阵逐像素核对预乘结果，峰值误差从 [11, 4, 4, 5] 降至全零，局部重放与整图裁切逐字节一致。

macOS 和 iPad 模拟器各通过 21 项专项测试，W3C Metal 两端 272 项记录逐项一致，205 匹配、67 差异。与第 329 阶段相比，271 项记录不变。filters-color-01-b 对固定 PNG 的均差从 4.120190 升至 4.120524，超差占比仍为 9.4554%，Alpha 均差仍为 15.279711。未调整参考图、阈值或基线。

### 第 331 阶段 · 双输入算术合成与中间结果精度

第 330 阶段的 67 个差异中有 4 个 SVG 含 feComposite。优先复核 filters-composite-03-f 的四个算术合成色块。排除每个色块周围的参考描边后，独立检查四个 98 × 98 区域，共 38,416 个像素。两个红色输入相减露出绿色底图，同一绿色输入的权重相减保留一半，混合项的暗色通道截断为零且 Alpha 为 0.6，最后一组的绿色和蓝色达到饱和。预乘 RGBA 与理论值最多相差半个八位单位。固定 PNG 的四块内部均为不透明色，输出在白底合成后最多相差 1 级。白底只用于诊断，整图验收仍核对原始透明度和全部边缘。

独立构造透明红到不透明红的 384 × 12 渐变。取像素中心 t，与 Alpha 为 0.5 的红色按 2ab + a − 2b 合成，得到截断后的 2t − 1。对命名结果再乘 3 并减 0.5，逐级截断到单位区间。交换输入并对调两个一次项的系数，结果应不变。两种顺序在修复前的预乘红色和 Alpha 最大误差均为 2。

对 k1ab + k2a + k3b + k4，两个偏导分别是 k1b + k2、k1a + k3。在归一化通道的两个端点分别取绝对值上界，两者之和超过 1 或下游请求高精度时，RasterPlan 对有贡献的输入保留浮点精度，并让上游算术合成按需输出浮点表面。常数项不引入输入误差。沿用单输入衰减和现有表面预算。只有等比缩放预乘颜色与透明度的特例可省略颜色转换，另用两级线性 RGB 增益和偏置核对这一限制。

macOS 和 iPad 模拟器各通过 30 项专项测试。两种输入顺序的 RGBA 峰值误差均降至 0，局部重放与整图裁切逐字节一致。W3C Metal 两端 272 项结果逐项一致，205 匹配、67 差异。filters-composite-02-b 的均差从 3.610842 降至 3.610810，超差像素从 13,552 降至 13,545，Alpha 均差从 12.041638 降至 12.041632。包括 filters-composite-03-f 在内的其余 271 项记录不变。本阶段未修改参考图、阈值或基线。

### 第 332 阶段 · 混合滤镜双输入的精度传播

复核第 331 阶段 67 个差异项，直接使用 feBlend 的 filters-blend-01-b 在三倍缩放后，背景位图止于 x=420，矩形止于 x=450。对七条色带右端各 30 × 30 像素独立计算预乘 RGBA。普通、正片叠底、滤色、变暗和变亮各用不透明蓝与半透明绿在线性光空间混合，再应用元素透明度 0.5。组内两条正片叠底色带先应用前景透明度 0.5，混合后 Alpha 为 0.75，直通线性 RGB 分别为 (0, 1/3, 1/3) 和 (1/3, 1, 0)。转回 sRGB 并预乘后，6,300 个像素的最大通道误差为 1。此结论只覆盖无背景位图的区域，整图验收继续包含位图和标签。

独立构造 384 × 12 的透明红到不透明红渐变，与半透明品红混合。以 t 表示像素中心的渐变透明度，红色与 Alpha 均为 (1+t)/2，蓝色在正片叠底时为 (1−t)/2，在滤色时为 1/2。将命名结果送入算术合成，各通道乘 4 再减 1.75 并截断。交换两个输入复核两种模式。修复前四组测试均失败，正片叠底和滤色的 RGBA 最大误差分别为 [2, 0, 4, 2] 和 [2, 0, 2, 2]。

RasterPlan 原本可为混合结果分配浮点表面，但普通混合的两个输入仍会提前量化。现在按下游精度请求反向标记当前输入和保存的输入，沿命名引用继续传播。投影仍始终保留两个输入的精度。无下游精度请求的普通混合保留原有表面策略。

修复后正片叠底、滤色及其交换输入的四组独立对照均为 RGBA 零误差，局部重放与整图裁切逐字节一致。macOS 与 iPad 模拟器各通过 39 项专项测试。W3C Metal 两端 272 项记录均与第 331 阶段相同，205 匹配、67 差异。filters-blend-01-b 仍为差异，此例未串联放大误差的算术原语。本阶段未修改参考图、阈值或基线。

### 第 333 阶段 · Porter-Duff 合成的双输入和中间表面精度

复核第 332 阶段 67 项差异中的 4 个 feComposite 用例，选取 filters-composite-02-b 的 over、in、out、atop、xor 两行共十个方块。变换后左上角为 (26 + 72列, 102 + 80行)，每块 60 × 60。以块内零起始像素 (x, y) 计算品红和青色三角形的覆盖率，分别将 59.5 − x − y 和 x − y + 0.5 截断至 [0, 1]，再乘行透明度 1 或 0.5。用各自独占及重叠面积计算线性光颜色，转回 sRGB 并预乘。两条斜线穿过的 1,200 个像素和其余 34,800 个像素分别检查，最大通道偏差均为 1。

固定 PNG 的对角线与面积抗锯齿不同。将两个三角形的边界像素均视为完全覆盖，可在上述十块内复现固定 PNG 的预乘 RGBA，最大误差不到 1 个八位单位。此诊断不推断参考图的具体绘制器，不改变当前抗锯齿算法。含文字、算术列及边界的完整官方 PNG 仍按原规则验收。

独立测试以 384 × 12 的红色透明度渐变和半透明蓝色分别作为前景与背景，交换输入，再把每种合成的命名结果送入算术原语，各通道乘 4 减 0.25 后截断。修复前十种组合均有最大 3 级偏差。RasterPlan 在下游需要高精度时为五种合成保留浮点输出，并反向标记两个输入。即使 in 和 out 的颜色只来自前景，背景的 Alpha 仍参与计算。算术分支保留系数判定，浮点表面使用已有预算，工作色彩空间和最终输出格式不变。

修复后两端十种组合的预乘 RGBA 峰值误差均为 0，局部重放与整图裁切逐字节一致。macOS 与 iPad 模拟器各通过 40 项专项测试。W3C Metal 两端 272 项记录与第 332 阶段逐项一致，205 匹配、67 差异。filters-composite-02-b 仍为差异，其五种非算术合成直接输出，没有串联后续增益。本阶段未修改参考图、阈值或基线。

### 第 334 阶段 · 位移结果作为坐标和算术输入时的精度

第 333 阶段 67 项差异中，按现有分类有 22 项字体排版、8 项滤镜、8 项背景合成、6 项标签区域及 23 项其他。检查源文件后，只有 filters-displace-01-f 使用 feDisplacementMap，两次位移都直接输出。该用例继续用棋盘几何和线性 PNG 通道验证双线性采样。另用串联滤镜检查命名结果的复用。

以 [20, 44) × [16, 40) 的不透明红色矩形为源，整数对齐的矩形经双线性采样后的覆盖率等于平移后的单位像素与矩形的相交面积。用纯红控制图将采样坐标移动 (+0.5, −0.5)，再用所得 Alpha 同时控制两个轴，位移量为 ±64 × (Alpha − 0.5)。若中间结果落入八位表面，0.5 变成 128/255，两个轴各偏移约 0.125 像素。另以 (+0.375, −0.375) 采样，再对预乘通道乘 8 减 2.75 并截断。修复前正向、反向及算术三组的红色与 Alpha 峰值偏差分别为 32、60、3。

RasterPlan 已为位移源图和控制图保留精度。位移步骤现在也按下游需求选择浮点输出，沿用现有表面预算。直接输出不增加中间表面，也不改变色彩空间。

macOS 与 iPad 模拟器各通过 41 项专项测试。三组 64 × 56 整图的 RGBA 峰值误差均为 0，局部重放与整图裁切逐字节一致。filters-displace-01-f 的旋转区 12,036 个未遮挡像素和球面区 16,384 个像素独立对照峰值误差均为 0，整张官方 PNG 仍有差异。两端 W3C Metal 272 项记录与第 333 阶段逐项相同，205 匹配、67 差异，均差、超差像素比例和 Alpha 均差均未升高。本阶段未改动参考图、像素阈值或基线。

### 第 335 阶段 · 腐蚀与膨胀的中间表面精度

第 334 阶段的 67 项差异中只有 filters-morph-01-f 使用 feMorphology。对四个图形分别检查局部坐标 x ∈ [52, 64)、y ∈ [24, 42) 的水平带，避开其他描边和标题。白色矩形顶边在 y = 25 − 6 + 13.539，蓝色描边宽 7.1711，外缘和内缘分别在 28.95345 和 36.12455。由透明到蓝色再到白色，各预乘通道单调递增，腐蚀取窗口上端，膨胀取下端。以像素面积计算外缘覆盖率 A 和白色部分 W，预乘红绿为 102 × (A − W) + 255 × W，蓝色和 Alpha 均为 255 × A。

串联测试用纯红矩形和位移滤镜生成分数覆盖率。采样偏移量 0.3751220703125 位于两个相邻半精度值的中点。独立对照用双精度计算单位像素与矩形相交面积，直接遍历 5 × 3 窗口取极值，再将预乘通道乘 64 减 23.75 并截断。sRGB 和 linearRGB 下两种运算修复前的红色和 Alpha 峰值误差均为 22 级。

极值运算可以原样传递任一输入通道。RasterPlan 将下游精度请求反向传给输入，并在颜色转换、第一轴和第二轴保留所需的浮点精度。没有下游高精度请求时沿用原表面格式，继续执行现有表面预算与采样工作量限制。

两端各通过 46 项专项测试。四组串联整图的预乘 RGBA 峰值误差均为 0，局部重放与整图裁切逐字节一致。官方用例检查的 864 个像素均与独立几何相符。固定 PNG 在每组外缘的 12 个像素上 Alpha 为 32，几何值为 12，预乘 RGBA 峰值差为 [8, 8, 20, 20]。该结论仅覆盖所测水平带，不归因整图其他区域。官方用例中四个形态学滤镜均直接输出，没有后续增益。macOS 和 iPad 模拟器 W3C Metal 各 205 匹配、67 差异，272 项记录与第 334 阶段相同，参考图、像素阈值和基线均未因本阶段修改。

### 第 336 阶段 · 噪声滤镜的像素对照与串联精度

第 335 阶段 67 项差异中，filters-turb-01-f 归为滤镜差异，filters-turb-02-f 归为透明画布与不透明底图差异。两项均直接输出 feTurbulence。测试使用独立的双精度标量实现，以 Schrage 递推生成随机序列，按每个晶格角点的权重累加梯度点积。普通噪声逐层取绝对值，分形噪声保留符号并在累加后映射至 [0, 1]。在像素中心采样，按原语色彩空间处理颜色并预乘 Alpha，不调用生产代码中的噪声表或 GPU 采样函数。

filters-turb-02-f 的 11 个 50 × 50 色块按种子向零截断及归一化分成 7、2、2 个，分别对应 1、2、3。组内要求逐字节相同。官方 PNG 的这些像素均不透明。对 27,500 个像素的 RGB 三个通道，双精度预乘结果直接与 PNG 比较均差为 232.6868，合成至白底后为 1.1243，最大差仍为 17。底色解释了大部分差异，白底对照仅用于诊断。

串联测试用种子 −1.5、频率 1/64 的噪声生成命名结果，再在 sRGB 空间用 feComposite 将预乘通道放大 8 倍并截断。修复前，linearRGB 与 sRGB 两种噪声输入的四通道峰值偏差均为 4 级。RasterPlan 现在按下游精度请求为噪声结果分配浮点表面，使用已有表面预算。噪声不读取上游图像，无需向前传递请求，直接输出的格式保持不变。

macOS 与 iPad 模拟器各通过 49 项专项测试。两组串联整图的 RGBA 峰值误差均降至 0，局部重放与整图裁切逐字节相同。filters-turb-01-f 的六个 100 × 75 区域覆盖 1、2、4、8 层及两种噪声，45,000 个像素相对双精度计算最大偏差为 1 级。filters-turb-02-f 三组种子均通过组内一致性检查，27,500 个像素的 RGBA 峰值偏差为 0。两端 W3C Metal 结果均为 205 匹配、67 差异，272 条记录与第 335 阶段逐项相同。未调整参考图、像素阈值或基线。

### 第 337 阶段 · 漫反射与镜面反射的串联精度

第 336 阶段 67 项差异中只有 filters-light-02-f 实际使用光照原语。filters-example-01-b 的说明提到镜面反射，实际滤镜只有模糊、偏移及合成。filters-light-02-f 的四个半径 40 的圆分别接受方位角 0°、90°、180°、270°，仰角 30° 的远光源。以光源在平面上的方向为局部横轴，在避开箭头的 320 个点上检查向光侧、背光侧、平坦区和滤镜外部。对每个高度样本沿纵轴使用 256 个中点，横向求圆与单位像素相交的长度。覆盖率乘 5 得高度，按 Sobel 差分计算法线，与半程向量 (1/2, 0, √3/2) 点乘，非负部分取十次方再乘 100 并截断。白光的预乘 RGB 和 Alpha 都等于所得强度。

独立串联测试用整数对齐的矩形和 (+0.375, −0.375) 采样偏移建立高度场。用相交面积直接求高度，漫反射和镜面反射分别使用 30° 和 60° 的方向计算强度，光照常数为 0.25，镜面指数为 4。再用算术合成对预乘通道乘 4 减 0.25 并截断。修复前漫反射和镜面反射的 RGBA 峰值偏差分别为 [2, 2, 2, 0] 和 [2, 2, 2, 2]。仅将输入高度场量化到八位再按双精度计算，也会使两种输出分别有 3 和 21 个像素发生变化。

RasterPlan 将下游高精度需求传到光照输入，并按同一需求保存浮点光照结果，沿用表面预算。直接输出的光照滤镜保留原有格式与法线尺度。

macOS 与 iPad 模拟器各通过 58 项专项测试。两种串联光照的 RGBA 峰值偏差均为 0，局部重放与整图裁切逐字节一致。官方用例 320 个采样点与独立计算完全一致。整图均差 199.0459，合成白底后为 0.2516。底色以外仍有差异，例如向光侧距圆心轴向 39.5 和 40.5、横向偏离 3.5 至 6.5 的采样点，几何计算和 Metal 均为饱和白色，固定 PNG 为 220 至 228 级灰。该结论仅覆盖采样点，不推断参考图的生成算法。两端 W3C Metal 均为 205 匹配、67 差异，272 项记录与第 336 阶段完全一致。未调整参考图、像素阈值或基线。

### 第 338 阶段 · 嵌套视口的虚线长度与偏移

第 337 阶段 67 项差异中有 4 项归为描边。选取 painting-stroke-06-t 的实线、全零序列、奇数序列重复及半周期偏移作独立对照。变换后横向范围为 [36, 360)，缩放 1.8 使所有端点落在十分之一像素网格上。以十分之一像素为单位，奇数序列展开为 90、36、90、90、36、90，周期 432。最后两行的周期为 72，蓝色错开 36。直接计数每像素中覆盖的区间，黑色和蓝色叠绘时按源覆盖合成。固定 PNG 在 y = 108 的蓝色叠绘行与面积计算有 63 个像素不同，蓝色与 Alpha 峰值偏差分别为 140 和 192 级。

官方用例只含无单位数值。另用 200 × 100 文档中的 50 × 50 局部 viewBox 核查虚线长度。原实现将局部尺寸同时用于视口单位和百分比，且未传递书写轴。修复前物理轴、竖排逻辑轴、混合字体表达式、最小及最大视口单位四组分别有 200、160、188、176 个像素与显式区间不同，纯百分比控制组为 0。现在图形和文字共用场景解析器，分别提供初始视口、当前书写轴、局部归一化对角线和声明处字体度量。描边展开与 Metal 光栅化算法不变。

macOS 上 SVG 包 222 项测试通过。首次运行 MVG 整包构建时，并行修改中的 PDFProgramTests 仍引用已移除的 PDFDrawingBackend。双端改用独立构建目录排除 PDF 目标，沿用相同的 MVG 与 SVG 渲染源码、测试和 W3C 脚本。macOS 与 iPad 模拟器各通过 63 项专项测试。五组显式区间的整图 RGBA 不符像素均为 0，局部重放与整图裁切逐字节一致。官方用例 [36, 360) × [27, 171) 的 46,656 个像素与独立覆盖率计算完全一致，仍保留相对官方 PNG 的差异。两端 W3C Metal 均为 205 匹配、67 差异，272 条记录与第 337 阶段逐项一致。本阶段未修改参考图、阈值或基线。

### 第 339 阶段 · 嵌套视口的描边宽度与轴对齐线段覆盖率

第 338 阶段的 67 项差异中有 4 项归为几何。选取 paths-data-19-f 的六组绝对及相对 H、V、L 重复坐标，逐组检查 40 × 6 个像素。宽 3 的线段中心落在整数坐标，两侧各覆盖半个像素。黑线覆盖同宽红线后，边缘预乘红色为 1/4，Alpha 为 3/4，对应 RGBA (64, 0, 0, 191)。中间两行或列为不透明黑色，外侧为空。固定 PNG 在相对行或列 −2 的 240 个像素均为透明，在 +1 有 234 个不透明黑色像素。这里只能确认该区域的覆盖分布差异，不据此判定整图或更改线段位置。

另用 200 × 100 文档和 50 × 50 局部 viewBox 构造五条红线。2vw、竖排 4vi、父级字号 12 下的 calc(0.25em + 0.5vw)、4vh 和 8% 均应得到 4 个局部单位，即 8 个设备像素。原实现把局部视口当成 CSS 初始视口，且未传递逻辑轴和声明处字体，五行分别有 600、400、200、400、0 个像素不符。图形与文字现在共用虚线的长度解析逻辑，图案、标记和描边参考盒使用相同的线宽规则。此复现独立于官方用例，未修改 Metal 覆盖率算法。

macOS 的 SVG 包通过 223 项测试，W3C 验收脚本通过 5 项测试。沿用第 338 阶段排除 PDF 目标的独立构建目录，macOS 与 iPad 模拟器各通过 64 项 Metal 专项测试。六组官方线段的 1,440 个像素 RGBA 峰值偏差为 0。五条独立线段的 20,000 个像素全部匹配，局部重放与整图裁切逐字节一致。两端 W3C 均为 205 项匹配、67 项差异，272 条记录与第 338 阶段完全相同，参考图、基线和像素阈值未因本阶段调整。

### 第 340 阶段 · 分离场景、光栅化和固定参考图验收

- `python3 Tests/run-w3c-svg.py --scene-only` 只执行 `testW3CScenes`。测试直接从官方 SVG 生成 480 × 360 场景，不读 PNG 像素，不创建 Metal 设备。按清单逐项检查场景构建和命令非空。仅以下五例额外核对具体语义。paths-data-19-f 检查六对中心线和线宽，shapes-polygon-02-t 和 shapes-polyline-02-t 分别将六个形状与文件中的等价路径核对，styling-css-04-f 检查 18 个色块的层叠颜色，struct-cond-03-t 检查两次条件选择。
- `testExplicitStrokeMetalCoverage` 绕开 SVG 和字体，直接录制四条宽 8 的水平线。整图与非对齐局部请求均按每像素所处的半开区间逐字节核对。端到端测试另由 SVG 生成同一版面，独立检查预乘 RGBA，再将局部重放与整图裁切比较。
- 默认运行还执行 `testW3CStaticImages`。独立抽检覆盖 14 个用例，含上述六对线段的覆盖率、18 个色块中心、两个条件分支内部、虚线和十个滤镜用例。这些抽检不能替代整图判定。运行目录的 `differences.json` 逐例记录候选原因、场景与像素抽检范围、均差、Alpha、白底和文字邻域指标。空的抽检字段表示没有专项证据。保留 `results.json` 的原始判定和基线门槛。

在 CSS 的 SVG 属性校验中发现 `stroke-width` 仍排除字体度量单位。无字体提供者且字号 16 时，水平 1ex、1ch 和 calc(0.5ex + 0.25em) 均应为 8。子节点字号改成 24 不应改变父级已声明的 1ex。修复前场景线宽为 1、1、1、8，最后一条是负值被拒绝后继续采用宽 8 的对照。现在允许字体度量进入已有长度解析，四条均为 8。该问题在 SVG 场景层可单独复现，未发现本轮 67 个用例直接使用这些描边单位。

| 排查方向 | 数量 | 证据与边界 |
| --- | ---: | --- |
| 文字 | 22 | 定位与间距 10，选面与塑形 9，装饰与透明度 3。仍需逐例对照字体和字形位置 |
| 底色与 Alpha | 8 | 白底均差降至原均差四分之一以下，仍保留透明背景判定 |
| 标签区域 | 6 | 过半超差像素位于文字邻域，不能直接判定字形错误 |
| 滤镜 | 8 | 其中 6 项已有独立采样，example 和 overview 仍需分解多原语输入 |
| 几何与描边 | 8 | 图形 4，标记、渐变渲染与虚线 4。中心线与边缘覆盖率分别验收 |
| 画刷与组混合 | 6 | 渐变与图案 5，组透明度 1 |
| 视口、裁剪与资源 | 6 | 视口 2，裁剪 2，组继承及外部实例 2 |
| 环境与样式 | 3 | 系统色、条件能力、CSS 选择器各 1 |

struct-cond-03-t 的官方通过条件允许首个矩形按 SVG DOM 支持情况选择青绿色或绿色。固定 PNG 在 (60, 50) 为 (32, 178, 170, 255)，静态实现不支持 SVG DOM，按规则选择绿色。第二个分支支持 BasicText，两者在 (60, 190) 均为绿色。该差异不应通过宣称支持 DOM 消除。styling-css-04-f 的 18 个色块应按列为蓝、绿、橙、金、紫、银，中心颜色正确不能排除标签和边缘的差异。

沿用第 339 阶段隔离 PDF 目标的测试目录。macOS 与 iPad 模拟器分别通过 272 项场景构建、5 项场景语义抽检和 66 项专项测试，14 个 W3C 像素抽检均通过。字体度量线宽的 5,120 个像素完全匹配，局部重放与整图裁切逐字节一致。两端 Metal 整图均为 205 项匹配和 67 项差异，所有 272 条结果与第 339 阶段相同，67 条归因记录在两端一致。macOS 另通过独立场景模式、CSS 37 项、SVG 224 项和脚本 7 项。未调整参考 PNG、验收阈值或基线。

### 第 341 阶段 · 字形选择、推进与上下标基线

第 340 阶段按文字归类的 22 例共记录 4,391 个字形，含标题和版本标记。场景测试对全部 41 个 text 系列文件生成 `text-scenes.json`，记录字面名称或 SVG 字体的 em 单位、字号、字形编号、文字局部坐标中的字形原点和塑形推进向量。原点可能含字形偏置，不能直接当作基线。SVG 字体的 em 单位不唯一，不能仅据此确认字面相同。运行时随机分配的字体资源 ID 不参与比较。

**SVG 排版**　text-align-02-b 和 text-align-06-b 中的 `sub`、`super` 被当作无法解析的长度跳过。修复前横排、竖排向左与向右三种模式在父子字号不同的嵌套对照中共 12 处光标坐标不符。现在按父级字号沿基线法向累加偏移，沿用 EBook 缺少上下标度量时的规则。第一个用例用 SVGFreeSansASCII 的 1000 单位字面核算末行 18 个字形，N 的推进为 (722 − (−2)) × 0.03，后续按字宽和字偶距累积。局部基线依次为 140、146、130、140。两例均以显式 dy 或 dx 移动并恢复后续光标，整图与关键词绘制逐字节相同。固定 PNG 的均差与超差比例分别从 4.567677、8.8472% 降到 4.233148、8.5567%，从 3.941804、7.5295% 降到 3.941782、7.5214%。仍保留两个整图差异。

**独立像素**　另用合成矩形字形直接构造 80 × 48 预乘 RGBA 真值，字宽 9、高 15、推进 15，四个基线为 30、36、20、30。全部 3,840 个像素一致，局部重放与整图裁切逐字节一致。该对照未发现 MVG 在此路径产生额外误差，不排除其他字形及抗锯齿问题。

**字体环境**　只在临时清单中追加 21 个可用的 Arial、Verdana、Georgia、Times New Roman、Courier New、Arial Unicode 等字面文件，保持原有字体顺序、SVG、参考 PNG 和阈值。两端分别对 22 例复测，字形记录与像素统计跨端一致。以下名称省略 text- 和扩展名。

| 补字体对照 | 数量 | 用例与观察 |
| --- | ---: | --- |
| 达到原阈值 | 2 | fonts-02-t、intro-01-t，均差分别降至 1.138、1.625 |
| 均差下降，仍超差 | 6 | altglyph-01-b、fonts-01-t、intro-04-t、path-01-b、spacing-01-b、text-08-b |
| 均差升高 | 2 | align-06-b、intro-02-b。更换字面不保证接近固定 PNG |
| 字形记录与均差不变 | 12 | align-02-b、align-03-b、align-04-b、deco-01-b、fonts-202-t、intro-05-t、intro-09-b、path-02-b、text-01-b、text-03-b、text-11-t、tspan-01-b |

intro-01-t 和 intro-04-t 在原清单各有两个零号字形，补字体后均为零个。fonts-202-t 仍缺少 ZalamanderCaps，两次都回退到 Noto Serif。不能将记录不变等同于字体正确。text-08-b 从 Amiri 换到 Verdana 后均差由 24.438 降至 6.969，仍值得单独核查填色、描边与组透明度。

正式回归沿用第 340 阶段隔离 PDF 目标的构建目录及原字体清单。macOS 和 iPad 模拟器各通过 272 项场景构建、6 项场景语义抽检、16 项 W3C 像素抽检和 67 项专项测试。两端 205 项整图匹配、67 项保留差异，除上述两例改善外，270 条像素记录不变。macOS SVG 包 225 项和验收脚本 8 项通过。未调整参考图、基线或阈值。

### 第 342 阶段 · text-text-08-b 的选面和透明度

场景检查分别读取字号 64 的四行文字的基线、蓝色填色、宽 2 的品红描边和父组透明度。基线依次为 60、120、180、240。第一行不透明，第二行只减半填色，第三行只减半描边，第四行在整行叠绘后减半。保留测试工具的固定字体清单，另以补充 Verdana 的清单复测。四行共 44 个字形，Amiri 的总推进量分别为 322.875、283.3125、363.875、197.625，Verdana 下分别为 388.5625、342.8125、463.84375、242.375。

依照 [SVG 1.1 第 10.8 节](https://www.w3.org/TR/SVG11/text.html#TextRenderingOrder)，SVGRecorder 对同时填色和描边的普通字形逐个完成绘制，保留排版后的坐标、变换和外层透明组。单画刷仍按原字形串录制。显式拆分的反向绘制顺序、图案与非缩放描边不在本次改动范围内。独立双矩形字形令后一字的蓝色填色遮住前一字右侧描边，防止先填整行再描整行。逐字录制会增加双画刷长文本的命令数。

对照按实际位置分别提取每个非空格字形的不透明填色和描边遮罩，用双精度预乘 source-over 先合成字形，再应用行透明度并叠加各行。在正文范围内逐通道验证，框线和版本号仍参加官方整图比较。Amiri 第三行末尾 t 与 y 的描边相交，若先合并整行遮罩再减半，红色与 Alpha 会分别偏离最多 30 和 23。逐字遮罩保留两次叠绘，不能把整行遮罩的误差当作渲染偏差。

独立矩形字形的第四行在 x=32、y=104…117 复现红色由 128 变为 127。瓦片左边界的竖边只覆盖部分瓦片高度时，水平接缝交点被推入 0.001 像素，造成微小斜率。仅对两端都在左边界的竖边采用已有的 1e-6 端点偏移，保留一般斜边的角点保护和整高竖边的直接处理。

macOS 和 iPad 模拟器沿用第 340 阶段隔离 PDF 的构建方式。两端各通过 272 项场景构建、7 项场景语义抽检、17 项像素抽检和 69 项专项测试。独立矩形整图与预期逐字节相等。补充字体的 22 例两端记录一致。两套字体的逐字遮罩 RGBA 最大绝对误差均为 [1, 0, 1, 1]。更换为 Verdana 后整图均差从 24.438 降为 6.969，Alpha 均差从 38.373 降为 10.309。字体环境解释了主要差异，剩余误差尚未完全归因。

在包含并行线性合成改动的工作区中，与第 341 阶段相比，两端同为 205 项匹配、67 项差异，270 条像素记录不变。painting-stroke-04-t 和 text-text-08-b 的 RGBA 均差分别由 1.472455 降至 1.472448 和由 24.438284 降至 24.438258，超差比例均不变。后者白底均差从 15.668542 微升至 15.668568。macOS SVG 包 225 项、验收脚本 8 项通过。本阶段未修改参考图、验收基线或阈值。

提交前从暂存区独立构建，排除并行的线性合成实现与基线更新。macOS 和 iPad 模拟器的 272 条记录逐项一致，204 项匹配、68 项已知差异，符合仓库原基线。与工作区相比仅 painting-render-02-b 的结果不同，该例依赖尚未提交的线性合成。两端各通过 69 项专项测试，独立版本的验收脚本 5 项通过。

### 第 343 阶段 · SVG 文字装饰的描边和透明度

复查第 342 阶段 22 个文字差异。text-deco-01-b 在补充字体后仍使用同一套 SVG 轮廓，官方通过条件要求第四行蓝色下划线带绿色描边，只有 different 改用黄底绿边。旧场景仅生成中心线，遗漏外轮廓，子元素的填色透明度也会影响祖先装饰。修复在 SVG 场景层完成，Metal 直接重放闭合色带，未调整内核。

场景对照检查声明元素、子元素改色、重新声明和字形无画刷四种情况。W3C 像素抽检用厚 1.2、笔宽 0.5 的水平色带，在第二像素行按填色覆盖 0.2、描边覆盖 0.45 独立计算预乘 RGBA。另用内嵌矩形字形给定推进量、下划线位置和厚度，逐字节验证半透明填色与描边重叠的内缘、外缘和透明间隙。两端局部重放与整图裁切一致。

初版将字体度量应用到所有线条，text-text-03-b 的均差从 2.984 升至 2.993。最终普通 CSS 自动线条保留原度量，只修正画刷。闭合色带和 from-font 读取 SVG 字体度量。与上阶段同一工作区、同一字体清单对照如下。

| 用例 | RGBA 均差 | Alpha 均差 | 超差像素比例 |
| --- | --- | --- | --- |
| text-deco-01-b | 2.67049 → 2.15521 | 6.35839 → 4.78492 | 6.8791% → 6.0185% |
| text-text-03-b | 2.98404 → 2.78169 | 9.30839 → 9.30839 | 6.9462% → 6.8003% |

两例仍保留整图差异。macOS 和 iPad 模拟器各完成 272 项 W3C Metal 回归、8 项场景语义抽检、18 项像素抽检和 70 项专项测试。两端 272 条结果相同，其余 270 条结果和全部 41 份文字场景记录不变。沿用隔离 PDF 目标的构建方式，工作区含并行线性合成改动，205 项匹配、67 项差异。macOS SVG 包 227 项、验收脚本 8 项通过。未改参考图、验收基线和像素阈值。

提交前从暂存区独立复测，排除并行线性合成改动和相应基线更新。macOS 与 iPad 模拟器各有 204 项匹配、68 项已知差异，272 条记录逐项相同。与第 342 阶段独立版本相比，上表两项改善，其余 270 条不变，均差和超差比例均无回退。两端各通过 70 项专项测试，装饰色带局部重放与整图裁切逐字节一致。独立版本的 SVG 包 227 项、验收脚本 5 项通过。

### 第 344 阶段 · 文字间距的场景与像素对照

W3C 文字差异仍有 22 项，其中定位与间距 10 项、选面与塑形 9 项、装饰与透明度 3 项。对 text-spacing-01-b 的六行文字，从 x=3 和各行基线出发，按字形推进量、正负字距及空格两侧的词距重建位置。再把四行非零间距改写为显式 dx 列表，保持字体和视口一致。默认字体和补充字体两组下，原图与各自对照的 RGBA 均逐字节相同。

补充字体后该例从 Amiri 切换到 Arial，均差从 9.28832 降至 4.12872，Alpha 均差从 37.15330 降至 16.51486，超差比例从 19.1753% 降至 9.8409%。仍保留差异，以上对照只能排除本例间距转换造成的偏移。两端补充字体实验的 22 份文字场景和像素结果一致，text-fonts-02-t 和 text-intro-01-t 达到匹配标准。该配置不计入正式验收。

另用跨字号 tspan 复现并修复 SVG 场景的间距继承错误。以六块 12 × 20 的半透明矩形独立构造 96 × 96 预乘 RGBA，内部为 [0, 0, 128, 128]，外部全零。Metal 整图逐字节匹配，中央 48 × 48 局部重放与整图裁切一致。

隔离并行线性合成、基线和 PDF 改动后，macOS 与 iPad 模拟器各完成 272 项 W3C Metal 回归，204 项匹配、68 项已知差异。两端结果与第 343 阶段独立版本逐项相同，41 份文字场景记录不变。两端各通过 9 项场景抽检、19 项像素抽检和 71 项专项测试，macOS SVG 包 228 项及验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 345 阶段 · 容器文字间距与 tspan 相对定位

逐项检查 22 个文字差异用例，只有 text-spacing-01-b 直接设置 letter-spacing 或 word-spacing，且四处声明均为数值。另用两个嵌套组和同一文字的两个 use 实例验证跨字号继承。按独立计算的 x=43、52、59 和基线 y=26、58、90 构造半透明蓝色字形矩形，逐字节检查 96 × 96 全图 RGBA，包括透明背景和覆盖区的 Alpha。中央 48 × 48 局部重放必须等于整图裁切。

text-tspan-01-b 中，FreeSerif 的 “But you” 推进 3195 个字体单位，FreeSerifBold 的 “are” 推进 1388 个字体单位。字号 16、每 em 1000 单位时，第一段相对定位的起点为 (257.5 + 3195 × 0.016 + 32, 153.75 − 10.75) = (340.62, 143)，下一段为 (340.62 + 1388 × 0.016, 143 + 25.5) = (362.828, 168.5)。场景检查三段起点及字形数，像素检查在内存中用绝对 x、y 替换两段相对偏移。两种定位的 RGBA 逐字节一致。相对官方 PNG 均差 1.77901、Alpha 均差 6.95796、超差比例 5.5885%，仍保留差异。该对照排除了这两处相对偏移换算，未判定其他区域的差异来源。

隔离并行线性合成、基线及 PDF 改动后，macOS 和 iPad 模拟器分别通过 10 项场景抽检、20 项像素抽检与 72 项专项测试。两端各 272 项 W3C Metal 结果及 41 份文字场景记录与第 344 阶段逐项一致，204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 229 项、验收脚本 5 项通过。参考图、验收基线和像素阈值保持不变。

### 第 346 阶段 · 字偶距与三种文字锚点的独立对照

剩余 22 个文字差异用例都未直接设置 kerning 属性。另用固定矩形字形复现容器与 use 实例继承旧式字偶距的排版偏移。按独立计算的三组起点和基线构造六个 12 × 20 的半透明蓝色矩形，预乘 RGBA 为 [0, 0, 128, 128]，其余像素为全零。检查 96 × 96 整图及中央 48 × 48 局部重放。

text-align-03-b 使用字体原生字偶距。直接读取 SVGFreeSans 的 glyph 和 hkern 表，三行原始推进量分别为 7547、13271、8103，扣除字偶距 3、11、−24 后，按字号 30 和每 em 1000 单位得到 226.32、397.8、243.81。中间一行保留首尾空格。三行锚点均在 x=225，按 end、middle、start 计算的起点依次为 −1.32、26.1、225。场景检查字形数、起点和总推进量，像素检查在内存中把前两行改写为 start 与显式起点，保留原字面和空白。

两端显式起点与原锚点绘制逐字节一致。相对官方 PNG 的均差 3.54815、Alpha 均差 8.36131、超差比例 5.6192%，保留整图差异。该对照验证了三行锚点换算，未确定其他像素差异的来源。

隔离并行线性合成、基线及 PDF 改动后，macOS 和 iPad 模拟器各通过 11 项场景抽检、21 项像素抽检与 73 项专项测试。独立矩形 RGBA 全图及局部重放均逐字节一致。两端 272 项 W3C Metal 指标和 41 份文字场景记录与第 345 阶段完全相同，204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 230 项及验收脚本 5 项通过。参考图、基线与阈值不变。

### 第 347 阶段 · 跨片段文字锚点与引用定位

text-align-04-b 使用 SVGFreeSans 和 SVGFreeSansBold。直接从两份字体的 glyph 与 hkern 表求和，保留前两行样式边界两侧的空格。四行推进量为 8932、10376、5229、12876 个字体单位，按字号 16 与每 em 1000 单位换算，起点分别是 220、136.992、136.336、13.984。末行路径从 −5 到 220，故对应的 startOffset 为 225 − 206.016 = 18.984。场景核对每行字形数、起点和总推进量。像素对照在内存中把居中与末端对齐改写成显式起点，将 tref 展开为原文，将路径百分比改成绝对距离。

另用半透明矩形字形检查横排相对续排。按三个独立基线和两列字形起点构造 96 × 96 预乘 RGBA，墨迹宽 12、高 20，内部为 [0, 0, 128, 128]。逐字节核对整图和中央 48 × 48 局部重放，避免重叠处的 Alpha 错误被整图均差掩盖。

两端原例与显式对照逐字节一致。相对官方 PNG 均差 3.42162、Alpha 均差 11.49829、超差比例 7.3727%，保留该差异。原例没有在 start 续排片段单独改用其他锚点，重复锚定错误由独立场景复现。

隔离并行线性合成、基线与 PDF 改动后，macOS 和 iPad 模拟器各通过 12 项场景抽检、22 项像素抽检与 74 项专项测试。独立 RGBA 和局部重放均为零误差。两端 272 项 W3C Metal 结果与 41 份文字场景记录均与第 346 阶段一致，204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 231 项、验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 348 阶段 · 路径文字偏移的场景和像素验证

text-path-01-b 的水平路径从 (113, 233) 到 (413, 233)。33% 对应 99 个单位，字号 24 时等于 4.125em。场景检查首字形 x=212，像素对照在内存中将百分比替换为等价字体长度。

text-path-02-b 的两条曲线按每段三次贝塞尔 4096 等分独立测得长度约 290.834 和 290.855。从 SVGFreeSans 的字宽及字偶距表累加推进量，按字形中点是否落在路径上推导可见序列。负偏移 −240 保留 Negative offset，正偏移 60 保留 Positive offset 和末尾空格。两条路径分别使用 tspan 的 dx 和 textPath 的 startOffset。字号 36 下将负、正偏移改写成 calc(-6em - 24px) 和 calc(2em - 12px)，比较完整 RGBA。修复字体基准后，列表分词错误仍使对照图在两端各有 9815 个通道值不同。

独立场景在 96 × 96 透明画布上绘制三对半透明蓝色矩形字形。按路径和相对偏移计算起点 (24, 44)、(40, 56)、(48, 68)，基线分别为 26、58、90。逐字节检查 12 × 20 墨迹内的预乘 RGBA [0, 0, 128, 128]、外部透明像素和中央 48 × 48 的局部重放。

修复列表分词后，两端两个 W3C 原例与各自等价表达式的整图差异均为零。相对官方 PNG，text-path-01-b 和 text-path-02-b 的均差仍为 4.69954 和 3.17370。原例未直接使用出错的字体长度和混合表达式，本轮排除了所测偏移换算，未确定其他差异来源。

隔离并行线性合成、基线与 PDF 改动后，macOS 和 iPad 模拟器各通过 14 项场景抽检、24 项像素抽检与 75 项专项测试。独立 RGBA 和局部重放均为零误差。272 项 W3C Metal 指标、41 份文字场景记录均与第 347 阶段逐项一致，204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 233 项及验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 349 阶段 · 文字长度调整的几何与像素对照

text-text-01-b 包含自然排版、默认调整、spacing 和 spacingAndGlyphs 四组。独立读取 SVGFreeSans 的 glyph 和 hkern 表，两段文字的 15、25 个字形分别推进 6413、10383 个字体单位。字号 8 时自然宽度为 51.304、83.064。调至 65 时，前者的 14 个间隙各增加约 0.978286，后者的 24 个间隙各减少约 0.752667。字形缩放模式的横向比例为 65 除以自然宽度。场景逐个核对 160 个字形起点。像素对照在内存中将六个 textLength 分别替换为显式 dx 列表或以行首为原点的横向缩放。

独立像素场景根字号 20、局部字号 40，宽度 96。前两行将一对 20 单位推进的字形调至 60 和 44，第二个字形从 x=48 和 32 开始。第三行以 1.5 倍横向缩放将宽 8 的墨迹变为 12，第二个字形从 x=38 开始。按六个矩形构造完整预乘 RGBA，覆盖区为 [0, 0, 128, 128]，同时核对中央 48 × 48 局部重放。

两端 160 个字形位置均符合独立计算，原例与显式间距、横向缩放对照整图逐字节一致。相对官方 PNG 均差 5.94116、Alpha 均差 12.26382、超差比例 8.7755%，保留整图差异。该例使用数值长度，另行复现的字体单位错误不解释其参考图差异。

隔离并行线性合成、基线与 PDF 改动后，macOS 和 iPad 模拟器各通过 15 项场景抽检、25 项像素抽检与 76 项专项测试。独立 RGBA 和局部重放均为零误差。两端 272 项 W3C Metal 指标与 41 份文字场景记录均与第 348 阶段逐项一致，204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 234 项及验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 350 阶段 · 文字绝对坐标与相对位移对照

text-text-03-b 的六个字号 32 的字符串和三行字号 24 的文字分别按源文件核对首字形位置。像素对照在内存中将九对 x、y 改写为含 1rem 的等价表达式，按根字号 16 补偿。两端原图与改写图逐字节相同。官方 PNG 均差 2.78169、Alpha 均差 9.30839、超差比例 6.80035%。原例使用纯数值起点，未发现这九个起点有误，保留差异。

独立场景以字号 40 绘制推进量 20、墨迹 12 × 20 的矩形字形。根字号 20，分别验证绝对位置、tspan 第二字位移和混合 em 与 rem 的相对位置。三行基线为 26、58、90，左右墨迹起点分别为 (20, 40)、(8, 48)、(18, 38)。按矩形直接生成 96 × 96 预乘 RGBA，墨迹为 [0, 0, 128, 128]，背景透明。对照整图及中央 48 × 48 局部重放。

隔离并行合成、基线与 PDF 改动后，macOS 与 iPad 模拟器各通过 16 项场景抽检、26 项像素抽检和 77 项专项测试。独立 RGBA 与局部重放均零误差。两端 272 项 W3C Metal 指标及 41 份文字场景记录与第 349 阶段逐项相同，204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 235 项及验收脚本 5 项通过。本阶段未修改参考图、基线或阈值。

### 第 351 阶段 · 竖排基线与根字号间距对照

text-align-06-b 的四列字号均为 24。用相同字面的重复字形消除竖排字形原点差，前两列的 7 横坐标相差 80 − 16.8 − 7 = 56.2，后两列的 s 相差 80 + 8 + 4.8 = 92.8。各列恢复基线后的 x 字形依次相距 80、100、80。内存对照将数字与百分比改写成根字号表达式，将上下标改为显式 dx 并还原。两端整图逐字节一致。原图相对官方 PNG 均差 3.94178、Alpha 均差 12.81766、超差比例 7.52141%。原例没有使用根字号单位，四列偏移正确，保留该差异。

独立场景用固定字形隔离字体环境。根字号 20、局部字号 40，字形推进 20，空格推进 10。按三行基线 26、58、90，首字 x=8，末字 x=38、58、38，生成六个 12 × 20 矩形的预乘 RGBA 对照，墨迹 [0, 0, 128, 128]，背景透明。96 × 96 整图与中央 48 × 48 局部重放均零误差。

隔离并行合成、基线和 PDF 改动后，macOS 与 iPad 模拟器各通过 17 项场景抽检、26 项像素抽检和 78 项专项测试。两端 272 项 W3C Metal 指标及 41 份文字场景记录与第 350 阶段逐项一致，204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 236 项、验收脚本 5 项通过。本阶段未修改参考图、基线或阈值。

### 第 352 阶段 · 相对字重的选面与像素对照

text-fonts-02-t 和 text-fonts-202-t 在 normal 下声明 bolder，在 bold 下声明 lighter。分别将两行替换为 700、400，对照整图，并与显式 bold、normal 行中相同的「 is 」片段比较字面、字形及推进量。两端等价改写均与原例逐字节一致。当前测试字体中这些行都选到 Noto Serif Regular，无法仅凭官方图判定相对字重计算是否正确。两例与官方 PNG 的均差分别为 6.21844、7.26391，Alpha 均差为 18.30513、21.53785，保留差异。

独立对照给同一字体族内嵌四个字面。字号 40 下，100、400、700、900 的字形墨迹同为 12 × 20，推进量分别为 15、20、25、30。三行从 x=8 开始，按计算所得 400、900、700 在 x=28、38、33 放置第二个矩形。以预乘 RGBA [0, 0, 128, 128] 和透明背景生成期望整图，另验中央 48 × 48 局部重放。

text-fonts-203-t 提供 300、400、600、700、800 五个 ZC 字面。父组为 bold 的 lighter 应选择 400。ZCR.svg 的 B 推进量为 436/1000 em，字号 30 时为 13.08。修复前请求 100 落到 300 字面，ZCL.svg 对应推进量为 13.02。对照第 351 阶段，只有 y=230 一行的 15 个字形记录发生变化。该例保持匹配，均差从 2.54601 降到 2.20815，Alpha 均差从 7.01818 降到 6.34247，超差像素比例从 5.02083% 降到 4.46701%。

隔离并行合成、基线和 PDF 改动后，macOS 与 iPad 模拟器各通过 20 项场景抽检、29 项像素抽检和 79 项专项测试。独立整图与局部重放均零误差。两端 272 项 W3C Metal 指标和 41 份文字场景记录一致。与第 351 阶段相比，1 项改善、271 项不变，204 项匹配、68 项已知差异，其中 22 项归入文字。macOS SVG 包 237 项及验收脚本 5 项通过。本阶段未修改参考图、基线或阈值。

### 第 353 阶段 · 相对字号的场景与整图对照

用内嵌矩形字形分别验证容器 2em、use 实例内 50% 和 tspan 的 2rem。三行的计算字号均为 40，字形单位为 1000，墨迹宽高为 300 × 500，推进量为 500。在 96 × 96 透明画布上直接生成期望字节，基线 y 为 26、58、90，两个矩形从 x=8、28 开始，大小为 12 × 20，预乘 RGBA 为 [0, 0, 128, 128]。两端整图与中央 48 × 48 局部重放均零误差。

text-fonts-01-t 的三个候选字体列表与通用族行分别包含 17、20、19 个字形。两组均以 24 排版，横向原点相差 20，基线相差 30。逐字核对字面、字形、横坐标和推进量，拉丁字形使用 Noto Serif、Noto Sans、Noto Mono，末尾汉字回退到 Mplus 1p。仅在内存对照中把外组字号 18、内组字号 24 改为 12 和 2em，两端与原例逐字节一致。官方 PNG 均差仍为 4.99262，Alpha 均差为 16.00998。对照排除了这几行的相对字号换算问题，不能据此认定官方使用了相同字体。

隔离并行合成、基线和 PDF 改动后，macOS 与 iPad 模拟器各通过 21 项场景抽检、30 项像素抽检和 80 项专项测试。272 项 W3C Metal 指标和 41 份文字场景记录与第 352 阶段逐项一致，204 项匹配、68 项已知差异，其中 22 项归入文字。macOS SVG 包 238 项及验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 354 阶段 · 横排 RTL 锚点与画布外文字

独立 96 × 96 透明画布在 y=26、58、90 三条基线上各放两个字形。按 40 的字号和 500/1000 em 推进量直接生成 x=8、28 处的 12 × 20 矩形，预乘 RGBA 为 [0, 0, 128, 128]。整图和中央 48 × 48 局部重放在两端均逐字节一致。

W3C 对照固定塑形条件，使用第 353 阶段各行的推进量之和把边缘锚点改写为显式中点。三个用例分别与各自的改写整图逐字节一致。逐字形比较两阶段的 41 份场景记录，仅以下七行的横坐标发生变化，字面、字形、推进量与纵坐标不变。

| 用例 | 文字位置变化 | RGBA 均差 | Alpha 均差 | 超差像素比例 |
| --- | --- | --- | --- | --- |
| text-intro-02-b | y=180、280 各右移 423.517078，左端回到 10 | 3.6120 → 3.8597 | 12.0907 → 13.0815 | 8.5654% → 9.3877% |
| text-intro-05-t | 三行分别左移 347.739258、417.287109、347.739258，右端回到 460 | 4.2522 → 5.0060 | 17.0088 → 20.0240 | 9.3044% → 11.2789% |
| text-intro-09-b | y=180、280 各右移 446.562，左端回到 10 | 3.4664 → 3.7574 | 11.5082 → 12.6725 | 8.2905% → 9.2251% |

排除左右各四列边框，官方 PNG 中混排行的左侧墨迹始于 x=10 或 11，阿拉伯文右侧墨迹止于 x=459 或 460。修复前这些行大部分在画布外。恢复可见后与官方 PNG 的误差上升，保留差异记录。中点对照只验证定位，不能证明字体相同或双向顺序正确。

隔离并行合成、基线和 PDF 改动后，macOS 与 iPad 模拟器的 W3C Metal 272 项记录和 41 份文字场景两端一致。204 项原匹配全部保持，68 项差异中 22 项归入文字。269 项指标不变，3 项升高。两端各通过 24 项场景抽检、33 项像素抽检及 81 项专项测试。macOS SVG 包 239 项、验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 355 阶段 · 双向文字的场景顺序与 Metal 像素验收

复核第 354 阶段均差升高的三例。两例希伯来文混排原先三行顺序相同，修复 SVG 到 HarfBuzz 的方向传递后，三行源簇顺序符合各自的方向规则。纯阿拉伯文 text-intro-05-t 原先已按 RTL 塑形，结果不变。固定 PNG 仍有差异，不能以顺序验证推断字面与参考图相同。

| W3C 用例 | RGBA 均差（354 → 355） | Alpha 均差（354 → 355） | 超差比例（354 → 355） |
| --- | --- | --- | --- |
| text-intro-02-b | 3.859674 → 3.872575 | 13.081453 → 13.133056 | 9.387731% → 9.428241% |
| text-intro-09-b | 3.757445 → 3.750434 | 12.672535 → 12.644491 | 9.225116% → 9.187500% |
| text-intro-05-t | 5.006007 不变 | 20.024028 不变 | 11.278935% 不变 |

独立对照以显式排列的普通 LTR 文本绘制预期图，逐字节核查半透明文字的普通 RTL、强制 LTR 和强制 RTL。macOS 和 iPad 模拟器上 160×96 整图与 80×48 局部重放的 RGBA 和 Alpha 均无差异。

隔离并行改动后，两端 272 项 W3C Metal 记录与 41 份文字场景一致。与第 354 阶段相比，270 项指标不变，02-b 略升，09-b 下降。204 项原匹配全部保留，68 项差异中仍有 22 项文字差异。两端各通过 24 项场景抽检、33 项像素抽检和 82 项专项测试。macOS SVG 包 240 项、GraphicsCoreHBTests 46 项、验收脚本 5 项通过。未改参考图、基线或像素阈值。

### 第 356 阶段 · 跨样式双向文字的 Metal 对照

场景层按字形原点验证跨颜色的希伯来文、拉丁文与 RTL 混排、嵌套方向覆盖和嵌入、绝对定位分块、视觉字距及嵌套 textLength。像素层用显式排列的文字和独立颜色片段构造三行预期图，覆盖半透明填充、非均匀字距和嵌套 tspan。两端 160×96 整图的 RGBA 与 Alpha 逐字节一致，中央 80×48 局部重放与整图裁切的均差为零。

隔离并行改动后，macOS 与 iPad 模拟器的 W3C Metal 272 项记录及 41 份文字场景均与第 355 阶段完全相同。204 项匹配，68 项保留差异，其中 22 项为文字。两端各通过 24 项场景抽检、33 项像素抽检、83 项专项测试。macOS 通过 SVG 242 项、GraphicsCoreHBTests 46 项和验收脚本 5 项。新增回归独立覆盖官方样本未触发的跨片段顺序问题，未修改参考图、基线或像素阈值。

### 第 357 阶段 · 阿拉伯文连写和连字的 Metal 像素对照

SVG 先恢复跨样式片段的字形簇，再交给原有 Metal 文字录制与重放路径。以 Geeza Pro、36 字号和 50% 填充透明度绘制三行。前两行分别以连续的 ببب 和 سلام 对照颜色片段与嵌套 tspan，第三行将 lam-alef 连字整体显式设为红色，对照 lam 为红色、嵌套 alef 为绿色的输入。两端 200×120 整图 RGBA 逐字节相等，每行均有 Alpha 128 的内部像素。中央 100×60 局部重放与整图裁切的均差均为零。

隔离并行改动后，macOS 与 iPad 模拟器各通过 84 项专项测试、24 项场景抽检和 33 项像素抽检。与第 356 阶段相比，W3C Metal 的 272 项像素记录及 41 份文字场景均未变化。保留 204 项匹配、68 项已知差异，其中 22 项为文字。macOS SVG 包 244 项、验收脚本 5 项通过。未修改官方参考图、基线或像素阈值。

### 第 358 阶段 · 横排组合标记的原始字形与直接绘制对照

复核 22 项文字差异。text-intro-05-t 的三行分别请求 Andalus、Diwani Letter 和 Nafees Naskh，固定字体环境下回退到 Amiri。30 和 36 字号叠音符号所在簇原先分别向右偏 4.057617 和 4.869141 个单位。text-intro-01-t 和 text-intro-04-t 的意第绪语行中，Mplus 1p 的标记 1208 与基字 1220 同向偏右 3.723 个单位。三例均在 SVG 定位时抵消了簇首字形的水平偏移。

场景对照由 HarfBuzz 直接塑形，阿拉伯文以 460 减整行推进量得到左端，意第绪语用 x=10。逐字核对编号和原点。像素对照绕开 SVG 分簇定位，直接录制原始字形串，分别重放正文区域和标记局部区域，对比 SVG 整图的对应裁切。两端三例 RGBA 与 Alpha 均逐字节一致。区域只用于独立诊断，官方 PNG 仍比较全部像素。

| 用例 | RGBA 均差（357 → 358） | Alpha 均差（357 → 358） | 超差像素（357 → 358） |
| --- | --- | --- | --- |
| text-intro-01-t | 3.173213 → 3.172133 | 12.517951 → 12.513628 | 15149 → 15146 |
| text-intro-04-t | 4.578108 → 4.578244 | 17.559317 → 17.559861 | 20843 → 20846 |
| text-intro-05-t | 5.006007 → 5.006646 | 20.024028 → 20.026586 | 19490 → 19534 |

隔离并行改动后，macOS 和 iPad 模拟器的 272 项 W3C Metal 记录及 41 份文字场景两端一致。相对第 357 阶段，269 项像素指标不变，204 项原匹配全部保留。68 项已知差异中仍有 22 项文字差异，保留两项误差升高记录。独立对照验证当前字体下的定位，不能证明与参考图使用相同字体。两端各通过 26 项场景抽检、35 项像素抽检及 84 项专项测试。macOS SVG 包 245 项和验收脚本 5 项通过。未调整参考图、基线或像素阈值。

### 第 359 阶段 · RTL 相对位移与锚点的分层验收

本轮复查 22 个文字差异，text-intro-02-b、05-t、06-t、09-b 有 RTL 方向声明，text-path-02-b 与 text-tspan-01-b 有 dx。将两类条件组合后，独立坐标对照发现 SVG 文字重排后锚点量宽仍排除了逻辑首字符的位移，导致居中偏左 6 个用户单位。修复在 SVG 场景层，Metal 采样与合成保持不变。

在 200×128 透明画布上绘制半透明希伯来文字，对照显式视觉顺序、预先平移的锚点与剩余相对位移。分别覆盖连续居中、红色 tspan 与 textLength、水平直线路径右锚点。路径用 startOffset 从 150 调到 159 作为对照，字符位移写在子 tspan 上，textPath 自身不接收 dx 列表。

隔离并行改动后，macOS 与 iPad 模拟器三行 RGBA 和 Alpha 均逐字节一致，中心 100×64 局部重放均差为零。两端各通过 85 项专项、26 项场景抽检和 35 项像素抽检。272 项 W3C Metal 记录与 41 份文字场景均与第 358 阶段一致，204 项匹配、68 项差异（含 22 项文字）。官方文字差异中没有同时覆盖上述两种条件的样本。macOS SVG 包 246 项和验收脚本 5 项通过。参考图、基线和阈值未改。

### 第 360 阶段 · 文字空白继承与居中坐标

22 项文字差异中，text-align-03-b、text-align-04-b、text-tspan-01-b 在 tspan 明确保留空格，text-deco-01-b 在 text 上声明。场景记录中，03-b 在 y=160 保留首尾空格，左右边界 26.1 和 423.9 的中点为 225。04-b 在 y=180 保留两段间的两个空格，左右边界 136.992 和 303.008 的中点为 220。tspan-01-b 在 y=168.5 保留「 a peach!」的前导空格。这些记录不能将官方差异归因于祖先空白继承。

独立场景将声明移到容器，复现了 SVG 收集文字时丢失继承值的问题。用 40 单位字号、推进量 20 的矩形字形与推进量 10 的空格，以 x=48 居中。保留首尾及中间两空格时两块墨迹从 18、58 开始，恢复默认后从 23、53 开始。按 12×20 矩形独立生成预乘蓝色和 Alpha 均为 128 的像素，验证普通文字和两个 use 实例。两端 96×96 整图逐字节相同，中心 48×48 局部重放均差为零。

隔离并行改动后，macOS 和 iPad 模拟器各通过 86 项专项、26 项场景抽检和 35 项像素抽检。W3C Metal 的 272 项记录及 41 份文字场景与第 359 阶段一致，204 项匹配、68 项差异，未改参考图、基线或阈值。macOS SVG 包通过 247 项，验收脚本通过 5 项。

### 第 361 阶段 · 连字位移、跨段续排和文字长度

复核 22 项文字差异。text-text-01-b 两段自然长度为 51.304 和 83.064，按末字形实际缩放换算推进量后，默认、spacing 与 spacingAndGlyphs 三对样本都达到 65。text-path-01-b、text-path-02-b 与 text-tspan-01-b 分别覆盖 dy、dx 或两者，均未与 textLength 组合。这些记录不支持把官方差异归因于连字内部的相对位移。

独立场景在修复前复现 6 项坐标断言失败。连续文字 spacing 的起点为 11 和 65，跨 tspan 时为 11 和 59，第二个字形的基线为 29。修复后起点均为 14 和 62，第二个字形基线为 32。独立像素对照用矩形直接生成 96×96 预乘 RGBA，覆盖两种长度调整和无长度约束续排，半透明红、蓝墨迹宽度分别按缩放取 18 或 12。macOS 和 iPad 模拟器整图逐字节一致，中心 48×48 局部重放均差为零。

隔离并行改动后，两端各通过 87 项专项、26 项场景抽检和 35 项像素抽检。272 项 W3C Metal 记录与 41 份文字场景相对第 360 阶段均无变化，204 项匹配、68 项差异。macOS SVG 包通过 248 项，验收脚本通过 5 项。未修改参考图、基线或阈值。

### 第 362 阶段 · 路径文字起始距离的几何对照

复核 22 项文字差异中的 text-path-01-b 与 text-path-02-b。前者水平线从 x=113 到 413，33% 偏移对应首字形 (212, 233)，场景坐标正确。该行请求 Arial，实际选用 Amiri。后者在两条控制点略有不同的曲线上对照 tspan 的 dx 和 textPath 的 startOffset。−240 和 60 两组分别保留 15 和 16 个字形，各组字形编号与推进量一致。两例都没有声明 pathLength，无法从这两例推断校准逻辑正确，也不能把参考图差异归因于校准。

独立场景使用从 x=4 到 84 的引导线。声明长度 40 时，数值 10 应从 x=24 起排，修复前为 14。25% 加 0.25em 在字号 40 时应从 x=44 起排，修复前为 34。声明长度 160 的直线将 40px 映射到 20 个用户单位。场景另验零值、负值、纯百分比与后续字形推进量。Metal 对照按三组矩形直接构造半透明蓝色预乘 RGBA，字形宽 12、高 20、推进量 20。

隔离并行改动后，macOS 和 iPad 模拟器的 96×96 整图均与独立 RGBA 和 Alpha 对照逐字节一致，中心 48×48 局部重放均差为零。两端各通过 88 项专项、26 项场景抽检和 35 项像素抽检。272 项 W3C Metal 记录与 41 份文字场景均与第 361 阶段一致，204 项匹配、68 项差异。macOS SVG 包 249 项和验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 363 阶段 · 引导线参考盒与文字起点

核查文字场景中的 text-align-04-b、text-path-01-b 和 text-path-02-b，共 8 处 textPath 引用。目标图形没有单独声明变换原点。text-align-04-b 水平线从 (−5, 260) 到 (220, 260)，末端对齐的 29 个字形推进量合计 206.016，首字形 x=13.984，末端为 220。text-path-02-b 的平移作用于文字组。上述样本没有直接验证被引用图形的变换中心，不能据此归因现有像素差异。

独立场景以 x′=2x−p 推算横向两倍缩放的结果。填充框中心、视口百分比、方端描边左界、引导线 1em 四个原点依次为 44、48、16、16。引导线字号 16，文字字号 40。修复前五个字形起点为 68、88、72、60、40，修复后为 24、44、24、44、24。Metal 对照分别以校准后的数值、百分比、绝对距离移动 20 单位，直接按六个 12×20 矩形生成半透明蓝色预乘 RGBA。

隔离并行改动后，macOS 和 iPad 模拟器的 96×96 整图与独立 RGBA 和 Alpha 对照逐字节一致，中心 48×48 局部重放均差为零。两端各通过 89 项专项、26 项场景抽检和 35 项像素抽检。272 项 W3C Metal 记录与 41 份文字场景均与第 362 阶段一致，204 项匹配、68 项差异（含 22 项文字）。macOS SVG 包 250 项和验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 364 阶段 · 行高定位与横竖排基线核查

在 22 项文字差异中对照 text-align-02-b 和 text-align-06-b。横排字号 30，基线 0 与 70 经 7 和 −70% 偏移后为 −7 与 91。竖排字号 24，取两列相同字体与编号的数字 7，扣除列距 80 后横坐标差为 −23.8，符合 −0.7×24−7。上下标中的 s 和 u 同样扣除列距后相差 12.8，符合 24/3+24/5。未偏移的首尾 t 差为零。这些对照验证了相对位置，不能证明与参考图字面一致。

41 份文字场景的源文件均未使用显式行高和 lh。独立组合场景复现了 SVG 文字定位丢失行高的问题。修复前三行横坐标分别为 (10,30)、(8,36)、(20,50)，基线为 31、60、90。修复后按 (20,40)、(8,48)、(16,44) 和基线 26、58、90 构造六个 12×20 矩形，直接核对透明背景上预乘蓝色和 Alpha 均为 128 的像素。

隔离并行改动后，macOS 与 iPad 模拟器的 96×96 整图与独立 RGBA 和 Alpha 对照逐字节一致，中心 48×48 局部重放均差为零。两端各通过 90 项专项、26 项场景抽检和 35 项像素抽检。272 项 W3C Metal 记录和 41 份文字场景均与第 363 阶段一致，204 项匹配、68 项差异。macOS SVG 包 251 项与验收脚本 5 项通过。参考图、基线和阈值未改。

### 第 365 阶段 · 字体选面与连字覆盖率

复核 22 项文字差异中的 text-fonts-02-t 和 text-fonts-202-t。两例各有九行字重从 100 到 900 的数字，每例共 27 个字形，测试环境均记录为 Noto Serif Regular，字号 30，推进量 16.77，三列横坐标为 360、376.77、393.54。相同的字面记录和数字推进量不足以判定字重外观。41 份文字场景均未声明 font-variant-ligatures，因此不把这些官方差异归因于本轮修复。

独立 Metal 对照按确定的矩形几何生成 96×96 预乘 RGBA。前两行分别由样式表和 use 宿主禁用连字，墨迹横向覆盖 [28,40) 和 [48,60)。第三行 tspan 恢复连字，覆盖 [32,64)。各行墨迹高 20，蓝色和 Alpha 均为 128，间隙和背景透明。

隔离并行改动后，macOS 与 iPad 模拟器的 96×96 整图与独立 RGBA 和 Alpha 对照逐字节一致，中心 48×48 局部重放均差为零。两端各通过 91 项专项测试、26 项场景抽检和 35 项像素抽检。272 项 W3C Metal 记录和 41 份文字场景均与第 364 阶段一致，204 项匹配、68 项差异（含 22 项文字）。macOS SVG 包 252 项、CSS 包 38 项与验收脚本 5 项通过。本阶段未改参考图、基线和阈值。

### 第 366 阶段 · 字宽选面与文字像素差异

按第 365 阶段的 22 项 font-layout 差异检查文字场景。8 项只记录 SVG 轮廓字体，14 项还出现宿主字面。text-fonts-02-t 与 text-fonts-202-t 使用的测试字体清单只含 Noto Serif Regular 这一个 Noto Serif 字面。22 份主 SVG 均未显式声明 font-stretch，外部字体资源中显式字宽均为 normal。不能将这批差异归因于字宽选择。

独立场景复现了同族 SVG 轮廓字体忽略字宽的错误。按三个字面的推进量和矩形轮廓手算 96×96 预乘 RGBA，三行墨迹横向分别为 [38,54)、[42,50)、[34,58)，纵向分别为 [6,26)、[38,58)、[70,90)。墨迹蓝色和 Alpha 均为 128，其余通道及背景为零。整图逐字节比较，另查中心 48×48 的局部重放。

隔离并行渲染改动后，macOS 和 iPad 模拟器各通过 92 项专项测试、26 项场景抽检与 35 项像素抽检。新场景整图 RGBA 和 Alpha 与手算一致，局部重放与整图裁切逐字节相同。两端 272 项 W3C Metal 记录与 41 份文字场景逐项一致，与第 365 阶段相比未变，204 项匹配、68 项差异。macOS SVG 包 253 项、CSS 包 38 项和验收脚本 5 项通过。本阶段未修改参考图、基线和阈值。

### 第 367 阶段 · SVG 字偶距与居中锚点

在 22 项 font-layout 差异中，text-align-04-b 引用的 SVGFreeSansBold 使用字形名列表。独立读取字体表核对 y=180 行。常规段 5113 减去 te 的 14 和 ex 的 27，得到 5072。粗体段 5334 减去 ts、sp、an 各 10，得到 5304。按字号 16 换算，总推进量为 166.016，居中起点为 220 − 166.016 / 2 = 136.992。原场景断言和显式坐标对照漏算了粗体的 30 个单位，已同步校正，保留 1e−8 坐标容差与逐字节像素检查。

另按矩形几何生成 96×96 预乘 RGBA。每个字形宽 8、高 20，三行起点分别为 (30,46)、(26,50)、(28,48)，基线为 26、58、90。墨迹蓝色与 Alpha 均为 128，背景透明。整图与手算结果逐字节比较，中心 48×48 局部重放与整图裁切比较。

隔离并行改动后，macOS 和 iPad 模拟器各通过 93 项专项测试、26 项场景抽检与 35 项像素抽检。整图与局部重放误差均为零。两端 272 项 W3C Metal 记录和 41 份文字场景一致。与第 366 阶段相比，text-align-04-b、text-fonts-203-t、styling-css-05-b 的均差分别从 3.421622、2.208150、1.970829 降至 3.377536、2.085339、1.736309，Alpha 均差与超差比例均下降，其余 269 项记录未变。仍为 204 项匹配、68 项差异，含 22 项文字差异。macOS SVG 包 255 项与验收脚本 5 项通过。未改参考图、基线或像素阈值。

### 第 368 阶段 · 分色文字的字偶距与覆盖率

复核 22 个 font-layout 差异，8 例包含 tspan，其中 7 例存在未指定绝对 x、y 的片段。text-align-04-b 的粗体边界含空格且字重变化，text-path-01-b 将 Te 与 x 分色并改变 dy，但字号 36 的路径文字在当前环境中选用 Amiri Regular，不能用 SVG 轮廓字体的字偶表直接解释。

独立构造 96×96 的 SVG 轮廓字体场景。修复前分色 AB、BA 与禁用 kerning 的 AB 均从 28、48 起笔。按各行居中锚点 48 和实际字偶表手算，三行横坐标应为 (30,46)、(26,50)、(28,48)。A 为蓝色、B 为红色，矩形墨迹各宽 8、高 20，基线 26、58、90。预乘颜色的有效通道和 Alpha 均为 128，其余为零。整图按字节对照独立数组，中心 48×48 局部重放按字节对照整图裁切。

首次试验也跨越了显式基线重置。text-align-02-b 的末行在蓝色 te 与后续 xt 之间错误套用了 e/x 的 27 单位调整，字号 30 下 x 和 t 提前 0.81 像素，均差从 4.233148 升到 4.260515，原来的显式 dy 对照也检测到 666 个通道值不一致。本阶段只处理不带这些定位指令的片段，保留原有坐标断言与独立对照。

隔离并行改动后的最终验证中，macOS 和 iPad 模拟器各通过 94 项专项测试、26 项场景抽检与 35 项像素抽检。分色场景整图 RGBA 与 Alpha、局部重放均为零误差。两端的 272 项 W3C Metal 结果与 41 份文字场景均与第 367 阶段一致，204 项匹配、68 项差异（含 22 项文字）。macOS SVG 包 257 项与验收脚本 5 项通过。本阶段未修改参考图、基线或阈值。

### 第 369 阶段 · 文字装饰相对长度的场景与像素对照

核查 22 项 font-layout 差异的主 SVG。text-deco-01-b 和 text-text-03-b 使用文字装饰，均未显式指定装饰厚度或下划线偏移。独立场景发现 SVG 生成装饰路径时固定使用 16 作为根字号，且继承的装饰长度会随子片段字号重新求值。修复位于场景构建阶段，Metal 沿用原有绘制路径。

独立生成 96×96 预乘 RGBA 对照。三个基线为 16、48、80，字形从 x=40 起向右覆盖 8、向上覆盖 8。装饰横向覆盖 [40,56)，纵向覆盖各基线以下 [6,10)。蓝色与 Alpha 均为 128，其他通道和背景为零。整图按字节对照手算结果，中心 48×48 的局部重放与整图裁切逐字节比较。

隔离并行改动后，macOS 与 iPad 模拟器各通过 95 项专项测试、26 项场景抽检和 35 项像素抽检。独立整图与局部重放均为零误差。两端 272 项 W3C Metal 记录和 41 份文字场景均与第 368 阶段一致，204 项匹配、68 项差异（含 22 项文字）。macOS SVG 包 259 项和验收脚本 5 项通过。本阶段未修改参考图、基线或阈值。

### 第 370 阶段 · 显式装饰色与字形透明度的独立对照

复核 22 项 font-layout 差异。text-deco-01-b 和 text-text-03-b 声明了文字装饰，均未指定显式装饰色或 from-font。独立场景复现的错误位于 SVG 场景构建，不能用来解释这两项固定参考图差异。

独立构造 96×96 预乘 RGBA。三行基线为 16、48、80，第三行通过 use 引用。蓝色字形覆盖 [38,48) 和基线上方 10 行，红色下划线覆盖 [38,58) 和基线下方 [4,8)。首尾两行字形不透明，线条半透明，中间一行相反。有效颜色通道与 Alpha 分别取 255 或 128，其余字节为零。整图与手算数组逐字节比较，中心 48×48 局部重放与整图裁切逐字节比较。

隔离并行改动后，macOS 和 iPad 模拟器各通过 96 项专项测试、26 项场景抽检和 35 项像素抽检。独立 RGBA 与 Alpha 整图对照和局部重放均为零误差。两端 272 项 W3C Metal 结果和 41 份文字场景与第 369 阶段逐项一致，204 项匹配，68 项差异，其中 22 项涉及文字。macOS SVG 包 261 项和验收脚本 5 项通过。本阶段未修改参考图、基线或像素阈值。

### 第 371 阶段 · 跨片段下划线闭合边的独立验证

从 text-deco-01-b 第四行提取相邻 tspan 改变字形画刷、继续使用父级下划线的场景。独立轮廓字体每字推进 20，基线 40，下划线中心 48，厚度 6。修复前在 x=38 和 58 形成额外的闭合边。SVG 场景现生成一个从 (18,45) 到 (78,51) 的矩形，Metal 无需改动。

独立构造 96×96 预乘 RGBA 数组。三个 10×10 字形的左上角分别为 (18,30)、(38,30)、(58,30)，红、蓝、红通道和 Alpha 均取 128。宽 2 的绿色描边外框为 [17,79) × [44,52)，内框为 [19,77) × [46,50)。外框与内框之差为不透明绿色，内框为半透明蓝色。整图与数组逐字节一致，中心 48×48 局部重放与整图裁切逐字节一致。

隔离并行改动后，macOS 和 iPad 模拟器各通过 97 项专项测试、26 项场景抽检与 35 项像素抽检。两端 272 项 W3C Metal 记录和 41 份文字场景均与第 370 阶段相同，204 项匹配，68 项差异，其中 22 项涉及文字。text-deco-01-b 均差仍为 2.155210，超差像素比例 6.0185%，独立复现的问题未解释该固定图差异。macOS SVG 包 262 项及验收脚本 5 项通过。未改参考图、基线或阈值。

### 第 372 阶段 · 嵌套 tspan 的上下划线与透明内部像素对照

复核 22 项 font-layout 差异，仅 text-deco-01-b 和 text-text-03-b 声明文字装饰。两者均未使用上划线。独立场景复现了 SVG 轮廓字体上划线度量缺失及仅描边的装饰线在片段内部重复闭合，修复位于场景构建层，未改变 Metal 栅格化。

独立构造 96×96 预乘 RGBA。三个 10×10 字形从 (18,38)、(38,38)、(58,38) 开始，依次为不透明红、蓝、红。两条线中心分别为 28 和 56，记作 c。外框 [17,79) × [c−4,c+4) 减去内框 [19,77) × [c−2,c+2) 后，绿色与 Alpha 均为 128。框内透明，片段交界处不得新增竖边。两端整图均与手算值逐字节一致，中心 48×48 局部重放与整图裁切逐字节一致。

隔离并行改动后，macOS 和 iPad 模拟器各通过 98 项专项测试、26 项场景抽检和 35 项像素抽检。两端 272 项 W3C Metal 结果和 41 份文字场景均与第 371 阶段逐项相同，204 项匹配，68 项差异，其中 22 项涉及文字。macOS SVG 包 264 项及验收脚本 5 项通过。未修改参考图、基线或阈值。

### 第 373 阶段 · 跨片段删除线前景顺序与像素对照

复查 22 个 font-layout 差异，只有 text-deco-01-b 和 text-text-03-b 使用删除线，两处删除线文字均不含嵌套 tspan。两项均差分别为 2.155210、2.781685。独立复现的跨片段闭合边问题位于 SVG 场景层，未消除这两项固定图差异。

独立构造 96×96 预乘 RGBA。三个 10×12 半透明字形左上角为 (18,36)、(38,36)、(58,36)，依次用红、蓝、红通道和 Alpha 值 128。最后用不透明绿色覆盖 [17,79) × [39,45) 减去 [19,77) × [41,43) 的区域。该对照同时检查 x=38 和 58 处没有额外竖边、空心部分保留底色、前景横边覆盖后两个字形。两端整图与手算数组、中心 48×48 局部重放与整图裁切均逐字节一致。

隔离并行改动后，macOS 和 iPad 模拟器各通过 99 项专项测试、26 项场景抽检与 35 项像素抽检。两端 272 项 W3C Metal 记录和 41 份文字场景均与第 372 阶段相同，204 项匹配，68 项差异，其中 22 项涉及文字。macOS SVG 包 265 项和验收脚本 5 项通过。未修改参考图、基线或像素阈值。

### 第 374 阶段 · 重叠字形反向画刷顺序

复核第 373 阶段剩余 22 项文字差异，均差最大的 text-text-08-b 使用默认顺序，均差 24.438。22 项均未指定 paint-order。沿第 342 阶段的双画刷场景，独立复现了普通文字先描边后填色时的跨字形遮挡错误。录制器读取 SVGTextLayout 的 strokeBeforeFill 标志，为每个字形依次录制描边和填色后再处理下一字形。两次绘制共用该字形的 TextBlob，保留原始组透明度与字形变换。默认顺序仍用每字形一次双画刷录制。

独立计算 96×96 预乘 RGBA。两字形左端为 26、35，填色区各宽 18，纵向范围 [33,51)。按顺序将各自外扩 2 像素的矩形涂绿，再将内部填蓝。最后对合成结果应用一次 0.5 组透明度。修复前首个差异位于 (33,33)，绿色为 0，期望 128。修复后两端整图与手算结果、中心 48×48 局部重放与整图裁切均逐字节一致。

隔离并行改动后，macOS 和 iPad 模拟器各通过 100 项专项测试、26 项场景抽检和 35 项像素抽检。两端 272 条 W3C Metal 记录和 41 份文字场景与第 373 阶段逐项一致，204 项匹配，68 项差异，其中 22 项为文字。macOS SVG 包 266 项和验收脚本 5 项通过。参考图、基线和像素阈值未变。

### 第 375 阶段 · 重叠字形非缩放描边的独立合成

第 374 阶段的 22 个 W3C 文字差异样本均未指定 non-scaling-stroke。独立场景发现整段合并非缩放描边时，半透明交叠只覆盖一次，整段填色与描边的先后顺序也会造成相邻字形遮挡错误。录制时按字形下标提取矢量区间，使用父变换与当前变换的组合确定设备空间画笔。逐字形执行默认或反向顺序，填色沿用原字形位置。空区间跳过描边，保留填色，检查区间单调性、总长度和字形数。

将两个字形放大两倍，独立按设备空间方形 [26,44) × [33,51) 和 [35,53) × [33,51) 计算预乘 RGBA。4 像素笔宽向内外各扩 2。仅描边时使用两个普通矩形作第二份对照，半透明纯色入笔为 128/255，两次源覆盖的绿色和 Alpha 均为 192。首轮手算直接使用 0.5 得到 191，改按八位画刷源覆盖公式计算，保留逐字节断言。修复前重叠处为 128。双画刷场景逐个覆盖蓝色内部和绿色边框，合成完整文字后再施加一次 0.5 组透明度。

隔离并行改动后，macOS 和 iPad 模拟器各通过 101 项专项测试、26 项场景抽检与 35 项像素抽检。三种绘制顺序与独立矩形对照均通过，整图 RGBA 和中心 48×48 局部重放均为零误差。两端 272 条 W3C Metal 记录和 41 份文字场景与第 374 阶段逐项相同，204 项匹配，68 项差异，其中 22 项为文字。macOS SVG 包 267 项和验收脚本 5 项通过。未修改参考图、基线或像素阈值。
