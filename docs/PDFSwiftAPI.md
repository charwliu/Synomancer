# PDF Swift 源码兼容接口

在 SwiftPM 中添加本地包 `Libraries/PDF`，在调用方目标的 `dependencies` 中声明 `.product(name: "PDFCore", package: "PDF")`。阅读、批注和保存只需该产品。绘制页面时引入 `Libraries/MVG` 包的 `PDFRenderer` 产品。SwiftUI 阅读器使用同一个包里的 `PDFViewer` 产品。

在仅使用下列接口的 Swift 文件中，把 `import PDFKit` 改为 `import PDFCore`。同时链接两个模块时，用 `PDFKit.PDFDocument` 或 `PDFCore.PDFDocument` 指定类型。自研模块没有系统 PDFKit 的二进制或 Objective-C 类身份。

```swift
import Foundation
import PDFCore

func highlight(_ query: String, in input: URL, savingTo output: URL) -> Bool {
    guard let document = PDFDocument(url: input), document.allowsDocumentChanges,
          let hit = document.findString(query, withOptions: [.caseInsensitive]).first else {
        return false
    }
    for line in hit.selectionsByLine() {
        guard let page = line.pages.first else { return false }
        let mark = PDFAnnotation(bounds: line.bounds(for: page), forType: .highlight, withProperties: nil)
        mark.contents = query
        page.addAnnotation(mark)
    }
    return document.write(to: output)
}
```

## 调用约定

