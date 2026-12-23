# EBook · 共享核心设计

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**目标**　直接采用 [共享文本与定位接口](SHARED-API.md)。统一 TextRange、TextAffinity、TextMapping 和字形快照。保留 EPUB、Kindle 格式自身的原文坐标与已有用户数据。

## 模块依赖

以下按模块列出迁移目标。当前 [包清单](Package.swift) 中 EBookStyles 和 EBookLayout 直接依赖 SwiftMath 和 CSS。EBookLayout 还使用 GraphicsCore、GraphicsCoreCG 和 SVG 将书内图形转换为场景，EBookSystemRenderer 已接入 SVGSystemRenderer，详见[书内 SVG](docs/SVG.md)。[CSS 第三阶段](../CSS/DESIGN.md) 统一解析颜色、数值、声明、媒体查询和选择器，负责规则匹配、排序、语言范围与自定义属性展开。EBookStyles 通过原文 CFI 提供可见和隐藏节点、实例根及作者 URL，保留书内导入、资源授权、属性校验、简写扩展及布局特有的继承处理。布局层复用 CSS 的背景、圆角、边框、字体和文字装饰简写、字体特性解析与渐变色标分配。逻辑位置按阅读方向校验，平台颜色、原生字体、度量和绘制策略留在适配层。MathML 仍由 EBookStyles 解析。待公式解析迁入 SwiftMath 后，由布局层提交原文范围。详见[共用颜色、几何和平台转换](../GraphicsCore/DESIGN.md)。

| Target | 共享依赖 | 交接边界 |
| --- | --- | --- |
| EBook | GraphicsCore、SVG、SwiftMath | 公开会话、布局和页面输入 |
| PublicationCore | GraphicsCore | 使用共享位置、范围和亲和性，不持有设备 |
| EBookStyles | CSS、GraphicsCore | 以原始标记树提供元素视图，注入阅读偏好、样式来源和书内资源。通用解析与层叠交给 [CSS](../CSS/DESIGN.md) |
| EBookLayout | GraphicsCore、GraphicsCoreCT、CSS、SVG、SwiftMath | 提供百分比基准、字体服务、书页及内嵌视口。保留分栏、表格冲突、分页和原文定位。保存 [SVGScene](../SVG/DESIGN.md) 及节点到出版物的映射 |
| EBookRenderer | EBook | 协调整组页面请求和取消，不导入具体后端 |
| EBookSystemRenderer | EBook、EBookRenderer、MathSystemRenderer、SVGSystemRenderer、GraphicsCore、GraphicsCoreCG、GraphicsCoreCT | 按片段次序同步绘制，共用平台转换，保持上下文所有权 |
| EBookMVGRenderer | EBook、EBookRenderer、MathMVGRenderer、SVG、GraphicsCore、MVG、SVGMVGRenderer | 将相同场景交给 MVG 录制，禁止重新解析或重新塑形 |

PublicationCore 与格式解码器不导入绘制后端。EBookRenderer 协调整组绘制。Core Text 与 CG 入口通过平台适配文件衔接， EBookLayout 若直接转换 CG 值也须声明 GraphicsCoreCG。场景不得反向持有会话、书包或排版器。

## 共享字体与文字接入

- **打开与匹配**　每次打开创建一个 GraphicsCoreCT 注册表，供正文、固定页和书内 SVG 共享。EBookStyles 将 CSS 字体规则与原始资源来源传给布局服务。宿主校验书包权限、解混淆及字节预算后按面注册，禁止全局注册。系统字体回退按实际 CTRun 分段。私有字体在不同书中即使同名也不得互换。
- **排版与提取**　EBookLayout 继续控制段落、分页、Ruby、双向顺序、[竖排与原文映射](docs/Typography.md)。从已排 CTLine 一次提取共享 GlyphRun，保留簇、行原点及命中数据，完整布局域内冻结字体。包内绘制片段组合 TextSnapshot 与 Paint。不同画刷沿原有绘制边界分段，不能拆散连字或重塑文本。CSS 文本装饰和书内高亮仍按原层次插入。
- **绘制**　直接向系统后端与 MVG 交付共享 TextSnapshot 和 Paint。后端切换复用布局。
- **失效与释放**　切换字体、轴、语言、字号或实际回退面时，重新计算受影响的行和后续分页。单改前景色复用定位，描边改变时复核墨迹边界与命中。未改变原文的样式切换不改写 CFI、批注和续读数据。会话关闭后已发布快照保留字体租约，最后一帧完成再回收。先双路径对照字形、页界、命中、颜色和资源释放，再按页面类型启用。

