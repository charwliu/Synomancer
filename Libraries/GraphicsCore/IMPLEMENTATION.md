# GraphicsCore · 实施与验证

[设计、冻结接口与验收判据](DESIGN.md)

## 实施进展

几何、颜色、画刷与描边已进入纯值产品。图片、字体、文本映射和 GraphicsCoreCG 完成第二阶段接入。GraphicsCoreCT 已提供注册、回退、塑形和轮廓提取。各消费包的接入范围由各自的实施进展说明。

- [平台测试](Tests/GraphicsCoreCTTests/FontsTests.swift) 包含系统字体及两份自制的最小 TrueType 样本。样本的家族名、面名和字形编号相同，A 是宽度分别为 400 和 800 单位的三角形，每 em 1000 单位，用于检验文档隔离、数据修订、并发注册和快照持有。测试不依赖外部书库。

### Apple 已安装字体验证

macOS 27.3（M4 Max）与 iPadOS 27.3（M5 真机）使用独立测试包，iPad 签名仅申请字体使用权限。Heiti 简繁各两个字重分别按家族与字重、完整名称和 PostScript 名请求。两端各 12 组均匹配预期字面，每组 14 个简繁汉字均有轮廓和 Metal 像素。iPad 重启测试包后复测一致。[回归测试](Tests/GraphicsCoreHBTests/SystemFontsTests.swift) 还注入首次和连续替换，检查重试次数与错误字面拒绝。

两端分别以苹方、手札体、翩翩体、楷体和隶变共 14 个简体字面验证 GB 2312 的 6,763 个汉字。另以四个繁体手写字面逐字检查 GB 18030-2022 含第 1 号修改单的 97,680 个汉字，每个首选字面覆盖 19,904 字，同族简体补齐 9,314 字。计入其他可用字体后，Mac 覆盖 97,680 字，iPad 覆盖 34,366 字。另测扩展 J 区，Mac 覆盖 4,298 字，iPad 缺全部 4,298 字。已匹配字形均有轮廓和可见像素。结果只代表测试设备的字体集合，不代表字形规范符合性认证。

### SVG 竖排字形的缺表回退

GraphicsCoreHB 的 FontTables SPI 提供 `shapeWithVerticalEmFallback`。SVGHBText 可显式请求缺少 vmtx 时的 em 字格，普通 shape、段落排版和断行预测保持原行为。按实际回退字面检查 vmtx，避免将首选字体的度量套到后续字面。仅对单字形且竖向自然推进量 h 为正的簇，将推进改为字号 s，字形纵向偏移增加 (s − h) / 2。原始轮廓、横向偏移和字形簇范围保持不变。

### PNG 的色彩配置、gAMA 与预乘顺序

在首个 IDAT 前收集色彩块，检查长度、CRC 和字段有效性后统一决定转换路径，避免依赖块的先后顺序。灰度、真彩色及索引色（含 tRNS）都先展开为直通 RGBA8，低位深与 16 位输入沿用已有的 8 位展开路径。颜色转换在缩放、预乘之前完成，Alpha 不参与传递函数。

1. 全范围 RGB 的 cICP 原色 1 支持传递函数 13（sRGB）和 8（线性），优先于 iCCP。其他符合结构检查的 cICP 保留原有行为，可使用 iCCP，否则抑制额外的 gAMA 校正。此处未实现 HDR 色调映射。
2. iCCP 在解压上限内由 Little CMS 转到 sRGB，成功后不再套用指数。无法解压或建立变换时继续检查备用描述。显式 sRGB 保持原样。
3. 对有效 gAMA 指数 G，逐通道求 (sample / 255)^(100000 / G)，再经分段 sRGB 编码，舍入到 8 位。彩色 PNG 同时提供有效 cHRM 时按其白点和原色构造 RGB 配置。其余使用每图 256 项查找表。45455 沿用 sRGB 兼容传递函数，保留 cHRM 的原色变换。缺少有效指数时不会单凭 cHRM 推断传递函数。