- 文档、页面、选区和批注在同一隔离域内同步使用。通过 `page(at:)` 和 `index(for:)` 使用从零开始的页索引。保留文档以维持页面与文档之间的关系。加密文件可通过 `unlock(withPassword:)` 解锁阅读，当前编辑器拒绝写入加密文件的修改。
- `PDFPage` 的点和矩形使用未旋转的 PDF 用户空间。字符位置和 `NSRange` 按 UTF-16 计数。选区按页面对象身份匹配。字符、单词、行和矩形选择均使用原生文字层。跨页选择支持字符索引和坐标两种形式。
- `PDFPage.transform(for:)` 和 `transform(_:for:)` 将 PDF 用户空间映射到指定页面框的旋转后坐标。调用 `draw(with:to:)` 时无需预先应用此变换。绘制会裁切到页面框，保留背景和调用方图形状态。`thumbnail(of:for:)` 按比例生成白底缩略图。
- `displaysAnnotations` 默认为真，绘制时包含当前页可序列化的未保存批注。若无法生成批注外观，绘制仅保留页面正文。预览不会写入文件。以上接口使用 Core Graphics，Metal 绘制继续使用独立的 `PDFRenderer`。
- `PDFReadingPage.taggedRuns` 按结构树顺序返回本页的段落标识和原始 UTF-16 范围。读取时区分页面与 Form 内的同名 MCID，跳过明确标记的 Artifact。结构缺失、标识冲突或正文映射不完整时返回 `nil`，仍可按几何行读取。独立阅读器按页朗读，跨页仍沿用物理页序。
- `PDFPage.attributedString` 和 `PDFSelection.attributedString` 按 UTF-16 范围提供字体和允许打开的链接。跨页选区用 U+000C 分隔。缺少本机字体时使用系统字体，并尝试保留粗体、斜体和字号。SwiftTextPDF 从 PDFCore 提取原生行，独立样书测试逐页核对纯文本、富文本、分块和锚点。
- `PDFSelection(document:)` 创建空选区。用 `add(_:)` 合并同文档选区，重叠和相邻范围合并，间隔保留。支持 `copy()`、`color`、`extend(atStart:)`、`extend(atEnd:)` 和 `extendForLineBoundaries()`。正数可跨页扩选，负数按已选 UTF-16 单元缩选。全文选择使用 `selectionForEntireDocument`。
- 选区的 `string` 在不同页之间插入换行符，`attributedString` 使用换页符 U+000C，暂未还原字体、字号或颜色属性。
- 读取文字时，若同一组可见字形连续叠印以模拟粗体，`PDFCore` 按文字、变换矩阵和位置合并重复项。单次匹配最多检查 128 个字形。搜索、复制和选区共用合并后的文本位置，原始绘制指令保持不变。不同位置的同名标签、不可见 OCR 层和 `ActualText` 替代文本保留独立内容。系统 PDFKit 的字符偏移可能不同，跨引擎定位需结合页面坐标核对。
- Type 0 字体支持 `Identity-H`、`Identity-V` 和嵌入的横排、竖排 CMap。嵌入式映射可用 `begincidchar`、`begincidrange` 描述无歧义的 1 至 4 字节编码。允许不同码长共用首字节，但较短的完整编码不能是较长编码的前缀。编码空间按区间保存，编码映射和 Unicode 映射各最多 262144 项。读取和搜索通过原字符码查询 `ToUnicode`，字宽和字形通过 CID 查询，正文替换会按目标字符码的实际字节数写回。不完整的编码及未映射字符仍会报错。
- 字体 CMap 支持 `beginnotdefchar` 和 `beginnotdefrange`。缺字区间内的字符共用一个替代 CID，普通 CID 和 Identity 映射优先。子表可以覆盖父表的部分缺字区间。每张表合并后最多保留 262144 个缺字区间，四字节范围不会逐码展开。横排字宽和竖排度量按实际选中的 CID 读取，文字提取仍按原始字符码查询 `ToUnicode`。编辑保存时会把继承的缺字区间写入独立映射表。
- 三、四字节混合编码写回时保留原始码长和前导零。编辑使用内嵌或继承 CMap 的宽字符时，在单条 `Tj` 或 `TJ` 指令外写入 UTF-16BE `ActualText`。PDFCore 仅在带有 `SynomancerText` 标记的替代文字与逐字解码结果完全一致时恢复逐字选区和编辑范围。作者提供的普通替代文字仍按整体处理。
- 对于混合码长及继承 UTF-8 映射的两个回归样例，Poppler 能提取修改后的“😀ECBA”和“文𠂇”，仍会报告宽字符 `ToUnicode` 映射警告。当前测试环境中系统 PDFKit 对这两份文件均返回空字符串。
- `ToUnicode` 支持覆盖整个基本多文种平面或按 256 个码位分块的双字节恒等映射。单独的 UTF-16 代理码位不生成字符，显式映射仍须提供有效的 UTF-16 序列。
- 字体编码和 `ToUnicode` 可通过 `/UseCMap` 继承文档内嵌的映射流。先读取父映射，子映射可覆盖同一字符码。`ToUnicode` 还可通过字典中的 `/UseCMap` 或流中的 `usecmap` 引用随包提供的 `Adobe-GB1-UCS2`、`Adobe-CNS1-UCS2`、`Adobe-Japan1-UCS2` 和 `Adobe-Korea1-UCS2`，按双字节源字符码查表。对于复合字体，也接受直接将上述四个名称写入 `/ToUnicode` 的文件，包括只有度量信息的不可见 OCR 文字层。编辑正文后会为修改过的字体嵌入独立的 Unicode 映射流。正文替换时优先使用本页同一字体已用过的唯一字符码。若已用过多个字符码表示同一字符，则拒绝将其他字符替换为该字符。字体编码还可用 `Identity-H`、`Identity-V` 和下列预定义编码作为命名基表。未内嵌且未随包提供的其他命名资源无法解析。继承链最多 8 层，解码后的映射流总计最多 4 MiB。循环引用、同层重复映射或基表名称冲突均会报错。单次或批量替换正文时，仅为目标页中参与编辑的字体展开继承映射。保存时把连续的字符码和目标值合并成范围，保留单独覆盖项、连字和代理对。每份展开后的映射仍限制在 4 MiB 以内。同页 `/Font` 字典中指向该间接字体对象的多个名称共用一份展开结果。其他页面保留原始映射，`/ExtGState` 中的字体绑定独立处理。
- PDFCore 随包提供 138 张 Adobe 编码表，清单见 `Libraries/PDF/Sources/PDFCore/CMaps/Encodings.json`。覆盖 GB1、CNS1、Japan1 和 Korea1 的横排、竖排及部分单字节编码，包括 GBK2K、HKscs-B5、UniJIS2004 和 KSCms-UHC。GBK2K 可在同一字符串内混用单、双和四字节字符。支持直接命名及内嵌映射的 `usecmap` 继承。显式 `ToUnicode` 优先。缺少该表时，UCS2 和 UTF 系列按源字符码解码，其他编码可按 Adobe 的 GB1、CNS1、Japan1 和 Korea1 字符集从 CID 查找 Unicode。编辑继承 Unicode 编码的正文时，展开基表并写出对应的 `ToUnicode`，以保留自定义 CID 对应的源字符。字体仍须提供可用的字形才能绘制可见正文。资源及版权声明位于 `Libraries/PDF/Sources/PDFCore/CMaps`，可用 `Libraries/PDF/Tools/import_adobe_cmaps.py` 从本地 poppler-data 的 cMap 目录重新打包。
- 竖排识别 `WMode 1`，按 `DW2`、`W2` 计算每个字形的原点和纵向位移。搜索和选区沿列定位。替换较短的竖排正文会保留后续文字位置，超出原列长度的替换会被拒绝。移动竖排文字对象时，若同一行混排造成游标同时偏离两轴，无法安全恢复行矩阵时会拒绝写入。
- 内嵌简单 TrueType 和标准 Helvetica、Times、Courier 系列支持编码字典中的 `BaseEncoding` 和 `Differences`。已知字形名可通过 Unicode 字符表定位轮廓，内嵌字体还可按原始字形名查找。提取文字优先使用 `ToUnicode`，绘制时独立解析字形。TrueType 编码字典未指定基础编码时，仅解码显式映射的字符，不推测其余字符的编码。
- 对于不可见 OCR 文字（`3 Tr`），`CIDFontType0` 和 `CIDFontType2` 可以只使用字符映射、字宽、竖排度量和字体描述符。缺少内嵌字体，或提供了 `ToUnicode` 但内嵌轮廓无法加载时，仍可搜索、选择和复制文字。可见文字或文字裁剪仍需有效轮廓。
- 支持 `FontFile3` 中带 TrueType 或 CFF1 轮廓的 OpenType 字体，也支持裸 `Type1C` 和 `CIDFontType0C`。CID 字体按内嵌字符集查找字形。简单 CFF 字体可按 Standard、WinAnsi、MacRoman、PDF 指定的 `MacExpertEncoding`、字体内置的 `ExpertEncoding`、自定义编码和 PDF `Differences` 查找字形。提取文字时优先使用 `ToUnicode`，缺失时按已知字形名解码。裸 CFF1 的顶层 `FontMatrix` 可指定缩放、斜切、旋转和平移。绘制与文字裁剪共享这项变换，字距和选区继续使用 PDF 声明的字宽和字体度量。`ExpertEncoding` 的 165 个编码项均按原字形名选取轮廓。缺少 `ToUnicode` 时，小型大写字母和旧式数字提取为对应的大写字母和数字。裸 `CIDFontType0C` 支持 `FDArray` 子字体矩阵和格式 0、3 的 `FDSelect`。先把 CID 映射为字形索引，再按索引选择子字体。缺少子字体矩阵时继承顶层矩阵。两层都指定矩阵时先应用子字体矩阵，再应用顶层矩阵。混用不同矩阵时保持连续坐标，不对整行统一做像素对齐或笔画加粗。
- 内嵌 OpenType CFF2 字体使用 HarfBuzz 绘制默认轴值的字形。简单字体优先按名称查找，缺少字形名时按单个 Unicode 标量查找。复合字体使用显式 `CIDToGIDMap` 或直接字形索引。正文编辑保留原始字体程序。对使用 Type1 声明、`post` 格式为 3 且编码名称可唯一映射的 CFF2 简单字体，编辑页使用补上字形名的 OpenType 副本。其他页面保留原字体。带 DSIG、超过 32511 个字形或名称冲突时保留原绑定。三份编辑样例在 Poppler 中可提取文字和绘制字形，仍会报告内嵌字体可能无效。
- `MacExpertEncoding` 与 CFF 内置的 `ExpertEncoding` 使用不同的码位排列。Type 3 字体也支持直接指定 `/MacExpertEncoding` 或通过 `/BaseEncoding` 配合 `/Differences` 指定字形。
- Type 3 字体可通过 `CharProcs` 绘制彩色字形（`d0`）和继承文字颜色的模板字形（`d1`）。支持横向正字宽轴的 `FontMatrix`、路径、局部资源和一位图像模板。可搜索、选择和替换有字符映射的文字。保存正文编辑前会重建目标页绘图指令，拒绝无法绘制的替换字形。字形指令可嵌套文字、其他 Type 3 字形及标记内容。内部文字和标记只用于绘图，搜索、选择、正文编辑和页面标记范围使用外层字符。嵌套字形计入页面的 50,000 字形预算，循环引用会报错。
- 图像 XObject 支持 DeviceGray、DeviceRGB、DeviceCMYK 的 1、2、4、8、16 位分量，以及以这些颜色空间为基础的 1、2、4、8 位 Indexed 图像。颜色表可为字符串或流。数组形式的 `Mask` 在解码映射和查表前匹配原始样本。显式硬遮罩流支持 1 位 ImageMask 和反转 Decode，DeviceGray 软遮罩支持上述五种位深。主图与遮罩分辨率可以不同，合成时按各自的 Interpolate 采样。SMask 优先于 Mask。DeviceGray、DeviceRGB、DeviceCMYK 和 ICCBased 主图支持等尺寸软遮罩的 Matte 去底色。CMYK 和 ICCBased 在源颜色空间中还原分量，再转换至 sRGB 并预乘透明度。
- 内联图像 `BI … ID … EI` 支持 DeviceGray、DeviceRGB、DeviceCMYK 的 1、2、4、8、16 位分量，以及以这三种颜色空间为基础、直接提供颜色表的 1、2、4、8 位 Indexed。支持原始字节、最多 8 层 Flate、ASCIIHex、ASCII85 或 RunLength 串联解码，按行长或过滤器结束位置读取，保留 `Decode` 和插值设置。顶层内联图像可移动、替换或删除。Flate 支持 TIFF 水平差分和 PNG 预测器，过滤器数组中的参数按顺序匹配，允许用 null 占位。每页过滤器累计输出上限为 256 MiB。内联图像支持以 DCTDecode 结束的过滤器链，JPEG 限 8 位灰度、RGB 或 CMYK，单个压缩流最多 32 MiB。按 JPEG 解码器实际消耗的字节定位后续指令，拒绝截断数据。
- 8 位 DeviceCMYK 外部图像对象支持原始样本和 JPEG。内联和外部 CMYK 图像先应用 PDF 的 `Decode`，再按设备 CMYK 色彩空间转换至 sRGB。黑色分量参与颜色转换，透明度由绘图状态或独立软遮罩控制。
- 一位图像模板支持外部 XObject 和内联 `BI … ID … EI`。内联模板与普通内联图像共用过滤器和预测器，按行补齐字节并遵循 `Decode` 反向设置。原生涂黑根据绘图范围整字移除 Type 3 的路径、图像和嵌套文字轮廓。无法取得嵌套文字轮廓时，原生涂黑会报错。
- 轮廓字体支持 `Tr` 0 至 7 的填充、描边、隐藏、裁切及组合模式。文字裁切在 `ET` 时统一生效，合并同一文字对象内多次显示的字形。仅裁切的文字仍可搜索和编辑。描边宽度按页面变换计算。内嵌 `sbix` 支持 JPEG 和单页 TIFF 位图字形及其 `dupe` 引用，按目标像素大小选择字形并应用其原点偏移。也支持内嵌 `CBDT` 的 PNG 格式 17、18、19 和 `CBLC` 的索引格式 1 至 5，使用所选位图的尺寸和基线偏移。若某一字号缺少目标字形，PNG、JPEG、TIFF 均优先使用含该字形且不小于目标的最小字号，否则使用含该字形的最大字号。内嵌 PNG 位图字形支持非隔行和 Adam7 隔行扫描，支持 1、2、4、8 位索引色、1 至 16 位标准灰度位深以及 8、16 位 RGB 和带透明度的灰度或 RGB。透明色按原始位深比较，再转换成预乘 RGBA8。位图字形按峰值透明度的一半确定轮廓，描边和裁切共用该轮廓。原生涂黑会整字删除命中的字形，包括只用于裁切的字形。描边命中也会移除对应的裁切轮廓。
- `gs` 可通过 `ExtGState` 设置线宽、线帽、连接样式、斜接限制、虚线、渲染意图及字体与字号。平坦度提示与 `i` 指令一样校验范围。支持 `SA true` 和 `SA false`，可通过 `q`、`Q` 保存和恢复。启用自动描边调整时，MVG 按整页设备像素网格分别取整笔宽的水平和垂直投影，最小为一像素。直线子路径中的水平和竖直边会调整中心线位置。含曲线的子路径保留原中心线。虚线间距按原用户坐标计算，填充、裁剪与原生涂黑导出保留原几何。通过 `gs` 选取的字体与 `Tf` 共用缓存和编辑逻辑。编辑继承映射的字体时保留图形状态中的其他参数及未编辑的共享引用。
- 路径和文字描边支持非等比缩放与斜切。MVG 在描边时的用户坐标系中计算虚线和线宽。零宽线（`0 w`）按输出设备的一像素宽绘制，虚线间距仍由用户坐标决定。原生涂黑副本保留未命中的零宽线，命中的文字整字移除。零宽路径支持矩形裁切和多个重叠遮罩。局部切除前先按原用户坐标展开虚线，保留的各段仍是零宽线。曲线按控制点范围细分，边界处无法确定归属且不超过 0.0001 点的小段会舍弃。超出细分预算或输出器未保留预期的描边数量时拒绝导出。
- MVG 可在同一行绘制矢量轮廓和 HarfBuzz 能读取的 PNG 位图字形。原生涂黑按页面点大小选择字体内的 PNG 字形，保留其像素尺寸和颜色。遮罩碰到字形位图或描边时整字移除，保留的相邻矢量字形继续使用轮廓。
- MVG 可绘制 `sh` 指令引用的轴向渐变和径向渐变，支持反向半径、端点延伸、边界框及仿射变换。单输入线性采样函数支持 1、2、4、8、12、16、24 和 32 位采样值，可独立设置渐变与函数的定义域，并支持反向 `Encode`、分量 `Decode` 和 `Range` 截断。正指数函数和由指数函数拼接的分段渐变支持独立定义域、分量限幅及嵌套拼接。每段 `Encode` 可正向、反向、截取子区间或固定到单点。每棵函数树最多 12 层、1024 个节点，每层单个拼接函数最多 256 段。颜色转换到 sRGB 后插值，非线性指数段用 256 个区间近似。单个渐变至多 16384 个色标。两圆严格嵌套时使用矢量渐变。相交、相切或分离时按原始绘制方向求解每个像素的交点，选择符合半径和延伸条件的最后一个交点。此时与网格渐变共用局部图像预算，CPU 按目标尺寸采样后由 MVG 合成。未指定输出尺寸时（含原生涂黑）每点采样 2 像素。
- `sh` 支持 Type 4 自由三角网格、Type 5 规则三角网格、Type 6 Coons 曲面和 Type 7 张量积曲面。曲面按目标像素尺度与控制点偏移量细分，每边最多 128 段，连续复用边的曲面共享细分密度。当前在 CPU 上按目标像素网格插值，MVG 合成局部图像。未指定尺寸时（含原生涂黑）每点生成 2 像素，导出后放大网格可能看到像素。每页最多 262144 个顶点，局部图像与其他图像共享 64 MiB 预算。网格可直接指定 DeviceGray、DeviceRGB、DeviceCMYK 或 ICCBased 颜色，也可先插值单个参数再应用颜色函数或函数数组。ICC 转换在插值和函数求值后按 8 位分量分批执行。
- 灰度、RGB、CMYK 的 ICCBased 配置支持每分量在 `[0 1]` 内的自定义 `Range`。普通绘色和渐变在转换前限幅。1、2、4、8、16 位 ICCBased 图像 XObject 支持颜色键和显式遮罩，JPEG 限 8 位。未指定 `Decode` 时，按配置的 `Range` 映射样本。显式指定时先按 `Decode` 映射再限幅，支持反向映射。
- 渐变可通过 `/Function` 数组为每个颜色分量指定一个单输出函数。支持混用上述采样、指数、拼接函数和下述计算器函数。各分量在原颜色空间合并，保留各自的分段边界和突变，再进行颜色转换。
- `sh` 支持 Type 1 二维函数着色。按 `Matrix` 和页面变换定位函数域，支持 `BBox`、每分量独立函数、Type 4 双输入计算器及 Type 0 双线性采样。采样支持 1、2、4、8、12、16、24、32 位，横向样本优先排列，支持两轴反向 `Encode`、分量 `Decode` 和 `Range`。与网格渐变共用局部图像预算和采样尺寸，原生涂黑按每点 2 像素生成局部图像。暂不支持三次样条插值。
- 轴向和径向渐变支持单输入 Type 4 计算器函数，支持算术、逻辑、栈操作及 `if`、`ifelse` 条件分支。结果按 `Range` 截断。绘制时以 256 个区间为基础，按中点误差最多再细分 12 层，极窄的色带可能无法采到。每个函数最多 64 KiB、4096 条指令、32 层过程和 100 个栈元素，整页共享求值预算。
- 页面和 Form XObject 可使用透明度组。MVG 以 RGB 合成，支持 DeviceRGB、RGB ICC 配置和继承的颜色空间。源颜色转换到 sRGB 后再混合，使用其他 RGB 工作空间时可能与原稿有色差。支持 Normal、Multiply、Screen、Overlay、Darken、Lighten、ColorDodge、ColorBurn、HardLight、SoftLight、Difference、Exclusion、Hue、Saturation、Color 和 Luminosity。混合模式数组按声明顺序选择第一个可识别的名称。数组为空、含非名称对象或没有可识别的模式时会报错。组透明度只作用于合成结果，组内填充和描边的初始透明度均为 1。图像支持非描边透明度。
- MVG 支持图形状态软蒙版的 Alpha 和 Luminosity 模式。蒙版坐标在执行 `gs` 时固定，可作用于文字、路径、图像及透明组。蒙版中的文字不计入正文。亮度蒙版需指定颜色空间，支持灰度、RGB 和 RGB ICC 背景色（`BC`），默认黑色。嵌套最多 8 层。
- 软蒙版合成后对覆盖率应用 `TR`。支持 Identity、单通道 Type 2 正指数函数、Type 0 线性插值采样函数和 Type 3 分段函数。采样支持 1、2、4、8、12、16、24、32 位及自定义 `Encode` 和 `Decode`，包括反向映射。每页最多解析 4096 个函数节点、16 MiB 采样数据，嵌套最多 8 层。
- 顶层输入输出限定于 [0, 1]。蒙版边界外的 Alpha 初值为零，亮度初值来自背景色。MVG 按 8 位覆盖率查表，原生涂黑直接计算传递函数的结果，再扣除涂黑区域，不复制原函数。
- 原生涂黑在重建透明组时仍会裁除遮罩覆盖的图形，命中的文字整字删除。页面或 Form 的挖空组（`/K true`）支持正常混合的不透明纯色路径、文字和不透明图像，组外仍可整体设置透明度。组内的透明绘制、软蒙版、特殊混合模式，以及叠印和需要读取外部背景的半透明非隔离组内混合仍会报错。
- 页面解释器支持标记点 `MP` 和 `DP`、平坦度提示 `i` 和嵌套的 `BX`、`EX` 兼容区段。兼容区段允许跳过未知扩展指令。已知但未实现的绘制操作、错误参数和未闭合区段仍会报错。
- `findString` 逐页搜索。`findString(_:fromSelection:withOptions:)` 从已选范围之后查找首个匹配，指定 `.backwards` 时从范围之前向前查找。需要跨页匹配、异步读取或流式检索时使用 `PDFReadingDocument`。底层阅读和编辑接口使用从一开始的页码，页面显示坐标原点在左上角。
- `PDFPage.annotations` 包含暂存的修改。`dataRepresentation()` 和 `write(to:)` 合并批注后生成增量更新。`pageRef` 和 `documentRef` 仍指向打开时的页面与文档。重新打开保存的结果可读取新原始对象。增量保存保留历史字节，不适用于安全涂黑。
- 支持新建文本便签、自由文本、矩形、圆形及高亮、下划线、删除线和波浪线。已有可编辑批注支持修改备注、平移和移除，受原文件权限及关联对象限制。平移会同步更新页面坐标中的顶点和笔迹，可同时修改 `contents`。文字标记、无填充的实线矩形和圆形还支持修改 `bounds` 尺寸和 `color`。保存时重建标准外观并保留批注标识、作者、弹窗和回复。移出页面、修改受保护批注或重绘不支持的复杂样式时，序列化失败。需要详细错误时使用 `try document.serialized()`。
- 新建文字标记时可设置 `PDFAnnotation.quadrilateralPoints`。每组四个 `NSValue` 按左上、右上、左下、右下排列，坐标相对批注矩形左下角。未设置时使用整个矩形。重新打开后可读取和改写各行顶点。仅改变批注矩形大小或位置时相对坐标不变，要改变每行形状需显式设置新顶点。
- 可通过 `PDFDocument.outlineRoot` 读取或替换目录，用 `PDFOutline` 编辑标题、折叠状态和子节点。移动时先调用 `removeFromParent()`，再调用 `insertChild(_:at:)`。目录根节点作为容器使用。目录项和链接批注支持 `PDFDestination(page:at:)`、`PDFActionGoTo` 和 `PDFActionURL`。目标页须属于当前文档，网址限无凭据的 HTTP 和 HTTPS。
- `.link` 批注支持新增、调整矩形、更换目标、移除。链接的颜色和备注暂不支持修改。保留未改动的命名目标和适配模式，显式设置新坐标时写入 XYZ 目标。读取时缺省坐标按页面显示原点推算。
- `PDFDisplayMode` 的四个枚举值与系统一致。SwiftUI 端使用 `PDFViewer.displayMode($mode).displaysAsBook($cover)` 绑定单页、双页、连续滚动及封面选项。默认单页连续滚动。双页模式下前后翻页按页组移动，跳转和编辑仍按物理页定位。
- 视图层继续使用 SwiftUI 的 `PDFViewer`。当前公开接口尚未覆盖系统的 `PDFView`、缩略图视图、完整表单、委托、通知和所有批注属性。页面重排、正文修改、历史管理等操作由 `PDFEditingDocument` 提供。

