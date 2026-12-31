# CSS · 实施与验证

[设计、冻结接口与验收判据](DESIGN.md)

## 实施进展

已完成基础颜色与数值、规则匹配与层叠、复合绘制值和字体请求。EBook 与 SVG 按各自文档语义消费结果，排版和绘制验收分别由宿主执行。

- [独立行为测试](Tests/CSSTests/CascadeTests.swift) 通过公开接口验证声明恢复、来源、优先级、字体与预算。[章节测试](../EBook/Tests/EBookTests/ChapterTests.swift) 验证共享解析与匹配。macOS 另运行 `bash Tests/run-reader-library-tests.sh --epub-render` 覆盖原生 EPUB 与内嵌 SVG 的显示、命中和文字位置。

- [类型测试](Tests/CSSTests/StyleTests.swift) 从样式表走到绘制参数，覆盖声明优先级、来源、尺寸、周期、装饰传播、字体继承与失败路径。[EBook 适配测试](../EBook/Tests/EBookTests/LayoutTests.swift) 另检查章节简写与逻辑位置。两端运行 CSS 与 EBook 包测试。macOS 额外运行上述两组阅读器回归。

### SVG 静态输出的系统颜色

SVG 配置支持 CSS2 的 28 个系统颜色关键字。静态输出使用固定的浅色 sRGB 调色板，避免依赖 UI 线程、设备外观和动态系统色。级联先允许系统色参与 fill 与 stroke 的候选竞争，再在变量替换后将有效颜色转换为六位 RGB。URL 仅转换备用色，保留片段引用。color、stop-color、flood-color 和 lighting-color 共用此规则。自定义属性原值、字体名、XHTML 配置和通用绝对颜色解析器保持不变。

测试按线性化 sRGB 相对亮度核算九组界面文字和底色的对比度，包含高亮文字在普通三维控件表面的组合。4.5 的下限用于调色板可读性检查，与 W3C 整图像素验收独立。

### SVG 文字的字偶距开关

`font-kerning` 可继承，`font` 简写重置为 `auto`。SVG 级联忽略非法关键字，变量替换后再次检查。计算字体请求时同时处理横排 `kern` 和竖排 `vkrn`，`none` 关闭，`normal` 开启，`auto` 交由塑形器默认策略。随后应用 `font-feature-settings` 的逐标签覆盖。SVG 旧式数值 `kerning` 仍由排版层处理，避免叠加原生字偶距。

### SVG 路径属性 d

第 425 阶段补齐 SVG 配置下的 `d` 声明。该属性缺省不继承，初始值为 `none`。接受 CSS 通用关键字、`none` 和带单个引号字符串的 `path()`。级联时过滤非法函数外形，保留自定义属性替换，路径命令和几何预算由 SVG 处理。XML 的裸路径数据仍由 SVG 文档解析器读取。

### SVG 同级绘制层级

第 430 阶段为 SVG 配置下的 `z-index` 增加声明校验。支持 `auto`、带符号整数和 CSS 通用关键字，默认不继承。忽略无效的字面值，避免小数或带单位的长度覆盖此前的有效声明。变量替换后沿用计算值校验。层级与实际遍历顺序由 SVG 场景构建器处理。

### SVG 路径校准长度

第 431 阶段在 SVG 配置中校验 `path-length`，允许 none、零、非负长度和 CSS 通用关键字。忽略字面负值与百分比，变量替换后再次检查。该属性默认不继承。SVG 将数值型 `pathLength` 作为表现属性传入，样式表与内联声明按级联优先级覆盖。

### SVG 实例的选择器边界

第 434 阶段为 Parsing SPI 增加 inShadowTree 标志。普通 style 调用沿用无父元素即文档根的判断。SVG 2 的 use 实例在适配器中截断定义树的父链，匹配上下文同时禁止 :root，避免把无父节点的实例根当作文档根。结构伪类和 of 子选择器共享这一上下文。属性继承仍从调用方提供的计算样式开始。

### SVG 首字母绘制样式

第 438 阶段支持顶层选择器末尾的双冒号 ::first-letter。解析器保留主体选择器及伪元素标志，级联分别建立普通规则和首字母规则索引。所有候选首字母规则都带同一个伪元素，比较主体优先级即可。普通元素、XHTML 与 visitRules 的普通选择器输出不匹配这类规则。

SVG 通过 Parsing SPI 按 text 元素匹配，使用首个内联片段的计算样式提供继承和自定义属性，另行级联 color、fill、stroke、fill-opacity、stroke-opacity。保留原布局、分组及装饰状态。本阶段未实现首字母字号重排、浮动和复杂标点选取。
