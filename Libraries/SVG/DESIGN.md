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

[模块与产品](#模块与产品) · [实例与坐标](#实例与坐标) · [系统绘制](#图片与-metal-绘制) · [Metal 录制](#metal-录制) · [冻结接口](#冻结接口) · [验收](#功能验收) · [实施进展](#实施进展)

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
- 混轴变换下，若能证明平铺输入是经单次平移和裁切的矩形 feFlood，且输出无需额外蒙版、裁剪、组透明度和混合，场景层按原语声明周期展开为一条复合路径。平移前后分别与有效子区域求交，避免离屏平移取整和仿射放置时二次采样。展开上限为 512 格，扣除已计费的首个矩形后按实际路径元素数记账。超过上限、预算不足或无法证明等价时保持离屏路径。详见 [MVG 第 309 阶段](../MVG/DESIGN.md#第三百零九阶段--仿射平铺的解析面积与原样重绘)。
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

以下记录对应将 171 例切换到 resvg 0.51.0 重绘的基线（`bbba7533`）。在默认套件字体下，macOS 与 iPad 模拟器的逐例判定一致，系统与 Metal 的判定也一致。表中路径相对于固定套件的 `tests/` 目录。六例旧式竖排的修订见[第一百六十九阶段](#mvg-第一百六十九阶段-统一竖排列基线)。

| 字体后端 | resvg 重绘超差 | 固定 PNG 超差 | 合计 |
| --- | ---: | ---: | ---: |
| Core Text | 96 | 2 | 98 |
| HarfBuzz | 96 | 4 | 100 |

**重绘**指 resvg 0.51.0 用原 SVG、套件字体和锁定的输出尺寸生成的 PNG。**固定 PNG** 指 `resvg-test-suite` 提交 `d8e064337faf01bc5a9579187a56dbdbe3eacc72` 随附的原图，涉及两例离线资源和两例字体配置。字体配置两例仅在默认 HarfBuzz 配置下超差。

96 个重绘超差用例中，52 例通过严格集中的独立等价断言，另 44 例用显式几何、光照参数或像素参考补充复测，均通过。补充复测组合 macOS 与 iPad 模拟器、Core Text 与 HarfBuzz、系统与 Metal。表中「均差最高」取每例八组独立对照中最大的平均 RGBA 通道误差，单位为 8 位通道值（0–255）。光照与旧式竖排列基线仍存在兼容性差异，独立断言核对表中注明的几何或绘制行为。

原始参考图判定仍使用既有预乘 RGBA8 阈值，平均通道绝对差须小于 3，通道差超过 32 的像素占比须小于 5.5%。独立对照沿用各自的等价、数值与 Alpha 断言。通过独立对照的用例仍在原始参考图报告中记为超差。[对照实现](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift) · [重绘清单](../../Tests/resvg-redraw-cases.json)

<details>
<summary>滤镜输入（24 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `filters/enable-background/accumulate-with-new.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/filter-on-shape.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/inherit.svg` | 重绘 | resvg 忽略 BackgroundImage。MVG 在内层显式继承到 new 时从透明背景开始，用向右平移 100 单位的绿色矩形核对。 | 独立等价断言通过。 |
| `filters/enable-background/new.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/shapes-after-filter.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/stop-on-the-first-new-1.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/stop-on-the-first-new-2.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/with-clip-path.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/with-filter-on-the-same-element.svg` | 重绘 | resvg 忽略 `BackgroundImage`。显式对照验证在开启背景的容器自身读取初始背景时，该背景为空。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/with-filter.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.1046。 |
| `filters/enable-background/with-opacity-1.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.003355。 |
| `filters/enable-background/with-opacity-2.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/with-opacity-3.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00333。 |
| `filters/enable-background/with-opacity-4.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/enable-background/with-transform.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.02827。 |
| `filters/filter/in=BackgroundAlpha-with-enable-background.svg` | 重绘 | resvg 忽略 `BackgroundAlpha`。显式对照用开启背景的作用域内、经平移的黑色 Alpha 轮廓。 | 显式参考匹配，均差最高 0.01981。 |
| `filters/filter/in=BackgroundAlpha.svg` | 重绘 | resvg 忽略 `BackgroundAlpha`。显式对照将先前图形的 Alpha 绘制为平移后的黑色轮廓。 | 显式参考匹配，均差最高 0.01981。 |
| `filters/filter/in=BackgroundImage-with-enable-background.svg` | 重绘 | resvg 日志确认忽略 BackgroundImage。显式绘制平移后的背景图形或 Alpha 轮廓，核对透明度与裁剪。 | 显式参考匹配，均差最高 0.1137。 |
| `filters/filter/in=FillPaint-on-g-without-children.svg` | 重绘 | resvg 日志确认不支持 FillPaint。显式实色/渐变/图案画刷与相同模糊、裁剪对照通过。 | 独立等价断言通过。 |
| `filters/filter/in=FillPaint-with-gradient.svg` | 重绘 | resvg 日志确认不支持 FillPaint。显式实色/渐变/图案画刷与相同模糊、裁剪对照通过。 | 独立等价断言通过。 |
| `filters/filter/in=FillPaint-with-pattern.svg` | 重绘 | resvg 日志确认不支持 FillPaint。显式实色/渐变/图案画刷与相同模糊、裁剪对照通过。 | 独立等价断言通过。 |
| `filters/filter/in=FillPaint-with-target-on-g.svg` | 重绘 | resvg 日志确认不支持 FillPaint。显式实色/渐变/图案画刷与相同模糊、裁剪对照通过。 | 独立等价断言通过。 |
| `filters/filter/in=FillPaint.svg` | 重绘 | resvg 日志确认不支持 FillPaint。显式实色/渐变/图案画刷与相同模糊、裁剪对照通过。 | 独立等价断言通过。 |
| `filters/filter/in=StrokePaint.svg` | 重绘 | resvg 日志确认不支持 StrokePaint。显式实色/渐变/图案画刷与相同模糊、裁剪对照通过。 | 独立等价断言通过。 |

</details>

<details>
<summary>光照（20 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `filters/feDiffuseLighting/complex-transform.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 0.94。 |
| `filters/feDiffuseLighting/lighting-color=currentColor.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 0.4443。 |
| `filters/feDiffuseLighting/lighting-color=inherit.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/lighting-color=seagreen.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 0.4443。 |
| `filters/feDiffuseLighting/linearRGB-color-interpolation.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 0.6915。 |
| `filters/feDiffuseLighting/multiple-light-sources.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/single-light-source-with-comment.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/single-light-source-with-desc.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/single-light-source-with-invalid-child.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/single-light-source-with-title-and-desc.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/single-light-source-with-title.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/single-light-source.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.258。 |
| `filters/feDiffuseLighting/surfaceScale=-10.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.261。 |
| `filters/feDiffuseLighting/surfaceScale=5.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 0.6277。 |
| `filters/fePointLight/primitiveUnits=objectBoundingBox.svg` | 重绘 | 包围盒灯位换算不同。将灯位及目标点换成显式用户空间坐标后，MVG 系统和 Metal 匹配。 | 独立等价断言通过。 |
| `filters/feSpecularLighting/specularExponent=0.svg` | 重绘 | 反射指数 0 越界。MVG 按透明回退，resvg 仍绘制高光。 | 独立等价断言通过。 |
| `filters/feSpecularLighting/with-feDistantLight.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 0.8387。 |
| `filters/feSpotLight/custom-attributes.svg` | 重绘 | 隐式法线尺度不同。将 surfaceScale 按 2.5 倍离屏倍率折算后，独立对照匹配 MVG。 | 显式参考匹配，均差最高 1.038。 |
| `filters/feSpotLight/primitiveUnits=objectBoundingBox.svg` | 重绘 | 包围盒灯位换算不同。将灯位及目标点换成显式用户空间坐标后，MVG 系统和 Metal 匹配。 | 独立等价断言通过。 |
| `filters/feSpotLight/specularExponent=-10.svg` | 重绘 | 负聚光焦度的回退不同。MVG 使用显式默认值 1，resvg 原样重绘与默认值变体超差。 | 独立等价断言通过。 |

</details>

<details>
<summary>裁剪、蒙版与滤镜回退（15 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `filters/feImage/recursive-links-1.svg` | 重绘 | resvg 忽略循环引用时保留的分支与 MVG 不同。显式绘制活动链截断后的边框和轮廓。 | 显式参考匹配，均差最高 0.003694。 |
| `filters/feImage/recursive-links-2.svg` | 重绘 | resvg 忽略循环引用时保留的分支与 MVG 不同。显式绘制活动链截断后的边框和轮廓。 | 显式参考匹配，均差最高 0.003694。 |
| `filters/feImage/self-recursive.svg` | 重绘 | resvg 忽略循环引用时保留的分支与 MVG 不同。显式绘制活动链截断后的边框和轮廓。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/feMorphology/radius=10-0.svg` | 重绘 | MVG 仅沿 X 轴腐蚀。resvg 原样重绘与将两轴半径设为零的结果逐字节一致。 | 显式参考匹配，均差最高 0.1155。 |
| `filters/feTile/complex-transform.svg` | 重绘 | 变换下的平铺周期和子区域坐标不同。显式对照用 10×10 周期、偏移后色块及相同剪切/旋转。 | 独立等价断言通过。 |
| `filters/feTurbulence/numOctaves=-1.svg` | 重绘 | MVG 对负八度数输出透明。resvg 与显式 numOctaves=1 的输出字节相同。 | 显式参考匹配，均差最高 0.00303。 |
| `filters/feTurbulence/primitiveUnits=objectBoundingBox.svg` | 重绘 | MVG 用 100×100 包围盒将 0.05 换算到用户空间的 0.0005，并保留相位。原样重绘的噪声频率不同。 | 独立等价断言通过。 |
| `filters/filter-functions/one-invalid-url-in-list.svg` | 重绘 | 缺失引用使 MVG 取消整条 CSS 滤镜链。resvg 仅略去该 URL，保留灰阶和透明度，已用两种删法复验。 | 独立等价断言通过。 |
| `filters/filter/invalid-FuncIRI.svg` | 重绘 | 缺失滤镜引用时 MVG 绘制未滤镜化对象。resvg 隐藏对象，与显式删除目标矩形逐字节相同。 | 独立等价断言通过。 |
| `masking/clipPath/circle-shorthand-with-stroke-box.svg` | 重绘 | MVG 用 120 单位的矩形加 20 单位描边得出 140 单位的描边框。resvg 忽略 `circle() stroke-box`，删除该 `clip-path` 属性后得到逐字节相同的 PNG。 | MVG 与圆心 `(100,100)`、半径 70 的显式 SVG 圆对照通过。Alpha 样点 `(420,250)`、`(430,250)`、`(90,90)` 分别为 MVG `[255,0,0]`、resvg `[255,0,255]`，最后一点检出未裁掉的描边角部。 |
| `masking/clipPath/circle-shorthand.svg` | 重绘 | 无描边的 160×160 矩形上，填充框与描边框重合。resvg 忽略 `circle()`，删除该 `clip-path` 属性后得到逐字节相同的 PNG。 | MVG 与圆心 `(100,100)`、半径 80 的显式 SVG 圆匹配，均差最高 0.0753。中心 `(250,250)` 和角部 `(65,65)` 的 Alpha 为 MVG `[255,0]`、resvg `[255,255]`。 |
| `masking/clipPath/transform-on-clipPath.svg` | 重绘 | MVG 在 `objectBoundingBox` 的归一化坐标中应用 `translate(100 -40) rotate(45)`，裁剪区域移出目标，只留下外框。把 resvg 变体的单位改为 `userSpaceOnUse`，将矩形的坐标、宽高和圆角半径均乘以 200 并保留原变换，结果与原样重绘近乎一致，归一化像素 MAE 约为 `6.48×10⁻⁷`。 | 保留 `objectBoundingBox` 并将同一变换移到子矩形，MVG 等价对照通过。中心 `(250,250)` 和外框 `(250,2)` 的 Alpha 为 MVG `[0,255]`、resvg `[255,255]`。 |
| `masking/mask/invalid-FuncIRI.svg` | 重绘 | `mask="url(#mask1)"` 指向不存在的蒙版。MVG 按透明黑处理，目标矩形不可见。resvg 绘制原矩形，与删除该 `mask` 属性的变体逐字节一致。 | 用 `display="none"` 显式隐藏目标矩形，MVG 等价对照通过。`(250,250)`、`(150,150)`、`(250,2)` 的 Alpha 为 MVG `[0,0,255]`、resvg `[255,255,255]`。 |
| `masking/mask/recursive-on-child.svg` | 重绘 | 两个蒙版的子矩形相互引用，原用例允许不同的截断顺序。MVG 按各自的活动引用链截断，两个目标都叠加两层水平亮度蒙版。删除 `rect2` 的 `mask="url(#mask1)"` 后，第一块仍叠两层、第二块只剩一层，resvg 变体与原样重绘逐字节一致。 | MVG 与两个子矩形各引用同一个显式无环叶子蒙版的对照等价。`(250,180)`、`(250,320)`、`(150,180)`、`(250,250)` 的 Alpha 为 MVG `[16,16,9,0]`、resvg `[16,64,10,0]`。两个目标的水平中点分别验证两层叠加与单层的差异。 |
| `masking/mask/recursive-on-self.svg` | 重绘 | 两个 `mask` 元素相互引用，目标从 `mask2` 进入。MVG 保留 `mask2 → mask1` 并截断回到 `mask2` 的引用，两层正交亮度相乘。移除 `mask2` 对 `mask1` 的引用后，resvg 只保留旋转后的 `mask2`，变体与原样重绘逐字节一致。 | 移除 `mask1` 对 `mask2` 的回边作为显式无环对照，MVG 等价对照通过。`(250,250)`、`(110,250)`、`(250,110)`、`(250,60)` 的 Alpha 为 MVG `[16,8,8,2]`、resvg `[64,64,33,7]`。 |

以上六例的 Alpha 样点是 500×500 输出上的像素坐标，数值范围为 0–255。
macOS 上 MVG 系统与 Metal 后端在所列样点的读数一致，resvg 的读数取自 0.51.0 原样重绘。

**`circle()` 默认参考盒已在 `fbce500d` 修复。** 对没有 CSS 布局盒的 SVG 图形，
默认 `border-box` 的使用值为 `stroke-box`。带描边的独立回归用例在 macOS 与 iPad
的系统和 Metal 后端均通过，像素 `(60,23)` 的 Alpha 在省略参考盒时为 `255`，
显式使用 `fill-box` 时为 `0`。套件的无描边用例中两个参考盒重合，因此该用例仍记录
resvg 忽略圆形裁剪造成的超差。[默认参考盒与回归验证](#mvg-第一百七十三阶段-圆形裁剪的默认参考盒)

</details>

<details>
<summary>CSS 几何、视口与资源（14 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `shapes/rect/ch-values.svg` | 重绘 | resvg 未解析 ch 长度。MVG 按字体或 200×200 的初始视口换算，与显式长度对照匹配。 | 显式参考匹配，均差最高 0.0372。 |
| `shapes/rect/ex-values.svg` | 重绘 | Noto Sans 40 号字体的实际 x-height 为 21.44。resvg 与按 0.5em 即 20 单位展开的变体逐字节相同。 | 独立等价断言通过。 |
| `shapes/rect/ic-values.svg` | 重绘 | resvg 不解析 ic。MVG 使用 Mplus 1p「水」字的全角推进量，按显式矩形验收。 | 独立等价断言通过。 |
| `shapes/rect/q-values.svg` | 重绘 | resvg 未解析 Q 长度。MVG 按字体或 200×200 的初始视口换算，与显式长度对照匹配。 | 显式参考匹配，均差最高 0.04946。 |
| `shapes/rect/rem-values.svg` | 重绘 | resvg 未解析 rem 长度。MVG 按字体或 200×200 的初始视口换算，与显式长度对照匹配。 | 显式参考匹配，均差最高 0.00303。 |
| `shapes/rect/vi-and-vb-values.svg` | 重绘 | resvg 未解析 vi/vb 长度。MVG 按字体或 200×200 的初始视口换算，与显式长度对照匹配。 | 独立等价断言通过。 |
| `shapes/rect/vmin-and-vmax-values.svg` | 重绘 | resvg 未解析 vmin/vmax 长度。MVG 按字体或 200×200 的初始视口换算，与显式长度对照匹配。 | 独立等价断言通过。 |
| `shapes/rect/vw-and-vh-values.svg` | 重绘 | resvg 未解析 vw/vh 长度。MVG 按字体或 200×200 的初始视口换算，与显式长度对照匹配。 | 独立等价断言通过。 |
| `structure/style-attribute/non-presentational-attribute.svg` | 重绘 | resvg 未从行内样式得到矩形 height 并跳过图元。MVG 按 SVG 2 CSS 几何属性求得 160 px。 | 独立等价断言通过。 |
| `structure/style/external-CSS.svg` | 重绘 | resvg 跳过 CSS @import。MVG 展开宿主提供的本地样式表，匹配内联对照。 | 独立等价断言通过。 |
| `structure/style/non-presentational-attribute.svg` | 重绘 | resvg 未从样式表得到矩形 height 并跳过图元。MVG 按 SVG 2 CSS 几何属性求得 160 px。 | 独立等价断言通过。 |
| `structure/svg/no-size.svg` | 重绘 | 缺少固有尺寸和视口时 MVG 使用 300×150。实测 resvg 原生输出为内容范围的 199×199。 | 独立等价断言通过。 |
| `structure/symbol/with-transform.svg` | 重绘 | MVG 对 symbol 的内容和视口裁剪应用剪切。resvg 与移除 symbol transform 的变体逐字节相同。 | 独立等价断言通过。 |
| `structure/use/xlink-to-an-external-file.svg` | 重绘 | MVG 展开宿主授权的外部 SVG 片段并绘制文本。resvg 与删除 use 的变体逐字节相同。 | 独立等价断言通过。 |

</details>

<details>
<summary>画刷与渐变（12 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `paint-servers/linearGradient/invalid-gradientTransform.svg` | 重绘 | 零矩阵使绘制服务奇异，MVG 省去填充。resvg 与删除该变换、使用单位矩阵的变体逐字节相同。 | 独立等价断言通过。 |
| `paint-servers/pattern/invalid-patternTransform.svg` | 重绘 | 零矩阵使绘制服务奇异，MVG 省去填充。resvg 与删除该变换、使用单位矩阵的变体逐字节相同。 | 独立等价断言通过。 |
| `paint-servers/radialGradient/fr=-1.svg` | 重绘 | 负的焦点半径在 MVG 中使填充透明。resvg 与删除 fr、采用默认半径的变体逐字节相同。 | 独立等价断言通过。 |
| `paint-servers/radialGradient/fr=0.5.svg` | 重绘 | 起止圆重合，MVG 只画外框。resvg 仍在中心绘制不透明颜色。 | 独立等价断言通过。 |
| `paint-servers/radialGradient/invalid-gradientTransform.svg` | 重绘 | 零矩阵使绘制服务奇异，MVG 省去填充。resvg 与删除该变换、使用单位矩阵的变体逐字节相同。 | 独立等价断言通过。 |
| `paint-servers/radialGradient/negative-r.svg` | 重绘 | 负半径使 MVG 省去填充。resvg 中心仍为不透明绿色。 | 独立等价断言通过。 |
| `painting/context/with-pattern-objectBoundingBox-in-use.svg` | 重绘 | MVG 用宿主图形的紧包围盒确定上下文图案周期和相位。resvg 原样重绘与同一绝对几何参考超差。 | 独立等价断言通过。 |
| `painting/fill/icc-color.svg` | 重绘 | 缺少 ICC 配置时 MVG 保留声明中的 sRGB 红色。resvg 无法解析混合颜色语法并回退为黑色。 | 独立等价断言通过。 |
| `painting/fill/invalid-FuncIRI-with-a-currentColor-fallback.svg` | 重绘 | 引用能找到渐变，但没有色标。MVG 省去填充，resvg 用 currentColor 备用色绘制绿色。 | 独立等价断言通过。 |
| `painting/fill/invalid-FuncIRI-with-a-fallback-color.svg` | 重绘 | 引用能找到渐变，但没有色标。MVG 省去填充，resvg 使用显式绿色备用色。 | 独立等价断言通过。 |
| `painting/fill/rgba-0-127-0-50percent.svg` | 重绘 | resvg 拒绝逗号式 rgba() 中的百分比 Alpha，回退黑色。MVG 匹配显式绿色和 0.5 不透明度。 | 显式参考匹配，均差最高 0.00303。 |
| `painting/fill/valid-FuncIRI-with-a-fallback-ICC-color.svg` | 重绘 | resvg 拒绝带 ICC 备用色的完整画刷表达式，回退黑色。MVG 使用先解析成功的渐变。 | 显式参考匹配，均差最高 0.1326。 |

</details>

<details>
<summary>文字定位与文字滤镜（11 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `text/direction/rtl-with-vertical-writing-mode.svg` | 重绘 | 旧式竖排中 RTL 的锚点和侧转列基线不同。MVG 用 Noto Sans 轮廓、显式 90° 旋转和两轴位置验收。 | 独立等价断言通过。 |
| `text/lengthAdjust/vertical.svg` | 重绘 | 纵向缩放和推进量一致。差异位于旧式 tb 的横向列原点。对照按 Noto Sans x-height 定列并旋转横排字形。 | 独立等价断言通过。 |
| `text/text/compound-emojis-and-coordinates-list.svg` | 重绘 | 复合 emoji 的坐标清单消费单位不同。MVG 按 Unicode 标量消费坐标，以完整字素绘制。显式对照将三个字素的基线置于 90、111、130。 | 独立等价断言通过。 |
| `text/text/em-and-ex-coordinates.svg` | 重绘 | MVG 取实际 Noto Sans x-height 0.536em，3.1ex 对应 106.3424。半字高近似得到 99.2，导致基线不同。 | 独立等价断言通过。 |
| `text/textPath/with-filter.svg` | 重绘 | 移除 textPath 或 tspan 的滤镜后，resvg 输出与原样重绘字节相同。MVG 匹配将模糊移到外层组的对照。 | 独立等价断言通过。 |
| `text/tspan/with-filter.svg` | 重绘 | 移除 textPath 或 tspan 的滤镜后，resvg 输出与原样重绘字节相同。MVG 匹配将模糊移到外层组的对照。 | 独立等价断言通过。 |
| `text/writing-mode/inheritance.svg` | 重绘 | 旧式 tb/tb-rl 的横向基线不同。MVG 用实际 x-height 对照，resvg 在 500 px 图上向左约 15–19 px。 | 独立等价断言通过。 |
| `text/writing-mode/tb-rl.svg` | 重绘 | 旧式 tb/tb-rl 的横向基线不同。MVG 用实际 x-height 对照，resvg 在 500 px 图上向左约 15–19 px。 | 独立等价断言通过。 |
| `text/writing-mode/tb-with-alignment.svg` | 重绘 | 旧式 tb/tb-rl 的横向基线不同。MVG 用实际 x-height 对照，resvg 在 500 px 图上向左约 15–19 px。 | 独立等价断言通过。 |
| `text/writing-mode/tb-with-dx-on-second-tspan.svg` | 重绘 | 旧式 tb/tb-rl 的横向基线不同。MVG 用实际 x-height 对照，resvg 在 500 px 图上向左约 15–19 px。 | 独立等价断言通过。 |
| `text/writing-mode/tb.svg` | 重绘 | 旧式 tb/tb-rl 的横向基线不同。MVG 用实际 x-height 对照，resvg 在 500 px 图上向左约 15–19 px。 | 独立等价断言通过。 |

</details>

<details>
<summary>离线资源（2 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `structure/image/url-to-png.svg` | 固定 PNG | 远程 PNG 未提供给离线资源表。MVG 保留外框，图片区域为透明。 | 仅绘制外框的独立对照通过。 |
| `structure/image/url-to-svg.svg` | 固定 PNG | 远程 SVG 未提供给离线资源表。MVG 保留外框，图片区域为透明。 | 仅绘制外框的独立对照通过。 |

</details>

<details>
<summary>字体配置（2 例）</summary>

| 用例 | 参考图 | 超差原因 | 独立对照结果 |
| --- | --- | --- | --- |
| `text/font/simple-case.svg` | 固定 PNG | 默认 HarfBuzz 配置缺少套件同版的 Noto Sans Bold Italic。补入该字面后，固定 PNG 仍保留历史字位差异。 | 默认配置的合成粗斜体断言通过。补同版 Noto Sans Bold Italic 后，显式字面对照通过。 |
| `text/text/xml-lang=ja.svg` | 固定 PNG | 默认 HarfBuzz 配置缺简中、日文和繁中地区字面，三行回退到 Mplus 1p。 | 默认 Mplus 1p 的显式轮廓通过。补苹方和 Hiragino W3 后，三个地区字面对照和固定 PNG 均通过。 |

</details>

#### MVG 第四十二阶段调查与缺口

固定版本下，macOS 与 iPad Pro 13 英寸（M5）模拟器均完成 1,679 对参考图调查。严格子集每端 450 例两后端均通过。两端均未成功注册 NotoColorEmoji.ttf，依赖该字体的结果需要单独核验。

| 平台 | 系统匹配 | Metal 匹配 | 同时匹配 | 仅系统匹配 | 仅 Metal 匹配 |
| --- | ---: | ---: | ---: | ---: | ---: |
| macOS | 1318 | 1320 | 1318 | 0 | 2 |
| iPad 模拟器 | 1318 | 1320 | 1318 | 0 | 2 |

1. 两端各有 7 例在解析阶段停止，176 例在场景构建阶段停止。filters 的 397 例中，344 例匹配、49 例超差、3 例场景停止，另有 1 例超大模糊半径触发绘制预算限制。剩余 3 例滤镜场景失败为 1 个超大滤镜区域和 2 个模板循环。
   - 25 个非法参数或无效区域用例恢复场景构建，21 例通过双后端参考图对照。两例越界饱和度标为 UB。两个本地 URL 缺失用例的参考图分别保留部分滤镜或隐藏对象，当前按规则保留未过滤原图。原图和判定阈值保持原样。
   - 34 个滤镜输入和引用样例恢复场景构建，26 个通过双后端参考图对照。6 个画刷输入样例和 enable-background/with-mask 的参考素材标为 UB。enable-background/inherit 的参考图包含两层祖先的内容，当前按显式继承得到的 new 值重新建立背景。8 例均保留在全量调查中。
   - feTile 的 7 例均进入绘制，3 例双后端匹配并进入严格集。3 个 with-subregion 用例的参考图在半像素偏移处使用整像素硬边，当前保留覆盖率，原始平均通道差约为 3.06–3.27。complex-transform 的参考图标为 UB。保留原参考图及比较阈值。独立像素用例检查命名结果、负向回绕、输入与输出裁剪、分数像素接缝及 Metal 局部重放。
2. feTurbulence 的 19 例全部通过场景构建，17 例双后端匹配进入严格集。primitiveUnits=objectBoundingBox 的参考图与用户坐标下的 baseFrequency=0.05-0.05 相同，当前按包围盒换算，两后端平均通道差约为 8.21。stitchTiles=stitch 参考图标为 UB，两后端平均通道差约为 15.63。独立用例核验拼接边界、种子重现、子区域及两后端像素一致性。参考图及比较阈值保持原样。
   - feConvolveMatrix 的 25 个用例均进入绘制。10 个双后端匹配，15 个仍超差。9 个无效核尺寸、矩阵长度或目标点样例采用输入传递，参考图中的滤镜内容为空。divisor=0 使用默认除数，参考图中的滤镜内容为空。4 个参考图标为 UB，涵盖 3 个极端或非零 bias 用例和 1 个跨周期循环边缘用例。edgeMode=none 的系统与 Metal 平均 RGBA 差约为 3.023 和 3.016，白底差约为 0.060 和 0.063。解析阶段剩余 7 例为 4 例 DTD 或实体声明、1 例 Windows-1251 编码及 2 例无效根尺寸。
   - two-urls 的填色接模糊已进入严格集。two-exact-urls 参考图只有 UB 字样，实际执行两次模糊。url-and-grayscale 参考图中心灰度为 122，CSS 按 sRGB 对 seagreen 求灰度约为 116，系统和 Metal 的平均通道差约 3.56 和 3.57，均超过阈值 3。两例仍按原图记录超差。one-invalid-url-in-list 的参考图继续执行其余函数。当前整条声明失效，原图保持可见。重复偏移、分段裁切、颜色及透明度另有像素断言。
   - feGaussianBlur 的 13 例中 12 例匹配，超大半径仍触发预算限制。CSS blur 的 6 例均匹配。feColorMatrix 的 16 例中 14 例匹配，另 2 例越界饱和度的参考图标为 UB。原有匹配无回退，两端所有样例判定一致。mask 目录 39 例中，两平台均有 6 例在场景阶段停止，on-a-horizontal-line.svg 在绘制或录制阶段失败。其余 32 例两端均匹配。
3. 两端系统后端的 painting/mix-blend-mode/color-dodge.svg 平均通道差约 6.55。独立 Core Graphics 测试中，在绿色分量为 0.5 的不透明背景上混合半透明黄色，绿色输出为 1，SVG 预期约为 0.75。当时该样本保留在全量调查中，Metal 单独断言通道结果。其余 21 个混合与隔离样本进入双后端严格集。系统后端的修复及现行双后端验收见[第一百阶段](#mvg-第一百阶段背景继承颜色回退外部引用与色彩减淡)。
4. painting/stroke-linecap 的 9 项和路径文字的 17 项、writing-mode 的 21 项纳入严格集。writing-mode 共 23 项，余下的 tb-with-rotate 和 tb-with-rotate-and-underline 参考图均标为 UB，仍按原始 RGBA 计为超差。text/textPath 目录 44 项在两端各后端均有 38 项匹配，全部进入绘制，6 项像素超差。
   - writing-mode=tb 已匹配。complex 的参考图仅含 UB 标记，实际图已渲染，仍计为超差。method=stretch 的参考 PNG 与 simple-case 完全相同，另用曲线上的大写 H 验证双侧墨迹扩展、选区、命中和局部重放。
   - 3 项内联路径与 link-to-rect 的参考图为白底，实际输出保留透明度。合成至白底后，前三项的系统和 Metal 平均通道差分别为 0.620013、0.652377，矩形为 0.620553、0.633996。四项仍计为超差。
   - with-baseline-shift-and-rotate 标为 UB，白底合成后仍超差，单独保留记录。
5. 像素对照不验证交互。已在两端复现 fill 为 none、stroke-width 为 4、pointer-events 为 stroke 的水平线中心无法命中。应补描边轮廓、虚线空隙、端帽、非缩放描边和裁剪交集的命中断言。

#### MVG 第四十三阶段滤镜差异复核

- 两个 `feColorMatrix type="saturate"` 用例使用 `-0.5` 与 `99999`。共享场景依照 [Filter Effects Level 1 的 feColorMatrix 定义](https://www.w3.org/TR/filter-effects-1/#feColorMatrixElement) 将有限实数编译成矩阵，沿用矩阵系数上限和滤镜插值空间。CSS `saturate()` 仍按自身的非负参数语法处理。两例的 SVG 标题均标为 UB，参考 PNG 字节相同。保留上游图像与比较阈值，另用独立期望像素验证负系数产生的颜色以及大系数后的通道裁剪。
- `invalid-FuncIRI.svg` 的参考图隐藏对象，`one-invalid-url-in-list.svg` 的参考图保留其他滤镜函数。根据 [Filter Effects Level 1 的 filter 属性定义](https://www.w3.org/TR/filter-effects-1/#FilterProperty)，缺失或类型错误的引用使整条滤镜链失效。两个后端沿用同一场景回退，用独立像素断言验证原色、透明度，以及缺失引用两侧的滤镜函数均未执行。

两个平台测得相同的平均 RGBA 通道差。四例仍计入全量调查的参考图超差。

| 用例 | 系统 | Metal |
| --- | ---: | ---: |
| `type=saturate-with-a-large-coefficient.svg` | 92.717 | 92.769 |
| `type=saturate-with-negative-coefficient.svg` | 69.060 | 69.125 |
| `invalid-FuncIRI.svg` | 81.601 | 81.603 |
| `one-invalid-url-in-list.svg` | 39.521 | 39.523 |

#### MVG 第四十四阶段滤镜场景恢复

- `huge-region.svg` 声明的 100,000 × 100,000 区域会超出离屏预算。由路径墨迹和有限高斯核确定实际表面，保留原语子区域的裁剪位置，再按原预算检查。对照用例比较缩减表面与正常尺寸表面的整张输出，并验证 Metal 局部重放。回归另检查字节预算的边界和不适合缩减的场景。
- `recursive-xlink-href.svg` 和 `self-recursive-xlink-href.svg` 都保留直接引用的滤镜原语。循环边按无效引用处理，滤镜模板的场景恢复保留入口本身和非循环前缀，并继续拒绝外部资源。测试用不同的属性和模糊半径验证循环成员之间不会相互继承。[SVG 2 引用规则](https://www.w3.org/TR/SVG2/linking.html#definitions)

两端的平均 RGBA 通道差相同，三个样本超过 32 的像素占比均为零。

| 用例 | 系统 | Metal |
| --- | ---: | ---: |
| `huge-region.svg` | 0.425 | 0.429 |
| `recursive-xlink-href.svg` | 0.399 | 0.404 |
| `self-recursive-xlink-href.svg` | 0.399 | 0.404 |

#### MVG 第四十五阶段宽高斯核

`huge-stdDeviation.svg` 在 500 × 500 的参考图倍率下使用标准差 2,500 设备像素。完整高斯核按三倍标准差截断并归一化，区域外按透明黑计入。基于 400 × 400 像素实色矩形，离散高斯在中心的理论 Alpha 约为 1/255，原参考图中心为 197/255。两端的系统和 Metal 路径均进入绘制，平均 RGBA 通道差分别约为 57.535 和 57.537，仍保留为调查差异。原图及严格阈值保持原样。[Filter Effects Level 1 高斯模糊](https://www.w3.org/TR/filter-effects-1/#feGaussianBlurElement)

[专项像素测试](../MVG/Tests/SVGRendererTests/SVGTests.swift)用独立的离散高斯求和核验混合半径、双轴宽核、半透明输入、两种插值空间和原语子区域。Metal 局部重放与整页裁切逐字节比较。

#### MVG 第四十六阶段参考图溯源

固定版的 `huge-stdDeviation.png` 与 2020 年提交中的 `png/e-feGaussianBlur-002.png` 逐字节相同。2018 年收录时的图像中心 Alpha 为 195/255，2020 年更新为 197/255。对应的 SVG 一直使用 `stdDeviation="1000"`。历史仓库保留了 PNG 和手工对照结果，生成工具的具体版本没有记录。[2018 年收录](https://github.com/linebender/resvg-test-suite/commit/33e5e1ad00a6f9122f835d7a96b85e92e09b6ee3) · [2020 年参考图更新](https://github.com/linebender/resvg-test-suite/commit/bb32071cef8b43e75b4f7006d808366ad03f291d)

将 2020 年 PNG 的中心扫描线与 400 像素方形的透明边界模型拟合，连续高斯的有效标准差约为 129 设备像素。按三次居中盒模糊计算，当盒宽为 254 像素时，480 个扫描线样点的 Alpha 均方根差约为 0.37 个 8 位级别。旧图的差异符合显著缩窄的卷积核。拟合无法确定当时使用的渲染器或其精确上限。

同一 SVG 重绘为 500 × 500 时，各输出的 8 位 Alpha 如下。两端系统和 Metal 使用包含透明边界的高斯权重，原 PNG 和判断阈值继续用于全量调查。[resvg v0.51.0](https://github.com/linebender/resvg/releases/tag/v0.51.0)

| 输出 | (10, 10) | (125, 125) | (250, 250) |
| --- | ---: | ---: | ---: |
| 固定参考 PNG | 38 | 130 | 197 |
| 声明标准差 2,500 的离散高斯 | 1 | 1 | 1 |
| macOS 和 iPad 模拟器的系统与 Metal 后端 | 1 | 1 | 1 |
| resvg 0.51.0 | 1 | 1 | 1 |
| librsvg 2.63.5 | 16 | 37 | 58 |

本机 librsvg 从用户单位标准差 128 到 2,500 的多组输出逐像素相同，表明该版本在这组条件下限制了实际核宽。固定参考图仍属于像素超差。只运行目标诊断时可用 `python3 Tests/run-resvg.py --survey --prefix filters/feGaussianBlur/huge-stdDeviation.svg`，iPad 模拟器加上 `--ipad` 和设备标识。

#### MVG 第四十七阶段水平线蒙版

`masking/mask/on-a-horizontal-line.svg` 的线条有可见描边，几何包围盒的高为零。缺省 maskUnits 将区域映射为零高矩形，旧场景仍录入了该区域的离屏裁剪组。系统后端因位图尺寸无效返回 `limitExceeded`，Metal 在录制阶段返回 `invalidGeometry`。共享场景应用空蒙版的透明结果，保留测试图周围的边框。显式使用用户坐标且区域非空时，两种方向的线条都按声明裁切。[SVG 2 对象包围盒](https://www.w3.org/TR/SVG2/coords.html#ObjectBoundingBoxUnits) · [CSS Masking 空蒙版](https://www.w3.org/TR/css-masking-1/#the-mask-image)

固定 PNG 和 resvg 0.51.0 在中心像素的 Alpha 均为 0，librsvg 2.63.5 的同一像素 Alpha 为 255。场景测试覆盖零离屏预算、水平与竖直的退化对象框、裁剪命中和活动展开链上的循环拒绝。滤镜已经输出透明时，蒙版引用的错误仍按原顺序处理。双后端像素测试覆盖用户坐标蒙版、显式零宽蒙版、旁侧对象和 Metal 局部重放。目标用例的平均 RGBA 通道差分别为 0.000988 和 0.003036，超过 32 的像素占比均为零。

#### MVG 第四十八阶段蒙版引用恢复

`masking/mask/` 中 6 个失败用例均恢复场景构建。`mask-type=invalid.svg` 回到亮度模式。`recursive.svg` 和 `self-recursive.svg` 分别在蒙版自身和子元素上截断自引用。这三个用例的系统和 Metal 输出均匹配参考图，纳入严格回归。[mask-type 属性](https://www.w3.org/TR/css-masking-1/#the-mask-type)

| 保留的参考图差异 | 场景处理 |
| --- | --- |
| `invalid-FuncIRI.svg` | 缺失目标产生透明黑蒙版，参考图仍显示绿色矩形。错误类型的本地目标使用同一规则。 |
| `recursive-on-child.svg` | 两个对象分别展开蒙版引用，在各自的活动链上截断循环。上游把切断顺序标为未定义，两个对象都应保留可见的部分。 |
| `recursive-on-self.svg` | 两个蒙版根互相引用，活动链上的两层有效蒙版参与合成。固定 PNG 只保留一层的效果。 |

原 PNG 和阈值保持原样。双后端像素测试分别检查透明结果、非法声明的级联、循环中的多个应用对象和未受影响的内容。[CSS Masking 蒙版源](https://www.w3.org/TR/css-masking-1/#the-mask-image) · [SVG 2 引用规则](https://www.w3.org/TR/SVG2/linking.html#definitions)

#### MVG 第四十九阶段渐变场景恢复

全量调查的 167 个场景构建失败中，25 个来自 `linearGradient`、`radialGradient` 或 `stop`。24 个恢复绘制，其中 19 个在系统和 Metal 两个后端均匹配固定参考图，纳入严格回归。`radialGradient/invalid-xlink-href.svg` 的 `href="rect1"` 缺少片段标记，属于外部相对引用，仍由资源边界拒绝。[SVG 2 绘制服务](https://www.w3.org/TR/SVG2/pservers.html) · [SVG 2 引用分类](https://www.w3.org/TR/SVG2/linking.html#definitions)

| 固定 PNG 标为 UB 的用例 | 双后端结果及交叉对照 |
| --- | --- |
| 线性和径向渐变各一例 `invalid-gradientTransform.svg` | 不可逆变换使填充透明，边框正常绘制。librsvg 2.63.5 同样省去填充，resvg 0.51.0 使用单位变换。 |
| 径向渐变 `invalid-gradientUnits.svg` | 以 objectBoundingBox 绘制径向渐变。resvg 0.51.0 与 librsvg 2.63.5 同样采用该默认值。 |
| 径向渐变 `fr=-1.svg` 和 `negative-r.svg` | 负半径使填充透明，边框正常绘制。两个外部渲染器在这两例均保留了可见填充，表现各异。 |

以上 5 例的固定 PNG 含 UB 标记，仍计为参考图差异。逐像素判定沿用原参考图和阈值。[径向渐变参数](https://www.w3.org/TR/SVG2/pservers.html#RadialGradients)

剩余 143 例场景失败按上游目录分布为文字 41、绘制 38、结构 28、形状 17、裁剪或蒙版 10、绘制服务 9。单项较集中的有 `switch` 13 例、`rect` 12 例、`use` 11 例、`textLength` 11 例和 `tref` 11 例。另有 7 例在 XML 或根几何解析阶段停止。

#### MVG 第五十阶段 switch 与条件处理

13 个 `structure/switch/` 用例和 `masking/clipPath/switch-is-not-a-valid-child.svg` 均从场景构建失败转为匹配参考图。`structure/systemLanguage/` 的 `on-svg.svg`、`on-tspan.svg` 和 `ru-Ru.svg` 从像素差异转为匹配。同目录其余 7 个用例核对已有输出，包括不筛选裁剪及渐变定义自身。上述 24 例全部纳入严格回归。

系统与 Metal 共用条件选择结果。参考测试固定使用 resvg 的通用英语 `en`。以 resvg 0.51.0 实测，`en` 可匹配 `en-GB` 与 `en-US`，仅首选 `en-US` 时选择结果与之不同。场景测试使用显式偏好覆盖地域、大小写、空偏好及备用分支，并核对命中、变换、隐藏分支与文本字符位置。[SVG 1.1 systemLanguage](https://www.w3.org/TR/SVG11/struct.html#SystemLanguageAttribute) · [CSS Masking 裁剪路径](https://www.w3.org/TR/css-masking-1/#ClipPathElement)

#### MVG 第五十一阶段基本形状与长度

16 例形状场景失败恢复绘制，其中矩形 12 例、圆和椭圆 4 例。`painting/marker/invalid-child.svg` 的负高度矩形也被局部省略，主路径恢复绘制。17 例恢复后有 15 例匹配参考图，另有 5 例原先有像素差异的字号或椭圆用例转为匹配。这 20 例纳入严格回归。`text/font-size/named-value.svg` 中的矩形按字号计算，平均通道误差降低。基础形状中剩余的构建失败是 `shapes/path/invalid-transform.svg`。

| 用例 | 参考图差异 |
| --- | --- |
| `shapes/rect/ex-values.svg` | 固定 PNG 的绿色矩形从 20 用户单位开始，对应 40 字号的 0.5 em。测试字体 Noto Sans 的 x 高度为 536/1000 em，两个后端按该字体度量绘制。 |
| `shapes/rect/ic-values.svg` | 固定 PNG 和 resvg 0.51.0 都只绘制外框。两个后端从表意字推进量求得正尺寸，绘制可见的绿色矩形。 |

这两例沿用原参考图的像素差异判定。专项测试核对非法尺寸、圆角互补后的独立钳制、零圆角、错误位置、相邻图形命中、字体度量回退及 `use` 实例的字号继承。[CSS Values 4 字体度量](https://www.w3.org/TR/css-values-4/#font-relative-lengths)

#### MVG 第五十二阶段 use 引用恢复

`structure/use/` 的 7 个循环和 3 个无效目标用例恢复绘制。引用只在当前展开链上判环。自引用、祖先引用、缺失片段和非绘制目标在建立命令、命中范围和无障碍记录之前跳过。沿实例目标的子节点重入当前绘制流中的活跃节点时，截断该分支。跨绘制流的循环沿用各特效的判环规则。有效实例继续按自己的变换、样式和引用链展开。外部文件用例 `xlink-to-an-external-file.svg` 仍由资源边界拒绝。专项测试覆盖两种循环闭合方式、相邻图形、重复实例、`href` 优先级、未知元素中的合法目标、非 SVG 命名空间和展开配额。[SVG 2 use 引用与实例树](https://www.w3.org/TR/SVG2/struct.html#UseElement)

`structure/svg/rect-inside-a-non-SVG-element.svg` 和 `text/tspan/outside-the-text.svg` 同时恢复绘制。以上 12 例均匹配参考图并纳入严格回归。另有两个 `text/tref/` 用例继续报 `unsupported("tref")`，错误位置从外层非绘制元素前进到文字引用处理。

#### MVG 第五十三阶段裁剪与标记容错

6 个裁剪用例和 7 个标记用例恢复绘制并匹配两个后端的参考图，均加入严格回归。专项测试验证循环裁剪保留有效轮廓交集，空裁剪会屏蔽命中，忽略裁剪中的图片时无需解码。滤镜区域为空时跳过已透明输出的裁剪。标记测试验证合法的嵌套放置、每个顶点各自展开、单位回退和非正尺寸。裁剪目录剩余 3 例构建失败均涉及 CSS `circle()` 裁剪及参考框，属于基本形状裁剪能力。

#### MVG 第五十四阶段文字长度与字形调整

16 个 `textLength` 相关场景恢复绘制。15 例匹配系统和 Metal 的参考图并纳入严格回归。专项测试核对字形宽度、连续下划线、内层长度与外层锚定、选择几何、竖排与路径推进、单簇及无效长度处理。

`text/lengthAdjust/vertical.svg` 保留像素差异记录。两端的字形沿竖排轴缩放，字形的纵向范围与参考图一致。偏差主要来自旧式 `tb` 的横向基线，在 500 像素参考图上约为 15 像素。用 resvg 0.51.0 移除该样本的 `textLength` 后，参考实现的横向字形范围一致。用该版本重绘 `text/writing-mode/tb.svg` 时，字形比该用例的固定 PNG 向左约 19 像素。实现沿用第二十一阶段的旧式基线，保留两组参考结果供后续比较。[resvg 0.51.0 竖排定位](https://github.com/linebender/resvg/blob/v0.51.0/crates/usvg/src/text/layout.rs#L984)

#### MVG 第五十五阶段 tref 文字引用

`text/tref/` 的 11 例和 `painting/display/none-on-tref.svg` 恢复场景构建，系统与 Metal 均匹配固定参考图并纳入严格回归。专项测试检查子节点前后的字符顺序、引用位置的样式和空格、源文本的命中与选区、失效引用对后续坐标的影响、文档间 ID 隔离及重复引用的预算消耗。外部文件用例通过已有资源表提供 `resources/simple-text.svg`，其余来源沿用文档资源边界。

#### MVG 第五十六阶段图案引用与参数容错

[专项测试](Tests/SVGTests/EffectTests.swift)覆盖互相引用的模板、本地缺失或类型错误的模板、通过别名引用活动单元、退化包围盒描边、显式画刷回退、命中和离屏分配前的预算校验。填充、描边和滤镜的 FillPaint / StrokePaint 共用图案绑定。跳过无效画刷后，原有的透明度与绘制顺序继续生效。

恢复构建的 11 例包括 8 个图案样本、2 个零包围盒描边样本和 1 个指向不可用局部画刷的描边样本。其中 7 例匹配双后端参考图。另有 6 个原有图案坐标差异修复，一并加入严格回归。

第五十六阶段中，三个循环图案已在 Metal 后端匹配固定参考图。对 `self-recursive.svg` 的 500×500 系统图取样，绿色横线间距为 62 像素，参考图的间距交替为 62 和 63 像素，到了第七条线中心已偏移 3.5 像素。分数像素平铺已在下一阶段修复。`invalid-patternTransform.svg` 的变换不可逆，两后端均省略图案并保留描边。该用例在固定测试集标记为未定义行为，固定 PNG 是 UB 占位图，resvg 0.51.0 则仍绘制图案。该差异保留在全量调查中。

#### MVG 第五十七阶段图案分数像素平铺

系统后端基于实际图案周期逐单元放置位图，避免 Quartz 原生平铺的取整误差随重复次数累积。[系统像素测试](../MVG/Tests/SVGRendererTests/MetalCanvasTests.swift)在 1× 和 1.5× 画布上检验非整数单元尺寸与原点，覆盖相位原点两侧的着色区、留空区和裁剪。

`recursive-on-child.svg`、`self-recursive-on-child.svg`、`self-recursive.svg` 和 `out-of-order-referencing.svg` 在两种后端均匹配固定参考图，加入严格回归。`self-recursive.svg` 的系统图平均每通道绝对误差由 3.602 降至 0.580，沿用原有像素判定阈值。

#### MVG 第五十八阶段图案视口与变换原点

`patternContentUnits-with-viewBox.svg` 的图案单元由非正方形对象框映射到用户空间。此前先在归一化单元内等比缩放，再经对象框的非等比映射，导致色块比例和居中偏移。修复后系统和 Metal 的平均每通道绝对误差分别由 10.554 和 10.432 降至 0.638 和 0.457。两个 `on-pattern-*` 变换原点用例也匹配双后端参考图。三个用例加入严格回归。[场景单元测试](Tests/SVGTests/EffectTests.swift)直接断言内容映射与变换原点，覆盖对象框比例、用户视口、轴关键字、百分比和样式表优先级。

剩余与图案相关的参考图差异分两类。

- `overflow=visible.svg`、`invalid-patternTransform.svg` 和 `in=FillPaint-with-pattern.svg` 标记为 UB，固定集三张 PNG 的 SHA-256 完全一致，图像为带边框的 UB 字样占位图。用 resvg 0.51.0 重绘时，前两例绘制图案，第三例报告不支持 FillPaint 输入。继续使用现有的单元裁剪、不可逆变换回退及独立 FillPaint 图案输入。
- 第五十八阶段的 `painting/context/` 三个 `<use>` 图案用例因缺少宿主画刷绑定而有差异。第五十九阶段补齐了绑定与坐标映射。

#### MVG 第五十九阶段 use 上下文图案

`with-pattern-in-use.svg` 与 `with-pattern-and-transform-in-use.svg` 在系统与 Metal 均匹配固定参考图，纳入严格回归。共享场景还应用默认视口参考框的显式变换原点，以正确放置旋转和缩放的图形。专项测试覆盖同一宿主内不同子节点的相位连续性、独立的描边画刷、嵌套引用、退化包围盒与宿主备用色。[场景测试](Tests/SVGTests/EffectTests.swift)

`with-pattern-objectBoundingBox-in-use.svg` 的系统、Metal 平均每通道绝对误差由约 19.62 降至约 5.09 和 5.08。固定参考图与 resvg 0.51.0 重新生成的 PNG 之间的平均预乘通道误差为 5.128。macOS 和 iPad 模拟器与 0.51.0 图像对照均匹配，系统、Metal 误差分别为 0.357 和 0.786。该例同时保留在固定套件的全量对照中，判定阈值保持原值。标记上下文图案和文字图案仍是独立能力。[resvg 0.51.0](https://github.com/linebender/resvg/releases/tag/v0.51.0)

#### MVG 第六十阶段填色、描边与绘制顺序容错

SVG 级联在选取胜出声明前检查填色、描边、透明度和绘制顺序。非法字面值让位于其他声明，
自定义属性展开得到非法值时保留继承值或初始值。局部画刷引用指向缺失节点或非画刷节点
时，当前绘制层使用显式备用色，没有备用色时跳过该层。旧式 ICC 声明保留其 sRGB 备用色，
有效的渐变仍优先。外部地址继续交由资源授权边界处理。

描边语法检查覆盖线帽、连接、尖角限制、线宽与虚线列表。保留虚线数量限制、百分比求值和
数学表达式中的空格。非法 `paint-order` 按级联回退，省略的绘制操作按默认顺序补齐。
当时 `arcs` 与 `miter-clip` 使用共享的尖角连接绘制。系统与 Metal 读取同一份绘制命令。
[SVG 2 绘制规则](https://www.w3.org/TR/SVG2/painting.html) ·
[SVG 1.1 画刷和 ICC 备用色](https://www.w3.org/TR/SVG11/painting.html#SpecifyingPaint) ·
[场景回归测试](Tests/SVGTests/SVGTests.swift)

macOS 和 iPad 模拟器各完成 1,679 例固定参考图对照。场景构建失败由 48 降至 24，
恢复绘制的 24 例中有 21 例匹配双后端参考图。新增 19 例严格回归，本阶段验证的
像素严格集共 613 例。系统匹配 1,488 例，Metal 匹配 1,489 例。
继承引用普通图形的 `structure/g/recursive-inheritance.svg` 也恢复并匹配。
合入既有差异验收规则后，两端的默认严格集各为 616 例，1,229 个渲染结果匹配，
3 个结果符合既有差异预期。

恢复后仍有三例像素差异。`painting/fill/icc-color.svg` 使用声明的 sRGB 备用色，
固定 PNG 留空。`painting/stroke-linejoin/arcs.svg` 使用尖角连接近似。
`painting/stroke-width/negative.svg` 忽略非法线宽并按级联继续描边，固定 PNG 使用 UB 占位图。
`miter-clip.svg` 当时的近似结果落在参考图阈值内，第一百零四阶段加入了独立几何回归。

#### MVG 第六十一阶段文字与 marker 的上下文图案

文字填充和描边以字形墨迹作为 Alpha 蒙版，并复用路径图案的平铺与合成命令。
对象框图案在声明它的文字节点上汇总字形单元，继承该画刷的 `tspan` 共用坐标和相位。
旋转、路径文字和装饰线保留原有布局。装饰线默认沿用声明处的图案填色及透明度，
显式装饰色继续使用指定颜色。图案描边沿用字形轮廓，文本命中仍使用布局几何。

marker 的 `context-fill` 和 `context-stroke` 分别取宿主已经绑定的图案。标记放置和
内部变换的逆映射把图案锚定回宿主坐标，保留宿主对象框、平铺原点与相位。
复用图案展开的活动引用检查、离屏表面预算和共享绘制顺序。
[SVG 2 上下文画刷](https://www.w3.org/TR/SVG2/painting.html#SpecifyingPaint) ·
[SVG 2 文字装饰](https://www.w3.org/TR/SVG2/text.html#TextDecoration) ·
[SVG 2 字形单元包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

macOS 和 iPad Pro 13 英寸（M5）模拟器分别用 HarfBuzz 与 Core Text 对照固定套件的
1,679 对 SVG 和参考图。文字图案填充、文字图案描边、带图案下划线的旋转文字，以及
marker 上下文图案从场景构建失败转为双后端像素匹配。文字 `paint-order` 也从像素差异
转为匹配，`tspan` 绘制顺序用例的平均通道误差由约 2.09 降至约 0.40。
其余用例的判定和像素指标保持一致。严格集由 616 扩至 621 例，每组双后端对照得到
1,239 项匹配和 3 项既有已知差异。

全量对照继续报告第五十八阶段记录的三个占位参考图，以及第五十九阶段记录的
`with-pattern-objectBoundingBox-in-use.svg` 固定参考图差异。沿用相同的判定阈值。

#### MVG 第六十二阶段收尾场景构建失败

- 空参数 `circle()` 由共享场景生成圆形轮廓，默认使用对象包围盒，也支持指定
  `stroke-box` 和 `view-box`。裁剪与命中复用同一轮廓。椭圆、圆和矩形使用各轴按
  半线宽扩展的描边框，其他路径使用保守描边边界。视口框保留 `viewBox` 的非零原点。
  [CSS Masking 裁剪形状](https://www.w3.org/TR/css-masking/#the-clip-path)
- 非法元素变换回退到单位矩阵，保留合法兄弟节点和路径。渐变模板的无效裸 ID 不参与
  继承，渐变自己的色标继续生效。
- 外部 `use` 只从宿主提供的资源表打开本地 SVG 片段。外部子场景使用自身的文档与
  定义表，继承宿主样式并共享遍历、路径、图片与离屏预算。SVG 图片使用相同的外部
  文档作用域和活动链截断递归。未提供的嵌套图片留空，外部 `use` 仍要求资源明确供给。
- SVG 字号、字重和文本锚点的非法声明在级联阶段回退，零字号不生成字形，子级显式
  正字号仍可绘制。文本定位接受 `em` 和 `ex`，无效旋转列表忽略。字素簇使用第一个
  标量的样式、绝对位置与旋转，相对偏移移至下一簇，保留原始文本索引。
  [SVG 2 文本定位](https://www.w3.org/TR/SVG/text.html#TextLayoutAlgorithm)

macOS 和 iPad Pro 13 英寸（M5）模拟器完成固定套件的 1,679 例对照，系统和 Metal 的
场景构建失败均从 20 降至 0。20 例中，13 例直接匹配，另外 3 例在白底合成后匹配。
严格集从 621 扩至 637 例，白底用例同时校验原始 RGBA 判定和白底误差。两种字体后端
的全量系统和 Metal 分别匹配 1,506、1,507 例，解析失败仍为 7。

剩余 4 项本阶段恢复绘制后的参考差异分别是负字号和跨 `tspan` 拆字素的占位 PNG，
复合彩色 emoji，以及 `em-and-ex-coordinates.svg` 的 `ex` 求值。前两张 PNG 和第五十八
阶段记录的 UB 占位图字节相同。用 resvg 0.51.0 重绘最后一例，把 `y="3.1ex"` 替换为
`y="99.2"` 得到完全相同的像素，等价于以 `0.5em` 作为 `ex`。本实现有字体度量时使用
实际 x-height，套件 Noto Sans Regular 字面为 `0.536em`。

#### MVG 第六十三阶段文档解析收尾

[XML 输入预检](Sources/SVG/SVGCore/XMLInput.swift)在平台解析器前统一处理编码与声明。
Windows-1251 按 XML 声明转成 UTF-8，同时更新声明，正文、属性与 CDATA 使用一致编码。
原始数据、转码结果均计入文档字节上限。第 311 阶段起另支持 ISO-8859-1。仅允许根元素前显式声明 text/css 和受限相对路径 href 的 xml-stylesheet，通过已有 CSS 导入配额与宿主资源表加载，禁止网络和文件系统访问。

旧式 SVG 的 DOCTYPE 允许 SVG 1.0/1.1 标准 PUBLIC 标识独立出现。内部子集仅允许通用字面实体与 id ID #REQUIRED 或 #IMPLIED 属性声明。预检移除外部标识，重建已校验的内部
子集后再解析，保留正文元素、属性引号和命名空间的 XML 语义。字面量内禁止再引用实体，
也禁止声明或处理指令。最多接受 256 项声明，引用次数受访问预算约束，展开按字面量
UTF-8 字节上界计入输入配额。外部解析仍关闭，被展开的元素仍经过节点、深度和静态 SVG 检查。
[XML 1.0 实体与引用处理](https://www.w3.org/TR/xml/#entproc)

根元素的显式绝对宽或高小于等于零时，保留有效的文档模型，固有尺寸为空，使用宿主
提供的正尺寸作为透明场景的逻辑视口，缺省为 `300×150`。场景不产生根节点的绘制或命中区域。
[SVG 2 视口尺寸](https://www.w3.org/TR/SVG/coords.html#InitialViewport)

macOS 和 iPad Pro 13 英寸（M5）模拟器分别用 HarfBuzz、Core Text 完成固定套件
1,679 例的系统与 Metal 对照。剩余 7 个解析失败用例全部直接匹配参考图，新纳入严格集，
严格集由 637 扩至 644 例。全量系统匹配 1,513 例，Metal 匹配 1,514 例，文档解析和
场景构建失败均为 0。原有 1,672 例的判定和像素指标保持一致。

#### MVG 第六十四阶段文字像素差异

收集文字片段后先按完整字素簇对齐范围，再从合法簇边界上的绝对坐标切分定位块。
簇内跳过的 `x`、`y` 不再在下一簇前留下分段，塑形器能继续计算跨该边界的字偶距。
标量索引、跨元素的首标量样式和相对偏移向后累加的规则沿用现有设计。
[SVG 2 文本定位](https://www.w3.org/TR/SVG/text.html#TextLayoutAlgorithm)

第六十二阶段留下的四个用例继续比较固定 PNG，并另行比较同一后端渲染明确写出坐标或样式的
等价 SVG。等价版本要求逐字节匹配，固定 PNG 各自的差异判定和阈值保持原值。

| 固定用例 | 差异证据与等价对照 |
| --- | --- |
| `negative-size.svg` | 固定 PNG 与下例及 `overflow=visible.png` 的 UB 占位图字节相同。等价文档显式使用非法声明回退后的字号 16。 |
| `complex-grapheme-split-by-tspan.svg` | 固定 PNG 是同一占位图。等价文档在两个元素中各写一个完整的组合字素，验证首标量决定整簇样式。 |
| `compound-emojis-and-coordinates-list.svg` | 旧 PNG 的笑脸、螃蟹和彩虹旗基线为 90、130、150。用 resvg 0.51.0 显式给三个字素设置这组坐标，彩色像素的主要连通区域与旧图位置相差至多 1 像素。按 SVG 2 标量列表定位时，等价 SVG 使用 90、111、130。HarfBuzz 的原始输出另与 resvg 0.51.0 的显式标量坐标图对照，ImageMagick 归一化平均绝对误差约为 0.0011。 |
| `em-and-ex-coordinates.svg` | 固定图使用 `0.5em` 估算。套件 Noto Sans Regular 的 `sxHeight` 为 536，`unitsPerEm` 为 1000。等价 SVG 使用测得的 x-height 将坐标直接写成 `x=32`、`y=106.3424`。[CSS 字体相对长度](https://www.w3.org/TR/css-values-4/#font-relative-lengths) |

另用含组合字符和字偶距的短文本验证，被忽略的绝对坐标不改变字形、插入符或系统与
Metal 的画布像素。以上四个固定参考用例的等价检查随套件默认字体组合执行。
HarfBuzz 使用套件 Noto Color Emoji，Core Text 注册该字体失败时使用系统回退。

macOS 与 iPad Pro 13 英寸（M5）模拟器分别用 HarfBuzz、Core Text 完成 1,679 例全量
调查和 648 例严格回归。四个用例的原文与等价文档在各后端分别逐字节匹配。
固定 PNG 的原始全量判定和像素指标无变化，系统匹配 1,513 例，Metal 匹配 1,514 例，
文档解析和场景构建失败均为 0。

#### MVG 第六十五阶段像素差异归类与曲线虚线

以第六十四阶段 HarfBuzz、Core Text 在 macOS 及 iPad 模拟器的全量报告取并集，按用例
去重。167 例至少有一条系统或 Metal 记录与固定 PNG 有差异。先按可验证的参考图证据
归类，再查找共享实现问题。字节相同的 PNG 只有确认其图案或预期效果后才划入相应类别。

| 根因或证据 | 基线用例数 | 本阶段判断 |
| --- | ---: | --- |
| UB 占位参考图 | 56 | PNG 的 SHA-256 与已确认的 UB 占位图相同。 |
| 不透明白底参考图 | 8 | PNG 本身不透明。白底合成后，所有差异记录落入现有像素阈值。 |
| 滤镜透明度或合成差异 | 16 | 白底合成后落入现有阈值，但 PNG 含透明度。保留原始判定，具体 Alpha 分歧待查。 |
| 圆形虚线 | 14 | 共享路径从十二点钟开始，导致虚线相位偏移，其中两例还需要解析字体相对单位。 |
| 无效卷积参数的回退 | 10 | 固定图只保留外框，当前实现透传输入。对 `order=0`、缺失矩阵、越界 `targetX` 等在 resvg 0.51.0 中重绘，仍有原图差异。 |
| 历史文字参考图 | 2 | 第六十四阶段已通过显式坐标等价检查。两张文字占位图已经计入第一行。 |
| 字体配置 | 2 | `emojis.svg` 与 `xml-lang=ja.svg` 的原图判定随塑形与回退字体配置变化。 |
| 待定位 | 59 | 按特性分为绘制 16、结构 13、文字 8、滤镜 7、蒙版与裁剪 6、形状 6、画刷 3。特性分类仅用于继续排查。 |

虚线是已确认影响用例最多的同类实现问题。SVG 的圆和椭圆现在共享从三点钟位置顺时针
开始的闭合轮廓，文字路径复用该轮廓。虚线长度和相位中的字体单位以声明处的字号或
字体度量解析，继承的百分比仍按使用处视口的归一化对角线求值。系统与 Metal 共用解析后的
虚线段和轮廓起点。[SVG 2 基本形状](https://www.w3.org/TR/SVG/shapes#CircleElement) ·
[SVG 2 虚线描边](https://www.w3.org/TR/SVG2/painting.html#StrokeDashing)

macOS 和 iPad 模拟器分别用 HarfBuzz、Core Text 完成 1,679 例全量对照和 662 例严格
回归。14 个虚线用例从差异变为系统、Metal 双后端匹配。系统匹配增至 1,527 例，
Metal 增至 1,528 例。其余用例的原始参考图判定和像素指标一致，解析与场景构建失败均为 0。
另用三点钟处的椭圆虚线和继承字号验证两个渲染器的完整画布与局部重放。

#### MVG 第六十六阶段滤镜透明度与合成

逐例读取第六十五阶段的 16 个透明度用例。将固定 PNG 的直通 RGBA 转为预乘值，
核对 ImageIO 解码，再用同一输入和 500 × 500 尺寸在 resvg 0.51.0 上重绘。
固定 PNG 的解码值一致，差异分为以下两类。

| 用例 | 数量 | 证据与处理 |
| --- | ---: | --- |
| `feTile/with-subregion-{1,2,3}` | 3 | `feOffset` 在设备像素网格上移动 12.5 px。插值留下半透明首行和首列，随后被平铺放大。两个后端将平铺图中的显式 `feOffset` 量化为整像素平移，正负半像素均远离零取整。 |
| `filter/` 下的高斯模糊、滤镜模板与子区域用例 | 9 | 固定 PNG 的主体 Alpha 与扣除白底分量后的数值一致。例如模板用例中心的预乘 RGBA 为 `(0,93,40,209)`，两个后端和 resvg 重绘的中心 Alpha 为 255，白底合成后颜色近似等价。 |
| `feSpecularLighting` 的点光源和两个聚光灯用例 | 3 | 点光源中心在固定图中 Alpha 为 0，重绘和两后端的高光均为 255。另取高光外的部分覆盖和透明区域验证反射。 |
| `feConvolveMatrix/edgeMode=none` | 1 | `(126,126)` 的固定参考 Alpha 为 80，重绘及两后端均为 220。内部样点仍保留原图案约 75% 的不透明度。 |

平铺的输入周期与输出子区域继续取自声明，局部重放沿用整张滤镜的像素网格。CSS
投影和 SVG `feDropShadow` 走原有路径。设备像素平移与
[resvg 0.51.0 使用的 filtra 0.1.0 规划](https://docs.rs/crate/filtra/0.1.0/source/src/plan/planner.rs)
一致。合成验证依据 [Filter Effects 1](https://www.w3.org/TR/filter-effects-1/)。

3 个平铺用例使用原 PNG 的 RGBA 阈值。13 个参考 Alpha 差异继续保留原始超差判定，
严格回归同时检查整图白底合成和逐例透明度采样，覆盖主体、滤镜裁剪及半透明过渡。
采样坐标和范围与运行清单一起定义。[resvg 验收脚本](../../Tests/run-resvg.py)

独立重绘还显示点光源斜面存在采样尺度差异。resvg 0.51.0 将离屏像素差分换算成
用户空间斜率，现有后端在未声明 `kernelUnitLength` 时使用离屏像素尺度。
在 macOS 上以新版参考图直接比较，13 例中有 12 例双后端匹配，点光源的系统与 Metal
平均 RGBA 通道差分别为 4.173 和 4.171。
试验同样的尺度换算使固定测试集内 17 个原本匹配的光照用例超差，因此本阶段保留
现有光照计算，并将该误差单独记录。[filtra 光照实现](https://docs.rs/crate/filtra_kernels/0.1.0/source/src/lighting.rs)

macOS 和 iPad 模拟器分别用 HarfBuzz、Core Text 完成 1,679 例全量对照和 678 例严格
回归。三个平铺用例的平均 RGBA 通道差从 3.06–3.27 降至 0.016–0.018。
另三个 `feTile` 用例误差下降，原判定保持一致。系统和 Metal 分别匹配 1,530 和 1,531 例，
其余用例的像素指标一致，解析和场景构建失败均为 0。

#### MVG 第六十七阶段点光源镜面反射采样

`feSpecularLighting` 使用点光源时，两个后端仍对离屏图像的相邻像素采样，
并按每轴实际比例将一个像素换算为用户空间距离。高度图法线因此与点光源的位置向量
使用相同单位。显式 `kernelUnitLength` 优先。漫反射、远光源及聚光灯继续沿用
既有采样规则。新增非等比放大及缩小用例，逐像素核对隐式默认值与等价的显式步长。
[Filter Effects 1 的表面法线定义](https://www.w3.org/TR/filter-effects-1/#feDiffuseLightingElement)

固定 resvg 测试集有两个点光源镜面反射样例。两例均保留 500 × 500 原始 PNG 的 RGBA
判定，另检查亮区、斜面和裁剪外 Alpha，并与显式 `kernelUnitLength="0.4"` 的重放逐像素
比较。`lighting-color=hsla.svg` 同时用相同 RGB 的不透明 HSL 验证光源颜色的 Alpha
不影响镜面反射。该 PNG 的斜面覆盖来自早期采样，新的 RGBA 超差仍在报告中可见。
两例另用原 SVG 在 resvg 0.51.0 重新生成参考图，按同一 RGBA 阈值对照。

| resvg 0.51.0 重绘 | 系统平均 RGBA 通道差 | Metal 平均 RGBA 通道差 |
| --- | ---: | ---: |
| `with-fePointLight.svg` | 4.173 → 0.762 | 4.171 → 0.430 |
| `lighting-color=hsla.svg` | 0.503 | 0.303 |

两端的四组独立重绘比较均匹配。点光源斜面样点 `(150,150)` 的重绘 Alpha 为 47，
修复后系统和 Metal 分别为 52 和 47。原始参考图和全图阈值继续用于固定版本调查。

两端的 HarfBuzz 与 Core Text 配置均通过 678 例严格回归，并完成 1,679 例全量调查。
两个点光源样例以外的 1,677 例原始像素指标一致。HSLA 用例与固定旧图的平均通道差
为 3.310 和 3.317，严格回归同时检查新版重绘采样与显式步长等价性。

#### MVG 第六十八阶段光照差异核查与聚光镜面反射

从固定套件选出含 `feDiffuseLighting` 或 `feSpecularLighting` 的 50 例，按原版本
PNG 的画布尺寸用 resvg 0.51.0 重绘。固定套件的 4 个原始超差用例都与重绘匹配，
其中两个点光源沿用第六十七阶段验证。两个聚光镜面用例的固定图 Alpha 差异继续
记录。独立重绘和显式步长对照还表明，聚光镜面法线计算的默认步长需要使用与光线向量
相同的用户空间单位。两个后端现在按各自离屏表面的 X、Y 比例换算相邻像素间距。
显式 `kernelUnitLength` 继续优先，聚光锥和衰减沿用原计算。[Filter Effects 1](https://www.w3.org/TR/filter-effects-1/#feSpecularLightingElement)

| 聚光镜面对新版重绘 | 系统平均 RGBA 通道差 | Metal 平均 RGBA 通道差 |
| --- | ---: | ---: |
| `with-feSpotLight-and-specular-and-exponent.svg` | 1.539 → 0.436 | 1.537 → 0.251 |
| `with-feSpotLight-and-specularConstant=5.svg` | 0.570 → 0.410 | 0.572 → 0.384 |
| `with-feSpotLight.svg` | 0.378 → 0.164 | 0.380 → 0.132 |

三个聚光样例均对照显式 `kernelUnitLength="0.4"`，两个原始超差样例另检查斜面
Alpha。例如第一例在 `(200,140)` 的 Alpha 从 41 降至 31，与重绘一致。基础聚光
用例与固定 PNG 的误差变为 0.447 和 0.448，仍在原阈值内。独立的非等比缩放测试
覆盖点光源和聚光镜面反射，并检查聚光锥内的高光可见。

50 例中另有 20 例匹配固定图、与重绘超差，以下对照用于保留兼容范围。

| 差异组 | 数量 | 对照结果 |
| --- | ---: | --- |
| 漫反射与远光源镜面反射的默认法线尺度 | 16 | 14 例漫反射、1 例聚光漫反射和 1 例远光源镜面。以 2.5 倍离屏比例折算 `surfaceScale` 后，单远光源漫反射的重绘与固定图误差由 8.639 降至 0.011，远光源镜面由 6.400 降至 0.079。 |
| `primitiveUnits="objectBoundingBox"` | 2 | 在 resvg 0.51.0 中换成等价的显式用户空间灯位，点光源、聚光灯的重绘与固定图误差分别由 70.520、48.947 降至 1.876、1.146。 |
| 越界反射指数与负聚光焦度 | 2 | 镜面指数 0 在固定图中为透明，重绘出现高光。聚光焦度 −10 在重绘中与显式默认焦度 1 的结果超差，而默认焦度重绘与固定图的误差为 1.019。 |

macOS 和 iPad 模拟器的系统与 Metal 均完成 50 例独立重绘对照，五个点光源和聚光
镜面样例通过独立严格回归。固定套件的 HarfBuzz 与 Core Text 配置各完成 1,679 例
全量对照和 678 例严格回归。所有原始匹配判定一致，像素指标只有三个聚光镜面用例变化。

#### MVG 第六十九阶段默认法线尺度与非等比采样

复核第六十八阶段的 16 个漫反射与远光源镜面用例。保持 SVG、固定 PNG 和原阈值，
另用 resvg 0.51.0 生成对照。在对照副本中以 2.5 倍输出比例折算 `surfaceScale`，
16 张重绘对固定 PNG 的平均 RGBA 通道差均低于 0.944，离群比例均低于 0.003。
这复现了两套参考图的默认法线尺度差异。系统与 Metal 的原用例同时与这 16 张
尺度对照图匹配。

实际偏差出现在非等比缩放。两轴相邻像素在用户空间中的距离分别为 `dx` 与 `dy`，
先前用同一个单位距离估计 X、Y 斜率，会偏转法线。系统与 Metal 现在用面积相同的
正方形像素作为栅格相对尺度，分别按 `dx / sqrt(dx·dy)` 与
`dy / sqrt(dx·dy)` 归一化斜率。等比缩放时两项均为 1。显式
`kernelUnitLength` 继续优先，点光源与聚光灯的镜面反射继续用实际用户空间间距。
[Filter Effects 1 的法线与隐式步长定义](https://www.w3.org/TR/filter-effects-1/#feDiffuseLightingElement)

双后端回归在等比、非等比及 X/Y 反向拉伸的离屏表面上，以显式步长和等效高度
逐像素验证默认法线。覆盖远光源漫反射、远光源镜面反射和聚光灯漫反射，并重跑
已有位置光源镜面反射及裁剪测试。

macOS 和 iPad 模拟器的 HarfBuzz 与 Core Text 配置各完成 1,679 例全量对照和
678 例严格回归。所有固定图的匹配判定一致。除三个光照 `complex-transform.svg`
用例外，像素指标一致。点光源和聚光灯用例对固定图的平均误差下降，远光源漫反射用例
的系统与 Metal 平均误差分别为 1.003 和 0.872，均在原阈值内。16 张尺度对照图
在两端均匹配，系统和 Metal 的最大平均误差分别为 1.261 和 0.929。

#### MVG 第七十阶段包围盒光照坐标与退化图形

`primitiveUnits="objectBoundingBox"` 使用目标的几何包围盒。光源位置的 X、Y
分别乘包围盒宽、高后加上原点，Z 乘 `hypot(width, height) / sqrt(2)`。
聚光灯的目标点按同样方式转换，在用户空间中求方向并归一化。显式
`kernelUnitLength` 的两个分量分别乘宽、高，滤镜区域继续由 `filterUnits` 决定。
[光源位置定义](https://www.w3.org/TR/filter-effects-1/#fePointLightElement)

固定套件的点光源与聚光灯用例使用 `(20, 20, 160, 160)` 包围盒。显式用户空间
对照分别用点光源 `(100, 148, 32)`，以及位置为 `(100, 148, 48)`、目标为
`(116, 68, 16)` 的聚光灯。双后端在同一后端内对原件与对照进行逐像素比较。
用 resvg 0.51.0 以 500 × 500 独立重绘，原件相对固定图的 RGBA 通道平均绝对
误差为 70.520 和 48.947，改为显式坐标后降至 1.876 和 1.146。resvg 0.51.0 的
usvg 在转换这两个光照原语时直接传入光源坐标，包围盒换算只用于子区域等其他参数。
系统与 Metal 均匹配显式坐标重绘，最大平均误差分别为 1.631 和 1.632。
[resvg 0.51.0 光照解析源码](https://github.com/linebender/resvg/blob/v0.51.0/crates/usvg/src/parser/filter.rs#L680-L746)

对于滤镜区域非空、使用 `filterUnits="userSpaceOnUse"` 和
`primitiveUnits="objectBoundingBox"` 的滤镜，几何包围盒宽或高为零时跳过该段。
单位和区域判断采用解析模板后的有效属性。继续执行的段复用已解析的模板，
避免重复消耗文档访问配额。跳过时保留当前输入及其描边，滤镜链中的其他有效段继续执行。
固定套件的 `filters/filter/on-a-vertical-line.svg`
使用退化的滤镜区域，参考图在描边中心的 Alpha 为 0，本轮保留此用例的既有行为。
回归覆盖水平和竖直描边、模板继承、空滤镜区域、CSS 透明度，以及非等比包围盒
上的光源 Z、聚光目标 Z、原语子区域和显式采样步长。
[SVG 2 包围盒单位和零尺寸规则](https://svgwg.org/svg2-draft/coords.html#ObjectBoundingBoxUnits)

macOS 和 iPad 模拟器的 HarfBuzz 与 Core Text 各完成 1,679 例全量对照和
678 例严格回归。系统与 Metal 的固定图像素指标逐例与第六十九阶段一致。
两个包围盒光照用例在各配置中都通过显式坐标逐像素等价检查。全量对照仍记录
系统 150 例、Metal 149 例既有像素差异。

#### MVG 第七十一阶段剩余光照差异与无效聚光焦度

以固定套件中含 `feDiffuseLighting` 或 `feSpecularLighting` 的 50 例为范围，
用 resvg 0.51.0 按固定 PNG 的尺寸重新生成参考图。系统和 Metal 对新版重绘各匹配
30 例。固定套件仅有下表四例光照用例超出原始 RGBA 阈值，四例均与新版重绘匹配，
并通过显式步长等价比较、斜面及裁剪外的 Alpha 采样。保留固定套件的原始 PNG、
容差和差异记录。

| 用例 | 系统对固定图 → 新版重绘 | Metal 对固定图 → 新版重绘 |
| --- | ---: | ---: |
| `lighting-color=hsla.svg` | 3.310 → 0.503 | 3.317 → 0.303 |
| `with-fePointLight.svg` | 19.310 → 0.762 | 19.298 → 0.430 |
| `with-feSpotLight-and-specular-and-exponent.svg` | 9.293 → 0.436 | 9.292 → 0.251 |
| `with-feSpotLight-and-specularConstant=5.svg` | 82.585 → 0.410 | 82.588 → 0.384 |

表中数值为平均 RGBA 通道绝对误差。直接重绘超差的其余 20 例包括 16 例默认法线尺度、
2 例包围盒灯位和 2 例指数边界。越界镜面指数和聚光焦度是独立参数。对照副本将
`feSpecularLighting` 的 0、256 改为有效反射指数并置空原语子区域，两个后端均逐像素
等价，透明行为符合固定套件的历史兼容策略。指数 0 的新版直接重绘在中心给出
Alpha 255，固定图和空区域重绘在同一点均为 0。对 `feSpotLight` 的 −10 改用
显式默认焦度 1，独立重绘与固定图的平均误差从 84.306 降至 1.019，双后端也都和
显式焦度 1 逐像素一致。这三例纳入固定套件的严格等价检查。
[SVG 1.1 镜面反射指数范围](https://www.w3.org/TR/SVG11/filters.html#feSpecularLighting)

修复前，`feSpotLight` 的焦度含非法文本或非有限值时，共享场景构建会抛出
`invalidGeometry`。现在仅在读取光源焦度时恢复到默认值 1，与已有负焦度行为一致。
双后端回归覆盖漫反射和镜面反射，并确认焦度恢复后仍有可见的光照。
[Filter Effects 1 聚光灯焦度定义](https://www.w3.org/TR/filter-effects-1/#feSpotLightElement)

macOS 与 iPad 模拟器的 HarfBuzz、Core Text 各通过 678 例严格回归，并完成
1,679 例全量对照。所有固定图的逐例像素指标与第七十阶段一致。全量对照仍有
150 个不同用例存在像素差异，其中 149 个为两后端共有，另 1 个仅影响系统后端。

#### MVG 第七十二阶段剩余像素差异归因与 use 上下文画刷

以第七十一阶段默认 HarfBuzz 配置中任一后端超出固定 PNG 阈值的 150 个去重用例
为基线。Core Text 同为 150 例，其日文字体回退与 emoji 用例各替换一例，两种塑形
配置的并集为 151。使用固定 PNG 的尺寸和随套件提供的字体，用 resvg 0.51.0 独立
重绘全部 150 例。修复前，系统和 Metal 各有 83 例与重绘匹配。归类优先依据已确认的
占位图、等价输入或可重复的场景问题，每例只进入一组。

| 根因或证据 | 用例数 | 归类依据 |
| --- | ---: | --- |
| UB 占位参考图 | 56 | PNG 与已确认的占位图字节相同。其中 42 例已与独立重绘匹配。 |
| 历史透明度、合成和光照参考图 | 17 | 10 例滤镜 Alpha、3 例白底、4 例光照，已有合成、Alpha 样点或独立重绘对照。 |
| 参考版本差异 | 12 | 两个后端与新版重绘均匹配，旧图差异机制仍有待细分。 |
| 卷积无效参数的回退 | 10 | 固定图主体透明。现有实现对无效核透传输入，对零除数使用默认除数。 |
| `<use>` 上下文画刷绑定 | 7 | 纯色和渐变没有绑定到宿主，固定图与新版重绘都能复现。 |
| 填色引用回退 | 2 | 固定图与新版重绘在中心都使用显式绿色备用色。 |
| 外部图片资源 | 2 | 输入引向网络图片，授权资源中没有对应文件。 |
| 历史文字排版 | 2 | 已有显式坐标或字体度量等价对照。 |
| 隐藏图元的包围盒 | 2 | 将隐藏图元改为零不透明度并保留几何，两例都匹配固定图。 |
| 旧版上下文图案参考图 | 1 | 对象框图案的宿主坐标与独立重绘匹配，沿用第五十九阶段的记录。 |
| 塑形与回退字体配置 | 1 | HarfBuzz 与 Core Text 的判定随回退字体变化。 |
| 系统色彩减淡混合 | 1 | 相同场景在 Metal 匹配，系统后端超差。 |
| 根因待确认 | 37 | 结构与变换 10、形状与单位 6、滤镜 5、裁剪和蒙版 5、文字布局 5、画笔和描边 3、渐变和图案 3。 |

卷积的核项数不符、零除数等有独立的容错规则，保留现有语义。缺少 `<use>` 纯色与
渐变绑定是本轮验证影响最多的同一实现缺口。共享场景现在以同文档的 `<use>` 宿主为上下文，
为填色和描边分别绑定纯色、渐变或图案。渐变与图案复用宿主几何框和坐标系，消费端
以自身局部变换的逆映射取样，避免子图元之间发生颜色或相位重置。嵌套的
`context-fill` 和 `context-stroke` 转发原绑定。透明度在绘制端应用一次，
文字装饰继承声明处的上下文画刷，显式装饰色和标记的宿主规则继续生效。
[SVG 2 上下文画刷](https://www.w3.org/TR/SVG2/painting.html#SpecifyingPaint) ·
[滤镜卷积参数](https://www.w3.org/TR/filter-effects-1/#feConvolveMatrixElement)

macOS 和 iPad 模拟器的 HarfBuzz 与 Core Text 各完成 1,679 例全量对照和 685 例
严格回归。7 例从双后端超差变为匹配，系统匹配增至 1,536 例，Metal 增至 1,537 例。
其余用例的逐例像素指标一致。macOS 的 SVG 特效组另通过 47 例，覆盖图案、
标记、滤镜子区域和资源预算。

<details>
<summary>150 例逐项归因</summary>

用例路径相对于固定版本 resvg-test-suite 的 `tests/`。每个用例只列在一个组。

**UB 占位参考图（56 例）**

- `filters/enable-background/` 下的 `with-mask.svg`
- `filters/feColorMatrix/` 下的 `type=saturate-with-a-large-coefficient.svg`、`type=saturate-with-negative-coefficient.svg`
- `filters/feConvolveMatrix/` 下的 `bias=-0.5.svg`、`bias=0.5.svg`、`bias=9999.svg`、`edgeMode=wrap-with-matrix-larger-than-target.svg`
- `filters/feTile/` 下的 `complex-transform.svg`
- `filters/feTurbulence/` 下的 `stitchTiles=stitch.svg`
- `filters/filter/` 下的 `in=FillPaint-on-g-without-children.svg`、`in=FillPaint-with-gradient.svg`、`in=FillPaint-with-pattern.svg`、`in=FillPaint-with-target-on-g.svg`、`in=FillPaint.svg`、`in=StrokePaint.svg`、`on-the-root-svg.svg`
- `filters/filter-functions/` 下的 `two-exact-urls.svg`
- `masking/clipPath/` 下的 `on-the-root-svg-without-size.svg`
- `masking/mask/` 下的 `recursive-on-child.svg`
- `paint-servers/linearGradient/` 下的 `invalid-gradientTransform.svg`
- `paint-servers/pattern/` 下的 `invalid-patternTransform.svg`、`overflow=visible.svg`
- `paint-servers/radialGradient/` 下的 `fr=-1.svg`、`fr=0.5.svg`、`invalid-gradientTransform.svg`、`invalid-gradientUnits.svg`、`negative-r.svg`
- `painting/fill/` 下的 `icc-color.svg`、`rgb-int-int-int.svg`
- `painting/marker/` 下的 `target-with-subpaths-2.svg`、`with-viewBox-1.svg`
- `painting/stroke-linejoin/` 下的 `arcs.svg`
- `painting/stroke-width/` 下的 `negative.svg`
- `structure/image/` 下的 `float-size.svg`、`no-height-on-svg.svg`、`no-width-and-height-on-svg.svg`、`no-width-on-svg.svg`
- `structure/svg/` 下的 `funcIRI-parsing.svg`、`funcIRI-with-invalid-characters.svg`、`invalid-id-attribute-1.svg`、`invalid-id-attribute-2.svg`
- `text/alignment-baseline/` 下的 `after-edge.svg`、`baseline.svg`、`ideographic.svg`、`text-after-edge.svg`
- `text/direction/` 下的 `rtl-with-vertical-writing-mode.svg`
- `text/dominant-baseline/` 下的 `reset-size.svg`、`use-script.svg`
- `text/font-size/` 下的 `negative-size.svg`
- `text/letter-spacing/` 下的 `large-negative.svg`
- `text/text/` 下的 `complex-grapheme-split-by-tspan.svg`
- `text/textPath/` 下的 `complex.svg`、`with-baseline-shift-and-rotate.svg`
- `text/word-spacing/` 下的 `large-negative.svg`
- `text/writing-mode/` 下的 `tb-with-rotate-and-underline.svg`、`tb-with-rotate.svg`

**历史透明度、合成和光照参考图（17 例）**

- `filters/feConvolveMatrix/` 下的 `edgeMode=none.svg`
- `filters/feSpecularLighting/` 下的 `lighting-color=hsla.svg`、`with-fePointLight.svg`、`with-feSpotLight-and-specular-and-exponent.svg`、`with-feSpotLight-and-specularConstant=5.svg`
- `filters/filter/` 下的 `complex-order-and-xlink-href.svg`、`everything-via-xlink-href.svg`、`negative-subregion.svg`、`some-attributes-via-xlink-href.svg`、`subregion-and-primitiveUnits=objectBoundingBox-1.svg`、`subregion-and-primitiveUnits=objectBoundingBox-2.svg`、`with-region-and-subregion.svg`、`with-subregion-1.svg`、`with-subregion-2.svg`
- `masking/clipPath/` 下的 `circle-shorthand-with-stroke-box.svg`、`circle-shorthand-with-view-box.svg`
- `structure/use/` 下的 `xlink-to-an-external-file.svg`

**参考版本差异（12 例）**

- `filters/feGaussianBlur/` 下的 `huge-stdDeviation.svg`
- `filters/filter-functions/` 下的 `url-and-grayscale.svg`
- `masking/clip/` 下的 `simple-case.svg`
- `structure/style/` 下的 `external-CSS.svg`
- `text/font/` 下的 `simple-case.svg`
- `text/font-size-adjust/` 下的 `simple-case.svg`
- `text/kerning/` 下的 `10percent.svg`
- `text/text-anchor/` 下的 `coordinates-list.svg`
- `text/textPath/` 下的 `link-to-rect.svg`、`with-invalid-path-and-xlink-href.svg`、`with-path-and-xlink-href.svg`、`with-path.svg`

**卷积无效参数的回退（10 例）**

- `filters/feConvolveMatrix/` 下的 `divisor=0.svg`、`empty-kernelMatrix.svg`、`kernelMatrix-with-not-enough-values.svg`、`kernelMatrix-with-too-many-values.svg`、`no-kernelMatrix.svg`、`order-with-a-negative-value-1.svg`、`order-with-a-negative-value-2.svg`、`order=0.svg`、`targetX=-1.svg`、`targetX=3.svg`

**use 上下文画刷绑定（7 例）**

- `painting/color/` 下的 `recursive-nested-context.svg`
- `painting/context/` 下的 `in-nested-use-and-marker.svg`、`in-nested-use.svg`、`in-use.svg`、`with-gradient-and-gradient-transform.svg`、`with-gradient-in-use.svg`、`with-text.svg`

**填色引用回退（2 例）**

- `painting/fill/` 下的 `invalid-FuncIRI-with-a-currentColor-fallback.svg`、`invalid-FuncIRI-with-a-fallback-color.svg`

**外部图片资源（2 例）**

- `structure/image/` 下的 `url-to-png.svg`、`url-to-svg.svg`

**历史文字排版（2 例）**

- `text/text/` 下的 `compound-emojis-and-coordinates-list.svg`、`em-and-ex-coordinates.svg`

**隐藏图元的包围盒（2 例）**

- `painting/visibility/` 下的 `bbox-impact-1.svg`、`bbox-impact-2.svg`

**旧版上下文图案参考图（1 例）**

- `painting/context/` 下的 `with-pattern-objectBoundingBox-in-use.svg`

**塑形与回退字体配置（1 例）**

- `text/text/` 下的 `xml-lang=ja.svg`

**系统色彩减淡混合（1 例）**

- `painting/mix-blend-mode/` 下的 `color-dodge.svg`

**根因待确认（37 例）**

- `filters/enable-background/` 下的 `inherit.svg`
- `filters/feTurbulence/` 下的 `primitiveUnits=objectBoundingBox.svg`
- `filters/filter/` 下的 `invalid-FuncIRI.svg`、`no-children.svg`
- `filters/filter-functions/` 下的 `one-invalid-url-in-list.svg`
- `masking/clipPath/` 下的 `symbol-via-use-is-not-a-valid-child.svg`、`transform-on-clipPath.svg`、`with-invalid-child-via-use.svg`
- `masking/mask/` 下的 `invalid-FuncIRI.svg`、`recursive-on-self.svg`
- `paint-servers/radialGradient/` 下的 `fr=0.7.svg`
- `paint-servers/stop/` 下的 `stops-with-equal-offset-5.svg`、`stops-with-equal-offset-6.svg`
- `painting/display/` 下的 `none-on-clipPath.svg`
- `painting/marker/` 下的 `percent-values.svg`
- `painting/overflow/` 下的 `auto-on-marker.svg`
- `shapes/rect/` 下的 `ex-values.svg`、`ic-values.svg`、`invalid-coordinates.svg`、`vi-and-vb-values.svg`、`vmin-and-vmax-values.svg`、`vw-and-vh-values.svg`
- `structure/style/` 下的 `invalid-type.svg`、`non-presentational-attribute.svg`
- `structure/style-attribute/` 下的 `non-presentational-attribute.svg`
- `structure/svg/` 下的 `nested-svg-with-overflow-auto.svg`、`no-size.svg`
- `structure/symbol/` 下的 `with-transform.svg`
- `structure/transform-origin/` 下的 `on-clippath-objectBoundingBox.svg`、`on-clippath.svg`、`on-gradient-object-bounding-box.svg`、`on-gradient-user-space-on-use.svg`
- `text/baseline-shift/` 下的 `nested-with-baseline-1.svg`、`nested-with-baseline-2.svg`
- `text/lengthAdjust/` 下的 `vertical.svg`
- `text/letter-spacing/` 下的 `filter-bbox.svg`
- `text/text/` 下的 `filter-bbox.svg`

</details>

#### MVG 第七十三阶段隐藏内容的包围盒与裁剪

`visibility="hidden"` 和 `visibility="collapse"` 的几何仍属于渲染树。
形状访客在计算路径外接框后才检查可见性，所以父组裁剪和 `<use>` 的对象框包含
隐藏图元及其变换。文字的隐藏片段也保留排版和轮廓外接框，可见文字标签继续使用
可见片段的范围。本地图像具备显式布局尺寸时直接提供目标矩形。需要固有尺寸时
按既有资源限制解析，缺少可用固有尺寸时省略该图元的包围盒。

隐藏内容在输出给后端前即跳过绘制和命中，裁剪定义也只发射可见子图元的轮廓。
隐藏叶节点跳过自身滤镜，避免填色等无需源像素的原语让它重新可见。
`display="none"` 的子树在几何遍历前退出。隐藏容器仍遍历子节点，保留显式设置为
`visibility="visible"` 的后代。
[SVG 2 渲染树与可见性](https://www.w3.org/TR/SVG2/render.html#VisibilityControl) ·
[CSS Masking 裁剪轮廓](https://www.w3.org/TR/css-masking-1/#ClipPathElement)

固定 resvg 套件的两例形状包围盒与一例文字包围盒纳入严格回归。场景测试覆盖
变换后的隐藏 `<use>`、隐藏的裁剪子图元、隐藏滤镜、`display="none"` 和命中。
像素测试以零不透明度的文字为对照，另采样隐藏图片的裁剪结果，确认系统与 Metal
均保留有效几何。

macOS 与 iPad 模拟器的 HarfBuzz、Core Text 各完成 688 例严格回归及
1,679 例全量对照。两例形状从双后端超差变为匹配，剩余差异由 143 例降至 141 例。
隐藏文字用例仍匹配且误差下降，其他用例的像素指标逐例一致。

| 用例 | 系统平均 RGBA 通道误差 | Metal 平均 RGBA 通道误差 |
| --- | ---: | ---: |
| `bbox-impact-1.svg` 与 `bbox-impact-2.svg` | 10.723 → 0.005 | 10.776 → 0.019 |
| `bbox-impact-3.svg` | 0.321 → 0.070 | 0.331 → 0.080 |

#### MVG 第七十四阶段裁剪路径与渐变的变换原点

裁剪定义以 `clipPathUnits` 选择参考框，渐变以最终解析的 `gradientUnits` 选择参考框。
`objectBoundingBox` 在归一化单位方框中解析原点，再映射到每个目标图元各自的包围盒。
`userSpaceOnUse` 使用目标所在的视口，包含最近 `viewBox` 的原点和尺寸。局部变换
按 `T(origin) × transform × T(−origin)` 复合，单位映射在外层应用。
[CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box)

裁剪定义的命令流和命中区域共用锚定后的变换。渐变缓存共享定义和待解析的 CSS
`transform-origin`，按实例绑定时才求出原点和 `toUser`。系统和 Metal 读取同一份变换。
四个 resvg 裁剪和渐变用例纳入严格回归。双后端合成用例以显式矩阵为像素对照，
覆盖非正方形对象框、复用同一定义、不同原点的嵌套视口，以及裁剪命中。
对嵌套 `viewBox="20 30 100 40"` 的补充用例，按 CSS 参考框规则将 `center`
求为 `(70, 50)`。独立运行 resvg 0.51.0 时，该补充用例对应只按尺寸求得的
`(50, 20)`，因此以显式矩阵验证非零视口原点。

| 固定参考用例 | 系统平均 RGBA 通道误差 | Metal 平均 RGBA 通道误差 |
| --- | ---: | ---: |
| `on-clippath-objectBoundingBox.svg` | 58.165 → 0.009 | 58.176 → 0.036 |
| `on-clippath.svg` | 30.383 → 0.022 | 30.386 → 0.021 |
| `on-gradient-object-bounding-box.svg` | 3.764 → 0.023 | 3.766 → 0.003 |
| `on-gradient-user-space-on-use.svg` | 3.142 → 0.023 | 3.144 → 0.003 |

macOS 与 iPad 模拟器分别使用 HarfBuzz 和 Core Text 完成 692 例严格回归和
1,679 例全量对照。四例在系统和 Metal 后端均由超差转为匹配。系统剩余 137 例
像素差异，Metal 剩余 136 例。其他用例的逐例像素指标与第七十三阶段一致。

#### MVG 第七十五阶段裁剪与蒙版像素差异

`clipPath` 内的 `<use>` 只采集直接引用的基本图形和文字。无效目标不生成轮廓，
同一裁剪路径内的其他有效轮廓照常参与绘制和命中。普通 `<use>` 仍可实例化组和
`symbol`。被引用的 `clipPath` 和 `mask` 定义根上的 `display` 不参与绘制，
蒙版定义根上的 `opacity` 和 `filter` 也不参与合成。子节点的样式及蒙版的链接关系
继续正常求值。[CSS Masking 裁剪元素](https://www.w3.org/TR/css-masking-1/#ClipPathElement) ·
[CSS Masking 蒙版元素](https://www.w3.org/TR/css-masking-1/#MaskElement)

`symbol-via-use-is-not-a-valid-child.svg`、`with-invalid-child-via-use.svg`
和 `none-on-clipPath.svg` 加入严格回归。合成用例验证同一裁剪中有效与无效实例、裁剪
命中、普通 `<use>` 和蒙版定义及子图元的像素透明度。

其余用例沿用固定 PNG，并用 resvg 0.51.0、librsvg 2.63.5 和显式几何分别核对：

| 用例 | 核查结论 |
| --- | --- |
| `clip/simple-case.svg`、`on-the-root-svg-without-size.svg` | 固定 PNG 与新生成的参考不同。两个后端均匹配 resvg 和 librsvg 的新参考。 |
| `circle-shorthand-with-stroke-box.svg`、`circle-shorthand-with-view-box.svg` | 固定 PNG 已合成白底，沿用白底对照。两个后端均匹配对应半径的显式圆形参考图，包含透明度。 |
| `transform-on-clipPath.svg` | 保留对象框归一化坐标中的局部变换。两个后端均匹配 librsvg 及等价子图元变换生成的参考。 |
| `mask/invalid-FuncIRI.svg` | 固定 PNG 保留原图，CSS Masking 对缺失蒙版定义透明黑。 |
| `mask/recursive-on-child.svg`、`mask/recursive-on-self.svg` | 保留按当前活动展开链截断循环的规则。子图元互引的截断顺序未定义，定义根互引的两层合成匹配 librsvg。 |

| 修复用例 | 系统平均 RGBA 通道误差 | Metal 平均 RGBA 通道误差 |
| --- | ---: | ---: |
| `symbol-via-use-is-not-a-valid-child.svg` | 81.601 → 0.001 | 81.603 → 0.003 |
| `with-invalid-child-via-use.svg` | 26.791 → 0.001 | 26.790 → 0.003 |
| `none-on-clipPath.svg` | 20.118 → 0.003 | 20.122 → 0.006 |

macOS 和 iPad 模拟器各以 HarfBuzz、Core Text 完成 695 例严格回归与 1,679 例全量对照。
三个用例在双后端均转为匹配，其他像素指标与第七十四阶段逐例一致。系统匹配 1,545 例，
Metal 匹配 1,546 例。两端的系统和 Metal 也均匹配三张独立生成的显式几何参考图。

#### MVG 第七十六阶段结构与视口映射

静态场景中的嵌套 `svg`、`symbol` 和 `marker` 将 `overflow="auto"` 按可见溢出处理。
省略该属性时仍使用各元素的默认裁剪，显式的 `hidden` 和 `scroll` 仍裁剪到视口。
绘制与命中共用同一映射。[SVG 2 溢出规则](https://www.w3.org/TR/SVG2/render.html#OverflowAndClipProperties)

`symbol` 先根据自身及 `use` 覆盖的宽高构建实例视口，再将内容中的
`refX` 和 `refY` 经 `viewBox` 映射到视口坐标。实例位置扣除这两个偏移，
随后应用 `symbol` 和外层 `use` 变换。省略的轴保持视口边缘对准实例位置。
显式的零值、百分比和定位关键字按内容坐标解析。裁剪和命中随实例视口一起移动。
[SVG 2 symbol 与 use](https://www.w3.org/TR/SVG2/struct.html#SymbolElement)

内嵌 `style` 的语言在解析正文和收集资源引用前检查。缺省、空值以及大小写不敏感的
`text/css` 进入 CSS 层叠，其他类型跳过。[SVG 2 内嵌样式表](https://www.w3.org/TR/SVG2/styling.html#StyleElement)

新增像素与命中测试覆盖嵌套溢出、经变换的 `symbol`、单轴宽高覆盖、非零
`viewBox` 和显式零参考点。独立的嵌套 `svg` 及矩阵作为 `symbol` 的像素对照。
固定回归新增嵌套视口自动溢出、标记自动溢出及非法样式类型三例。

| 固定参考用例 | 系统平均 RGBA 通道误差 | Metal 平均 RGBA 通道误差 |
| --- | ---: | ---: |
| `nested-svg-with-overflow-auto.svg` | 53.825 → 0.084 | 53.835 → 0.137 |
| `auto-on-marker.svg` | 5.503 → 0.028 | 5.504 → 0.036 |
| `invalid-type.svg` | 61.281 → 0.001 | 61.283 → 0.003 |

对 `structure/` 下第七十五阶段仍超差的 18 例重新生成参考。除本轮修复的两例，
其余 16 例保留固定 PNG 与原始判定。诊断另包含与视口相关的标记用例。

| 用例组 | 核查结论 |
| --- | --- |
| 图片六例、外部样式一例、FuncIRI 和 ID 四例 | 系统与 Metal 均匹配 resvg 0.51.0 的新参考。 |
| 两个 `non-presentational-attribute.svg` | 固定参考沿用 SVG 1.1 几何属性行为。现有 SVG 2 CSS 几何结果匹配 librsvg 2.63.5。 |
| `symbol/with-transform.svg` | 固定参考按 SVG 1.1 忽略 `symbol` 的变换。SVG 2 行为用内容内的等价变换作独立参照。 |
| `svg/no-size.svg` | 保留独立文档在无宿主尺寸和固有尺寸时的 `300×150` 回退。另用显式 `200×200` 视口核对参考图所用的近方形比例。 |
| `use/xlink-to-an-external-file.svg` | 继续以固定 PNG 的白底结果验证。 |
| `marker/with-viewBox-1.svg` | 两个后端均匹配 resvg 和 librsvg 的新参考。 |

macOS 和 iPad 模拟器各以 HarfBuzz、Core Text 完成 698 例严格回归与 1,679 例全量对照。
三个用例在系统和 Metal 后端均转为匹配，其余逐例像素指标与第七十五阶段一致。
系统匹配 1,548 例，Metal 匹配 1,549 例。

#### MVG 第七十七阶段形状与长度单位

基础图形的几何百分比以最近 SVG 视口的用户坐标尺寸为基准。对同一表达式里的
`vw`、`vh`、`vmin`、`vmax`、`vi` 和 `vb`，使用文档初始视口。
`vi` 和 `vb` 由该元素的书写模式确定内联轴与块轴，绝对轴和最短、最长边保持原义。
字体大小也可使用这组视口单位。嵌套视口和 `viewBox` 变换应用于求值后的路径。
用不等比、含百分比和竖排的合成文档与本机 WebKit 核对长度。
[CSS 视口单位](https://www.w3.org/TR/css-values-4/#viewport-relative-lengths) ·
[SVG 单位与百分比](https://www.w3.org/TR/SVG2/coords.html#Units)

线段端点复用形状的字体长度环境。字形推进量可沿不同平台塑形器所用的轴返回，
`ch` 和 `ic` 使用推进向量的长度。竖排合成测试提供仅有纵向推进的字体度量，
验证 `ch`、`ic`、`ex` 和 `em` 可以同时参与形状几何求值。
[CSS 字体相对单位](https://www.w3.org/TR/css-values-4/#font-relative-lengths)

几何表现属性只在适用的元素上参与 CSS 层叠。`g` 上的 `x` XML 属性不会进入
矩形的显式 `inherit`，有效的 CSS 声明仍可被显式继承。
`shapes/rect/invalid-coordinates.svg` 加入严格回归。

| 固定参考用例 | 独立对照 |
| --- | --- |
| `ex-values.svg` | 固定图使用 40 字号的 `0.5em`。以套件字体 Noto Sans 的 `sxHeight / unitsPerEm = 0.536` 求得 `1ex = 21.44`。 |
| `ic-values.svg` | 固定图和重绘参考只含外框。按套件 Mplus 1p 的「水」字推进量展开，`1ic = 32`。 |
| `vi-and-vb-values.svg` | 固定图及重绘参考只含外框。按初始视口 `200×200` 展开为位置 `(10, 10)`、大小 `60×60`。 |
| `vmin-and-vmax-values.svg`、`vw-and-vh-values.svg` | 固定图几何对应 `500×500` 的长度基准。当前文档视口为 `200×200`，独立参考使用对应的显式坐标。 |

macOS 和 iPad 模拟器各以 HarfBuzz、Core Text 完成 699 例严格回归与 1,679 例全量对照。
`invalid-coordinates.svg` 的系统和 Metal 平均 RGBA 通道误差分别从 14.847 和 14.848 降至
0.003 和 0.001。其余逐例像素指标与第七十六阶段一致，系统匹配 1,549 例，Metal 匹配 1,550 例。
上表的五张显式长度参考图和竖排 `ic` 补充用例，在两端的系统与 Metal 后端均匹配。

#### MVG 第七十八阶段文字基线与竖排长度

`nested-with-baseline-1.svg` 与 `nested-with-baseline-2.svg` 的固定 PNG 和 resvg 0.51.0
重绘均将两级 `20%` 偏移定位在同一处。普通文字原先遗漏了这类偏移。现在收集阶段按
祖先链求值，定位阶段同时移动字形、插入符和选区。两例加入严格回归，系统与 Metal 的
平均 RGBA 通道误差分别由 4.595 和 4.596 降至 0.154 和 0.164。
[resvg 0.51.0 的基线求值](https://github.com/linebender/resvg/blob/v0.51.0/crates/usvg/src/parser/text.rs#L783)

HarfBuzz 直立字形沿原生 y 轴推进。原先只读 x 会把其自然长度算作零，导致混排的缩放和
锚定失准。现统一读取行内推进量，逐字体运行扣除其局部原生行程。回归覆盖混合直立与侧转
字形、整体居中、指定纵向长度、横向字形原点，以及水平、竖排和路径上的嵌套基线偏移。

`text/lengthAdjust/vertical.svg` 只含侧转的拉丁字形，仍保留第五十四阶段记录的旧式 `tb`
横向基线差异。它的纵向长度和缩放单独验证。`sub`、`super` 的字体度量和基线对齐组合
列入后续文字核查。

macOS 和 iPad 模拟器各以 HarfBuzz、Core Text 完成 701 例严格回归和 1,679 例全量对照。
两例嵌套基线在系统和 Metal 均转为匹配，系统匹配 1,551 例，Metal 匹配 1,552 例。
逐例比对未发现原匹配用例回退。`text/` 下两个后端各有 29 例超差，其中路径文字 6 例、
基线对齐与主基线各 4 和 2 例。SVG 包测试两端各通过 157 例，两例可选 tiger.svg 测试未提供样本。

#### MVG 第七十九阶段路径文字定位与参考图

`with-baseline-shift-and-rotate.svg` 的固定参考标为 UB。与 resvg 0.51.0 重绘对照时，
系统和 Metal 的平均 RGBA 通道差分别为 0.346 和 0.352。这个用例保留固定 PNG 的原始差异记录。
单独用跨接缝的闭合路径和等价展开的开放路径对照，验证法向基线偏移、每字旋转与相邻字形推进。对照覆盖 `align`
和 `stretch` 的系统与 Metal 像素，并检查跨直角接缝的插入符和命中位置。

单闭合路径原先会在弧长零点或终点裁掉可见文字。现在 `startOffset` 可跨接缝，定位及拉伸
共用环形采样。跨样式片段继续沿用文字块的锚点和一圈边界，反向路径也使用同样规则。
[SVG 2 闭合路径及 `startOffset`](https://www.w3.org/TR/SVG2/text.html#TextPathElementStartOffsetAttribute)

`link-to-rect.svg` 与三例内联 `path` 的固定 PNG 使用白底。四例加入白底合成严格回归，
合成后平均通道差为 0.620–0.652，原始 RGBA 判定和阈值保留。`complex.svg` 的固定参考同样
标为 UB。独立重绘时为 `Mplus 1p` 加上引号供参考实现选择字面，两后端平均通道差分别为
2.455 和 2.466。固定参考继续纳入全量调查。

macOS 和 iPad 模拟器各以 HarfBuzz、Core Text 完成 705 例严格回归和 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例，逐例原始像素指标与第七十八阶段一致。
提供本地 `tiger.svg` 时，两端 SVG 包各通过 161 项测试，包括该样本的几何和系统像素测试。
另用同一份样本完成 MVG 的系统与 Metal 整页、局部重放对照。

#### MVG 第八十阶段基线对齐与旧式主基线

`alignment-baseline` 的 `after-edge`、`baseline`、`ideographic`、`text-after-edge`，以及
`dominant-baseline` 的 `reset-size`、`use-script`，六张固定 PNG 字节相同，均为 UB 占位图。
保留固定 PNG 和原始判定，用明确的字形基线坐标验收系统与 Metal 的逐像素输出。

| 固定用例 | 合成基线与独立对照 |
| --- | --- |
| `after-edge`、`text-after-edge`、`ideographic` | Noto Sans Regular 的降部为每 em 293 单位。36 字号的字形原点由 `y=100` 上移到 `y=89.452`。 |
| `baseline` | 未另设主基线时使用字母基线，原点 `y=100`。 |
| `reset-size` | 根文本沿用默认字母基线，原点 `y=100`。另用嵌套 20、40、50 字号验证重设和冻结字号。 |
| `use-script` | 天城文使用悬挂基线。Noto Sans Devanagari 的升部为每 em 896 单位，按升部的 80% 合成，原点 `y=125.8048`。另测跨样式片段和中日韩文字。 |

第八十阶段从实际字面的升部、降部与 x 高度合成基线，共享字形、插入符、命中与选区计算。
resvg 0.51.0 可重绘六个测试文档，其 `reset-size` 与 `use-script` 回退到默认基线。本阶段
按 SVG 1.1 的旧式含义处理这两个关键词，并验证它们在嵌套和脚本场景中的效果。
[SVG 1.1 旧式主基线](https://www.w3.org/TR/SVG11/text.html#DominantBaselineProperty) ·
[resvg 0.51.0 基线实现](https://github.com/linebender/resvg/blob/v0.51.0/crates/usvg/src/text/layout.rs#L1599)

对照表中的坐标来自字体单位。Core Text 在指定字号会舍入字面度量，对照图使用系统返回的
升部和降部重新计算显式坐标，仍要求逐像素相等。

macOS 和 iPad 模拟器各以 HarfBuzz、Core Text 通过 711 例严格回归和 1,679 例全量对照。
两种后端的 29 个既有匹配用例平均像素误差下降，匹配判定无回退。原始 PNG 对照仍为系统
匹配 1,551 例、Metal 匹配 1,552 例。提供本地 `tiger.svg` 时，两端 SVG 包各通过 163 项测试。

#### MVG 第八十一阶段竖排基线与 OpenType BASE

根据字形簇的文字系统选取实际字体面的 `BASE` 记录。当前识别中日韩、拉丁、希腊、西里尔、
希伯来、阿拉伯和部分南亚文字，其他文字或缺少脚本记录时使用 `DFLT`。横排使用横轴坐标。
竖排使用向右递增的竖轴坐标，直立字形以 em 中心为原点，侧转字形以竖轴的 `romn` 为原点。
`central` 可从 `ideo` 和 `idtp` 求得。两种现代竖排模式共用横向基线坐标，分列方向由书写模式决定。
字形、插入符和选区共用最终位置，路径文字沿法线应用相同的偏移。
[OpenType 基线标签](https://learn.microsoft.com/en-us/typography/opentype/spec/baselinetags) ·
[CSS Writing Modes 竖排基线](https://www.w3.org/TR/css-writing-modes-3/#line-directions)

缺少竖轴的侧转字形可从横轴取得度量。仍缺度量时，直立字形以 em 中心或两侧边缘合成，
侧转字形沿用字体升部、降部和 x 高度。无显式对齐时，旧式 `tb` 和 `tb-rl` 保留已有的 x 高度定位。
解析只使用分辨率无关的名义坐标，未应用设备、轮廓提示或可变字体坐标修正。

回归用自制字体分别验证 `latn` 横轴悬挂坐标、竖轴罗马和悬挂坐标，以及 `hani` 直立字形的表意边缘。
Core Text 和 HarfBuzz 各自塑形，由系统和 Metal 后端与显式位置逐像素对照。
另用缺表字面验证直立字、侧转字与路径插入符的回退。

macOS 和 iPad 模拟器各以 Core Text、HarfBuzz 通过 711 例严格回归。四组 1,679 例全量报告
与第八十阶段逐例对照，系统匹配 1,551 例，Metal 匹配 1,552 例，无原匹配用例退化。
仅 `text/alignment-baseline/hanging-on-vertical.svg` 的像素指标变化，两个绘制后端的平均误差均下降。
Core Text 沿用套件原有的 `NotoColorEmoji.ttf` 系统字体回退，HarfBuzz 使用完整套件字体。
SVG 包两端各通过 164 项测试，含本地提供的可选 `tiger.svg` 用例。

#### MVG 第八十二阶段旧式竖排基线与文字长度

`tb` 和 `tb-rl` 在指定 `textLength` 后继续沿用相同的横向基线。`spacing` 只调整推进量。
`spacingAndGlyphs` 在基线原点保持不动的情况下沿行内轴缩放字形。`rotate` 先在局部行内坐标中
转动字形，再应用行内缩放，竖排的缩放轴因此保持纵向。字形、插入符与选区共用缩放后坐标系。
装饰线读取与排版一致的推进量，覆盖 HarfBuzz 直立字形只提供竖向推进量的情况。
[SVG 2 文字长度](https://www.w3.org/TR/SVG2/text.html#TextElementTextLengthAttribute) ·
[CSS Writing Modes 旧式值映射](https://www.w3.org/TR/css-writing-modes-3/)

`text/lengthAdjust/vertical.svg` 的固定 PNG 与 resvg 0.51.0 重绘在 500 像素下的实黑字形边缘
相差至多 1 像素。相同命令重绘 `text/writing-mode/tb.svg` 和 `tb-rl.svg` 时，字形左右边缘均比
各自固定 PNG 左移 19 像素，纵向范围一致。两批参考的横向原点不同，因此保留旧式列基线。
`text/lengthAdjust/vertical.svg` 纳入严格回归，保留原始 PNG 的像素判定，另用实际 Noto Sans 字面的
x 高度算出列原点，将独立横排 `textLength` 结果旋转 90° 后与系统和 Metal 分别做逐像素比较。

`tb-with-rotate.svg`、`tb-with-rotate-and-underline.svg` 和 `rtl-with-vertical-writing-mode.svg`
三张固定 PNG 与套件既有的 UB 占位图逐字节相同。另用独立 SVG 变换验证两个旧式别名的旋转与
纵向缩放，用场景回归检查插入符、选区和两种长度调整下的原生竖排下划线。

补齐竖排推进量后，HarfBuzz 的 `mixed-languages-with-tb-and-underline.svg` 平均像素误差
上升约 0.04，两个绘制后端仍判定匹配。另两个发生像素变化的用例 `textPath/complex.svg`
和 `tb-with-rotate-and-underline.svg` 都使用 UB 占位图。

macOS 与 iPad 模拟器各以 Core Text、HarfBuzz 通过 712 例严格回归，并逐例比对 1,679 例全量结果。
系统仍匹配 1,551 例，Metal 仍匹配 1,552 例。两端 SVG 包各通过 166 项测试，新增旋转像素对照
在两个塑形器和两个绘制后端均通过。

#### MVG 第八十三阶段竖排旋转与装饰线

`tb-with-rotate.svg` 和 `tb-with-rotate-and-underline.svg` 的固定 PNG 与套件 UB 占位图逐字节相同。
严格回归保留原始 PNG 判定，另从移除逐字旋转和装饰线的同一输入取得各塑形器的实际字形。
对照用显式路径围绕每个字形簇的排版原点旋转 −45°。直立字形的原点取字格起始边中点，侧转字形
的原点取字母基线起点。带下划线的用例按簇推进量和原有线宽、法线偏移生成独立线段，覆盖同一列
内的日文、拉丁和阿拉伯文字。逐字旋转不改变下一字形的推进方向。
[固定 resvg 用例](https://github.com/linebender/resvg-test-suite/tree/d8e064337faf01bc5a9579187a56dbdbe3eacc72/tests/text/writing-mode) ·
[SVG 2 字符旋转](https://www.w3.org/TR/SVG2/text.html#TextElementRotateAttribute)

旧实现只在水平线段上续接装饰线，竖排共线簇的虚线相位会重置。现在同字号、同方向且首尾
相接的区间合并，逐字旋转形成的非共线段仍分别绘制。`textLength` 的负间距也用于缩短装饰线，
防止压缩后的文字在旋转下划线尾部留下多画的线段。场景测试分别核对虚线分段与压缩后长度。

系统后端要求独立对照逐字节相等。Metal 的字形和填充路径边缘允许少量采样差异，平均误差
上限为 0.002（通道取值 0–255），通道误差大于 32 的像素占比上限为 0.005%。两个限值只适用于
这两例的独立几何对照，固定 PNG 的判定沿用原阈值。

macOS 和 iPad 模拟器分别以 Core Text、HarfBuzz 通过 714 例严格回归和 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例，已有匹配判定无回退。两例独立对照的系统像素完全一致，
Metal 的平均通道误差最高为 0.000767，通道误差大于 32 的像素最多 7 个。固定 PNG 的原始像素
指标在两例中保持原值。`mixed-languages-with-tb-and-underline.svg` 的平均误差上升至多 0.001242，
仍判定匹配。两端 SVG 包各通过 168 项测试。

#### MVG 第八十四阶段竖排 RTL 锚点与闭合路径字距

`direction` 和 `letter-spacing` 作为 SVG 表现属性参与 CSS 层叠。竖排文字块以其计算后的方向
解析 `text-anchor`。`rtl` 的 `start` 对齐列底，`end` 对齐列顶，`middle` 仍居中。位置调整保留
塑形器返回的视觉顺序和逻辑范围。`rtl-with-vertical-writing-mode.svg` 用同一列的 `ltr` 配合
显式 `text-anchor="end"` 对照，另测 `tb`、`tb-rl` 和两种现代竖排中的起止锚点与跨片段推进。
原用例上的 SVG 工作组讨论仍开放，此处采用 CSS 的行内起止边语义。
[CSS 行内方向](https://www.w3.org/TR/css-writing-modes-3/#direction) · [SVG 工作组讨论](https://github.com/w3c/svgwg/issues/618)

路径文字的字距进入与 `textLength` 共用的簇推进计算。相邻簇各贡献一半字距，样式片段之间
继续推进，独立块的末尾不增加间距。切线仍按字形的自然宽度取中点，定位到下一簇时再累计字距。
闭合路径沿用一圈边界和负 `startOffset` 的绕回规则。场景测试使用跨接缝的折线，核对跨样式
片段的不同字距在拐角前后的推进。[CSS 字距](https://www.w3.org/TR/css-text-3/#letter-spacing-property)

`rtl-with-vertical-writing-mode.svg` 和 `textPath/complex.svg` 的固定 PNG 与套件 UB 占位图逐字节相同。
严格回归保留原始 PNG 判定。RTL 对照要求逐像素相等。`complex.svg` 先在直列中取得相同字面的字形，
以半径 60 的圆解析计算弧长和切向，从 −10 开始按 5 个用户单位的字距递进，再输出显式轮廓和装饰线。
独立核对七个路径字形簇的原点，每个方向容差 0.45 个用户单位。圆弧解析切线与渲染阶段展平曲线
的切线存在采样差异，栅格对照的平均通道误差上限为 0.18，通道误差大于 32 的像素占比上限为 0.7%。
[SVG 路径文字定位](https://www.w3.org/TR/SVG2/text.html#TextPathLayoutRules)

macOS 和 iPad 模拟器以 Core Text、HarfBuzz 各通过 716 例严格回归和 1,679 例全量对照。
系统匹配 1,551 例，Metal 匹配 1,552 例，已有匹配判定无回退。RTL 对照在两端双后端逐像素相同。
圆形路径对照的平均通道误差最高为 0.119992，通道误差大于 32 的像素占比最高为 0.5256%。
`with-big-letter-spacing.svg` 和 `with-letter-spacing.svg` 的 Metal 平均通道误差分别从
0.626 和 1.617 降到 0.105 和 0.151。两端 SVG 包各通过 170 项测试。

#### MVG 第八十五阶段路径文字的基线偏移与旋转

`textPath/with-baseline-shift-and-rotate.svg` 的固定 PNG 与套件的 UB 基线占位图逐字节相同，仍记录
原始像素差异。原实现使用弧长中点所在段的切向。文字跨过三角形顶点时，字形会直接选取其中一条边的方向。
定位改用字形推进区间端点的连线，再沿法线应用 10 个用户单位的基线偏移，最后绕已偏移的原点补充 30° 旋转。

独立对照从水平排版的字串取得字体轮廓和自然推进量，以三角形的解析坐标计算原点和方向，逐簇核对
原点与旋转矩阵，并在原图的三角形和边框上重放显式轮廓。测试要求至少有两个跨顶点的可见簇，避免退化成直线对照。
栅格对照的平均通道误差上限为 0.001，通道误差大于 32 的像素占比上限为 0.001%。
SVG 包另用折线验证闭合接缝、开放端点延长、文字命中和字距推进。

macOS 与 iPad 模拟器的 Core Text 和 HarfBuzz 四组结果一致。目标用例的 Metal 对照逐像素相同，
系统平均通道误差为 0.000467，通道误差大于 32 的像素占比为 0.0004%。
`textPath/complex.svg` 的独立圆形几何对照中，最高平均通道误差由 0.119992 降至 0.01225。
`with-baseline-shift.svg` 对固定 PNG 的平均通道误差约增加 0.30，双后端仍符合原套件匹配阈值。
全量对照中，`textPath` 仍有六例与原始 PNG 不匹配。两例 UB 占位图通过独立几何对照，
其余四例通过白底合成对照。两端 SVG 包各通过 171 项测试。

#### MVG 第八十六阶段文字滤镜包围盒与字距

逐项复核第八十五阶段的 29 例文字原图差异。两例带极端负字距或词距的 PNG 与基线 UB 占位图逐字节相同。
`text-anchor/coordinates-list.svg` 的白底像素误差很低，仍保留原始 Alpha 判定。字体简写、字号调整和
旧式字偶距在固定 PNG 与 resvg 0.51.0 重绘之间仍有差异，不能单凭固定图推断实际排版行为。

`letter-spacing/filter-bbox.svg` 和 `text/filter-bbox.svg` 用同套 Noto Sans 字体以 resvg 0.51.0 重绘，
500×500 图的纯绿色范围与固定图分别完全相同及仅相差一行。原实现的对象滤镜使用墨迹边界，
且常规文字没有进入字距计算。修复后滤镜区复用定位阶段得到的完整字形单元，常规文字复用路径文字的间距计算。
独立场景回归用固定推进量和字体升降部核对根文字、行内 span、隐藏片段、祖先滤镜与跨样式字距的效果区域。
双后端严格套件同时核对两个滤镜用例与两例连写文字，保留既有的参考图和匹配阈值。
带字距的滤镜用例的最高平均通道误差由 12.626 降至 0.177，普通文字滤镜由 12.431 降至 0.256。
数值和长度字距进入簇间推进，百分比仍沿用现有回退。
两端用两种塑形器调查的文字原图差异均由 29 例降到 27 例，既有匹配无回退。两端 SVG 包各通过 172 项测试。

#### MVG 第八十七阶段字体简写、字号调整与旧式字偶距

从第八十六阶段的 27 例剩余文字原图差异中优先处理三个字体用例。各用例保留固定 PNG，
以固定字体和源 XML 构造独立对照。参考图判定和对照判定分别记录。

| 用例 | 固定图核查与实现 |
| --- | --- |
| `font/simple-case.svg` | 修复 SVG 字体简写未进入层叠和无单位字号被误读为字重的问题。以 `64px`、粗体和斜体长写验证。固定字体目录有 Noto Sans 粗体和斜体字面，缺少对应的粗斜体字面。Core Text 匹配固定图，HarfBuzz 的选面结果仍有像素差异。 |
| `font-size-adjust/simple-case.svg` | 从 Noto Sans Regular 的 OpenType 度量读取每千单位 x 高 536，原 64 号按目标 0.3 得到 35.8208955 的显式字号。使用现有塑形结果按实际字面等比调整字形与几何。固定图白底对照的平均通道误差约 1.74，原图的 Alpha 仍有明显差异。 |
| `kerning/10percent.svg` | 200×200 视口的 10% 换算为 20 个用户单位。独立 SVG 显式关闭字偶调整并设置 20 单位字距，验证首尾没有额外间距。固定图与等价间距重绘的文字位置有偏移，原图差异继续记录。另将 `kerning/0.svg` 加入严格回归。 |

三个显式 SVG 对照在系统与 Metal 像素一致。SVG 包回归还核对同元素长写优先级、计算字号与 `em`
的保留、调整后的 `ex`、跨片段锚定，以及零字号调整后恢复显示的子片段。
全量文字原图差异在 Core Text 降为 26 例，HarfBuzz 为 27 例。严格集之外仍有两例极端负间距
占位图和 `text-anchor/coordinates-list.svg` 的透明度差异，沿用第八十六阶段的核查记录。

#### MVG 第八十八阶段坐标列表、透明度与负间距

固定 `text-anchor/coordinates-list.svg` 是没有透明度表的索引 PNG，resvg 0.51.0 重绘与
系统及 Metal 输出均保留透明背景。两个绝对 y 分别开启锚定块，第二块的 x 基于第一块锚定前的推进。
独立对照从无锚定的 `T` 和 `ext` 取得自然推进量，为红、黑两层分别写入显式坐标。
两层逐字形验证位置并比较 RGBA，另校验空白处 Alpha 和原图白底合成误差。
追加用例验证第一块跨多个样式片段时，后续仅改变 y 的块仍从锚定前的 x 继续。

极端负字距和负词距用例的固定 PNG 都与基线 UB 占位图字节相同。负字距用显式逐字 `dx`，
负词距用分隔符两侧各 −5,000 单位的 `dx`，再按自然字宽和有符号位置的极值显式计算居中。
可见字形移出视口，独立对照逐字形核对定位，包括可能留在视口内的空格，避免空白区域像素一致掩盖布局错误。
修复包括应用词距、保留锚定前的游标，以及在负间距导致逆向推进时按字形跨度锚定。

三个用例的系统与 Metal 输出各自与独立对照逐像素一致。坐标列表用例白底合成的每通道平均误差
分别为 0.174014 和 0.191294，空白探针 Alpha 为 0。常规 `-5`、`10` 和 `2mm` 词距用例的
双后端误差由约 0.64–0.79 降到 0.067–0.084。文字原图差异计数保持 Core Text 26 例、HarfBuzz 27 例，
三例剩余未分类差异现均有独立回归。

#### MVG 第八十九阶段粗斜体选面与日文回退

| 用例 | 选面核查与独立验收 |
| --- | --- |
| `text/font/simple-case.svg` | 套件内 Noto Sans Regular 和 Italic 与 Noto 官方 v2.000 同字节，字体集中缺少 Bold Italic。HarfBuzz 为这种粗斜体请求保留实际斜体轮廓和定位推进，用独立字体实例进行原位增厚。专项核对字形编号、字距、轮廓宽度、显式斜体和普通粗体。补充同一提交的真实粗斜体后，验证它优先于合成，并与显式 PostScript 字面的绘制对照。 |
| `text/text/xml-lang=ja.svg` | 默认套件缺少独立的简中、日文和繁中地区字面，原图判定保留为差异。额外提供苹方和 Hiragino W3 时分别选中 PingFang SC、Hiragino Sans 和 PingFang TC，系统与 Metal 各自与显式指定字族的三行对照。专项还核对无标签且含假名、显式 `ja-JP`、日文长音符、繁中语言，以及优先使用调用方指定的字族。 |

真实 Noto Sans Bold Italic 来自官方字体仓库的 [v2.000 文件](https://github.com/notofonts/noto-fonts/blob/bc9353da6f625b7a47035de952c2e8fd9e3ae889/hinted/NotoSans-BoldItalic.ttf)。
resvg 0.51.0 用该字面重绘显式长写，在 400×400 的参考尺寸上，末端字形的黑色实心像素止于
x=316，固定 PNG 止于 x=325。真实粗斜体降低了与固定图的差异，但仍超过原判定阈值。
两种字体配置各自保留原图比较，并分别核对合成轮廓与真实字面选择。补充字体保存在本地，
测试脚本凭 SHA-256 启用同版本粗斜体的专项配置。

```sh
python3 Tests/run-resvg.py --text-backend harfbuzz --prefix text/font/simple-case.svg \
    --font "$noto_bold_italic_ttf"
python3 Tests/run-resvg.py --text-backend harfbuzz --prefix text/text/xml-lang=ja.svg \
    --font "$pingfang_ttc" --font "$hiragino_w3_ttc"
```

两条命令都可加 `--ipad <Simulator-UDID>`。默认字体配置下，两平台以 Core Text、HarfBuzz
各通过 728 例严格回归并完成 1,679 例全量对照。逐例对比第八十八阶段，既有匹配判定无回退。

#### MVG 第九十阶段文字差异归因与补充彩色字体

第八十九阶段有 28 个唯一文字用例仍与固定 PNG 超差，Core Text 涉及 26 例，
HarfBuzz 涉及 27 例。按各例主要差异归类，复合 emoji 的额外字面问题另用显式选面核查。

| 主要原因 | 用例数 | 核查依据 |
| --- | ---: | --- |
| UB 占位图 | 15 | 固定 PNG 的 SHA-256 相同。已有显式坐标、基线、排版变换或路径几何对照。 |
| 固定图的透明度或白底 | 6 | 包括四例 `textPath`、`font-size-adjust/simple-case.svg` 和 `text-anchor/coordinates-list.svg`。白底合成后平均通道差为 0.17–1.74，定位和透明度另有对照。 |
| 历史文字定位或度量 | 4 | 复合 emoji 的坐标列表、百分比 `kerning`、竖排 `lengthAdjust` 和 `em/ex`。逐例保留原图差异，用显式坐标、间距、变换或字体度量验证现行布局。 |
| 字体文件或参考字面 | 3 | 普通彩色 emoji、Noto Sans 粗斜体和日文地区字面。后两例沿用第八十九阶段的同版本字体与地区回退对照。 |

优先处理两个尚有差异的 Core Text emoji 用例。套件的 Noto Color Emoji 含
`CBDT`/`CBLC` 表，当前两端的 Core Text 注册均失败，原先由系统 emoji 字体接替。
调用方可经 SVGHBText 的 `AdditionalFonts` SPI 显式提供这类本地文件。
请求首选字族与文件内字族匹配、整个塑形片段可覆盖时才用 HarfBuzz；显式字面请求或字形
覆盖不足的片段仍走 Core Text。补充字面在文档使用的注册表作用域中获得独立 FontID，
由场景分别保留实际的字体资源。混排回归在同一场景绘制彩色旗帜与普通轮廓字形，
核对首选字族顺序、缺字回退以及两个后端的画布输出。

`emojis.svg` 的独立对照从固定字体的 `hmtx`、`head` 表得到每个笑脸的推进量
`32 × 2550 / 2048 = 39.84375`。以 x=100 居中的四个字形可直接定位到
x=20.3125、60.15625、100、139.84375。复合坐标列表另用三个独立的绝对 y，
验证笑脸、螃蟹与彩虹旗在 90、111、130 上定位。固定 PNG 使用旧坐标
90、130、150，所以仍记录原图差异。原图和独立对照沿用各自的像素判定。
[SVG 2 文字布局算法](https://www.w3.org/TR/SVG2/text.html#TextLayoutAlgorithm)

另用 resvg 0.51.0 从上述显式坐标生成透明参考图。普通 emoji 与复合坐标列表在两个
绘制后端均匹配重绘参考图，平均通道差至多 0.357。

普通 emoji 的 Core Text 原图判定从超差变为匹配，系统和 Metal 平均通道差分别为
0.460、0.403。单个复合彩色旗帜原已匹配，本阶段也改用指定字面并加入严格集。
补充字体后的三个彩色 emoji 用例分别与全 HarfBuzz 的同后端结果一致。
剩余文字原图差异为 Core Text 25 例、HarfBuzz 27 例。

#### MVG 第九十一阶段文字定位与度量对照

| 固定用例 | 独立对照与固定图差异 |
| --- | --- |
| `text/kerning/10percent.svg` | SVG 1.1 的旧式 `kerning` 将百分比列为 N/A。本实现继续兼容该样本，以 200×200 视口的归一化对角线得到 20 个用户单位。Noto Sans 的四个无字偶推进量分别为 556、564、529、361 字体单位。按三个 20 单位的间隔居中，字形原点为 21.76、68.448、115.52、160.912。固定 PNG 的四段黑色字形范围与将这一布局整体左移 20 像素的独立重绘一致，偏移相当于居中计算多计一个末尾间隔。 |
| `text/lengthAdjust/vertical.svg` | Noto Sans 的自然字偶推进共 1,920 字体单位。对照直接把普通横排沿行内轴缩放至 150，再绕旧式 `tb` 列原点旋转 90°。500 像素高的固定图和显式对照的字形纵向边缘相差至多 1 像素，固定图的横向位置比显式对照左移约 15 像素。 |
| `text/text/em-and-ex-coordinates.svg` | 字号 64 的 `0.5em` 为 32。Noto Sans 的 x 高为 0.536em，`3.1ex` 为 106.3424。以该坐标重绘时，500 像素参考图中的字形比固定 PNG 下移 18 像素。以 99.2 重绘可复现固定图的字形范围，对应 `ex=0.5em`。 |

三个用例的固定原图判定仍为差异。以 resvg 0.51.0 从显式坐标和变换单独重绘时，
系统与 Metal 均匹配独立参考，最大平均通道差低于 0.149。百分比字偶距另逐字验证原点，
并允许系统光栅化在亚像素边界产生有限的舍入误差，平均通道差上限为 0.0001，
各通道差大于 32 的像素数必须为零。固定原图的阈值沿用套件原值。

这次定位出两处实际求值问题。文字子片段继承旧式字偶距时，保留声明处已经计算的用户单位，
避免字号改变后重复求值。竖排 `textLength` 的 `ex` 与字符定位共用应用了字号调整的 x 高，
百分比仍取行内轴的视口尺寸。字号 20、`font-size-adjust=.3`、视口高度 200 时，
`calc(25% + 5ex)` 从原先的 100 修正为 80。新增回归对照同一份文档的显式字距、起点和
文字长度，两种字形后端及两个绘制后端均检查实际输出。
[SVG 1.1 字偶距](https://www.w3.org/TR/SVG11/text.html#KerningProperty) ·
[SVG 2 文字长度](https://www.w3.org/TR/SVG2/text.html#TextElementTextLengthAttribute) ·
[CSS 字体相对长度](https://www.w3.org/TR/css-values-4/#font-relative-lengths)

#### MVG 第九十二阶段文字透明度与白底合成

六张 500×500 固定 PNG 的所有像素 Alpha 都是 255。四张 `textPath` 和
`font-size-adjust/simple-case.svg` 使用无透明度的灰度 PNG，
`text-anchor/coordinates-list.svg` 使用没有 `tRNS` 的索引 PNG。独立透明重绘在空白点
(10, 10) 的 Alpha 为 0，在各自字形实心点为 255。两种字形后端、两种绘制后端都检查这两个
样点，并分别保留原始 RGBA 与白底合成判定。

| 用例 | 独立对照 | 与固定图在白底上的平均通道差 |
| --- | --- | ---: |
| `textPath/link-to-rect.svg` | 保留原有矩形描边，使用由四条边构成的闭合导向路径。 | 0.622–0.636 |
| 三例内联 `textPath` | 用显式 `href="#path1"` 复用同一条曲线，验证有效内联路径的优先级及非法路径的回退。 | 0.484–0.517 |
| `font-size-adjust/simple-case.svg` | 用 Noto Sans 的 x 高 0.536em 算出使用字号 35.8208955，显式排版相同的文字。 | 1.722–1.737 |
| `text-anchor/coordinates-list.svg` | 用未锚定的字形推进量计算两个文字块的显式坐标，分别保留红、黑两层。 | 0.174–0.191 |

六例均通过显式 SVG 对照及 resvg 0.51.0 的独立透明重绘。与透明重绘的原始 RGBA 平均
通道差至多 0.224，固定图继续使用原来的 RGBA 阈值和差异判定。

另有一处可独立复现的渲染问题。一个 `tspan` 或 `textPath` 被绝对坐标或子样式拆分成
多个布局片段时，元素的 `opacity` 应作用于这些片段合成后的结果。内联文字按元素作用域
开启和关闭合成层，保留嵌套透明度及其后兄弟节点的绘制顺序。回归用显式 `g` 组对照
重叠字形、路径文字、嵌套片段及嵌套透明度，并在透明画布和白底上检查 50% 不透明度的像素。
[SVG 2 合成组](https://www.w3.org/TR/SVG2/render.html#Groups)

#### MVG 第九十三阶段文字差异归类与混排基线

第九十二阶段仍有 27 个唯一文字用例与固定 PNG 超差，Core Text 涉及 25 例，
HarfBuzz 涉及 27 例。按主要原因归类如下。

| 原因 | 用例数 | 核查依据 |
| --- | ---: | --- |
| UB 占位图 | 15 | PNG 哈希相同。其中 6 例是基线，4 例是竖排与路径文字，另有 1 例竖排 RTL、2 例极端负间距、1 例负字号、1 例跨 span 字素。 |
| 不透明白底参考图 | 6 | 第九十二阶段的独立透明重绘及白底合成。 |
| 历史定位与度量 | 4 | 复合 emoji、百分比字偶距、竖排文字长度和 em/ex 的显式坐标对照。 |
| 固定字体或字面 | 2 | HarfBuzz 默认字体配置下的粗斜体与日文地区字面。 |

测试报告为 15 例标注占位图，并核对固定 PNG 的 SHA-256；各例继续通过各自的独立对照验收。
基线组用显式字形原点和固定字体，经 resvg 0.51.0 生成独立透明参考图。Noto Sans 的字母基线
在 y=100，三个下缘与表意基线
样本使用 y=89.452。根元素的 `reset-size` 对照仍在 y=100；天城文 `use-script`
按字体的上升部推导 y=125.8048。两端系统与 Metal 均匹配独立参考图，原始 RGBA 平均通道差
至多 0.142。固定 PNG 与独立参考图分别判定。

混合脚本的独立字体对照复现了实际错位。旧逻辑在使用 `use-script` 时，仍会按每个字形
的脚本选择 OpenType BASE 行，导致同一元素内的字形落在不同基线上。现在由声明
`use-script` 的元素选定主脚本，后代用这一脚本查找 BASE 行；`reset-size` 只更新基线表的缩放
字号，`no-change` 沿用原字号。缺少匹配的 BASE 行时使用 DFLT 行或现有的度量回退。
带独立 BASE 表的合成字体回归覆盖拉丁与汉字混排、嵌套基线、改字号、路径、竖排和未知主脚本回退。
[SVG 1.1 主基线](https://www.w3.org/TR/SVG11/text.html#DominantBaselineProperty)

#### MVG 第九十四阶段竖排与路径文字的后续定位

第九十三阶段剩余的 10 例竖排与路径文字差异中，5 例使用同一张 UB 占位图，4 例使用
不透明白底图，1 例是旧式竖排 `textLength` 的历史原点差异。占位图组仍用独立的旋转轮廓、
行内起止边、圆和三角形几何验收。白底组和竖排文字长度另用显式坐标生成的透明参考图对照。

`textPath/complex.svg` 圆周后的直排尾文暴露了实际定位错误。离开路径文字时，后续没有显式
坐标的片段现在从路径终点继续。开放路径取已变换几何的终点，单一闭合路径取
`startOffset` 绕回后的一圈接缝。定位与是否有字形落在路径上无关，进入另一条路径会使用
新路径的坐标，显式坐标仍可以开启独立定位。回归覆盖反向路径、多个子路径、百分比和负偏移、
变换后的引用路径、路径外字形以及横排与竖排。
[SVG 2 路径文字定位](https://www.w3.org/TR/SVG2/text.html#TextPathLayoutRules)

圆半径为 60，起始偏移为 −10，尾文的独立原点为
`(100 + 60 cos(π − 10/60), 100 + 60 sin(π − 10/60))`。对照同时核对插入符原点和像素。
`mixed-children-1.svg` 的续排点显式设为 (180, 100)，`mixed-children-2.svg` 的两段续排点
分别设为 (80, 100) 和 (180, 100)。两张固定图沿用历史续排坐标，仍按原阈值匹配。
圆形用例和两例开放路径用例的独立对照平均通道误差分别至多 0.015 和 0.238。开放路径
两例对固定图的误差增加至多约 0.55，修复后的最大误差为 2.142，仍低于 3.0 的阈值。
`very-long-text.svg` 的路径文本超出引导线，修复后尾文同样从路径终点开始。全量扫描仍判定
匹配，平均通道误差最高为 1.203。独立对照以实际路径终点验收，固定 PNG 保留原值。

#### MVG 第九十五阶段粗斜体与地区选面

| 固定用例 | 独立字面对照与结果 |
| --- | --- |
| `text/font/simple-case.svg` | 给 HarfBuzz 补充与套件字体同版的 Noto Sans v2.000 Bold Italic，核对所选字面与显式 PostScript 名相同。用 resvg 0.51.0 从显式字体长写重绘，400×400 图的末端实黑像素止于 x=316，固定图止于 x=325。固定图仍判定差异。 |
| `text/text/xml-lang=ja.svg` | 默认套件的 HarfBuzz 字体集中缺少对应的地区字面，固定差异保留。补充本机字面后，渲染结果匹配固定图，也匹配分别显式指定 PingFang SC、Hiragino Sans 和 PingFang TC 的独立重绘。 |

两端系统与 Metal 对粗斜体和日文独立重绘的平均通道误差分别不超过 0.024 和 0.293。
补充真实字面后，与固定图的误差上限分别为 3.112 和 0.750。原始阈值仍为 3，粗斜体的
固定图差异单独记录。

粗斜体的合成资格按实际覆盖字素的斜体字面设置。过去只给排序第一的斜体字面增厚，
该字面缺字时，后续斜体轮廓会保持常规字重。合成测试把 A、B 分别放入同字族的两个斜体字面，
核对两个字形的轮廓都增厚，推进量保持原值。真实粗斜体、显式字面和显式字重轴沿用原选面规则。

HarfBuzz 的地区回退同时识别 Noto CJK 命名和独立地区命名，例如 `Noto Sans JP`。
独立对照将日文字面放在简中和繁中字面之后，核对 `ja-JP`、`und-Jpan`、无语言且含假名、
`zh-Hant` 和调用方显式指定字族时的选择，两种绘制后端均比较实际像素。
[Noto Sans JP 字族元数据](https://github.com/google/fonts/blob/main/ofl/notosansjp/METADATA.pb)

#### MVG 第九十六阶段非文字像素差异与渐变边界

取第九十五阶段 Core Text、HarfBuzz 在 macOS 和 iPad 模拟器的差异并集，排除文字用例后有
99 个 SVG。保持原尺寸、字体目录和资源，使用 resvg 0.51.0 逐例重新生成透明参考图。
修复前有 58 例双后端匹配，39 例双后端均有差异，2 例为单后端差异。41 张固定 PNG
共用 UB 占位图，其中 26 例已匹配重绘。卷积的非法核大小、目标坐标和零除数共 10 例也已
匹配重绘，非法核透传其输入，零除数按核系数求和。固定 PNG 和重绘都保留各自的误差数据。
[滤镜规范的卷积规则](https://www.w3.org/TR/filter-effects-1/#feConvolveMatrixElement)

| 重绘后仍有差异的诊断分组 | 用例 | 本阶段核查 |
| --- | ---: | --- |
| 渐变起点延展、重合圆与收缩圆 | 4 | 两例重复零偏移、一例重合圆、一例收缩圆。使用 librsvg 与显式像素对照确认后修复。 |
| 滤镜的画刷输入域 | 6 | `FillPaint` / `StrokePaint` 的固定图均为占位图。对照用覆盖滤镜区域的 `SourceGraphic`，把对象包围盒渐变换算成显式用户坐标，6 例均通过独立对照。 |
| 无效引用、循环引用及非法绘制服务的回退 | 13 | 滤镜 3 例、蒙版 3 例、绘制服务参数 5 例、填色后备值 2 例。每组的无效处理规则不同，例如有效但无色标的渐变与无效引用须分别验收。 |
| 裁剪、图块、噪声、标记与 `symbol` 的坐标映射 | 6 | 分别保留坐标、引用框和变换的差异记录。 |
| 长度、视口及 CSS 几何属性 | 8 | 包括字体度量、逻辑视口单位、根尺寸和样式来源。按实际使用值分别建立对照。 |
| 其他单例 | 4 | 背景隔离、ICC、系统 `color-dodge` 和外部 `<use>` 各一例。 |

画刷输入对照按滤镜区域裁剪画刷。默认滤镜区域从对象包围盒的 −10% 开始，宽高为 120%。
原圆形包围盒为 `[40, 160]²`，对照矩形为 `[28, 172]²`，渐变起止仍按原包围盒显式定位。
无子节点且使用 `userSpaceOnUse` 的组直接使用其声明的滤镜区域。
[滤镜输入和滤镜区域规则](https://www.w3.org/TR/filter-effects-1/#element-attrdef-filter-primitive-in)

对 `spreadMethod="pad"` 的线性渐变，起点外使用第一个色标，起点上的重合色标按文档顺序
覆盖。把起点外的常色段加入共享渐变定义，系统和 Metal 使用同一组几何与色标。对有多个
色标的同心同半径渐变，共享场景给出透明画刷，URL 仍有效。对于同心收缩的 `pad` 渐变，
交换起止半径并反转色标，复用两后端的扩张圆绘制。单色标和 `r=0` 使用最后一个色标的纯色。
[SVG 2 渐变和色标](https://www.w3.org/TR/SVG2/pservers.html)
[Canvas 的双圆渐变几何](https://html.spec.whatwg.org/multipage/canvas.html#dom-context-2d-createradialgradient)

`stops-with-equal-offset-5.svg`、`stops-with-equal-offset-6.svg` 和 `fr=0.7.svg` 纳入固定图严格
回归。`fr=0.5.svg` 保留占位图差异，两后端都必须逐像素匹配只画外框的 SVG 对照。该用例原样交给
resvg 0.51.0 重绘时，圆周会出现舍入相关的填色，另以 librsvg 透明结果和显式外框验证。
修复后 99 个用例中有 62 例双后端匹配重绘或外框对照，另外 6 例匹配画刷输入对照。余下
31 例至少一个后端仍有差异，按表中分组继续核查。固定图的非文字差异并集从 99 例降至 96 例。
[像素采样测试](../MVG/Tests/SVGRendererTests/SVGTests.swift)
[固定套件对照](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift)

#### MVG 第九十七阶段无效引用、循环引用与绘制回退

对第九十六阶段余下 31 例中的 13 个引用和回退用例，按原尺寸建立独立 SVG 对照。透明、原色
及描边对照用 resvg 0.51.0 绘制，两个循环蒙版的无环版本用 librsvg 2.63.5 绘制。原固定 PNG
继续用于全量比较，严格测试另比较系统和 Metal 各自绘制的原图与等价图。

| 用例 | 数量 | 独立对照及结论 |
| --- | ---: | --- |
| `filter/invalid-FuncIRI`、`filter-functions/one-invalid-url-in-list` | 2 | 移除整条滤镜声明后均匹配。第一个固定图隐藏对象，第二个仍执行 URL 两侧的 CSS 函数。 |
| `filter/no-children` | 1 | 有效滤镜没有原语树，等价图只画外框。修复前实际保留绿色矩形，修复后同时匹配固定 PNG 和独立对照。 |
| `mask/invalid-FuncIRI` | 1 | 透明黑蒙版使目标无可见像素，独立外框匹配。固定图仍保留绿色矩形。 |
| `mask/recursive-on-child`、`mask/recursive-on-self` | 2 | 子图元互引时，各目标保留自己的展开入口，并用无环叶子替代截断点。蒙版根互引时，保留可见目标进入的 `mask2 → mask1`。两个结果均匹配无环图。 |
| 两例 `invalid-gradientTransform`、`invalid-patternTransform`、`fr=-1`、`negative-r` | 5 | 不可逆绘制服务变换和非法负半径对照使用 `fill="none"`。图案用例仍绘制原有描边。五张固定图均为占位图。 |
| 两例 `invalid-FuncIRI-with-a-…-fallback` | 2 | URL 实际指向存在但无色标的渐变，等价图显式使用 `fill="none"`。固定图使用了颜色后备值。 |

缺失或错误类型的滤镜 URL 使整条声明失效。有效但无原语树的滤镜则清空当前图像与之前的
滤镜结果，后续 URL 仍可用 `feFlood` 等原语产生新图像。带描述节点或退化对象包围盒的空滤镜
遵守同一输出规则。系统和 Metal 共用这套场景处理。回归分别检查前置滤镜被清空、后续填色、
缺失 URL 使整链失效以及元素命中。
[滤镜属性与无效 URL](https://www.w3.org/TR/filter-effects-1/#FilterProperty)
[滤镜原语树](https://www.w3.org/TR/filter-effects-1/#FilterPrimitiveTree)
[蒙版源](https://www.w3.org/TR/css-masking-1/#the-mask-image)
[SVG 2 绘制服务与渐变色标](https://www.w3.org/TR/SVG2/pservers.html#StopNotes)

13 例的独立对照最大平均 RGBA 通道误差为 0.054，单位为 8 位通道值。`no-children.svg` 的
固定图误差从系统 84.321 和 Metal 84.323 分别降至 0.001 和 0.003。非文字固定图差异并集
从 96 例降至 95 例，原先缺少独立结论的 31 例余下 18 例。

#### MVG 第九十八阶段字体长度、逻辑视口与根尺寸

八个固定用例都用显式长度或尺寸构造独立参考，并纳入严格回归。比较使用原测试尺寸和字体。

| 用例 | 独立对照 |
| --- | --- |
| `ex-values` | Noto Sans Regular 的 x 高为每千字体单位 536。在字号 40 下，`1ex = 21.44`。 |
| `ic-values` | Mplus 1p 的「水」字为全角推进。在字号 32 下，`1ic = 32`。固定图只有外框。 |
| `vi-and-vb-values`、`vmin-and-vmax-values`、`vw-and-vh-values` | 初始视口为 `200×200`，矩形位置为 `(10, 10)`，大小为 `60×60`。显式对照使用用户单位。 |
| 两个 `non-presentational-attribute` | 内联 `height:160px` 和样式表中的同一声明均等价于显式 `height="160"`。固定图沿用 SVG 1.1 对几何属性的处理。 |
| `svg/no-size` | 无指定尺寸、宿主视口或 `viewBox` 时使用 `300×150`。显式同尺寸对照保留底部裁切。 |

独立 SVG 的根尺寸按级联后的 `width`、`height` 求值。样式表、内联声明和继承的字体环境由
现有 CSS 层叠提供。若宿主提供视口，输出表面使用该尺寸。零尺寸产生透明场景。媒体规则在
宿主视口或初始尺寸提示下求值，子图元的视口单位使用最终场景尺寸。`intrinsicSize` 仍是解析时
从根属性和 `viewBox` 提取的布局提示，依赖字体或视口上下文的值延后求解。实际场景尺寸由
`scene.bounds` 提供。
[SVG 初始视口](https://www.w3.org/TR/SVG2/coords.html#ViewportSpace)
[SVG 几何属性](https://www.w3.org/TR/SVG2/geometry.html)
[CSS 字体与视口相对单位](https://www.w3.org/TR/css-values-4/#relative-lengths)

本机 WebKit 在根属性 `250×180` 与 CSS `200×120` 同时存在时采用 `200×120`。像素回归再将
样式表宽度、内联 `em` 高度和竖排 `vi`、`vb` 同时放入一个 SVG，并与显式坐标对照。另核对
宿主视口、百分比零宽，以及根属性中的 `em`、`vi` 和 `vb` 尺寸。根 `vi`、`vb` 使用初始
尺寸提示求值一次，子元素再使用已建立的视口。
[长度对照与根尺寸测试](../MVG/Tests/SVGRendererTests/SVGTests.swift)

#### MVG 第九十九阶段裁剪、滤镜和实例的坐标映射

复核第九十八阶段余下 10 例中的 6 个坐标映射用例，保持原尺寸和背景，分别比较固定 PNG 和
显式坐标对照。显式参考使用 resvg 0.51.0 绘制，另外用 WebKit 核对 marker 的参考点。

| 用例 | 独立对照与结论 |
| --- | --- |
| `circle-shorthand-with-stroke-box` | 120 单位矩形和 20 单位描边形成 140 单位描边框，等价裁剪圆的圆心为 `(100, 100)`、半径为 70。固定图使用白底。 |
| `transform-on-clipPath` | 把平移与旋转移到裁剪矩形上，保留 `objectBoundingBox` 映射。裁剪几何完全移出目标，只保留外框。 |
| `feTile/complex-transform` | 滤镜区域为 `(31, 22.5, 108, 90)`。偏移和裁剪后的色块为 `[36, 38] × [33, 38]`，在原 10×10 子区域内重复。用显式图案保留原剪切与旋转。固定图为占位图。 |
| `feTurbulence/primitiveUnits=objectBoundingBox` | 100×100 对象框将频率从 `0.05` 换算为用户空间的 `0.0005`。以对象原点为平移量，使用用户空间滤镜，保留噪声相位。固定图的噪声频率与单位空间不同。 |
| `marker/percent-values` | 以 200×100 的引用方视口换算，marker 宽高为 `20×20`，参考点为 `(10, 10)`。固定图与 WebKit 都与这组显式数值一致。 |
| `symbol/with-transform` | 改用带显式剪切矩阵的嵌套视口，内容和视口裁剪一起变换。固定图按其 SVG 1.1 预期省略剪切。 |

marker 没有 `viewBox` 时，参考点的百分比使用引用方视口。marker 内图形的百分比仍按 marker
自身视口求值。有 `viewBox` 时按其宽高换算参考点，再应用 `preserveAspectRatio` 和放置矩阵。
回归覆盖嵌套视口、两种百分比基准、内部百分比和 `strokeWidth` 缩放。
[SVG 2 marker 参考点](https://www.w3.org/TR/SVG2/painting.html#MarkerElement)
[SVG 单位](https://www.w3.org/TR/SVG11/coords.html#Units)
[滤镜子区域](https://www.w3.org/TR/filter-effects-1/#FilterPrimitiveSubRegion)
[SVG 2 symbol](https://www.w3.org/TR/SVG2/struct.html#SymbolElement)

严格回归同时验证固定 PNG 和等价图。变换后的 `feTile` 以显式图案核对周期和裁剪，并单独
检查离屏采样导致的边缘误差。描边框圆形裁剪同时核对透明输出和固定图的白底合成。六张独立
参考图的最大平均 RGBA 通道误差为 0.497，单位为 8 位通道值。marker 固定图误差在系统后端
从 4.416 降至 0.049，在 Metal 从 4.437 降至 0.043。

#### MVG 第一百阶段背景继承、颜色回退、外部引用与色彩减淡

核对最后四个尚无独立对照的非文字像素差异。保留固定 PNG 和原有像素阈值，严格验收同时要求显式对照通过。

| 固定套件用例 | 独立对照与处理 |
| --- | --- |
| `filters/enable-background/inherit.svg` | 内层显式继承到 `new`，从透明背景开始。把滤镜替换为向右平移 100 单位的绿色矩形。固定图还包含外层蓝色矩形的副本，两后端匹配显式对照。 |
| `painting/fill/icc-color.svg` | 文档没有声明 `acmecmyk` 配置。对照使用指定的 sRGB 红色，两个后端都保留填充和边框。固定 PNG 的校验和与套件 UB 占位图相同。 |
| `structure/use/xlink-to-an-external-file.svg` | 直接在 `(40, 120)` 排版绿色、64 单位的 Noto Sans 文本。两个后端逐像素匹配内联对照。固定 PNG 使用白底，仍独立检查白底合成误差。 |
| `painting/mix-blend-mode/color-dodge.svg` | 在不透明绿色重叠区域，用从 `#008000` 到 `#00ff00` 的显式不透明渐变替换混合，其余区域保留源渐变。系统后端固定图平均通道差由 6.550 降至 0.059，Metal 为 0.050。 |

系统后端在 `color-dodge` 时用直通通道求混合值，再按源和背景透明度执行预乘源上合成。
组滤镜、蒙版和不透明度先于混合。已隔离的组合成域复用其离屏位图，只有根合成域本身需要
读取背景时才建立对齐设备像素的页面表面。计算仅覆盖目标与裁剪交集，额外表面受现有字节预算约束。
根合成在修改宿主上下文前完成。回归覆盖透明和不透明背景、隔离、坐标变换、宿主裁剪、配额耗尽和 Metal 局部重放。
[SVG 1.1 背景继承](https://www.w3.org/TR/SVG11/filters.html#EnableBackgroundProperty) ·
[SVG 1.1 画刷颜色回退](https://www.w3.org/TR/SVG11/painting.html#SpecifyingPaint) ·
[SVG 2 use 样式继承](https://www.w3.org/TR/SVG2/struct.html#UseElement) ·
[CSS color-dodge 公式](https://www.w3.org/TR/compositing-1/#blendingcolordodge)

#### MVG 第一百零二阶段非文字固定参考图复核与样式表导入

从第一百零一阶段四份全量报告取非文字差异并集。93 张固定图中有 41 张的哈希与套件
占位图相同。保留原 SVG、资源和像素尺寸，使用 resvg 0.51.0 重绘全部 93 例。修复前
58 例双后端匹配重绘，35 例双后端仍有差异。35 例中，29 例已有严格回归的显式对照，
另有 6 例使用 resvg 尚未支持的 `FillPaint` 或 `StrokePaint` 滤镜输入。复核这 6 例时，
将相同画刷及滤镜坐标显式放到 `SourceGraphic` 矩形上再重绘。
六个画刷输入及外部样式的独立参考图在两端双后端均通过，最大平均 RGBA 通道误差为
0.307，单位为 8 位通道值。六个画刷输入现纳入严格集。两后端分别与显式矩形对照
逐像素匹配，仍独立记录固定占位图的差异。

`structure/style/external-CSS.svg` 的固定图和显式内联样式都给出绿色，原实现在样式表末尾
丢弃省略分号的 `@import`，留下红色。CSS 解析器改为在合法的顶层导入到达文件末尾时
保留该规则。SVG 仍通过宿主资源表展开本地样式表，按各级表的基址及原有配额处理。
回归覆盖嵌套文件末尾导入、媒体条件、非法导入位置和越界引用。固定用例同时验证固定图
和内联规则，已加入严格集。[CSS Syntax at-rule 解析](https://www.w3.org/TR/css-syntax-3/#consume-at-rule)

匹配重绘仅证明两种实现的当前输出一致。当时 `stroke-linejoin="arcs"` 使用尖角近似，
resvg 0.51.0 也报告该值无法解析。两例远程图片继续受资源授权约束。占位参考图和历史
透明度差异沿用第一百零一阶段的判定依据及阈值。

#### MVG 第一百零三阶段曲率连续的描边连接

`stroke-linejoin="arcs"` 按端点切向确定外缘。贝塞尔曲线用双精度端点曲率求密切圆，
直线延续其外缘切线。外缘圆相离时对称增大，互相包含时缩小大圆并增大小圆，均保持
外缘切点与切向。紧曲率使用圆角，直线组合使用裁切尖角。尖角限制按穿过接合尖端的
平分圆弧度量，裁线垂直于度量圆弧在限制位置的切线。[SVG 2 草案的线连接](https://svgwg.org/svg2-draft/painting.html#LineJoin)

SVG 层叠通过内部描边标志传递此样式。系统和 Metal 都在描边坐标系内使用
[GraphicsCoreCG 的轮廓展开](../GraphicsCore/Sources/GraphicsCoreCG/StrokeOutline.swift)，并将结果
作为一条非零绕向的轮廓绘制。虚线先切出实际描边区间。非缩放描边在视口坐标中求轮廓，
普通描边在本地坐标中求轮廓。退化控制点用有限的端点切线，无法稳定求出向前圆弧交点时
使用裁切的切线连接。轮廓构建受路径与虚线工作量上限约束。

固定的 `painting/stroke-linejoin/arcs.svg` PNG 是占位图。严格回归用显式圆弧路径核对
半径约为 111.143 和 127.012 的外缘在 `(139.959, 52.011)` 相交。另检查 500×500 输出中
`(346, 130)` 保持不透明、`(346, 128)` 保持透明。旧尖角在这两个点的覆盖率相反。
独立几何测试覆盖线与曲线、相交外缘、相离外缘、包含外缘和受限剪裁。

#### MVG 第一百零四阶段尖角裁切

`stroke-linejoin="miter-clip"` 沿连接点的两条外缘切线延伸尖角。尖角超出限制时，用垂直
于外角平分线的直线裁切。裁线到原连接点的距离是半线宽乘以 `stroke-miterlimit`。
直线与曲线连接都使用端点切向。未超限时保留完整尖角。反向折返时使用等宽的截平延伸。
[SVG 2 尖角限制和描边几何](https://svgwg.org/svg2-draft/painting.html#LineJoin)

系统和 Metal 共用 GraphicsCoreCG 的轮廓展开。限制不小于 1 时，可在原生斜切轮廓上补充
尖角。更短的限制可能截去斜切区域，轮廓由平头线段、裁切后的连接和开放轮廓的端帽合并
而成。虚线先分段，闭合轮廓补齐首尾连接，非缩放描边在视口坐标中计算裁线。

独立对照用显式多边形覆盖 90° 尖角、反向折返、闭合轮廓、虚线和非缩放描边。
固定的 `painting/stroke-linejoin/miter-clip.svg` 还对照曲线交接处的显式裁切多边形，
并检查斜切边与裁线之间的像素保持不透明、裁线外的像素保持透明。
两端双后端的 Alpha 采样均为 255 和 0，系统和 Metal 相对固定图的平均每通道绝对误差
由 0.116、0.141 分别降至 0.024、0.044。

#### MVG 第一百零五阶段描边差异复核

对第 104 阶段的 75 个 `painting/stroke*` 用例核查固定图。两个超差用例都是 UB 占位图。
圆弧连接沿用第 103 阶段的显式圆弧对照。负线宽声明无效，继续按 CSS 级联求宽度。
该用例无其他线宽声明，独立对照用 1 用户单位宽的红色矩形环，并检查轮廓内外的 Alpha。
固定 PNG 与圆弧用例的占位图哈希相同。resvg 0.51.0 和 librsvg 原样重绘时省略了红色描边。
[SVG 2 线宽与无效值](https://svgwg.org/svg2-draft/painting.html#StrokeWidthProperty)

固定图阈值内另确认了两个几何差异。

| 用例 | 独立几何对照与修复 |
| --- | --- |
| `stroke/gradient-with-objectBoundingBox-and-fallback-on-lines.svg` | 水平线和竖直线分别对照 3 用户单位宽的绿色矩形。几何包围盒的一边为零时，对象框渐变无法绑定，绘制改用声明的备用色。有效的空渐变仍透明。 |
| `stroke-linecap/zero-length-path-with-square.svg` | 用四个 20×20 的方形逐像素对照。系统描边原先在这些点绘制了旋转的方形。轮廓构建现在提取零长度子路径，按描边坐标生成方形，再与其余轮廓合并填充。混合路径另核对了重叠处的透明度和仅移动子路径。 |

方形端帽在两端双后端均逐像素匹配显式方形，系统相对固定图的平均通道误差从 1.314212
降至 0.000060。渐变备用色相对固定图的误差由 2.276124、2.280020 分别降至
0.001636、0.003956，两后端分别通过独立矩形对照及 Alpha 采样。

[SVG 2 对象包围盒](https://svgwg.org/svg2-draft/coords.html#ObjectBoundingBoxUnits) ·
[SVG 2 线帽](https://svgwg.org/svg2-draft/painting.html#LineCap)

#### MVG 第一百零六阶段 marker 顶点和视口复核

第 105 阶段的 63 个 `painting/marker/` 用例中，两张固定图超出阈值。
`target-with-subpaths-2.svg` 和 `with-viewBox-1.svg` 的 PNG 均与套件 UB 占位图的哈希相同，
严格回归分别检查显式顶点放置和裁切后的三角形。

| 独立对照 | 处理 |
| --- | --- |
| `target-with-subpaths-1.svg`、`target-with-subpaths-2.svg` | 把每个顶点的标记改写为指定位置、颜色和透明度的三角形。整条路径仅第一、最后顶点使用 start、end，中途的子路径端点与闭合点使用 mid。各子路径单独求入射与出射切向。 |
| `with-viewBox-1.svg`、`with-viewBox-2.svg` | 在文档空间写出裁切后三角形。分别验收居中等比映射与带非零原点的非等比映射，保留原固定图判定。 |
| 圆形、直角矩形和圆角矩形 | 基础图形按等价路径的顶点绘制标记。圆和圆角矩形的末段曲线已经回到起点，内部补写的关闭命令不再额外增加标记。 |
| `the-marker-property.svg` 与 CSS 对照 | 表现属性接受 `marker-start`、`marker-mid` 和 `marker-end`。CSS 声明中的 `marker` 简写继续展开为这三项。 |

`refX`、`refY` 定位关键字先换算为内容坐标，再应用 `viewBox` 映射。另用显式矩形覆盖
`none` 和 `slice`、旋转后的视口裁剪，以及 `auto-start-reverse` 只翻转整条路径的起点
标记。两个使用固定占位图的案例保留原始差异状态，独立对照单独验收。
`with-viewBox-1.svg` 在两端双后端均逐像素匹配显式三角形，标记内外的 Alpha 为
191 和 0。`target-with-subpaths-1.svg` 相对固定图的平均每通道误差在系统后端
从 0.515 降至 0.123，在 Metal 从 0.479 降至 0.087。

[SVG 2 marker 定位与典型处理](https://svgwg.org/svg2-draft/painting.html#Markers) ·
[SVG 2 基础图形等价路径](https://svgwg.org/svg2-draft/shapes.html) ·
[SVG 2 表现属性索引](https://svgwg.org/svg2-draft/attindex.html#PresentationAttributes)

#### MVG 第一百零七阶段渐变与图案包围盒

检查第 106 阶段四份全量报告中 187 个渐变、图案和上下文画刷用例。9 个用例超过固定图
阈值，其中 6 个沿用已建立的独立对照。本阶段补齐余下 3 个用例的严格验证。

| 用例 | 独立几何和判定 |
| --- | --- |
| `invalid-gradientUnits.svg` | 对象框为 `[20,180]²`。默认径向渐变显式写为中心 `(100,100)`、半径 80 的用户空间渐变。固定 PNG 是 UB 占位图。 |
| `overflow=visible.svg` | 图案内容均在单元内。把图案展开为按 20 单位步长放置的灰绿矩形，再按圆角矩形裁切。固定 PNG 是 UB 占位图。 |
| `with-pattern-objectBoundingBox-in-use.svg` | 直接投影矩形与两个星形的顶点，在宿主空间求得 `[75,305] × [-105,125] / √2`。对照把三个路径铺在同一用户空间图案上，图案周期为 `23 / √2`，保留经缩放后的描边宽度。固定图继续单独比较。 |

`<use>` 测量先把叶子路径变换到宿主空间，再求紧包围盒。旋转和错切下，在中间容器
提前取轴对齐外接矩形会扩大最终对象框。二次和三次贝塞尔曲线直接在目标坐标求导数极值，
测量不生成弧长或展平边。上下文填色和描边复用宿主范围，嵌套转发保留原始绑定。
独立测试用两级相反的旋转，核对矩形图案周期、渐变分界和嵌套 `context-stroke` 转发。

上下文图案用例修复后，系统与 Metal 相对绝对几何对照的平均通道误差分别为 0.112 和
0.126。较大的固定图周期与紧包围盒不同，两后端相对固定图的误差仍约为 21.74。
resvg 0.51.0 原样重绘与显式几何也有约 21.92 的误差。非法渐变单位用例逐像素匹配
显式渐变，图案溢出用例相对显式矩形的误差最多为 0.0013。

[SVG 2 紧包围盒](https://svgwg.org/svg2-draft/coords.html#BoundingBoxes) ·
[SVG 2 上下文画刷](https://svgwg.org/svg2-draft/painting.html#SpecifyingPaint)

#### MVG 第一百零八阶段嵌套图案与分数像素采样

`out-of-order-referencing.svg` 的上半幅对象框为 160 × 70，图案单元为 24 × 21。
下半幅每个 20 × 20 外层单元的右下象限为 10 × 10，用该象限的对象框计算内层
1.5 × 3 的图案单元。灰色块为 1 × 1，绿色块在内层单元右边缘被裁至 0.5 × 1。
独立对照将两组矩形按周期和原点展开，分别与单元和目标相交。对照保留原描边和外框，
使用显式路径绘制色块。

在 500 × 500 画布的第 328 行（从 0 开始），固定 PNG 在下半幅细密图案中的
Alpha 序列每 10 像素重复。按 1.5 用户单位换算，每个单元宽 3.75 像素，
四个单元的像素相位在 15 像素后重合。显式路径和 resvg 0.51.0 重绘均呈现
15 像素周期，重绘仍有边缘采样差异。固定 PNG 和独立对照分别比较。

系统后端原先将内外两级图案先后栅格化，分数像素边界在中间表面被重采样。Metal
在同一边缘叠加了矩形与单元裁剪的覆盖率。两个后端共用[矩形展开逻辑](Sources/SVG/SVGRendering/PatternGeometry.swift)，
在双精度用户坐标中先求几何交集，再直接绘制。展开限于轴对齐、单元内无重叠的
不透明纯色矩形，最多递归 8 层。步数、交叠检查与输出矩形计入每次 4,096、每份绘制
或录制 100,000 的工作限额。超出限额，或包含旋转图案、描边、图像及合成组时，
使用原有离屏或裁剪路径。Metal 仍对实际录制命令计费。

独立对照的平均每通道误差，系统后端从 0.928909 降至 0.034128，Metal 从 0.760334
降至 0.004354。两个后端均通过原固定 PNG 判定，且与独立对照之间最大通道差超过 32
的像素数降为零。另有[场景测试](Tests/SVGTests/EffectTests.swift)断言非整数原点和相邻单元的
裁剪坐标，并验证重叠与低预算时的回退。

图案目录 31 个用例的固定图判定保持一致。两个后端均有 29 例匹配，余下两例为已有
参考差异。全量用例中的变化还涉及填色透明度和文字图案，原有匹配均通过复测。

[SVG 2 图案坐标与单元裁剪](https://svgwg.org/svg2-draft/pservers.html#PatternElement)

#### MVG 第一百零九阶段图案固定参考差异复核

图案目录剩余两张固定 PNG 的 SHA-256 相同，均为带边框的黑色 UB 字样占位图。严格测试
同时校验固定 PNG 的哈希及原有差异判定，再与各用例的独立几何比较。

| 用例 | 几何对照与重绘结果 |
| --- | --- |
| `invalid-patternTransform.svg` | 零矩阵把图案单元压缩成一点。独立对照只绘制圆角矩形的原有描边和外框。系统与 Metal 均逐字节匹配。librsvg 2.63.5 的原样重绘也逐字节匹配由它绘制的对照。resvg 0.51.0 的原样重绘与它绘制的 `overflow=visible.svg` 字节相同，都保留了棋盘图案。 |
| `overflow=visible.svg` | 两个 10 × 10 色块都在 20 × 20 单元内。显式铺设色块，再按圆角目标裁剪。相对对照，系统绘制的平均每通道误差为 0.001278，最大通道差超过 32 的像素有 2 个。Metal 逐字节匹配。两个参考实现分别重绘原样和对照，两张图各自逐字节相同。 |

[双后端专项测试](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)另用行列式为零的非零
矩阵检查模板继承、无备用色时的描边、半透明备用色和可逆反射覆盖继承值。跨单元测试使用
非零平铺原点，核对溢出色块在相邻单元和目标边缘处的几何交集。SVG 2 对显式
`overflow="visible"` 时单元外内容的呈现未作定义。本实现对单元外内容采用裁剪。
原用例验证单元内的色块及目标圆角的裁剪。

[SVG 2 图案的 overflow 规则](https://svgwg.org/svg2-draft/pservers.html#PatternElement) ·
[CSS Transforms 的奇异矩阵规则](https://www.w3.org/TR/css-transforms-1/#transform-function-lists) ·
[SVG 2 备用画刷](https://svgwg.org/svg2-draft/painting.html#SpecifyingPaint)

#### MVG 第一百一十阶段卷积与滤镜列表的独立像素对照

第 109 阶段的全量报告中，`filters/` 下有 47 个用例与固定 PNG 超差。其中 15 个已有
整图等价对照，11 个已有 Alpha 采样，21 个尚无独立检查。先补齐卷积的 14 个未对照用例，
再将卷积透明边缘用例从 Alpha 采样扩展到整图，并验证两例滤镜列表。

| 用例 | 独立对照与结论 |
| --- | --- |
| 9 个无效卷积核、尺寸或目标点 | 直接按 40 × 40 用户单位的图案周期、蓝黄矩形及其透明度生成 SourceGraphic。10 张相同历史 PNG（含零除数）只有外框。9 个无效参数样例在两个后端均逐字节保留输入。 |
| `divisor=0.svg` | 9 个权重均为 0.1，除数取 0.9，预期为 3 × 3 样本的均值。系统与 Metal 的平均通道误差分别为 0.011 和 0.01177。 |
| `bias=-0.5.svg`、`bias=0.5.svg`、`bias=9999.svg` | 从 SourceGraphic 的 sRGB 预乘色值求得线性 RGB 输入，再按卷积、偏置和 Alpha 公式求值。正偏置在无墨处生成约 128 的 Alpha，极大正偏置生成不透明白。三例固定图为 UB 占位图。 |
| `edgeMode=none.svg` 与 `edgeMode=wrap-with-matrix-larger-than-target.svg` | 前者在目标外补透明黑，沿用既有 Alpha 测点并比较整图。后者按 34 个设备像素宽的滤镜位图计算回绕，旋转后的唯一非零核系数读取 `x + 9`。该固定图为 UB 占位图。 |
| `two-exact-urls.svg` | 用一条滤镜中的两个显式高斯模糊基元对照重复 URL。滤镜区域由原对象框的 10% 外扩得到 `[4,196]²`。两个后端均逐字节匹配。固定图为 UB 占位图。 |
| `url-and-grayscale.svg` | 对纯色 `seagreen` 先按 CSS 的 sRGB 权重求灰度 115.4738，再模糊得到相同覆盖率的对照。固定图中心为 122，librsvg 2.63.5 重绘为 122，resvg 0.51.0 重绘为 115。系统与 Metal 相对独立对照的平均通道误差为 0.091248 和 0.099144。 |

[卷积像素对照](../MVG/Tests/SVGRendererTests/ConvolutionReference.swift)使用固定输入的
坐标和色值计算预期 RGBA。外框单独绘制。卷积用例的平均通道误差最多为 0.14725。
17 个对照均无最大通道差超过 32 的像素。严格集同时核对固定参考图判定和独立对照。

尚无独立对照的 5 例为 `enable-background/with-mask.svg`、
`feColorMatrix/type=saturate-with-a-large-coefficient.svg`、
`feColorMatrix/type=saturate-with-negative-coefficient.svg`、
`feTurbulence/stitchTiles=stitch.svg` 和 `filter/on-the-root-svg.svg`。
原有 Alpha 探针和白底对照继续执行。

[Filter Effects 1 卷积核、边缘与偏置](https://www.w3.org/TR/filter-effects-1/#feConvolveMatrixElement) ·
[Filter Effects 1 滤镜函数的顺序与色彩空间](https://www.w3.org/TR/filter-effects-1/#FilterProperty)

#### MVG 第一百一十一阶段背景蒙版、饱和度、噪声拼接与根滤镜

第 110 阶段尚无独立对照的 5 个滤镜用例共用同一张带边框的 UB 占位图。保留固定 PNG
的哈希和差异判定，另为实际图形建立像素对照。

| 用例 | 独立对照与结论 |
| --- | --- |
| `enable-background/with-mask.svg` | 蓝色矩形决定蒙版的默认范围，横坐标从 24 到 96。偏移后的背景从 120 开始，因此被蒙版裁掉。剩余像素用灰度渐变的亮度乘以 Alpha，再将蓝色合成到绿色之上。系统与 Metal 的平均通道误差分别为 0.010482 和 0.00325。扩大蒙版的专项用例让绿色、蓝色及两者的重叠区可见，验证背景先捕获再偏移，最终只应用一次蒙版。 |
| 饱和度 `99999` 与 `-0.5` | 按四个 sRGB 色标插值，量化到输入表面后转为线性 RGB，以 `Y + s × (RGB − Y)` 计算各通道。大系数用例在 Metal 上逐字节匹配。系统后端有 400 个像素的最大通道差超过 32，均可由源渐变通道在一个 8 位级别内的舍入引起的阈值跳变解释。负系数用例的平均误差分别为 0.1867 和 0.0148。 |
| `feTurbulence/stitchTiles=stitch.svg` | 120 用户单位的原语子区域将 0.03 调整到每 30 单位一个周期，横向和纵向各四个周期。根据 SVG 的种子递推与排列预先推导 4 × 4 格点的 RGBA 梯度，在 500 × 500 输出的像素中心计算拼接噪声。系统和 Metal 的平均通道误差分别为 0.000009 和 0.000006。 |
| `filter/on-the-root-svg.svg` | 将同一模糊显式应用到包含主体矩形和外框的组，滤镜范围取 `[-18.8, 218.8]²`。两个后端均逐字节匹配。独立 Alpha 采样显示外框中心、主体上边界外一像素及主体中心分别为 25、122 和 255。 |

[数值对照](../MVG/Tests/SVGRendererTests/ResvgPixelReference.swift)覆盖蒙版、饱和度和拼接噪声。
[扩大蒙版专项用例](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)比较整页和 Metal 局部重放。
[SVG 1.1 背景输入](https://www.w3.org/TR/SVG11/filters.html#AccessingBackgroundImage) ·
[CSS Masking 1 蒙版像素](https://www.w3.org/TR/css-masking-1/#MaskValues) ·
[Filter Effects 1 色彩矩阵](https://www.w3.org/TR/filter-effects-1/#feColorMatrixElement) ·
[Filter Effects 1 拼接噪声](https://www.w3.org/TR/filter-effects-1/#element-attrdef-feturbulence-stitchtiles) ·
[Filter Effects 1 滤镜适用元素](https://www.w3.org/TR/filter-effects-1/#FilterProperty)

#### MVG 第一百一十二阶段裁剪与蒙版的几何和 Alpha 对照

裁剪与蒙版目录的 8 个固定参考图差异均纳入严格回归。沿用 5 个已有的整图对照，
增加 3 个独立几何对照。全部 8 个用例同时检查独立推导的 Alpha 样点，两个圆形
裁剪仍与固定 PNG 进行白底合成比较。

| 用例 | 对照依据与验证结果 |
| --- | --- |
| `clip/simple-case.svg` | PNG `<image>` 不建立子视口，旧式 `clip` 不适用。保留原 PNG 与图片位置，移除 `clip` 后两个后端均逐字节一致。图片左右内侧样点的 Alpha 均为 255，固定图均为 0。 |
| `clipPath/circle-shorthand-with-view-box.svg` | 以 `(100, 100)` 为圆心、100 为半径，将圆和 `[20, 180]²` 的交集直接画成长边与圆弧组成的路径。系统和 Metal 的平均通道误差分别为 0.002372 和 0.008744，最大通道误差超过 32 的像素分别为 0 和 24 个。圆外角落 Alpha 为 0，白底 PNG 的同一点为 255。 |
| `clipPath/on-the-root-svg-without-size.svg` | 根视口按 200 × 200 的 `viewBox` 求尺寸。在显式定尺寸的文档里直接填充星形，排除星形之外的外框。系统的平均通道误差为 0.000473，Metal 逐字节一致。固定 PNG 经哈希核实为通用 UB 占位图。 |
| `clipPath/circle-shorthand-with-stroke-box.svg` | 半径为 70。Alpha 样点验证超出填色边界的描边仍可见，超过圆形剪裁半径的区域透明。 |
| `clipPath/transform-on-clipPath.svg` | 在归一化对象框坐标中应用变换后，裁剪区域完全移出视口。目标中心透明，独立绘制的外框保留。 |
| `mask/invalid-FuncIRI.svg` | 缺失蒙版图像按透明黑处理。被蒙版矩形的样点均透明，外框保持不透明。 |
| `mask/recursive-on-child.svg` | 沿每条活动引用链截断重复引用，两个矩形各保留两层蒙版。灰度渐变的蒙版系数为 `g(t) = t × (1 − t)`。按 `g(tx)²` 计算，两矩形的横向中点 Alpha 均为 16，中间空隙为 0。 |
| `mask/recursive-on-self.svg` | 第二层蒙版旋转 90°，其 Alpha 按 `g(tx) × g(ty)` 计算。中心以及分别沿水平方向和垂直方向偏移后的样点为 16、8、8，固定图为 64、64、33。 |

[整图对照](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift) ·
[Alpha 验收](../../Tests/run-resvg.py) ·
[CSS Masking 1 旧式 clip](https://www.w3.org/TR/css-masking-1/#clip-property) ·
[SVG 1.1 视口建立规则](https://www.w3.org/TR/SVG11/coords.html#EstablishingANewViewport) ·
[CSS Masking 1 裁剪参照框](https://www.w3.org/TR/css-masking-1/#valdef-clip-path-view-box) ·
[CSS Masking 1 蒙版图像](https://www.w3.org/TR/css-masking-1/#the-mask-image) ·
[CSS Masking 1 蒙版计算](https://www.w3.org/TR/css-masking-1/#MaskValues)

#### MVG 第一百一十三阶段结构与变换的几何对照

为结构目录中尚无独立对照的 10 例补齐整图验收。8 张固定 PNG 与通用 UB 占位图
哈希一致。另两张固定图包含网络图片，离线绘制只使用宿主提供的资源。

| 用例 | 独立几何对照 |
| --- | --- |
| `image/float-size.svg` | 64 × 64 的 JPEG 在 64.5 × 63.5 的放置框内等比居中。直接把原图放在 `(8.5, 8)`，尺寸为 63.5 × 63.5。 |
| `image/no-height-on-svg.svg`、`no-width-on-svg.svg`、`no-width-and-height-on-svg.svg` | 内联原资源的矢量图形，在 `(8, 8)` 建立显式视口。省略一轴的两例使用 64 × 64。两轴都省略时，本库以资源的 100 × 100 `viewBox` 补齐尺寸。 |
| `image/url-to-png.svg`、`url-to-svg.svg` | 仅保留原位置和尺寸的外框，核对离线资源不足时的透明主体。 |
| `svg/funcIRI-parsing.svg`、`funcIRI-with-invalid-characters.svg` | 用规范片段名和从 x = 20 到 x = 180 的绝对用户坐标绘制等价渐变，分别核对 URL 空白处理和数字开头的 ID 引用。 |
| `svg/invalid-id-attribute-1.svg`、`invalid-id-attribute-2.svg` | 直接绘制 `(20, 20)` 到 `(180, 180)` 的绿矩形，核对 `<use>` 对数字开头和西里尔字母 ID 的解析。 |

外层 `<image>` 先按资源固有比例和自身的 `preserveAspectRatio` 计算图片范围。
嵌入 SVG 的根 `viewBox` 分别沿两轴映射到资源视口，避免再次等比缩放。宽高属性为
40 × 20、`viewBox` 为 20 × 20 的专项用例用显式矩形验证默认 `meet` 和 `none`。
SVG 独立绘制时仍按自身根节点的 `preserveAspectRatio` 处理。

[结构整图对照](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift) ·
[嵌入图片双后端测试](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) ·
[SVG 2 图片尺寸与宽高比](https://www.w3.org/TR/SVG2/embedded.html#ImageElement) ·
[SVG 2 ID 处理](https://www.w3.org/TR/SVG2/struct.html#IDAttribute) ·
[CSS Syntax URL 标记](https://www.w3.org/TR/css-syntax-3/#consume-url-token)

#### MVG 第一百一十四阶段形状与视口长度对照

形状目录剩余的 5 个固定参考图差异已有显式坐标对照。`ex-values.svg` 和
`ic-values.svg` 按套件字体度量核对，`vi-and-vb-values.svg`、`vmin-and-vmax-values.svg`
及 `vw-and-vh-values.svg` 按 200 × 200 的初始视口展开。既有对照继续参与严格回归。

`subregion-and-primitiveUnits=objectBoundingBox-1.svg` 和 `-2.svg` 增加显式用户坐标对照。
目标矩形为 `(20, 20, 160, 160)`，默认滤镜范围为 `(4, 4, 192, 192)`。原语省略的
`x`、`y` 取滤镜输入子区域的原点 `(4, 4)`。包围盒长度 `0.5` 和 `50%` 都得出
80 单位的子区域宽高，模糊标准差 `0.01` 映射为 1.6 用户单位。两例继续与固定 PNG
做原始像素、白底合成和 Alpha 样点比较，区域内固定图 Alpha 为 209，显式对照为 255。

嵌套 `<svg>` 的 `x`、`y` 及自身宽高现在复用形状的字体长度环境。字体度量在用到时
求值，同一视口的四个属性共用结果。百分比仍取最近父视口的用户坐标，视口单位使用
文档初始视口。回归用例混用 `em`、`ex`、`rem`、`vh` 和百分比。父字号为 12、根字号为
10 且 `ex` 按无字形度量时的半字号回退，嵌套视口的显式对照为 `(17, 12, 34, 22)`。
像素与命中测试同时核对内层百分比、根 `viewBox` 缩放和裁剪边界。

[视口长度像素与命中测试](../MVG/Tests/SVGRendererTests/SVGTests.swift) ·
[包围盒长度整图对照](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift) ·
[SVG 2 视口单位](https://www.w3.org/TR/SVG2/coords.html#Units) ·
[CSS 字体相对长度](https://www.w3.org/TR/css-values-4/#font-relative-lengths) ·
[滤镜原语子区域](https://www.w3.org/TR/filter-effects-1/#FilterPrimitiveSubRegion)

#### MVG 第一百一十五阶段滤镜模板与子区域对照

滤镜目录中 7 个只有白底和 Alpha 证据的子区域用例增加整图对照。原始 PNG 仍参与
差异判定。每个坐标以原始 `200 × 200` 视口中的用户单位表示。

| 用例 | 显式滤镜范围与裁剪 |
| --- | --- |
| `complex-order-and-xlink-href.svg` | 展平模板链后的滤镜范围为 `(36, 4, 192, 160)`，标准差为 2。未被引用的后续模板不参与求值。 |
| `everything-via-xlink-href.svg`、`some-attributes-via-xlink-href.svg` | 两种模板写法都转换为 `(36, 52, 128, 160)`，标准差为 4。后者本地的模糊原语覆盖模板原语。 |
| `negative-subregion.svg` | `x = −50` 配合默认宽度 192，右界为 142。用 `[4, 142]` 的独立裁剪与滤镜区域求交。 |
| `with-region-and-subregion.svg` | 滤镜起点为 `(49.6, 4)`，滤镜输出用独立矩形 `(49.6, 4, 100, 192)` 裁剪。采样核对右边界两侧的 Alpha。 |
| `with-subregion-1.svg` | 用独立裁剪矩形 `(5, 40, 100, 50)` 对照。500 × 500 输出的右边界位于 `x = 262.5`，边界样点 Alpha 为 128。系统对照在这一列的单通道误差最多为 3，其余像素及 Metal 对照逐字节一致。 |
| `with-subregion-2.svg` | 用户坐标下 `50%` 使用 200 单位视口，独立裁剪矩形为 `(4, 4, 100, 192)`。 |

共享场景记录偏离滤镜区域的原语子区域。普通滤镜链中的 `feGaussianBlur` 按命名或
隐式输入的子区域补齐省略的分量，显式分量仍独立覆盖，标准输入沿用整个滤镜区域。
结果裁剪使用现有合成步骤。合成用例对比显式 `24 × 24` 裁剪，验证连续模糊与跨过
中间偏移的命名引用。修复前边界外的 Alpha 为 102，预期和修复后均为 0。零半径模糊
透传已裁剪的输入时保留原覆盖率，半像素输入边缘的 Alpha 保持为 128。

轴对齐的滤镜表面直接使用对齐到设备网格的整数像素宽高。用户坐标范围仍用于放置
合成结果。`with-region-and-subregion.svg` 的右边界落在设备坐标 x = 374，修复前
系统后端的相邻 Alpha 为 194、66，Metal 为 192、64。去掉对齐后的二次取整后，
两端均为 255、0，并与独立裁剪逐字节一致。

[子区域整图对照](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift) ·
[模糊输入的像素回归](../MVG/Tests/SVGRendererTests/SVGTests.swift) ·
[Filter Effects 1 原语子区域](https://www.w3.org/TR/filter-effects-1/#FilterPrimitiveSubRegion)

#### MVG 第一百一十六阶段非文字像素对照

两个尚无整图对照的非文字用例各增加一份 500 × 500 的预乘 RGBA 对照。无关的外框
由对应后端单独绘制，外框内的主体与透明像素按用例坐标和公式直接计算。
两例均要求整图逐字节相等，固定 PNG 的差异判定也继续执行。

| 用例 | 独立像素对照与固定图差异 |
| --- | --- |
| `feGaussianBlur/huge-stdDeviation.svg` | 200 × 200 视口按 2.5 倍输出。输入矩形覆盖设备像素 `[50, 450)²`，滤镜范围为 `[10, 490)²`，设备标准差为 2500。每轴按当前离散近似的三倍标准差截断，对完整高斯核归一化后计算落入输入矩形的权重，两轴相乘得到 Alpha。滤镜内的预乘 RGBA 量化为 `[0, 1, 0, 1]`。两后端的滤镜内外 Alpha 与数值对照一致，中心均为 1，历史 PNG 的中心为 197。 |
| `fill/rgb-int-int-int.svg` | CSS 的空格分隔 `rgb(0 128 0)` 在 `[50, 450)²` 内输出 `[0, 128, 0, 255]`。左右边界内外及中心的五个 Alpha 样点为 `[0, 255, 255, 255, 0]`。固定 PNG 的五点均为 0，文件哈希与 UB 占位图一致。 |

用未截断的连续高斯积分交叉核对，滤镜内的 Alpha 为 1.027 至 1.037（以 255 为满值），
量化后的 RGBA 与离散核逐字节一致。

[整图数值对照](../MVG/Tests/SVGRendererTests/ResvgPixelReference.swift) ·
[Alpha 与固定图验收](../../Tests/run-resvg.py) ·
[Filter Effects 1 高斯模糊](https://www.w3.org/TR/filter-effects-1/#feGaussianBlurElement) ·
[CSS Color 4 rgb()](https://www.w3.org/TR/css-color-4/#rgb-functions)

#### MVG 第一百一十七阶段日文地区字面的独立整图对照

`text/text/xml-lang=ja.svg` 用同一组六个汉字测试无语言、日文和繁体中文三行文字。
回归按 PostScript 名直接选定字面，逐字核对字形编号、轮廓和绘制原点。整图对照将
轮廓画成 SVG 路径，六个全宽字的横坐标为 22、48、74、100、126、152，三行基线
分别为 48、98、148。十字线和外框也按显式坐标绘制。

| HarfBuzz 字体配置 | 三行字面 | 独立整图对照 | 固定 PNG |
| --- | --- | --- | --- |
| 套件默认 | 均为 `Mplus1p-Regular` | 两端系统和 Metal 均逐字节一致 | 平均通道误差分别为 3.404453 和 3.411123，保留原差异判定 |
| 补充 Apple 地区字面 | `PingFangSC-Regular`、`HiraginoSans-W3`、`PingFangTC-Regular` | 两端平均通道误差最多为 0.000001 | 平均通道误差分别约为 0.750 和 0.744，均通过原阈值 |

套件内 Noto Sans 缺少这六个汉字。日文优先匹配 Mplus，缺少简繁地区字面时，另外
两行也通过通用回退使用 Mplus。用 `hb-shape` 直接核对套件的 Mplus 文件，六个字形
编号为 3405、5975、5442、7063、7954、3338，每字推进 1,000 字体单位。补充字体的
对照从调用方提供的字体文件生成。两种配置都执行原 PNG 比较及独立整图验收。

[字面与独立轮廓测试](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift) ·
[回归用例配置](../../Tests/run-resvg.py)

#### MVG 第一百一十八阶段固定图差异复核与平铺后偏移

从第 117 阶段的 macOS、iPad 模拟器、Core Text 和 HarfBuzz 全量报告中，取任一
双后端超出固定 PNG 阈值的用例并集，共 119 例，其中 92 例为非文字、27 例为文字。
以固定 PNG 的尺寸、套件字体及本地资源，用 resvg 0.51.0 重绘全部用例。每例按主要
证据计入一组，固定 PNG 判定、重绘结果和独立对照分别记录。

| 分类 | 用例数 | 复核依据 |
| --- | ---: | --- |
| 固定 UB 占位图 | 56 | SHA-256 与已确认的占位图相同，实际内容另用几何、轮廓或计算像素验收。 |
| 固定图与现行重绘差异 | 35 | 两端各字体及绘制后端均匹配 resvg 0.51.0 重绘。 |
| 固定图和重绘均有差异，独立对照通过 | 24 | 另以明确坐标、字体度量、透明度或规范语义验收，涵盖滤镜输入与裁剪、画刷回退、新版单位及历史文字定位。 |
| 固定图依赖远程图片 | 2 | 两个外链图片用例按离线资源条件核对外框和透明主体。 |
| HarfBuzz 字体配置 | 2 | 补充 Apple 地区字面后，日文回退匹配固定 PNG。补充同版本 Noto Sans Bold Italic 后，粗斜体的显式字面对照通过，固定图仍记录差异。 |

从 `feTile/complex-transform.svg` 检查平铺与偏移的顺序时，用精简场景复现平铺
后的 `feOffset` 错误吸附到整数像素。以 `dx=0.5`、`dy=-0.5` 平移实色平铺区域，
独立对照为从 `(4.5, 3.5)` 开始的 `16 × 8` 矩形。修复前两个后端的左右边缘
Alpha 为 0 和 255，预期均为 128。共享场景仅为最后一次实际平铺之前的偏移保留
采样对齐标记，之后的偏移按原向量插值。修复后的左右 Alpha 与独立对照相差至多 1，
整图单通道误差也至多为 1。Metal 局部重放用整图裁切验收。

[平铺与偏移回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) ·
[Filter Effects 1 偏移](https://www.w3.org/TR/filter-effects-1/#feOffsetElement) ·
[Filter Effects 1 平铺](https://www.w3.org/TR/filter-effects-1/#feTileElement)

#### MVG 第一百一十九阶段现行重绘复核与变换原点长度

第 118 阶段发现的 42 例来自当时重绘的 119 个固定 PNG 差异。用例的原始 SVG、
固定 PNG、resvg 0.51.0 原样重绘和显式对照分别保留判定。

| 用例组 | 例数 | 复核结果 |
| --- | ---: | --- |
| 有独立对照的重点用例 | 24 | 将等价场景的显式坐标、裁剪、画刷或字体度量转为 SVG，再由 resvg 重绘。两端的 Core Text、HarfBuzz、系统与 Metal 均通过 24 个对照。 |
| 固定 UB 占位图 | 16 | 继续核对占位图哈希与独立对照，涵盖背景与画刷滤镜输入、循环蒙版、渐变与图案回退、变换后的平铺及竖排文字。 |
| 字体配置 | 2 | 补充 Apple 地区字面后日文回退匹配固定图。补充同版 Noto Sans Bold Italic 后，粗斜体与显式字面对照一致，固定图仍有历史位置差异。 |

将原样重绘扩大到 1,679 例后，resvg 为 1,676 例生成同尺寸 PNG。负尺寸、零尺寸和
非 UTF-8 编码各有一例未生成图像。在可比较的 1,676 例中，两平台的逐例判定一致，
任一配置超出阈值的并集为 99 例。除原先的 42 例外，还有 57 例通过固定 PNG 阈值，
但与新版重绘有差异。新增差异中有 42 个滤镜用例，17 例的重绘日志报告未支持
`BackgroundImage` 或 `BackgroundAlpha` 输入。

复核长度单位时，以显式矩形和命中位置复现了 `transform-origin` 的坐标偏差：
`<use>` 内部的原点应按实例继承的字号求值，`vi/vb` 则使用元素书写模式对应的
内联轴和块轴。SVG 场景构建为视口参考框的变换原点复用图形长度求值环境，百分比
按参考框求值，视口单位按文档视口求值。专项测试以两个矩形的显式位置核对整图、命中测试
和 Metal 局部重放。修复前两后端都未命中预期位置，修复后像素与显式位置逐字节一致。

[长度与回退专项测试](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) ·
[CSS 视口相对长度](https://www.w3.org/TR/css-values-4/#viewport-relative-lengths) ·
[CSS 变换原点](https://www.w3.org/TR/css-transforms-1/#transform-origin-property)

#### MVG 第一百二十阶段背景滤镜作用域与重绘对照

复核第 119 阶段全集重绘中新增的 57 例差异。这些用例在固定 PNG 阈值内，至少一个绘制
配置与 resvg 0.51.0 原样重绘有差异。固定 PNG、原样重绘及独立对照分别记录。

| 滤镜用例 | 例数 | 独立对照 |
| --- | ---: | --- |
| `BackgroundImage` 与 `BackgroundAlpha` | 17 | resvg 分别报告 15 例及 2 例输入未支持。以按坐标平移的已绘制图形或黑色 Alpha 轮廓替代背景输入，保留祖先裁剪、透明度、变换及后续模糊。 |
| 漫反射与镜面反射 | 20 | 沿用 16 例显式法线尺度、2 例用户空间灯位和 2 例指数边界对照。 |
| `feImage` 循环引用 | 3 | 显式绘制循环恢复后保留的边框与轮廓，核对透明区域。 |
| `feMorphology` 单轴腐蚀 | 1 | `radius="10 0"` 沿 X 轴取样，Y 轴保持原范围。用两个径向边区和中央线性渐变构造预期结果，系统与 Metal 的整图平均通道误差分别为 0.115467 和 0.033774。 |
| `feTurbulence` 负八度数 | 1 | `numOctaves="-1"` 的对照仅绘制外框，内部透明。 |

新回归用两个显式平移矩形定位背景读取错误。CSS `enable-background: NeW 8 4 8 12`
应建立受限背景，普通 `rect` 上的 `enable-background="new"` 应继续读取父容器背景。
共享场景按元素是否适用该属性选择作用域，并以 ASCII 大小写无关的关键字判定开启背景。
滤镜与开启背景的容器在同一元素时，初始背景为空。修复前两个后端的样点均为透明。
修复后两点的预乘 RGBA 分别为 `[0,255,0,255]` 和 `[0,0,0,128]`，整图与显式绘制
逐字节匹配，Metal 局部重放也通过。

其余 15 例中，7 例有 `circle()`、百分比 Alpha、带 ICC 备用色的渐变、`ch/rem/Q`
或 `@import` 的解析诊断。以显式几何、颜色、尺寸和内联样式对照，从百分比求出的分数像素
图案也以显式平铺对照。8 例的系统与 Metal 均匹配对照，其中图案的平均通道误差分别为
1.625665 和 0.652523。两个 `with-filter.svg` 文字用例从源文件单独移除 `textPath`
或 `tspan` 的滤镜后，resvg 重新绘制与原样重绘的 RGBA 逐字节一致。另 5 例为旧式
竖排列定位，500 × 500 下新重绘的黑色字形边界左移 15–19 像素，纵向范围一致，
保持既有的旧式列基线。这 7 个文字用例保留固定 PNG 和诊断记录。

macOS 和 iPad 模拟器的 Core Text、HarfBuzz 各配置均通过 42 个滤镜及 8 个其他
独立整图对照。57 例的原样重绘结果与第 119 阶段逐例一致。固定 PNG 回归见 MVG 设计。

[背景作用域回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) ·
[SVG 1.1 背景输入](https://www.w3.org/TR/SVG11/filters.html#AccessingBackgroundImage) ·
[CSS 值与单位](https://www.w3.org/TR/css-values-4/)

#### MVG 第一百二十一阶段内联文字滤镜与旧式竖排对照

复核第 120 阶段的 7 个文字重绘差异。固定 PNG、resvg 0.51.0 原样重绘和独立对照各自
保留判定。独立对照纳入套件默认字体配置的严格用例。

| 用例 | 独立构造 |
| --- | --- |
| `textPath/with-filter.svg`、`tspan/with-filter.svg` | 用外层图形组承载 `stdDeviation="4"` 的模糊。路径用例的两行分为独立文字对象，仅第二行进入滤镜组。普通文字保留原坐标和字形。resvg 的原样重绘与去掉内联滤镜的重绘逐字节一致。将滤镜移到外层后可见模糊。 |
| `writing-mode/inheritance.svg`、`tb.svg`、`tb-rl.svg` | 将无竖排属性的横向文字旋转 90°，平移到 `(120 − xHeight / 2, 30)`。继承值及两个旧式别名共用一套坐标。 |
| `writing-mode/tb-with-alignment.svg` | 64 号 Noto Sans 的 `Text` 字串自然推进量为 `1.920 × 64`，显式以 `y = 100 − 1.920 × 64 / 2` 起排。 |
| `writing-mode/tb-with-dx-on-second-tspan.svg` | 48 号文字的两列均从 `y = 30` 起排，列位分别为 `125 − xHeight / 2` 和 `75 − xHeight / 2`，用两段独立横向文字验证 `dx=-50`。 |

HarfBuzz 对照使用 Noto Sans 每千单位 536 的 x 高度，Core Text 对照读取同字面的原生 x 高度。
5 个竖排用例均与显式坐标逐字节一致，保留已有的旧式列基线。resvg 重绘的黑色字形边界在
500 × 500 图上左移 15–19 像素。该比较记录两套参考的列位置差异。

新增的合成回归将 `tspan` 和 `textPath` 各拆成多个子 `tspan`。修复前，两个后端都会遗漏
外层内联滤镜。场景构建现在以声明滤镜的元素为合成范围，汇总子片段的字形单元包围盒，
按祖先层级嵌套合成并在退出元素时执行一次滤镜。隐藏字形仍参与对象包围盒计算。
双后端以显式偏移图形组验证相关片段进入滤镜、后续兄弟文字不受影响，并检查 Metal 局部重放。

[文字滤镜回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) ·
[7 例固定套件对照](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift) ·
[SVG 2 文字绘制](https://www.w3.org/TR/SVG2/text.html#TextElement) ·
[CSS Writing Modes 旧式值](https://www.w3.org/TR/css-writing-modes-3/)

#### MVG 第一百二十二阶段占位图、字体配置与画刷模糊

对第 119 阶段未生成显式重绘的 18 个用例补齐 resvg 0.51.0 对照。16 张固定 PNG 的
SHA-256 均为 `131f32bfb5bcdb78b9e97021ee94fa0f6c5cb4564254a15bc02add2cedb168e2`，
与套件 UB 占位图一致。固定 PNG、原样重绘及显式重绘分别记录判定。

| 用例 | 例数 | 显式对照及诊断 |
| --- | ---: | --- |
| `FillPaint` / `StrokePaint` 模糊 | 6 | resvg 原样重绘报告不支持这两类输入。两个实色用例直接填满滤镜域。渐变和图案对照用 `SourceGraphic` 将普通画刷铺到输出域之外，再模糊并裁切。渐变起止仍锚定原圆形的 `(40, 160)` 横向范围。 |
| `feTile/complex-transform.svg` | 1 | 将偏移后的矩形 `[36, 38] × [33, 38]` 按 10 单位显式平铺，与 `(31, 22.5, 108, 90)` 的输出区域求交，再应用原变换。 |
| `mask/recursive-on-child.svg` | 1 | 每个入口使用无环叶子展开两层相同亮度蒙版，保持原矩形与外框。 |
| 无效变换、负半径、重合渐变圆 | 6 | 透明填色与显式外框对照。图案变换不可逆的用例保留原有描边。 |
| `icc-color.svg` | 1 | 以显式 sRGB 红色验证未声明 ICC 配置时的备用色。 |
| `rtl-with-vertical-writing-mode.svg` | 1 | 用 Noto Sans 轮廓和显式 90° 旋转验收。列原点为 `100 − 64 × 0.536 / 2`，首字从 `150 − 64 × 1.920` 开始。 |
| `text/font/simple-case.svg` | 1 | 固定套件未提供匹配的粗斜体字面。加载同版 Noto Sans Bold Italic 后，用该字面的显式字形轮廓重绘。原固定图保留位置差异。 |
| `text/text/xml-lang=ja.svg` | 1 | 分别用苹方简体、Hiragino W3 和苹方繁体的显式轮廓重绘，补充地区字面后通过原固定图判定。默认字体配置另用 Mplus 1p 轮廓复核。 |

确认的实际问题是直接读取画刷的独立 `feGaussianBlur` 在执行模糊前截断了画刷。
无限实色输入理论上不受高斯模糊影响。共享场景为这类模糊扩大取样表面以覆盖高斯核，
按扩大后的尺寸计入离屏预算，随后裁切到逻辑滤镜域与原语子区域的交集。
系统和 Metal 回归用两块纯色矩形核对整个输出，覆盖不等轴 `FillPaint` 和带显式原语区域的
`StrokePaint`。实色样点的 Alpha 从 87 恢复到 255，裁切边界外仍为透明。渐变和图案的
严格回归使用留有独立余量的普通绘制，验证模糊输入与裁切的顺序。

[滤镜画刷输入与无限域](https://www.w3.org/TR/filter-effects-1/#element-attrdef-filter-primitive-in) ·
[高斯模糊](https://www.w3.org/TR/filter-effects-1/#feGaussianBlurElement) ·
[画刷模糊回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百二十三阶段多原语画刷模糊与命名结果

多原语滤镜中，直接读取 `FillPaint` 或 `StrokePaint` 的非零高斯模糊在独立离屏组中取样。
采样面由有效原语子区域与高斯核的支持范围求出，画刷坐标仍按被滤镜元素的坐标空间解析。
扩展面内完成模糊，再把结果合成到父滤镜面并应用原语输出裁切。`SourceGraphic`、其他
标准输入与后续原语在原滤镜域内执行。单原语滤镜继续使用第 122 阶段的采样面。

命名表登记裁切后的结果。后续引用共用该结果表面并沿用对应的逻辑子区域，默认区域由其输入
的子区域求并集。移位后的命名结果在自己的有效子区域内裁切。单个滤镜可以为多个画刷模糊
分别申请不同大小的采样面，采样面和滤镜输出都计入离屏预算。零尺寸的原语输出透明像素。

| 对照 | 覆盖内容 |
| --- | --- |
| 实色矩形与显式源图裁切 | 两次 `FillPaint`、一次 `StrokePaint`、原图复用、`feFlood`、命名输入移位及 `feMerge`。复现时蓝色角点 Alpha 为 138，修复后为 255，移位溢出位置的 Alpha 由 255 降到 0。两后端整图逐字节匹配。 |
| 独立模糊并裁切的渐变与图案 | 在用户空间显式定位画刷，用两条普通模糊分别绘制左右半区。原用例使用 `primitiveUnits="objectBoundingBox"`、不同的 X/Y 半径及线性 RGB 与 sRGB 插值。整图单通道最大误差至多 1。 |
| 精确离屏预算 | `300 × 200` 父滤镜只为 `8 × 10` 原语扩展出 `132 × 134` 的采样面。命名引用复用已裁切的结果。正好达到预算能绘制，少一个字节时拒绝构建。 |

[滤镜原语子区域](https://www.w3.org/TR/filter-effects-1/#filter-primitive-subregion) ·
[多原语双后端对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) ·
[采样面与预算回归](Tests/SVGTests/EffectTests.swift)

#### MVG 第一百二十四阶段非等比采样与分数像素边界

隔离画刷模糊在扩展面上取样，写入父滤镜面时由该原语的显式输出裁切记录边缘覆盖率。
共享场景记录已裁切的结果槽位。若 `feMerge` 的输入均已裁切，且有效合并区域覆盖它们在
滤镜域内的并集，合并可直接复用这些边缘像素。更窄的显式合并区域仍会裁切输出。
最终结果已经受滤镜域约束时，系统合成直接使用它的覆盖率。Metal 混合以设备像素对齐的
包围盒隔离绘制，滤镜输出保留自身的边缘覆盖率。

| 对照 | 覆盖内容 |
| --- | --- |
| 实色矩形的像素面积 | `1.5 × 0.75` 缩放、分数像素平移、水平镜像、两个命名结果与显式合并区域。边缘像素的预期 Alpha 为 64，旧路径重复裁切后为 4。两个后端的 `color-dodge` 合成路径也曾再次裁切，将同一像素的 Alpha 降为 16。 |
| 独立的离散高斯卷积 | `1.75 × 0.5` 缩放使用户空间的 `2 4` 半径成为设备空间的 `3.5 2`。分别沿两轴计算不重叠条纹的期望像素，并乘以分数像素子区域的面积。 |

两个后端与独立整图对照的单通道误差至多为 1。四个场景各以三个跨滤镜边界或子区域
边界的局部矩形重放，Metal 局部像素与整图对应区域逐字节一致。

Quartz 的位图图案路径另有采样差异。在 macOS 上，将同一条纹改为两层不透明矩形叠绘时，
普通源图模糊与多原语画刷模糊在同一内部样点都得到 Alpha 251，理想不透明条纹为 255。
无滤镜的图案在该处仍为不透明。独立卷积回归使用相邻矩形，以单独测量模糊核和裁切覆盖率。
[叠绘图案修复](#mvg-第一百二十五阶段叠绘图案与高斯模糊)

[分数像素与采样对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百二十五阶段叠绘图案与高斯模糊

叠绘图案先把有重叠的图元合成到同一个位图图块。诊断中的 `14 × 8` 图块 Alpha 为 255。
普通高斯模糊和多原语画刷模糊都将分数像素滤镜域对齐到设备像素，再把对齐后的矩形换算
回用户坐标。往返误差使本应为整数的平铺起点或步长产生微小小数。Quartz 原生平铺在某些
图块接缝漏画像素，后续卷积把透明像素带入不透明区域。

对于轴对齐、起点接近整数像素且含舍入误差的网格，系统后端复用有界的逐块位图绘制。
每块位置由图块索引和原始步长计算，保留图块内部的叠绘及图案相位。精确像素对齐的图案
继续用 Quartz 原生平铺。真正的分数像素平铺与稠密图案的预算处理沿用现有规则。

独立对照以不透明蓝色基底和绿色覆盖层形成周期为 8 个设备像素的条纹。普通源图模糊与
多原语画刷模糊都用离散高斯卷积和显式矩形覆盖率核对整图。复现位置的内部 Alpha 从 251
恢复到 255。Metal 对各场景的两个局部区域逐字节核对整图裁切。
[叠绘图案像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百二十六阶段分数像素图案与稠密平铺

轴对齐的位图图案在非整数相位或周期下，按设备像素中心对图块做周期采样。横纵轴分别
保存两个相邻纹素及其插值权重，跨接缝时从图块另一边取样。插值使用预乘 RGBA，镜像保留
有符号的步长。输出位图按裁剪范围和设备像素网格绘制，原图形裁剪仍由 Quartz 执行一次。

逐块抗锯齿会在分数周期的图块交界处独立计算覆盖率，叠绘后仍可能留下透明缝。周期采样
按可见像素数处理稠密图案，避免原生平铺把非整数周期取整。输入位图、采样表及输出位图
均计入离屏预算。预算不足时沿用原有绘制路径。接近整数的浮点舍入误差继续使用第 125
阶段的有界逐块绘制。

独立对照覆盖分数像素平移、双轴镜像、非整数周期、半透明底色，以及超过 12 万个图块的
稠密镜像。诊断中的分数周期和镜像最低 Alpha 分别为 177 和 178，修复后均为 255。
稠密用例恢复了 5 个设备像素的重复周期。另以对齐的镜像图案验证系统与 Metal 的颜色、
Alpha 和局部重放。
[图案像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

Mac 专项检查中，Metal 逐图块矢量重放在这些分数像素图案上仍会出现透明接缝，稠密
镜像达到录制的图块预算上限。两端的 Metal 回归使用对齐镜像的独立对照及 resvg 全量集。
[Metal 图案修复](#mvg-第一百二十七阶段-metal-周期图案)

#### MVG 第一百二十七阶段 Metal 周期图案

MVG 将原先逐图块展开的图案录制为目标路径、填充规则、图案变换和一个图块显示列表。
重放时按设备缩放为图块选择整数纹理尺寸，在独立表面合成图块内容，再用周期纹理填充
目标路径。图块表面在同一重放中按显示列表和像素尺寸复用。原有的直接矩形图案绘制继续
适用。

局部重放以 Double 将图案相位归约到一个周期内，使用原始变换的有符号步长。Metal
在图块接缝两侧读取相邻纹素，以固定精度对预乘 RGBA 做线性插值。目标路径覆盖率在
填充时应用一次。分数平移、镜像、半透明叠绘和分数周期均与独立像素对照核验。

稠密图案的录制预算按单个图块及其嵌套内容计费。大约 12.9 万块的稠密镜像和约
41 万块的微型平铺均只录制一条图案填充命令。GPU 图块尺寸和整页工作资源仍按既有
MVG 预算检查。单个图块超过可分配纹理尺寸时，Metal 按可见范围做有界矢量重放。
宽度为 20,000 的图块用整图和局部像素对照验证了这条路径。
[Metal 图案像素与预算回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百二十八阶段仿射图案与超大图块裁剪

Metal 的周期采样继续使用设备像素中心和图块逆变换。独立对照按源纹素在图块中的面积
计算预乘颜色，再跨接缝插值。用例覆盖旋转、插值临界点、斜切、非等比缩放，以及带奇数纹素
宽度的斜切镜像。每个场景分别核对整图和两个位于不同原点的局部区域。

超大图块的矢量回退把设备可见矩形逆变换成图案空间的平行四边形，按图块行求相交条带，再
用条带的横向范围选取图块。强斜切测试的旧逆变换包围盒约含 16 万个候选图块，条带裁剪后
计费 1,602 条绘制命令。预算按图块的传递录制成本扣减，包含嵌套图案。超出预算时在提交
GPU 工作前拒绝请求。

验证覆盖恰好满足矢量命令预算、少一条命令、嵌套图案计费及不足的 GPU 预算。旋转并非等比
缩放的超大图块在系统与 Metal 后端都有独立像素对照，Metal 局部重放同时与整图裁切核对。
[仿射采样和超大图块回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百二十九阶段嵌套图案与裁剪预算

超大图块的矢量回退将当前输出范围与裁剪栈、图案目标和父图块边界求交，再枚举相交条带。
裁剪包围盒向外取整至设备像素，以保留分数位置的边缘覆盖。偶奇孔洞和多个裁剪图元的
并集仍由实际的路径与离屏裁剪计算；包围盒只用于保守筛选图块。

同一 Metal 绘制请求的输出分片、周期图块、离屏裁剪与滤镜输入共享超大图块回退的命令
预算。离屏滤镜按自身输入范围采样。超过预算时在提交 GPU 工作前拒绝请求。

独立像素对照由两层图案的条纹周期、裁剪并集和偶奇孔洞计算预乘 RGBA，核对半透明整图
和三块局部区域。预算测试覆盖嵌套裁剪栈、裁剪恢复、局部请求和离屏裁剪与直接绘制的
累计计费，验证预算刚好够用时能重放，少一条命令时会拒绝。
[嵌套图案像素与预算回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十阶段蒙版与滤镜的离屏采样

Metal 先用当前输出范围、裁剪栈和父图块边界判断离屏图层是否可见，再为可见图层
构建离屏输入并计费。

轴对齐且无滤镜的蒙版逐纹素合成。内容、蒙版和裁剪输入共用原像素网格中的局部区域，
四周为双线性采样各保留至多一个纹素。色彩与 Alpha 合成沿用原有蒙版模式。含滤镜的
图层、命名滤镜输入及旋转或斜切蒙版按各自的完整范围取样。所有离屏重放共同使用当前
绘制请求的超大图块预算。

独立像素用条纹周期计算 Alpha 和亮度蒙版的预乘颜色，再用离散高斯权重和显式偏移核对
滤镜结果。20,000 像素宽的蒙版在 22 × 9 局部请求中只需 24 × 11 的离屏表面。
引用内置 `FillPaint` 的滤镜将 8 行输出的采样范围扩展至 18 行。整图和两行高的局部
请求都按 40 条命令计费，39 条时拒绝。被两层互不相交的裁剪完全遮住的同类滤镜消耗
零张离屏表面和零条回退命令。
[蒙版、滤镜与预算回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十一阶段仿射蒙版的局部离屏采样

旋转和斜切的无滤镜蒙版沿用原有的图层空间、采样密度和纹素原点。Metal 将设备可见矩形
的四个角逆变换到该纹素网格，以保守包围盒选取局部区域，向外取整并保留一圈插值邻域。
内容、蒙版与裁剪输入在同一网格重放，再以裁切区域的变换合成到输出。带滤镜的图层按
完整范围取样。所有离屏输入共用本次绘制请求的超大图块回退预算。

独立像素对照按条纹周期计算原纹素的预乘颜色和亮度权重，再分别以 Quartz 原生插值和
Metal 像素中心的线性插值生成参考图。测试覆盖直角旋转、斜向旋转和斜切。20,000
像素宽的蒙版在 14 × 13 的局部请求中分别分配 16 × 17、21 × 22 和 27 × 19 的离屏
表面，消耗 16、21 和 14 条回退命令。预算各少一条时拒绝。
[仿射蒙版像素与预算回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十二阶段仿射蒙版叠加滤镜的扩展采样

旋转或斜切的蒙版可以局部重放具有有限采样范围的滤镜链。Metal 先把设备可见范围逆映射到
原纹素网格，再加入输出插值和各空间原语的采样边界。直接高斯核按实际半径扩展，偏移按
纹素位移扩展。对同一条滤镜链累计各阶段所需边界，以覆盖命名结果和中间表面的采样。

内容、蒙版与 `FillPaint` 等滤镜输入在扩展后的网格重放，并共用请求级超大图块预算。
原语子区域随局部表面原点平移。整面选择累计盒式高斯近似、需要整图坐标或采用未纳入
局部采样规则的原语时，仍使用完整采样范围。

像素对照从条纹周期计算预乘颜色，按离散高斯权重和偏移生成独立的滤镜结果。系统后端用
Quartz 插值，Metal 按输出像素中心计算插值。20,000 像素宽的图层在 14 × 13 的局部
请求中，旋转和斜切的 `FillPaint` 模糊分别使用 21 × 28、27 × 25 的离屏表面，累计
35、31 条回退命令。高斯模糊接偏移使用 21 × 36、27 × 35 的表面，累计 30、23 条
命令。四种情况在预算各少一条时拒绝。
[滤镜和蒙版像素与预算回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十三阶段仿射蒙版的大半径高斯采样

累计盒式高斯核根据未裁切的纹素尺寸选择分带、半径和权重，局部派发按实际扩展后的表面
检查工作量。从每道滤镜的采样半径累加局部边界，保留输出插值的一圈纹素，再与原表面
相交。前缀和只读取交集内的纹素，原图层边界外仍按透明输入处理。核的归一化按原高斯
支持范围计算，局部重放与整图使用相同的盒式参数。

测试覆盖因整面计算量而选用盒式近似的模糊，以及半径触及图层边界的模糊。独立像素
对照按每个偏移所在分带的中点计算系数，并在图层边界外补透明。旋转和斜切下检查局部
纹素尺寸、两种派发的盒式参数、共享图块预算和预算少一条命令时的拒绝行为。

19,600 像素宽的图层在 14 × 13 的局部请求中，标准差为 18 时分别使用 21 × 110 和
27 × 138 的旋转、斜切离屏表面，两者均计 78 条回退命令。标准差为 320 时分别使用
21 × 128 和 27 × 160 的表面，均计 87 条命令。12 处局部对照中，7 处逐字节一致，
其余 5 处仅在 8 位通道的半级舍入点相差 1。
[盒式高斯的独立像素与预算回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十四阶段仿射盒式高斯的像素舍入

前一阶段的五处 1 LSB 差异出现在 Metal 将已滤波并应用蒙版的离屏图层合成到输出时。
局部重放改变了仿射变换的平移基准，浮点计算在 8 位通道的半级舍入点两侧落入不同的
结果。盒式参数、采样边界和共享预算沿用原纹素网格上的计算。

Metal 对使用累计盒式高斯的 8 位仿射蒙版图层，在边界钳制及现有的放大权重计算后，
将两个插值权重量化到 1/256。局部重放与整图使用同一规则。宽色域浮点输出继续按浮点
权重采样。

独立对照先计算盒式核的各分带系数和蒙版纹素，再分别使用 Quartz 插值和 Metal 的
固定步长插值。定向测试要求旋转与斜切的全部局部区域与整图裁切逐字节一致，继续核查
盒式参数、离屏尺寸和预算边界。
[舍入与独立像素回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十五阶段宽色域浮点仿射盒式高斯

在旋转和斜切的白色亮度蒙版下，扩展线性 sRGB 与 Display P3 均使用 RGBA16Float
输出。局部重放改变离屏坐标原点与累计盒式高斯的前缀扫描起点。仿射插值会因此产生
亚纹素权重差异，前缀和相减也会丢失低位。后者在转换到 Display P3 时可使接近零的
通道跨过半精度舍入边界。Metal 用 1/4096 的双线性插值权重和补偿前缀累加处理这两个
误差来源。每个盒式扫描轴的残差表面与原有滤镜表面共用内存预算。

独立像素对照使用 Display P3 原色的条纹输入，以双精度按分带中点计算盒式核系数，
将图层外的纹素视为透明，然后应用白色蒙版的 Alpha 覆盖、逆变换和双线性插值。对 Display P3
输出还独立计算色彩矩阵、传递函数和预乘。两种模糊范围、两种仿射变换及两种色彩空间
形成 8 个整图和 24 个局部区域。测试分别核对半精度通道逐位一致性、独立像素误差
及扩展线性 sRGB 对负分量的保留。
[浮点输出与局部重放回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十六阶段宽色域双轴盒式高斯

独立对照用四块 Display P3 色块和两档 Alpha 蒙版，覆盖色块间的混色、透明边缘和
半透明覆盖。参考以双精度分别计算横向和纵向的分带权重，再用两轴覆盖率的乘积求每块
色块对像素的贡献。对蒙版后的纹素独立计算双线性重采样和 Display P3 转换。测试覆盖
旋转、斜切、扩展线性 sRGB 和 Display P3，共 4 张整图和 12 处局部区域。

渲染计划检查两轴都使用累计盒式核，整图和局部的盒式参数一致。横向求和完成后，纵向
扫描覆写同一个残差表面。两种变换均使用 Metal 纹理分配估算验证预算边界，在计算预算
下完成渲染，并在少 1 字节时于分配前拒绝。
[双轴盒式高斯浮点回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十七阶段宽色域双轴混合高斯

沿用 Display P3 色块与 Alpha 蒙版，分别覆盖横向直接卷积和纵向直接卷积。独立参考
以双精度生成每个直接卷积轴的量化高斯权重和盒式轴的分带权重，再将各轴对矩形色块
的覆盖率相乘。旋转和斜切各以两种色彩空间对照，共 8 张整图和 24 处局部区域。
对大于 1 的扩展线性通道按相应的 Float16 间距增加独立像素容差。局部重放仍按通道
位模式与整图裁切比较。

测试检查每种轴顺序的直接卷积、补偿前缀扫描和盒式求和，以及整图和局部的核参数。
直接卷积的输出与盒式残差使用各自的表面。旋转和斜切的两种轴顺序均以估算预算和
少 1 字节的实际提交验证表面计费。
[宽色域混合卷积回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十八阶段混合高斯中间表面复用

在先直接卷积、后补偿盒式滤波的宽色域路径上，测试验证前缀扫描读取直接卷积的中间
表面，盒式求和覆写该表面。前缀与残差分别保存在独立表面，两个输入均与盒式求和的
目标分离。测试同时检查复用后该用例的六张离屏表面和少 1 字节时的预算拒绝。

旋转和斜切沿用双轴独立权重与两种色彩空间的像素参考，逐位比较局部重放与整图裁切。
[表面复用与像素回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百三十九阶段混合高斯残差表面复用

先补偿盒式滤波、后直接卷积的回归用例检查卷积以盒式结果为源、以上一轴的残差为目标。
目标与卷积输入及前缀表面各自独立。该混合滤镜使用六张离屏表面，并在旋转和斜切下
分别验证实际提交的精确预算及少 1 字节的拒绝边界。

沿用双轴独立卷积权重、扩展线性 sRGB 和 Display P3 像素参考，逐位比较局部重放和
整图裁切。两种轴顺序均参与回归。
[混合高斯预算和像素回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十阶段双轴盒式滤波前缀表面复用

双轴补偿盒式滤波用例核查两次扫描写入同一张 RGBA32Float 前缀表面，第二轴的输入为
独立的第一轴求和结果，前缀与残差各占一张纹理。旋转和斜切用例均检查七张离屏表面、
精确预算及少 1 字节的拒绝边界。独立像素对照覆盖扩展线性 sRGB 和 Display P3，
逐位比较局部重放和整图裁切。普通盒式扫描也检查共享前缀，并以独立高斯覆盖率及
整图裁切核查普通输出。
[前缀复用与预算回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十一阶段闭合路径填充与图片最近邻采样

`M-L-Z-L-L.svg` 在闭合命令之后继续绘制时，下一子路径应从前一子路径的起点开始。
Quartz 路径适配显式插入该起点，保留原闭合命令。回归用相对线段复现问题，以显式
起点和绝对坐标对照填充，并检查两个内部 Alpha 样点。
[SVG 2 闭合命令](https://www.w3.org/TR/SVG2/paths.html#PathDataClosePathCommand)

图片测试以九个已知的 RGBA 纹素计算参考图。目标像素中心分别以原尺寸、整数倍和
非整数倍映射到该网格。原非整数用例的三个边界 Alpha 为 192、255、0，按最近邻
采样应为 255、64、32。普通 `image` 和滤镜 `feImage` 均检查 Alpha 样点、整图 RGBA
以及 Metal 局部重放与整图裁切的一致性。
[几何和 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十二阶段 SVG 图片采样模式的样式继承

`image-rendering` 表现属性、样式表和内联声明参与同一层叠。普通图片读取场景中的
计算样式，`feImage` 沿滤镜定义的祖先继承。计算值为 `optimizeSpeed` 的位图使用
最近邻。自动模式及其他绘制提示沿用默认插值。节点缓存区分采样模式，同一个图片
节点可分别由采用最近邻和默认插值的 `use` 实例引用。

独立对照按目标像素中心读取已知 RGBA 纹素。修复前，声明在内联 CSS 或祖先上的
`optimizeSpeed` 产生相同的错误插值。两个 Alpha 样点在系统后端为 224 和 48，
在 Metal 后端为 226 和 51，独立参考为 255 和 96。修复后，两类图像的三种声明方式
均与独立参考逐字节一致。专项回归还覆盖无效声明、优先级及 `use` 中的 `initial`。
[像素和样式回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) ·
[SVG 图片绘制提示](https://www.w3.org/TR/SVG11/painting.html#ImageRenderingProperty)

#### MVG 第一百四十三阶段 SVG crisp-edges 位图采样

以既有 `optimizeSpeed` 图片用例的采样规则为基线，核查等价的 `crisp-edges`。
两种关键字共用最近邻资源和采样路径，继续按计算样式处理表现属性、内联声明和祖先继承。
[CSS Images 3 图片缩放](https://www.w3.org/TR/css-images-3/#the-image-rendering)

用带透明度的合成位图，根据目标像素中心直接计算非整数放大和水平镜像的参考 RGBA。
普通图片和 `feImage` 各覆盖表现属性、内联声明、继承和镜像。修复前系统后端的两个
边界 Alpha 为 224 和 48，Metal 为 226 和 51，参考值为 255 和 96。专项测试同时
检查整图 RGBA、Alpha、Metal 局部重放，以及同一图片在不同采样模式下的 `use` 实例。
[纹素与实例对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

resvg 0.51.0 原样重绘与六个 CSS 声明及镜像对照的预乘 RGBA 一致。两个表现属性用例
各有 478 个像素与独立参考不同，预乘 RGBA 与省略表现属性的重绘逐字节一致。SVG 2 将
`image-rendering` 列为表现属性，因此两端按同一采样规则验收这两例。
[SVG 2 表现属性](https://www.w3.org/TR/SVG2/styling.html#PresentationAttributes)

#### MVG 第一百四十四阶段 feImage 分数像素子区域裁剪

先用声明的原语区域布置位图或同文档片段，再按原语子区域与滤镜域的交集栅格化。
同文档片段直接使用输入裁剪。已经落在交集内的图片沿用放置框或 `slice` 轮廓的覆盖率。
当滤镜末尾直接输出该图像，或通过命名结果、零偏移原样传递时，合成不再裁同一边缘。
[Filter Effects 1 原语子区域](https://www.w3.org/TR/filter-effects-1/#FilterPrimitiveSubRegion)

以 `(8.5, 8.5)` 为起点的实色矩形，其角像素和半像素边缘的参考 Alpha 分别为 64 和 128。
修复前同文档片段的样点为系统后端 1、15，Metal 1、16。位图为系统后端 16、63，
Metal 16、64。修复后 Metal 为 64、128，系统后端为 63、127。回归覆盖首个图像输入、
后续图像输入、内缩原语区域与命名结果复用，并以整图裁切验收 Metal 局部重放。
resvg 0.51.0 在五组探针中把分数裁剪边缘重绘为全透明或全不透明，边界以独立覆盖率验收。
[分数像素覆盖率回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十五阶段 feComposite 分数像素输出覆盖率

`feComposite` 显式裁剪后的覆盖率已经写入原语结果。终点输出直接采用该结果时，合成
阶段沿用这次覆盖率。命名结果、零偏移和零半径模糊保留原覆盖率。省略子区域时，
若合成未应用裁剪，滤镜区域仍在输出时裁剪一次。
[Filter Effects 1 原语子区域](https://www.w3.org/TR/filter-effects-1/#FilterPrimitiveSubRegion)

独立参考用 `arithmetic` 的常数项 `k4` 生成白色带 Alpha 像素，并按矩形与像素的
交集面积计算预乘 RGBA。显式半像素边缘的角像素和边缘 Alpha 从 16、64 恢复到
64、128。内缩子区域验证半透明常量，回归另检查省略子区域、命名结果、
零半径模糊和 Metal 局部重放。resvg 0.51.0 在这组探针上以整数像素表示子区域的边界，
分数边界沿用独立面积参考。
[合成公式](https://www.w3.org/TR/filter-effects-1/#feCompositeElement) ·
[覆盖率回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十六阶段 feFlood 分数像素输出覆盖率

`feFlood` 以原语子区域与滤镜区域的交集生成颜色和 Alpha。作为首个原语时，由替换源
矩形的轮廓写入覆盖率，跳过输入表面的重复裁剪。出现在后续步骤时，填色步骤直接写入
覆盖率。两种结果都标记为已裁剪，命名引用和零半径模糊沿用该标记。非零滤镜操作仍按
各自的子区域处理。

仅有 `feFlood` 或可折叠的偏移链时，场景保留滤镜组的区域，两端可直接绘制已裁剪的
矩形。元素需要不透明度、混合、裁剪路径或蒙版时，合成阶段沿用填色覆盖率。

独立对照用矩形与像素的交集面积乘以填色和元素不透明度，计算整图预乘 RGBA。修复前，
首个 `feFlood` 的半像素边缘 Alpha 在系统后端为 31，在 Metal 为 64，独立参考为 128。
回归覆盖显式和默认子区域、偏移、后续填色、命名结果、零半径模糊、元素不透明度，
以及 Metal 局部重放与整图裁切。
[覆盖率回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十七阶段滤镜原语输出裁剪

第 146 阶段的 119 个固定参考图差异中有 47 个滤镜用例。`with-region-and-subregion.svg`
及 `with-subregion-1.svg`、`with-subregion-2.svg` 均通过现有显式裁剪对照，也符合
resvg 0.51.0 重绘的比较阈值。沿这条子区域路径构造的新对照，让滤镜域与输出子区域
共用半像素边界，复现了最终合成重复应用该边缘覆盖率的问题。

高斯模糊和共用原语裁剪逻辑在生成裁剪步骤时标记对应结果。经命名引用、零偏移或零半径
模糊到达终点时，合成沿用该覆盖率。若后续原语重新生成像素，终点重新按自身输出决定
是否需要裁剪。

独立对照由不透明常量原语生成输入，模糊沿垂直方向采样，裁剪位于完整核支持范围内。
最终预乘 RGBA 由目标矩形与像素的交集面积决定。修复前两个后端在半像素边缘的 Alpha
均为 64，参考为 128。六组测试包括单轴模糊、显式零模糊裁剪、偏移、颜色矩阵、命名
结果透传和重新生成覆盖率，并核对 Metal 局部重放与整图裁切。
[独立像素回归](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十八阶段 feMerge 输出裁剪

第 147 阶段的两种字体配置合计有 119 个固定 PNG 差异和 98 个新版重绘差异。复核滤镜
合成时，resvg 的三个 `feMerge` 用例均通过，覆盖线性 RGB、sRGB 和仿射变换。新增
共享半像素边界的显式子区域对照，验证合并原语本身的覆盖率。

`feMerge` 将裁剪写到最后一个合成步骤，最终合成沿用该覆盖率。
命名引用、零偏移和零半径模糊继续透传。没有子区域裁剪的多分支结果仍按滤镜域裁剪，
空合并保持透明。

独立参考先按源上合成公式计算各分支的 Alpha，再乘以子区域和像素的交集面积。临近
滤镜边界的样点中，单分支、双分支和经命名透传的三分支在修复前均少了一半覆盖率，
Alpha 分别为 32、40 和 52，独立参考为 64、80 和 104。对照另覆盖隐式合并区域、
空合并、后续原语重新生成覆盖率，以及 Metal 局部重放和整图裁切的一致性。
[独立 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百四十九阶段 feConvolveMatrix 输出裁剪

第 148 阶段的 25 个卷积用例中，有 15 个固定 PNG 差异。已有独立对照核查了无效参数
回退、偏置和边缘采样。25 个用例在 resvg 0.51.0 重绘对照中均符合阈值。
例如 `edgeMode=none.svg` 在 `(126,126)` 的系统与 Metal Alpha 均为 220，与新版重绘
一致，固定图为 80。

卷积计算已经写入显式子区域的像素覆盖率。带子区域的恒等卷积回退也在同一步骤写入覆盖率。
最终合成复用这些结果，命名引用和零半径模糊传递结果时沿用覆盖率。隐式区域的卷积仍在
输出时按滤镜域裁剪，后续生成新覆盖率的原语按自身输出处理。

独立对照用归一化纵向卷积核采样常量输入，再用矩形与像素的交集面积计算预乘 RGBA。
修复前，两个后端在半像素边缘的 Alpha 均为 64，独立参考为 128。六组对照覆盖有效核、
保留 Alpha、无效核回退、命名结果与零半径模糊、隐式区域和后续原语重新生成覆盖率，
并核对 Metal 局部重放与整图裁切。
[独立卷积 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十阶段光照输出裁剪

第 149 阶段的 `feDiffuseLighting` 与 `feSpecularLighting` 两个目录共有 30 个用例。
固定 PNG 中的 4 个差异均通过已有独立对照，也符合 resvg 0.51.0 重绘的比较阈值。
新版原样重绘中的 16 个差异继续沿用已有法线尺度和指数边界对照核查。

漫反射和镜面反射在着色阶段应用显式子区域的像素覆盖率，最终合成沿用这一覆盖率。
命名引用、零偏移和零半径模糊保留已裁剪的结果。隐式区域仍按滤镜域裁剪，无效镜面指数
保持透明，后续原语生成的新覆盖率按其自身输出裁剪。

独立对照使用常量高度和垂直远光，漫反射的直通颜色为 0.75、Alpha 为 1，镜面反射的
预乘 RGB 和 Alpha 均为 0.5。用显式矩形与像素的交集计算输出。复现位置的漫反射
Alpha 为 64，参考为 128。镜面反射的 Alpha 为 32，参考为 64。六组对照还覆盖命名
结果与零半径模糊、隐式区域、无效指数、后续新覆盖率和 Metal 局部重放。
[独立光照 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十一阶段 feTurbulence 输出裁剪

第 150 阶段的 19 个噪声用例中，固定 PNG 的包围盒频率及拼接占位图两个差异都通过已有
独立对照。resvg 0.51.0 原样重绘中，包围盒频率和负八度数两个差异继续按显式用户坐标
和透明输出对照核查。

有效的 `feTurbulence` 在生成像素时应用可见子区域的覆盖率。省略子区域时，生成器仍使用
滤镜域计算覆盖率。最终合成直接使用已经裁剪的像素，命名结果、零偏移和零半径模糊透传
该覆盖率。无效值生成透明结果，后续重新生成像素的原语按自身输出裁剪。

恒定分形噪声的直通颜色和 Alpha 均为 0.5，独立对照先按像素与矩形的交集计算覆盖率，
再求预乘 RGBA。修复前，共用半像素边界的 Alpha 为 32，参考为 64。非恒定拼接噪声
复用独立的四周期格点，在每个像素与子区域交集的中心取样，再乘交集面积。系统和 Metal
分别以该参考核对整图，Metal 另核对跨边界的局部重放。
[独立 Alpha 与拼接噪声对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十二阶段 feTile 输出裁剪

第 151 阶段的 7 个平铺用例中，`complex-transform.svg` 与固定占位图和 resvg 0.51.0
原样重绘均有差异。既有独立图案对照用显式周期、滤镜区域和仿射变换核查它的几何。

实际执行 `feTile` 时，平铺步骤已经计算输出区域的像素覆盖率，最终合成沿用该结果。
显式与默认区域应用同一规则，命名引用和零半径模糊透传已裁剪的结果。输入和输出区域
均等于滤镜域时，`feTile` 只传递输入，沿用原有的覆盖率判断。空区域仍输出透明像素，
后续原语产生的新像素按自身输出裁剪。

独立对照用四行一个周期的白色条纹乘以区域和像素的交集面积。源块从第 12 行开始，
向下偏移一行，保留每周期后三行的 0.5 不透明度。半像素边缘的 Alpha 从 32 恢复至
参考值 64。六组对照覆盖显式区域、默认区域、命名透传、原样传递、空区域及后续新覆盖率，
并核对 Metal 局部重放与整图裁切。
[独立平铺与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十三阶段 零半径高斯模糊保留子区域覆盖率

第 152 阶段的固定 PNG 对照中，Core Text 和 HarfBuzz 分别有 117 和 119 个像素差异。
resvg 0.51.0 全集重绘分别有 98 和 97 个差异，其中背景输入和漫反射用例最多。
滤镜链核查发现，已经裁剪的结果进入显式子区域的零半径 `feGaussianBlur` 时，
若子区域完整包含已有输出，额外的原语裁剪仍会压低共用边缘的 Alpha。

共享场景构建记录实际裁剪过的输出区域。命名结果和不改变像素坐标的透传步骤
保留这项信息。零半径模糊的显式子区域包含该输出时，沿用输入的覆盖率。
只按原语声明推算所得的区域无法证明输入已经裁剪。未证明覆盖范围、显式子区域更窄、
以及半径非零的模糊仍按原有规则裁剪。

独立对照用半透明白色乘以矩形与像素的交集面积。相同区域和包含区域的半像素边缘
从 Alpha 32 恢复到 64。通过命名结果连续透传时，从 16 恢复到 64。对照也检查
更窄子区域、未裁剪输入、后续新覆盖率、画刷滤镜链末端的 `feMerge` 和 Metal 局部重放。
[独立 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十四阶段 零半径形态滤镜保留子区域覆盖率

第 153 阶段的 14 个 `feMorphology` 固定 PNG 用例均通过。resvg 0.51.0 重绘中只有
`radius=10-0.svg` 有差异。第 120 阶段已用独立几何对照验证单轴腐蚀的范围。
`zero-radius.svg` 未组合已裁剪的输入和分数像素子区域，无法覆盖滤镜链里的重复裁剪。

`feMorphology` 的两轴半径解析为零且当前子区域包含已裁剪输入时，沿用已有的像素覆盖率。
共享场景构建与零半径高斯模糊使用同一项包含检查。只要任一轴的半径非零，或当前子区域
有新的裁剪边界，就仍按当前原语的子区域裁剪。缺省或非法半径按原有零半径规则处理。

独立对照按矩形与像素的交集计算半透明白色的预乘 RGBA。相同和包含区域的半像素边缘
从 Alpha 32 恢复到 64。命名结果连续透传时，从 16 恢复到 64。对照同时检查更窄子区域、
未裁剪输入、两个方向的单轴膨胀及 Metal 局部重放。
[独立 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十五阶段 颜色矩阵保留输入覆盖率

第 154 阶段的 16 个 `feColorMatrix` 用例均匹配 resvg 0.51.0 重绘。固定 PNG 中两例
越界饱和度仍与已记录的占位图有差异。用半透明红色填充和只修改 RGB 的颜色矩阵组合，
可独立复现另一个问题。同一分数像素边缘再次参与原语裁剪或最终合成，Alpha 从应有的 64
降到 32。

当矩阵的 Alpha 行与单位矩阵相同，且已有裁剪范围包含在当前可见子区域内，场景构建沿用
输入的裁剪范围。RGB 照常变换，结果仍可通过命名引用传给后续滤镜。更窄的子区域、
尚未裁剪的输入以及可以改变 Alpha 的矩阵仍按各自子区域处理。

独立 RGBA 对照以像素和矩形的交集计算半透明绿色，覆盖相同、包含及默认子区域、
命名结果传给零半径高斯模糊、更窄裁剪、未裁剪输入和由 Alpha 偏置生成的新覆盖率。
同组对照检查 Metal 局部重放与整图裁切。
[独立 RGBA 与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十六阶段 分量传递保留输入覆盖率

第 155 阶段的 22 个 `feComponentTransfer` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。
在已裁剪的半透明填充后接分量传递，独立对照可复现另一处重复裁剪。RGB 如预期转为绿色，
但五种保留 Alpha 的组合都将半像素边缘从参考值 64 压到 32。

缺省或显式恒等 `feFuncA`、系数等价的 `linear` 和 `gamma`、以及节点精确落在 `y = x`
上的插值表均保留 Alpha。当前可见子区域完整包含已有的裁剪范围时，分量传递与颜色矩阵
共用覆盖率继承逻辑。RGB 通道仍各自变换，命名结果仍可传给后续滤镜。离散表、会改变
Alpha 的函数、更窄子区域及尚未裁剪的输入继续使用原有裁剪规则。

九组独立 RGBA 对照覆盖相同、包含及默认子区域、命名结果、插值表、更窄裁剪、
未裁剪输入、新 Alpha 和离散 Alpha，并检查 Metal 局部重放是否与整图裁切一致。
[独立 RGBA 与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十七阶段 零位移保留输入覆盖率

第 156 阶段的 9 个 `feOffset` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。
`feFlood/partial-subregion.svg` 也匹配两组参考。`feTile/complex-transform.svg` 的差异已有
显式平铺对照。独立 Alpha 测试在零位移和分数像素子区域组合中复现了另一个问题，
相同或包含输入区域的裁剪会把半像素边缘的 Alpha 从参考值 64 降到 32。

当 `dx` 和 `dy` 均为零且当前子区域包含已裁剪输入，`feOffset` 记录并复用输入覆盖率。
有效位移、收紧子区域和未裁剪输入仍走原有处理。省略多余裁剪后，如果后面还有位移，
仍逐步处理滤镜。只有全部继承 `feFlood` 子区域的位移链才折叠为矩形，避免缩小后续位移
应绘制的范围。

八组独立 RGBA 对照覆盖相同和包含区域、命名结果、必要裁剪、显式位移、零位移后的非零位移，
以及继承 `feFlood` 子区域的位移链，并检查 Metal 局部重放与整图裁切。
[独立几何与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十八阶段 feMerge 保留各分支的输入覆盖率

第 157 阶段的三个 `feMerge` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。第 148 阶段
验证了原语裁剪后的最终合成。这次用两个各自包含分数像素边缘的填色分支，核查合并原语
是否又裁剪了分支已经覆盖的像素。单分支、多分支、默认子区域和命名透传四组用例在
系统与 Metal 后端都把应为 64 的边缘 Alpha 降到了 32。

当当前可见子区域完整包含每个分支已知的裁剪范围时，`feMerge` 复用这些覆盖率，
并记录各分支裁剪范围的并集。后续命名结果和零半径模糊可以继续继承该范围。
任一输入的裁剪范围未知，或当前子区域收紧时，沿用原有裁剪规则。

七组独立 RGBA 对照分别计算各分支与像素的交集，再按源上公式求合并 Alpha。
对照也覆盖更窄裁剪、夹有未裁剪输入的分支、后续生成新覆盖率，以及 Metal 局部重放。
[独立几何与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百五十九阶段 feComposite 保留输入覆盖率

第 158 阶段的 18 个 `feComposite` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。
第 145 阶段核查了原语裁剪后的最终合成。独立对照进一步发现，当合成子区域已经包含
参与输出的输入裁剪范围时，原语本身仍可能再次裁剪。十组用例在两个后端都损失了一半
边缘 Alpha，其中 `over`、`xor` 和复制输入等用例从参考值 64 降到了 32。

共享场景根据算子判断哪些输入限制输出。`over` 和 `xor` 使用两个输入裁剪范围的并集，
`in` 可沿用任一输入范围，`out` 沿用前景范围，`atop` 沿用背景范围。`arithmetic` 的常数项
`k4` 为零时，乘积项可由任一输入限制，非零线性项则要求对应输入有已知的裁剪范围。
只有已证明的范围完整包含在当前可见子区域内时才沿用。需要更窄裁剪、无法证明输入范围
或 `k4` 非零时使用原有规则。命名结果可将该范围传给后续滤镜。

十三组独立 RGBA 对照按像素和输入矩形的交集计算输入 Alpha，再应用各算子的合成公式。
对照覆盖保留输入覆盖率、更窄裁剪、未裁剪输入、常数 Alpha 和 Metal 局部重放。
[独立几何与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十阶段 feBlend 保留输入覆盖率

第 159 阶段的 10 个 `feBlend` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。
对已裁剪的前景和背景做独立对照时，显式和默认合成子区域均可复现重复裁剪。
普通混合、正片叠底、滤色和交换前景背景的四组用例，在两个后端都把应为 64 的
半像素边缘 Alpha 降到了 32。

`feBlend` 各混合模式共用源上 Alpha 公式，输出 Alpha 的范围由两个输入裁剪范围的并集限定。
前景和背景的裁剪范围均已知且包含在当前可见子区域内时，合成沿用输入覆盖率，并记录该并集。
子区域更窄或任一输入范围未知时仍应用原有裁剪。命名结果可将已知范围传给后续原语。

八组独立 RGBA 对照从像素与矩形的交集出发，用普通混合、正片叠底及滤色公式计算预乘颜色
与 Alpha。对照还覆盖前景背景顺序、任一输入未裁剪、后续原语生成新的覆盖率和 Metal 局部重放。
[独立几何与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十一阶段 feDropShadow 保留输入覆盖率

第 160 阶段的 8 个 `feDropShadow` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。
`stdDeviation=0.svg` 使用非零位移。独立对照改用已裁剪的分数像素输入，复现了不会
扩大输出范围的投影重复裁剪。零位移且零模糊时，半像素边缘的 Alpha 从参考值 100
降到 50。全透明投影则将前景边缘从 64 降到 32。两个后端的结果一致。

投影无位移且无模糊，或着色后的投影完全透明时，输出范围受输入范围限制。当前可见子区域
完整包含已裁剪输入时，场景构建沿用输入覆盖率，并记录该范围供后续滤镜使用。可见投影有
位移或模糊、子区域更窄或输入裁剪范围未知时，继续执行原有裁剪。投影着色和源上合成保持原有顺序。

八组独立 RGBA 对照由像素和矩形的交集计算前景及阴影 Alpha，再按源上公式得到预乘颜色。
另外用一维离散高斯验证可见模糊，覆盖显式和默认子区域、命名结果、透明投影、必要裁剪、
未裁剪输入及非零位移。Metal 局部重放与整图裁切逐一对照。
[独立几何与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十二阶段 feConvolveMatrix 保留输入覆盖率

第 161 阶段的 25 个 `feConvolveMatrix` 用例中，有 15 个与固定 PNG 存在像素差异，
25 个均符合 resvg 0.51.0 重绘的比较阈值。独立几何对照另外复现了已裁剪输入的边缘偏差。
半透明矩形的半像素边缘应有 64 级 Alpha，重复裁剪让系统与 Metal 都只输出 32。

归一化后只有一个单位权重且偏置为零的卷积、使用 `preserveAlpha` 的卷积和无效核透传，
都保留输入像素的 Alpha。当前可见子区域完整包含已裁剪输入时，场景构建记录该覆盖范围，
保留卷积的颜色计算，并让命名引用和零半径模糊复用覆盖率。较窄的子区域、裁剪范围未知
的输入及可能生成新覆盖率的卷积继续按自身的输出区域裁剪。

八组独立 RGBA 对照用矩形与每个像素的交集计算 Alpha，再用卷积系数推导预乘颜色。
其中一组用 `preserveAlpha` 保留原始 Alpha 并降低颜色通道值。对照还覆盖归一化单位权重、
默认和显式子区域、命名输入与结果、分数采样步长、无效核、未裁剪输入以及偏置生成的新覆盖率。
[独立卷积 RGBA 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十三阶段 feMorphology 腐蚀保留输入覆盖率

第 162 阶段的 14 个 `feMorphology` 用例均匹配固定 PNG。resvg 0.51.0 重绘中只有
`radius=10-0.svg` 存在差异，其单轴采样范围已通过第 120 阶段的独立几何对照。
这次用分数像素子区域和半透明矩形组合，复现了另一处边缘差异。单轴腐蚀后，另一轴的
半像素边缘在系统与 Metal 上都被重复裁剪，Alpha 从预期的 64 降为 32。

腐蚀窗口包含中心样本，逐通道取最小值，输出 Alpha 不会超出输入覆盖范围。若当前
子区域完整包含已裁剪输入，场景构建沿用输入的覆盖范围，供命名结果与最终合成复用。
零半径形态滤镜也沿用这项规则。非零半径的膨胀、较窄的子区域和裁剪范围未知的输入
继续应用各自的裁剪规则。

八组独立 RGBA 与 Alpha 对照先按腐蚀窗口收缩矩形，再用矩形和每个像素的交集推导
预乘通道值。对照覆盖两种单轴腐蚀、双轴腐蚀、默认和显式子区域、命名结果与零半径
模糊透传、较窄子区域、未裁剪输入，以及膨胀后的新边界。
[形态滤镜的独立 RGBA 与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十四阶段 Alpha 变换与位移图

`feColorMatrix` 和 `feComponentTransfer` 共用输入覆盖率判断。透明输入仍得到零 Alpha，且当前
子区域完整包含已裁剪的输入时，场景构建把该范围传给后续引用与最终合成。会在透明像素上生成
Alpha 的矩阵和传递函数继续裁剪自己的输出。独立对照中，半透明白色的半像素边缘在 Alpha
减半后应为 32。修复前系统和 Metal 在相同区域、默认区域和命名引用三种路径上均输出 16。

`feDisplacementMap` 分别解析 `in` 和 `in2`。`scale` 以 `primitiveUnits` 的坐标转换到各轴，
通道默认 A。系统和 Metal 在当前像素读取地图，按 `color-interpolation-filters` 解码地图的直通
通道，再按所得偏移对预乘源像素做双线性逆向采样。源像素保留原工作色彩空间，超出源表面的
样本为透明黑。输出在原语子区域裁剪一次。零位移沿用共享的输入透传与裁剪，Metal 局部
重放按各轴最大位移和插值范围扩张采样。
[Filter Effects 规范的位移图定义](https://www.w3.org/TR/filter-effects-1/#feDisplacementMapElement)

固定测试集的 `feDisplacementMap/simple-case.svg` 只有边框。实际位移由独立像素用例验证，
覆盖直通地图、分数位移、分数子区域、包围盒单位、linearRGB、透明地图像素、SourceAlpha、
默认输入和选择器、零位移及非法参数。保留原固定 PNG 和像素阈值。
[独立 RGBA 与 Alpha 对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十五阶段 Alpha 滤镜的子区域交集

第 164 阶段的 `feColorMatrix` 共 16 例，两例饱和度用例仍与固定 PNG 存在已记录的差异，
16 例均匹配 resvg 0.51.0 重绘。`feComponentTransfer` 的 22 例均匹配固定 PNG 和新版重绘。
额外的独立几何对照复现了子区域只部分包含输入时的覆盖率错误。共用半像素边缘的 Alpha
由参考值 32 降为 16。若两个矩形只在同一像素内接触，旧实现还会留下 Alpha 8 的像素。

当透明像素经过颜色矩阵或分量传递后仍然透明，场景构建用已裁剪输入和当前子区域的交集
作为输出范围。两个后端先计算交集在当前像素中的覆盖率，再除以输入中已经应用的覆盖率，
只乘上仍然保留的比例。完全包含旧区域时直接沿用已应用的覆盖率。原语会生成新 Alpha
或输入区域未知时，沿用原裁剪规则。命名结果携带交集范围，供后续滤镜继续使用。

十组独立 RGBA 与 Alpha 对照覆盖共边、同像素内缩、部分重叠、连续命名裁剪和同像素内
相接的空交集。参考值由显式矩形交集、各像素面积和 Alpha 系数计算。
[独立子区域交集对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十六阶段 单输入滤镜的子区域交集

第 165 阶段的 18 个 `feComposite` 用例和 3 个 `feMerge` 用例均匹配固定 PNG 和
resvg 0.51.0 重绘。`feDisplacementMap` 的套件样本只有边框。额外的独立对照在单分支
`feMerge`、零位移 `feDisplacementMap` 和只读取一个输入的算术 `feComposite` 中复现了
分数像素子区域的重复裁剪。共边 Alpha 从 64 降为 32，空交集在同一像素里留下 Alpha 16。

透明输入仍透明的颜色滤镜与这三种单输入路径共用子区域判断。区域完整包含输入时沿用已有
覆盖率，部分重叠时用交集收紧范围，再按交集和原覆盖率的比例裁剪像素。算术合成只在
乘积项和常数项为零、且只有一个正的线性系数时沿用对应输入的裁剪，无论它来自 `in` 还是
`in2`。使用两路像素或生成新 Alpha 的算术合成继续按自身子区域裁剪。

十组独立 RGBA 与 Alpha 对照覆盖共边、部分重叠、同像素内相接的空交集、命名结果链、
常数生成 Alpha 和两路输入。两端沿用原参考图和像素阈值。
[独立单输入滤镜交集对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十七阶段 零位移与零半径的裁剪交集

第 166 阶段的 9 个 `feOffset` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。13 个
`feGaussianBlur` 用例的固定图差异仍只有已有对照的 `huge-stdDeviation.svg`，14 个
`feMorphology` 用例的新版重绘差异仍只有已验证单轴采样的 `radius=10-0.svg`。

独立几何对照在零位移 `feOffset`、零半径 `feGaussianBlur` 和零半径 `feMorphology` 上
复现了分数像素子区域的重复裁剪。共边像素的 Alpha 从 64 降到 32，同一像素内相接的
空交集留下 Alpha 16，连续命名裁剪把应为 32 的边缘降到 8。

三种零值透传共用输入裁剪和子区域交集。新子区域完整包含旧范围时复用覆盖率，部分
重叠时只应用交集相对旧范围的覆盖比例。名义半径非零的腐蚀仍沿用已有的包含判断，
有效位移、模糊和膨胀继续按各自的规则采样及裁剪。隐式零位移保留现有的填色折叠条件。

十五组独立 RGBA 与 Alpha 对照覆盖共边、同像素内缩、同像素内相接的空交集、命名结果链，
以及在输入裁剪范围未知时必须应用的子区域裁剪。
[零位移与零半径的独立交集对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十八阶段 投影的子区域交集

第 167 阶段的 8 个 `feDropShadow` 用例均匹配固定 PNG 和 resvg 0.51.0 重绘。独立对照
另行复现了部分重叠子区域的重复裁剪。零位移、零模糊投影的半像素边缘 Alpha 从 100 降到
50，全透明投影则把前景边缘从 64 降到 32。同一像素内相接的空交集可留下 Alpha 27。

静止清晰的投影和全透明投影的输出范围受输入裁剪约束，使用共享的子区域交集。场景构建
在新区域完整包含已裁剪输入时沿用原覆盖率，部分重叠时记录交集和已有输入裁剪，由
系统和 Metal 只应用当前像素中仍然保留的比例。原有着色、模糊、位移和源上合成顺序
继续适用。会扩大覆盖范围的可见投影和裁剪范围未知的输入沿用各自的裁剪规则。

七组独立 RGBA 与 Alpha 对照使用矩形面积、前景与投影颜色和源上合成公式计算参考值，
覆盖共边、同像素内缩、空交集、透明投影、命名结果及可见位移扩展。
[投影子区域的独立像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百六十九阶段 统一竖排列基线

`tb` 与 `tb-rl` 是 `vertical-rl` 的别名。列定位直接使用 CSS 解析出的竖排方向，
按字面中央基线和共用的缺表回退定位。侧转字形不再额外按 x-height 偏移。
`textLength`、定位列表、锚点和字符旋转继续在原有行内坐标中计算。
[CSS 书写模式别名](https://www.w3.org/TR/css-writing-modes-3/#svg-writing-mode)

独立对照将侧转的 Noto Sans 字形放到由升部和降部计算的列原点，覆盖继承、起始与居中
锚点、跨片段 `dx` 和 `spacingAndGlyphs`。另一组对照用固定字体度量和明确坐标，
验证三种写法都能正确排布直立汉字、旋转拉丁字和后续字形，并核对三段下划线的端点。
[SVG 独立几何测试](Tests/SVGTests/TextTests.swift) ·
[双后端参考图与坐标对照](../MVG/Tests/SVGRendererTests/ResvgSuiteTests.swift)

`text/lengthAdjust/vertical.svg` 及 `text/writing-mode/` 下的 `inheritance.svg`、
`tb.svg`、`tb-rl.svg`、`tb-with-alignment.svg` 和 `tb-with-dx-on-second-tspan.svg`
恢复匹配。竖排 RTL 的独立锚点对照仍通过，原样重绘仍超差。
沿用 1,679 例的参考图选择及原有像素阈值。重绘清单的 171 张 PNG 与修复前字节一致。

#### MVG 第一百七十阶段 竖排 RTL 锚点与片段续排

`text/direction/rtl-with-vertical-writing-mode.svg` 的拉丁字形沿列向下推进。
按 SVG 2 的文字块锚定算法，RTL 的 `start` 对齐列底。独立对照用 Noto Sans 的
1,920 字体单位推进量和字面升降部直接计算原点，在 `150 − 64 × 1.920` 处旋转横排字形。
resvg 0.51.0 将原用例的 `direction` 改为 `ltr` 后仍输出逐字节相同的图像，改为
`ltr` 配 `text-anchor="end"` 才改变图像。原用例继续按重绘差异记录。
[SVG 2 锚定算法](https://www.w3.org/TR/SVG2/text.html#TextLayoutAlgorithm) ·
[SVG 工作组讨论](https://github.com/w3c/svgwg/issues/618)

另一个实际问题发生在从列顶开始的文字块中。旧实现会让改变方向的续排 `tspan`
再次应用自己的锚点，以至于字形回跳。用 10 和 20 用户单位的固定推进量复现了
第二个字形回跳 10 或 20 单位的情况。连续片段沿用整个文字块的定位，显式
`y` 仍启动新块，闭合路径的可见弧段仍使用片段自己的锚点。独立回归覆盖
`tb`、`tb-rl`、`vertical-rl`、`vertical-lr` 的几何和使用显式位置的双后端像素对照。
[SVG 几何测试](Tests/SVGTests/TextTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十一阶段 文字视口单位与嵌套视口

`shapes/rect/vi-and-vb-values.svg` 的矩形仍匹配显式坐标。原用例的正方形视口
无法区分行内轴和块轴。用 400 × 240 初始视口和 100 × 60 内层 viewBox 扩展核查，
复现了文字定位、`textLength` 与 `startOffset` 使用内层尺寸及水平轴求值的问题。

文字定位列表和相对文字度量共用初始视口与当前元素的计算书写模式。`textLength`
和路径的 `startOffset` 使用相同的视口单位规则。定位列表和 `textLength` 的百分比
仍相对所在视口的用户单位，`startOffset` 的百分比仍相对路径长度。
[CSS 视口相对单位](https://www.w3.org/TR/css-values-4/#viewport-relative-lengths)

独立几何测试用显式数值对照横排和竖排文字。竖排文字的起点为 (32, 27)，长度为 39。
80 单位长的路径上，`calc(50% + 5vi)` 对应横排偏移 60、竖排偏移 52。双后端像素
对照在同一嵌套视口绘制矩形、竖排文字及路径文字，与写明这些数值的 SVG 比较。
[独立几何测试](Tests/SVGTests/TextTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十二阶段 异心收缩径向渐变

复核径向渐变的焦点半径差异。原 `fr=0.5.svg` 的起止圆完全重合，透明填充仍与只画
外框的独立对照一致。用不同圆心的收缩圆扩展核查时，发现 `pad` 画刷把起始半径
从 30 截到了结束半径 10，导致过渡带的位置和色值错误。

SVG 场景为异心的 `pad` 渐变保留两个作者圆，系统与 Metal 分别用现有的双圆算法
绘制。完全重合圆的透明处理和同心收缩圆的换向沿用原规则。
[SVG 2 径向渐变](https://www.w3.org/TR/SVG2/pservers.html#RadialGradients) ·
[Canvas 双圆渐变](https://html.spec.whatwg.org/multipage/canvas.html#dom-context-2d-createradialgradient)

独立像素对照沿圆心轴解 `x = shift × t ± (30 − 20 × t)`，只选半径非负的最大参数。
圆心偏移为 8、−8 和 36 时，覆盖向两侧偏移的内含圆和部分相交的圆。Metal 的中心线灰度
与公式相差不超过 1 个通道值，两后端的端色和无解区域 Alpha 精确匹配。另一组对照
将中点硬色标化为显式圆盘，核对边界两侧的纯色像素。用相同临时样本检查 librsvg
和 resvg 0.51.0，选定的中心线探针与解析结果一致。
[径向渐变像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十三阶段 圆形裁剪的默认参考盒

复核 resvg 的 `circle()` 与 `circle() stroke-box` 差异。原省略参考盒的用例没有
描边，填充框与描边框重合，无法区分默认值。给 60 × 60 的矩形加上 20 单位描边后，
旧实现取直径 60 的填充框，使描边上的蓝色探针变成透明，矩形角落内的可见区域也失去命中。

SVG 图形的 `circle()` 默认参考 `border-box`，其使用值为 `stroke-box`。
`margin-box` 同样映射到描边框，`content-box` 与 `padding-box` 映射到填充框。
图元描边框计算和裁剪轮廓共用一次定义的参考盒解析规则，显式 `view-box` 使用 SVG 视口。
[CSS Masking 裁剪路径参考盒](https://www.w3.org/TR/css-masking-1/#the-clip-path)

几何对照核对圆的 80 或 60 单位直径、原点和裁剪后的命中。像素对照用显式圆角矩形
建立两个裁剪圆，核对系统与 Metal 的逐字节输出。省略参考盒时，`(60, 23)` 为不透明
蓝色。显式使用填充框时，该像素透明。
[几何与命中测试](Tests/SVGTests/EffectTests.swift) ·
[双后端像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十四阶段 光照默认法线与垂直远光源

复核 14 个漫反射、1 个聚光漫反射和 1 个远光源镜面用例。16 例均以 200 单位视口
生成 500 像素参考图。归一化诊断在临时 SVG 中将 `surfaceScale` 除以 2.5，再用
resvg 0.51.0 单独重绘。默认参考比较仍使用原用例、参考图和像素阈值。

macOS 与 iPad 模拟器的系统和 Metal 后端均匹配这 16 张原固定 PNG，也均匹配
16 张尺度归一化诊断图。系统和 Metal 对归一化图的最大平均通道误差分别为
1.2612 和 0.9293。原样重绘仍有这 16 例超差，记录为默认采样尺度差异。

独立对照用 8 × 8 像素的 Alpha 平面 `A(x,y) = (32 + 8x + 4y) / 255`。按 Sobel 的
边界系数直接求法线和光强，逐像素比较两后端的灰度和 Alpha。覆盖等比 1 倍、2.5 倍、
互换 X/Y 的非等比倍率、负高度、聚光漫反射和远光源镜面。相同像素下，resvg 原样
重绘在 1 倍与 2.5 倍的中心灰度分别为 34 和 0。MVG 的默认等面积像素尺度在两种
等比倍率下得到相同的解析灰度 34。省略 `kernelUnitLength` 时，离屏像素可用作采样步长。
[Filter Effects 1 法线与采样步长](https://www.w3.org/TR/filter-effects-1/#feDiffuseLightingElement)

对照另复现了垂直向下的远光源产生镜面高光的问题。`cos(-π/2)` 的残差使本应为零的
半角向量经归一化变成横向单位向量。等比 1 倍时，macOS 的系统与 Metal 后端均错误
写入 28 的灰度及 Alpha。
共享场景在垂直角度写入精确的 `(0, 0, ±1)`。向下时半角向量为零，镜面输出透明。
向上的法线响应和与垂直角度等价的整周旋转也纳入像素对照。
[光照解析像素对照](../MVG/Tests/SVGRendererTests/SVGTests.swift)

#### MVG 第一百七十五阶段 圆形裁剪的单线段描边框

复核 `circle-shorthand.svg` 与 `circle-shorthand-with-stroke-box.svg`。两例原样重绘仍
体现 resvg 的 `circle()` 支持差异。独立样本复现了 SVG 场景对单线段用尖角上限
估算描边包围盒的问题。一条宽 20 的水平线在默认尖角上限下得到直径 80 的裁剪圆，
两个绘制后端都在 `(37, 60)` 得到不透明像素。水平线的实际描边框高 20，圆的
直径应为 20，该采样点应透明。

`<line>` 和等价的单线段开放路径在正常缩放描边下，根据半线宽与线段方向计算
`butt`、`round`、`square` 线帽的外接框。参考盒按实线计算。零长度的平端线段对应
空裁剪，圆端和方端线段使用线宽为边长的包围盒。
[SVG 2 描边包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

用斜率 3:4 的线段核对三种线帽对应的裁剪圆直径 52、56 和 64。另用显式 SVG 圆比较
水平线、斜线和零长度方端线段的整图像素，并核对水平线内外的 Alpha。
[线帽几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十六阶段 非缩放单线段的圆形裁剪

继续复核 `circle-shorthand.svg` 和 `circle-shorthand-with-stroke-box.svg` 所涉及的参考盒。
两例的原样重绘超差仍来自 resvg 对圆形裁剪语法的支持。独立样本将宽 24 的水平线设为
`non-scaling-stroke` 并施加 `scale(2 3)`。视口中的描边半宽为 12，换回图元坐标后
为 4，裁剪圆半径也应为 4。旧实现的包围盒估算使 `(95,60)` 在两个后端都不透明。

单线段先在描边所用的视口坐标中求切向和法向，再用逆线性变换求图元坐标的外接范围。
平端取法向偏移的轴投影，方端叠加切向投影，圆端取逆矩阵各行的范数作为椭圆的轴向
半径系数。平移随中心线位置计算。普通描边使用同一算法的单位变换。
[SVG 2 非缩放描边](https://www.w3.org/TR/SVG2/painting.html#VectorEffectProperty)

几何对照将斜线映成视口中的水平线，三种线帽的圆半径分别为 `19`、`15 + 4√2`、`23`。
像素对照以显式圆比较非等比缩放、斜切、镜像和零长度方端路径的整图输出，并检查
水平线的外侧采样点变为透明、中心保持不透明。
[线帽几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十七阶段 非缩放圆与椭圆的圆形裁剪

复核圆形裁剪的参考盒。`circle-shorthand.svg` 和 `circle-shorthand-with-stroke-box.svg`
仍记录 resvg 的圆形裁剪语法差异。独立样本将半径 12、描边宽 20 的圆设为
`non-scaling-stroke`，再施加 `scale(2 4)`。旧实现直接把半线宽 10 加到局部半径，
得出半径 22 的裁剪圆，使像素 `(92,100)` 在系统和 Metal 中均不透明。

圆与椭圆的外描边框按图元轮廓加上视口画笔的轴向半径求得。画笔经逆线性变换映回
图元坐标，两个轴向半径分别使用逆矩阵对应行的欧氏范数。圆形线帽与封闭椭圆共用
这个计算。缩放样本的局部半线宽为 `(5, 2.5)`，裁剪圆半径为 14.5。
[SVG 2 非缩放描边](https://www.w3.org/TR/SVG2/painting.html#VectorEffectProperty) ·
[SVG 2 描边包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

几何对照使用逆斜切矩阵的两行分别验证短轴在 X 或 Y 方向的椭圆。像素对照以显式圆
逐字节比较非等比缩放、斜切和镜像样本，并检查 `(92,100)` 透明、相邻描边采样点
`(85,100)` 不透明。
[圆与椭圆几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十八阶段 非缩放矩形的圆形裁剪

复核 `circle-shorthand-with-stroke-box.svg` 的矩形描边框，并增加带非缩放描边和仿射变换
的独立对照。一块 24 × 24 的矩形使用描边宽 24 与 `scale(2 4)`。旧实现把视口半线宽
12 直接加到局部几何，生成半径 24 的裁剪圆。视口画笔投影回局部坐标的轴向半径是
`(6, 3)`，因此正确的裁剪半径为 15。像素 `(133,96)` 的 Alpha 由 255 变为 0，描边内
的 `(126,96)` 保持 Alpha 255。

矩形、圆角矩形及圆和椭圆共用画笔投影。直角矩形在视口中的描边极值来自各边的
偏移线，连接处位于这些偏移线围成的区域内。圆角矩形在轴向极值处使用曲线切向对应
的偏移。斜切对照的逆矩阵两行为 `(1/3, −1/3)` 和 `(1/3, 2/3)`，半线宽 12 的画笔
沿两轴分别扩出 `4√2` 和 `4√5`。几何对照验证非等比缩放、斜切和镜像下的尖角、斜角
与圆角，像素对照分别与显式裁剪圆逐字节比较。
[SVG 2 非缩放描边](https://www.w3.org/TR/SVG2/painting.html#VectorEffectProperty) ·
[SVG 2 描边包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

[矩形几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百七十九阶段 独立线段子路径的圆形裁剪

从 `circle-shorthand-with-stroke-box.svg` 的裁剪参考盒扩展到多条独立线段。几何对照使用
`M30 40 H90 M45 60 H75` 与宽 20 的平端描边。此前的尖角保守包围盒给出半径 50，
实际描边框为 `[30,90] × [30,70]`，裁剪圆的圆心为 `(60,50)`、半径为 20。
系统和 Metal 在 `(32,39)` 的 Alpha 由 255 变为 0，`(60,42)` 保持 Alpha 255。

每条子路径恰含一个开放直线段时，场景按各自的切向和线帽计算实线描边框，再对这些
矩形取并集。非缩放描边共用一次视口画笔变换与逆变换。斜线加竖线的几何对照验证
平端、圆端、方端对应直径 52、56、64，圆心的 X 坐标分别为 70、68、66。像素对照
使用显式裁剪圆，覆盖水平线段、方向不同的方端线段和非等比变换下的非缩放线段。
[SVG 2 描边包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

[独立线段几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十阶段 容器与 use 的圆形裁剪

`circle()` 和 `circle() stroke-box` 用在容器或同文档 `<use>` 上时，共享场景按需收集
后代形状的描边框。子帧将描边框映射到父坐标系，未描边图元并入其几何框。同一实例内
的包围盒分别汇总，`fill-box` 继续读取几何框，定义展开保有自己的包围盒收集范围。
子帧沿用逐层仿射包围盒映射。一般旋转和斜切后代的汇总是保守边界。
[SVG 2 容器和 use 包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

独立算例将宽 20 的水平线嵌入平移子组，描边框为 `[30,90] × [40,60]`，裁剪圆
圆心为 `(60,50)`、半径为 10。同文档 `<use>` 展开描边线和填充矩形，实例局部的
裁剪圆圆心为 `(45,45)`、半径为 20。`fill-box` 对照的圆心为 `(45,50)`、半径为 15。
两种描边盒场景均使用手写显式裁剪圆进行整图 RGBA 对照，并在圆内和圆外分别检查
Alpha 255 和 0。修复前，两个应保留的像素在系统和 Metal 后端均为 Alpha 0。
[容器几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十一阶段 仿射后代线段的圆形裁剪

继续复核 `circle-shorthand-with-stroke-box.svg` 的描边参考盒。第 180 阶段在逐层变换时
会把局部轴对齐包围盒的空角计入父坐标系。对子路径均为独立线段的描边，场景现在将端点和
线帽投影到每个需要描边框的裁剪容器坐标系，再求矩形并集。非缩放描边在视口空间确定画笔
后再投影。参考系之间直接复合局部变换，嵌套 `<use>` 与容器各自收集各自坐标系的边界。
保轴变换复用局部描边框，其他形状继续使用既有局部几何或描边估算。
[SVG 2 容器和 use 包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

独立几何用例使用宽 20 的圆端线段，分别验证旋转后圆心 `(66,50)`、半径 22，以及
斜切非缩放描边后的圆心 `(60,50)`、半径 20。修复前两个半径分别为 26 和约 32.36。
系统与 Metal 的独立对照使用显式裁剪圆比较整图 RGBA，并核对两个圆外样点的 Alpha
从 255 变为 0、圆心保持 255。几何测试还检查嵌套 `<use>` 的局部裁剪仍使用自己的参考框。
[仿射后代几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十二阶段 仿射后代圆与椭圆的圆形裁剪

继续复核 `circle-shorthand-with-stroke-box.svg` 的描边参考盒。圆与椭圆处在仿射变换的
后代坐标系中时，场景用变换矩阵的各行分别投影椭圆的两个半轴，再叠加圆形画笔的轴向
扩展量。普通描边随图形变换，非缩放描边先在视口空间确定画笔，再映射到裁剪容器。
无描边图元只计椭圆本身。保轴变换可直接沿用局部包围盒，`fill-box` 沿用其几何路径。
[SVG 2 包围盒的目标坐标系](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

独立几何对照覆盖旋转描边椭圆、镜像斜切的非缩放描边椭圆，以及无描边的斜切圆。
预期裁剪圆的圆心均为 `(64,50)`，半径分别为 `sqrt(388) + 5`、30、12。修复前的
半径分别为 33、35、16.8。系统与 Metal 对照各自用显式裁剪圆核对整图 RGBA，三个
圆外样点的 Alpha 由 255 变为 0，圆内样点保持 255。
[圆与椭圆几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十三阶段 仿射后代圆角矩形的圆形裁剪

继续复核 `circle-shorthand-with-stroke-box.svg` 的描边参考盒。路径生成保留圆角矩形
实际使用的半径，包括自动回退和半边长钳制。求裁剪容器坐标系的描边框时，场景把圆角
矩形分解为内矩形与椭圆圆角，分别投影它们的轴向范围，再合入同坐标系的描边画笔。
圆与椭圆的内矩形退化为一点，可复用同一计算。直角矩形沿用已有的描边盒估算。
[SVG 2 圆角矩形](https://www.w3.org/TR/SVG2/shapes.html#RectElement) ·
[SVG 2 包围盒的目标坐标系](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

独立对照覆盖旋转描边、镜像斜切下的非缩放描边，以及圆角半径钳制后的填充矩形。三例
裁剪圆的圆心均为 `(64,50)`，半径分别为 `21.4 + sqrt(46.08)`、31 和 `3.2 + sqrt(167.04)`。
修复前半径分别为 33、35、20。在系统与 Metal 后端分别使用显式裁剪圆核对整图 RGBA，
三个圆外样点的 Alpha 由 255 变为 0，圆内样点保持 255。
[圆角矩形几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十四阶段 仿射后代直角矩形的描边连接与圆形裁剪

容器与同文档 `<use>` 的描边参考盒按连接样式计算直角矩形的外缘。`round` 使用矩形和
圆形画笔的合成投影。`bevel` 使用各侧描边外缘的端点。`miter` 在尖角比率满足限值时
纳入外缘交点，超限时使用斜角外缘。`miter-clip` 和两侧均为直线的 `arcs` 将超限尖角
截到角平分线所定义的限值平面。非缩放描边先在视口画笔坐标中求切向、外法线和限值，
再把外缘投影到裁剪容器。镜像由画笔坐标中的轮廓方向确定外侧。
[SVG 2 描边连接和尖角限值](https://www.w3.org/TR/SVG2/painting.html#LineJoin)

独立几何对照使用宽 48、高 24、线宽 12 的旋转矩形。裁剪圆心为 `(64,50)`，斜角、圆角和
完整尖角的半径依次为 28.8、30、32.4。尖角限值为 1.25 时，`miter` 回退到半径 28.8，
`miter-clip` 和直边 `arcs` 的半径为 `25.2 + 4.5 × sqrt(2)`。镜像斜切下非缩放斜角
描边的半径为 `26 + 2 × sqrt(5)`。系统与 Metal 各自用显式裁剪圆比对整图 RGBA，核查
圆外 Alpha 为 0，同时保留完整尖角的可见样点。
[直角矩形连接几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十五阶段 仿射后代折线与多边形的圆形裁剪

容器和同文档 `<use>` 的折线、多边形描边参考盒在目标坐标系内合并线段两侧、端帽与
连接外缘。开放折线使用首尾端帽，多边形在首尾形成闭合连接。连续重复点与显式重复的
闭合起点参与去重。圆弧仅在扫过的方向计入轴向极值，直线尖角复用直角矩形的限值和
截切计算。非缩放描边在视口坐标中确定方向与宽度。参考盒按连续描边计算。
[SVG 2 包围盒计算](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

独立几何对照使用旋转开放折线，覆盖斜角和平端、圆角和圆端、完整尖角和方端、截断尖角。
预期半径依次为 18.4、19.4、21.4 和约 19.552。镜像斜切的非缩放三角形测试显式重复
闭合点和方端样式，半径为 `14.5 + 7.5 / sqrt(13)`。系统与 Metal 分别用显式裁剪圆
对照整图 RGBA，并核对圆外样点的 Alpha 从 255 降到 0，圆内样点保持 255。
[折线与多边形几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十六阶段 仿射后代贝塞尔路径的圆形裁剪

带二次或三次贝塞尔曲线的后代路径在画笔坐标系构造连续描边，再在裁剪参考系求轴向
边界。常规描边用路径局部画笔，非缩放描边用视口画笔。参考盒忽略虚线间隔。每段曲线
使用端点切向和投影导数的根求两侧的轴向极值，原始子路径的开放端帽与闭合连接复用
直线轮廓的算法。非零端点切向取自第一个与端点分离的控制点。
[SVG 2 描边轮廓](https://www.w3.org/TR/SVG2/painting.html#StrokeShape) ·
[SVG 2 包围盒计算](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

以导数控制多边形界定速度和曲率，通过速度与加速度的叉积排除切向加速度对曲率上界的
影响，避免粗描边下反复细分共线曲线。偏移曲线的导数与中心线切向平行，当偏移曲线上
可能存在奇点时，二分原曲线。每次细分纳入访问预算并检查取消。达到深度上限时，用
子曲线控制点的投影范围和可能的法线偏移保守包围奇点邻域。含独立零长度描边点的路径及
曲线 `arcs` 连接在第 186 阶段沿用原来的参考盒估计。第 187 阶段补齐了圆弧连接。

旋转二次曲线在参考系的控制点为 `(-24,0)`、`(0,-24)`、`(24,0)`。线宽 10 时，
三种端帽的理论半径分别为 `(17 + 5 / sqrt(2)) / 2`、11、`(17 + 5 * sqrt(2)) / 2`。
镜像斜切的非缩放三次曲线与直线在 `(12,0)` 相接，切向为 `(3,4)` 和 `(-3,4)`，
尖角裁切将右缘限制在 `12 + 5 * 1.125`，对应的理论半径为 20.3125。两个后端各自
用显式裁剪圆核对整图 RGBA，圆内样点保持不透明，圆外样点完全透明。
[贝塞尔描边几何测试](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十七阶段 仿射后代贝塞尔路径的圆弧连接

后代路径使用 `stroke-linejoin="arcs"` 时，在画笔坐标系中计算相邻线段、二次或三次曲线
的端点切向与有符号曲率。闭合子路径在起点连接首尾，开放端沿用端帽。SVG 将连接轮廓
映射到裁剪容器后求曲线极值，与描边两侧合并。系统与 Metal 通过 GraphicsCoreCG 使用
同一份单位半径轮廓，包括曲率过大时的圆角和尖角限制裁切。
[共享连接几何](../GraphicsCore/Sources/GraphicsCore/Geometry/StrokeJoin.swift) ·
[贝塞尔描边投影](Sources/SVG/SVGGeometry/BezierContourStroke.swift)

镜像斜切的非缩放二次曲线在接点两侧的单位切向为 `(0.6,−0.8)` 和 `(0.6,0.8)`。
半线宽为 5，密切圆半径 `R = 1600 / 28.8`。外缘交点的纵坐标为
`−0.6R + sqrt((R − 5)² − (0.8R)²)`，下缘为 21。两者之差给出裁剪直径 30.238613。
升阶成三次曲线并旋转 90° 后，参考盒的两轴交换。两端分别核对显式裁剪圆与自动参考盒
的整图 RGBA，检查接头内和圆外样点的 Alpha。
[独立几何](Tests/SVGTests/EffectTests.swift) ·
[双后端像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十八阶段 仿射贝塞尔路径的独立零长度子路径

对容器或同文档 `<use>` 下包含贝塞尔段的描边路径，逐个子路径区分独立描边点、
有长度的轮廓和单独的移动命令。仅当子路径含绘制段且所有端点和控制点重合时，
才将其作为一个独立点纳入参考盒。普通轮廓中的重复点沿用相邻段的切向和连接。
每个独立点的投影计入访问预算，并保留其他轮廓的曲线极值计算。

在裁剪参考系中，平端仅计入中心坐标。画笔到参考系的线性变换每行记作 `(u,v)`，
半线宽记作 `r`。圆端沿该轴的扩展量为 `r × hypot(u,v)`，方端为 `r × (|u| + |v|)`。
非缩放描边在视口画笔坐标中确定方端方向。独立线段和混合路径复用相同的点端帽投影。

独立对照将旋转后的二次曲线外缘最小纵坐标固定为 33，独立点位于 `(64,60)`。
线宽 10 时，平端、圆端和方端的纵向上界依次为 60、65、67，裁剪圆直径分别为
27、32、34。镜像斜切下的非缩放方端上界为 65，直径为 32。显式裁剪圆用于逐字节
对照整图 RGBA，并分别核对曲线内部、圆外曲线和独立点中心的 Alpha。
[子路径几何对照](Tests/SVGTests/EffectTests.swift) ·
[系统与 Metal 像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百八十九阶段 旋转方端局部重放

独立零长度三次段的方端在画笔空间内为以 `(8,6)` 为中心、半边长为 5 的正方形。
沿用上一阶段的旋转和平移，四角依次映射到 `(65,53)`、`(57,59)`、`(63,67)`、
`(71,61)`。在整图和局部重放中，分别用显式多边形和叠加半径 17 的显式裁剪圆
核对 Metal 方端区域的预乘 RGBA。第 66 列第 54、55 行的覆盖率为 1/6、5/6，
乘以 255 后按最近偶数取整，蓝色与 Alpha 均应为 42、212。

系统与 Metal 各自保留组合路径对显式裁剪圆的整图逐字节验证。Quartz 单独填充
多边形与组合轮廓在第 53、57 行各有一个边缘像素相差 1 LSB，独立多边形的
逐字节断言用于 Metal。局部重放覆盖居中、横移、纵移和双轴非对齐四个窗口。
[旋转方端与显式多边形对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百九十阶段 Quartz 独立方端覆盖率

上阶段方端的斜边从 `(65,53)` 到 `(71,61)`。在 `(65,53)` 与 `(68,57)` 两个
单位像素内，蓝色区域都是底为 3/4、高为 1 的直角三角形。面积 3/8 对应 8 位
预乘 RGBA `[0,0,96,96]`。直接用 Core Graphics 绘制同一轮廓，独立填充得到 96，
与不相交的曲线合并填充时可得到 95。移除裁剪仍可复现，差异来自 Quartz 对
组合路径的边缘覆盖率量化，方端的顶点和裁剪圆不需要移动。

GraphicsCoreCG 的 Rendering SPI 可分别返回描边主体与独立方端。Quartz 用实际
绘制上下文的 CTM 将方端包围盒映射到设备空间，再向外扩展一个像素。仅对纯色描边，
当主体与此保护区不相交时才单独填充方端。多个方端仍在同一路径中。若保护区与
主体相交、无法判断或使用渐变，按原有非零绕数规则一次绘制，画刷范围覆盖两部分。
Metal 继续使用合并轮廓。

[独立像素测试](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) 分别在有无裁剪时
按行比较方端与显式四边形，并核对两处解析覆盖率。半透明描边另测完全重叠和
相隔 1/4 像素的轮廓，防止同一像素被多次混合。

#### MVG 第一百九十一阶段 直线路径的圆形裁剪参考盒

相同顶点构成的 `path`、`polyline` 和 `polygon` 应有相同的描边参考盒。
按斜接限制扩张整条路径得到的是保守范围，用它计算 `circle() stroke-box`
会把端点和折角之外的空白也纳入裁剪圆。

独立线段仍按各自端帽投影。单一折线或闭合直线轮廓复用直线投影器，按实际端帽、
连接方式和闭合边求极值。多子路径复用可处理直线段的贝塞尔投影器，各自计算端帽
与连接后再取并集。图元自身裁剪在局部空间求界，祖先裁剪在各自参考系求界。
对非缩放描边先在视口中建立画笔方向，再映回参考系。两种投影都计入原访问预算。

宽 10 的方端直角折线 `M40 50 H88 V74` 外缘为 `[35,93] × [45,79]`，
对应圆心 `(64,62)`、半径 17。绕起始局部坐标系旋转并平移的另一组折线，
由端帽与斜接外顶点求得横向范围 `[42.6,85.4]`、纵向范围 `[23.8,90.6]`，
对应圆心 `(64,57.2)`、半径 21.4。双子路径另以独立端点验证直径 22。
[参考盒几何](Tests/SVGTests/EffectTests.swift) ·
[显式圆与同顶点图元像素对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)

#### MVG 第一百九十二阶段 旋转折线与等价路径的逐像素重放

沿用第 191 阶段的显式圆、折线与直线路径。旋转后的首段在圆内满足
`|4(x−64)−3(y−50)| ≤ 25`。上边的 (66,44)、(66,45) 两个单位像素与下边的
(55,46)、(55,47) 分别覆盖 1/6、5/6、5/6、1/6。纯蓝描边在透明底上按最近偶数
量化，预乘蓝色与 Alpha 应为 42、212、212、42，红绿为零。这个几何对照直接检查
Metal 整图，防止局部重放与整图同时向上舍入而误判通过。

对五组轮廓的三种表示，分别移动横向、纵向、双轴和非瓦片对齐的窗口原点。
每个窗口都要求 Metal 四通道与整图裁切逐字节一致。Quartz 继续用自身的显式圆
作整图对照，两后端保留原有的跨后端误差检查。

#### MVG 第一百九十三阶段 无描边路径的祖先圆形裁剪

祖先使用 `circle()` 或 `circle() stroke-box` 时，无描边图元贡献自身几何边界。
旋转或斜切局部包围盒会把路径没有经过的角投影到祖先空间，造成裁剪圆偏移或放大。
场景构建器沿祖先链累计变换。两轴发生混合时，按路径元素数扣减访问预算，
用 `PathMeasure.bounds(of:transformedBy:)` 求投影后的端点与曲线极值。
轴对齐或轴交换仍复用局部范围。矩形、圆角矩形、圆和椭圆保留专用投影。
若存在可见描边，其轮廓投影取代几何投影。

独立对照使用两个同文档 `use` 实例。旋转三角形顶点为 (64,20)、(88,52)、(40,38)，
所以参考盒的裁剪圆中心为 (64,36)，半径为 16。斜切二次曲线的参数方程为
`x=40+80t−40t², y=30+80t(1−t)`，横向范围为 [40,80]，纵向范围为 [30,50]，
得到圆心 (60,40)、半径 10。分别将简写与显式圆在同一后端的整图 RGBA 逐字节对比，
另取圆内、圆外像素检查预乘蓝色与 Alpha。

#### MVG 第一百九十四阶段 旋转三角形的独立覆盖率对照

沿用第 193 阶段的三角形。以 (64,20) 为原点，两条斜边分别满足
`3x+4y=0` 和 `4x−3y=0`。取完全位于裁剪圆内的单位像素，
边线切出的直角三角形两直角边长为 1/2、2/3。覆盖率为 1/6 或 5/6，
乘以 255 后就近取偶得到 42 或 212。另取 (55,26) 的梯形覆盖率 5/8，
其量化结果为 159。对纯蓝填充，预乘 RGBA 应为 (0,0,A,A)。

简写和显式圆各自检查这九个 Metal 样点。同一场景分别移动局部窗口的横轴、
纵轴、双轴及非瓦片对齐原点，逐字节比较局部输出与自身整图裁切。斜切二次曲线
也执行同一组窗口对照，保留两个后端内部的显式圆整图对照和跨后端误差检查。

#### MVG 第一百九十五阶段 仿射后代的填充参考盒

`circle() fill-box`、`content-box` 与 `padding-box` 使用后代几何在裁剪元素
坐标系中的范围。先在局部求矩形再逐层变换，会把图元没有经过的角带入计算。
填充和描边参考盒复用同一条活跃祖先链，每层按自身指定的盒选取无笔宽几何
或描边轮廓，再对投影结果取并集。祖先链记录是否有任一层需要描边，
只有填充参考盒时不额外展开描边。投影继续计入访问预算，定义与实例按输出隔离。
`view-box` 仍使用视口，滤镜与蒙版继续使用各自原有的范围。

嵌套测试的三角形纵坐标为 20、52、38，填充裁剪圆半径为 16。外层要求
`stroke-box`，宽 8 的圆角描边把半径扩展到 20。两者圆心均为 (64,36)。
另用第 193 阶段的二次曲线极值核对 `content-box`，用半径为 12 的圆经
水平投影 `12×hypot(0.6,0.8)` 核对 `padding-box`，两者均不计描边。

#### MVG 第一百九十六阶段 仿射后代的对象包围盒裁剪

当容器引用本地 `clipPathUnits="objectBoundingBox"` 时，在遍历子树前将它登记为
填充参考盒的使用者。按第 195 阶段的祖先链累计变换，先投影几何再求并集，
忽略笔宽。外层 `stroke-box` 可以同时取得带笔宽的范围。预判只决定是否收集几何，
无效引用、循环引用和空蒙版仍在原有阶段处理。

结束组时仅为裁剪定义建立投影后的单位映射，绘制与命中区域共用这次展开。
没有单独收集范围时沿用原始几何框。`userSpaceOnUse`、滤镜和蒙版的坐标计算不变。

三角形顶点 (64,20)、(88,52)、(40,38) 确定的上半框为 [40,88]×[20,36]。
斜切曲线 `x=40+80t−40t², y=30+80t(1−t)` 的左半框为 [40,60]×[30,50]。
命中测试在 y=36 和平移后的 x=140 两侧各取一点，确认边界与绘制一致。

#### MVG 第一百九十七阶段 仿射后代的对象包围盒蒙版

遍历组的子树之前预判本地蒙版是否需要填充几何。`maskUnits` 默认使用
`objectBoundingBox`，`maskContentUnits` 默认使用 `userSpaceOnUse`。任一项
采用对象单位时，将后代几何投影到组的局部坐标系再求并集。引用解析沿用原有的
无效目标与递归检查，预判不提前抛出需要在滤镜阶段之后处理的错误。

区域和内容各按自己的单位读取蒙版坐标系。区域决定离屏预算与裁切范围，内容
决定单位方框到组的映射。填充参考盒裁剪和蒙版共享投影，遇到同组的描边参考盒
裁剪时独立累计描边范围。无描边时复用已有几何，路径访问仍受预算约束。
滤镜沿用原有坐标系，蒙版的透明度不参与命中排除。

在第 196 阶段的旋转三角形上，填充包围盒原点为 (40,20)，宽高为 48、32，
因此上半区高 16。即使同组的圆形裁剪采用宽 8 的圆角描边，其直径为 40，
蒙版的单位映射仍为 `matrix(48 0 0 32 40 20)`。(64,39) 透明但可命中，
(43,38) 在三角形中却被圆形裁剪排除。

#### MVG 第一百九十八阶段 仿射后代的滤镜区域与原语单位

含 URL 滤镜的组在遍历子树前启用填充投影，覆盖模板继承与混合滤镜列表。
预判仅识别可能的 URL，引用解析、模板合并和无效列表回退仍由原有滤镜流程执行。
纯 CSS 函数无需额外投影。所有投影沿用场景访问预算，多个效果共用一次几何计算。

完成组时优先使用投影后的填充并集，未收集到投影时沿用原包围盒。滤镜和蒙版共享
同一对象坐标空间，描边裁剪仍独立取描边并集。每个 URL 按自身的 `filterUnits`
确定区域，再按 `primitiveUnits` 映射原语坐标。显式用户单位保留原视口。前一段
的输出区域不改变后一段的对象包围盒。

旋转三角形三个顶点为 (64,20)、(88,52)、(40,38)。即便外层使用描边参考盒
裁剪，继承的对象单位偏移 (0.25,0.5) 也应映射为 (12,16)。斜切二次曲线按
变换后的极值求界，避免把原包围盒中未被曲线占据的角带入滤镜。

#### MVG 第一百九十九阶段 仿射圆弧与 use 上下文画刷

从 `painting/context/with-pattern-objectBoundingBox-in-use.svg` 的宿主包围盒对照
扩展到含圆弧的图形。原例的矩形与星形沿用顶点投影。圆、椭圆和圆角矩形在生成
路径时保留局部包围盒及钳制后的半径。绘制仍用原有路径，测量 `<use>` 的对象单位
画刷时，复用裁剪所用的圆角矩形解析投影，避免四分之一圆弧的三次曲线近似外扩。
普通路径保留变换后求极值的逻辑，直角矩形仍走原路径。无填充图元也参与宿主测量。

令局部半宽高为 h、k，圆角半径为 r、s。对仿射矩阵的每一行 (u,v)，投影半径为
`abs(u)·(h−r) + abs(v)·(k−s) + hypot(u·r,v·s)`。中心映射后按两轴半径展开，
不计入描边。旋转圆与镜像椭圆的两轴半径均为 52，斜切圆角矩形则加上内矩形
的投影半径 29 和 22。图案周期和原点由该宿主包围盒统一决定。

#### MVG 第二百阶段 图形的填充参考盒与变换原点

对基本图形和路径，显式 `transform-box: fill-box` 以当前元素变换前的填充
包围盒为参考。无 CSS 布局盒的图形将 `content-box` 同样处理。百分比和关键字
先在盒内定位，再加上盒的左上角。未指定原点时，SVG 图形使用盒内的 `0 0`。
[CSS 变换原点](https://www.w3.org/TR/css-transforms-1/#transform-origin-property) ·
[参考盒](https://www.w3.org/TR/css-transforms-1/#transform-box)

绕局部原点完成变换后再组合祖先和实例矩阵，命中测试使用同一逆矩阵。原点计算
不包含描边、滤镜扩展或父级平移。圆、椭圆和圆角矩形复用解析框，其余轮廓复用
路径度量。仅测量宿主画刷时使用曲线极值，不为此展平路径。提前测量先检查路径
段预算，绘制阶段仅扣减一次。恒等和纯平移不需要提前测量。

用带描边的二次曲线 `M20 20 Q40 60 60 20Z` 验证曲线底边为 40。
`25% bottom` 的原点是 (30,40)，两倍缩放后局部平移为 (−30,−40)。
外层 `<use>` 再向右平移 80，(130,10) 命中，(130,54) 不命中。
本阶段不扩展容器、文字、图片自身的填充参考盒或 `stroke-box` 变换原点。

#### MVG 第二百零一阶段 图片的填充参考盒与变换原点

`<image>` 使用 `fill-box` 或 `content-box` 时，先在局部坐标中解析图片的目标
布局矩形。若只给出一边，按资源的固有宽高比补齐另一边。变换原点相对于完整目标
矩形求值，省略时取其左上角。之后再组合父级和 `<use>` 实例矩阵。位图和嵌入 SVG
共享这条路径。视口参考盒、恒等变换和纯平移仍在原绘制阶段解析图片。

场景复用同一次布局得到的目标矩形和资源。辅助功能标签及宿主几何测量使用完整
目标框。命中测试只覆盖按 `preserveAspectRatio` 适配并裁切后的图片区域，
`meet` 的空白边不参与链接命中。不可逆变换、零尺寸图片和已指定宽高的隐藏图片
无需为确定原点读取资源。仅测量宿主时不产生图片绘制命令。

几何对照将 16×8 位图放到 (8,8) 的 16×12 目标框，绕中心放大两倍，再由
`<use>` 向右平移 4。目标框为 [4,36]×[2,26]，底部对齐后图片只占 y=10 至 26。
另一个实例只给出宽度 8，按 2:1 推出高度 4。两个实例合用 128 像素解码预算。
本阶段不扩展容器、文字自身的填充参考盒及 `stroke-box` 变换原点。

#### MVG 第二百零二阶段 图元的描边参考盒与变换原点

图元使用 `transform-box: stroke-box` 或 `border-box` 时，原点相对于局部描边框求值。
省略原点时取左上角。与圆形裁剪共用端帽、连接和曲线边界计算，按完整轮廓测量，
不随虚线相位变化。解析画笔几何时不创建画刷或解析虚线长度。无描边、零宽度时
使用填充框，图片使用目标布局框。容器和文字自身的变换原点仍待单独处理。

原点只改变变换的平移分量，因此可先用父级与当前变换的线性部分反推非缩放画笔，
再求原点。各个 `<use>` 共享路径度量，但分别使用实例的描边样式。以 (20,10)
起始的 16×8 矩形为例，线宽 4 时 25% 100% 对应 (23,20)，无描边时对应 (24,18)。
放大两倍、分别平移 4 和 48 后，两个填充框起点为 (21,0) 和 (64,2)。
链接命中和辅助功能边界跟随最终变换。

#### MVG 第二百零三阶段 容器与文字自身的变换参考盒

`g`、`a`、`switch`、`use`、嵌套 `svg` 和 `text` 在缩放、旋转或斜切且指定
填充或描边参考盒时，复用几何遍历求得局部边界。测量时只抑制当前元素的变换，
保留后代变换、实例位置、视口映射与条件选择。隐藏图元仍参与测量，`display:none`
不参与。测量不生成命令、链接或辅助功能标签，也不向外层裁剪组写入临时边界。

`fill-box` 与 `content-box` 合并投影后的填充几何。`stroke-box` 与 `border-box`
使用后代自己的画笔、端帽和连接，非缩放画笔按包含待求原点元素的线性变换反推。
对文字使用排版字符单元，缺少单元时取轮廓边界。描边模式按每段计算样式扩展半线宽，
再合并各段。此处未单独实现 `tspan` 自身的变换原点。

同一输出内按场景实例暂存内层测量结果（含空结果），实际绘制时取出并释放，
避免嵌套参考盒引发指数级重复测量。测量共享访问与路径预算，沿用 16 层展开限制。
嵌套实例对照使用同一矩形的两个副本，分别继承宽 4 和无描边，内层横向放大两倍
后的起点为 6 和 36。外层以 y=11 为中心纵向放大两倍，两个起点的 y 均为 5。

#### MVG 第二百零四阶段 内联文字与父级参考盒

按 [CSS Transforms 1 的适用范围](https://www.w3.org/TR/css-transforms-1/#transformable-element)，
文字内容元素的后代不独立应用变换。`tspan` 的 `transform`、`transform-origin`
与 `transform-box` 不建立局部坐标系。内联位置和字符旋转仍由文字排版处理。
这也符合 resvg 的 `text/tspan/transform.svg`。第 203 阶段提到的内联变换原点
无需另行实现。

父级 `text` 按字符单元求参考盒。测量描边框时，先区分本地片段引用是否指向
渐变或图案，保留 ID 大小写。目标缺失或类型错误时，无备用色或备用值为 `none`
的描边不扩展边界，有备用色时保留画笔宽度。该检查也供图元和容器共用，不在
几何遍历中绑定绘制服务。有效目标内部的模板和图案内容仍由绘制阶段解析。

#### MVG 第二百零五阶段 描边画刷可用性与参考盒

第 204 阶段仅检查目标类型，无法判断本地绘制服务最后是否产生画刷。现在图元自身、
容器后代和内联文字测量描边参考盒时，对本地 URL 延迟求取几何框，复用绘制路径的
渐变和图案解析。普通颜色仍直接解析画笔。测量不展开图块绘制命令，图案模板遍历
仍受访问和深度预算约束。

- 渐变缺失或目标类型错误时按 URL 备用色处理。有效定义经过模板继承后仍无色标、
  变换不可逆或半径为负时，按现有绘制行为不产生画刷。零半径可返回末色标。
- 图案无内容或图块尺寸无效时按图案的备用色处理。有效但完全透明的画刷仍保留画笔，
  不能通过最终 Alpha 猜测描边几何。
- 父级文字从 x=40 开始，横向放大两倍，首段线宽 8。没有画刷时选区左边界保持
  x=40，存在画笔时为 x=44。对照在左右各一单位验证链接命中。

#### MVG 第二百零六阶段 use 上下文描边与变换参考盒

本地 `<use>` 实例的 `context-fill` 和 `context-stroke` 既可用作填色，也可用作
被引用元素的描边。测量描边参考盒时先沿实例链查找宿主画刷，未绑定的通道才检查
标记上下文。画刷决定是否存在描边，宽度、端帽和连接来自接收元素。无画刷按填充框
处理，透明画刷仍有几何宽度。

宿主框尚未求出时先转发画刷来源，几何遍历不递归启动另一轮宿主测量。此时只用
接收元素的局部框探测画刷可用性，不缓存临时映射。绘制时用实际宿主框解析画刷，
并在目标坐标系中重定位。实例间不共享临时结果。

嵌套实例以 `context-fill` 转发外层填色给内层描边。文字起点 x=40，线宽 8，
横向放大两倍，红色宿主实例从 x=44 开始，x=43 不命中。关闭宿主填色的第二个
实例向右平移 120，选区从 x=160 开始。两个实例的文字本身均显式填黑。

#### MVG 第二百零七阶段 退化线段与宿主画刷

水平或竖直线的局部填充框可能只有一维。使用上下文渐变或图案时，画刷能否建立
取决于提供画刷的宿主填充框。测量变换原点也要计算这个框。仅在已经计算画刷框时
抑制递归测量，沿转发链保留同一份画刷来源。每轮测量隔离原点缓存并恢复上层坐标系。

若临时探测用过零宽或零高的框，而宿主并集有面积，用第一次并集绑定画刷并补算一次
宿主框，再按更新后的框绘制。补算限一次，沿用场景访问和路径预算。若宿主本身退化，
保持原有备用色或无画刷语义。

独立坐标检查让水平线从 (40,32) 延伸到 (56,32)，描边宽 8，以描边框左上角
(40,28) 放大两倍。中心线移动到 y=36，同组无填色矩形下沿为 y=48，图案宿主
高度为 12。逆映射到线段局部空间后图案高度必须为 6。另一个只引用线段的实例
不产生图案命令。

#### MVG 第二百零八阶段 隐藏图元与祖先描边裁剪框

按 [SVG 2 包围盒规则](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)，
可见性不改变几何范围。祖先使用 `circle() stroke-box` 时，`visibility="hidden"`
或 `collapse` 的基本形状和路径仍贡献描边外沿。`display="none"` 的子树不参与
祖先测量，`stroke="none"` 仅贡献填充框。

仅当祖先需要描边投影时，隐藏图元才复用变换原点测量的画笔解析和未虚线化轮廓，
沿用上下文画刷和非缩放描边的坐标换算。可见图元直接使用绘制时解析的画笔。
隐藏图元不发出绘制命令，不建立可点击区域或无障碍标签。

场景级对照在 (40,40) 周围放置两个边长 40 的重合正方形。隐藏图元线宽 12
时裁剪半径为 26，点 (23,23) 应命中可见图元，点 (21,21) 应落在圆外。
去掉描边或移除隐藏图元的布局贡献后半径为 20，两点都不命中。

#### MVG 第二百零九阶段 文字与祖先圆形裁剪的描边框

文字排版一次返回局部填充框与按需计算的描边框。文字自身或祖先使用
`circle() stroke-box`、变换原点依赖描边框时，按各个文字片段的计算样式
解析画笔。将每个字形单元框按该片段线宽的一半向外扩张后合并。没有有效
画笔的片段贡献原始单元框。缺少单元度量时沿用轮廓范围。图案、滤镜、
对象框裁剪及 `circle() fill-box` 继续使用未扩张的范围。

在检查片段可见性之前累计两种范围。隐藏文字能改变祖先的裁剪范围，
但不会因此产生墨迹、无障碍标签或命中区域。文字自身的圆形裁剪通过
文字帧传给合成组，祖先裁剪则通过现有坐标变换接收两种范围。

`TextTests.testTextStrokeClipBox` 分别在文字与父组上裁剪。内联 H 的
线宽为 12，故描边圆比填充圆的左上角各少 6、直径多 12。无描边和
指定填充框时与原始圆一致。对照不依赖平台字体的具体字宽。

#### MVG 第二百一十阶段 仿射变换下的多段文字参考盒

两个分离的文字片段在局部坐标中合成一个轴对齐矩形后，矩形的角可能落在
两个片段之外。旋转或斜切会把这些空角投影到真实范围之外。祖先裁剪和
`<use>` 变换原点测量现在接收每个排版片段的填充框与可选描边框，先变换到
各自的参考坐标系再合并。文字自身仍使用局部并集，图案和内联滤镜的对象框
计算不变。投影在可见性判断前执行，隐藏片段不增加绘制或命中记录。

复用排版遍历和现有祖先投影预算，不保存额外的片段列表。本阶段以排版片段
为单位，单个片段内部仍使用其单元合并框，未逐字形投影曲线路径文字。

几何对照使用斜切和旋转，将两个基线起点映射至 (40,20) 与 (40,60)。
两个片段和描边均在 [20,60] × [10,70] 内。与该矩形合并后，填充框和描边框
的内切圆都以 (40,40) 为圆心、半径为 20。以相同参考盒为原点横向放大
`<use>` 两倍，矩形左边仍在 x=20，宽度为 80。

#### MVG 第二百一十一阶段 单段文字的仿射投影

绝对坐标列表会拆分排版片段，逐片段投影已能覆盖这种情况。相对坐标
`dx/dy` 可在同一片段内分离文字单元。若先对整个片段取轴对齐包围盒，
旋转或斜切仍会引入空角，影响祖先裁剪、命中和 `<use>` 变换原点。

当变换混合坐标轴时，直接投影排版时保存的单元轮廓顶点，在目标坐标系
取极值。每次投影按顶点数计入访问预算，无需重新塑形或生成选区。描边框
沿用局部方形外扩模型，半宽 r 在两轴的投影为 r(|a|+|c|) 和 r(|b|+|d|)。
不混合坐标轴、没有内部定位轮廓的自定义排版及仅有轮廓测量框的情况仍用
矩形投影。文字自身的局部参考盒不变。

独立对照用两个相对定位的隐藏 H，保留首字推进量，分别施加斜切和旋转。
两字连同描边均落在可见矩形 [20,60] × [10,70] 内，填充框和描边框的
裁剪圆均应为 (40,40)、半径 20。检查 (40,18) 和 (40,22) 的命中与
Alpha，以及实例横向放大两倍后矩形左边仍在 x=20、宽度为 80。

#### MVG 第二百一十二阶段 自定义文字几何的仿射投影

第 211 阶段的逐单元投影只识别内置定位类型。外部 `SVGTextProvider` 通过
`TextGeometry.selection` 返回相同的轮廓时，场景曾在局部测量后丢弃轮廓，
后续只能变换合并矩形，导致祖先裁剪、命中和 `<use>` 原点随提供方变化。

`TextCellProjection` 在当前排版片段内复用轮廓。内置几何直接访问定位单元，
继续使用缓存的局部范围。自定义几何按当前输入范围查询一次选区，保留各项
的全部轮廓，局部测量和每个混轴变换都对原始顶点取极值，按实际访问量计费。
不在祖先间重复查询选区，也不跨片段缓存。无选区顶点时仍使用字形轮廓测量框。
公开排版接口和文字自身的局部坐标系不变。

对照提供方封装 Core Text 的定位结果，仅通过公开协议转发映射、插入点、
命中和选区。使用与第 211 阶段相同的矩形、显式圆和相对定位双字符，
验证斜切与旋转、填充框与描边框四种组合，分别检查裁剪几何、内外命中、
实例左边界与宽度，以及两个后端各自的整图 RGBA 和 Alpha 采样。

#### MVG 第二百一十三阶段 无选区轮廓时的字形路径投影

提供方可返回有效字形和映射，但选区没有轮廓顶点。此时继续用字形墨迹测量
局部范围。对旋转、斜切等混轴变换，祖先参考盒和 `<use>` 原点测量改为
复用当前片段已有的字形路径，在目标坐标系计算端点和曲线极值，避免把分离
字形之间的空角计入边界。每次路径投影按路径元素数扣除访问预算。
描边仍按局部方形外扩在目标轴上的投影计算。轴对齐变换保留矩形快速路径。

`TextProjection` 区分单元轮廓和字形路径。只在没有单元范围时使用后者，
不重复塑形或提取字形，不为没有墨迹的空路径增加边界，也不合成选区。
隐藏文字参与参考盒测量，仍不产生自身的绘制和命中记录。

独立测试保留第 212 阶段的字形和位置，将选区结果改为空数组。旋转和斜切后
两字及描边仍在矩形 [20,60] × [10,70] 内。填充框和描边框的内切圆均应
以 (40,40) 为圆心、半径为 20，实例横向放大两倍后左边保持 x=20。
分别检查实际裁剪路径、内外命中、实例边界和显式圆形的整图 RGBA 与 Alpha。

#### MVG 第二百一十四阶段 文字的非缩放描边与参考盒

当文字片段的计算样式指定 `vector-effect="non-scaling-stroke"` 时，文字单元
或字形路径仍按原有方式定位。参考盒测量沿用图形的非缩放画笔空间，包含
场景映射和实例放置。半径为 r 的画笔经逆线性变换回到文字局部坐标，
在祖先坐标中按组合矩阵两行的欧氏范数乘以 r 求外扩量。旋转或斜切时先
合成画笔到参考系的变换，避免对已外接的椭圆再次取框。普通文字描边继续
按原有局部方形外扩。填充框与没有有效描边的文字不增加画笔范围。

场景按 `paint-order` 分开提交填充和非缩放描边。填充保留字形命令或
路径文字的变形轮廓，描边复用已提取的矢量轮廓和两后端现有非缩放路径命令。
图案描边用相同的路径生成覆盖蒙版。混排时排除位图字形的占位矩形，
避免将彩色字形外框当作可描边的路径。

几何对照使用宽度 8 的描边，在放大两倍和缩小一半时，文字自身裁剪圆的
局部直径分别增加 4 和 16。祖先裁剪对照使用居中的小号隐藏文字与宽度 80
的画笔，缩放、旋转缩放及镜像非等比缩放后均应保留完整的 40 × 40 红色方块。
另用可见的圆连接描边检查内外两个采样点的 Alpha。

#### MVG 第二百一十五阶段 内联文字裁剪与描边参考盒

坐标列表能把同一元素拆成多个排版片段，嵌套的 `tspan` 又可能让持有裁剪的
元素没有直接文字。内联 `clip-path` 现在和滤镜、透明度共用元素级合成组。
按排版顺序维护祖先栈，进入元素时开启组，离开时用整个元素的局部范围
完成一次裁剪。裁剪约束只追加到组内命中区域，不延伸到后续兄弟元素。

内联 `circle() stroke-box` 单独累积各片段的描边框，包括可参与测量的隐藏
后代。仅在文字自身、外层祖先或当前内联祖先需要描边框时解析画笔，
同一片段只测量一次。非缩放描边沿用画笔到局部空间的映射。填充框、
对象包围盒裁剪、图案与滤镜仍使用原有单元或字形范围，避免描边扩张污染
其他效果。

几何对照将两个 H 放在同一个坐标列表里，分别检查直接文字和嵌套子段，
每个元素应只产生一个裁剪圆。宽度 8 的普通描边令局部直径增加 8，
放大两倍后的非缩放描边令局部直径增加 4。像素对照用左半幅矩形裁剪
两个子段，再在组外画第三个 H。与直接省略第二个 H 的独立文档对比整图
RGBA，并分别检查三个区域的 Alpha 和命中。

#### MVG 第二百一十六阶段 内联文字蒙版与对象包围盒

带有 `mask` 的内联元素沿用文字效果组。按元素收集定位片段和嵌套子段的
局部填充框，离开该元素时用合并后的对象包围盒解析蒙版。这样即使父级
没有直接文字，蒙版也会应用一次。描边框只供需要它的裁剪使用。
蒙版控制合成后的可见度，不缩小几何命中范围，也不影响后续兄弟元素。

独立对照把两个 H 分置于 x=8、52，使对象包围盒的中线落在空隙。
以 `maskContentUnits="objectBoundingBox"` 覆盖左半边，分别验证坐标列表
的 Alpha 蒙版和嵌套子段的亮度蒙版。组外的第三个 H 位于右下方。
系统和 Metal 各自对照直接省略右上方 H 的文档，要求整图 RGBA 完全一致，
右上方 Alpha 总和为零，其余两处有墨迹。另测无效蒙版引用下的绘制与命中。

#### MVG 第二百一十七阶段 内联文字混合与隔离

内联文字预先查找效果组的归属元素时，与普通图层共用 `groupParameters`。
该判断只解析样式，不写入绘制命令。非普通混合模式和显式隔离都需要组，
即使元素只有嵌套子段、没有直接文字。单独设置 `normal` 或无效混合模式
不会额外建立图层。坐标列表拆分的片段共用同一组，后续兄弟不参与混合。

在蓝色不透明背景上，红色字形以 `screen` 混合时，完整覆盖处为品红色。
若外层 `tspan` 设置 `isolation:isolate`，子段先与透明背景混合，结果仍为
红色。对照文档直接使用品红或红色填充，去掉混合和隔离，保留同一坐标列表
和组外的红色兄弟字形。各后端独立比较整图 RGBA，包括抗锯齿边缘。

#### MVG 第二百一十八阶段 内联文字滤镜的背景输入

内联元素共享文字局部坐标系，没有独立的文档遍历帧。结束内联效果组时，
将仍打开的外层组传给背景解析器。仅在原语实际读取 `BackgroundImage` 或
`BackgroundAlpha` 时复制此前完成的命令。若有隔离祖先，从最近隔离组
的起始命令之后取样。否则沿用外层背景范围、视口和变换，在文字帧内
补入已绘片段。跳过尚未闭合的祖先组占位命令，保留已经闭合的兄弟组，
避免重复施加透明度。复制范围继续计入工作量预算。

独立对照把绿色 H 的背景输入向右偏移 48 像素，分别用同位置的绿色和黑色 H
验证颜色与 Alpha。隔离组外蓝色矩形的偏移副本应完全透明。另在开启背景的
外层 SVG 中使用半透明内联组，显式绘制矩形与字形副本，验证外层背景仍然
可读，整组只合成一次。

## 实施进展

[本地包](Package.swift) 发布 SVG 产品，直接依赖 GraphicsCore 和 CSS。下文公开接口是冻结目标。SVG 核心已按真实源码比对公开符号。SVGHBText 提供 SVGHarfBuzzProvider 和图片解码，MVGCG 提供同步位图入口。MVG 和 EBook 已接入共享场景。书内文字与交互仍由 EBook 排版层管理。

### 解析、样式、特效、文字和图片

- [验收测试](Tests/SVGTests/SVGTests.swift) 覆盖独立坐标、样式、视口、实例、命中、预算和取消。在包目录执行 `swift test` 及 `xcodebuild -scheme SVG-Package -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test`。真实样本由 macOS 环境变量 `MVG_TIGER` 或临时测试资源 `Tests/SVGTests/Fixtures/tiger.svg` 提供，未提供时单独标记跳过。仓库只保留自制的 Shapes.svg。真实样本核对 495×510 视口、301 条路径、首个坐标、填色与描边宽度。以上为场景级验收，不代表系统或 Metal 像素验收。
- [专项测试](Tests/SVGTests/EffectTests.swift) 检查命令配对、引用完整性、坐标、裁剪命中、滤镜顺序、标记方向和容量边界。与基础及渐变测试一起执行。像素差异见下表。
- [专项测试](Tests/SVGTests/TextTests.swift) 在 macOS 与 iPad 模拟器使用系统字体，核对字体回退、组合字符、混合方向、曲线、选区、链接、重复实例、轮廓镂空、彩色字形、错误来源域和作用域。测试场景命令和几何，不作后端像素结论。
- [像素测试](../MVG/Tests/SVGRendererTests/MetalCanvasTests.swift) 覆盖图片方向、资源修订、共享预算、文字和特效、画布状态与失败前预检。外部 tiger.svg 使用 librsvg 在原始 495×510 视口的六处内部像素作为独立基准。书内接入范围见第八阶段。

### Metal 对照记录

在 macOS 和 iPad Pro 模拟器的 Metal 路径上，[测试](../MVG/Tests/SVGRendererTests/ComparisonTests.swift) 得到以下每通道平均绝对误差（0–255，非逐位相同）。采样区域、容差和明确拒绝的特效见 MVG 设计。

| 样本 | 整页对系统 | 局部对系统 | 局部对 Metal 整页 |
| --- | ---: | ---: | ---: |
| 渐变、裁剪、非缩放描边和文字 | 0.608 | 0.586 | 0 |
| 图案与 PNG | 1.000 | 2.000 | 0 |
| 亮度蒙版和 textPath | 0.043 | 0.075 | 0 |
| 直线与曲线虚线 | 0.195 | 0.340 | 0 |
| 复合亮度蒙版与多路径裁剪 | 0.750 | 0.776 | 0 |
| 复合 Alpha 蒙版与多路径裁剪 | 0.262 | 0.000 | 0 |
| 模糊、偏移、颜色矩阵与 multiply 混合 | 0.010 | 0.022 | 0 |
| 旋转 27° 的偏移滤镜 | 0.929 | 2.220 | 0 |
| 偏心双圆径向渐变 | 0.404 | 0.501 | 0 |
| 带内半径的反射渐变 | 1.246 | 0.905 | 0 |
| 斜切线性渐变 | 0.713 | 0.713 | 0 |
| 线性 RGB 插值 | 0.669 | 0.458 | 0 |
| CSS 锥形渐变 | 0.170 | 0.169 | 0 |
| tiger.svg（495×510） | 1.188 | 1.831 | 0.0012 |

### 入口与书内接入

- 嵌套 slice 与波浪下划线在[共享场景对照](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)中的整页与局部平均误差分别为 0.112、0.110，Metal 局部与整页一致。

MVG 单页适配和 EBook 书内场景接入已完成。书内可重放的范围见[出版物接入](#出版物接入)，独立 SVG 的像素对照不覆盖整本书的分页和交互。

### HarfBuzz 字体后端

SVG 调用方可以把 `SVGHarfBuzzProvider(fontFiles:genericFamilies:)` 传给
`SVGDocument.scene(text:)`。字体从调用方提供的文件加载，无需系统字体注册。
HarfBuzz 负责 OpenType 塑形和字形提取。ImageIO 解码内嵌 PNG，字体资源通过
`FontResources` 交给系统和 MVG 渲染器。

当前按字素选择回退字体，并按连续字体段塑形。
完整的混合方向分段和无 PNG 的彩色绘制格式仍需补充。
对于可变字体，HarfBuzz 将字体请求中的字重、字宽和字形风格映射到可用的
OpenType 轴。SVG 的 `font-weight`、`font-stretch` 和 `font-style` 可通过 CSS 或
呈现属性声明。`font-variation-settings` 可以覆盖轴坐标，超出字体
范围的值会限制到轴端点。不支持该轴的回退字体继续使用自身字面。
SVG 的 `font-family` 候选项可以使用命名实例的 PostScript 名称，按候选顺序查找。
塑形、度量和绘制使用保存在 `TextBlob` 中的同一个字体实例。
[可变字体专项](../MVG/Tests/SVGRendererTests/ComparisonTests.swift)
检查轴坐标、命名实例、度量和轮廓，并对照系统与 Metal 的整页及局部绘制。
旧式竖排的侧转文字使用 OpenType x-height，使用 SVG 基线定位逻辑。
`SVGHarfBuzzProvider()` 使用共享字体目录，`init(fontFiles:genericFamilies:)` 使用独立资源域。

运行 `Tests/run-resvg.py --survey` 对照参考图。加 `--prefix text/` 可只看文本样例。
加 `--ipad <Simulator-UDID>` 可在 iPad 模拟器运行。

CJK 对照可以通过可重复的 `--font` 参数加入本地字体。字体集合中的每个字面
独立参与匹配。请求的字体族优先。遇到缺字时，CJK 字素按语言匹配已提供的
Noto CJK、苹方或 Hiragino 等地区字面，再尝试其他已加载字体。
支持 TTF、OTF、TTC 和 OTC；路径无法解析、指向目录或格式不符时，命令会在
运行对照前报告具体路径。SVG 文字沿渲染实例继承语言，`<use>` 的宿主语言可
传入被引用的文字。实例中的显式语言优先，空的 `xml:lang` 清除继承值。

使用同一组苹方和 Hiragino W3 字体文件时，Mac 和 iPad 模拟器均能通过
`xml-lang=ja.svg` 的严格参考图比较。字体文件从 Mac 上的可读位置传入。
仅提供 Noto CJK 时可以验证地区字形，像素结果仍有差异。

```sh
python3 Tests/run-resvg.py --text-backend harfbuzz --prefix text/text/xml-lang=ja.svg \
    --font "$pingfang_ttc" --font "$hiragino_w3_ttc"
```

在 iPad 模拟器验证时为同一条命令加上 `--ipad <Simulator-UDID>`。

接入可变字体后，macOS 与 iPad 模拟器上的 HarfBuzz 和 Core Text 均通过
系统与 Metal 渲染器的 594 个严格用例。1,679 个全量用例的逐例判定保持一致，
系统和 Metal 分别匹配 1,467 和 1,468 张参考图。两端也通过 3 个
`font-stretch` 用例及上面的日文回退用例。

当前常规与专用入口共用 HarfBuzz。Metal 是文档绘制路径，Quartz 仍可供宿主显式绘制及参考图对照。
详见 [MVG 双端验证记录](../MVG/DESIGN.md#harfbuzz-与-metal-统一入口)。

### W3C SVG 1.1 静态输入边界（MVG 第 311 阶段）

根 SVGZ 共用单成员校验，压缩和解压后数据分别受 inputBytes 限制。嵌入 SVGZ 仍按共享预算累计扣费，解码后直接交给 XML 入口。图片、feImage、外部 use 与 tref 按 XML 祖先逐级解析 xml:base，目录基准保留尾斜杠。预取以基准和引用共同去重，资源只能取自宿主提供的相对键。

ID 声明由预检消费，禁止默认值和外部实体。仅对声明的外来元素和 defs 直接子级 foreignObject 内的 SVG text 保存字面文本，供 tref 读取。一次只采集一个子树，未注册为可绘制节点，禁止活动内容。altGlyph 使用作者提供的字符走 HarfBuzz 回退，不解析 SVG Fonts 字形替换表。

### 第 312 阶段 · SVG 1.1 外部轮廓字体

文档可通过 `font-face → font-face-src → font-face-uri` 指向外部 SVG 的 `font` 片段。场景按首选字体族首次使用的顺序解析，沿用节点的 xml:base、宿主已提供的相对资源表、外部文档缓存和字节预算。只读取字形路径和度量，不执行外部文档，也不向系统注册字体。每个字面在当前提供器的资源作用域中分配独立实例，允许同一场景混用 HarfBuzz 回退字形。

支持单区间 unicode-range、横排单个 ASCII 标量及希伯来字母 U+05D0 至 U+05EA、字面与字形的 horiz-adv-x、按字形名列表或 Unicode 选择字偶的 hkern。字形按 units-per-em 归一化并翻转 y 轴，按路径段数和访问预算计费。塑形结果保留源范围、字形簇和插入点，继续走已有定位、选区与 Metal 绘制流程。缺少资源、未命中字形或范围、竖排与超出支持范围的片段交回原塑形器。尚未实现完整的 SVG Fonts 选面、连字、字形子树和 altGlyph 替换，专项 SVG Fonts 排除清单保持不变。

### 第 313 阶段 · 轮廓字面选择、内嵌字体和字距

同族声明按文档顺序保存，支持内嵌 font、同文档片段和宿主提供的外部 SVG。选择依据为首选族、请求字重和样式。先匹配正体、斜体或倾斜体，再匹配字重。低于 400 时优先向下查找，高于 500 时优先向上查找，400 到 500 之间先向上找到 500，再查较轻和较重字面。等价候选保留声明顺序。成功与不可用记录都按来源节点缓存，避免第一次成功的常规字面遮蔽粗体及斜体。字形和字偶距由同一字面提供，沿用轮廓字体的字符范围和整段回退限制。暂不支持复合字重列表、多段范围拼接或 altGlyph 替换。

独立几何测试用 1000 单位的 em、字号 20、字宽 500/600/700/800 和字偶距 50。双字形右锚点固定在 100，常规、600 匹配 700、斜体 500 匹配 400 的起点分别为 81、77、73。粗斜体加 2 单位字距后起点为 67，粗体关闭字偶距后为 76。内嵌字形另测绝对坐标列表和词距，首字 x=20、自然推进 10、空格宽 5、词距 3 时末字 x=38。

### 第 314 阶段 · 竖排方向与缺表字体

SVG 1.1 的 glyph-orientation-vertical 进入表现属性和 CSS 继承。auto 沿用字素簇的 Unicode 方向。显式 0° 以竖排塑形并保持直立，90° 使用横排字宽侧转。角度接受无单位的度数及 CSS 角度，归一到最近直角。当前仅覆盖 0° 和 90° 两种方向及其整周等价值，180° 和 270° 仍走自动方向。横排不受影响。方向在塑形、锚点和字距计算之前选择，与逐字 rotate 分开。

独立几何对照采用竖排推进 20、横排推进 10 的合成字面。起点 (60,10) 的 ABC 继承直立方向，B 的 baseline-shift 为 7，三字原点应为 (60,10)、(67,30)、(60,50)。另验 auto 重置、90deg 强制侧转、无效值继承及横排覆盖。

SVGHBText 在请求竖排时使用 GraphicsCoreHB 的 FontTables SPI。没有 vmtx 的字体可从水平行高合成过大的推进量。对这类字体的单字形正推进簇，以一个 em 替代原推进量，原点补偿高度差的一半，轮廓不缩放。多字形簇与有原生竖排度量的字面沿用 HarfBuzz 结果。固定字体目录的匹配顺序和通用族映射不变。

### 第 315 阶段 · 局部替换字形与双字符推进量

第 311–313 阶段的 altGlyph 字符回退现在只用于未解析或不支持的替换。横排单标量 altGlyph 可按同文档片段直接引用 glyph，也可经单个 altGlyphDef → glyphRef 引用。取目标所属 font 的坐标系、路径和 horiz-adv-x，保留原始字符范围。无效目标不吞掉正文。没有扩展外部资源权限，不支持跨文件替换、多候选 altGlyphItem 或字形子树。

轮廓字体为没有单字符编码的具名字形分配独立于 Unicode 的内部编号。声明范围内的两个 ASCII 字符可以匹配一个连字，共用一个字形簇、首尾插入点和声明的推进量。字偶距在替换之后按字形计算。分段定位仍尊重绝对 x/y 引起的切分。SVG 默认空白处理先删除换行，再折叠空格与制表符，避免相邻替换字形间增加空白。显式 white-space 和 xml:space="preserve" 沿用各自规则。

几何回归限定 em 为 10、字号 20、右锚点 60。替换字宽 6、无效引用回退字宽 5、双字符连字宽 8，三段起点分别是 22、34、44，原文范围分别是 0..<1、1..<2 和 2..<4。另用直接构造的 RGBA 矩形验证真实轮廓、混合字宽、基线和字距，不依赖系统字体或另一份文字排版结果。

### 第 316 阶段 · 引用内容的样式与视口

在 SVG 1.1 的 use 展开中，匹配规则和样式继承使用不同的父级。CSS 的子代、后代、相邻兄弟、结构伪类和 :root 都查询被引用节点所属文档的真实结构，文字片段也采用同一视图。实例根继承 use 的计算样式，不继承源父组的隐藏状态。宿主选择器不能穿过 use 进入被引用内容。实例链、链接和命中仍由场景栈维护。

marker 作为定义展开时忽略定义根自身的 display:none，内部子节点的 display 仍生效。没有固有尺寸的嵌入 SVG 按已解析的图框建立子视口，避免用独立文档的默认 300 × 150 强加 2:1 比例。带 viewBox 的固有比例、普通位图和自动图框尺寸计算保持不变。条件处理仅在调用方提供文字服务时支持 BasicText，不声明 SVGDOM。

合成用例通过两次 use 验证原树第一子元素及兄弟选择器，另验同一定义的多实例颜色和命中。像素对照直接生成 80 × 20 的预乘 RGBA 数组，覆盖隐藏 marker、隐藏子节点和 BasicText 分支。两层百分比 SVG 应占满 12 × 16，带 2:1 viewBox 的对照图应占 12 × 6，上下各留五行透明像素。

### 第 317 阶段 · 外部 use 的画刷归属与空滤镜输出

外部 use 实例继承 fill 和 stroke 时，在文档边界为本地片段引用建立实例内映射。渐变定义及其模板链由声明所在文档解析，objectBoundingBox 在最终接收图元上计算。目标显式声明仍查目标文档。按需解析并将访问开销计入子场景预算，保留备用色和继承标记。宿主 pattern 的场景资源表尚未跨文档转移，使用备用色或 none，避免误绑定外部同名图案。两层外部 use 的几何测试分别检查 12 × 8 和 24 × 10 图元上的渐变矩阵与色标。

根元素声明 version="1.1" 且单独引用不存在的本地滤镜时，输出透明黑并保留命中几何。空 filter 与仅指定小区域的空 filter 继续清空整个源图。未声明版本、2.0 及混合 CSS 函数列表沿用无效列表回退，外部资源限制保持不变。

### 第 318 阶段 · 外部 use 的图案画刷与资源归属

补齐第 317 阶段保留的 pattern 限制。跨文档传递 fill、stroke 时，实例内片段映射同时记录图案定义所属的场景构建器和节点索引。嵌套 use 继续指向最初声明文档，接收方显式声明的同名引用仍在本地解析。模板链、CSS 和相对图片路径取自声明文档，图块及内容坐标按接收图元的几何计算。无可用内容时保留原 URL 的备用色。

图块在独立构建器内展开，沿用声明方的样式与活跃祖先，使用接收方的输出坐标和剩余预算。效果键包含声明文档和共享序号。展开后合并嵌套定义、图像、最近邻采样标记与字体，回写访问、路径、解码和离屏预算。循环判断使用所属文档的节点集合，避免把不同文档的同号节点误判为递归。

几何对照经过两层外部 use，检查 12 × 8 矩形的填充和 24 × 12 矩形的描边各自映射半宽、四分之一高的宿主图案，同时检查后者显式指定的本地 3 × 4 用户空间图块。离屏预算为零时必须拒绝绘制。

### 第 319 阶段 · SVG 1.1 的 currentColor 画刷继承

根元素声明 version="1.1" 时，先在声明元素上完成 CSS 级联和变量替换，再用该元素的 color 确定 fill、stroke 及 URL 备用色中的 currentColor。未设置有效颜色时使用初始黑色。只替换颜色词元，保留 URL、声明来源、继承标记及文字装饰信息。根样式、普通节点、定义祖先、路径缓存与内联文字共用此入口，不改变 CSS 包对其他格式的处理。

子元素仅改变 color 时，已继承的画刷保持原色。显式重设 fill 或 stroke 为 currentColor 时，重新使用子元素自己的颜色。未声明版本与 SVG 2 文档仍在使用画刷时解析。独立用例比较三种版本下的根填充、样式表描边、缺失 URL 备用色、显式 inherit 与子元素重新声明。

### 第 320 阶段 · SVG 1.1 系统色

静态 SVG 通过 CSS 的 SVG 配置解析系统色，随后由原有画刷、渐变、滤镜和 currentColor 路径使用。系统色在各设备采用相同浅色方案，不跟随深色模式。W3C 的 color-prop-04-t 不要求平台调色板一致，但要求内容可辨。保留原图对照，另以纯色条模拟文字，验证窗口、菜单、标题栏和按钮的前景与底色，包括样式变量、URL 备用色和描边。

### 第 321 阶段 · 灰度 PNG 色调与透明度

SVG 的外部图片和 data URI 继续共用 GraphicsCore 解码。灰度 PNG 的 gAMA 转换发生在生成预乘图像资源前，SVG 场景和 Metal 采样不再另做校正。SVG 仍限制静态帧、尺寸和解码预算。用 0.3、1、2 三种编码指数的灰度加 Alpha 样本核对暗部、中间调、半透明和完全透明像素。

### 第 322 阶段 · 彩色 PNG 的色彩配置

真彩色、带 Alpha 的真彩色和带 tRNS 的索引色与灰度资源共用 GraphicsCore 色彩处理。SVG 不重复校正已预乘的纹理。用 3 × 5 的内嵌 PNG 图像对照覆盖 0.45、0.5、1、2 四种编码指数，分别从三个不同颜色分量计算 sRGB，再按原 Alpha 预乘，逐字节核对 Metal 输出。解码层另用互换红蓝原色的 cHRM、线性 ICC、显式 sRGB 与 cICP、损坏的配置和不同块顺序验证优先级。

### 第 323 阶段 · 区分彩色 PNG 解码与滤镜精度

对 4 个 W3C 样本分别保留布局、裁剪、滤镜与混合，仅在临时副本中用独立预转换的无配置 RGBA8 输入替换原 PNG。按双精度幂函数还原线性值，sign.png 另由白点、三原色推导 RGB 到 XYZ 的矩阵，经 Bradford 白点适配转入 sRGB。第 322 阶段四幅 Metal 整图与对照逐字节相同。该对照只隔离解码，滤镜仍须独立验算。

- filters-blend-01-b 的未遮挡行取 100 个源纹素中心，校正后 400 字节完全相同。固定图更接近未校正样本，最大偏差分别为 9 和 1。
- masking-path-04-b 上图避开文字的前 20 行，按 160 → 140 的高度映射独立做双线性采样。8200 个像素的 Metal 通道最大偏差为 1，Alpha 无偏差。固定图相对校正与未校正输入的最大偏差分别为 10 和 2。下图的文字裁剪另受 Impact 字体环境影响。
- render-groups-01-b 只按指数转换、忽略原色和白点时，9632 个通道差 1 级。完整转换与半透明组叠绘对照完全一致。与第 321 阶段相比，固定图超差像素新增 21 个、减少 18 个，Alpha 不变。
- filters-conv-01-f 的输入同样通过整图替换对照。独立卷积发现负权重放大了中间精度误差，修复位置在 MVG。保留 gAMA 45000 校正，不为固定图绕过色彩管理。

### 第 324 阶段 · 形状的线性 RGB 合成

painting-render-02-b 在黑色底图上叠加半透明白色。原实现只在渐变色标插值与亮度蒙版中读取 color-interpolation，普通图形的显式 linearRGB 与继承值都输出灰度 128。独立计算 sRGB(0.5) × 255 约为 187.52，舍入为 188，固定图为 187。显式 sRGB 与 auto 继续采用原有合成路径。

沿用 CSS 层叠和继承，在基本形状和 path 上把普通源上合成的颜色空间传递给 SVGRecorder。仅有该属性的父组不建立隔离层，否则后代无法与组外背景合成。无其他效果时使用目标区域逆映射的内联组，不另申请离屏纹理。裁剪几何、非普通混合模式、文字及位图本身不在这次扩展范围内。处理的是形状输出与背景之间的合成，形状内部填充和描边的绘制顺序保持原样。

### 第 325 阶段 · SVG 1.1 径向渐变的点焦点

按 [SVG 1.1 径向渐变](https://www.w3.org/TR/SVG11/pservers.html#RadialGradients)处理显式声明 `version="1.1"` 且 `fr=0` 的画刷。先合并模板属性并解析百分比，以最终圆心 C、焦点 F 和半径 R 判定。仅当 |F−C| > R 时取 C + R × (F−C) / |F−C|。圆周与圆内焦点原样保留。计算在渐变坐标系内完成，随后再应用 gradientTransform 和对象框映射，避免非等比缩放改变射线方向。版本取自定义画刷的文档。无版本、SVG 2 和显式正焦半径继续使用双圆模型。

独立几何对照将模板圆心横坐标从 0 改为 0.2，圆心纵坐标为 0.1，半径 0.25，继承焦点 (0.5, 0.5)。按 3∶4∶5 三角形得交点 (0.35, 0.30)，对象框和横向缩放不改变该结果。另核对无版本、2.0 和非零焦半径保留原焦点。

### 第 327 阶段 · feImage 线性位图

外部或内联 PNG 用于 feImage 时，若 GraphicsCore 确认它是无其他色彩配置的静态线性 RGB(A)8，则保留直通线性样本。普通 image 仍走显示解码。两种资源使用独立的缓存键与修订号，分别计入资源预算。测试用同一 URL 交换普通图片和滤镜图片的加载顺序，核对线性 (128,153,0) 与显示 (188,203,0) 两套样本。最近邻与平滑采样的隔离规则不变。

### 第 343 阶段 · 文字装饰的画刷与轮廓

[SVG 1.1 文字装饰](https://www.w3.org/TR/SVG11/text.html#TextDecorationProperty)由声明装饰的元素提供填色和描边。场景在文字片段的装饰层索引上回查声明元素，复用其填色、描边、透明度和笔宽解析。子元素只改变字形画刷时仍保留原装饰，即使字形本身没有画刷。显式 SVG 1.1 文档中新的装饰声明替换祖先装饰，其余文档保留 CSS 多层传播。下划线和上划线先画，删除线后画。

带普通描边的实线装饰以局部基线为轴构建闭合色带，再映射到文字坐标和路径，单条色带计入五个路径元素。图案填色继续通过原遮罩绘制，图案描边与波浪线等复杂装饰没有扩展为双画刷轮廓。显式 CSS 装饰颜色沿用独立颜色路径。

SVG 轮廓字体读取 underline-position、underline-thickness、strikethrough-position 与 strikethrough-thickness，按 units-per-em 归一化并反转纵轴。闭合色带和请求 from-font 的线条使用字体度量，显式 CSS 长度优先。缺少字体度量时采用 0.05 em 厚度、下划线上沿贴基线和删除线中心位于基线上方 0.3 em 的回退策略。普通自动线条及系统字面的默认几何保持不变。

### 第 344 阶段 · 内联文字跨字号继承字距和词距

文字收集阶段分别传递父片段已解析的 letter-spacing 和 word-spacing。子片段省略属性或显式继承时沿用父级用户单位值。重新声明相同的长度表达式时按子级字号计算，normal 将对应间距归零。本次覆盖从 text 到嵌套 tspan 的继承，未改变外层非文字容器的解析。

独立轮廓字体在字号 40 时，A 与空格的推进量分别为 20 和 10。从 x=8 开始排 A、空格、A，父级字号 20 声明 0.2em 字距和 0.3em 词距，第二个 A 应在 8 + 20 + 10 + 4 × 2 + 6 = 52。修复前直接继承和经字号 10 的中间层显式继承都得到 66。子级重新声明时仍为 66，重置两项为 normal 时为 38。

### 第 345 阶段 · 容器与实例声明的文字间距

外层 text 没有父文字片段可供读取时，若继承的 letter-spacing 或 word-spacing 包含字体相对单位，按场景中的实际祖先链分别回查各自的声明位置。与描边共用 styleLengthResolver，按声明处的字体度量换算。同一 text 经多个 use 实例引用时，每次构建独立解析环境。进入文字子树后继续传递已计算的值，子级显式声明仍使用自己的字体。

独立轮廓场景中，未加间距时第二个 A 的横坐标是 38。外组在字号 20 声明 0.2em 字距，内组在字号 10 声明 −0.3em 词距，字号 40 的文字应落在 38 + 4 × 2 − 3 = 43。另两个实例在字号 20 和 30 分别声明 0.2em 字距及 0.3em 词距，目标坐标为 52 和 59。原实现按字号 40 重算，三行分别得到 42、66、66。

### 第 346 阶段 · 旧式字偶距继承与文字锚点

kerning、letter-spacing 和 word-spacing 共用内联长度解析。外层 text 从容器或 use 实例继承的字体相对长度使用声明处度量。内联子级继承已经换算的值，重新声明时按自己的字号解析。kerning 保留百分比相对当前用户视口归一化对角线的规则，auto 保留字体原生字偶距，显式零值禁用原生字偶距。

独立场景的两个 A 各推进 20，墨迹宽 12、高 20。容器字号 20 声明 0.2em，居中锚点 48 的两个起点由错误的 24、52 纠正为 26、50。实例字号 30 声明同一表达式，末端锚点 80 的两个起点由 32、60 纠正为 34、60。字号 40 的文字自身重新声明时，起点仍为 8、36。

### 第 347 阶段 · 横排文字相对续排的锚点

同一文字块的锚点由开头片段决定。横排以 start 起排时，后续 tspan 或 tref 仅改变样式、字面或相对位移，仍从当前笔位继续。逐片段布局时禁止再次按 middle 或 end 回移。显式 x、y 仍开始新的文字块，闭合路径的绕回继续保留各片段原有的锚点信息。

固定字形 A 的推进量为 20。首字形从 x=8 起排，后续 tspan 的 dx=4 和 tref 的 dx=8 应分别得到 x=32、36。修复前两者又分别减去完整和一半推进量，得到 12、26。第三行显式 x=80 另起一块，end 对齐后的起点保持 60。

### 第 348 阶段 · 路径文字的长度基准与相对位移列表

textPath 在完成路径测量后调用共享样式长度解析器。startOffset 的百分比基准为实际路径长度，em 取 textPath 的字号，rem 取根字号，视口单位仍按初始视口解析。使用当前实例的样式链，字形所在的子 tspan 改变字号不影响路径起点。其他调用者继续使用归一化对角线作为默认百分比基准。

原来 startOffset 以固定字号 16 换算 em。三条路径均始于 4、长 80，字号分别为 40、24、32，偏移量依次为 0.5em、25% 加 0.5em、75% 减 0.5em。原起点 12、32、56 应为 24、36、48，第三行的最后一个字形原先越界消失。另以根字号 20、局部字号 40、路径起点 10 和长度 160 验证 25% + 1rem + 0.5em，首字形应位于 90。

x、y、dx、dy 中包含函数时按顶层逗号和空白拆分，保留 calc 内部的空格。普通数值列表沿用原有拆分与个数限制。第二行子 tspan 字号 40，dx 列表为 calc(1em - 36px), -4，两个字形在 36 的基础上先加 4，再推进 20 并减 4，最终起点为 40、56。

### 第 349 阶段 · textLength 的根字号与字体度量

textLength 的百分比仍取横排用户宽度或竖排用户高度。包含 rem 或 rlh 的表达式经实例祖先链解析，区分根和当前文字的字体。其他表达式复用文字片段的字体度量，ch 取数字 0 的推进量，cap 取大写高度。无效值、负值与零长度沿用原规则。

独立场景根字号 20、局部字号 40、宽度 200，所有文字从 x=8 开始。固定字体提供 10 单位的数字推进量和 0.7 em 的大写高度。3rem、4ch、2cap 和 calc(10% + 1rem) 的目标长度分别为 60、40、56、40。修复前末端坐标为 56、88、88、44，修复后为 68、48、64、48。最后一行同时调整字形和推进量，其他三行只调整间距。

### 第 350 阶段 · 文字坐标列表的根字号

x、y、dx、dy 和 textLength 共用字体长度解析。包含 rem 或 rlh 的表达式按当前实例祖先链取根度量，保留内联样式。其余字体单位沿用当前文字片段的度量。横纵百分比分别以用户视口宽高为基准，纯数值列表保留快速解析。

固定字体的推进量为 10，根字号 20，局部字号 40。首行 x 为 1rem，y 为 calc(1rem + 6px)，修复前起点 (40, 46)，修复后 (20, 26)。第二行从 x=8 开始，tspan 第二字增加 1rem，落点从 58 改为 38。第三行用 calc(.5em - .5rem) 和 1rem 平移，起点从 (8, 110) 改为 (18, 90)。另用 2ch 和 2cap 验证局部度量仍为 (20, 56)。

### 第 351 阶段 · 基线偏移与文字间距的根字号

baseline-shift 的长度值，以及本地声明的 letter-spacing、word-spacing 和 kerning，与字符坐标共用长度求值逻辑。表达式含 rem 或 rlh 时通过实例祖先链取根度量，混合表达式中的 em 仍取当前字号。继承的间距沿用声明处的计算结果，sub、super 仍按父字号计算，kerning 百分比保留用户视口归一化对角线基准。

独立场景根字号 20、局部字号 40，固定推进量 10。基线 46 上的 1rem 上移将前两个字放在 y=26，后续字回到 46。修复前前两个字落在 6。字距 calc(.5em - .5rem)、词距 1rem 和字偶距 .5rem 的附加距离分别为 10、20、10。三行均从 x=8 开始，末字从 18、68、38 修正为 28、48、28。词距平分到空格两侧，空格原点为 28。

### 第 352 阶段 · 相对字重与实例继承

文字根节点的初始字体请求使用默认字重。遇到 bolder 或 lighter 时，沿当前实例的样式祖先链依次取显式字重，由 CSS 字体解析器按父级已计算的字重求值。只继承的中间容器跳过，避免再次加重或减轻。内联文字保留 CSS 继承标记，直接交由 svgTextFont 处理无单位字号，避免因重建样式而重复应用父级相对字重。

独立场景检查传给排版器的字重。bold 下的 lighter、700 下的 bolder 经空容器继承、100 下的 bolder、900 的 use 实例下的 lighter、仅改字号的 tspan 继承 bolder，修复前分别为 100、700、700、100、900，修复后为 400、900、400、700、700。

### 第 353 阶段 · 文字字号的实例祖先与根字号

文字收集器以 16 为初始字号。此前它把容器继承下来的相对字号直接应用到初始值，内联字号的 rem 也固定以 16 换算。父组字号 20 时，文字的 200% 和父组下一级声明后传给文字的 2em 都只得到 32。实例字号 80 时，被引用文字的 50% 得到 8。根字号 20、文字字号 10 时，内联 2rem 得到 32。四项正确值均为 40。

文字根沿当前实例的样式链从外向内解析字号，只在声明处计算一次。根元素自身使用初始字号解析 rem，后续容器和文字片段共享已计算的根字号。相对字重与字号共用祖先遍历，内联片段继续使用父片段的计算字号。场景回归还覆盖零字号父组下显式恢复字号的文字。

### 第 354 阶段 · 横排 RTL 的文字锚点

文字布局沿坐标增大方向放置已塑形的字形。横排与竖排都要按文字块起点的 direction 解释 text-anchor。RTL 下 start 对应高坐标端，end 对应低坐标端，middle 不变。相对续排的 tspan 改变方向时不重新锚定整个文字块。锚点计算只平移已有字形，不改变字形顺序。

以每字推进 20 的 AA 为例，继承 RTL 的 start 位于 48，use 实例的 end 位于 8，middle 位于 28。修复前三行的字形原点分别为 (48,68)、(−32,−12)、(8,28)，修复后均为 (8,28)。

text-intro-02-b 与 text-intro-09-b 的三行混排文字指定了不同的 unicode-bidi 和 direction，但当前记录的字面与字形顺序仍完全相同。SVG 尚未把这些覆盖规则传入 HarfBuzz 的双向分段。后续要独立验证段落方向、强制方向与原文簇的映射，避免用反转字形数组代替双向排版。

### 第 355 阶段 · 横排文字的双向分段与方向覆盖

XML 展示属性和 CSS 样式中的 `unicode-bidi` 与 `direction` 在收集文字时共同确定塑形方向。横排根文字默认使用 LTR 段落，普通内联后代沿用外层双向上下文，`embed` 按当前方向开启分段，`bidi-override` 强制分段内的方向。锚点仍按文字块的 direction 计算。预测推进量、字距、textLength、路径拉伸与最终绘制使用同一方向参数。

SVGHBText 通过 GraphicsCoreHB 的 FontTables SPI 传入段落方向。普通模式由 ICU 解析双向层级，强制模式对整个片段使用同一层级。视觉索引决定各字体与脚本分段的顺序，段内由 HarfBuzz 按方向塑形。原文不插入控制字符，组合字符、字体回退和非零起点的子范围保留源簇索引。竖排和未指定方向的通用塑形入口不变。本阶段以塑形片段为界，未实现跨不同样式片段的整段重排、SVG 2 隔离模式或内嵌 SVG 字体自绘轮廓的双向重排。

独立场景用 AB、两个希伯来字母和 CD 验证源索引。普通 LTR 为 0 1 3 2 4 5，普通 RTL 为 4 5 3 2 0 1，强制 LTR 和 RTL 分别为正序和逆序。另测嵌套 tspan 继承覆盖、显式 embed 重设方向和组合字素范围。text-intro-02-b 与 text-intro-09-b 的三行分别验证 56 个字符的强制正序、强制逆序和普通 RTL 分段。逆序拉丁字母改变字偶距，中点对照按各行独立推进量设置。

### 第 356 阶段 · 跨样式片段与嵌套 tspan 的双向重排

横排文字先对齐字素簇，再按绝对 x/y、文字路径和书写方向轴划分定位块。颜色、字号、链接及普通 tspan 边界不结束双向上下文。多片段块在临时字符串中按祖先栈的公共前缀保留尚未退出的 embed 和 bidi-override，进入和退出时分别加入方向控制和 PDF（Pop Directional Formatting）字符。控制字符只传给 ICU，不进入原文、命中范围或无障碍文本。

GraphicsCoreHB 在整块上求解双向层级和视觉位置，按标量返回首个 UTF-16 单元的结果。SVG 在字素边界按层级分段，由 HarfBuzz 按层级奇偶确定段内方向。逻辑首段决定锚点，视觉首段接收绝对起笔坐标。字距与字偶距分配给视觉相邻的簇，textLength 先按原文确定作用域，再按视觉顺序分配间距并写回原簇。按视觉顺序定位后恢复 DOM 绘制顺序，保留内联效果组、原文范围和画刷归属。

修复前，四字希伯来文跨颜色边界仍按 0 1 2 3 定位，修复后为 3 2 1 0。拉丁字母包围的 RTL 片段为 0 3 2 1 4，强制 RTL 中嵌套 LTR embed 为 0 4 2 3 1 5。绝对坐标分隔的两组独立重排为 1 0 3 2。中间字母设置 8 单位字距时，原先两处 4 单位偏差已消除，内外层 textLength 分别为 40 和 90 的显式位置对照也通过。

该路径覆盖 HarfBuzz 横排定位块内的双向重排。仍按样式片段塑形，未合并跨样式的阿拉伯文连写或连字，也未扩展 SVG 2 隔离模式。竖排与未提供双向解析的自定义塑形器沿用原流程。

### 第 357 阶段 · 阿拉伯文跨样式连写与连字

第 356 阶段已恢复片段的视觉顺序，但单独塑形的三个 ب 在 Geeza Pro 下仍全部得到独立形 242，连续文本按视觉顺序为 245、244、243。嵌套 tspan 把 سلام 的 lam 和 alef 拆开后也从三个字形变成四个。只给 HarfBuzz 提供片段前后文的试验未能恢复该字体的连写字形，最终在 SVG 层对连续区间整体塑形，沿用原有 HarfBuzz 接口。

- 在同一横排定位块内，按逻辑顺序收集双向层级相同且无嵌入控制符分隔的片段。遇到绝对坐标、路径变化或显式 altGlyph 时断开。多片段区间含阿拉伯文基本区、补充区或扩展 A/B 区字符时进入连写处理。
- 字体、字号、语言、脚本、OpenType 特性、基线偏移、间距、链接和可见性等相容时，颜色变化不切断塑形。textLength 边界、片段起点的相对位移与旋转变化限制跨界连字。对于不相容的相邻片段，各侧最多借用一个完整字素簇参与塑形。若字形簇跨过不可合并的边界，移除对应侧上下文重试，至多塑形三次。每次计入场景预算。
- 依据实际字形簇移动片段边界。跨颜色的单个连字归属首个逻辑标量的画刷，其余字形保留各自颜色。按亲和方向分配边界插入点，保留原文范围、字体资源、字形偏移与推进量。测量、锚点、沿路径布局和绘制复用同一份塑形结果。空片段不参与定位。
- 独立场景对照连续文本和分段文本的字形、推进量及原点。覆盖跨字号连写、不同字号禁止合并 lam-alef、组合标记、ZWJ 与 ZWNJ、绝对定位和显式替换字形。altGlyph 用自定义字面核对 20 字号下的 12 单位推进量。

不对单个连字按字符切割着色。竖排和其他文字系统不在本阶段推广范围内。

### 第 358 阶段 · 横排字形簇的定位原点与组合标记

横排时，字形簇的推进起点与首个字形的绘制原点可以不同。以首字形的 x 坐标抵消塑形偏移，会把带定位偏移的标记对齐到笔尖，并将同簇的基字及插入点一起移错。第 357 阶段切分的文字片段还会保留整段的原始坐标，不能用片段内从零累计的宽度代替原始笔尖位置。

在字形簇的逻辑起点选择下游插入点，在逻辑终点选择上游插入点。取两者中较小的 x 作为视觉左边界，按字体缩放比例消除该边界的平移，保留 HarfBuzz 给出的字形相对偏移。字形与命中几何共用此变换。竖排和缺少完整边界插入点的提供器仍使用原有路径。

Geeza Pro 48 单位的 اللّغة 在连续文本和带颜色的 tspan 中均可复现。修复前一个字形的 x 为 203.609403，直接塑形后按右锚点 240 推导的 x 为 204.477396。修复后核对字形编号、全部横坐标、插入点位置与亲和方向。W3C 的 Amiri 与 Mplus 1p 对照进一步覆盖阿拉伯文和意第绪语的组合标记。

### 第 359 阶段 · 双向文字的首个视觉位移

横排 RTL 中，相对位移跟随字形簇重排。首个视觉簇的 dx 移动整段锚点，后续位移才计入锚点宽度。单段按塑形后的簇顺序度量，跨样式段按实际绘制顺序找到首个有映射的簇。锚点属性和绝对坐标仍由逻辑首段提供，textLength 的宽度累计与实际定位使用同一顺序。

以 x=100、居中、三个等宽希伯来字形为例，dx 列表 −3、6、9 重排为 9、6、−3，锚点移到 109，自然宽度为三倍推进量加 3。指定 textLength=72 后起点应为 73。原先排除逻辑首项导致起点为 67。连续文本和中间字形单独着色的 tspan 分别核对自然长度和指定长度下的三个字形位置。

### 第 360 阶段 · 文字容器的 xml:space 继承

文字收集从 text 节点开始，先沿场景实例的祖先链查找最近的 xml:space。与语言属性共用查找路径，两项分别取值。use 展开时继承宿主的设置，独立定义沿展开根以上的来源祖先继续查找。内联节点可用 preserve 保留空格或用 default 恢复折叠，退出节点后恢复父级状态。未声明或无效值沿用继承值，既有 CSS white-space 处理保持不变。

保留空格影响字符列表索引和锚点宽度，必须在塑形前处理。回归核对制表符转为空格、首尾空格、嵌套容器和 tspan 恢复默认、defs 祖先与 use 实例的作用域。修复前容器与实例的「 A  B 」被折叠成「A B」，嵌套片段的「 A B  C 」被折叠成「A B C」。

### 第 361 阶段 · 连字内部的相对位移与长度调整

字素簇对齐后，塑形仍可能将多个字符合为一个字形簇。若 dx 或 dy 落在该簇内部，在计算字距、textLength 和整段锚点之前，把这些位移累加到逻辑簇末尾的下一个字符，并清除内部位移，避免定位时再次累加。按源范围处理，保持视觉重排与字形映射不变。跨样式片段只转交给同一路径、同一书写方向且未重设绝对坐标的续排片段。无长度调整的单片段继续使用原定位步骤。

独立字体将 AA 合为一个字形，AAA 共两个 20 单位推进量。dx 列表 0、6、2 产生 8 单位间隔，dy 列表 0、3、−1 使第二个基线下移 2。目标长度 68、中心 48 时，spacing 的起点为 14 和 62，spacingAndGlyphs 以 (68−8)/40 放大字形，起点为 14 和 52。若后续 tspan 另设 x=80，保留该字符自己的 2 和 −1，验证起点 82 与基线 29。

### 第 362 阶段 · 引用路径的起始距离校准

textPath 通过 href 引用同一文档中的路径或基本图形时，读取目标的 pathLength。设应用图形变换后的实测长度为 L，声明的正长度为 P。先以 P 为百分比基数、用 textPath 自身字体解析 startOffset，再把结果除以 P 并乘以 L。这样纯百分比仍沿实测路径定位，混合表达式中的绝对长度才按比例换算。校准发生在闭合路径取模和字形定位之前，不改变字形推进量、字距或轮廓尺寸。内联 path 和无有效声明的引导线继续按实长定位。

零长度声明下，在百分比基数为零时先检查非百分比距离。非零距离没有有限起点，跳过该路径上的文字，避免无穷值进入采样和闭合路径取模。零偏移与纯百分比按实长解析。负数或非有限声明按缺省处理。此处只处理文字起始距离，未调整描边虚线。

### 第 363 阶段 · textPath 引导线的变换原点

引用同一文档内的路径或基本图形时，在目标的局部坐标系中解析 transform-box 和 transform-origin，再变换引导线、确定阅读方向并测量长度。view-box 以当前用户视口为基准。fill-box 与 content-box 采用填充几何，stroke-box 与 border-box 复用图形描边边界计算，计入端帽和连接。未指定原点时，框内偏移按 0 0 处理。平移与恒等变换无需计算参考盒。内联 path 不经过引用解析。

引导线原点和描边宽度中的字体单位取自被引用图形的样式祖先，不能借用文字实例的字号。文字自身的变换仍在外层应用，非缩放描边计算使用组合变换的线性部分。startOffset 继续按变换后的路径长度和声明的 pathLength 换算，不缩放字形。

### 第 364 阶段 · 文字定位中的行高单位

定位列表、基线偏移、字距与 textLength 解析 lh 时，若样式指定了非 normal 行高，沿 use 实例、文字和内联祖先取得行高度量，按节点缓存。继承的无单位倍数与当前字号相乘，显式长度保留其计算值。仅靠塑形字体无法恢复这些声明。默认行高仍使用字体度量，含根单位的表达式继续走原有祖先解析。

独立字体的字号为 40、推进量为 20。父组字号 20、行高倍数 2，子文字 1lh 为 80，因此 x=.25lh、y=36 和 baseline-shift=.125lh 得到 (20,26)。内联行高 50px 时，1.2lh 指定长度为 60，.2lh 上移 10。use 实例行高 32px 时，.5lh 起点为 16，.25lh 字距为 8。三行分别验证继承、内联覆盖和实例作用域。

### 第 365 阶段 · 文字根节点的 CSS 连字开关

构造 text 根字体时，保留层叠后的 font-variant-ligatures，与 font-feature-settings 一并交给 CSS 字体解析器。样式表、内联样式和 use 实例继承得到的开关都在塑形前生效。tspan 可用 normal 重置父级连字开关，显式 OpenType 特性在连字关键字之后应用。内嵌 SVG 字体据此决定是否合并字符，字形簇、推进量和锚点使用同一塑形结果。

合成字体中 A 推进 20，AA 连字推进 32。禁用常用连字、继承 none、内联重置、显式启用 liga、无效声明保留较早规则这五行，修复前都只有一个字形簇，修复后分别为 2、2、1、1、2。居中锚点为 48 时，分开绘制的起点为 28 和 48，连字的起点为 32。

### 第 366 阶段 · SVG 轮廓字体按字宽选面

同族 SVG 字体的 font-face 声明与文字请求共用 CSS 字宽解析规则。声明支持单个字宽关键字或百分比，省略和 all 按常规宽度处理。字宽进入选面缓存键，同一段文字中的不同字宽请求可分别选面。先比较字宽，再比较倾斜与字重。请求不超过 100% 时先向窄侧找，超过 100% 时先向宽侧找，同侧优先距离最近的字面。直接使用所选轮廓和推进量，不对字形额外缩放。

独立场景按常规、窄体、宽体顺序声明三种字面。字号 40，居中锚点 48。常规、semi-condensed 和 use 继承的 112.5% 分别应匹配 100%、75% 和 125%。修复前仅选中一个字面，推进量均为 20，起点均为 38。修复后选中三个字面，推进量为 20、12、28，起点为 38、42、34。

### 第 367 阶段 · SVG 轮廓字体横向字偶距

hkern 每一侧合并 g1/g2 的字形名列表和 u1/u2 的字符、U+ 码位或区间，只匹配已载入的字形。glyph-name 的多个别名指向同一字形。按文档顺序保留首个匹配的字偶，关闭 kern 时忽略字偶调整。沿用横排 ASCII 轮廓字体范围，先截取区间再展开，对区间访问和两侧去重后的字偶组合计费。缺字片段仍交回宿主塑形。

独立场景以 1000 单位的 em 和字号 40 绘制两个推进量各为 500 的字形。k 为 100、−100 和显式禁用 kern 的三行，修复前总推进量均为 40，修复后为 36、44、40。另用重叠选择器、字形别名和全 Unicode 区间验证优先级、范围限制及访问预算。

### 第 368 阶段 · 横排轮廓字体跨片段字偶距

单个 tspan 改变填色时，左右文字仍可共享同一个 hkern 字偶。双向重排确定视觉顺序后，逆序处理有字偶表的横排 SVG 轮廓字体，取后一片段实际塑形的首个字形编号，供前一片段的尾字形查询字偶表。调整计入尾字形推进量与末端插入点，锚点、textLength 和最终绘制共用塑形结果。两个片段仍分别保留来源区间和画刷。

仅连接视觉与逻辑次序均相邻、同路径且字体、字号、基线等满足原有连字兼容条件的片段。边界处的绝对 x 或 y 重定位、任一侧显式 baseline-shift（含 baseline 重置）、片段中的 dx、dy 或旋转、显式旧式 kerning、禁用 kern、替换字形、宿主字体回退和已有的连写塑形结果均阻断连接。此处只补字偶距，不跨画刷合并字形，也不改变 HarfBuzz 的塑形策略。

独立场景中 A 和 B 的自然推进量各为 20，AB 收紧 4，BA 放宽 4。分色前后应分别保持总宽 36 和 44。关闭字偶距后恢复到 40。绝对定位与字号切换各自验证分隔行为，spacingAndGlyphs 将 AB 的 36 单位宽度拉到 72 时两个字形均按 2 倍缩放。

### 第 369 阶段 · 文字装饰的根字号与声明处字号

text-decoration-thickness 与 text-underline-offset 中的 rem 取自当前 SVG 实例解析出的根字号。文字子树内的每一层装饰同时记录画刷来源和声明时的字号。显式颜色无需查找 SVG 画刷，仍保留该层字号。后代 tspan 改变字号时，已传播的 em 长度继续按声明处计算。百分比基数和自动字形度量仍取当前排版字号，来自文字子树外且没有字号记录的层沿用当前字号。

独立场景使用 32 的根字号和 16 的字形字号。普通文字及 use 实例指定 .125rem 的厚度和 .25rem 的偏移，父级装饰跨字号 tspan 指定 .125em 和 .25em。三条线原来厚度均为 2，中心为 20、52、84，修复后厚度均为 4，中心为 24、56、88。另将 32 与 20 两层显式颜色装饰传给字号 12 的叶节点，验证厚度分别为 4 和 2，偏移为 8 和 5。

### 第 370 阶段 · 显式颜色装饰线的字体度量与透明度

文字子树内的装饰层分别记录声明节点、声明时的字号和是否使用 SVG 画刷。显式指定装饰色时仍可按层找回声明节点的 fill-opacity 和 text-decoration-thickness。子 tspan 的填色透明度只影响自己的字形与自身声明的装饰。use 实例按该次层叠得到的样式求值。未记录声明节点的外部装饰层继续使用原有回退。

指定 from-font 后，显式颜色与普通实色画刷使用相同的轮廓字体装饰度量。测试字体每 em 为 1000 单位，underline-position 为 −300，underline-thickness 为 200。字号 20 时的下划线中心应低于基线 6，厚度为 4。修复前中心偏移为 2.5，厚度为 1.25。三个片段的装饰 Alpha 从错误的 1、0.5、1 恢复到 0.5、1、0.5。另用两层显式颜色和不透明叶节点验证各层独立保留 0.5、0.25 的透明度。

### 第 371 阶段 · 跨 tspan 的连续下划线描边

W3C text-deco-01-b 的第四行中，One、word 和 has 的字形画刷可不同，沿用的下划线仍由父 text 声明。若每段独立闭合再描边，片段交界会多出竖边。different 自行声明下划线，需要保留独立轮廓。

在一次文字布局内记录上一个水平下划线的声明节点、上下边、左右端点和背景命令位置。单层实线、纯色填充与描边、同一声明且共线连续时，延伸原背景命令的右端，保持装饰位于字形下方。绝对坐标重置、几何间隙、声明切换和行内合成组切换均中断续接。路径文字、多段基线和图案等仍按原有方式生成命令。场景测试检查三段合并后的四个顶点，并分别验证相对位移、独立透明度和中间片段重新声明的边界。

### 第 372 阶段 · 轮廓字体上划线度量与仅描边的连续装饰

SVG 轮廓字体按 units-per-em 归一化 overline-position 和 overline-thickness。位置从字体向上的坐标轴转换到文字基线坐标。描边带与指定 from-font 的上划线读取这两项度量。位置缺失时沿用基线上方 0.8 em，厚度缺失或非正时沿用 1/16 em，两项独立回退。显式 CSS 厚度优先。

按装饰线种类分别跟踪同一声明生成的水平背景轮廓，允许纯色描边配合空填充。即使同一层同时声明上下划线，子 tspan 只改变字形画刷时，两条线也能各自延伸，内部保持透明。沿用第 371 阶段的位置与合成组边界。删除线仍在字形之后绘制，不参与背景合并。

独立场景的基线为 48，字号 20，字体每 em 为 10 单位，上划线位置 10、下划线位置 −4、厚度均为 3。修复前每个片段各画两个闭合轮廓，上划线上缘为 31.375。修复后仅有两条横跨 [18,78] 的轮廓，上下划线分别覆盖 y=25…31 和 53…59。另测 from-font 度量齐全、厚度非法、位置缺失和两项均缺失。

### 第 373 阶段 · 跨 tspan 的前景删除线

同一声明的水平实色描边删除线跨越连续片段时，若逐段闭合，片段边界会出现多余的竖边。与上下划线不同，删除线需要覆盖整段字形。在第 372 阶段的几何与声明检查之外，仅当上一条删除线仍是命令流末项时才移除它，并在当前片段字形绘制后写入扩展轮廓，记录新的命令位置。这样不会移动中间的图形或组边界。多层装饰、曲线路径与多段基线继续分段处理。

独立轮廓字体每 em 为 10 单位，字号 20，基线 48，删除线位置 3，厚度 2。三个字形的推进量均为 20。修复前每个字形之后分别闭合 [18,38]、[38,58]、[58,78]。修复后在三个字形之后只生成一条 [18,78] × [40,44] 轮廓。独立透明度组使三段分别闭合，中间节点显式指定 x=38 时即使几何连续也从第二段重新起算。

### 第 374 阶段 · 逐字形执行先描边后填色

普通文字同时有填色和描边时，按 paint-order 中首个非 markers 操作决定字形内部顺序。先描边时将两支画刷保留在同一条 glyphs 命令中，使用 SVGTextLayout 的 MVG 专用 SPI 标志 strokeBeforeFill 传递顺序。保持整段塑形、簇映射与选区几何不变。默认顺序仍为先填色后描边。图案、非缩放描边轮廓和已扭曲为路径的文字沿用原有独立绘制流程。

独立场景使用每 em 为 10 单位、推进量为 3 的矩形字形。字号 30 时两个字形的原点为 (26,51) 和 (35,51)。修复前反向顺序生成整段描边、整段填色两条命令，导致前一字形的填色遮盖后一字形的左侧描边。修复后只生成一份双画刷布局。测试分别核对 markers stroke fill、stroke、fill stroke 和 normal 的顺序与布局数量。

### 第 375 阶段 · 非缩放文字描边的字形边界

对设置 non-scaling-stroke 的普通多字形文字，在提取用户空间轮廓时同步记录每个字形的结束下标。多个轮廓属于同一个字形时保留为一个区间。空白和位图字形保留空区间，位图的测量矩形不得参与描边。保留完整文字布局、命中几何和字形映射，通过 MVG 专用 SPI fixedGlyphStrokes 传递非缩放路径与下标，沿用 strokeBeforeFill 指定每个字形内的绘制顺序。单字形、图案画刷与已沿路径扭曲的轮廓沿用原流程。

独立场景将字号 15、每 em 为 10 单位的 A、空格、A 放大两倍。A 的推进量为 3，空格为 1。变换前两个方形轮廓起点为 (13,25.5) 和 (19,25.5)，结束下标为 5、5、10。默认顺序与先描边后填色均保留同一份布局和相同的轮廓边界。

### 第 376 阶段 · textPath 拉伸后的字形边界与叠绘

对 method="stretch" 的矢量文字，提取轮廓时按塑形顺序记录每个字形的路径结束下标。TextWarp 在变形和细分边的同时把下标换算为输出路径中的位置，空字形保留重复下标。每个字形可包含外轮廓和内孔，不能按 move 切分。变形仍使用同一份路径段预算。

整段测量路径继续用于画刷参考盒、命中与裁剪。非图案多字形绘制按换算后的下标切分，跳过空区间，每个字形按 paint-order 依次提交填色和描边，非缩放标记只传给描边。图案画刷继续使用原有的整体覆盖路径。

独立几何对照覆盖含内孔的 A、空格、A，检查两条 18 像素宽的路径各自保留两个轮廓与完整的无障碍标签。另用水平后向下转折的引导线 M26 51H50V120，两个字形推进量均为 30。第二个字形从转角后 6 单位开始，向上的字形轴转为向右。两条路径的包围盒左上角分别为 (26,33) 和 (50,57)，宽高均为 18。

### 第 377 阶段 · 拉伸路径文字的图案画刷与逐字形覆盖

第 376 阶段的整段图案蒙版会把相交的字形合为一次填充，还会让前一字形的描边盖住后一字形的填色。对 method="stretch" 的多字形路径，每种图案画刷按原文字段的参考盒准备一次图块，保留外部文档的资源归属。各字形按 paint-order 复用图块和映射，填色直接使用完整字形轮廓，描边单独生成 Alpha 蒙版。非缩放描边在设备空间计算描边范围后反投影，组透明度仍由外层统一应用。

独立场景用含内孔的 A、空格、A 验证 objectBoundingBox 图案。两条路径分别始于 x=26 和 38，宽度均为 18，各保留两个轮廓，图块实例和坐标映射相同。空格只贡献推进量，整段无障碍标签保持不变。

画刷透明度小于 1 时，将一个设备像素的边距通过世界变换的逆矩阵投影到本地，按两个轴的绝对分量之和扩展组边界，并按扩展后的范围计入预算。字形轮廓、图案原点和文字测量均不变。透明填色仍由轮廓直接限定覆盖，避免额外蒙版提前量化。

### 第 378 阶段 · 普通文字图案画刷的字形边界

普通 tspan 的图案填充原先把整段字形合成一张蒙版，再施加一次填色透明度。描边也按整段绘制，重叠区会出现前一字形的描边盖住后一字形填色的情况。

遇到图案引用或上下文画刷时，轮廓提取保留字形结束下标。画刷解析为图案且所有轮廓均为矢量时，同时有填色与描边或画刷透明度小于 1 的多字形片段沿用拉伸文字的逐字形绘制顺序，复用声明处的参考盒和图块。空格只推进位置，内孔随所属轮廓一起绘制。含位图字形的片段仍使用原有字形蒙版，非缩放描边的矢量下标不能用来切分包含位图占位框的测量路径。

单一画刷且画刷透明度为 1 时保留整段字形蒙版，避免改变字形光栅化。独立场景以 tspan 显式定位 A、空格、A，填色透明度为 0.5。修复前只产生宽 30 的图案矩形，修复后两字形起点为 26、38，宽度各 18，各含两个轮廓，共用同一图块实例和映射。无障碍标签仍保留完整文字。

### 第 379 阶段 · 普通文字单画刷的图块透明度

第 378 阶段只检查文字自身的 fill-opacity 或 stroke-opacity。即使该值为 1，图块内的半透明填色也会让重叠字形需要分别叠绘。

对仅有一个图案画刷的多字形矢量片段，先按整段映射准备图块。复用矩形图案分析，在 4096 的工作量上限内检查裁切后的不透明矩形是否互不重叠且面积之和等于图块面积。只有能确认完全不透明时才合用字形蒙版。半透明内容、留白、复杂图形或分析预算不足时逐字形绘制。两条路径都复用已准备的图块，不重复展开资源。位图字形仍保留原有字形蒙版。

场景对照分别覆盖填满图块的半透明矩形、只填半个图块的不透明矩形和完全不透明图块。前两例保留两个带内孔的轮廓字形及共用映射，后一例保留填色与描边各自的整段字形蒙版。

### 第 380 阶段 · W3C 字体环境与选面验证

测试环境补充 Arial、Courier New、Georgia、Times New Roman、Verdana 的常规、粗体、斜体与粗斜体，以及本机可用的 Impact、Tahoma、Arial Unicode MS 和 ArialHB 字体集合。沿用 SVG 内嵌字体、字体族列表和 HarfBuzz 缺字回退。缺少的文件不注册，不用别名冒充缺失的字面，不随仓库分发系统字体。此范围仅用于测试，生产字体发现逻辑不变。

text-fonts-01-t 将显式列表与通用字体族分开检查，按选中字面独立塑形，核对字形、推进量、位置及末尾缺字回退。text-intro-02-b 对 RTL 和方向覆盖按可用字体单独计算文本宽度并核查锚点。固定字体配置保留原有对照。字体环境影响图形用例中的标注和文字蒙版，例如 masking-path-04-b 使用 Impact 后均差从 23.552 降至 4.915，仍有差异。不能仅凭该变化将余差归为蒙版算法错误。

指定字体配置下，text-fonts-01-t 的“画像”回退到 M PLUS 1p，字形编号分别为 5864 和 3291。text-fonts-202-t 中的 ZalamanderCaps 不可用，后备 serif 解析为 Noto Serif。两端各 41 份文字场景共 7085 条字形记录，未观察到编号 0。这项检查不覆盖未导出文字场景的用例，也不能用来证明所有首选字体均已命中。

### 第 381 阶段 · 文档字面与逐字符回退

text-intro-09-b 指定的 Heb.svg 含完整的 56 个标量所需的字形。原先仅接收 ASCII，缺任一希伯来字母就使整段退回宿主。现在允许简单希伯来字母，仍检查声明的 unicode-range，并把 hkern 范围截到支持的区间后计费。带附标或要求上下文塑形而不能完整覆盖的片段仍交给宿主。普通混排用宿主解析的视觉槽和嵌入级别排列字形簇，方向覆盖按指定方向处理，保留逻辑源范围并交换 RTL 簇的首尾插入点。三种方向的字形次序与 53188 字体单位的总推进量分别核查。参考图页脚为修订版 1.3，测试源为 1.7，正文使用的字形外观也不同。实际用上文档字体后均差由 3.7504 升至 4.1234，仍计为差异。

SVGFontTrace 通过 Testing SPI 在定位后观察可见文字，跳过 use 的几何预计算。按片段和 Unicode 标量偏移保留字形簇范围、请求字体列表、实际字面名称和簇内全部字形编号。连字的多个标量共享同一簇，不把标量行数当成独立字形数。SVG 轮廓、首选、列表后备、通用族与列表外回退分别统计。编号为零或空字形簇单列。诊断只描述进入布局的文本，不证明隐藏、未选中或被忽略的源字符全部可用。

### 第 382 阶段 · 文字验收边界

逐项记录见 [19 项文字判据](../../Tests/w3c-svg11-text-criteria.json)。text-intro-04-t 的七行分别按 17 或 15 单位字号直接塑形，核对文本、字形、坐标、非空行和局部重放 RGBA 与 Alpha，保留意第绪语组合标记局部检查。text-fonts-01-t 的六组“画像”均有两个不同的非零字形。text-altglyph-01-b 核对笑弧、皱眉和 SS 连字的 45 单位推进。text-text-11-t 的四组正交变换与手算矩阵整图一致。

- text-intro-03-b 的中日文方向正确。第二列使用 Arial Unicode MS，末字原点 y 约 393，超出 360 高的视口。官方白底图也截断，不能证明文字完整可见。
- text-path-01-b 的粉色 Te 已偏离路径，直线段起点 x 为 212。条款另要求匹配参考图，继续保留差异。
- text-spacing-01-b 正文使用无单位 .3 和 3。条款写作 .3em 和 3em，字号 8 时相当于 2.4 和 24。按源文件的显式定位对照通过，条款冲突仍单列。

### 第 383 阶段 · W3C 1.1 缺省版本与图形验收

W3C 1.1 套件部分 SVG 根元素省略版本。场景、像素及定位对照通过 Testing SPI 为套件入口指定 1.1 缺省值。解析后只在根节点记录有效版本，不添加 XML 属性，不影响属性选择器。显式版本优先。普通无版本入口仍使用新版语义。渐变、缺失滤镜、currentColor 及文字共用有效版本。非零 fr 双圆模型仍可用。

pservers-grad-21-b 的第二、三组焦点原本落在终止圆外，造成椭圆外的锥形填充。按 1.1 在渐变空间约束焦点后，120×90 图框的 20% 半径映射到 24×18。三组左右渐变对应区域逐字节相同，椭圆描边外至绿色参考框内没有多余 Alpha。检查还覆盖显式 2.0 和非零 fr。

[39 项图形判据与归因](../../Tests/w3c-svg11-graphics-criteria.json) 区分透明底、条件选择、字体与版本标记、重采样以及未解决的边缘差异。struct-group-03-t 两行内区逐字节一致，painting-marker-04-f 上排无标记、下排 26 个。coords-viewattr-03-b 六个形状的非透明轮廓一致，painting-marker-03-f 两排各 26 个蓝色标记，但平移后前者仍有边缘舍入差，后者有 12 个边缘像素差一个通道单位，均保留待核查。filters-overview-01-b 的画刷模糊边缘以及 masking-path-07-b、paths-data-19-f 的残余红色需要进一步分离采样与合成影响。

### 第 384 阶段 · SVG 1.1 画刷模糊的输入边界

[SVG 1.1 滤镜原语子区域](https://www.w3.org/TR/SVG11/filters.html#FilterPrimitiveSubRegion) 同时约束原语输入和输出。对直接以 FillPaint 或 StrokePaint 为输入的非零高斯模糊，单原语和多原语共用独立输入层。画刷仅绘制到原语子区域与滤镜区域的交集，卷积核扩展区保留透明黑，卷积后再裁切输出。分数像素的输入覆盖率参与卷积，输出覆盖率乘在卷积结果上。新版 SVG 仍允许画刷向输出区域外扩展采样。

filters-overview-01-b 中三个圆的几何包围盒为 86×75，四边扩展 20% 后横向区间为 [317.8, 438.2]，上下两块面板纵向区间分别为 [45, 150] 和 [180, 285]。两种输入均为透明度 0.6 的蓝色。按实际 in 属性验证两者，另以不同填色、描边的显式子区域验证画刷选择和命名结果回读。

### 第 385 阶段 · 嵌套视口的图形一致性

coords-viewattr-03-b 的官方判据要求六个浅蓝图形相同。三种 viewBox 分隔符与两种 overflow 模式均将 200×200 用户空间映射到 100×100 像素，图形与视口边缘之间有足够空隙。独立对照从每个 80×80 图形的左上角起算。第一条二次曲线满足 √x + √(80−y) = √80，中心反射得到另一条边，水平反射得到第二个透镜。将两透镜与 |x−40| + |y−40| < 30 的菱形按奇偶规则组合，验证 4456 个远离轮廓的像素为浅蓝或透明。菱形斜边的半像素描边在指定像素覆盖 1/16，黑色覆盖后 Alpha 仍为 255。

边界和尖角也纳入六块 90×90 RGBA 完整对照，不含外部说明文字。另对右下图形做非瓦片对齐的局部重放。按官方判据验收与整页固定 PNG 分开记录。

### 第 386 阶段 · 标记简写和分项属性的逐像素验收

painting-marker-03-f 的两行几何相同，第二行下移 130 像素。第一行通过样式表指定 marker，第二行分别指定 marker-start、marker-mid 和 marker-end。按官方判据核对每行 26 个独立顶点的 royalblue 中心（65,105,225,255），并比较含抗锯齿边缘的两块 370×90 预乘 RGBA。painting-marker-04-f 的上排仍无蓝色标记，下排有 26 个。两项整页固定 PNG 判定与图形验收分开保留。

第一行两段斜边的直线方程分别为 4x+y=1200 和 4x+y=1360。取 (274,103) 与 (306,135) 起沿 (−1,4) 各三点，金色填充面积分别为 7/8 和 1/8。半线宽为 0.5 时，等高处描边边界与中心线的水平距离为 √17/8，黑色描边覆盖率为 (1+√17)/8。用填充面积乘未被描边覆盖的比例得到可见金色，叠加黑色覆盖率得到 Alpha。两组预乘 RGBA 应分别为 (80,68,0,244) 和 (11,10,0,175)。上下两行均以整数值精确断言。

### 第 387 阶段 · 渐变插值和边界覆盖率分开验收

painting-render-01-b 的三个色带均宽 300，色标位于 0、0.33、0.66、1。默认与 sRGB 两条色带的内部必须完全相同。第三条按 99、99、102 个用户单位分段，在像素中心用双精度插值白、蓝、红、黄，再按 sRGB 传递函数编码。排除黑色描边、竖线和颜色标记后，逐字节核对 10992 个预乘 RGBA 像素，另对包含这些边界的 312×90 区域核对局部重放。

独立色带对照不替代整页判定。以 (139,250) 和 (140,250) 为例，x=140 的单位宽黑线各覆盖半个像素，Metal 的蓝通道均为 127，官方 PNG 分别为 255 和 0。保留非标签区的描边差异和 pending 状态。

### 第 388 阶段 · PngSuite 图标的独立像素对照

struct-image-13-f、14-f、15-f 分别有 15、15、18 个有效 PNG 引用，不计末尾注释中的目录占位。480×360 的 viewBox 在 480×361、481×361、482×360 的画布中等比居中，分别引入半像素纵移、481/480 倍缩放加 0.125 像素纵移和一像素横移。对非交错、Adam7 交错和带背景色声明的 16 位 PNG，取绿色条纹间的透明区域，将设备像素中心逆映射到源图，用独立的原始样本计算四邻点预乘 RGBA 再插值。整页 PNG 与局部像素判据分开记录。

### 第 389 阶段 · 径向渐变的解析像素对照

pservers-grad-11-b 的两个矩形分别按中心 (75,100)、半径 130 和中心 (295,100)、半径 150 求像素中心到圆心的距离。距离除以半径并限制到 [0,1] 后，在 sRGB 端点间直接插值。第二个矩形的 40 单位描边在两侧各占 20，扣除 130×60 的透明内孔，得到 21600 个描边像素。逐字节对照覆盖左侧 29400 个填充像素、右侧描边和内孔。保留文字及整页参考图差异。

pservers-grad-06-b 的 45° 斜切与平移按逆序还原。像素 (x,y) 对应的局部坐标为 (x−y−85,y−154.5)，半径 60。独立对照检查 440×50 个像素的黑到橙色插值。两例均用非瓦片对齐的局部重放与整图裁切比较。

### 第 390 阶段 · 线性渐变文字和备用描边的独立对照

pservers-grad-08-b 中 Blocky 字母 G 的竖干占字面横坐标 40 至 190，单位为千分之一 em。以 x=20 为起点，字号 68 时填充区间为 [22.72,32.92]。字号 55、描边宽 3 时两条描边为 [20.7,23.7] 和 [28.95,31.95]。把边界投影到设备单精度坐标后，以双精度计算各区间与像素的相交长度之和 c。取 t=(x+0.5−10)/430，分别舍入 255c 乘以 (0,t,1−t,1) 的四个分量，避免先量化 Alpha。填充与描边两行各选一个非瓦片对齐区域验证局部重放。竖干对照通过不代表整页相同，官方 PNG 和当前 SVG 的页脚修订号分别为 1.10 和 1.13。

pservers-grad-17-b 和 pservers-grad-20-b 分别检查两侧斜线，右侧先扣除 230 的平移。两端横坐标为 71 和 173，每条斜线内部取 490 点核对灰度及 Alpha，另检查三处退化描边左侧为绿色、右侧透明。仅更新这两例与 08 的实际输出摘要，保留原有验收判定。

### 第 391 阶段 · 透明径向渐变和条纹背景的独立对照

pservers-grad-13-b 的 16 个实例都在 100 × 60 的参考盒中绘制。按像素中心还原归一化坐标，圆心为 (0.1,0.1)，半径为 0.75。按 SVG 1.1 将圆外焦点投影到圆周。令 d 为圆心指向校正焦点的向量，p 为焦点指向采样点的向量，解 |p + td|² = (0.75t)²。圆周焦点采用线性方程，朝外无交点时取透明末色。

两端为透明黑，中间为不透明深蓝。令 h = max(0, 1 − |2t − 1|)，渐变的直通蓝通道为 139h，预乘后为 139h²。条纹背景不透明，所以最终 RGBA 为 ((1−h)R, (1−h)G, (1−h)B + 139h², 255)。使用独立双精度计算，在每个实例的第 15、30、45 行避开黑色细描边，逐字节检查 3744 点。另在透明底上以双色和三色渐变检查输出 Alpha，避免不透明背景掩盖预乘错误。

### 第 392 阶段 · 近圆周与圆周焦点的像素对照

pservers-grad-13-b 仍按 SVG 1.1 约束焦点。右列前两行的焦点距圆心略小于 0.75，按二次方程求根。右列后两行和底行第三列的焦点位于圆外，投影后按一次方程求根。为这五组检查条纹内部全部 58 行，其余十一组沿用三条扫描线。独立检查从 3744 点扩大到 24204 点，原有坐标全部保留。另对全部 72384 个内部点进行诊断，保留整页 PNG 差异。

struct-use-05-b 的右下矩形引用外部 svgRef1.svg。按 (240,175) 和 239 × 125 还原归一化坐标，以 (0.15,0.15) 为焦点、(0.5,0.5) 为圆心、0.5 为半径，在橙、黑、金、黑、橙五个色标间按 sRGB 插值。排除右侧受测试框覆盖的一列，独立诊断覆盖 29750 点。

### 第 393 阶段 · 同心径向渐变的独立像素对照

styling-inherit-01-b 的两个矩形均为 180 × 120，默认径向渐变映射到半轴 90、60 的椭圆。以 (130,80) 和 (130,220) 为圆心，按像素中心的归一化距离在黄、中间色、白三个色标间插值。上方中间色由 inherit 得到绿色 (0,128,0)，下方由 currentColor 得到深红 (119,0,0)。独立检查 43200 点的 RGBA，并在 (33,103) 重放 192 × 90 区域，覆盖两块渐变及中间空隙。

pservers-grad-05-b 的下方渐变以 (240,210) 为圆心，半径 220。避开背景文字，取 x 为 20 至 69、415 至 459，y 为 150 至 229。按六个色标的直通颜色与 Alpha 分别插值，再预乘。7600 点的独立诊断由 5 处偏差降至 2 处，剩余 (47,171) 和 (432,171) 的红蓝通道各差 1 级，Alpha 正确。保留原有参考图判定。

### 第 394 阶段 · 棋盘位移与蓝色覆盖层的独立对照

filters-displace-01-f 的两张线性位移图各有 128 × 128 个采样点。按原始 R、G 通道计算偏移，以 8 像素方格独立做双线性插值。上排以局部 (64,64) 为中心旋转边长 64 的正方形 20°，按像素边界裁切四边形，以多边形面积乘 0.5 得到蓝色覆盖层的有效不透明度，再做预乘合成。补入此前跳过的 4348 点后，整块 RGB 各通道最大误差为 1，Alpha 全部一致。

下排整块 RGBA 完全一致。以纹素中心为整数，中央四点在两轴的采样坐标均跨过 63.5 的棋盘边界，灰度分别为 135、104、104、255。该对照验证了输入映射和合成，不能证明固定 PNG 使用了同一重采样规则。保留原验收结论和阈值。

### 第 395 阶段 · 分量传递与矩形边缘覆盖率

当单个无描边矩形的路径与滤镜区域完全一致，且唯一原语为直接作用于原图、Alpha 函数为 identity 的 feComponentTransfer 时，矩形自身已经给出边缘覆盖率。输入、输出各再裁切一次会使覆盖率从 c 变成 c³。场景构建在核对输入裁剪区域、路径和滤镜步骤后标记原图无需再裁，输出已带覆盖率。独立的 clipPath、蒙版和组透明度仍由原有流程处理。对于较小子区域、其他输入、改变 Alpha 的函数或多步滤镜，保留原裁剪逻辑。

filters-comptran-01-b 的嵌套视口按 5/7 缩放。首行上缘位于 y=12+1/7，完整列上首个像素的 Alpha 应为 round(255×6/7)=219，重复裁剪时为 160。对四条色带分别按像素与矩形交集面积、线性 RGB 分量函数及预乘规则计算 48555 个 RGBA 样本。修复后 Alpha 全部一致，RGB 最大误差为 1。另以半透明红矩形将绿色通道改为 1，验证分数像素边缘、角点、透明背景与局部重放。

### 第 396 阶段 · filters-color-01-b 全色带与测试外框的独立对照

内嵌视口将五条矩形映射到 x ∈ [19.6,460.4]、y ∈ [16.6+58k,39.8+58k]，k 从 0 到 4。按像素中心反算渐变位置，首尾延展到端点色，按像素与矩形的交集面积计算预乘输出。五条色带共 53040 个像素，原先灰度矩阵有 33 点通道误差超过 1。修复后五条色带峰值依次为 0、1、1、0、1。

另核对剩余 17 项的外框。14 项为 480 × 360 画布，其中 13 项的测试框均有 3344 个超差像素。以中心线矩形 (1,1,478,358) 向内外各扩半个像素，用外矩形覆盖面积减内矩形覆盖面积，所得 Alpha 与这 13 项的绘制值偏差均不超过 1。固定图在直边采用整像素落点，例如 (0,100)、(1,100) 的 Alpha 分别为 0 和 255，而面积覆盖的结果均为 128。该诊断不排除外框，也不替代官方 PNG 验收。

### 第 397 阶段 · filters-blend-01-b 半透明正片叠底

七条色带位于 x ∈ [90,450)，背景位图覆盖 [120,420)。在两侧透明区域各取 30 列，逐点核查 12600 个预乘 RGBA。中间两条的联合 Alpha 为 1 − (1 − 0.5)² = 0.75，按 255 量化为 191。修复前 3600 点中 3540 点为 192，其余 60 点为 191。修复后两条色带分别为 (0,117,117,191) 和 (117,191,0,191)，与独立计算完全一致。固定图这 3600 点的 Alpha 均为 192。

另从内嵌 100 × 1 索引 PNG 的调色板与 gAMA 45000 重建底色，按三倍放大权重、线性混合、元素透明度和背景叠绘复核七条完整色带、组内间隙和顶部底色，共 84240 点，RGB 最大误差 1，Alpha 最大误差 0。固定 PNG 的整图均差由 2.496810 升至 2.523459，Alpha 均差由 9.113281 升至 9.133767，超差比例仍为 6.096065%。保留 pending，更新实际输出摘要，官方图和阈值不变。

### 第 398 阶段 · paths-data-19-f 的路径重复命令与无红色验收

场景保留 32 条宽度为 3 的路径，逐对验证 H、V、L、C、S、Q、T、A 绝对及相对命令与省略重复命令的结果相同。像素检查覆盖六组直线的 1440 个像素，另对 C、S、Q 用多项式独立取 372 个中心线点，对 T 检查 200 个竖线点，对 A 按端点间距修正半径后检查 128 个圆周点，要求全部不透明，防止空图通过。最后检查整页 172800 个像素的预乘红通道。

官方 passCriteria 要求页面看不到红色。第 397 阶段有 6764 个非零红通道像素，本阶段为 0。固定 PNG 自身有 5562 个非零红通道像素。整图均差从 2.073291 降至 1.968168，超差像素从 10051 增至 10352，固定 PNG 仍为 difference。仅按官方无红色判据记录 pass，并绑定核查后的实际输出摘要。保留参考图、整图统计及原阈值。

### 第 399 阶段 · masking-path-07-b 子节点裁剪与整体裁剪

两块画布的局部原点为 (20,70) 与 (250,70)。令 P 为 [10,110] 两轴方框扣除 [50,90] 两轴内孔，A、B 分别为以 (100,100)、(150,150) 为心的半径 50 圆。左图应为 P ∪ (A ∩ B)，右图应为 A ∩ (P ∪ B)。用像素中心和圆心距独立判断，避开轮廓两像素后逐点核对蓝色、灰色及透明棋盘。左图分别为 7380、13264、13372 点，右图分别为 2340、15892、15784 点，合计 68032 点。

另取八个边界点验证黑色轮廓，整页检查红绿通道相等，两个黑框外只允许中性色。这些检查覆盖抗锯齿边缘。官方判据要求无红色、无越界、左右形状与描边正确。按该判据记录 pass，同时保留 PNG 的 difference 记录与原阈值。

### 第 400 阶段 · pservers-grad-08-b 的渐变填字与空心描边

官方判据要求第一行由蓝到青柠绿填充，第二行无填充，仅用同方向渐变描边。直接读取固定 Blocky.svg 的字形轮廓和推进量，跳过文字布局和字体选择。每个点按 x = 20 + (累计推进量 + 字形横坐标) × 字号 / 1000、y = 基线 − 字形纵坐标 × 字号 / 1000 展开。保留父级纵向 1.5 倍变换，描边宽 3 不参与字号缩放。两行显式路径替换文字后整页 RGBA 逐字节相同。

第二行 G 的左竖笔中心 x = 22.2，上横笔中心 y = 182.25。横竖边共 526 个 Alpha 采样点与面积计算相差至多半个量化单位。固定 PNG 在同一批位置的横纵平均绝对偏差分别为 39.27、25.49，将理论边界各平移正半像素后降为 0.038、0.05。仅用于归因，实际绘制仍按文档坐标。描边行 y ∈ [170,245)、x ∈ [3,477) 的 6842 个超差像素中 6841 个 Alpha 超差。按官方判据验收，保留 PNG 差异和原 RGBA 摘要。

### 第 401 阶段 · pservers-grad-11-b 的四组径向渐变

按文档和官方判据分别核对矩形填色、矩形描边、文字填色与文字描边。右上矩形的 40 单位描边占据 [230,440] × [10,150] 扣除 [270,400] × [50,110] 内孔。对 x = 229…441、y = 9…151 的像素取单位方格与两矩形的相交面积之差，Metal Alpha 完全相同。固定 PNG 有 1080 个 Alpha 超差点，最大偏差 191。仅在诊断中将两矩形向右下各移 0.5 后，固定 PNG 与理论 Alpha 最大偏差为 0.5。保留原图、原坐标与原阈值。

下方两行用独立 SVG 重建 Arial 字形覆盖率。第一行字号 50、基线 210、纯白填充，第二行字号 45、基线 270、无填充、白色描边宽 2。对照共享字体与 Metal 栅格器，隔离画刷对覆盖率的影响，不能据此证明字体轮廓与参考图相同。颜色由像素中心到 (225,180) 或 (225,245) 的距离除以 90 后截到 1 得到 t。填色为 (255t,102+153t,0)，描边为 (221t,102t,221t)。采用 SVG 色标与官方判据，忽略图内旧标签对颜色的误述。

### 第 402 阶段 · painting-render-01-b 的色带和标记

按 SVG 色标 0、0.33、0.66、1 将 300 单位色带分为 99、99、102 三段。默认和 sRGB 在编码值上插值，linearRGB 在线性光空间插值后按 sRGB 传递函数编码。独立按像素方格与矩形交集计算边框和中点方块的内外面积，圆标取圆盘积分，全部按文档顺序用预乘色逐层合成。对每行 310×57 区域检查 RGBA，非圆标区按最近整数检查，允许恰为半整数时向任一侧舍入。圆标区另按独立积分检查每通道误差不超过 1。保留原有 linearRGB 内部逐字节检查及固定 PNG 门限。

三行共 53010 点通过独立对照，三处局部重放与整图裁切逐字节一致。默认与 sRGB 整个色带及标记相同，linearRGB 色带不同，符合官方判据。仅更新已核查输出的 RGBA 摘要与判定，固定 PNG 仍记为差异，均差从 2.558262 变为 2.558505。未更改参考图、像素阈值或匹配基线。

### 第 403 阶段 · filters-displace-01-f 的旋转与球面格点

官方测试要求按线性值读取两张 gAMA=1 的 PNG。两行左侧棋盘与中间位移图各检查标签上方 128×97 个像素，合计 49664 点。左侧按 8 像素棋盘计算，中央按线性分量转 sRGB 显示。上排结果用整数格点 (x−64,y−64) 逆旋转 20°，对差向量的每个分量 d 计算 floor(255×(0.5+d/64))。两通道 32768 个字节均与 PNG 相同，说明位移方向与蓝框的旋转一致。保留蓝框与单位方格相交面积及半透明叠绘的独立检查。

下排结果中中央四点的 RG 依行序为 (129,129)、(127,129)、(129,127)、(128,128)。以像素中心编号，棋盘分界在 63.5。将映射坐标与分界的距离放大 510 倍，得到 (−63,−63)、(191,−63)、(−63,191)、(319,319)。两轴均在中央相邻采样点之间换号。把各分量限于 ±255 后，用 (255²+dx×dy)/510 四舍五入得到灰度 135、104、104、255。四点分属棋盘四象限，Alpha 均为 255。

格点判断以原始分辨率中央四采样点为依据。若在四点间双线性重建位移场，对角线上满足 128t²+254t−63=0 的交点在 t≈0.223，较几何中心沿两轴各偏约 −0.277 像素。这是输入图的离散取值所致，不能将其描述为连续坐标严格相等，也不据此给渲染器追加半像素补偿。

### 第 404 阶段 · PNG 图标的透明背景与颜色

struct-image-13-f、14-f、15-f 分别检查 15 个非交错图标、15 个 Adam7 图标与 18 个含透明色或背景提示的图标。按源文件恢复扫描行、调色板和 tRNS，忽略 bKGD 对透明像素的背景建议。以 480×360 用户空间等比居中映射到 480×361、481×361、482×360，按设备像素中心反算双线性权重。图框覆盖率乘预乘 RGBA，按源覆盖合成绿色条纹，最右侧再计入外框。固定 PNG 已合成白底，透明画布直接逐通道比较会把空白区也计为差异。

检查全部 48 个图标的 50607 个覆盖像素。修复前 8 个图标共 266 个像素至少一通道偏离独立计算超过 1，修复后为 0。结合白底视觉对照和条纹间隙处的严格 RGBA 采样，三项按图标显示判据通过。保留固定 PNG 差异与单独的整图摘要检查。

### 第 405 阶段 · filters-morph-01-f 的星形与分数边缘

复核 8 个待验收非文字用例。filters-blend-01-b、filters-color-01-b 继续按原色带与外框对照，filters-turb-01-f 保留噪声纹理差异，filters-light-02-f 保留白底下的弧线可见性问题。masking-path-04-b 的 Impact 轮廓、pservers-grad-13-b 的焦点条纹及 painting-render-02-b 的线性合成分别保留原判据。线性合成的并行改动不参与本次验收。

filters-morph-01-f 将星形十个顶点转成绝对坐标，用相邻边单位法线求出距离为 ±3.58555 的两条斜接轮廓。以像素方框逐边裁切多边形，外面积减内面积为覆盖率。在避开黄色螺旋、绿色椭圆与右侧滤镜边界的两个窗口，直接取正方形邻域极值。单色橙色描边各通道随覆盖率单调变化，按 (255,128,0,255) 乘极值后舍入。腐蚀半径 1、2 和膨胀半径 1、3 各检查 1161 点。Metal 与独立计算全部相同，固定图在四组中分别有 147、153、125、101 点至少一个通道相差超过 1。局部几何吻合不足以确认整页通过，继续保留待验收。

### 第 406 阶段 · filters-morph-01-f 螺旋与矩形交叠

两个目标像素 (83,167)、(340,165) 分别撤销 (35,159)、(290,159) 的平移。半径 1 与 3 的膨胀邻域在源图中分别覆盖 x=47…49、47…53，底行都是 y=9。蓝框上边从 13.539 − 7.1711/2 = 9.95345 开始，只有底行贡献蓝色。黄色螺旋的第三段三次曲线从 (39.942,36.68) 经 (39.942,18.402)、(54.526,3.585) 到 (72.518,3.585)。用导数的右法线偏移半个描边宽度，按横坐标二分求交，在每列用 512 条竖向切片积分。

蓝通道最大值来自 (47,9)。黄色未覆盖比例约 0.957617，乘以蓝框覆盖率 0.04655 得预乘蓝色 0.044577。源覆盖合成后的 Alpha 约 0.086960。先除以该 Alpha，将直通蓝色转到线性 RGB 后再预乘。邻域内还有完全不透明的黄色，提供红、绿和 Alpha 的最大值。按输出 Alpha 1 转回 sRGB，蓝色为 38.292，预期两点均为 (255,255,38,255)。固定 PNG 两点的蓝色为 26。保留整页差异和原判据。

### 第 407 阶段 · masking-path-04-b 图像采样与字形裁剪分离

同一张 bluesquidj.png 在上图从 410×160 缩至 410×140，下图按原尺寸绘制并用 Impact 字形裁剪。上图以图内坐标计，第 0–27 和 122–139 行避开黄色文字。源行中心坐标为 (16y+1)/14，取商 j、余数 r，按 ((14-r)·C[j]+r·C[j+1]+7) 整除 14 对照四通道。修复前 18,860 点中 600 点相差一级，修复后全部精确一致。下图在修订文字之前取 410×130 区域，用实际 Alpha 反查原图预乘颜色，52,827 点完全一致，473 点相差一级。这项检查只能验证采样与预乘关系，不能独立证明字形覆盖率正确。

官方只允许标签文字存在差异。Clip Test 同时用作裁剪几何，不能按标签豁免，继续保留 pending。其余七项复核中，blend、color、morph 和 grad-13 的既有独立采样保持通过，light 高光可见性和 turb 纹理差异仍待复核，painting-render-02 的线性合成另行处理。

### 第 408 阶段 · filters-turb-01-f 的采样位置和倍频层数

六块 100×75 噪声按 SVG 的频率、层数和类型，用独立双精度随机序列、梯度、平滑插值、线性 RGB 转换及 Alpha 预乘逐通道复算。按像素中心采样，Metal 与双精度结果的差异从 19 个通道降到 1 个。仅第二块页面坐标 (177,99) 的绿色通道为 15，双精度值 15.5000027524 舍入为 16。全部 45,000 个 Alpha 一致。增加总偏差通道数不超过 1 且 Alpha 全相等的检查，保留原有逐块峰值检查。

用相同算法对官方 PNG 分别试算像素左上角、中心和右下角。六块各自的 RGB 与 Alpha 均差都在左上角最小。下表为 RGB 三通道均差和 Alpha 均差，单位为八位通道值，直接比较未取整的理论值和 PNG。

| 噪声块 | 中心，原层数 | 左上角，原层数 | 左上角，层数（第 3、5 块取试算最优） |
| --- | --- | --- | --- |
| 1 | 3.776 / 5.874 | 0.450 / 0.497 | 2 层 |
| 2 | 7.122 / 11.503 | 0.441 / 0.496 | 2 层 |
| 3 | 6.346 / 8.469 | 2.527 / 2.792 | 5 层，0.482 / 0.496 |
| 4 | 6.321 / 7.441 | 0.564 / 0.501 | 4 层 |
| 5 | 17.616 / 21.442 | 4.895 / 5.864 | 2 层，0.569 / 0.500 |
| 6 | 3.598 / 4.507 | 0.566 / 0.502 | 1 层 |

第三、五块逐层试算的最接近结果都止于 0.8 周期/像素。这只能推断参考图的采样行为。保留 SVG 指定的 8 层和 4 层、现行像素中心与官方 PNG。官方判据要求除标签外匹配，继续保留 pending。

### 第 409 阶段 · filters-light-02-f 斜向圆边与参考图

四个半径 40 的圆以 (80+120i,200) 为中心，按方位角旋转到光源朝右的局部坐标系。在 37 至 42 像素的圆环内取横纵坐标绝对值均小于 38 的像素，按圆段积分求单位像素覆盖率，乘表面尺度 5 后计算双精度 Sobel 法线。半角向量为 (1/2,0,√3/2)，指数 10，常数 100。白色镜面反射的预乘 RGB 与 Alpha 相等，背侧另叠加 3 像素宽的黑色箭杆。

四向共 3424 点，修复前每向 74 点 Alpha 相差超过一级，峰值 33。修复后每向仅两点相差一级，四通道峰值均为 1，原光轴断言保持零差异。新增两个高 90 像素的非对齐窗口核对整图裁切。官方 PNG 与实测的原始均差从 199.045858 降到 199.043958，白底合成后均差为 0.251554。原始差异主要与背景透明度有关，白色高光在白底上仍难以辨识，按官方可见性判据继续保留 pending。

另有两页相对固定 PNG 的超差点增加。struct-frag-03-t 的两处金色圆边按半径 90 积分，理论 Alpha 为 79.41，实测由 80 改为 79，参考图为 112。masking-path-11-b 的四处半径 50 的圆形蒙版边缘理论覆盖率为 33.65/255，实测由 32 改为 34，参考图为 0。按棋盘底色和蓝色前景逐字节核对六点，保留原图和阈值。

### 第 410 阶段 · filters-light-02-f 白底可见性

原页的四个圆只输出镜面光照，未指定 lighting-color，也没有再合成原图。按 [SVG 1.1 镜面光照公式](https://www.w3.org/TR/SVG11/filters.html#feSpecularLightingElement)，Alpha 为三个反射分量的最大值。白光下预乘输出为 (a,a,a,a)，用 source-over 叠到白底时，每个颜色通道都是 a + (1−a) = 1。光轴方向和白底可见性需要分别验收。

在每个圆以光轴为横轴的局部坐标中，取像素中心半径 [37,42)、纵坐标绝对值至少 2、页面列号小于 477 的样本，避开箭头与页面右边框。共 4666 点，原页 Metal 输出 Alpha 从 0 到 255，预乘 RGB 均等于 Alpha。固定 PNG 在同一区域全部不透明，1055 点低于白色，最暗为 220。参考图中灰弧的来源未确定。官方判据要求看到箭头所指一侧的阴影弧，保留 pending，不用改底色或改灯色的对照代替原页验收。

### 第 411 阶段 · Impact 文字与裁剪的字偶距

`masking-path-04-b` 上图黄色文字与下图裁剪都使用 100 像素的 Impact。实测字体每 em 2048 单位，`Clip Test` 中仅 `Te` 在传统 kern 表中有调整，值为 −86，对应后续字形向左移动 4.19921875 像素。该偏移同时出现在两处。原页未要求关闭字偶距，不能由固定 PNG 反推原作者的字体版本或塑形器设置。

独立副本对两处 Impact 分别指定 CSS `font-kerning:none` 和 SVG 1.1 `kerning="0"`。修复前 CSS 开关被忽略，上下区域分别有 8804、11604 个通道值不同，峰值 255。修复后两种声明的 RGBA 逐字节一致。前者经由表现属性或样式层叠进入文字请求，后者继续使用数值间距排版。轮廓字体用 1000 单位的人工字面和 100 单位 hkern 验证字号 40 下的推进量 16 与 20，覆盖继承、嵌套 tspan、非法声明回退、OpenType 显式覆盖及旧式数值优先级。

对照统计使用完整页面宽度，分别取行区间 [20,160) 和 [170,300)。关闭字偶距后，相对官方 PNG 的 RGBA 绝对误差总和从 1615516 和 1427019 降到 532485 和 281052。两组测量仅用于归因，不替换原页，也不改变默认字偶距。

### 第 412 阶段 · filters-blend-01-b 的色带与页面外框

七条色带从 (90,30) 开始，每条宽 360、高 30，起点相隔 39。第三、四条共用滤镜组，之间 9 行仍有半透明绿色 feFlood，其余间隙只显示背景。背景是高 1 像素的 PNG，纵向拉伸后取未被色带遮挡的第 18 行作为各列底色。先按线性 RGB 计算滤镜输出，转回 sRGB 后应用元素透明度并叠到底色。这项交叉对照隔离混合与位图解码，不能单独证明源图解码正确。原有两侧 12600 点的独立对照继续执行。

默认字体下，色带及间隙 95040 点与公式对照 RGB 峰值各差一级，Alpha 完全相同。此区域相对固定 PNG 的最大通道差为 9，无超过 32 的点。按从外到内互斥统计，整页 10534 个超差点中，距画布边界不足 5 像素的边框区域占 7478 点，其余落在 y ≥ 309 的页脚 2794 点及左侧标签区 262 点。以第 240 列为例，SVG 外框中心 y=1、线宽 1，首两行各覆盖一半，实测 Alpha 均为 128。固定图首两行为 0，第 2 至 4 行为 64、255、63。外框差异不能归因于 feBlend。仍按原图和整页判据验收。

### 第 413 阶段 · filters-blend-01-b 背景位图

补齐第 412 阶段用作混合底色的第 18 行及其余未遮挡区域。100 × 1 的调色板 PNG 横向放大三倍，按目标像素中心反推纹素坐标 (x−1)/3，其中 x 从图框左缘起算。插值权重为 t/9 + 8t²(3−2t)/9，三个相位的右纹素权重分别为 0、65/243、178/243。直接用解码字节与整数权重计算，每端复制边界纹素。若误用线性插值，单行有 12 个通道相差两级。

扣除七条色带和第三、四条之间被组滤镜填色的间隙，共有 75 行、22500 个像素参与 RGBA 逐字节对照。另用 (113,17) 起始的 311 × 90 窗口重放背景与上方色带。原页背景没有复现奇数宽度的单轴放大舍入问题，保留整页差异判定。

### 第 414 阶段 · painting-render-02-b 形状合成判据

将第 324 阶段本地的形状线性合成接入第 413 阶段的隔离回归。形状采用计算后的 color-interpolation，容器只传递属性，避免隔离子元素和黑色底图。显式 linearRGB 与 inherit 选择线性合成，sRGB 覆盖继承，auto 在本实现中选择 sRGB。此处不改变滤镜、蒙版亮度及渐变各自的颜色空间。

原页七个矩形在避开描边和标签的 49704 个内部像素上逐字节核对 RGBA。顶部色样来自字面量 #7f7f7f 与 #bbbbbb。下方五块为半透明白覆盖黑色，按最近整数舍入得到 128、188、128、128、188，Alpha 均为 255。官方 PNG 对应为 127、187、127、127、187。两种合成均有一级取整差异，按原整页 PNG 门槛匹配，未将其标为人工豁免。将此页保留在强制匹配清单，验收摘要绑定双端实际输出。

### 第 415 阶段 · 七页图形差异归因

原始 SVG、固定图与验收门槛保持不变。浏览器诊断副本只改变待测变量。对噪声、字偶距和焦点副本，对比前后均在相同矩形四边各收进两像素。没有按多数引擎的结果改变 SVG 语义。

- filters-blend-01-b 的原页修订号为 1.9，固定图显示 1.7。色带及间隙没有超差点，整页 10534 点来自外框、页脚和标签。沿用第 412、413 阶段独立混合与背景采样。
- filters-color-01-b 的修订号为 1.6，固定图为 1.5。五条色带内部没有超差点，含分数边界的完整对照仍由第 396 阶段检查。外框半像素覆盖与标签差异不能归入矩阵运算。
- filters-light-02-f 在半径 36 至 44 内排除箭头轴线及外框，6372 点白底对照中，三种引擎均无非白像素，固定图有 951 点。白色镜面反射的预乘 RGB 等于 Alpha。三个引擎的透明结果有差异，白底均不满足可见弧线条款，保留未通过。
- filters-morph-01-f 的两个交叠点 (83,167)、(340,165) 蓝通道分别在 WebKit、Chromium、MVG、固定图中均为 53、0、38、26。第 406 阶段独立轮廓积分预测 38。描边抗锯齿经极值运算放大，两个点无法代表全部边缘。
- filters-turb-01-f 对六块噪声仅平移目标矩形。Chromium 对 MVG 均差从 8.183 在正半像素时降到 0.184，反向为 13.482。WebKit 从 8.197 降到 3.622。证据支持采样相位不同，无法解释全部倍频差异。保留第 408 阶段像素中心与声明层数。
- masking-path-04-b 关闭 Impact 字偶距后，Chromium 下图相对固定 PNG 均差从 7.163 降至 1.972，相对 MVG 从 2.468 升至 7.670。WebKit 同方向。结合第 411 阶段 Te 字偶距，不强制关闭原页塑形。
- pservers-grad-13-b 仅将三处圆外焦点按 SVG 1.1 显式投影至圆周。十六格相对 MVG 的平均误差在 Chromium 从 9.648 降至 0.097，WebKit 从 12.704 降至 3.807。保留 1.1 约束和新版双圆行为，固定图条纹边缘仍有差异。

本轮未通过独立计算复现新的 MVG 或 SVG 实现错误，七项均保留原判据。

### 第 416 阶段 · 三页文字差异的选面、排版和像素对照

沿用第 415 阶段的四方诊断，仅对照副本修改属性。浏览器字体替换实验反映选面敏感性，不能证明当年生成官方 PNG 使用的字库版本。MVG 字面来自逐字形记录，另用本机 HarfBuzz 直接核对 Arial 的字形和推进量。

- text-intro-03-b 使用 Arial Unicode MS，实测无 vmtx。第二列从 y=10 开始，横向塑形后侧转的 “Japanese: ” 推进 63.603515625，此后 25 个直立字形各占 13，所以行末为 398.603515625。末字原点 y=393.27783203125，超出 360 视口。第三列按显式 0° 直立，35 个字形从 y=13 推进至 363。两列日文字形相同，去掉各自起始坐标再按字号归一化，原点偏移相同。源页和官方图均存在截断，不能靠压缩字符间距获得完整显示。官方白底与透明画布另行区分。
- text-path-01-b 的两段 Georgia 曲线文字中，粉色 Te 在源码第二条曲线上。局部 dy 为 −12，后续 x 用 +12 恢复。四方均有粉色偏移。第三条直线为 Arial，x=113+300×33%=212。字号 24 时直接塑形的空格与 T、T 与 e 两对共缩短 3.09375 用户单位。Chromium 关闭 Arial 字偶距后，直线区域对固定图的预乘 RGBA 均差由 14.10 降为 4.55，对 MVG 从 1.69 升至 12.37。直线差异与字偶距相关，不能据此改动路径偏移。
- text-spacing-01-b 将 80×60 映射到 480×360。源码在字号 8 下指定 .3、3，分别是 1.8、18 设备像素。条款的 .3em、3em 则为 14.4、144 设备像素。两种浏览器将原值显式写成 px 后结果逐字节不变。末三行的空格与 T、Tw、Wo 在 Arial 中共缩短 187/2048 em，即 4.3828125 设备像素。Chromium 禁用字偶距后，六行白底对固定图均差由 22.31 降到 7.59，对 MVG 从 6.72 升至 22.02。按条款改用 em 反而使其对固定图均差升至 29.55。保留源文档的单位与默认塑形。

### 第 417 阶段 · 十页官方判据复核

以固定套件源文件中的 passCriteria 为准。第 415、416 阶段浏览器对照帮助解释成因，浏览器多数意见不能取代条款。以下七项要求参考图匹配，其中前两项要求精确匹配。即使排除说明文字，主体内仍有差异。

| 用例 | 证据与结论 |
| --- | --- |
| filters-blend-01-b | 线性混合公式复算峰差 1，但组边 Alpha 191 与官方 192 不同，严格匹配未通过。 |
| filters-color-01-b | 分数边缘和矩阵独立复算峰差 1。主体与官方峰差 17，不能全部归因于标签和框线。 |
| filters-morph-01-f | 交叠处蓝色独立积分与 MVG 都为 38，浏览器分别为 53、0，官方为 26。极值运算放大描边覆盖差异，仍待匹配。 |
| filters-turb-01-f | 正半像素平移显著缩小 Chromium 差异。独立计算支持现有中心采样，不能断言所有噪声差异均由相位造成。 |
| masking-path-04-b | 禁用 Impact 字偶距后两浏览器更接近官方图，偏离 MVG。文字参与裁剪，不能按标签排除。 |
| pservers-grad-13-b | SVG 1.1 圆外焦点投影有独立对照，主体 Alpha 一致，条纹 RGB 不同，字体例外不适用。 |
| text-path-01-b | 粉色 Te 的法线偏移成立，Arial 字偶距解释部分位置差异。条款还要求匹配参考图，继续待验。 |

另三项按文字描述判断。filters-light-02-f 要求箭头指向侧有可见弧线。去掉箭头和外框的环带 6372 点中，官方图有 951 个非白点，两个浏览器和 MVG 均为零。白光在白底不可见，方向验证不能替代可见性。text-spacing-01-b 的源码与条款单位冲突，不能把无单位值当 em。两页均未通过。

text-intro-03-b 按三列方向和顺序验收。逐字形将局部横轴经过字形与运行段两级变换。屏幕向下为正，首列两段英文和次列英文横轴向下，中文、日文与第三列英文横轴向右。各列字形原点纵坐标严格递增。保留第 416 阶段的扩展视口对照，第二列超出原视口的尾字仍被裁掉。条款未要求与 PNG 一致或压缩整列以适应页面。

### 第 418 阶段 · 九页剩余差异的独立对照

沿用第 417 阶段的官方条款和原图摘要。补登 pservers-grad-13-b 与 masking-path-04-b 的独立像素检查，九页均可在 differences.json 查到 pixelProbe。脚本测试分别检查诊断存在和未通过页保留 difference。

- pservers-grad-13-b 在 16 个图块内逐像素计算底色。先用像素与宽 10 的条带交集得到填色面积，再用向外扩展和向内收缩 0.25 的两个区间之差得到黑色描边面积，最后按焦点求根和透明色标合成。保留原 24204 点逐字节断言，另查 64884 点，含半像素平移的条带边缘，不含图块外框。独立复算 89088 点中 89081 点完全一致，7 点仅 RGB 相差一级，Alpha 全部一致。现有证据不支持修改焦点约束或条带对齐。
- filters-turb-01-f 的六块噪声仍只有一个绿色通道相差一级，原图的整数边界没有触发分数裁切。把相同频率用于大坐标分数边缘才复现第 418 阶段修复的问题，不能据此宣称已解决官方纹理差异。
- filters-blend-01-b 七带叠绘峰差为 [1,1,1,0]。filters-color-01-b 五带各通道峰差不超过一级。filters-morph-01-f 四种半径的星形区域均与独立极值计算一致。filters-light-02-f 的白底白光仍无对比度。
- masking-path-04-b 禁用 Impact 字偶距后上下图更接近固定图，继续保留原页塑形。text-path-01-b 的偏移对照和 text-spacing-01-b 的显式位移对照通过，仍分别受参考图匹配和条款单位冲突限制。

以上对照不改变官方验收结果。

### 第 419 阶段 · 圆周焦点与原页舍入差异

复核 pservers-grad-13-b 的 89088 个主体点。7 个相差一级的点均位于圆内焦点图块，对应 9 个 RGB 通道，双精度值与最近半整数的距离不超过 0.000102 个八位色阶。Alpha 一致。未对这些点引入统一偏置。

另用圆周焦点构造可精确表达的二进制分数坐标，在紧邻切线的像素复现更大的偏差。修复位于 MVG 的绘制编码，保留 SVG 1.1 圆外焦点投影、色标及扩展模式。该场景不等同于官方图中的 7 个舍入点。其余八页沿用第 417、418 阶段的混合、矩阵、高光、形态学、噪声、文字裁剪、路径定位和字距对照。

### 第 420 阶段 · SVG 1.1 整页诊断收尾与 SVG 2 测试起点

九页逐区计数见 MVG 设计文档第 420 阶段。四页公共装饰与说明文字影响整页结果，一页受底色影响，其余四页仍需区分噪声、裁剪字形、径向渐变和字距本身的差异。保留全部九页原判定及整页严格回归，不将主体诊断作为替代判据。

转向 SVG 2 前在 macOS 和 iPad 模拟器各执行五项已有测试，均通过。iPad 使用已有测试产物。以下为本地能力检查，不计入 W3C SVG 1.1，也未计作外部 SVG 2 测试集结果。

| 能力 | SVGRendererTests 测试 |
| --- | --- |
| use 上下文画刷与透明度 | SVGTests/testUseContextPaintRetainsHostGradientAndConsumerOpacity |
| 异心收缩双圆渐变 | ComparisonTests/testOffCenterShrinkingRadialGradientMatchesAnalyticPixels |
| 非缩放描边与圆形裁剪 | ComparisonTests/testCircleClipOnNonScalingSegmentMatchesExplicitPixels |
| 尖角裁切 | ComparisonTests/testMiterClipAgainstExplicitPolygons |
| 重叠字形绘制顺序 | ComparisonTests/testOverlappingTextPaintOrder |

后续 SVG 2 外部用例单独记录来源版本、测试页和参考页，先区分静态可独立渲染的对照与依赖 DOM、脚本或浏览器布局的用例，避免混入 SVG 1.1 固定 PNG 统计。

### 第 421 阶段 · 首批 SVG 2 WPT 对照归因

见 MVG 同阶段的选集和门槛。按 [固定版本的上游用例](https://github.com/web-platform-tests/wpt/tree/542a238f92a317d1c6bb0e4a172f8d75904b3435/svg) 核查两侧原文及像素。包含 tentative 与探索性用例，分类说明复核方向，不覆盖整页结论。

| 重点 | 超限 | 未出图 | 证据与后续检查 |
| --- | ---: | ---: | --- |
| CSS Color 4 填色 | 16 | 0 | lab、lch、a98-rgb、prophoto-rgb、rec2020、xyz、xyz-d50、xyz-d65 各含属性和样式表两种。全部在 (60,60) 得到不透明黑色，参考为 (51,147,119,255)。每页 14400 点超差，优先检查颜色解析与转换。 |
| 嵌套 svg 尺寸 | 9 | 5 | style 宽高裁掉圆的一部分。calc-size、fit-content、max-content、min-content 和 stretch 导致场景 invalidGeometry。检查 CSS 尺寸与 SVG 视口属性适用范围。 |
| 零尺寸 viewBox | 0 | 5 | 根元素三例解析失败，marker 和 symbol 两例场景失败，均为 invalidGeometry。参考要求停绘相关元素。 |
| CSS d | 2 | 0 | priority 和 marker-path，核查路径属性优先级与 marker 所用路径。 |
| 画刷、标记 | 3 | 0 | markerUnits 配合非缩放描边、use 上下文画刷的 currentColor 归属、负 fr 的径向渐变各一例。 |
| 路径 B/b 与层叠 | 3 | 0 | bearing 两例及 z-index.tentative 一例在 Chromium 也超限，保留为跨实现差异。 |

另以 Chromium 151.0.7922.34 在同尺寸透明 Canvas 中解码这 284 份 SVG，独立比较浏览器两侧。上述 43 项中 38 项在浏览器达到项目门槛。除路径转向和层叠三例，Rec.2020 两例在浏览器也有 14400 点超差，峰值 34。MVG 的黑色回退仍需处理，不应以追平该参考色为唯一依据。浏览器输出仅作诊断，未写入参考文件。

整页门槛内的 29 对非零差异中，路径长度 7、画刷变换 5、标记方向 3、use 继承 3、标记舍入 2、CSS 变换 2，另有非缩放标记、bearing、d、重合渐变圆、虚线、use 片段编码、嵌套尺寸各 1。部分 100×100 色块在 800×600 页面只占 2.08%，例如 use-encoding 和 d-none 各有 10000 点不同，需保留逐例差异。两侧用同一渲染器也可能同时偏离其他实现。paint-order-002 和 pattern-transform-01 在 MVG 内逐字节相同，但两侧与 Chromium 的均差分别约 12.425 和 15.938，留作独立几何核查。

### 第 422 阶段 · CSS Color 4 填色与 Rec.2020 参考色

第 421 阶段的 16 个黑色色块来自共享 CSS 绝对颜色解析器缺少八种输入语法。属性与样式表都通过同一解析入口返回扩展线性 sRGB，沿用 GraphicsCore 和 Metal 原有的输出转换与预乘流程。没有给 SVG 画刷增加按文件或参考色匹配的分支。

[WPT Rec.2020 输入](https://github.com/web-platform-tests/wpt/blob/542a238f92a317d1c6bb0e4a172f8d75904b3435/svg/painting/reftests/paint-fill-rec2020.svg) 为 (0.4203502, 0.5829114, 0.5022449)。依据 [CSS Color 4 的 Rec.2020 定义](https://www.w3.org/TR/css-color-4/#predefined-rec2020) 用 BT.1886 零黑位传递函数逐通道取 2.4 次幂。独立对照从 Rec.2020 与 sRGB 的原色色度构造两套矩阵。将各原色 (x,y) 写成列 (x/y,1,(1−x−y)/y)，解出合成 D65 白点的列权重，再通过 XYZ 求目标线性 sRGB。结果约为 (0.0325927710, 0.2930379237, 0.1844439107)，编码到 255 标度为 (50.5791,147.2910,118.9907)，舍入后为参考页的 #339377。

对同一输入改用相机分段曲线的逆变换，高段为 ((v + α − 1) / α)^(1/0.45)，α 约为 1.0992968268。得到 (85.2994,163.0843,138.1383)，与第 421 阶段本地 Chromium 151 的两幅 Canvas 色块 (85,163,138) 相符。旧对照的 34 级峰值可由传递函数差异解释。两端 Alpha 都是 255，不涉及预乘损失。

### 第 423 阶段 · 嵌套 SVG 视口尺寸

按 [SVG WG #1059](https://github.com/w3c/svgwg/pull/1059)，嵌套 `<svg>` 的 width、height 从 XML 属性分别取值。缺省轴取父视口对应的用户空间尺寸。百分比和字体相对单位仍在应用子 viewBox 前求值，零尺寸停止绘制。原先从级联样式读取会让 CSS 覆盖 XML 尺寸，还会把 min-content、max-content、fit-content、stretch 和 calc-size() 送入长度解析，导致场景构建失败。

[use 实例](https://svgwg.org/svg2-draft/struct.html#UseElement) 的宿主非 auto 尺寸仍逐轴优先。另一轴回到目标的 XML 属性或父视口。根视口、symbol、x/y、viewBox 映射和 overflow 逻辑保持原有处理。绘制和命中共用同一视口。

### 第 424 阶段 · 零尺寸 viewBox

WPT 的五项失败分布在两个阶段。三个根 svg 在读取固有尺寸时抛错，另两个在构建 marker 和 symbol 实例时抛错。现在保留合法的四元组，宽或高为零时仅停止绘制所属内容。缺少 viewBox 仍使用原坐标系，负尺寸和不完整列表仍按非法几何处理。

空 viewBox 不参与宽高比推导。根元素仍保留显式宽高、宿主视口或默认 300×150 尺寸。场景遍历在建立映射前跳过空的 svg 和 symbol，marker 仅跳过标记，pattern 保持原有的空图案处理。映射函数也在除法前检查零尺寸。独立测试覆盖三种零尺寸、固有尺寸、命令列表和命中，非法几何测试分别覆盖负宽、负高和缺少参数。

### 第 425 阶段 · CSS d 与路径几何

原实现只使用 XML 解析期缓存的路径。样式表和内联 `d` 即使赢得级联也不会改变绘制。现在在场景实例上解析计算后的 `path()` 引号字符串，成对替换几何和圆弧内部顶点索引，维持 marker 只落在原始命令顶点的规则。`none` 清空路径。没有 CSS 覆盖时仍使用原 XML 路径及其错误恢复结果。

CSS 路径按当前剩余段预算严格解析。命令语法错误保留 XML 几何，不采用不完整的 CSS 前缀。超预算和任务取消继续向上传递。用节点 ID 缓存的测量值只供静态几何复用，避免多个 use 实例用自定义属性改变轮廓后共享错误的边界与命中区域。textPath 引用路径也使用目标的计算样式。

场景回归检查重要性、初始值、非法函数回退、两组 use 变量、圆弧与直线双向替换、路径段预算和文字轨道。轨道由 XML 的 [0,40] 改为 CSS 的 [12,92] 后，25% 起点为 x=32。对半圆只在 x=100 放置中间标记，替换回直线时 x=30 的真实顶点不得被旧圆弧索引过滤。

### 第 426 阶段 · bearing 路径方向命令

WPT 的 `path/bearing` 使用 [SVG Paths 草案 §4.9](https://www.w3.org/TR/svg-paths/#PathDataBearingCommands) 的实验性命令。原扫描器在 B 或 b 处按非法路径截断，两个矩形只剩起始移动，零角页也只画出第一段。现在独立路径、XML d 和 CSS path() 共用同一解析逻辑。角度只在本条路径内有效，初值为零。B 设置绝对角，b 取上一段终点切线方向加参数。只有遇到 b 才计算切线。贝塞尔末控制点重合时回看前一控制点或段起点，圆弧取末段三次曲线，闭合边取返回子路径起点的方向。无有效切线或连续角参数时以当前方向为基准。

角度先按 360° 取余，四个轴向用精确整数。按该草案的坐标公式，相对 h、v 的单位方向分别为 (cos θ, sin θ) 和 (sin θ, cos θ)，相对移动、线段、曲线控制点及终点使用这两组分量。相对圆弧只改变终点与轴旋转角，半径保持原值。绝对坐标不受方向影响。B/b 不移动当前点，不追加路径元素或标记顶点，每个角参数仍消耗一次扫描操作。缺参及非有限数沿用严格解析报错和文档有效前缀恢复规则。

场景测试直接核对两个矩形的顶点与闭合，还覆盖跨子路径移动、重复角参数、斜向线段、曲线切线、相对弧、非法角度和操作预算。

### 第 427 阶段 · 非缩放描边的标记尺寸与朝向

按 [SVG 2 markerUnits](https://svgwg.org/svg2-draft/painting.html#MarkerUnitsAttribute)，默认值及显式 strokeWidth 以实际绘制的线宽为单位。旧实现把线宽直接放入局部变换，导致宿主缩放再次作用在标记上。普通描边及 userSpaceOnUse 继续使用原来的局部单位。

带 non-scaling-stroke 的路径复用描边参考盒的 strokePen，取包含祖先与定义展开的到根视口线性映射。仅在有按线宽计量的标记时求逆，每条路径共用一次。显式朝向按宿主方向映射，auto 在描边空间对映射后的入射、出射切向求角平分线。以线宽构造正交基，保留镜像的手性，再逆映射到路径空间。先由 viewBox 映射参考点，再令该点与路径顶点重合。上下文画刷、预算、裁剪和实际输出共用同一放置变换。

独立场景检查在镜像斜切下将对角线映射为 (−1,3)，对应法向为 (3,1)，两轴长度均为 4。另一条折线经斜切后两切向分别为 0°、45°，中间标记指向 22.5°。两处参考点都从 (4,2) 映射至 (2,1)，放置后与局部顶点 (10,10) 重合。

### 第 428 阶段 · use 上下文画刷中的 currentColor

WPT 的 paint-context-003.svg 在红色宿主内分别把 currentColor 传给 fill 和 stroke。引用组声明绿色，矩形通过 context-fill 与 context-stroke 取值。原实现用宿主样式解析并缓存最终颜色，两个实例都画成红色。若将首个图元解析出的颜色写入共享绑定，后续图元也会误用该颜色。

现在场景绘制与描边参考盒探测都传入使用画刷的图元样式。仅当转发的画刷本身是 currentColor 时，在读取缓存前按该图元的 color 解析。普通颜色、渐变、图案及 URL 备用色仍沿用宿主空间和缓存。显式 SVG 1.1 继续在样式计算时确定颜色。

场景回归让两层 use 与图元交换两次通道，两个矩形使用同一绑定，分别得到亮绿、蓝色填充与相同的紫色描边。显式 1.1 对照中两者均保留宿主红色填充。

### 第 429 阶段 · 径向渐变负焦点半径

SVG 2 WPT 的 radialgradient-basic-003.svg 将 fr 设为 −50，参考页省略该属性。旧逻辑同时拒绝负 r 和负 fr，使整个矩形没有填充。现在在渐变绑定时先按当前坐标单位求长度，将负 fr 还原为默认值 0，保留 fx、fy、外圆与色标。负外半径 r 仍不产生画刷，零外半径仍取末色标。正 fr 的双圆求解及 SVG 1.1 的点焦点约束保持原有逻辑。

场景对照使用三层定义。基础渐变 fr 为 0.1，派生渐变显式设为 −25%，第三层引用派生渐变。80×40 矩形的填充保留归一化圆心 (0.6,0.4)、焦点 (0.3,0.2) 和外半径 0.5，焦点半径为零。描边直接引用基础渐变，仍为 0.1。负 fr 产生有效画刷，因此描边参与 stroke-box 变换原点计算。此前 resvg 的 fr=-1.svg 等价对照改用显式 fr=0，负 r 仍对照无填充。

### 第 430 阶段 · 同级图元的 z-index 扩展

WPT 的 `render/order/z-index.tentative.svg` 注明 SVG 2 已推迟这项功能。本实现仅支持容器内直接子节点的绘制层级，未实现跨容器提升后代或 HTML 布局的完整层叠上下文。

场景生成时按当前实例的父样式解析表现属性、内联声明和活动样式表。未声明及 auto 取 0，整数从小到大绘制，同层保持文档顺序。组与 use 实例作为整体参与排序。进入子树前决定顺序，背景滤镜、绘制及逆序命中共用同一遍历。DOM 子节点顺序不变，结构选择器仍按原树匹配，switch 仍按原顺序选择第一个满足条件的子节点。裁剪轮廓不排序。

每个文档构建时检查生效规则是否声明 z-index。没有相关规则时，仅对有内联样式或层级属性的候选节点预先求样式。预扫描受剩余访问预算约束，后续访问照常扣费。仅为非零层级记录索引，发现层级逆序才分配稳定排序后的子节点序列，其余容器直接使用原切片。场景测试覆盖变量、重要声明、无效小数、负层级、同层命中、结构选择器、嵌套 use 和 switch。

### 第 431 阶段 · 统一虚线与路径文字的长度校准

按 [SVG 2 路径长度校准](https://www.w3.org/TR/SVG2/paths.html#PathLengthAttribute)，将 XML 的非负有限 pathLength 映射到 path-length，以同一计算值处理图形的虚线和 textPath 引用路径的起始偏移。CSS none 可撤销属性校准。长度表达式使用声明处字体度量，路径文字取引用图形的样式。仅改变沿路径的距离，不改变线宽、图元坐标和文字推进量。

对于正的声明长度 A 与本地 PathMeasure 弧长 L，虚线段和相位的非百分比部分乘 L/A。纯百分比仍用本地视口归一化对角线。混合表达式先以对角线除以 L/A 作为百分比基准，求值后再乘 L/A。零声明长度下用两倍路径长度表示覆盖整条轮廓的正段，零段仍为零，绝对相位按零处理，避免向 StrokeStyle 传入无穷值。曲线沿用现有展平度量。共享样式的兄弟路径实际弧长可不同，校准路径不复用已绑定的简单画笔。

场景测试用 8 条不同长度的同样式路径检查缓存与负相位，另测 CSS 覆盖、none、负值、百分比和 calc()。文字对照在长 80 的路径上以 CSS 20px 覆盖属性 40，起始偏移 10 将首字原点从 x=4 移至 x=44。

### 第 432 阶段 · 渐变备用色与画刷模板变换

渐变有色标但变换不可逆时，绑定阶段报告引用不可用，由引用元素解析 URL 后的备用色。这样同一定义可在多个元素上分别使用各自的 currentColor 和透明度。未提供备用色时不绘制该画刷。描边参考盒也按实际是否有画笔计算。空色标和负外半径仍按原有规则停绘。

沿 href 链收集属性时，空白或空字符串的 gradientTransform 与 patternTransform 继续向上查找。显式 scale(1) 仍占据该属性并覆盖模板。此规则只用于这两个属性，保留既有图案内容选择、循环检测和访问预算。场景测试跨线性和径向模板验证宽 20 的对象框中 translate(.5 0) 对应平移 10，显式单位矩阵将平移恢复为零。

### 第 433 阶段 · 闭合子路径标记方向

依照 [SVG 2 标记放置规则](https://svgwg.org/svg2-draft/painting.html#RenderingMarkers)，开放路径的首尾分别使用出向与入向切线。显式 closepath 使首尾共享相邻两段的切向，按子路径独立计算。保留两个标记及各自在整条路径中的 start、mid、end 身份，auto-start-reverse 仅翻转 start。不能从坐标重合推断闭合。圆角基本图形的末段已回到起点时，仍跳过记账用的重复顶点。

先跳过无方向的零长段，再将末段入向带到首点、首段出向带到末点。非缩放描边仍在画笔空间求角平分线。两向恰好相反时按 markers-orient-002 的四向几何对照取出向角加 90°，允许 4 个 π 处的浮点间距以消除 atan2 在正负 π 之间的不确定性。显式角度不变。

场景测试检查闭合三角形 −135° 与 0° 的角平分线和反转、四种折返方向及同点开放路径。像素对照在透明底上以三个 8×4 矩形分别检验菱形起点反转、末点方向和折返方向，预乘颜色为 (0,204,0,204)。

### 第 434 阶段 · use 实例选择器与 URL 片段

SVG 2 与默认模式在每次展开 use 时使用当前引用目标作为选择器边界。目标根不匹配定义父组、定义处的兄弟、宿主祖先或 :root。实例内部的父子、兄弟及带 of 的结构选择器仍按引用子树匹配。宿主计算样式作为继承输入，实例自己的声明可以覆盖它。嵌套 use 重新设定边界。图形、文字片段和 z-index 预排序使用同一树视图，避免命中和绘制顺序分离。显式 SVG 1.1 和采用 1.1 默认配置的文档保留第 316 阶段的原树匹配。

本地与跨文档 use 先分离文件名和片段，再对片段做一次 UTF-8 百分号解码。加号保持原样，%23 属于标识符，%2520 只还原成字面 %20。解码失败沿用原片段查询。资源路径、外部文档预算与循环检测保持原有规则。场景测试检查多字节字符、编码自引用、外部资源、嵌套实例、内部兄弟选择器及层级命中。

### 第 435 阶段 · 元素变换中的 CSS 像素平移

内联样式与样式表中的 translate(100px, 50px) 等值经级联后进入 SVG 变换列表。原数值扫描器在第一个 px 处中止，导致整个列表回退到单位矩阵，后续 scale 也被丢弃。元素平移现在允许每个分量携带紧邻数字的 px 后缀，单位名不区分大小写。一个 CSS 像素在当前局部空间取一个用户单位。视口和设备缩放仍由已有矩阵负责。

保留 SVG 无单位数值、负数、小数和科学计数法。带单位的分量之后必须为参数结尾、空白或逗号。scale、matrix、旋转参数、画刷变换和通用数值列表不启用像素后缀。非法列表仍整体回退，保留原有函数与参数预算。本阶段未扩展百分比、字体相对单位或 calc()。

场景对照验证嵌套视口裁剪与命中、样式表覆盖表现属性、平移与缩放交换顺序，以及非法单位与缺少分隔符的回退。translate(100px,50px) scale(2) 将原点映射到 (100,50)，scale(2) translate(10.5PX) 将原点映射到 (21,0)。

### 第 436 阶段 · 重合渐变圆的常色画刷

SVG 2 草案的径向渐变说明要求起止圆完全重合时不绘制。固定 WPT 的 radialgradient-fully-overlapping 使用两个绿色色标，明确要求绘制绿色。本项目对这一冲突采用常色兼容规则。正半径、同心且等半径时，所有解析后的 ColorValue（包括色彩空间和 Alpha）完全相同才按单色标处理，覆盖整个目标。色标有任何差别仍解析为透明画刷，不启用 URL 备用色。

判断放在模板合并、长度解析、变换与目标框有效性检查之后。异心等半径、收缩圆、零半径和单色标保留原行为。场景回归检查模板色标、百分比与数值等半径、色标及填色透明度相乘、异心分支和奇异变换备用色。

### 第 437 阶段 · use 与 symbol 的显式视口尺寸

WPT 的 use-svg-inline-css 与 use-symbol-inline-css-001 至 003 在 500×500 画布上要求左上 100×100 绿色，其余透明。原实现把 width 和 height 作为普通表现属性参与层叠，内联 CSS 的 200px 覆盖了 100 的 XML 尺寸。四页各多绘制 30000 个像素。

在 use 传递实例样式和 symbol 建立视口前，按轴取显式 XML 尺寸，保留已有 use 覆盖目标尺寸的顺序。无单位有限数值、百分比、长度与 auto 可直接使用，依赖 var() 的值仍取层叠后的结果。为兼容已有实例布局，缺少属性的轴仍允许 CSS 指定尺寸。本次不改变普通图形的 CSS 几何属性优先级。

场景测试检查内联样式与样式表 !important 冲突、百分比、单轴 CSS 尺寸、零宽停绘、变量解析和 symbol 自身的视口。命中点在边界内外取样，避免将恰落在边界的点当作外部点。

### 第 438 阶段 · Ahem 文字与路径方向

在文字空白归一化、字素簇边界对齐后，按根 text 的 ::first-letter 画刷单独处理首个字素簇。即便首字符位于 tspan，也保留后续文字的原始样式。只在绘制属性变化时拆分片段，仍遵守 4096 片段限制。回归检查组合附标、变量、选择器优先级与可访问文字。

SVG 2 文字中的未知内联子树不生成字形、不消耗坐标列表，不再令整页构建失败。无引用的 altGlyph 在新版模式下跳过，保留 SVG 1.1 和已有显式引用的兼容行为。textPath 仅在 side 为 right 时反转，空值及非法值按默认左侧排版。旧测试改为验证正向矩阵，非法 method 与循环引用仍按原规则报错。

### 第 439 阶段 · 本地片段空白与内嵌 SVG 视图

渐变画刷与模板 href 查找前去除 URL 两端的空白，保留井号之后的内部空格。因而 `url(' #green ')` 命中 green，`url(' # red ')` 不命中 red，仍可使用声明中的备用色。`use` 原已满足同一行为。

图像资源入口增加非 Base64 的 `data:image/svg+xml,`。原始 URL 作为缓存键，区分同一 XML 的不同视图。先按字面井号分离视图，再分别解码一次 UTF-8 百分号转义，保留 XML 空白及颜色中的 %23。子文档沿用输入预算、引用与嵌套图片限制。命中 view 元素时，其 viewBox 同时用于固有比例和根映射，保留原始属性供选择器匹配。嵌入时仍由 image 决定宽高比映射。这里只支持选择命名视图的 viewBox，未实现 svgView() 片段语法。

### 第 440 阶段 · 宿主提供的外部 SVG 绘制服务

场景构建沿用 resources 字典，不发起网络请求或读取文件。对于 fill、stroke 和 marker-start/mid/end 中的相对 SVG 文件引用，先用声明节点的文档基址与 xml:base 归一化包内路径，再在子文档中按解码一次的片段查找定义。文档解析复用外部 use 的缓存与字节配额。对子文档的定义使用独立的样式级联和标识符映射，继承时传递已经绑定的引用，保留填色和描边的备用色。

渐变沿用宿主几何，图案沿用已有的跨文档图块展开与资源移交。marker 保留定义所属文档，按宿主路径的顶点、朝向和笔宽定位，展开时使用当前输出空间并归还资源和预算。单元测试覆盖子文档模板、内外同名渐变、父组继承、片段缺失时使用备用色和越界路径拒绝。此阶段只接入宿主提供的包内 SVG 文件，未开放 data URL 标记或任意跨源访问。

### 第 441 阶段 · 内嵌 marker 与 use 的 data URL

按固定 WPT 的两种预期分开处理。use 的 href 或 xlink:href 去掉外围空白后若为 data 协议，则不收集资源、不解码、不创建实例和命中区域，保留兄弟元素。此处理不影响本地片段和宿主提供的相对文件引用。

marker 属性、内联样式和文档样式表中的 SVG data URL 在绑定前拆分文件与片段，文件部分复用内嵌图像的解码、缓存、字节及节点预算，片段解码一次后只在子文档中查找 marker。不同顶点复用同一文档，摆放继续由宿主路径与笔宽决定。内嵌文档不得引入外部引用、嵌套图片或再次嵌入 marker 文档。单元测试覆盖样式表、转义片段、脚本和外部资源拒绝，以及无效 data URL 的 use 不影响相邻图形与命中。

### 第 442 阶段 · 位图固有尺寸与大图按行缩小

静态 image 的 CSS min-content 与 auto 都按位图固有尺寸参与布局，保留另一轴显式尺寸与宽高比。站点根路径 PNG 仅允许规范化前后相同的键，必须由宿主按完整键提供。它不进入相对引用预取列表，不访问本地绝对路径或网络。双斜杠、父目录、转义和查询仍被拒绝。

对于超过 16777216 像素、每轴不超过 16384 的不透明 8 位灰度或 RGB PNG，只有已知双轴显式尺寸、轴对齐且投影尺寸恰好对应等比整数缩小时，才走按行解码。最近邻、feImage、交错、透明色、动画和需要独立颜色转换的数据不走这条路径。验证块边界与 CRC、完整 zlib 流和行滤波类型，按行恢复样本，在整数累加后只舍入一次。节点缓存、资源缓存和图像版本区分缩小尺寸。

编码字节仍计入 inputBytes，输出像素及两行暂存和列累加空间须同时容纳于剩余 decodedPixels，完成后只保留输出像素。另按场景累计限制最多 134217728 个流式源像素的处理工作，外部文档共享，逐行检查取消。没有提高默认解码、离屏或纹理预算。回归覆盖同图不同尺寸、半透明预乘、越界键、缺失资源、CRC 损坏、预算不足和禁止完整展开。

### 第 443 阶段 · textPath 内联路径的局部错误恢复

SVG 2 WPT 的 textpath-path-attr-truncated-coordinate 与 textpath-path-attr-use-up-to-first-error 在两段完整二次曲线后分别追加缺少纵坐标的 L 命令和未知命令。原实现严格解析整条字符串，均在建场景前报 invalidGeometry。

文档解析改用按完整参数组追加的路径解析器。仅捕获 invalidGeometry，保留首错前已完成的绘制段，记录一次 truncatedPaths，不继续扫描后续命令。已恢复的内联路径仍优先于 href。若首个绘制段就失败，仅有移动或闭合命令，则仍可回退到 href。空串和纯空白沿用原处理。独立 pathData 与 CSS path() 继续严格解析，路径段预算和取消错误不被吞掉。回归用不同高度的参考线区分实际选用的路径，覆盖非法命令和残缺的直线、二次曲线、椭圆弧。

### 第 444 阶段 · 显式双向控制符两侧的视觉字偶距

Arial 12px 下，Start 后的空格与 Anchor 的 A 构成字偶。RLE 将 Anchor 放进独立嵌入段，RTL 段落中的 RLO 则让它以 rohcnA 出现在空格之前。原来按方向分段塑形会丢失视觉相邻的空格与 A 的字偶调整，同时影响字形位置和整行锚点。两页各七行中分别只有第 4、7 行受影响。

SVGHBText 保留 HarfBuzz 的双向次序。只对横排、多段、含 U+202A 至 U+202E 控制符且其余为可打印 ASCII 的简单片段，按视觉簇次序去掉控制符后用原字体请求做一次强制从左到右塑形。仅在单字面、每个标量对应一个字形、字形 ID 逐一相符且控制符零推进时采用视觉字距。把零宽控制符插回，保留逻辑源范围、插入点亲和性和 RTL 端点方向。复杂文字、组合簇、连字替换、跨字体或已有整段方向覆盖的片段保留原塑形。

场景回归以显式视觉字符串对照嵌入、反向覆盖及 AV 字偶，分别验证 normal 和 none，检查逻辑源范围与居中后每个可见字形的原点。像素回归覆盖左右基方向、三种锚点及希伯来文与拉丁文交错时的 tspan 透明度归属。

### 第 445 阶段 · 文字装饰带的描边与填充顺序

带描边的文字装饰使用声明装饰的元素所计算的 paint-order。忽略 markers 后首项是 stroke 且存在填色时，对同一闭合带先描边再填充，默认顺序仍用单条绘制命令。延续到嵌套 tspan 时记录每条带的命令数，同时延伸两个轮廓相同的绘制步骤。下划线和上划线留在字形后方，删除线仅在前一段命令仍位于尾部时一起移至新字形前景。场景测试检查连续区间、画刷顺序与前景位置。

WPT paint-order-text-decorations 原有 3695 个差异像素消除，双端与参考逐字节相同。普通字体组新增 10 对均通过原阈值。marker 视口覆盖率和两项残差见 MVG 同阶段记录。

### 第 447–452 阶段 · 静态尺寸、画刷模板与文字分行

SVG 的 width、height 经 CSS 变量替换后，非零裸数字无法作为 CSS 长度，采用初始值 auto。保留普通 SVG 属性的裸数和 CSS 零值。渐变和图案沿 href 查找模板时检查目标的祖先，位于 text 内容中的模板不能参与继承。逐级计入访问预算，defs 和普通 display:none 下的定义仍可引用。

文字在空白处理、竖排方向分段之后，双向重排之前确定分行。pre-line 折叠行内空白并保留强制换行，pre 保留空格且不自动折行。独立指定 x、y 的相邻 tspan 之间，默认处理下的换行缩进不计入上一行锚点。text-orientation 可以继承并影响竖排塑形。

inline-size 按行进轴解析。使用塑形簇的推进量、字距和词距寻找空格或相邻表意文字之间的断点，过长单词整体溢出。行片段保留原标量区间和样式。相邻行按前行基线下方和后行基线上方各自最大距离推进，竖排按列方向推进。新行起点重置绝对坐标，使双向重排和文字锚点分别生效。沿用字符、访问和 4096 片段限制。此实现覆盖静态矩形行宽，尚未实现完整 Unicode 断行规则或任意形状内排版。

独立场景比较居中文字、跨空行续排、窄行长词和显式定位。Metal 对照使用字宽 10、墨迹 8×14 的轮廓字形，基线为 20 和 50。强制换行与宽度 24 的自动折行都要求四个矩形内预乘蓝色与 Alpha 同为 204，外部全透明。