## 通过 PDFAnnotation 填写已有表单

从 `page.annotations` 读取已有的 Widget。可使用 `fieldName`、`widgetFieldType`、`widgetControlType`、`isReadOnly`、`isPasswordField`、`isMultiline`、`hasComb`、`maximumLength`、`widgetDefaultStringValue`、`isListChoice`、`choices`、`values`、`buttonWidgetStateString`、`allowsToggleToOff` 和 `radiosInUnison` 查询属性。对已有控件，这些元数据在当前实现中只读。

```swift
if let page = document.page(at: 0) {
    for widget in page.annotations where widget.fieldName == "Amount" {
        if widget.widgetFieldType == .text && !widget.isReadOnly {
            widget.widgetStringValue = "15"
        }
    }
}
```

`widgetStringValue` 可写普通文本、可编辑下拉框的自定义值和单个选项。选择字段优先匹配显示名，其次匹配导出值。多选时请通过 `PDFReadingField.choice` 读取全部索引。`buttonWidgetState` 可切换复选框和单选按钮。每次成功修改会创建一份内存增量版本，跨页控件、计算结果、页面预览、`dataRepresentation()` 和 `write(to:)` 共用这个版本。校验失败时属性保持原值。批量修改、需要错误信息或指定重名选项索引时，请使用 `PDFEditingDocument.apply(_:expected:)`。已有控件的字段结构属性仍为只读，暂不支持设置签名。

