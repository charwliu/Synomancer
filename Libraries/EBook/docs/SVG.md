# 书内 SVG

[EBook](../DESIGN.md) · 图形与文字解析、合成效果和命中几何

共享实现的目标边界见 [SVG 设计](../../SVG/DESIGN.md)。本专题保留书内语义和验收样本。

## 第八阶段接入范围

[页面适配](../Sources/EBookLayout/EBookSVGReplay.swift) 在独立固定页与 XHTML 内联 SVG 完成布局后转换可见图形。普通路径共用 SVGDocument 的扫描器。需要 marker 切线或错误截断恢复时仍交给书内解析器，输入上限 256 KiB。每页最多保留 500,000 个转换后的路径元素。纯色填充和已展开的描边共享原图层顺序及填充规则。图层包含图案、渐变、标记或特殊抗锯齿时，整个图层保留原绘制。宿主继续管理分组、裁剪、滤镜、文字、链接与命中。绘制场景中的实例记录文档、节点和 use 链，交互仍通过原图层反查 CFI。

[书包图片](../Sources/EBookLayout/EBookSVGImages.swift) 由出版物资源管理器读取并校验，单文件限制 4 MiB。自包含图形从相同字节构造 SVGDocument，不在场景内发起 I/O。普通图片按引用与视口宽高缓存至多 16 条场景结果，包含需要改用书内绘制的结果。每个图片管理器独立持有缓存，绘制位置和设备倍率不进入键。片段视图、SVG image 的拉伸、条件选择、文字及嵌套图片留在书内路径。

[系统绘制](../Sources/EBookSystemRenderer/SystemDrawing.swift) 在单次页面或表格绘制期间提供重放入口。系统后端先完成绘制计划，准备失败时允许原图层绘制一次，取消时停止该图形的绘制。页面外的独立预览可继续使用书内绘制。两端[行为测试](../Tests/EBookTests/LayoutTests.swift) 同时核对实际提交的场景、像素、文字定位、实例来源、片段视图和同名资源隔离。

## 文档、资源与文字定位

