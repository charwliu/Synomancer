# MVG · 共享核心设计

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**目标**　直接使用 [共享核心绘制接口](SHARED-API.md)，与 [EBook](../EBook/SHARED-API.md) 共享同一资源和定位模型。绘制入口统一消费共享模型。调用方自行解析 SVG、计算 CSS 样式和排版，Metal 后端不处理文本编码或重建字形簇。

## 模块与记录

当前 [MVG 包](Package.swift) 提供 MVG 和 SVGMVGRenderer 产品。MVG 核心保留 [CSS 背景绘制](Sources/MVG/CSSBackground.swift)，不解析 SVG。独立 SVGMVGRenderer Target 同时导入 SVG、MVG 和共享核心。依赖由适配器指向场景和录制模块，SVG 不导入 MVG。自定义图形客户端只链接核心即可。PDF 的 Metal 呈现独立于这两个包。SVGSystemRenderer 仍由 SVG 提供。高精度变换先在 CPU 组合并消除瓦片原点，再下转局部 Float。填充、图像、文字、透明组严格保持记录顺序，禁止为合批跨越其他命令。

## MVG 核心迁移进度

现有实现已具备双精度录制、空间索引与局部重放、异步 Metal 编码与资源预算、字形轮廓和图集、CSS 绘制以及 SVG 场景录制。以下按[共享接口](SHARED-API.md)列出迁移顺序，和 SVG 格式适配的阶段分别计数。每步同步修改调用方和样本，移除已替换的类型。

| 阶段 | 状态 | 范围与验收 |
| --- | --- | --- |
| 1 · 点、路径和填充规则 | 已接入 | 核心、SVG、字形轮廓与 CSS 绘制直接使用 Point2D、PathElement2D 和 FillRule。验证大坐标、单位变换与完整及局部像素 |
| 2 · 变换和边界 | 待迁移 | 将 Matrix64 和页面 CGRect 收敛到 Affine2D 和 Rect2D。验证组合顺序、逆变换、奇异输入、瓦片边界与高倍率定位 |
| 3 · 画刷和资源 | 待迁移 | 用共享 Paint、StrokeStyle、ResourceSnapshot 统一录制和资源作用域。核对图案、虚线、渐变、图像版本和关书后重放 |
| 4 · 文字和录制接口 | 待迁移 | 直接消费 TextSnapshot 和字体租约，接通 MVGContext、MVGLayer 和嵌套列表。验证字形簇、回退字体、组透明度和失败原子性 |
| 5 · 提交和验收 | 待迁移 | 对齐 RenderRequest、MVGBudget、MVGTicket、usage 和 trim，测试取消、并发、资源回收和系统绘制对照，再按下文进行设备验收 |

[录制器](Sources/MVG/Recorder.swift) 保留共享双精度路径，内部 RecordedPath 额外记录控制点包围盒。SVG 无变换时直接复用数组，非单位变换与字形共用[路径变换](Sources/MVG/Geometry.swift)。Core Text 轮廓、虚线及描边展开后的 CGPath 经 GraphicsCoreCG 统一读回。底层 VectorPath 在局部像素空间使用 Float。[回归测试](Tests/MVGTests/WholePageTests.swift) 检查十亿量级坐标的小数控制点、奇偶裁剪和单位变换的数组复用。

## SVG 第七阶段 · 统一入口