## 新建表单控件

```swift
let item = PDFAnnotation(bounds: CGRect(x: 20, y: 130, width: 160, height: 24),
                         forType: .widget, withProperties: nil)
item.widgetFieldType = .text
item.fieldName = "City"
item.maximumLength = 32
item.widgetStringValue = "上海"
page.addAnnotation(item)
```

保存前可设置新控件的字段名、类型、只读状态、文本长度及多行标记、选项与导出值、按钮类型及选中状态。支持文本框、复选框、单选按钮、单选列表和下拉框。相同字段名的单选按钮组成同一组，可分布在多个页面。用 `buttonWidgetStateString` 指定各自的选项名。每组只选中一个选项，除非开启同值联动。

新字段使用不含句点的非空名称，不能与已有根字段重名。新增控件会写入页面批注和 AcroForm 字段树，并保存可独立绘制的正常外观。无效名称、冲突选项、超长文字或不支持的控件会使 `serialized()` 抛出错误。暂不支持新建签名、密码、推送按钮和脚本控件。

## 删除表单控件

对已保存的文本框、复选框、单选按钮和选择框调用 `page.removeAnnotation(item)`，保存时会同步更新页面批注和 AcroForm 字段树。跨页共享字段保留其余控件，删除单选项时同步裁剪选项列表。若剩余控件不再提供原选项，对应的当前值或默认值会改为 `/Off`。删除最后一个字段后移除空表单。