**原生 SVG 绘制。** Mac 与 iPad 共用 Swift SVG 解析和绘制逻辑。SVG 层可直接处理独立 SVG 书页、XHTML 内嵌 SVG 和书包内的 SVG 资源，解释图元、坐标系、变换、引用和绘制顺序。Core Graphics 按解析后的几何绘制路径、填充、描边和渐变，并合成裁剪、透明度分组及蒙版。Core Text 处理 `text`、`tspan` 和 `textPath` 的字体匹配、双向文字和字形塑形。SVG 层根据作者指定的坐标、基线、路径和变换摆放这些字形。普通实色文字在定位后可交由系统绘字，渐变、图案、描边及裁剪使用定位后的字形轮廓，通过同一套 SVG 图形绘制规则处理。绘制与命中共用最终几何，文字保留原文范围，可搜索、选择、朗读和批注。 [SVG 文字规范](https://www.w3.org/TR/SVG2/text.html) · [SVG 绘制规范](https://www.w3.org/TR/SVG2/painting.html)

独立 SVG 作为书页时，XML 根元素前的 `xml-stylesheet` 可关联书包内的 CSS。按声明顺序载入默认样式，再处理页内样式。CSS 的相对地址以样式表所在文件为基准，可引用同书内嵌字体和其他样式表。打印样式、备选样式和书包外地址跳过。处理指令不进入正文，也不改变 CFI 节点路径。原书的空白规则参与正文提取，已有索引在下次检索时重新生成。 [XML 样式表规范](https://www.w3.org/TR/xml-stylesheet/)

Mac 上将 Release 阅读器进程与网络隔离，在独立书库用社区公开样书《Sous le vent》的 SVG 版验证。修复前后截取第 1 页并对照标题字形。翻到第 2 页添加书签，冷启动重新打开后，书签仍在侧栏，续读和书签保存的原文位置均指向同一 SVG 页并逐字段一致。 最终构建为已有书库重建了该书的 13 个检索单元，直接查询新版本全文索引在第 2 页命中样书词组。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html)

SVG 的逐字坐标按空白折叠后的字符归属应用。相邻 `tspan` 之间只显示一个可折叠空格时，该空格沿用最先提供它的原文节点。下一段的首字从该段的第一个 `x`、`y` 或相对位移开始排版。选区和 CFI 保持原文位置。 [SVG 文字排版规范](https://www.w3.org/TR/SVG2/text.html)

在 Mac 阅读窗口用《Sous le vent》书稿第 11 页对照改动前后。修复了 `communale.` 和后续正文因行末空格造成的词内断裂和字母错位。原生绘制使用原书逐字坐标，截图的可读文本与系统浏览器绘制的参考页一致。

同一个 SVG 文字段内，单独指定 `x` 或 `y` 的字符可以开始新的定位片段。连字跨越这一边界时按片段重新塑形，组合重音仍与原字一起绘制。选区、点击命中和 CFI 继续指向原文。 [SVG 文字中的连字](https://www.w3.org/TR/SVG2/text.html#Typography)

《Sous le vent》两版第 2 页和第 5 页的书稿保留了 `Thierry` 的原文字符，`x` 坐标却按字体中的 `Th` 连字分配。原生绘制在简单横排文字的坐标数、词内塑形和连字后的位置均吻合时，按字形簇使用整段坐标。第 5 页的两端对齐词距直接取自书稿坐标，下一词从自己的首字坐标继续核对。选区和 CFI 继续指向原字符。一般的逐字及部分坐标列表沿用 SVG 定位规则。第 11 页首行保留书稿指定的宽词距。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html) · [SVG 文字规范](https://www.w3.org/TR/SVG2/text.html)

含声明式动画的独立 SVG 书页、XHTML 内嵌图形和书包内插图按原稿的静态属性绘制。动画节点及其内容不参与绘制、文字索引或 `switch` 图形分支选择。有效的相邻图形、文字及链接继续可用，CFI 路径仍按原件中的节点次序计数。 [SVG 静态处理模式](https://www.w3.org/TR/SVG/latest/conform.html#static-mode)

独立 SVG 固定书页按 `viewBox` 的宽高确定原尺寸，并以其原点换算图形、文字和书签坐标。同一份 SVG 作为插图时按图片自身的固有尺寸与比例绘制。遇到缺少可用页内尺寸的旧固定版式 EPUB，阅读器可使用书包中 `rendition:viewport` 的数值宽高，先取对应书脊项的声明，再取整本书的默认值。单页和对开页使用同一套书页尺寸。 [EPUB 固定版式书页尺寸](https://www.w3.org/TR/epub-33/#sec-fxl-content-dimensions) · [旧版 EPUB 视口元数据](https://idpf.org/epub/301/spec/epub-publications-20140626.html#property-viewport)

书包内的 SVG 插图可以用 `图.svg#局部名` 选择作者定义的 `view`，也可以用 `svgView(...)` 指定视图盒、宽高比与变换。XHTML 插图、CSS 背景、SVG 图片和图片预览沿用同一个原生视图。不同片段分别解析、测量和缓存，同一资源的多个视图可同时显示。遇到无法解析的片段时，使用图形原有的完整视图。 [SVG 视图规范](https://www.w3.org/TR/SVG2/linking.html#SVGFragmentIdentifiers)

固定书页的 CSS 蒙版和 SVG 滤镜 `feImage` 可使用书包内 SVG 的命名视图或 `svgView(...)`。图像蒙版按选定视图的尺寸和作者指定的透明度或亮度模式合成，滤镜输入按选定视图和参考框绘制。直接指向 `mask` 元素或可绘制图形的链接沿用既有定义，无法定位的资源显示为透明。 [CSS 图像蒙版](https://www.w3.org/TR/css-masking-1/#the-mask-image) · [SVG 滤镜图像输入](https://www.w3.org/TR/filter-effects-1/#feImageElement)

SVG 竖排文字按原书的 `writing-mode` 和 `text-orientation` 布置，支持常见旧式 `tb` 和 `tb-rl` 写法。混排时保留汉字和标点的竖排字形，拉丁文字可侧转，也可显式设为直立。逐字坐标和偏移使用书页物理坐标，锚点和 `textLength` 沿文字前进方向计算。路径文字以曲线切线为基准，填充、描边、裁剪和选区沿用同一字形位置。 [SVG 文字排版规范](https://www.w3.org/TR/SVG2/text.html#TextLayoutAlgorithm) · [CSS 竖排字形方向](https://www.w3.org/TR/css-writing-modes-3/#text-orientation)

固定版式 SVG 按文档内和书包内样式表的 `white-space` 规则处理空格及显式换行，并支持旧书的 `xml:space`。保留的换行在横排中向下推进，在竖排中沿作者指定的列方向推进，按 `line-height` 设置间距。每行独立应用文字对齐，逐字坐标、路径文字和裁剪共用原生字形。书内定位和选取保留对应字符的原文偏移。 [SVG 多行文字](https://www.w3.org/TR/SVG2/text.html#TextLayoutPreFormatted) · [CSS 空白处理](https://www.w3.org/TR/css-text-3/#white-space-property)

## 字距、排版与形状

SVG 与 XHTML 的 `word-spacing` 按原文元素的样式为普通空格和不换行空格增减宽度，与字距叠加。词距和字距可使用 CSS 长度算式，`em` 按元素字号解析，`initial` 恢复默认间距。折叠空格沿用提供该空格的原文样式。词距参与横排和竖排的断行，并保留 SVG 指定的绝对字符坐标。竖排字形的选区按实际定位的字形计算。 [CSS 词距](https://www.w3.org/TR/css-text-3/#word-spacing-property) · [CSS 长度算式](https://www.w3.org/TR/css-values-4/#calc-func)

`font-kerning: none` 关闭字体自带的字偶间距调整。`normal` 和 `auto` 恢复系统字体的调整。字距与词距仍可独立叠加，SVG 逐字指定的绝对坐标仍由原书决定。 [CSS 字偶距](https://www.w3.org/TR/css-fonts-4/#font-kerning-prop)

SVG 和 XHTML 的 `font-variant-ligatures` 支持普通、可选、历史连字及上下文替代字形。关闭可选连字时仍由字体塑形保留书写系统所需的连字。`font-feature-settings` 可指定字体中的 OpenType 特性，例如比例数字。字形按字体内默认设置、`@font-face` 声明、连字属性及显式特性的顺序解析。文字仍保留源字符范围，字形变化后的宽度用于绘制、选区和书内定位。 [CSS 字体特性优先级](https://www.w3.org/TR/css-fonts-4/#feature-precedence) · [CSS 连字属性](https://www.w3.org/TR/css-fonts-4/#font-variant-ligatures-prop)

SVG 和 XHTML 按书稿的 `font-family` 顺序为缺字选择可覆盖整字素的字体，先尝试作者指定的内嵌或系统字体，再使用系统回退。内嵌衬线字体缺少国际音标及语音扩展字形时，若书稿所列字体也未覆盖，优先采用可用的衬线字形。《Sous le vent》将小型大写姓名编码在这些区段。正文绘制使用回退字形的度量，SVG 的绝对定位沿用原稿坐标，选区和 CFI 继续指向原文字素。 [CSS 字体匹配](https://www.w3.org/TR/css-fonts-4/#font-matching-algorithm) · [OpenType OS/2 字体分类](https://learn.microsoft.com/en-us/typography/opentype/spec/os2#panose)

Mac 离屏原生绘制对照《Sous le vent》两种 EPUB 版本的第 2、5、12 页。第 2、5 页的小型大写改用衬线字形，原生选区的横向起点均保持在 0.02 pt 容差内，第 12 页的图像像素一致。M5 iPad 模拟器的 Core Text 诊断核对了同一内嵌字体和作者显式备选字体的顺序。 [EPUB 3 社区样书](https://idpf.github.io/epub3-samples/30/samples.html)

书内同一字体族的 `@font-face` 可以用 `unicode-range` 为不同文字提供分包字库。支持单个码位、闭区间、末尾通配符及逗号分隔的并集。每个字库只用于声明范围与实际字形覆盖的交集，同样式有重叠时优先用后声明且能绘制该字素的字库。缺字沿字体列表继续查找。Mac 回归用拉丁字母与希腊字母混排验证了重排 XHTML、固定 SVG，以及固定页的逐字坐标、选区和 CFI。M5 iPad 模拟器上的字体诊断核对了同一组分包字库的使用顺序。 [CSS 字符范围与复合字体](https://www.w3.org/TR/css-fonts-4/#unicode-range-desc)

固定版式 SVG 的文字可按作者指定的 `inline-size` 自动折行。百分比在横排中以视口宽度为准，在竖排中以视口高度为准。SVG 层按 `white-space`、`word-break`、`overflow-wrap` 和实际字形的进宽安排换行，并逐行应用对齐及作者指定的行高。启用溢出裁剪时，字形、文字选区和命中区域共用裁剪后的几何。折行前后的书内文字定位共用原文偏移。 [SVG 自动折行](https://www.w3.org/TR/SVG2/text.html#TextLayoutAutoWrapped)

书页声明 `text-overflow: ellipsis` 时，原生绘制在溢出行的阅读方向末端留出省略号的位置。横排依双向文字的实际显示顺序决定保留哪些字形，竖排使用纵向的省略号。省略号沿用文字元素的字体、填色和描边。选区仍对应绘制出的原文字，搜索和朗读使用完整原文。被省略字词的搜索结果和书内位置跳转到对应行的省略号。 [SVG 文字溢出规范](https://www.w3.org/TR/SVG2/text.html#TextOverflowProperty)

固定版式 SVG 的 `shape-inside` 可用圆、椭圆、多边形和 SVG 图形指定排版区域。图形可位于本页或 EPUB 书包内，按声明顺序接续正文。每行按形状内的可用区间折行，绕开路径镂空和 `shape-subtract` 排除区，并应用 `shape-padding` 和 `shape-margin`。横排遵循实际文字方向，竖排支持两种列推进方向。绘制、链接和选字使用同一裁剪路径，全文搜索和朗读继续使用原文。 [SVG 2 候选推荐规范的形状排版](https://www.w3.org/TR/2018/CR-SVG2-20180807/text.html#ShapeInsideProperty)

旧版 Inkscape 的 `flowRoot` 使用同一套原生形状排版。阅读器按顺序处理 `flowRegion` 的轮廓以及局部和全局排除区，保留 `flowPara` 段落、空段落、`flowSpan` 行内样式，以及 `flowLine` 和 `flowRegionBreak` 指定的换行与换区。区域轮廓沿用 Inkscape 的排版用途。选字、搜索和书内定位以原 SVG 的节点与字偏移为准。 [SVG 1.2 流式文字草案](https://www.w3.org/TR/2004/WD-SVG12-20041027/flow.html) · [Inkscape 旧版流式文字实现](https://sources.debian.org/src/inkscape/0.47.0-2/src/sp-flowtext.cpp)

矩形和椭圆的百分比半径按当前 SVG 视口的对应轴计算。`auto` 使用另一轴已解析的长度，显式零半径使矩形保持直角或使椭圆为空。图形绘制、裁剪和链接命中使用同一条路径。 [SVG 几何属性](https://www.w3.org/TR/SVG2/geometry.html#RxProperty)

SVG 路径支持紧凑数字、指数和相邻弧标志。路径数据遇到语法错误时，绘制截至错误前的最后一段完整线段，后续图形和正文继续显示。空路径不绘制。书页、书包内 SVG、裁剪、路径文字和点按命中共用解析出的几何。CSS `path(...)` 继续要求完整有效的路径。 [SVG 路径解析与错误处理](https://www.w3.org/TR/SVG2/paths.html#PathDataErrorHandling)

## 路径、基线与路径文字

固定版式 SVG 的 `d` 几何可由行内样式或书包内样式表指定。有效的 `path(...)` 或路径字符串按 CSS 层叠覆盖原属性，支持自定义属性、显式继承和 `none`。声明语法无效时沿用层叠中优先级较低的有效几何。变量展开后仍无效的几何按初始值处理。引用实例、裁剪、路径文字和书内链接共用计算后的图形。 [SVG d 几何属性](https://www.w3.org/TR/SVG2/paths.html#TheDProperty) · [CSS d 属性](https://developer.mozilla.org/en-US/docs/Web/CSS/Reference/Properties/d)

固定版式 SVG 的 `foreignObject` 在指定矩形内使用原生 XHTML 排版。段落、图片、表格、公式和内嵌 SVG 随外层图形一起变换和裁剪。选区、链接命中和图形位置使用相同的变换，文字保留原书的位置和 CSS 颜色。书包中作为图片使用的 SVG 也绘制其内嵌的静态 XHTML 文字。 [SVG 内嵌内容规范](https://www.w3.org/TR/SVG2/embedded.html#ForeignObjectElement)

固定版式书页和书包内独立 SVG 支持 `switch` 条件分支。阅读器按文档顺序选取符合系统语言和所需扩展的第一个图形分支。语言支持区域和文字子标签匹配，扩展支持静态 XHTML 与 MathML。绘制、选区、链接和正文检索共用选中的分支，保留该分支在原件中的 CFI 路径。重启后系统语言发生变化时，阅读器按当前语言重新建立正文索引。 [SVG 条件处理](https://www.w3.org/TR/SVG2/struct.html#ConditionalProcessing)

固定版式 EPUB 的原生阅读器支持 SVG `text` 和 `tspan` 的基线坐标、文字对齐、字体、填色和图形变换，以及逐字 `x`、`y`、`dx`、`dy` 和 `rotate` 列表。列表按 Unicode 码点及嵌套关系应用，组合字符和连字保留 Core Text 的塑形结果。绘制、选字、书内链接和高亮共用坐标变换，固定页缩放后仍能用原 CFI 返回同一段文字。 [SVG 文字规范](https://www.w3.org/TR/SVG2/text.html)

固定页横排 SVG 使用 `dominant-baseline` 与 `alignment-baseline` 指定字母、居中、悬挂、表意文字和数学基线，以及文字顶边或底边。Core Text 提供字形与字体基线度量，旧版 SVG 的 `text-before-edge` 和 `text-after-edge` 分别对齐文字顶边和底边。`baseline-shift` 支持上标、下标、长度与基于行高的百分比。嵌套偏移相加，后续文字沿用各自的基线。路径文字沿曲线法线应用偏移，绘制、裁剪、选区和链接共用位移后的字形几何。 [SVG 基线规则](https://www.w3.org/TR/SVG2/text.html#DominantBaselineProperty) · [CSS 基线偏移](https://www.w3.org/TR/css-inline-3/#baseline-shift-property)

Mac 适页和原尺寸回归核对了字体度量、嵌套上移与下移、路径文字、符号实例和原文定位。iPad 模拟器从书库打开样书，按截图复核文字及裁剪的位置，点击位移后的文字链接到达第 2 页。

`textLength` 按作者指定的长度调整固定页文字。默认的 `spacing` 调节字形间距，`spacingAndGlyphs` 同时沿行进方向缩放字形。嵌套片段先计算自己的长度，再作为整体参与外层调整。排版使用字形簇的前进距离，重音和连字保留原有塑形。调整后的几何用于文字对齐、路径排字、字形裁剪、选区和链接命中。Mac 适页与原尺寸回归核对了两种调整方式、嵌套片段、从右到左的文字、组合重音及 CFI。iPad 模拟器从书库打开样书，按截图核对字形和裁剪，并长按调整后的文字打开选区菜单。 [SVG 文字长度与定位](https://www.w3.org/TR/SVG2/text.html#TextElement)

SVG 文字的填色和描边支持实色、渐变及重复图案，各自应用透明度。Core Text 提供塑形后的字形及原文范围，SVG 层沿用图形的渐变、图案和描边规则绘制定位后的字形轮廓。`objectBoundingBox` 使用整个 `text` 元素的字形盒，单独定位的 `tspan` 和 `textPath` 也共用这个坐标系。渐变和图案可引用当前文档或 EPUB 书包内的定义，来自样式表的相对引用按样式表位置解析。失效引用沿用作者指定的后备颜色，无后备时保留文字几何。`paint-order` 决定描边位于填色上方或下方，线宽、接角、虚线和 `non-scaling-stroke` 沿用图形的描边计算。选区、链接及 CFI 继续采用字形对应的原文范围。 [SVG 文字绘制](https://www.w3.org/TR/SVG2/text.html#TextRenderingOrder) · [字形包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

Mac 适页和原尺寸回归核对了描边顺序、局部样式、透明度、曲线字形和原文定位。iPad 模拟器从书库打开同一份样书，核对页面色值，并长按描边标题打开选区菜单。

Mac 适页和原尺寸回归还核对了跨 `tspan` 的整段渐变、用户坐标系中的渐变描边、曲线路径字形上的书包图案、失效引用的填色结果，以及链接、选区和 CFI。iPad 模拟器从书库打开该样书，按截图色值核对了渐变、描边、曲线文字和后备颜色，并长按字形打开选区菜单。

原生 `textPath` 的对齐排版支持内联路径，也支持引用同页或书包内独立 SVG 的路径及基本图形。引用形状按文字所在视口解释长度和百分比，应用形状自身的变换。独立 SVG 资源以静态方式解析，使用该文件内嵌的样式，只提取被引用形状的几何。按路径长度计算起始偏移，以字形中心处的切线和法线确定位置和朝向，支持反向行进、单闭合路径绕行及开放路径裁切。同一个字形变换用于绘制、命中、选区、高亮和书内链接。路径定义可放在 `defs` 内，局部几何可通过 `use` 实例化。 [SVG 路径文字规范](https://www.w3.org/TR/SVG2/text.html#TextPathElement)

`textPath method="stretch"` 取 Core Text 塑形后的字形轮廓，将轮廓各点沿路径的法线重新定位，再由 Core Graphics 填充。选区底色、高亮、文字命中、裁剪和蒙版复用同一套曲线映射，书内链接与批注继续使用原文字范围。一个字形组没有可用轮廓时沿用切线定位。 [SVG 拉伸排版规则](https://www.w3.org/TR/SVG2/text.html#TextPathElementMethodAttribute)

Mac 阅读窗口与 iPad 模拟器从正常阅读入口打开固定版式样书，同一行同时跨过斜直线与曲线。截图核对了基线、字形角度与选区，Mac 双击和 iPad 长按均只选中预标的 Copper。自动回归覆盖适页与原尺寸、起始偏移、开放路径裁切、链接及原文锚点。跨文件回归另核对了源 SVG 的内嵌样式、转义片段和引用处的百分比视口。Mac 阅读窗口和 iPad 模拟器从书库打开跨文件样书，核对曲线字形的绘制坐标，点按链接后均到达目标页。

拉伸排版回归比较了同一字形在曲线与直线上的绘制像素，核对适页和原尺寸下的选区、文字链接以及裁剪文字的镂空。Mac 阅读窗口和 iPad 模拟器从书库打开包含两种排版方式的样书，截图确认拉伸的字形轮廓沿曲线弯曲，点击弯曲字形后均到达第 2 页。

## 图像、实例和嵌套视口

固定页中的 SVG 位图先在其自身坐标系内按 `preserveAspectRatio` 裁切、等比对齐或拉伸，再应用旋转、镜像和页面缩放。点击时将触点反向映射到实际画出的区域，链接热区与位图同幅变化。 [SVG 图片规范](https://www.w3.org/TR/SVG2/embedded.html#ImageElement)

SVG `image` 的 `transform-box: fill-box` 和 `stroke-box` 都以 `x`、`y`、`width`、`height` 确定的图片定位矩形为参考。省略一项尺寸时可按资源比例推算。百分比位移和变换原点基于定位矩形，图片在矩形内的对齐、裁切或留白再随变换一起绘制。位图、外部 SVG 和缺图时的替代文字沿用相同坐标，图片链接和书签使用变换后的绘制区域。 [CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box) · [SVG 嵌入内容定位](https://www.w3.org/TR/SVG2/embedded.html#Placement)

旧版原生预检会拒绝带图片变换参考框的样书。Mac 适页和原尺寸回归核对了旋转位图、按固有比例确定高度的 SVG 图片、图片留白、图形书签和缺图替代文字。iPadOS 27.2 的 M5 模拟器使用 Release 阅读器从系统文件入口打开样书，截图确认了两幅图片的显示比例。点按留白留在第 1 页，点按实际画出的位图进入第 2 页。入库 EPUB 与输入文件的 SHA-256 一致。

原生 SVG `use` 可复用同页的图形、图形组、符号和嵌套 SVG，也可指向书包内独立 SVG 的片段或根元素。每个实例独立应用位置、变换、视口尺寸、纵横比及裁剪，符号可用 `refX` 和 `refY` 指定定位点。子元素继承引用处的样式，并在定义所在文档内匹配样式表。跨文件传入的渐变和图案沿用原声明所在文档的引用。缺失、循环和书包外引用按空图形处理。实例内的装饰文字随图形绘制，正文按原有范围选取。书内链接和图形定位使用裁剪后的实例几何。 [SVG 图形复用规范](https://www.w3.org/TR/SVG2/struct.html#UseElement)

Mac 适页与原尺寸回归核对了嵌套实例、跨文件的同名渐变、图形定位和正文选区。iPad 模拟器从书库打开样书并核对绘制色值，点按裁剪区外留在原页，点按可见的外部 SVG 实例进入第 2 页。

固定版式 SVG 的 `image` 和 XHTML 的 `img` 可以显示书包内独立的 SVG 图片。阅读器优先识别 EPUB 清单中的媒体类型，给图片分配独立视口，以原生路径绘制图形、文字、渐变和局部裁剪。SVG `image` 按父元素指定的对齐、裁切和变换放置，XHTML `img` 使用图片自身的视口比例设置。图片以静态资源绘制，内部文字、链接和外部资源不进入宿主书页的阅读顺序或点击流程。原有图片预览复用同一绘制过程。 [EPUB 媒体类型](https://www.w3.org/TR/epub-33/#sec-core-media-types) · [SVG 图片处理模式](https://www.w3.org/TR/SVG2/conform.html#processing-modes-for-svg-sub-resource-documents)

固定版式书页的 XHTML `object` 可以显示书包内可解码的静态 SVG 或位图，沿用插图尺寸、裁剪、图片详情和书内链接。图片成功读取时，替代内容退出绘制和正文索引。图片缺失、损坏或类型无法显示时，使用书中原有的替代内容，保留原文锚点。远程资源和活动文档由原书的替代内容承接。 [HTML object 元素](https://html.spec.whatwg.org/multipage/iframe-embed-object.html#the-object-element)

SVG 插图可以引用同一书包内的位图和其他 SVG，包括 `foreignObject` 中的 XHTML 图片和 CSS 背景图。相对路径按声明所在文件解析。内层图片沿用各自的尺寸、纵横比、裁剪和变换。同一子图可在多个位置独立绘制。缺失资源沿用原有替代内容规则，循环引用停止在重复的分支。书页与图片详情共用这套绘制逻辑。 [SVG 图片引用](https://www.w3.org/TR/SVG2/embedded.html#ImageElement)

图像引用中的 `data:` 地址可携带 Base64 或百分号编码的图片字节。SVG 图片、XHTML 插图、CSS 背景与蒙版及 SVG 滤镜的图片输入复用原生图片读取。内嵌 SVG 拥有自己的视口和局部片段，内部图像也可直接使用数据地址。位图按实际格式和像素上限校验，内嵌 SVG 和位图的解码字节上限分别为 4 MiB 和 16 MiB。损坏或不支持的图片沿用宿主的替代内容。普通书内链接继续按原件的章节和锚点定位。 [EPUB 数据地址](https://www.w3.org/TR/epub-33/#sec-data-urls) · [RFC 2397](https://www.rfc-editor.org/rfc/rfc2397.html)

Mac 阅读窗口和 iPad 模拟器从书库打开同一本 SVG 样书，截图核对了透明区域、旋转裁切、蒙版中的 SVG 图片和百分比尺寸。两端均验证了点击外层图片链接可跳到目标页。iPad 模拟器还打开图片详情并核对预览内容。

嵌套 `svg` 先在父级用户坐标中确定视口的位置与尺寸，再以自己的 `viewBox` 和 `preserveAspectRatio` 映射子元素。各层子元素的百分比以最近的视口为基准。默认裁切跟随视口的旋转或其他仿射变换，并与 `clipPath` 取交集。可见溢出沿用外层裁切。绘制、链接命中、文字选区与图形定位共用这些几何。蒙版内容以及书包内嵌入的 SVG 图片也采用这套视口变换。 [SVG 嵌套视口](https://www.w3.org/TR/SVG2/coords.html#EstablishingANewSVGViewport) · [SVG 溢出规则](https://www.w3.org/TR/SVG2/render.html#OverflowAndClipProperties)

## 变换参考盒与图像采样

Mac 阅读窗口和 iPad 模拟器打开嵌套视口样书，截图核对了百分比定位、`meet` 和 `slice`、可见溢出、零尺寸以及蒙版中的视口。两端点按旋转视口的裁切外区域都停在原页，点按保留区域都打开了目标页。适页和原尺寸的回归另核对了选区和图形定位。

原生 SVG 支持样式表和行内 CSS 声明的二维平移、旋转、缩放、错切及矩阵列表。百分比平移和 `transform-origin` 以最近的 SVG 视口为基准。对于基础图元，作者可用 `transform-box: fill-box` 或 `stroke-box` 指定填充盒或描边盒。XHTML 中最外层 SVG 的 CSS 旋转使用其布局盒确定默认中心和裁切位置。变换同时作用于图形、文字、路径文字、裁剪及实例，绘制、选区、书内链接和图形书签共用变换后的坐标。 [CSS 二维变换](https://www.w3.org/TR/css-transforms-1/#transform-property) · [CSS 变换原点与参考盒](https://www.w3.org/TR/css-transforms-1/#transform-origin-property)

SVG 文字的 `fill-box` 取排版后字形格的整体包围盒，`stroke-box` 还计入字形的描边范围。虚线图样和描边透明度不改变参考框。百分比位移和旋转原点按同一文字元素的参考框计算，绘制、原文选区、书内链接及作为裁剪素材的字形按相同变换定位。 [SVG 包围盒规范](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes) · [CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box)

Mac 原生回归在适页和原尺寸下核对了旋转字形的中心、选区、链接和 CFI，也核对了实线、虚线和透明描边的参考框及按字形范围移动的裁剪。iPadOS 27.2 的 M5 模拟器用 Release 阅读器从系统文件入口打开同一 EPUB，读取截图像素确认红色文字已旋转、绿色文字裁剪已平移。点按实际绘出的红色字形后打开第 2 页。入库文件与输入 EPUB 的 SHA-256 一致。

SVG 图组 `g` 和链接容器 `a` 的 `fill-box` 使用子元素变换后的几何边界，`stroke-box` 还计入完整描边。子组、`use` 实例和嵌套 SVG 的几何先换算到组内坐标。裁剪改变可见区域及命中范围，参考框依旧取裁剪前的几何。`display: none` 的子元素不参与计算。 [SVG 容器包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes) · [CSS 变换参考框](https://www.w3.org/TR/css-transforms-1/#transform-box)

Mac 原生回归在适页及原尺寸下核对了图组旋转支点、未裁剪的参考框、完整透明描边、实例及嵌套视口的定位、链接和文字 CFI。iPadOS 27.2 的 M5 模拟器用 Release 阅读器从系统文件入口打开合成 EPUB。截图核对了旋转后对齐的红蓝图形、蓝色图形的裁剪边和两个绿色图形的位置。点按红色图形到第 2 页，入库文件与原件的 SHA-256 一致。

SVG `use` 实例可指定自己的 `fill-box` 或 `stroke-box`。先按 `x`、`y` 和实例视口定位引用内容，再以实际图形及完整描边的边界计算百分比位移和旋转原点。引用书包内文件时，使用该文件的样式以及实例传入的 CSS 变量。实例上的裁剪、书内链接和书签沿用最终绘制坐标。 [SVG 实例定位](https://www.w3.org/TR/SVG2/struct.html#UseElement) · [SVG 包围盒](https://www.w3.org/TR/SVG2/coords.html#BoundingBoxes)

Mac 原生回归在适页和原尺寸下核对了带偏移的实例旋转、裁剪后的链接、透明虚线描边、嵌套引用和外部符号的书签坐标。iPadOS 27.2 的 M5 模拟器用 Release 阅读器从系统文件打开样书，截图核对了三种实例的显示位置，点按来自书包内另一文件的绿色符号后显示第 2 页。入库文件的 SHA-256 与原件一致。

Mac 适页和原尺寸回归核对了移动后的裁剪链接、不同参考盒的变换原点、路径文字、选区和图形书签。iPad 模拟器从书库打开同一样书，核对了变换后的屏幕像素，点按裁剪区外留在原页，点按可见图形后跳到 XHTML 页并核对其中的 SVG 旋转。

固定页的 SVG 矢量图形由 Core Graphics 绘制。`path` 的椭圆弧按端点、半径、旋转与弧长和扫向标记计算，支持相对坐标、紧凑标记及半径修正。矢量路径的填充、描边、书内链接热区和图形书签使用同一份变换后的几何。[SVG 路径规范](https://www.w3.org/TR/SVG2/paths.html#PathDataEllipticalArcCommands)

固定书页内的 SVG 图元、嵌套视口、嵌入内容和 `use` 定位可用 `calc()`、`min()`、`max()` 和 `clamp()` 计算尺寸。百分比按 SVG 视口的宽、高或归一化对角线解析。绘制、裁剪和书内链接使用相同的计算结果。 [SVG 几何属性](https://www.w3.org/TR/SVG2/geometry.html) · [CSS 数学函数](https://www.w3.org/TR/css-values-4/#math)

SVG 图形按继承后的 `shape-rendering` 提示绘制填充和描边。`crispEdges` 和 `optimizeSpeed` 关闭这些路径边缘的抗锯齿，`geometricPrecision` 开启抗锯齿，`auto` 沿用系统绘制设置。提示在绘制时作用于各图形，书页坐标、书内链接热区和文字选区沿用原版几何。 [SVG 图形渲染提示](https://www.w3.org/TR/SVG2/painting.html#ShapeRendering)

固定页中 SVG `image` 元素加载位图时，按 SVG 属性和 CSS 层叠结果应用 `image-rendering`，包括继承、CSS 变量及旧稿使用的 `optimizeSpeed`、`optimizeQuality`。`crisp-edges` 使用最近邻，`smooth` 和 `high-quality` 使用不同的平滑采样设置，`auto` 沿用绘制环境的采样。`pixelated` 根据各轴的实际设备像素选择最近的整数倍，在整数倍上保留像素边缘，非整数倍再作一次轻度平滑。中间缓冲区超过 4,194,304 像素时直接使用最近邻。嵌套 SVG 保留独立样式，由内部的位图元素决定采样。链接及裁剪继续使用元素的原版几何。 [SVG 图像绘制提示](https://www.w3.org/TR/SVG2/painting.html#ImageRendering) · [CSS 图像缩放](https://www.w3.org/TR/css-images-3/#the-image-rendering)

Mac Release 阅读窗口从正常入口打开合成固定页，在屏幕截图中对同一幅两像素黑白素材取样。两组最近邻样本的黑白交界均无混色像素，两组平滑样本分别有 110 和 109 个混色像素，两组 `pixelated` 样本均为 2 个。iPad Release 已完成构建，图像缩放的真机交互仍待核对。

固定页按 SVG 的绘制顺序和元素计算后的 `pointer-events` 确定书内链接、图片预览和指针取字的目标。`none` 允许点按穿过装饰，其他模式可按填充、描边或图形包围盒响应，使用同一几何变换和裁剪。未绘制的路径也可按作者指定的模式作为热区，透明度独立用于绘制，`visibility` 只限制要求可见的命中模式。文字按字格命中，禁止指针交互的可见文字仍可从原文搜索或用书内位置找回。 [SVG 点击区域规范](https://www.w3.org/TR/SVG2/interact.html#PointerEventsProperty)

## 文字、描边与标记

固定版式的 SVG 文字在 `display:none` 的图形组或 XHTML 容器内时，从搜索、无障碍正文和朗读中跳过。SVG `visibility:hidden` 同样排除这些文字，并保留字形的排版空间。子段显式设为 `visibility:visible` 时可绘制、选取、搜索和朗读。原文范围和 CFI 保持一致，已有索引在下次书内搜索时更新。 [SVG 渲染树与可见性](https://www.w3.org/TR/SVG2/render.html#VisibilityControl)

固定页在解析 SVG 文字时遵循样式级联。设为 `display:none` 的内联文字及其子元素退出字形排版，后续可见字符继续使用该文字元素的坐标列表。复用文字生成的裁剪轮廓也按可见排版生成。可见字符的 CFI 沿用原书节点路径和节点内偏移。 [SVG 文字排版与可见性](https://www.w3.org/TR/SVG2/render.html#VisibilityControl)

Mac 原生回归在适页和原尺寸下核对了逐字坐标、选区、CFI、检索段落及两条等价复用文字裁剪的绘制结果。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器中打开固定版式样书。原始截图中，含省略片段的正文与对照行左右边界一致，复用文字裁剪和直接绘制的字形左右边界各相差一个像素。该样本还核对了样式级联恢复可见的字符，入库原件与输入 EPUB 的 SHA-256 一致。

描边先在图形自己的坐标系中应用线宽、端点、接角和虚线样式，再把描边轮廓变换到页面坐标系。绘制、书内链接命中和图形定位共用轮廓。回归覆盖非等比变换、虚线空隙、路径长度校准及填充和描边透明度。

SVG 图形的 `paint-order` 可指定填充、描边和路径标记的先后顺序，省略的操作按默认次序补到末尾。图形的整体透明度、裁剪和滤镜应用于绘制完成的组合。`vector-effect="non-scaling-stroke"` 在 SVG 外层视口中计算线宽、端点、接角和虚线，因此书内的非等比缩放和错切保持线宽。使用描边宽度作为单位的标记也在该视口设置尺寸。描边的渐变继续使用原图形的坐标，点击采用实际的描边轮廓。阅读器的适页和放大仍整体缩放固定书页。 [SVG 绘制顺序](https://www.w3.org/TR/SVG2/painting.html#PaintOrder) · [SVG 矢量效果](https://www.w3.org/TR/SVG2/painting.html#VectorEffects)

SVG 描边的线宽、虚线段长度和起始偏移支持 `calc()`、`min()` 等 CSS 计算。虚线列表可用空格或逗号分隔，函数内部的空格和逗号仍参与计算。百分比按 SVG 视口的归一化对角线解析，`pathLength` 继续校准虚线及偏移。图形显示、点击区域和按线宽缩放的路径标记共用计算结果。Mac 适页与原尺寸回归均核对了虚线及间隙的像素、书内链接命中、标记尺寸和字形描边。 [SVG 描边与虚线](https://www.w3.org/TR/SVG2/painting.html#StrokeProperties) · [CSS 计算](https://www.w3.org/TR/css-values-4/#calc-notation)

iPad Pro 13 英寸（M5）模拟器使用 iPadOS 27.2 和 `b41fc7e` 的 Release 阅读器，从书库打开两页合成样书。测试书库由正式 EPUB 导入代码生成，入库原件与样书逐字节一致。截图核对了虚线、间隙、计算后的线宽和路径标记。点击间隙留在第 1 页，点击有颜色的虚线段进入第 2 页并显示目标正文。真机与系统「文件」选择器路径待复核。

Mac 适页和原尺寸回归核对了嵌套视口、错切后的渐变描边、`use` 引用、标记叠放和链接命中。iPad 模拟器从书库打开同一份样书，检查了线宽、虚线、标记尺寸和各层覆盖处的色值。

SVG 图表的 `marker-start`、`marker-mid` 和 `marker-end` 按原路径顶点绘制起点、接点及终点标记。自动方向由相邻曲线切线确定，起点可反向，也可指定固定角度。椭圆弧转成 Core Graphics 曲线后，标记仍只落在作者声明的顶点。标记可继承自父图形，可引用同文档或书包内 SVG 定义，按线宽或用户坐标设置尺寸，并应用独立视口、参考点和默认裁剪。标记内图形的 `context-fill` 和 `context-stroke` 使用引用图形的填充或描边，渐变沿用该图形的坐标。标记作为装饰绘制，正文选区、图形书签和链接命中继续使用原图形。 [SVG 标记规范](https://www.w3.org/TR/SVG2/painting.html#Markers)

Mac 适页和原尺寸回归核对了箭头方向、椭圆弧接点、标记独立裁剪、渐变继承、循环引用和原链接命中。iPad 模拟器从书库打开同一份样书，并对照实际页面的标记位置与色值。

## 渐变与颜色插值

图形填充和描边可直接引用同一文档或书包内独立 SVG 的线性与径向渐变，本页的渐变也可引用书包内的模板。CSS 相对路径基于声明所在的样式表，纯片段仍在当前文档查找。Swift 在各定义所属文档内解析色标样式，继承的色标从使用模板的渐变取得 `currentColor`。外部 SVG 按静态资源解析，允许其模板继续引用同文件中的定义。无效的画笔地址使用作者指定的后备颜色，省略后备颜色时保留透明。Core Graphics 按引用处元素的包围盒或 SVG 用户坐标绘制，并将渐变裁在填充或描边轮廓内。线性渐变和焦圆位于终止圆内的径向渐变支持延伸、重复及镜像延伸。焦圆越界时，径向重复和镜像也按原始圆的位置与半径绘制，锥形着色区或等半径条带之外保持透明。焦圆内切时，Swift 根据通过切点的圆直接计算重复或镜像的渐变位置。切线外侧及重复周期小于采样间距的区域使用色标按区间长度加权后的平均色，沿用作者指定的插值色彩空间和透明度。 [SVG 渐变规范](https://www.w3.org/TR/SVG2/pservers.html#RadialGradients) · [CSS 相对 URL](https://www.w3.org/TR/css-values-4/#relative-urls)

渐变回归在适页和原尺寸下核对色值、非等比变换、色标硬边、透明度、图形链接与书签。跨文件样书另外验证了样式表路径、渐变色标克隆、模板继承、循环引用和无效地址的后备颜色。Mac 阅读窗口和 iPad 模拟器从书库打开样书，截图核对填充、描边及后备颜色，点击带渐变的图形都到达第 2 页。

焦圆越界另用合成固定版式 EPUB 回归，覆盖扩张锥形、收缩锥形和沿轴平移的等半径圆，核对周期前后的色值、锥外透明、圆完全覆盖时的空白以及图形内链接。iPad 模拟器从书库打开样书，截图复核了重复填充、镜像描边和锥形区域之外的底色。

焦圆内切样书在 Mac 的适页和原尺寸回归中检验了切线两侧、带旋转的镜像描边、线性 sRGB 平均色、透明度和原图形链接。iPad 模拟器从书库打开同一份样书并对照实际页面色值。

图形填充和描边支持引用同一文档或书包内独立 SVG 的 `pattern`。图案按 `patternUnits` 计算起点和单元尺寸，按 `patternContentUnits` 或 `viewBox` 排布单元内的图形，并应用 `patternTransform`。图案可继承模板，独立 SVG 内的样式和引用按该文件解析。Core Graphics 按绘制密度生成单个图案单元，再重复绘制并裁在填充或描边轮廓内。单元内的图形、文字和图片按原绘制顺序合成，装饰文字不进入书页的可选正文。无效或循环引用沿用作者提供的后备颜色。 [SVG 图案规范](https://www.w3.org/TR/SVG2/pservers.html#Patterns)

Mac 回归在适页和原尺寸下核对了重复单元的位置、位图与透明度、链接命中和文字选区。iPad 模拟器从书库打开样书，核对了本页与书包图案，以及描边、旋转和错切。点按裁剪区外留在原页，点按保留图形跳到含 SVG 图案的 XHTML 页面。

固定页支持引用同一文档或 EPUB 书包内独立 SVG 的 `clipPath`。裁剪以引用处的 SVG 坐标或目标图形及图形组的未裁剪包围盒计算。CSS 相对地址基于声明所在的样式表。独立 SVG 以静态方式解析，形状与裁剪文字使用定义所在文件的内嵌样式，其内部引用在同文件内解析。引用失效时绘制原图形。裁剪定义内的形状、文字和直连 `use` 实例按各自填充规则求并集，嵌套裁剪按交集生效。文字轮廓沿用原生排版的字体、逐字变换和 `textPath`，并按 `use` 实例的样式继承规则排版。裁剪使用字形轮廓，文字的填色、描边和透明度不参与计算。正文绘制、图文链接、图片预览、文字选区和图形书签使用同一裁剪路径。字形的镂空处没有墨迹，也没有链接热区。完全不可见的图形没有可跳转位置。对于彩色 Emoji 等仅含位图的字形，阅读器从 Core Text 绘出的字形覆盖率提取裁剪轮廓。采样按字形自身尺寸进行，适用于 `objectBoundingBox`、`use` 和沿路径拉伸的文字。位图中的镂空保留为透明区域，绘制、链接命中与图形锚点共用同一轮廓。 [SVG 裁剪规则](https://www.w3.org/TR/css-masking-1/#svg-clipping-paths) · [SVG 静态资源](https://www.w3.org/TR/SVG2/linking.html#processingSubresourceDocument)

## 裁剪与引用

固定 SVG 图形和有独立布局盒的 XHTML 元素支持 CSS `clip-path` 的 `circle()`、`ellipse()`、`inset()`、`polygon()`、`path()`、`rect()`、`xywh()` 和 `shape()`。圆角可指定各角的水平及垂直半径，路径及多边形可使用不同的填充规则。百分比及常用长度单位按选定的参考框解析。固定 XHTML 使用排出的盒模型，SVG 使用填充边界、描边边界或最近 `viewBox` 的坐标。裁剪随元素变换并与父级裁剪取交集，绘制、点击、选区和图形定位共用结果。 [CSS 裁剪属性](https://www.w3.org/TR/css-masking-1/#the-clip-path) · [CSS 基本形状](https://www.w3.org/TR/css-shapes-1/#basic-shapes)

书页裁剪定义内的 `use` 可直连本页或书包内 SVG 的基本图形和文字。实例沿用引用处的字体及 CSS 变量，并按定义文件解析图形自身的样式、变换和局部裁剪。指向图形组、另一个实例或缺失目标时，忽略该裁剪定义并保留书页。循环中的裁剪定义按失效引用处理。环外的裁剪引用环内定义时，仍使用自身轮廓。裁剪素材不加入选区或阅读顺序。 [SVG 裁剪定义](https://www.w3.org/TR/css-masking-1/#ClipPathElement) · [SVG 循环引用](https://www.w3.org/TR/SVG2/linking.html)

裁剪声明先通过语法检查，再参与层叠。无效声明让有效的样式表、行内声明或 SVG 呈现属性继续生效，其相对路径仍按原声明所在文件解析。层叠选中的声明在变量代换后才失效时，采用初始值 `none`。SVG 的无效呈现属性也按无裁剪处理，书页仍可正常打开。显式 `inherit` 取父元素的计算值，在当前元素的参考框内绘制。 [CSS 语法错误处理](https://www.w3.org/TR/css-syntax-3/#error-handling) · [CSS 变量代换](https://www.w3.org/TR/css-variables-1/#invalid-variables)

适页和原尺寸回归核对了圆角、非零 `viewBox`、描边边界、原文选区及完全裁掉的图形定位。iPad 模拟器从书库打开合成样书，点按镂空区域后留在第 1 页，点按有效图形后跳到第 2 页，并核对了 XHTML 的裁剪像素。

`shape()` 支持移动、直线、水平线、垂直线、二次与三次贝塞尔曲线、平滑续接、椭圆弧和闭合，支持绝对位置及相对前一端点的位移。曲线控制点可相对参考框、曲线起点或终点，多个子路径可形成镂空。裁剪尺寸、位置、半径、路径坐标和弧的旋转角支持嵌套的 CSS 数学表达式。长度与百分比按裁剪参考框计算，同类型值的比值得到数值，角度在计算时统一为弧度。除 `calc()`、`min()`、`max()`、`clamp()` 外，还支持步进取整与取余、三角与反三角函数、幂与对数、平方根、向量长度、绝对值及符号。裁剪轮廓、文字选区和链接命中使用同一计算结果。 [CSS 参数化路径](https://www.w3.org/TR/css-shapes-1/#shape-function) · [CSS 数学表达式](https://www.w3.org/TR/css-values-4/#math)

固定页裁剪中的 `vw`、`vh`、`vi`、`vb`、`vmin`、`vmax` 及其 `sv`、`lv`、`dv` 变体统一取书页原始视口尺寸。百分比按所选裁剪参考框计算，例如嵌套图形的 `viewBox` 或元素包围盒。横排固定页的绝对裁剪位置支持逻辑起点与终点，水平方向随 `direction` 或 `dir` 改变，`shape()` 的相对位移仍按物理坐标计算。XHTML 和 SVG 的绘制与链接命中共用解析后的裁剪路径。 [CSS 视口单位](https://www.w3.org/TR/css-values-4/#viewport-relative-lengths) · [CSS 位置关键字](https://drafts.csswg.org/css-values-5/#position)

Mac 回归在适页及原尺寸核对了 SVG 和 XHTML 裁剪、嵌套视口、书写方向和链接命中。iPad 模拟器从书库打开同一样书，核对可见边缘和裁剪区外的点按，点按可见链接后验证目标页的两个裁剪区域。

原生电子书样式先按层叠规则计算 CSS 自定义属性，再将结果用于 `var()` 所在的属性。变量名区分大小写，支持 `:root`、继承、局部覆盖、嵌套备用值和循环检测。父元素先展开自己的变量，子元素继承展开后的值。SVG `use` 实例从引用处继承变量。裁剪、填色、图形尺寸和文字样式使用展开后的值，包含变量的蒙版与路径标记简写在展开后分解。变量里的相对资源地址按照使用该变量的样式表位置解析。单个值最多展开 64 KiB，超限时按无效值处理。 [CSS 自定义属性规范](https://www.w3.org/TR/css-variables-1/)

Mac 适页和原尺寸回归核对了继承与局部覆盖、循环与超长值的备用值、跨文件资源地址、SVG 实例覆盖及蒙版。iPad 模拟器从书库打开同一份样书，截图核对裁剪和填色，并验证点按裁剪区外留在原页，点按可见图形跳到第 2 页。

适页和原尺寸回归用等价的 SVG 路径对照曲线像素，并核对混合单位、弧旋转、失效算式、镂空区域和文字选区。iPad 模拟器从书库打开合成样书，截图核对曲线轮廓和计算边界，点按镂空处留在原页，点按可见部分跳到使用计算裁剪的 XHTML 页。

跨文件裁剪回归覆盖适页和原尺寸的嵌套裁剪、不同资源的同名定义、引用处视口、字体轮廓、图片预览、文字选区和图形书签。Mac 阅读窗口和 iPad 模拟器从书库打开样书，截图核对裁剪边界及镂空，点击保留区域均到达第 2 页。

裁剪文字按字形段应用 `visibility`。隐藏文字保留字形进宽，子段显式恢复可见时，其轮廓参与裁剪和链接命中。直接文字和 `use` 引用的文字遵循同一规则。 [SVG 可见性](https://www.w3.org/TR/SVG2/render.html#VisibilityControl) · [SVG 裁剪规则](https://www.w3.org/TR/css-masking-1/#svg-clipping-paths)

Mac 原生回归在适页和原尺寸下，对照实际绘制的字形核对直接文字、`use` 引用、镂空、链接和图形锚点。iPadOS 27.2 的 M5 模拟器从系统文件入口在 Release 阅读器中打开固定版式样书。直接裁剪和 `use` 引用各有 627 个墨迹采样点与对照行一致。点按镂空处留在第 1 页，点按复用字形的轮廓到达第 2 页；入库 EPUB 与输入文件的 SHA-256 一致。

Mac 阅读窗口与 iPad 模拟器从书库打开文字裁剪样书，核对了直接字形、沿路径的引用文字和包围盒坐标。两端点按字形的镂空处都停在原页，点按裁剪后保留的色块都跳转至样书的目标页。

Mac 适页和原尺寸回归用同页实际绘出的位图字形作参照，核对了直接裁剪、沿路径拉伸的引用实例和对象包围盒坐标。iPad 模拟器从书库打开同一样书，点按位图字形的镂空处留在原页，点按保留的环形区域跳至目标页。

## 透明度与蒙版

固定页的 SVG 对象和组、固定 XHTML 独立布局盒支持数值及百分比 `opacity`。Core Graphics 先合成背景、图形、图片、文字及子元素，再应用裁剪和整体透明度。SVG 的填充和描边在同一个透明层内合成，各自保留绘制透明度。嵌套组保留独立的作用范围，明确指定 `inherit` 时使用父元素的计算值。图形几何、正文选区和书内链接沿用原有坐标。 [SVG 对象和组的透明度](https://www.w3.org/TR/SVG2/render.html#ObjectAndGroupOpacity) · [CSS 透明度](https://www.w3.org/TR/css-color-4/#propdef-opacity)

透明度支持数值或百分比的 `calc()`、`min()`、`max()` 和 `clamp()`。百分比使用数值标量乘除，计算结果映射到 0–1 后参与合成。SVG 填充、描边、渐变色标、滤镜填色及 CSS `opacity()` 滤镜复用这套解析。 [CSS 数学表达式类型](https://www.w3.org/TR/css-values-4/#calc-type-checking)

固定页的 SVG 图形、文字和组，以及 XHTML 布局盒支持 `mix-blend-mode` 和 `isolation`。每个混合对象先绘制自身内容，再按绘制顺序与所属组内已绘制的内容混合。滤镜、裁剪、蒙版与整组透明度沿用原生合成，`isolation: isolate` 内的混合从透明背景开始。SVG 的二维变换与单独裁剪保留组外背景。按需隔离书页和作为图片使用的独立 SVG，使阅读器纸张和图片宿主留在合成范围之外。XHTML 多层背景支持 `background-blend-mode`，按原列表位置配对并重复较短的模式列表，在同一个盒子的背景色和图层之间混合。链接、书签和选区使用原有图形与文字几何。 [CSS 合成与混合](https://www.w3.org/TR/compositing-1/)

Mac 适页和原尺寸回归核对了分组合成、百分比与数值表达式、渐变与滤镜、原有链接和文字选区。iPad 模拟器从书库打开同一样书，核对半透明 SVG 的色值，点按图形链接后核对固定 XHTML 与内嵌 SVG 的透明度。

固定页支持引用同一文档或 EPUB 书包内独立 SVG 的 `mask`。蒙版范围和内容可分别使用目标图形的包围盒或引用处的 SVG 坐标。CSS 相对路径基于声明所在的样式表。独立 SVG 以静态方式解析，内部渐变、裁剪、图形引用与嵌套蒙版在同一文件中解析，引用失效的蒙版按全透明覆盖率合成。Core Graphics 复用原生图形、渐变、图片、排版后的文字和嵌套组合绘制蒙版，再按透明度或亮度计算覆盖率。亮度支持 sRGB 与线性 RGB，`mask-mode` 可覆盖源蒙版的 `mask-type`。覆盖率在目标组已合成后应用，绘制时按可见范围及设备像素生成蒙版。蒙版文字按定义文件的内嵌样式排版，支持逐字旋转与 `textPath`，并保存在独立绘制文本中。正文阅读顺序、搜索和选区使用书页原文。图形书签和链接保留原有几何，裁剪路径继续限制点击。[SVG 蒙版规则](https://www.w3.org/TR/css-masking-1/#svg-masks) · [蒙版覆盖率计算](https://www.w3.org/TR/css-masking-1/#mask-processing)

CSS 可通过 `mask` 或 `mask-image` 为固定页图形或独立排版的 XHTML 元素指定多个书内蒙版，SVG `mask` 引用和位图可在同一个列表里使用。各层先按 `mask-mode` 转成覆盖率，再从最底层向上合成，支持 `add`、`subtract`、`intersect` 和 `exclude`。整组覆盖率一次性用于正文。列表中的 `none` 和失效引用视为透明层，单独的 `none` 关闭蒙版。逐层解析 CSS 相对地址，并限制引用展开量、离屏分辨率和像素处理量。 [CSS 蒙版图层合成规则](https://www.w3.org/TR/css-masking-1/#the-mask-composite)

CSS 位图、渐变图像和独立 SVG 图片默认用透明度作为覆盖率，可指定亮度模式。三者支持 `mask-position`、`mask-size`、`mask-repeat`、`mask-origin` 和 `mask-clip`。SVG 元素上的定位和裁切以填充、描边边界或 SVG 视口为基准，再随图形一起变换。固定 XHTML 使用实际排出的盒子和内边距。铺排支持单轴及双轴重复、等距间隔和整张平铺缩放。 [CSS 蒙版图像及定位规则](https://www.w3.org/TR/css-masking-1/#positioned-masks)

引用整个 SVG 文件作蒙版时，阅读器在独立视口内按文件自身的样式和 `preserveAspectRatio` 绘制。尺寸使用固有宽高及比例，缺少固有宽高时由 `viewBox` 比例和定位框决定。读取沿用书包内的静态 SVG 图片规则，图片中的文字、链接和脚本留在资源内部，外部图像和样式表引用不会加载。指向 `mask` 元素的片段地址沿用 SVG 蒙版规则。 [SVG 固有尺寸](https://www.w3.org/TR/SVG2/coords.html#IntrinsicSizing) · [SVG 静态资源模式](https://www.w3.org/TR/SVG2/conform.html#processing-modes)

CSS 渐变蒙版支持线性、径向、锥形及其重复形式，可与位图、独立 SVG 图片和 SVG `mask` 叠加。渐变使用实际图块尺寸，支持隐式色标位置、同色双位置和过渡提示。固定版式背景和蒙版共用插值与透明度计算，支持显式 sRGB、线性 sRGB、Display P3、线性 Display P3、Oklab 和 OkLCh。OkLCh 支持较短、较长、递增和递减的色相路径，色相独立于预乘透明度计算。Oklab 和 OkLCh 色标可在相邻色标之间补齐缺失分量。线性与径向通过 Core Graphics 着色，锥形在受像素预算约束的缓冲区内按角度采样。未指定插值空间时沿用 sRGB。 [CSS 渐变](https://www.w3.org/TR/css-images-4/#gradients) · [CSS 颜色插值](https://www.w3.org/TR/css-color-4/#interpolation)

跨文件蒙版回归核对适页和原尺寸的透明度、线性亮度、嵌套裁剪、字形镂空、链接与书签位置，并验证同名定义、无效及循环引用和静态资源的文件范围。Mac 绘图回归与双端 Release 构建通过。iPad 模拟器从书库打开样书并核对截图，点击蒙版覆盖的图形到达第 2 页。

Mac 阅读窗口与 iPad 模拟器打开同一固定版式 EPUB，截图核对了透明度和亮度蒙版、旋转后的蒙版范围、嵌套裁剪与位图蒙版。两端另从书库打开文字蒙版样书，将逐字旋转、半透明文字和沿路径文字与同页对照字形比较。回归验证了正文搜索、选区、链接命中与图形定位。

## 滤镜与离屏绘制

固定页 SVG 可通过 `filter` 属性或 CSS 引用本文件里的滤镜定义，支持高斯模糊、偏移、纯色填充、Porter–Duff 合成、按顺序合并图层和投影。滤镜保留 `SourceGraphic`、`SourceAlpha` 和前序命名结果，在元素自己的坐标中应用 `filterUnits`、`primitiveUnits` 和各步骤的裁切范围。Accelerate 分别处理横纵模糊，Core Graphics 按 sRGB 或线性 sRGB 合成后再应用裁剪、蒙版和整组透明度。离屏图像按设备像素生成并限制像素预算。链接和文字选区继续以原图形和字形的几何为准。 [SVG Filter Effects](https://www.w3.org/TR/filter-effects-1/)

SVG 高斯模糊的 `edgeMode` 支持透明延伸、复制同侧像素和环绕到相反边缘。取样边界以输入步骤的区域为准，绘制仍受当前步骤和滤镜区域裁剪。横纵强度独立计算，小半径用离散高斯权重，大半径用三次盒式卷积。两轴均为零时保留原图。横纵取样复用预乘色值及步骤色彩空间，书内链接仍以原图形为准。 [SVG 高斯模糊规范](https://www.w3.org/TR/filter-effects-1/#feGaussianBlurElement)

iPad 模拟器从书库打开含投影的固定页样书，通过截图核对原图形、半透明投影和裁剪外的背景。点按投影后留在原页，点按图形后跳到第 2 页。

颜色滤镜支持 `feColorMatrix` 的自定义矩阵、饱和度、色相旋转和亮度转透明度，也支持 `feComponentTransfer` 对 RGBA 各通道分别使用查表、阶梯、线性和伽马函数。颜色矩阵和通道函数在解除预乘后计算，再按输出透明度预乘。`feBlend` 按命名输入合成，支持正片叠底、滤色及其他 SVG 混合模式。`feComposite` 的算术运算直接使用预乘通道，并将输出色值限制在输出透明度内。每一步可独立指定 sRGB 或线性 sRGB，后一步按自身色彩空间读取前一步输出。 [SVG 颜色矩阵、通道与混合规范](https://www.w3.org/TR/filter-effects-1/#FilterPrimitives)

原生绘制回归在适页和原尺寸下核对色相、饱和度、通道曲线、透明度及原语裁切范围。iPad 模拟器从书库打开同一组合成色样，核对了九处屏幕像素，包括半透明混合和跨步骤色彩空间转换。

固定页支持形态滤镜 `feMorphology` 和位移贴图 `feDisplacementMap`。形态滤镜沿矩形范围分别扩张或收缩预乘 RGBA 各通道，横纵半径按 `primitiveUnits` 映射到当前像素网格。位移滤镜从第二输入读取指定的 RGBA 通道，颜色通道先解除预乘，再按位移量反向采样原图。原图保留自身色彩空间，亚像素位置以双线性插值采样。两类滤镜都可引用前序步骤，受滤镜区域与步骤裁切限制。图形链接及文字选区沿用原始几何。 [SVG 形态滤镜](https://www.w3.org/TR/filter-effects-1/#feMorphologyElement) · [SVG 位移贴图](https://www.w3.org/TR/filter-effects-1/#feDisplacementMapElement)

固定页原生支持 `feConvolveMatrix`，用于锐化、浮雕和自定义图像卷积。按书稿指定的矩阵、中心、除数及偏置计算，可在输入边沿复制、环绕或采样透明色。指定 `kernelUnitLength` 时按滤镜坐标计算采样间隔，并在设备像素网格上双线性采样。可保留原透明度，或让卷积同时处理预乘 RGBA。矩阵最多 256 项，绘制分辨率按有效系数数量受限。非法矩阵保留输入供后续步骤使用。滤镜延伸绘制区域时，书内链接仍沿用原图形几何。 [SVG 卷积滤镜](https://www.w3.org/TR/filter-effects-1/#feConvolveMatrixElement)

固定页的 `feImage` 可将书包内位图、独立 SVG 或 SVG 元素片段用作滤镜输入。独立图片按步骤视口和 `preserveAspectRatio` 放置，相对地址按滤镜定义所在文件解析。图形片段在 `primitiveUnits` 坐标中绘制，带独立视口的符号按步骤的尺寸放置。输入图像按滤镜的像素预算栅格化到 sRGB，输出受步骤区域及整个滤镜区域裁剪，可作为命名结果交给后续步骤。后续步骤各自使用指定的工作色彩空间。失效、网络及循环引用按透明输入处理。滤镜图像中的正文和链接留在素材内，点击仍对应原图形。 [SVG 图像滤镜](https://www.w3.org/TR/filter-effects-1/#feImageElement)

固定页原生支持 `feDiffuseLighting` 和 `feSpecularLighting`。以输入 alpha 作为表面高度，用 SVG Sobel 核计算边角和内部的法线，再按远光、点光或聚光的方向与强度计算颜色。`lighting-color` 和 `currentColor` 在步骤的工作色彩空间转换。采样间隔与光源位置遵循 `primitiveUnits`。漫反射为不透明图像，镜面反射的 alpha 取三个颜色通道的最大值。结果继续受滤镜区域裁剪，并可通过命名结果与原图合成。 [SVG 光照滤镜](https://www.w3.org/TR/filter-effects-1/#feDiffuseLightingElement)

固定页可用 `feTurbulence` 生成可复现的分形噪声或湍流纹理。种子、横纵基础频率、倍频层数和工作色彩空间取自书稿，`primitiveUnits` 决定纹理采用用户坐标还是对象包围盒。平铺接缝模式按参考图块调整横纵频率。滤镜像素预算按倍频层数分配，逐像素累计最多 12 层，以适配 8 位滤镜缓冲区。 `feTile` 按 SVG 坐标和输入步骤的起点、尺寸逐像素重复图块，保留图块中的透明部分。像素网格按比例缩放时，相邻的不透明图块仍连续。纹理结果可交给位移贴图等后续步骤。 [SVG 湍流纹理](https://www.w3.org/TR/filter-effects-1/#feTurbulenceElement) · [SVG 滤镜图块](https://www.w3.org/TR/filter-effects-1/#feTileElement)

Mac 适页和原尺寸回归对照独立噪声计算，核对两种纹理、对象包围盒坐标、图块相位、位移和链接几何。iPad 模拟器从书库打开同一样书，逐像素检查缩放下跨多个图块的纯色色带，并验证点按原图形可进入目标页。

Mac 适页和原尺寸回归核对了横纵半径、半透明位移贴图、裁切、书包内引用及选区。iPad 模拟器从书库打开同一样书并核对色值。点按滤镜扩张区域停在原页，点按原图形进入目标页。

SVG 图形和已有独立布局盒的固定 XHTML 元素都可以使用 CSS `filter`。原生支持模糊、亮度、对比度、投影、灰度、色相旋转、反色、透明度、棕褐色及饱和度。列表按书稿顺序执行，支持在 CSS 函数之间穿插同一文档的 SVG `url(#id)` 引用。CSS 函数使用 sRGB 计算，SVG 引用按定义使用自身的工作色彩空间，并把上一步的绘制结果用作 `SourceGraphic`。投影色可继承 `currentColor`，偏移随作者字体单位解析。固定 XHTML 的滤镜盒为绝对定位子元素提供定位基准，并将背景、文字和子元素一起合成。 [CSS Filter Effects](https://www.w3.org/TR/filter-effects-1/#FilterProperty)

滤镜列表也可引用书包内独立 SVG 的 `filter`。外部样式表中的相对地址按声明所在文件解析，纯片段仍指向当前书页。独立 SVG 使用自身的内嵌样式，以静态模式解析。旧式 `href` 和 `xlink:href` 模板可补齐滤镜区域、坐标单位及缺少的滤镜步骤。模板内的步骤沿用定义文件的样式，几何以使用滤镜的对象和视口为准。独立资源内的模板引用限于该文件。目标缺失、类型不符或模板循环时忽略整条滤镜列表，显示原图形。 [CSS 滤镜引用](https://www.w3.org/TR/filter-effects-1/#FilterProperty) · [SVG 1.1 滤镜模板](https://www.w3.org/TR/SVG11/filters.html#FilterElementXLinkHrefAttribute)

适页和原尺寸回归核对了书包滤镜的色值、模板裁切、原文选区和图形链接。iPad 模拟器从书库打开合成样书，核对了模板位移、缺失及循环引用的原色，并点按滤镜图形跳到着色后的 XHTML 页。

Mac 阅读窗口和 iPad 模拟器从正常书库入口打开同一本固定版式样书。两端截图核对了分别定位和旋转的三个字形与椭圆弧填充，Mac 双击和 iPad 长按均只选中预标的 Copper。回归另用适页与原尺寸核对组合字符、选择原文锚点、弧线链接和书签坐标。