单页入口 [SVGMVGDocument](Sources/SVGMVGRenderer/SVGMVGDocument.swift) 接受已排版的 SVGScene，在构造时只调用一次 SVGRecorder.record，符合 MVGDocument 和 MVGPage。重复请求第 0 页返回同一列表标识，越界请求失败。取消时不交付列表。宿主按[示例](README.md#静态-svg)复用文档与场景。核心已移除旧 SVGDocument、XML、样式、画刷、图片和录制实现，无兼容别名。

单独读写 d 属性的 [VectorPath 扩展](Sources/SVGMVGRenderer/SVGPath.swift) 随适配器提供，通过包间 SPI 调用 [SVG 的唯一路径扫描器](../SVG/Sources/SVG/SVGGeometry/Path.swift)。仅在转换到 VectorPath 时收窄到 Float，超出范围显式失败。整份文档仍在双精度下构建场景。测试分别覆盖[单页与视口](Tests/SVGMVGRendererTests/SVGTests.swift)及[路径与虎图](Tests/SVGMVGRendererTests/SVGPathTests.swift)。虎图独立解析属性和绘制顺序，路径扫描器共享，另由 SVG 包检查已知坐标与颜色。

## SVG 第六阶段 · 场景录制与 Metal 重放

[SVGRecorder.record](Sources/SVGMVGRenderer/SVGRecorder.swift) 消费已排版的 SVGScene。应用可把返回值作为子列表插入自己的 MVGRecorder，也可直接传给 MVGRenderer.render。录制端只导入 SVG、MVG、GraphicsCore 及平台值类型，SVGSystemRenderer 仅用于对照测试。SVGDocument 由 SVG 包独立提供。

```swift-example
let list = try SVGRecorder.record(scene)
let tile = try await renderer.render(list, options: options)
```

- [资源](Sources/SVGMVGRenderer/Resources.swift) 按列表分配图片和字体标识。读取共享快照中已定向的预乘 RGBA8 和真实字体的字形轮廓，按字体、采样字号与字形去重。彩色位图字形按各运行字号采样，上限 128 像素每 em。CGImage 仅封装已有像素。命令保留字形位置、逐字变换、推进和运行矩阵，使用默认自动文字模式，无 XML 重解析、二次塑形或整页栅格化。
- [几何与画刷](Sources/SVGMVGRenderer/Geometry.swift) 在画笔坐标中展开描边，再逆变换到画刷空间。虚线在整条路径上用 Core Graphics 生成矢量轮廓，Metal 负责覆盖率和着色，瓦片边界不重置相位。支持奇数虚线数组、负偏移、非缩放描边和渐变描边。虚线数组上限 4096 项，按控制多边形长度及子路径重启次数估计的展开上限为 50 万段。
- 渐变使用 sRGB 色标，支持 sRGB 与线性 sRGB 插值、斜切及非等比变换的线性渐变、双圆径向渐变（焦点、内半径、圆锥外透明）和 CSS 锥形渐变。角度起点跟随画刷变换。重复、反射及边缘延伸在采样时处理。
- 无滤镜和蒙版的单路径裁剪直接重放。[离屏合成](Sources/MVG/LayerEffects.swift) 将内容、复杂裁剪及蒙版分别录为子列表。[Metal 计算内核](Sources/MVG/Kernels/layer_effect.metal) 按序执行双轴高斯模糊、偏移、非预乘颜色矩阵和引用已有结果的 normal、multiply、screen 混合，然后应用裁剪并集、Alpha 或亮度蒙版，最后应用组透明度。中间纹理计入提交预算，随在途任务保留。
- 局部请求跳过不相交的组，相交时绘制完整效果区域，保留瓦片外的滤镜输入。单层每轴最多 16384 像素，按 256×256 分块最多 256 块。高斯滤镜单轴标准差不超过 256 像素，截断半径为三倍标准差向上取整，单轴采样上限 2.56 亿次。
- 私有临时列表限制递归深度为 32，图案展开与效果子列表共享 10 万条命令预算，重复实例计入嵌套成本。超限抛 capacityExceeded，无法等价处理的画刷或混合模式抛 unsupportedFeature。失败不返回部分列表。宿主负责决定是否改用独立系统入口。
- [对照测试](Tests/SVGMVGRendererTests/ComparisonTests.swift) 从同一场景分别绘制系统 sRGB 和 Metal RGBA8，读取预乘像素。整页及中央半宽半高区域逐通道平均绝对误差须小于 3（0–255），任一通道偏差超过 32 的像素比例须低于 5.5%。Metal 局部与自身整页对应区域平均误差须小于 0.5。另取内部采样验证颜色、裁剪、方向及组透明度。
- 在包目录设置 MVG_TIGER 为外部 tiger.svg 绝对路径运行 swift test。iPad 模拟器使用 TEST_RUNNER_MVG_TIGER 指向同一文件，执行 xcodebuild -scheme MVG-Package -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test。缺失外部样本时跳过项单独报告。

## 上线前验收

完整绘制与多个有重叠边缘的瓦片逐像素对照，检查高倍率曲线、字形图集、彩色字形、透明组和跨页边界。分别记录冷启动、热缓存、连续拖动和反向翻页的 P50/P95、CPU 与 GPU 峰值及峰值在途数。覆盖三个并发窗口、设备不匹配、超预算、提交前后取消、GPU 失败、资源修订和关书后重放。稳定内容不得因选区变化重新编译。固定设备、样本与预算，真实 GPU 验收不能用协议替身代替。

## 版本与验证

[统一验收](../GraphicsContracts.md)规定接口边界和检查方法。[历史 V1](archive/DESIGN-V1.md)仅供查阅，不参与验收。