只读、密码、签名、脚本控件以及带 XFA 或计算顺序的表单不支持此操作。请检查 `serialized()` 抛出的错误或 `write(to:)` 的返回值。增量保存会保留旧版本中的数据，删除控件不能用于保密涂黑。

## 跨页共享表单字段

`PDFEditingDocument.apply(_:expected:)` 的 `setText` 和 `setChecked` 可从任意一个控件修改同一终端字段。按父字段的 `Kids` 关联控件，支持嵌套字段继承。父字段只保存一份值，各页文本框按自身尺寸和对齐方式生成外观，复选框同步选中状态。整个操作对应一次撤销或重做。

单个字段最多支持 4096 个间接引用的控件。共享控件必须可编辑，复选框的选中导出名必须一致。重复控件、同一批多次写入同一字段、冲突状态和受保护控件会使整批修改失败。通过公式检查的计算表单支持多页共享输入和结果控件。按名称编辑时使用页面顺序中的第一个控件，直接编辑可指定任一输入控件。每次事务按计算顺序求值，各结果同步到全部控件。缺失、重复、隐藏或附带额外动作的共享控件会使计算表单保持只读。

## 批量整理页面

在独立阅读器的缩略图面板中选择多页，输入移动后第一张选中页的物理页码即可移动。可以按印刷页码筛选并追加选择。切换筛选条件会保留之前的选择。批量旋转或删除也作用于全部已选页面。删除前需要确认，至少保留一页。