### 线性 PNG 的滤镜输入

普通 ImageDecoder.decode 继续返回预乘 sRGB8。渲染 SPI 的 isLinearPNG 与 linearPNG 复用同一套 PNG 元数据扫描和 CRC 检查，仅在静态 8 位 RGB 或 RGBA、gAMA 为 100000 且没有有效 sRGB、cICP、iCCP、cHRM 声明时保留原始直通通道。其余图片走已有色彩管理。此处沿用缺少原色声明时的 sRGB 原色假设。读取像素前检查编码长度、图像尺寸和调用方像素上限。输出 ImageResource 使用 rgba8、linearSRGB、正向布局，保留原始 Alpha，不缩放、不预乘。

### 16 位线性 PNG 的显示解码

静态灰度、灰度加 Alpha、RGB 和 RGBA PNG 若有 CRC 有效的 gAMA=100000，且无优先色彩配置或原色声明，显示解码直接读取 16 位通道。对颜色分量除以 65535 后应用 sRGB 传递函数，Alpha 单独归一化。以双精度累加预乘颜色和 Alpha，在输出像素覆盖的源区域平均后才量化为八位。截取高字节会让 255/65535 的线性红色变为零，正确的不透明输出为 13。动画、其他配置和滤镜专用八位直通通道接口沿用原路径。

### 八位线性 PNG 的透明度与缩小采样

静态 gAMA=100000 且未指定 sRGB、iCCP、cICP 或 cHRM 的八位灰度加 Alpha、RGBA 与索引色 PNG，共用十六位解码的预乘与区域平均步骤。八位输入用 256 项双精度表转换直通颜色，Alpha 保持字节尺度。每个输出像素只在累加预乘值并求平均后舍入一次。白色端点取精确的 1，避免 Alpha 为 1 和 32 的两个白点缩为一像素时把 16.5 舍入为 16。灰度 180、Alpha 74 应得到预乘灰度 63，蓝色 6、Alpha 106 应得到 18。动画和位移图原始通道接口不变。

### PDF 双值图像

`ImageDecoder.faxSamples` 和 `ImageDecoder.jbig2Samples` 通过 PDFRendering SPI 输出一位样本。两者直接读取数据流，不依赖 TIFF 容器、ImageIO 或 JavaScript。CCITT 码表取自仓库内 CImageCodec/tiff/t4.h，许可保留在 Fax.swift。JBIG2 由 Swift 解析嵌入段、维护每张图独立的字典并合成位图。算术解码、Huffman 表、模板与区域合成参考并改编自 [Mozilla PDF.js v4.10.38](https://github.com/mozilla/pdf.js/tree/v4.10.38/src/core) 的 arithmetic_decoder.js 和 jbig2.js，见 [Apache 2.0 许可](PDFjs-LICENSE.txt)。测试覆盖合成位流和参考样本。

CCITT 只在 EndOfLine 为真、K 非负且 DamagedRowsBeforeError 仍有余额时重同步。找到下一个真实行尾后，单个坏行复制前一个有效行，首行或连续损坏的后续行填白。无行尾或超出预算时报告解码失败。

传真解码器在允许恢复时搜索下一条 EOL，用前一行替代坏行，首行失败时使用白行。无法定位下一行或超额时抛出错误。纯二维 MMR 不启用此路径。

JBIG2 按段号解析全局和页面资源，支持 T.88 附录 B 的 15 张标准表、自定义表、集合位图、符号聚合与细化、图案字典和灰码半色调。未知长度段按 MMR 或算术终止标记和行数确定边界。当前接口接收 PDF 内嵌顺序段，按 SDCTXRETAINED 保存通用位图与细化位图的概率状态。SDCTXUSED 从最后引用的符号字典取回状态，独立初始化整数、符号编号和算术寄存器。未保留状态或模板不匹配时拒绝解码。测试包括损坏数据、缺失引用和合成样本。附录 H 的三页样本另行拆为全局段和页段后与 jbig2dec 比较。
