# SVG · 静态 SVG 解析与场景

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**状态**　沿用[共享层的平台与依赖约定](../GraphicsCore/DESIGN.md)。覆盖独立文档和[书内 SVG](../EBook/DESIGN.md#书内-svg)。首版处理静态内容，禁用脚本、动画、网络及任意文件读取。

## 从文档到像素

宿主提供字节、来源与限制。解析建立只读文档和引用清单。宿主核准资源并绑定修订后，以视口、样式环境和文字服务生成场景。场景包含可重放的命令、局部定义、交互几何和资源依赖。系统绘制、Metal 录制及命中共享同一个场景。重放只消费已解析的值。

| 变化 | 最小重建范围 | 必须保留 |
| --- | --- | --- |
| 来源或 XML 字节改变 | 文档、引用清单和派生场景 | 新来源的授权边界 |
| 视口、继承样式、字体回退或图片修订改变 | 依赖它的场景及输出 | 不受影响的文档和资源 |
| 仅滚动、局部脏区或显示倍率改变 | 输出变换、设备资源或受影响区域 | 文档、场景、文字来源与命中顺序 |

[模块与产品](#模块与产品) · [实例与坐标](#实例与坐标) · [系统绘制](#图片与-metal-绘制) · [Metal 录制](#metal-录制) · [冻结接口](#冻结接口) · [验收](#功能验收) · [实施进展](IMPLEMENTATION.md#实施进展)

## 模块与产品

| Target / 产品 | 直接依赖 | 负责 |
| --- | --- | --- |
| SVG | GraphicsCore、[CSS](../CSS/DESIGN.md)、Foundation、XML 解析服务 | 不可变文档、场景与绘制访问接口 |
| SVGHBText | SVG、GraphicsCore、GraphicsCoreHB | HarfBuzz 塑形与位图资源解码 |

SVG 内部按 SVGCore（XML、ID、引用）、SVGGeometry（路径、变换、viewBox）、SVGStyles（样式、画刷）、SVGText（文字收集、定位和轮廓）、SVGRendering（场景与交互几何）划分目录。核心不接触 CGContext、CGPath、Metal、书包或页面调度。[MVG](../MVG/DESIGN.md) 内的适配器读取场景，不向本包注册全局设备。两端共享同一份场景，后端不得再次解析 XML、匹配选择器或调整字形位置。

## 生命周期与安全

1. XML 解析保留节点顺序和命名空间。受限的本地字面实体经过预检和配额核算，外部实体解析保持关闭。拒绝脚本和事件属性。ID 引用按文档隔离，use 在源文档树上匹配选择器，按实例继承宿主的计算样式。目标缺失、不可实例化或指向当前展开链时，该次 use 为空。不同实例可重复使用同一定义。
2. source 是不透明基址。references 列出待宿主处理的引用。默认仅允许片段与受限内嵌资源。书内适配器规范化并校验基址和路径后提供只读资源表，键为相对于 source 规范化后的完整引用，嵌套资源按各自基址解析，禁止越出书包。资源先异步预取，场景构造不做 I/O。链接作为命中结果返回，不自动打开。
3. 先确定视口，按宽高、viewBox 比例及既有 300×150 缺省规则处理独立文档，再解算 preserveAspectRatio、嵌套视口和媒体条件。百分比使用属性对应的视口或对象包围盒。CSS 渐变函数由 CSS 解释，SVG 渐变节点、href 继承和坐标映射归 SVG。
4. 文字由注入的服务定位。需要文字而无服务时明确失败。SVGTextProvider 返回含共享 TextBlob 和同一映射几何的 SVGTextLayout，以实际 FontID 绑定 FontResources。系统回退字体也在定位后封存，禁止从图片资源表或名称重建字体。服务依据字形簇应用逐字定位、基线、锚点和路径切向旋转，返回最终几何。服务返回的 mapping.coverage 必须等于 request.input，来源沿用原域和请求单位，命中与两个后端共用最终变换。隐藏节点保留选择器位置，命中按裁剪后的可交互几何和逆绘制顺序计算。出版物位置映射由 EBook 保存。
5. 默认独立入口对输入和规范化后的 XML 分别应用 16 MiB 上限，XML 和引用各 96 层、节点与绘制访问各 10 万，图片合计不超过 16 Mi 像素。书内路径同时受章节预算约束。图案展开、离屏像素及滤镜中间结果计入预算，分配前检查乘加溢出。长循环检查取消，失败不发布部分场景。
6. 文档缓存绑定来源与内容修订。场景键另含视口、样式与继承环境、资源和字体修订、文字服务版本。仅改变显示倍率复用场景，设备纹理按倍率另存。上层持有缓存和资源租约，场景不持有服务或上下文。

## 解析与样式

- [文档](Sources/SVG/SVGCore/Document.swift) 和 [XML](Sources/SVG/SVGCore/XML.swift) 解析静态文档，保留元素次序、命名空间、ID、文本及相对资源引用。UTF-8、声明为 US-ASCII 的文本和声明为 Windows-1251 的文本统一进入 UTF-8 解析流程。引用以原始 source 为基址，按发现顺序去重。解析时不解码图像，不主动打开链接。拒绝外部实体、参数实体、脚本、动画、事件属性、处理指令和未授权的外部资源。XML 深度默认 96，显式配置最多 256。
- [XML 子树隔离](Sources/SVG/SVGCore/XML.swift) 接受 SVG 命名空间及无命名空间的独立文档。拒绝外来根元素。外来子树及显式 SVG 根下重置为空命名空间的子树不产生节点、文字、ID、样式或资源引用。跳过时仍核算 XML 深度、节点访问和属性上限，并检查脚本、事件属性及处理指令。
- 重复 ID 按文档顺序取首个定义解析引用。后续同名元素仍参与样式匹配和绘制，命中与无障碍实例改用其文档路径键。空 ID 和以斜线开头的 ID 仍报错。
- 文档中的 path 在首个无效参数组前停止，保留此前完整段。若椭圆弧分解失败，撤销该弧已追加的曲线。polygon 和 polyline 逐对读取坐标，遇到残缺或非法数据时保留完整点对，polygon 仍闭合。独立 pathData 接口保持严格，textPath 在语法错误前已有完整绘制段时保留前缀，否则沿用引用回退。配额超限和取消继续上抛。包内 SVGDocument.recovery 只记录截断几何、重复 ID 和跳过子树的次数，不保留原始错误内容。
- [双精度路径](Sources/SVG/SVGGeometry/Path.swift) 和 [变换](Sources/SVG/SVGGeometry/Transform.swift) 从 MVG 实现提取，改用 PathElement2D 和 Geometry64。支持相对和绝对命令、隐式重复、控制点反射和椭圆弧。每段弧最多 90°，以三次曲线表示。文档只解析一次 path、polygon 和 polyline。矩形、圆角、圆、椭圆及线段按用户视口解析百分比。长度采用 CSS 的严格求值入口，纯数值按 SVG 用户单位解释。独立文档优先使用指定视口，然后按绝对尺寸、viewBox 比例和 300×150 缺省值计算。嵌套 svg 支持坐标映射，按视口裁剪溢出内容并同步约束命中。
- [基础形状容错](Sources/SVG/SVGGeometry/Shapes.swift)在宽高无效或非正时省略该矩形。非法或负圆角视为 auto，先借用有效的另一轴半径，再分别按矩形半宽、半高钳制。显式零半径生成直角矩形。椭圆缺失或非法的单轴半径借用另一轴，圆和椭圆没有正半径时省略。非法位置采用零，有限负坐标继续作为位置使用。省略形状时，在建立其滤镜等合成效果之前退出，场景遍历继续绘制其他图形。根视口和路径预算独立校验。[SVG 2 几何属性](https://www.w3.org/TR/SVG2/geometry.html) · [SVG 2 基本形状](https://www.w3.org/TR/SVG2/shapes.html)
- [形状字体环境](Sources/SVG/SVGGeometry/ShapeLengths.swift)沿场景的继承链解析字号、字体与行高。em 和 lh 使用当前元素，rem 和 rlh 使用文档根元素。ex 和 cap 读取字体度量，ch 和 ic 分别使用 `0` 和 `水` 的字形推进。无塑形提供器或无法取得度量时采用字体相对回退。每个形状只解析一次字体环境，按需在同一形状内复用测量结果。形状和被 textPath 引用的基本图形使用相同的几何求值入口。[CSS Values 4 字体相对单位](https://www.w3.org/TR/css-values-4/#font-relative-lengths)
- [基础场景](Sources/SVG/SVGRendering/Scene.swift) 将原始元素树交给 SVG profile 的 CSSCascade，按宿主表、内嵌样式表、表现属性和行内样式计算物理几何、纯色填充及描边。每次构建场景按当前视口筛选 style 的 media 条件。局部 use 实例保留独立作用域和实例链。遍历用显式栈跟踪祖先和子节点游标。当前链上的循环 use 在预留绘制组前跳过。未知元素的子树不直接绘制，同文档的有效后代仍可由 ID 实例化。定义中固定几何的 PathMeasure 在单次场景内复用。支持组透明度、填充命中、链接及图形的 title 和 aria-label 边界。命中尚未覆盖描边和完整 pointer-events 规则。
- [条件处理](Sources/SVG/SVGCore/Conditions.swift) 在构建场景时读取一次系统首选语言，并传给嵌入的 SVG 子文档。`systemLanguage` 接受逗号分隔的标签，复用 CSS 的 BCP 47 校验与别名规范化，并以首选语言作为完整子标签前缀。静态引擎拒绝任何显式 `requiredExtensions`，旧式 `requiredFeatures` 只接受 BasicStructure、Structure、ConditionalProcessing 和 Shape，空列表或含任一未支持的特性均不通过。`switch` 按文档顺序选择首个符合条件的可绘制子元素，保留组样式、变换、命中及无障碍语义。选中的元素若被 display 或 visibility 隐藏，后续分支仍跳过。检查过的候选计入访问预算。图形、文本片段及定义内的可绘制子节点同样检查条件，`defs`、`clipPath` 和渐变定义自身不参与筛选。裁剪路径中的 `switch` 不产生几何。公开场景入口沿用原签名，固定语言的入口仅供测试。[SVG 2 条件处理](https://www.w3.org/TR/SVG2/struct.html#ConditionalProcessing) · [SVG 1.1 特性标识](https://www.w3.org/TR/SVG11/feature.html)
- [样式表](Sources/SVG/SVGStyles/StyleSheets.swift) 仅从宿主提供的只读表展开 UTF-8 CSS 的 @import。相对路径按每层表的书内基址归一化，拒绝越界、绝对地址、百分号编码、查询和片段。每场景最多 256 次导入，每次计入累计导入字节预算（上限为 inputBytes），CSS 另行限制递归和规则数量。场景间不共享解析缓存。
- [渐变](Sources/SVG/SVGStyles/Gradient.swift) 支持局部 linearGradient、radialGradient、href 与 xlink:href。每次从实际引用的渐变出发，就近选取公共属性、同类坐标和首组直接色标。模板目标缺失、类型错误或即将重复访问同一定义时停止继承，保留已取得的属性和色标。外部模板继续受资源限制。定义沿原始祖先链计算变量、currentColor 与 stop 样式。色标偏移限于 0…1 且单调不减，最多 4096 项，非法偏移以零参与单调限制。单位或扩展模式非法时使用 objectBoundingBox 或 pad。语法无效的变换采用单位矩阵，合法但不可逆的变换和负半径使画刷不绘制。单色标与退化轴取末色，无色标或零面积对象框不绘制。定义访问与每次展开色标消耗场景访问预算。变换与扩展模式随定义缓存，坐标按每次使用时的对象框或用户视口求值，色彩空间支持 sRGB 和 linearRGB。
- [画刷](Sources/SVG/SVGStyles/Paint.swift) 将 CSS 渐变函数交给 CSS 求值。SVG 和 CSS 均产出 `GraphicsCore.Gradient`。透明度调整只更新色标，marker 重定位只更新 toUser，系统与向量后端读取相同定义。局部画刷缺失时采用显式备用色，未指定备用色时省略该绘制通道。越权引用与超限仍报错。填充和描边透明度分别乘入颜色或色标，整体透明度保留在外层组。paint-order 要求先描边时拆成有序命令，命中与无障碍仍按一个图形计算。symbol 仅由 use 实例化。引用 symbol 或 svg 时，use 显式指定的宽高分别覆盖对应尺寸，百分比按父视口解算，再按实例视口映射 viewBox。详见[第二阶段测试](Tests/SVGTests/GradientTests.swift)。
- 解析和场景展开分别独立计数，默认各限制 50 万个路径元素。大型图纸可同时显式指定输入字节和路径元素配额，路径元素上限为 400 万。单个变换列表最多 4096 项。透明组按逻辑视口的 RGBA8 大小累计预检，后端仍须按实际比例和格式独立核算。缺少对应服务的图片和文字显式失败。仅有基础图形时 definitions 与文字选区为空。

### 大型路径文档

- 普通 UTF-8 文档通过配额检查后直接进入解析器。仅带 DOCTYPE 的文档进入内部实体预检，重建仅包含已验证字面实体的子集。未限定的属性复用解析器字典，命名空间分离和事件属性检查仍逐项执行。
- 路径命令按 ASCII 字节分派。无指数、整数和小数合计不超过 15 位的十进制数用整数累积，分子和十进制分母都能精确表示为 Double，只在除法时舍入。更长的数和科学计数法交回原始字节转换，并保留非有限值拒绝及路径配额。
- 无生效样式表时，每个至少有 8 个子节点的父实例可按表现属性缓存最多 128 种无行内样式的 path 计算结果。缓存随遍历栈帧释放，不能跨 use 实例、父样式或视口复用。简单颜色的默认填描顺序可以复用已解析画刷。渐变、图案、标记及上下文画刷按当前几何重新绑定，命中、链接和操作预算仍按实例处理。

## 实例与坐标

定义标识定位 XML 节点，实例标识区分每一次展开。同一 symbol 经两个 use 引用时，路径数据可以共享，继承样式、视口裁剪、链接归属及最终变换分别求解。引用检查跟踪当前展开链，退出时弹栈。兄弟引用允许复用，递归回到链上节点必须终止，累计展开量仍计入预算。

例如将 100 × 50 的 viewBox 以 xMidYMid meet 映入原点为 (10, 20) 的 200 × 200 视口。统一倍率为 2，上下各留 50，局部原点映到 (10, 70)。slice 时倍率为 4，局部原点映到 (−90, 20)。剪裁矩形仍从 (10, 20) 开始。命中先验证各祖先裁剪，再逆映射到局部图元，奇异变换不得用单位矩阵替代。设备缩放只在输出边界应用一次。

- 嵌套 svg 与 symbol 默认裁剪到实例视口。viewBox 映射前的视口反算到局部坐标，绘制和命中使用相同范围。静态视口在两个轴上均允许 `overflow: visible` 或 `auto` 时显示溢出内容。symbol 可声明位置与内容参考点，各次 use 独立绑定宽高、参考点和裁剪。奇异变换下子树不可见且不参与命中。
- 基本图形及视口定位的百分比使用局部 SVG 用户坐标尺寸。CSS 视口长度使用文档初始视口，`vi` 和 `vb` 随计算后的书写模式选择轴。字形推进量和字号仍由图元的字体上下文提供。
- 图形与文字的 `stroke-width`、`stroke-dasharray`、`stroke-dashoffset` 共用场景长度解析器。描边参考盒、图案画刷的零宽判断和标记缩放均采用与绘制一致的线宽。百分比基于当前用户视口的归一化对角线，视口单位基于文档初始视口，逻辑轴遵循书写模式。混合表达式中的字体单位沿用声明处的字体度量。无字体提供者时，水平书写的 `ex` 与 `ch` 回退至半个 em。场景测试直接检查线宽，Metal 测试另用固定坐标和显式画笔对照覆盖率。
- [文字装饰](Sources/SVG/SVGText/Decorations.swift) 使用 CSS 求值结果，在定位后的基线上合并相邻水平字形簇，输出实线、双线、虚线、点线或波浪线矢量命令。装饰继承文字分组、裁剪和填充透明度，不产生新的原文或命中。下划线与上划线先于字形绘制，删除线最后绘制。虚线、点线与波浪线的展开计入场景段数预算。未显式指定的线宽和偏移按字号估算。

## 局部特效与命中

场景构建生成后端无关的命令流。以下引用限同一静态文档的片段。宿主控制外部 SVG 读取，Metal 输出见下文 Metal 录制。命令与定义按场景封存，实例键只在当前场景查找。不得把定义内容再作为顶层命令绘制。

- [图案](Sources/SVG/SVGRendering/Patterns.swift) 沿 href 链分别选取最近的属性和可绘制内容。循环、缺失或类型错误的本地模板引用终止继承，保留已经取得的属性和内容。单元内部再次引用活动定义时，该次应用选择画刷回退，单元中的其余内容继续绘制。tile 位于 patternUnits 坐标系，toUser 为单位映射与 patternTransform 的复合。patternTransform 的显式 transform-origin 通过表现属性与 CSS 层叠求值，在归一化对象框或当前用户视口中确定原点。无效单位使用初始值，x 和 y 失效时取零。缺失或非正宽高、无效 viewBox、不可逆的变换及退化的包围盒都使图案进入画刷回退。有 viewBox 时，先在单元映射到未变换用户空间后的尺寸上计算 preserveAspectRatio，再换回 tile 坐标，patternContentUnits 在此情形下不参与。其余内容按 patternContentUnits 映入 tile，内容原点随单元的 x 和 y 移动。后端裁切并重复单元，场景不按重复次数复制路径。描边图案使用独立的白色描边作为 alpha 蒙版，透明度只应用一次。[SVG 2 图案](https://www.w3.org/TR/SVG2/pservers.html#PatternElement) · [CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box) · [SVG 2 画刷回退](https://www.w3.org/TR/SVG2/painting.html#SpecifyingPaint)
- [use 上下文图案](Sources/SVG/SVGRendering/Scene.swift) 分别记录宿主的填充与描边图案。仅当本地图案可能依赖对象框时，先沿相同的实例展开和样式继承规则求子树几何范围。测量阶段复用绘制的包围盒合并逻辑，不生成绘制指令、命中或无障碍条目。消费画刷时在宿主空间求值并缓存。子元素通过宿主与自身之间的变换换算采样坐标，使相邻元素保持同一图案相位。嵌套 use 的显式上下文关键字继续引用原宿主，失效画刷的备用色也沿用原宿主的 currentColor。[SVG 2 上下文画刷](https://www.w3.org/TR/SVG2/painting.html#SpecifyingPaint)
- [裁剪与蒙版](Sources/SVG/SVGRendering/Effects.swift) 在子树完成后按变换过的子对象边界确定组包围盒。clipPath 子形状按 clip-rule 并集，嵌套裁剪取交集。裁剪不受填色、描边和透明度影响。命中将查询点逆变换到裁剪坐标。mask 默认使用亮度，支持 alpha 模式，maskUnits 定义区域，maskContentUnits 定义内容变换。蒙版像素和滤镜输出不参与命中。
- 裁剪引用的本地片段缺失或类型错误时，该次引用无效。循环裁剪仅省略指向当前展开链的引用，仍合成链上已展开的合法轮廓。`image` 和 `switch` 子节点不贡献轮廓。`clipPath` 的直属 `g` 也不贡献轮廓。仅在遍历裁剪子节点时跳过该组，保留后代 ID 供外部 `use` 引用。没有有效几何的合法 `clipPath` 产生空裁剪，作用于绘制与命中。外部裁剪引用仍受资源边界限制。[CSS Masking 裁剪路径](https://www.w3.org/TR/css-masking-1/#clipping-paths)
- [滤镜](Sources/SVG/SVGRendering/Filters.swift)统一解析 in、in2 和 feMergeNode 的输入。省略、未知或前向结果名均使用隐式输入，首步为 SourceGraphic，之后为当前原语前一步的结果。重名采用最近的前置定义。每个 URL 建立独立名称表。feBlend 依照原始顺序选择两个输入，支持 normal、multiply、screen、darken、lighten、color-burn 和 hue。
- SourceAlpha 和 BackgroundAlpha 保留原输入的 Alpha，RGB 为零。合成和合并可直接以 Alpha 视图读取原纹理。其他原语需要独立 Alpha 图时按源表面生成并复用。FillPaint 和 StrokePaint 使用目标元素计算后的纯色、渐变或图案填满滤镜区域，绘制坐标沿用目标元素的包围盒和局部用户空间。画刷为 none 时产生透明输入。
- [背景输入](Sources/SVG/SVGRendering/Scene.swift)从最内层的 enable-background: new 或 isolation: isolate 开始，按绘制顺序重放已完成的兄弟节点，应用坐标变换和背景访问区域。尚未完成的祖先合成、当前目标和后续兄弟不进入快照。无可用背景或背景范围无效时提供透明黑。渲染端用滤镜区域裁剪输入，并与其他滤镜表面共享预算。
- feComponentTransfer 按 RGBA 顺序编译 feFuncR、feFuncG、feFuncB、feFuncA。同一通道取最后一项，缺失、未知类型或空表按 identity 处理。linear 使用 slope、intercept，gamma 使用 amplitude、exponent、offset，缺省值分别为 (1, 0) 和 (1, 1, 0)。带单位的非法系数按该参数的缺省值处理。table 在相邻条目间线性插值，discrete 将 [0, 1] 等分成与条目数相同的区间，右端点取末项。单项表为常量。四通道有效表合计最多 1,000 项，超限拒绝构建。四个通道共享一个原语预算，沿用普通步骤的输入限制和输出裁剪。
- feMerge 按文档顺序读取 feMergeNode，后者覆盖前者。每个节点使用与其他原语相同的输入解析规则。缺省和未解析的结果名读取进入 feMerge 前的结果，首步使用原图。所有输入在展开前绑定。空合并输出透明黑，无裁剪的单个彩色输入直接复用已有表面。显式子区域按 primitiveUnits 解析，仅在最终输出时裁切。后续步骤可按 result 引用完整合并结果。
- 每个 feMergeNode 消耗一次跨 URL 和 CSS 共用的 64 步配额，空合并消耗一次。单输入步骤重新选择已有表面时，引用本身不另计绘制步骤或表面。节点遍历仍受场景工作量限制。
- feComposite 支持 over（默认）、in、out、atop、xor 和 arithmetic。in 和 in2 分别解析，可读取本段结果、内建输入及其 Alpha 视图。跨段只传递上段输出，命名结果不跨段。合成占一个原语，保留原图引用不额外占用原语配额。显式子区域按 primitiveUnits 求值，与滤镜区相交后在下一步采样前裁切。
- feFlood 通过 CSS 层叠解析 flood-color 和 flood-opacity，默认黑色和 1，显式 inherit 与 currentColor 由定义树解析。首步填色且不再需要原图时，直接用矩形替换组内绘制命令，保留原图命中和无障碍信息。未指定的子区域分量沿用滤镜区域，显式分量按 primitiveUnits 解析后与滤镜区域相交。纯偏移链逐步裁切并折叠为矩形。退化的滤镜区域不生成像素。
- 保留 SourceGraphic 或已有中间结果时，sRGB 填色用常量 4×5 矩阵记录颜色，随步骤保存填色子区域。后端在透明表面内只填充相交区域，零位移步骤引用原表面。此路径尚不支持非 sRGB 填色。普通链按每步显式子区域裁剪，高斯模糊还使用所选输入的子区域补齐省略的分量。包含 feTile 的链继续传播各输入的子区域。
- feColorMatrix 统一编译为作用于非预乘 RGBA 的行主序 4×5 矩阵。未知类型使用初始类型 matrix。matrix 数列缺省、非法或长度不为 20 项时使用单位矩阵。saturate 使用 0 到 1 的系数，非法或越界值按初始值 1 处理。hueRotate 以度为单位，按 360 度取余后计算，默认 0。luminanceToAlpha 将 RGB 清零，以 0.2125、0.7154、0.0721 加权原始直通道生成 Alpha。显式矩阵系数仍受后端可表示范围限制。
- feOffset 与 feDropShadow 的 dx、dy 按数值解析，带单位或百分比时逐轴使用初始值，分别为 0 和 2。primitiveUnits 为 objectBoundingBox 时横向乘对象宽度，纵向乘对象高度。CSS 函数的长度解析独立保留。
- feDropShadow 默认偏移 (2, 2)，stdDeviation 默认 2，可指定两个非负数分别控制两轴。非法或负值时省略模糊步骤。flood-color 默认黑色，支持 currentColor，颜色自身的 Alpha 与 flood-opacity、输入像素的模糊后 Alpha 相乘。使用滤镜区域裁剪，沿用单输入步骤的 in 和 result 约束，命名结果指向合成后的整层。模糊和最终合成遵循 color-interpolation-filters，常量着色矩阵始终以 sRGB 解释颜色。使用通用原语子区域裁剪，投影色限于 sRGB。
- feMorphology 默认 erode，operator 为 dilate 时执行膨胀。radius 接受一个或两个非负数，单值用于两轴，按 primitiveUnits 分轴换算，再乘实际离屏倍率并向下取整。无效、负数或缺省半径保留输入和结果索引。零半径轴跳过。矩形窗口含中心和两侧端点，区外视为透明黑，在指定插值空间内对预乘 RGBA 独立取最小值或最大值。沿用单输入步骤的引用与子区域裁剪规则。
- feGaussianBlur 的 stdDeviation 接受一或两个非负数，按 primitiveUnits 换算。单值同时用于两轴，缺失、空值、非法数列、负值或两轴均为零时传递输入，结果名仍可引用该步骤。跳过零值轴，两轴均为零时保留原结果索引。edgeMode 目前仅支持 none，区域外按全透明处理。解预乘并转换 RGB 后重新预乘，两个方向对颜色和 Alpha 使用相同权重，最后一次卷积结束才转换回工作空间。
- [矩阵卷积](Sources/SVG/SVGRendering/Convolution.swift)支持非方形核、目标点、divisor、bias 和 preserveAlpha。默认 order 为 3×3，目标点取各轴中点。解析时将核旋转 180 度并按除数归一化。零或缺省 divisor 使用补偿求和，零和核的默认除数为 1。无效 order、越界目标点或核长度不匹配时传递输入，仍可命名结果并裁剪子区域。超过 256 个核项会触发预算限制。
- edgeMode 支持 duplicate、wrap 和 none。循环边缘可跨越多次输入周期。缺省 kernelUnitLength 使用一个离屏像素，显式距离按 primitiveUnits 映射并以双线性插值读取输入。卷积在 color-interpolation-filters 指定的空间执行。preserveAlpha 为 false 时卷积预乘 RGBA，为 true 时卷积非预乘 RGB 并保留原像素的 Alpha。两个后端在保存结果前裁剪子区域，并按实际像素数和采样数检查工作量。
- [湍流滤镜](Sources/SVG/SVGRendering/Turbulence.swift)使用 SVG 1.1 的种子序列和四通道梯度表生成 turbulence 或 fractalNoise。seed 向零取整后按算法归一化，同一场景内按种子复用梯度表。baseFrequency 的单值用于两轴，按 primitiveUnits 映射采样坐标。stitchTiles 为 stitch 时将每轴频率调整到原语平铺范围内的整数周期，各倍频层保持同一平铺边界。周期取自裁剪前的原语平铺范围。边缘像素在可见部分的中心采样，按覆盖面积调整透明度。
- feTurbulence 独立生成像素，支持命名结果和逐步指定的 color-interpolation-filters。负频率或负倍频层数输出透明。零层数的 fractalNoise 输出各通道为 0.5 的直通值，再按工作空间转换并预乘。每个种子的梯度表按 9 KiB 计入场景预算，倍频层数最多 9，采样坐标受格点精度限制，两个后端都按离屏像素数和层数检查 6,400 万像素层的工作量上限。
- [feTile](https://www.w3.org/TR/filter-effects-1/#feTileElement)按所选输入原语声明的子区域确定平铺原点和周期。含 feTile 的滤镜链保留命名结果的子区域，普通步骤继承所引用输入的区域，多输入步骤取并集。feOffset 平移内容后仍裁剪到自身的子区域。feTile 的输出默认覆盖整个滤镜区域，显式子区域按 primitiveUnits 换算后与滤镜区域求交。输入或输出为空时得到全透明结果。
- 混轴变换下，若能证明平铺输入是经单次平移和裁切的矩形 feFlood，且输出无需额外蒙版、裁剪、组透明度和混合，场景层按原语声明周期展开为一条复合路径。平移前后分别与有效子区域求交，避免离屏平移取整和仿射放置时二次采样。展开上限为 512 格，扣除已计费的首个矩形后按实际路径元素数记账。超过上限、预算不足或无法证明等价时保持离屏路径。详见 [MVG 第 309 阶段](../MVG/IMPLEMENTATION.md#第三百零九阶段--仿射平铺的解析面积与原样重绘)。
- 走离屏路径时，Metal 后端按设备像素中心回绕并读取同一中间表面，保留源图预乘颜色和透明内容。目标边缘用像素的有效面积计算覆盖率。重复采样时按源子区域的像素覆盖率恢复格内样本，避免在分数像素周期的接缝处反复叠加边缘透明度。单个滤镜步骤只分配一张受预算约束的输出表面，额外裁剪与命名结果继续使用现有的滤镜步骤预算。
- [照明滤镜](Sources/SVG/SVGRendering/Lighting.swift) 支持 feDiffuseLighting 和 feSpecularLighting。按文档顺序取首个 feDistantLight、fePointLight 或 feSpotLight，缺省光源输出透明。lighting-color 由 CSS 层叠解析，默认白色，光源取颜色分量。点光与聚光坐标按 primitiveUnits 转换，Z 使用包围盒的归一化对角线换算。显式 kernelUnitLength 按滤镜单位映射，缺省使用离屏图像相邻像素。
- 两个后端使用 Alpha 高度图的 Sobel 法线，按可用邻居修正边缘与角落的权重。点光和聚光按像素位置与表面高度计算入射方向，聚光锥边界按像素覆盖估计平滑过渡。漫反射在子区域内不透明，镜面反射使用 Blinn–Phong 半角向量，Alpha 为裁剪后最大颜色分量。照明颜色按 color-interpolation-filters 转换。乘以光强前保留扩展色域分量，随后限制输出颜色并裁剪子区域。
- CSS 滤镜函数按声明顺序使用 sRGB，最多 64 项，空操作也计数。blur() 接受空参数或非负 SVG 长度，包括 px 和 mm，拒绝百分比和多值。brightness、contrast、grayscale、invert、opacity、saturate 和 sepia 接受非负数值或百分比，省略时为 1。grayscale、invert、opacity 和 sepia 限制到 1。hue-rotate 接受 deg、grad、rad、turn 和无单位零，省略时为零。颜色调整逐步处理非预乘通道，每步截断后重新预乘。同一声明可穿插多个本地 URL 引用。
- 滤镜区域的非法单位使用初始单位，无法解析的长度沿用默认值。整个滤镜区域宽或高非正时，该阶段输出透明，跳过原语和表面分配。原语子区域按 primitiveUnits 换算，空区域保存有名称的透明步骤，后续原语仍可引用。有效子区域与滤镜区域相交后裁剪输出。
- [滤镜列表](Sources/SVG/SVGRendering/Filters.swift)按配对括号扫描，保留引号内的片段和嵌套函数。每个 url(#id) 单独成组，相邻 CSS 函数合并为一组。相同 URL 出现多次就执行多次。每个引用沿用原对象包围盒计算 filterUnits 和 primitiveUnits，重新建立 result 名称表，将上一组的完整输出作为 SourceGraphic。对完整列表先解析并预编译函数。非法函数、缺失或类型不符的本地目标使整条声明失效，原图继续绘制。滤镜模板链进入循环时，保留进入循环的节点及此前的非循环链，停止沿该节点的 href 继承。外部引用和预算超限仍显式失败。各引用的原语和 CSS 展开步骤共享 64 步预算，填色与偏移合并前即计数。各组分别预扣离屏表面，后端继续检查递归深度和设备预算。
- [合成组](Sources/SVG/SVGRendering/Effects.swift)从内向外执行，各自裁切到本组区域。URL 后的 CSS 函数以上一组输出范围为基础扩展，保留已移出原始几何范围的像素。独立填色可替换前面的绘制命令，保留原图命中区域。元素透明度、混合模式、裁剪和蒙版只绑定最外组。
- drop-shadow() 接受两个有符号偏移长度和一个可选的非负模糊标准差，颜色可放在长度前或后，默认 currentColor。支持 sRGB 颜色及其透明度、无单位数值、绝对长度和按元素字号求值的 em。拒绝百分比、扩张半径、逗号分隔的长度和负标准差。每次投影保存该函数的输入，依序模糊、偏移、从 Alpha 着色，再把保存的输入作为前景覆盖阴影。后续函数读取合成结果。首项用零偏移引用原图，后续投影直接复用前一步的索引。展开后的步骤也受 64 步上限约束。
- CSS 滤镜以反投影的局部视口为基础范围。组内仅有一条无描边且至多 64 个元素的路径时，将包围盒与二次及三次贝塞尔控制点取并集。若结果非空且完全落在局部视口内，采用该范围。其余情况保留局部视口。两轴分别向两侧扩展所有模糊标准差之和的三倍，再累加各投影在该轴的偏移绝对值，保留可能影响视口的外部输入。按原图及每个步骤各一份表面预扣场景预算，实际 Metal 分配另受设备预算约束。
- [SVG 模糊区域](Sources/SVG/SVGRendering/Effects.swift)预检超限时，仅对直接处理单条无描边路径、轴向对齐且只有一个高斯模糊原语的引用尝试缩减离屏表面。按路径外接范围加上两轴三倍标准差与像素取整余量，再与声明的滤镜区域取交集。原语的裁剪区域按原声明解析，实际表面以原有预算重新预检。后端仍检查设备像素和卷积工作量。
- feGaussianBlur、feMorphology、feColorMatrix、feComponentTransfer、feMerge、feBlend 和 feComposite 从定义树继承 color-interpolation-filters，默认和 auto 使用 linearRGB，允许逐步指定 sRGB。解预乘后转换输入通道，在指定空间执行预乘卷积、应用矩阵或按源覆盖公式混合，再变换回工作空间并预乘。Alpha 始终保持线性。feBlend 独立绑定前景与背景，缺省 in2 沿用隐式输入。填色范围与混合空间按编译后的步骤索引传给两个后端，计入保留原图的零位移步骤。
- [标记](Sources/SVG/SVGRendering/Markers.swift) 在 path、line、polyline 和 polygon 上按 paint-order 插入子命令。支持 strokeWidth、userSpaceOnUse、参考点、独立 viewBox、默认视口裁剪、固定角度、auto 和 auto-start-reverse。曲线使用端点切线，圆弧内部转换节点不添加标记，闭合点保留首尾两枚。context-fill 和 context-stroke 支持纯色及沿原图形坐标绑定的渐变，图案上下文尚未支持。装饰内容不单独生成链接命中或无障碍节点。
- 标记放置计入访问预算。标记重复指向当前展开链时省略该次放置，仍绘制标记自身几何及宿主路径。标记宽高非正时省略该标记。无法识别的 `markerUnits` 使用初始值 `strokeWidth`。[SVG 2 标记](https://www.w3.org/TR/SVG2/painting.html#Markers)
- [场景构建](Sources/SVG/SVGRendering/Scene.swift) 共享引用链、路径及访问预算，定义单独输出。特效递归额外限制为 16 层，每组最多 64 步滤镜。嵌套定义保留自己的绘制区域，按累计到场景的变换计算逻辑尺寸，预检图案单元、裁剪、蒙版和各滤镜中间结果，拒绝溢出、超限和递归绘制循环。实际设备倍率和像素格式由后端另行检查。

### 场景执行规则

- 独立文件与内联子树均以 XML 字节输入，内联宿主传递命名空间、基址、祖先已匹配的规则与继承样式，保存节点到原文投影。定义表存放闭合的命令流。每次 use 实例化追加稳定节点键，匿名节点采用文档内路径，禁止只按 XML id 缓存。marker 展开为带实例变换的子命令，闭合点分别保留起止标记。命中返回实例链和最终文字位置，无障碍节点按原文顺序输出。
- push 与 pop、beginGroup 与 endGroup 必须平衡。子树隔离后按顺序执行滤镜、裁剪、蒙版、组透明度和合成。滤镜保留按编译步骤索引的输入表面，blend 支持上述七种滤镜混合模式。颜色矩阵为行优先 4×5。重放遇到非法资源引用、递归绘制循环和预算超限须在写入前失败。图案按 tile 平铺定义内容，禁止无限展开。非缩放描边在最终视口求宽。
- 蒙版定义本身忽略 transform，保留 maskContentUnits 提供的映射和子元素变换。mask-type 为 alpha 时只取透明度。亮度模式按蒙版的 color-interpolation 选择默认 sRGB 或 linearRGB，转换时避免重复预乘。透明渐变保留端点直通色。蒙版区域为空时，场景省去被蒙版覆盖的绘制命令，保留命中几何、裁剪约束和无障碍信息。maskUnits 默认为 objectBoundingBox，描边宽度不计入几何包围盒。显式 userSpaceOnUse 使用用户坐标中的蒙版区域。样式 mix-blend-mode 和 isolation 只从 CSS 声明读取，忽略同名 XML 属性。
- [蒙版引用](Sources/SVG/SVGRendering/Effects.swift)的本地目标缺失或类型错误时，产生透明黑蒙版。仅忽略指向当前展开链上蒙版的那次循环应用，外层有效蒙版继续合成，独立对象各自展开。外部资源、其他递归绘制引用和预算超限仍按原有边界检查。CSS 级联忽略非法 mask-type 字面量，初始值为 luminance。
- [组混合](Sources/SVG/SVGCore/Types.swift)支持 normal、multiply、screen、overlay、darken、lighten、color-dodge、color-burn、hard-light、soft-light、difference、exclusion、hue、saturation、color、luminosity。普通组允许子项访问背景，isolation 为 isolate 时从透明背景开始。组效果和组透明度完成后才将整组与背景混合。该路径独立于滤镜 feBlend。
- 资源输入为宿主预取的只读字节，解码后以共享 ImageID 和字体租约封存。定义及所有实例共用访问与离屏预算。两个后端逐组预检；无法等价实现的组抛 unsupported，不发布半页。

## 文字与交互几何

默认用 `SVGMVGDocument(document:)` 创建 Metal 文档。需要自行构建场景时，从 `SVGHBText` 引入 [SVGHarfBuzzProvider](Sources/SVGHBText/SVGHarfBuzzProvider.swift)，调用 `try document.scene(text: provider)`。默认按文字、字体族和语言从共享 OpenType 目录选择字面。显式传入字体文件可将回退范围限定在指定集合内。

- [文本收集](Sources/SVG/SVGText/TextContent.swift) 按 XML 子节点在直接文本中的字节位置还原 text、tspan、tref、a 和 textPath 的混合顺序。处理空白折叠、xml:space 与保留空格的 white-space。折叠空格保留原片段的样式和定位，避免占用下一段的首字坐标。每个 text 实例共用一个 TextIndexMap，布局请求以 Unicode 标量寻址。样式片段保留逻辑区间、节点及链接，显式 x/y 重新开始定位。切开字素或要求在同一字形簇内应用不等价位置时显式失败。
- [文字引用](Sources/SVG/SVGText/TextReference.swift) 按文档顺序复制目标 SVG 元素子树的字符数据。引用位置的样式、定位属性、空白处理和可见性决定排版。目标端的样式及链接不参与布局，引用端的直接文字与子节点不参与绘制。展开只读取原始字符片段，目标子树中的 `tref` 不触发下一次引用。缺失、无效或无文字的目标不占用字符位置。跨文档引用只接受宿主已供给的相对 `.svg` 资源，预取清单列出文件部分，查找采用资源自身的 ID 索引。解析和展开计入场景资源字节及访问配额。[SVG 1.1 tref](https://www.w3.org/TR/SVG11/text.html#TRefElement)
- [定位](Sources/SVG/SVGText/Positioning.swift) 使用 GraphicsCoreHB 塑形与字体回退。沿用实际字体、视觉字形顺序、逻辑簇及双向光标。水平布局处理 x、y、dx、dy、rotate 及 start、middle、end。跨样式锚定共用同一段的推进宽度。支持同文档 path、路径变换、长度或百分比 startOffset。沿路径采样簇中心，中心在路径外的簇不绘制、不命中。外部路径暂不支持。
- SVG 的 `font` 表现属性按简写展开。字号接受用户单位，字体长写和样式表继续参与层叠。数值型 `font-size-adjust` 按实际塑形字面的 x 高比例调节字号、推进量、插入符和选区。回退字面独立计算，缺少有效 x 高时使用原字号，零值保留文字位置和后代的重置能力。计算字号与 `em` 保持原值，字体度量单位使用调整后的度量。[SVG 字体属性](https://www.w3.org/TR/SVG11/text.html#FontPropertiesUsedBySVG) · [CSS 字号调整](https://www.w3.org/TR/css-fonts-4/#font-size-adjust-prop)
- [文字长度](Sources/SVG/SVGText/TextLength.swift)在塑形后解析 `text`、`tspan` 和 `textPath` 的长度约束。`spacing` 调整视觉字形簇之间的推进量，单簇保持自然宽度。`spacingAndGlyphs` 同时缩放推进量与行内方向的字形、光标和选区。绝对定位与路径切换保留已有分块，间距不跨块。先处理内层长度，再将其调整后的度量计入外层，不重复拉伸内层字形。锚定、竖排、路径位置和文字装饰沿用调整后的推进量。百分比按当前视口的行内轴计算。负值和无法解析的长度按自然推进量处理，零长度保留两种调整模式各自的语义。[SVG 2 文字长度](https://www.w3.org/TR/SVG2/text.html#TextElementTextLengthAttribute)
- 常规文字与路径文字共用逐簇字距计算。相邻簇各贡献一半字距，样式片段间继续推进，绝对定位或路径切换产生的分块边界不加字距，首尾保留自然字形宽度。常规文字检测包含连写字符的塑形运行，保留这些运行的连接。[CSS 字距](https://www.w3.org/TR/css-text-3/#letter-spacing-property)
- `word-spacing` 在空白折叠后作用于具有推进量的词分隔符，增减值各半分配到分隔符两侧，并与字距、字偶距独立相加。常规文字和路径文字共用这套推进量。数字按 SVG 用户单位解释，长度支持字体相对单位，百分比沿用回退。[CSS 词距](https://www.w3.org/TR/css-text-3/#word-spacing-property)
- 间距导致推进逆行时，`text-anchor="middle"` 和 `end` 分别使用字形跨度的中点和末边。字形跨度包含定位后的左右边或上下边。由绝对坐标开启的新块沿用上一个块锚定前的笔位置，以便单独设置 x 或 y 时继承另一轴。[SVG 2 文字布局算法](https://www.w3.org/TR/SVG2/text.html#TextLayoutAlgorithm)
- 旧式 `kerning` 接受 `auto`、数值和长度。定值关闭塑形器字体字偶调整，再将给定值与 `letter-spacing` 叠加到簇间推进。百分比按当前 SVG 视口的归一化对角线计算。[SVG 1.1 字距属性](https://www.w3.org/TR/SVG11/text.html#SpacingProperties) · [SVG 1.1 长度单位](https://www.w3.org/TR/SVG11/coords.html#Units)
- 文字对象框由已定位字形单元的推进宽度和字体度量合并得到，供对象坐标滤镜及其祖先组使用；可见文字标签沿用墨迹边界，命中沿用字形几何。隐藏字形仍参与对象框计算。定位阶段保存对象框，供对象坐标图案复用。[SVG 2 包围盒](https://www.w3.org/TR/SVG/coords.html#BoundingBoxes)
- `textPath` 默认的 `align` 保持字形刚性。使用 `method="stretch"` 时，[轮廓映射](Sources/SVG/SVGText/TextWarp.swift)将塑形后的横坐标视为路径弧长，纵坐标视为法向偏移。以局部弦方向平滑折线采样的法线，越过端点的墨迹沿端点切线延伸。引导路径容差为 0.001 除以视口放大倍率。直线及闭合边按横向跨度细分，二次和三次曲线按控制点估算速度上界，所有倍率下限为 1。
- 拉伸产生的字形、装饰线和选区边界共同消耗路径元素预算。插入符也经相同映射，按曲边多边形判定命中，逻辑簇和源文本保持不变。位图导出和阅读页共享 Metal 场景路径。当前要求引导线为单个子路径、文字服务提供原始塑形数据、字形有矢量轮廓。多子路径、仅有位图的字形和只提供最终布局的服务显式报错。
- 竖排以 text 元素的 writing-mode 为准，支持 vertical-rl、vertical-lr、tb、tb-rl。先校验字素边界，按首标量的 Unicode Vertical_Orientation 属性拆分直立和侧转片段。R 使用水平塑形并侧转，U、Tu、Tr 向当前塑形器请求竖排字形。各片段共享原文索引，锚定和 `textLength` 使用相同的行内推进量。当前处理单行定位，列间换行与双向段落重排未在此实现。
- CSS 将 tb 和 tb-rl 都映射为 vertical-rl。两者使用相同的字面基线、缺表回退和列坐标。无显式基线时，竖排优先使用字面的中央基线，缺失时直立字取 em 中心，侧转字取升部与降部的中点。竖排行内轴沿 y，路径上 y 与 dy 给出弧长，dx 沿法线反向偏移。直立字形从原生竖排坐标变换到行内坐标后只应用一次路径方向。HarfBuzz 原生竖排行程按各字体运行的起点计算，保留字形原点偏移。光标和选区使用行内坐标，装饰线单独保留基线方向。[CSS 书写模式别名](https://www.w3.org/TR/css-writing-modes-3/#svg-writing-mode)
- 文本子元素的 `baseline-shift` 沿祖先链叠加。共享字体度量尚未提供上下标偏移，`super` 与 `sub` 沿用 EBook 的回退规则，分别取父级字号的 1/3 和 −1/5，不改变字形、字号和推进量。百分比以声明所在片段的字号为基准，`baseline` 的本级偏移为零。水平文字向上、竖排沿书写模式的块轴反向、路径文字沿法线应用偏移。字形、光标和交互区域一起移动，下一片段仍从原基线推进。
- 横排和竖排的 `dominant-baseline` 为文字及其子片段提供默认基线，显式 `alignment-baseline` 可以覆盖。优先使用塑形字面的 `BASE` 度量，再与 `baseline-shift` 一起应用于横排高度、竖排横向位置或路径法线。旧式 `no-change` 和 `reset-size` 分别沿用或重设基线度量的字号。`use-script` 使用字面的脚本默认基线，缺失时按声明覆盖范围的主导文字系统合成。[CSS Inline 基线对齐](https://www.w3.org/TR/css-inline-3/#baseline-alignment)
- [路径文字](Sources/SVG/SVGText/TextScene.swift) 优先采用 textPath 的内联 path。空路径或语法错误可以回到文档内路径引用，限额错误直接上报。内联数据沿用普通路径的解析与场景段数预算。弧长在局部坐标计算，以世界变换最大奇异值收紧采样容差，避免小坐标放大后出现切向跳动。
- 单个闭合子路径可跨接缝排版。按路径周长折回 `startOffset` 与采样弧长，按文字块的锚点裁定一圈内可见的字形簇。`align` 取字形推进区间两端的连线定向，原点由弧长中点沿该方向回退半个字宽，再沿法线应用基线偏移。字符绕已偏移的原点补充旋转。开放路径按端点切向延伸以计算超出部分的方向。多子路径、零宽或连线退化时沿用中点切向。`stretch` 让轮廓、插入符和选区沿同一环形弧长变形。[SVG 2 路径文字定位](https://www.w3.org/TR/SVG2/text.html#TextPathLayoutRules)
- 水平路径沿用 text、tspan 和 tref 的 x、dx、dy、rotate，忽略绝对 y 和 textPath 自身的字符位置列表。嵌套 textPath 子树不消耗字符位置。
- 未提供引导路径或本地目标不是几何元素时，在文本收集前跳过该片段，保留相邻文字、空白折叠与锚定。显式引用不存在的 ID、自引用、外部地址和超限仍报错。基本图形引用复用 Shapes 的 CSS 几何与目标变换，百分比按当前用户视口求值。圆和椭圆的路径文字从最右点顺时针开始。
- `side="right"` 在度量前反转子路径次序和各段方向，三次曲线交换控制点，闭合边显式保留。子路径之间不计连接距离，startOffset 从反向起点量取。字符逻辑顺序不变，命中、选区与绘制共用同一切向。
- [轮廓与租约](Sources/SVG/SVGText/Outlines.swift) 在场景中保留实际使用的字体资源，拒绝不同注册作用域混用。常规文字发出 glyphs 命令，轮廓按 em、字号、字形变换、位置和运行变换计算边界。裁剪使用轮廓，只有位图的彩色字形以非透明像素行段构造裁剪路径，采样上限 128 像素每 em。保留彩色字形的原始字体供正常重放。
- [场景](Sources/SVG/SVGText/TextScene.swift) 验证服务返回的覆盖范围，按绘制逆序和祖先裁剪命中。普通文字按簇的排版区域命中，裁剪文字按墨迹命中。SVGScene.selection 接受同一来源域的不同索引单位，返回场景坐标中的字素扩展轮廓。选区几何保留完整簇，绘制方仍需应用裁剪。每个 text 限 64 层、4096 片段和 10 万标量，另受访问、轮廓段和解码像素预算约束。

### 文字与样式适配

SVGTextRequest.input 指向空白处理后的逻辑文本。跨 tspan 的片段共用 TextIndexMap，保留 XML 节点到文本的映射。positions 用同域同单位的空范围标出可寻址字符起点，按逻辑序绑定绝对基线位置。服务通过 TextMapping 将它们映射到簇并应用一次，禁止用字形序号消费位置数组。跨簇定位无法等价表达时报告 unsupported。链接与选区通过 sources 反查并扩展到字素边界，保留双向亲和性。切片取局部字符串交给平台时只回加一次起点。SVG 负责生成请求，不能再次累加已应用的位置。tspan 共用连续逻辑域，textPath 以 startOffset 和已定位推进量采样，路径越界部分不命中，选区轮廓使用相同变换。系统产品可使用 GraphicsCoreHB 实现服务，已排版的书内文字通过同一作用域提取。核心只接收值与字体租约。一个场景内的文字使用同一注册作用域。画刷按用户坐标绑定到路径或文字命令，不能改变快照中的字形序列。透明度组、marker 和滤镜保留场景级顺序。录制端直接使用 SVGScene、TextBlob 与 Paint。

## 图片与 Metal 绘制

渐变样式通过 `GraphicsCore.ColorSpace` 指定插值空间。场景与 Metal 录制共用同一份插值设置。

宿主先预取文档 references 对应的书内资源。图片与字体共用一个注册作用域，只有图片的文档也要传入系统服务。context 采用左上原点、Y 轴向下，倍率由宿主设置。

```swift-example
let provider = SVGHarfBuzzProvider()
let scene = try document.scene(resources: bookResources, text: provider)
let list = try SVGRecorder.record(scene)
```

- [图片场景](Sources/SVG/SVGRendering/Images.swift) 支持 image 的 href、xlink:href、固有尺寸、百分比、meet、slice 和 none。内嵌 Base64 支持 PNG、JPEG（含 image/jpg）、单帧 GIF、SVG 和 SVGZ。缺少 MIME 的 data:;base64 仅按签名识别上述类型。内嵌资源不进入外部预取列表。书内资源沿用样式表的路径规范化。命中采用实际可见矩形，保留链接和无障碍名称。重复实例按节点和规范化引用复用解码结果。内嵌图片的缓存键忽略 MIME 大小写及 Base64 排版空白，保留声明的格式。
- 静态图片不访问网络。image 的 HTTP 和 HTTPS 地址既不交给宿主预取，也不产生绘制或命中区域。其余节点继续绘制。文件 URL、目录越界、未知 MIME 和声明格式不符仍报错。
- 内嵌及宿主按相对键提供的 SVG/SVGZ 作为独立子文档解析。gzip 仅接收一个完整成员，使用系统 zlib 按块解压，压缩字节和展开字节共同计费。子文档使用独立样式、ID、视口和资源命名空间，不允许再次引用 image、feImage 或外部资源。重放合并矢量命令、局部定义和字体租约，共享访问、路径、像素及离屏预算。交互只暴露外层图片。闭合边小于当前累计弧长的可表示增量时保留填充边，避免向采样表写入重复距离。
- feImage 支持以图片替换滤镜输入，保留源对象的语义及命中。按 primitiveUnits 和 preserveAspectRatio 在完整子区域内定位图片，随后按滤镜区域裁剪。首步且无需保留原图时直接替换绘制输入。其他位置将图片记录为独立的滤镜输入，后续可以按结果名引用。同文档片段重用定义展开，保留节点的样式和变换，并按原语坐标系放置。空引用、缺失片段及指向当前展开祖先的引用产生透明输入。其他资源或配额错误仍按原有规则处理。位图的 `image-rendering: crisp-edges` 和旧式 `optimizeSpeed` 均使用最近邻采样，矢量图片保留路径。
- SVGHBText 提供字体和位图资源。SVGRenderer 负责录制，MVG 负责 Metal 重放。同步位图调用由 MVGCG 将完成的纹理绘入宿主上下文，画布与 GPU 任务不跨线程共享上下文。

## Metal 录制

MVG 客户端使用[单页适配器](../MVG/Sources/SVGRenderer/SVGMVGDocument.swift)。XML、路径、层叠和布局由 SVG 统一处理。同一文档可为不同视口构建场景。只有启用适配器的客户端需要导入 SVGRenderer。SVG 核心及系统产品不引入 Metal。

[SVGRenderer](../MVG/DESIGN.md) 在 MVG 包提供。使用 SVGRecorder.record(scene) 录制相同的不可变场景，随后通过 MVGRenderer 提交整页或局部请求。位图适配器仅负责同步输出，测试不启用回退。

局部重放以最终输出裁切为界。滤镜需要的输入可能在裁切外，须先按效果依赖扩大取样，再截取结果。透明组内两个重叠图形先合成一次，组透明度只施加到合成结果。无法安全裁剪的组保留完整依赖。遇到不支持的命令时丢弃未完成的录制，宿主只可对完整对象选择替代路径，避免透明边缘被重复覆盖。

## 出版物接入

- EBookLayout 为独立 SVG 书页和固定 XHTML 的内联 SVG 保存[已求值图形](Sources/SVG/SVGRendering/ResolvedArtwork.swift)。标准路径使用同一套有界扫描器。书内样式、描边轮廓和变换已经求值，绘制时按图层顺序提交填充命令，保留原文档路径、节点和 use 链。这个仅供绘制的 SPI 不生成第二份文字、命中或无障碍树。
- 普通书包 SVG 图片由 EBook 在已授权字节上建立 SVGDocument，按实际视口生成完整场景。需要书内字体、嵌套资源、条件选择或特殊视图的图片，以及不能无损转换的混合图层，沿用出版物绘制逻辑。适用条件及缓存边界见[书内 SVG](../EBook/DESIGN.md#书内-svg)。
- 流式和固定版式的阅读页直接录制 SVG。导出和预览经 MVGCG.SVGMetalCanvas 同步取得 Metal 位图。

## 冻结接口

```swift
// Module: SVG
import Foundation
import GraphicsCore
import CSS

public enum SVGError: Error {
    case invalidDocument, invalidGeometry, forbiddenResource, cyclicReference
    case missingResource(String), unsupported(String), limitExceeded
}
public struct SVGResource: Sendable {
    public let bytes: Data
    public let revision: String
    public init(bytes: Data, revision: String) { self.bytes = bytes; self.revision = revision }
}
public struct SVGLimits: Sendable {
    public init(inputBytes: Int = 16777216, depth: Int = 96, visits: Int = 100000,
        decodedPixels: Int = 16777216, surfaceBytes: Int = 67108864) throws { fatalError() }
    public init(inputBytes: Int, depth: Int = 96, visits: Int = 100000,
        decodedPixels: Int = 16777216, surfaceBytes: Int = 67108864, pathElements: Int) throws { fatalError() }
}
public struct SVGReference: Sendable {
    public let base, reference: String
}
public struct SVGDocument: Sendable {
    public init(data: Data, source: String, limits: SVGLimits) throws { fatalError() }
    public var references: [SVGReference] { fatalError() }
    public var intrinsicSize: Size2D? { fatalError() }
    public func scene(viewport: Size2D? = nil, sheets: [CSSSheet] = [],
        inherited: CSSComputedStyle? = nil, resources: [String: SVGResource] = [:],
        text: (any SVGTextProvider)? = nil) throws -> SVGScene { fatalError() }
}
public protocol SVGTextProvider: Sendable {
    func layout(_ request: SVGTextRequest) throws -> SVGTextLayout
}
public struct SVGTextLayout: Sendable {
    public let text: TextBlob
    public let geometry: any TextGeometry
    public init(text: TextBlob, geometry: any TextGeometry) throws { fatalError() }
}
public enum SVGTextAnchor: Sendable { case start, middle, end }
public struct SVGTextPlacement: Sendable {
    public let point: GraphicsCore.TextRange
    public let x, y, dx, dy, radians: Double?
}
public struct SVGTextRequest: Sendable {
    public let input: GraphicsCore.TextRange
    public let style: CSSComputedStyle
    public let positions: [SVGTextPlacement]
    public let baseline: Double
    public let anchor: SVGTextAnchor
    public let path: PathMeasure?
    public let startOffset: Double
}
public struct SVGInstance: Hashable, Sendable {
    public let source, node: String
    public let useChain: [String]
}
public struct SVGHit: Sendable {
    public let instance: SVGInstance
    public let link: String?
    public let text: TextHit?
}
public struct SVGAccessibleNode: Sendable {
    public let instance: SVGInstance
    public let label, role: String
    public let bounds: Rect2D
}
public enum SVGFilter: Sendable {
    case blur(x: Double, y: Double)
    case offset(Point2D)
    case colorMatrix([Double])
    case blend(input: Int, mode: String)
}
public enum SVGMaskMode: Sendable { case alpha, luminance }
public struct SVGGroup: Sendable {
    public let opacity: Double
    public let clip, mask: SVGInstance?
    public let maskMode: SVGMaskMode
    public let filters: [SVGFilter]
    public let region: Rect2D
}
public enum SVGCommand: Sendable {
    case push(SVGInstance, Affine2D), pop
    case beginGroup(SVGGroup), endGroup
    case path([PathElement2D], paint: Paint, nonScalingStroke: Bool)
    case pattern([PathElement2D], rule: FillRule, content: SVGInstance, tile: Rect2D, toUser: Affine2D)
    case glyphs(SVGTextLayout, paint: Paint)
    case image(ImageID, frame: Rect2D)
}
public struct SVGScene: Sendable {
    public var bounds: Rect2D { fatalError() }
    public var commands: [SVGCommand] { fatalError() }
    public var definitions: [SVGInstance: [SVGCommand]] { fatalError() }
    public var resources: ResourceTable { fatalError() }
    public var accessibility: [SVGAccessibleNode] { fatalError() }
    public func hitTest(_ point: Point2D) -> SVGHit? { fatalError() }
    public func selection(_ range: GraphicsCore.TextRange, in instance: SVGInstance)
        throws -> [TextSelectionGeometry] { fatalError() }
}
```

## 功能验收

每步分别对照预先定义的几何与颜色样本。macOS 和 iPad 模拟器运行以下用例。

- 独立 SVG、内联 SVG、固定页与嵌入图片分别覆盖视口变化、复用、旋转、渐变、图案、遮罩、滤镜和文字。几何、命中、字形顺序及来源逐项核对。真实 tiger.svg 配合独立路径坐标和色值断言，避免两端共享错误。
- 对同一场景比较 Metal 整页与局部输出，固定色域和倍率，逐样本记录容差、差异区域及后端。预期原生绘制的用例不得通过回退计为成功。不支持的组按[电子书回退规则](../EBook/DESIGN.md)处理。
- 恶意引用、超深嵌套、取消、字体缺失和超预算须明确失败。缓存测试分别改变视口、资源与倍率，记录解析次数、重复绘制耗时和峰值内存。独立客户端验证场景包不导入 MVG。

### resvg 参考图对照

[测试入口](../../Tests/run-resvg.py)固定 [linebender/resvg-test-suite](https://github.com/linebender/resvg-test-suite/tree/d8e064337faf01bc5a9579187a56dbdbe3eacc72) 的 1,679 个 SVG 及随附资源。[重绘清单](../../Tests/resvg-redraw-cases.json)中的 171 例统一用 [resvg 0.51.0](https://github.com/linebender/resvg/releases/tag/v0.51.0) 从原 SVG 生成参考图。测试固定像素尺寸，仅加载套件字体，逐例记录匹配或有依据的已知超差。其他用例继续使用随附 PNG。默认严格集包含这 171 例、`SMOKE` 与独立对照用例。普通 SwiftPM 测试未指定外部清单时跳过这组测试。

```sh
python3 Tests/run-resvg.py --fetch
python3 Tests/run-resvg.py --survey
python3 Tests/run-resvg.py --survey --ipad "$IPAD_SIMULATOR_UDID"
python3 Tests/run-resvg.py --prefix masking/mask/simple-case.svg
```

- 重绘用例需要在 `PATH` 安装指定版本的 resvg，或用 `--resvg /path/to/resvg` 指定可执行文件。参考图生成在当次运行目录的 `redraw/`，报告标注 `redrawVersion`、`redrawCount` 和逐例 `referenceKind`。版本不符、生成失败或输出尺寸不符直接中止。171 例的独立等价对照及实际 Alpha 采样继续验收。白底与参考图 Alpha 的历史断言用于仍读取随附 PNG 的用例。
- 素材保存在 `.build/resvg-test-suite`，不加入应用或包资源。保留上游 MIT 许可和各字体随附许可。已存在的副本须匹配固定提交，测试、资源和字体目录不得有本地改动。只把上游 resources 目录交给只读资源表，保留相对基址和生产解析限制。字体仅尝试在测试进程注册，结束时撤销本次注册。
- [对照测试](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift)用默认文档视口构建一次场景，映射到参考 PNG 尺寸。系统和 Metal 分别对照 sRGB 预乘 RGBA8，逐通道平均绝对差小于 3，且任一通道差超过 32 的像素占比小于 5.5% 才计为匹配。超差样本另报 `meanOnWhite` 和 `outliersOnWhite`，将两图的预乘颜色加上 255 减去各自的 alpha，合成后 alpha 均为 255。此诊断不改变原始判定。该阈值用于筛查，细线、文字和命中仍需专门断言。
- `--prefix` 按 tests 下的相对路径选择单例或目录。严格模式遇到预期之外的像素结果或渲染失败即失败。上例透明渐变亮度蒙版已纳入严格回归。`--survey` 仅调查，默认覆盖全集。每次在独立的 `.build/resvg-*/` 下输出 run.log 和 report.json。报告含实际样本、两后端状态、按类别汇总的系统/Metal 状态对、像素指标、错误和未注册字体。`textBackend` 和 `fontProfile` 标识本次配置，逐项 `status` 保留原始像素判定，`expectedStatus` 与 `acceptance` 单独记录验收结果。样本缺失、重复、构建失败或测试中断均不能算作完整调查。
- 调查包含 `filters/feGaussianBlur/huge-stdDeviation.svg` 时，两个后端的结果另报 `alphaSamples`。该用例用独立离散高斯计算验证 Alpha 和滤镜区域外的透明度。PNG 比较仍按原阈值单独给出判定。
- 参考图按 PNG 原始调色板和 tRNS 透明度核验。部分 ImageIO 版本将已预乘的 RGBA8 缓冲区标为直通 alpha，直接绘制会再次预乘。仅当索引图的半透明像素与预乘调色板吻合且与原始值不符时，按预乘格式解释同一缓冲区。检测独立于被测渲染器，原始文件、预期颜色和比较阈值均不变。独立 1×1 样本检查绿色 128、透明度 128 最终读取为绿色 64。
- 参考图阈值不等同于规范符合率。外部资源拒绝、无效文档、功能未支持和超过配额需分开复核。不得为提高匹配数放宽解析策略。

#### 三个用例的验收矩阵

以下规则适用于 macOS 和 iPad 模拟器。当前使用 HarfBuzz 和 Metal，位图导出也使用同一录制器。下表中其他字体后端数据为历史记录。

| 样例 | 字体后端与配置 | 系统 | Metal |
| --- | --- | --- | --- |
| `painting/mix-blend-mode/color-dodge.svg` | 任一字体后端及配置 | 匹配 | 匹配 |
| `text/text/emojis.svg` | HarfBuzz | 匹配 | 匹配 |
| `text/text/emojis.svg` | Core Text，套件默认字体或 Apple CJK | 已知超差 | 已知超差 |
| `text/text/xml-lang=ja.svg` | HarfBuzz，套件默认字体 | 已知超差 | 已知超差 |
| `text/text/xml-lang=ja.svg` | HarfBuzz，Apple CJK | 匹配 | 匹配 |
| `text/text/xml-lang=ja.svg` | Core Text | 匹配 | 匹配 |

套件默认字体指未通过 `--font` 加入额外文件。Apple CJK 配置指同时加入
`PingFang.ttc` 和 `ヒラギノ角ゴシック W3.ttc`，文件名按 Unicode NFC
归一化识别。其他外部字体组合记为自定义，文字用例仍按原阈值要求匹配。

已知超差只接受完成渲染后得到的 `difference`。解析、场景构建或渲染失败仍会导致严格验收失败。
原先预期超差的样例如果变成匹配，报告会标记为预期变化，供复核后更新基线。
参考图和像素阈值保持原样，原始 `difference` 也继续计入差异统计。

#### 100 个超差用例逐例归因

各阶段的像素结果与独立对照见 [SVG 实施与验证](IMPLEMENTATION.md#像素对照与阶段记录)。

## 实施进展

阶段记录、验证结果和复测入口见[SVG 实施文档](IMPLEMENTATION.md)。