```swift
func movePages(in editor: PDFEditingDocument) async throws {
    let revision = await editor.revision
    try await editor.organize(.move(to: 1), pages: [2, 4], expected: revision)
}
```

在四页文档中，上例生成的顺序为 2、4、1、3。页码从 1 开始，选中页保持原有顺序。每批变更产生一个可撤销修订。目标顺序未变时不产生修订。过期修订、无效页码和删除全部页面会被拒绝。删除会清理指向被删除页的导航，文件历史仍可能包含原内容。

单选组通过 `PDFReadingField.isRadioButton`、`isSelected` 和 `allowsDeselect` 读取当前控件状态。阅读器与 `setChecked(index:value:)` 共用同一条写入路径。选中一个控件时更新父字段 `/V` 及各页控件的 `/AS`，保留已有的开关外观和选项名。缺少外观时生成空心圆和实心圆点，优先保留已有的非 Off 状态名，其余按 `/Kids` 的零基索引命名。支持禁止取消（NoToggleToOff）和相同导出名联动（RadiosInUnison）。仅允许取消当前选中的选项。

## 下拉框与列表框

`PDFReadingField.choice` 可读取选项的导出值、显示名、零基选中索引和自定义文本。阅读器与 `setChoice(index:indices:)` 支持单选、多选和清空。可编辑下拉框还可以用 `setText(index:value:)` 输入自定义文字。共享控件按各自的尺寸重建外观。索引排序后写入 `/I`，相应导出值写入 `/V`，以区分导出值相同的选项。列表用 `/TI` 指定起始行，选中项显示蓝底白字。

每个字段最多 4096 个选项，单个字符串最多 8192 字节，选项及数组值的解码输入合计最多 1 MiB。列表最多绘制 256 个可见行。选项和索引不一致时不提供选择编辑。

## 插入文件与导出选页

在独立阅读器的页面整理菜单中选择“在此页后插入 PDF”，将所选文件的全部页面插入当前页后。对应的 `PDFEditingDocument.insertPages(from:after:expected:)` 接收 PDF 数据、从 1 开始的物理页码和当前修订。整次插入可一次撤销。输入文档的目录不会覆盖当前目录。

在缩略图面板选择页面后，使用编辑菜单导出。对应的 `exportPages(_:expected:)` 按文档顺序生成独立文件，不改变编辑会话或原文件的保存状态。选中第 2 页或之后的单个页面，可以在该页之前拆分。`split(before:expected:)` 使用从 1 开始的物理页码，按同一版本生成前后两份副本。拆分与选页导出会移除已丢弃页面的表单控件。如果单选组的当前值或默认值只对应已移除的按钮，该值会重置为 `/Off`。裁减页面时，若保留的文本或选择控件、祖先字段和 AcroForm 都没有 `/DA`，会在表单默认资源中补充 Helvetica（WinAnsi），使用自动字号和黑色。已有字体和默认外观保留。此默认字体不覆盖中文等 WinAnsi 以外的字符。

拆分和选页导出（含全选）时，普通文本框若包含 WinAnsi 以外的字符且没有 `/AP`，会用 HarfBuzz 生成独立的字形轮廓外观，并保留原有的可编辑字段值。轮廓不会添加页面文字层。密码框、XFA、已有外观和无法生成外观的复杂字段保持原状。

导出会重建可达对象并去除增量历史，仍可能保留共享资源和元数据，不适用于安全涂黑。受保护的文档或无法安全重写的页面结构可能拒绝插入或导出。

## 涂黑与擦除副本

独立阅读器的选区菜单可生成涂黑或擦除副本。导出前逐页核对遮罩，特别是斜体、组合附标、扫描件和定位不准的 OCR 文字。遮罩按选中文字的几何区域计算。文档中其他位置的相同内容不会自动处理。

`PDFRedactedCopy` 接受从 1 开始的物理页码和原 PDF 用户空间中的矩形。各模式都先合并可见批注外观，再新建文档。输出不保留原文字层、链接、表单、可编辑批注或增量历史。文件达到 512 MiB 时拒绝导出。

独立阅读器和 PDFRedactedCopy 默认使用 Native，对应 `resolution: .native`。导出按页面绘制指令重建，不设整页 DPI。遮罩向外扩 0.01 点，碰到遮罩的字形整体删除，其余文字转为矢量轮廓，无法搜索或复制。实色路径与遮罩外区域求交，描边先转成轮廓。位图按原像素尺寸解码，清除命中像素的颜色和透明度，再重新编码。支持嵌套路径和文字裁剪，按保留的轮廓对实色路径求交，并清除裁剪范围外完全不可见的图像采样。轴向和嵌套圆径向渐变按裁剪、扣除遮罩后的可见区域重建。只保留影响可见区域的色标及边界插值，隐藏区间用相邻的可见颜色重新插值。保留的区域仍使用矢量渐变，重新采样可能产生细微色差。遇到无法分解的软遮罩、斜切图像、非矩形裁剪下的零宽描边或超出复杂度限制的路径时，整份原生导出失败。此时可以手动选择位图模式。