## 跨包验收

依次对照颜色和几何、计算样式和来源、SVG 场景和命中、系统与 MVG 绘制。复用[样式](docs/CSS.md)和[书内 SVG](docs/SVG.md)专题中的选择器、媒体、可见性、链接、图案和滤镜基准。独立文档、内联树和书包图片分别验收。未覆盖的效果按新系统绘制契约处理。书内样式或字体变动须使相关布局与搜索索引失效，纯绘制倍率变化不得改动页界、CFI 或命中位置。

## 专题规范

下表细化包的行为约束。公开 Swift 声明、持久化语义和依赖方向以本文为准。专题中的设备记录只提供场景，不构成发布条件。书库与文件授权、窗口交互、历史提交、索引存储和同步仍由宿主负责。专题中涉及这些行为的用例作为集成验收条件。

| 专题 | 内容 |
| --- | --- |
| [出版物与原文映射](docs/PublicationCore.md) | 统一输入、资源隔离与逻辑文本边界 |
| [EPUB 容器与导航](docs/EPUB.md) | 独立补齐导航列表，验证书脊资源和替代链 |
| [Kindle 与 MOBI 原件](docs/Kindle.md) | 选择正文分支、字节映射和固定版式 |
| [样式与层叠](docs/CSS.md) | 选择器、媒体条件、继承和固定页可见性 |
| [分页与连续阅读](docs/Layout.md) | 按阅读方向续排、跨章拼接、表格和浮图 |
| [文字与注音](docs/Typography.md) | 竖排、基字与读音映射、跨章选区 |
| [数学公式与嵌入对象](docs/MathML.md) | 行内度量、整块分页与完整对象浏览 |
| [固定版式](docs/FixedLayout.md) | 表格网格、定位盒、层叠和图形锚点 |
| [书内 SVG](docs/SVG.md) | 图形与文字解析、合成效果和命中几何 |
| [原文定位与区域导览](docs/Navigation.md) | 定位单位、引文恢复、面板路线和配对目标 |
| [页面绘制与命中](docs/Rendering.md) | 快照、裁切、图层顺序和后端验收 |
| [功能验收](docs/Validation.md) | 基准样本、异常输入、平台差异与切换条件 |

## 目标模块图

EBook 组合 PublicationCore、EPUBCore、KindleCore、KindleKF8、KindleMOBI、EBookStyles 和 EBookLayout。格式解码器只向下读取受限书包资源。系统绘制和 MVG 绘制各自依赖 EBook，EBookRenderer 仅依赖 EBook，后端由客户端注入。格式、布局和系统产品不导入 Metal 或 MVG。宿主持有文件授权、同步、持久化、主题与窗口。EBook 管理会话、缓存、布局和命中。

## 版本与验证

[统一验收](../GraphicsContracts.md)规定接口边界和检查方法。[历史 V1](archive/DESIGN-V1.md)仅供查阅，不参与验收。

## 文字消费

[SwiftTextEBook](../SwiftText/DESIGN.md) 按书脊获取逻辑正文及来源投影。出版物层以书脊索引、资源版本和正文范围定位，按元素继承语言和显式样式。排除不可见节点，公式使用 MathBox.expression.accessibleText，替代文字整体回指原式。书页重排不改变正文身份。出版物层不依赖消费者。