原生模式可以将实色路径、描边、轮廓文字和图像组成的 Alpha 或亮度软遮罩拆成互不重叠的等透明度区域。支持嵌套的矢量软遮罩和隔离透明度组内的 16 种 PDF 混合模式。组内对象先合成，组透明度只应用一次。Alpha 遮罩只取合成后的透明度。亮度遮罩在混色时保留预乘 RGB，合成结束后再计算亮度并应用传递函数。遮罩下的路径、图像和渐变按区域分别重建。亮度遮罩中的文字命中涂黑范围时，整字边界框会从可见区域中扣除，避免删除暗色字形后露出下方内容。遮罩图像按最近邻采样，将相同遮罩采样值的连续像素合并为矩形（涉及混色的亮度遮罩按 RGBA 区分），扣除涂黑区域后仅输出可见部分，不复制遮罩原图。每张图像最多允许 256 种采样组合和 50,000 个合并矩形，仍受整页复杂度限制。开启插值时仅支持遮罩采样值恒定的图像。软遮罩内的 Type 3 和 PNG 位图字形按整字处理。只要涂黑区域与该字形绘制内容的联合边界框相交，导出时就移除整组绘制指令，包括填充、描边和内部透明度组。保留的字形沿用遮罩的图像采样和复杂度限制。遮罩内使用文字裁切时，原生导出会在 ET 处合并同一文字对象保留的字形，再与已有裁切相交。命中描边也会删除对应裁切轮廓。全部字形被删除时，后续绘制受空裁切约束，直到恢复图形状态。

原生涂黑支持 Alpha 遮罩内透明度恒定的轴向和嵌套径向渐变。亮度遮罩支持恒亮度渐变和分段恒亮度的阶梯渐变，涉及非普通混合时要求每段 RGB 恒定。按轴向分界线或径向分界圆拆分可见区域，保留变换、延伸范围及裁切，不复制原渐变函数。单独使用一条连续亮度渐变时，先从裁切区域扣除涂黑范围，再用可见区间的亮度值重建灰度矢量软遮罩。导出前会替换临时遮罩并压实文件，不保留临时图像、原始颜色表或历史版本。遮罩内部允许连续亮度渐变与恒定覆盖区域相乘，支持外层 Alpha 或亮度遮罩、隔离组透明度及裁切。每个区域最多含一个连续变化因子，最多 256 个区域，每条渐变最多 256 个有效分段。页面上的渐变遮罩仍须在顶层应用，仅支持普通混合且不能附加传递函数。两个连续渐变相乘或叠加其他绘制对象时会拒绝原生导出。依赖非隔离组外部背景的混合和遮罩中的零宽描边仍会拒绝原生导出。

原生模式保留连续的轮廓坐标，不把屏幕字形的加粗和像素对齐写入文件。阅读器对路径和字体的抗锯齿处理可能不同，小字号在屏幕上可能显得偏细。逐字写入轮廓也会增大文件体积。

手动选择位图模式时可按 300、600、1200 DPI 或自定义正整数 DPI 输出。预览根据视口宽度、屏幕倍率和缩放比例重新渲染，超过整页预览预算时按可见区域分块细化，导出独立计算。按同一像素网格分块处理，每块长边最多 2048 像素，遮罩在分块前统一向外取整并外扩一个像素。单页超过 256 × 1024² 像素时拒绝导出。全部页面都会失去矢量内容。

宿主提供识别服务时，原生和位图两种模式都可勾选 OCR 搜索层，默认关闭。导入 `PDFViewer` 后调用 `copy.searchableData(backend:using:progress:)`，识别器只接收已清除内容的副本渲染图和空的原文列表。写入前排除包围框与遮罩相交的整行，倾斜文字和相邻行也可能被排除。无可用文字或识别出错时不导出搜索版，可关闭 OCR 导出普通副本。OCR 可能误识别，分享前请重新打开副本核对搜索和复制结果。

涂黑副本与原件分开保存。原件、书库历史、缓存和已有备份仍可能包含原文。普通矩形批注、删除页面、增量保存和导出选页都不能替代涂黑。对外提供文件前应检查生成的副本。

## 打印

macOS 客户端可以在主线程调用 `document.printOperation(for: info, scalingMode: .pageScaleDownToFit, autoRotate: true)`。返回的 `NSPrintOperation` 使用创建任务时的批注快照。它按裁剪框和页面旋转绘制，忽略隐藏或未设打印标志的批注。`.pageScaleNone` 保留原尺寸，超出可打印区域的内容会被裁剪。`.pageScaleToFit` 允许放大或缩小，`.pageScaleDownToFit` 只缩小。

文档锁定、禁止打印或无法构建打印外观时，上述接口返回 `nil`。已解锁的加密文档可按权限逐页栅格化打印。加密页含需打印的批注时，直接调用上述接口返回 `nil`，请使用独立阅读器的打印入口绘制批注。普通文档的只读预览也使用矢量打印。独立阅读器对受保护的未加密表单使用 300 DPI 位图，避免把表单对象传给打印系统。对已解锁且允许打印的加密文件，阅读器从原文件核对标准安全处理程序的打印权限。允许高质量打印时按 300 DPI 生成位图，仅允许低质量打印或无法确认质量时按 150 DPI 生成。宿主使用所有者权限打开时按 300 DPI 生成。位图长边最多 4096 像素，大幅面页面的实际分辨率可能更低。打印中间数据可能含有历史内容，只能用于绘制，不能作为导出或涂黑副本。

## 书库编辑队列

`ReaderPDFCommands.swift` 定义书库持久化命令和页面操作。`ReaderPDFEditing.organize` 根据稳定页标识解析页码，调用 PDFCore 处理旋转、移动、重排、保留、删除、插入空白页、目录和链接。插入空白页时使用编辑记录的 UUID 作为新页标识，重复标识会导致操作失败。提取与拆分使用 `exportPages`。正文、图片和旧版平移命令的内容已在入队时生成，恢复时直接使用快照，避免重复应用。宿主仍负责文件身份核验、插入外部文档、事务和版本管理。

`ReaderPDFContentWriter.swift` 在书库工作副本上写入正文、图片和组合对象的修改。它使用 PDFCore 读取文字、检查页面与修改权限，通过 BookCompression 解码内联图片。写入前先重开候选数据，检查文字或对象位置，再原子替换工作副本。正文排字仍使用 Core Text。该增量写入器要求传统交叉引用表，保留历史内容，不能用于安全涂黑。旧阅读器的页面对象适配、拖拽预览与系统序列化修复仍在 `ReaderPDFTextLayer.swift` 中。

## 书库批注回写

独立阅读器从打开时的书库快照生成可编辑副本。保存文件和把批注更新到书库是两步操作。回写前，宿主核对保存文件、书籍版本和批注版本，再由 `ReaderPDFAnnotationChanges` 按原始页标识与批注名称比较记录。页面重排后批注跟随原页，删除整页不会删除书库中的批注。文件中仍有同名条目却无法读取、名称重复或新标识已被占用时，宿主拒绝回写。

`ReaderPDFMarks`、`ReaderPDFAnnotations` 和 `ReaderPDFAnnotationChanges` 这三个源文件可以独立于系统 PDFKit 编译。旧阅读器使用的系统批注对象和页面适配保留在 `ReaderPDFKitAnnotations.swift`。这些旧适配文件仅供系统对照测试，应用目标通过 `Configurations/App.xcconfig` 排除它们。

## 宿主集成

macOS 和 iPad 应用的阅读标签、分屏和翻译预览统一使用 `PDFViewer`。原来的阅读器切换设置不再生效。未设置绘制偏好时默认使用 MVG Metal，保留显式 Quartz 选择。阅读器显示正文和缩略图时，MVG 与 Quartz 均按批注左上角定位，独立处理 `NoZoom` 和 `NoRotate`，支持已有外观流和自动生成的外观。MVG 的页面缓存区分阅读缩放比例和输出像素尺寸。正文或缩略图的 MVG 绘制失败时，仅用同一修订的 Quartz 重试该页一次，取消和无效请求不重试。后续页面仍按原偏好绘制。OCR、打印、导出和后端对照不受此策略影响。每个标签的两个窗格共用一个 `PDFViewerComparison`。启用同步后，聚焦窗格发送物理页码、旋转后裁切框内的相对中心和绘制比例。另一侧将位置映射回自身页面，页码超出范围时停在最后一页，缩放受本窗格的 50% 至 400% 限制。标签关闭由宿主统一核对两个窗格的未保存编辑，翻译预览仍可单独关闭。

SwiftPM 的 `PDF` 产品保留页码、侧栏布局、目录读取和绘制调度等共享功能。原来依赖 PDFKit 的页面缓冲、选区适配和布局扩展仅参与独立对照测试。调用方可通过 `PDFPageLabels.read(pageCount:pageAt:)` 传入 Core Graphics 页面。系统阅读器专用的接口不在该产品中。

## 验证

构建后执行 `bash Tests/check-pdf-host.sh path/to/Synomancer.app`。脚本递归扫描应用包内所有 Mach-O 文件的各个架构，包括主程序、调试动态库、内嵌框架、辅助进程、扩展和 XPC 服务，检查直接链接与未解析符号。可在应用路径之后传入对应应用目标的一个或多个 `Synomancer.SwiftFileList`。脚本会按 Xcode 的编译清单核对独立阅读器入口，并在发现 PDFKit 导入时退出失败。请使用与产物对应的构建目录，保留 Xcode 生成的 Swift 源文件。该检查不涵盖系统框架内部依赖、动态加载和运行时交互。

在 macOS 项目根目录执行 `bash Tests/run-pdf-core.sh`，用仅包含 PDF 和 GraphicsCore 两个包的客户端验证选区、搜索、批注和目录保存重开。执行 `bash Tests/run-pdf-independent.sh` 可继续验证渲染器和样书。脚本需要本地 `output/pdf/*.pdf`、Metal 和 qpdf。它将 `Tests/PDFAPIClient.swift` 分别与系统 PDFKit 和独立模块编译，比较相同调用的结果，并让双方读取、修改和删除对方写入的高亮批注。目录与链接使用独立模块写入，再由两个客户端分别检查层级、跳转坐标及网址。本机系统 PDFKit 在测试文件中未保存新建目录，未将系统写入目录列为通过项。独立客户端还会接受链接库与未解析符号检查。测试只覆盖实际执行的调用，不保证其他系统接口可直接替换。

`Tests/PDFLibraryMarksCheck.swift` 由独立测试脚本编译并检查链接。它使用三本测试书中写入的高亮、便签、墨迹、文本框、椭圆、箭头、折线和多边形，验证导入、编码、保存重开、审阅状态和冲突处理。另从每本样书提取前三页，重放编辑命令，保存后重开并核对重排后的目录与链接目标，再拆分文档。数据库事务及书库重开另由 `Tests/run-reader-library-tests.sh` 的 `--pdf-native-import`、`--pdf-annotation-snapshots` 和 `--pdf-save` 用例验证。

`Tests/PDFContentWriterCheck.swift` 在独立客户端里对三份重排后的副本执行正文插入、中文替换、图片插入、图文组合移动和图片删除。测试重开每个阶段的结果，检查坐标、文字和图片像素尺寸，并验证过期的文字替换和移动请求不会改写文件。测试使用各副本新增的空白页，不代表每种原始页面都支持改写。
