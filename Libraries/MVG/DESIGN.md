# MVG · 共享核心设计

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**目标**　直接使用 [共享核心绘制接口](SHARED-API.md)，与 [EBook](../EBook/SHARED-API.md) 共享同一资源和定位模型。绘制入口统一消费共享模型。调用方自行解析 SVG、计算 CSS 样式和排版，Metal 后端不处理文本编码或重建字形簇。

## 模块与记录

当前 [MVG 包](Package.swift) 提供 MVG 和 SVGMVGRenderer 产品。MVG 仍包含 [SVG 解析](Sources/MVG/SVGDocument.swift) 和 [CSS 背景绘制](Sources/MVG/CSSBackground.swift)。迁移后，MVG 核心依赖 GraphicsCore 和 Metal。独立 SVGMVGRenderer Target 同时导入 SVG、MVG 和共享核心。依赖由适配器指向场景和录制模块，SVG 不导入 MVG。自定义图形客户端只链接核心即可。PDF 的 Metal 呈现独立于这两个包。SVGSystemRenderer 仍由 SVG 提供。高精度变换先在 CPU 组合并消除瓦片原点，再下转局部 Float。填充、图像、文字、透明组严格保持记录顺序，禁止为合批跨越其他命令。

## SVG 第六阶段 · 场景录制与 Metal 重放

[SVGRecorder.record](Sources/SVGMVGRenderer/SVGRecorder.swift) 消费已排版的 SVGScene。应用可把返回值作为子列表插入自己的 MVGRecorder，也可直接传给 MVGRenderer.render。录制端只导入 SVG、MVG、GraphicsCore 及平台值类型，SVGSystemRenderer 仅用于对照测试。调用方同时导入两个文档模块时用 SVG.SVGDocument 指定新入口。

```swift-example
let list = try SVGRecorder.record(scene)
let tile = try await renderer.render(list, options: options)
```

- [资源](Sources/SVGMVGRenderer/Resources.swift) 按列表分配图片和字体标识。读取共享快照中已定向的预乘 RGBA8 和真实字体的字形轮廓，按字体、采样字号与字形去重。彩色位图字形按各运行字号采样，上限 128 像素每 em。CGImage 仅封装已有像素。命令保留字形位置、逐字变换、推进和运行矩阵，使用默认自动文字模式，无 XML 重解析、二次塑形或整页栅格化。
- [几何与画刷](Sources/SVGMVGRenderer/Geometry.swift) 以双精度处理路径、填充规则和实线描边。渐变填充将路径逆变换到画刷空间，描边保留用户坐标的宽度。支持 sRGB 线性和同心零内径径向渐变，非缩放描边限图案外纯色。顺序重放图层、单路径裁剪与单色单路径蒙版。图案按内容录制一次，限制为 10 万条累计展开命令，含嵌套图案重复成本。
- 录制使用私有临时列表。超限抛 capacityExceeded，虚线描边、滤镜、多路径裁剪、复合蒙版、偏心径向渐变、非 sRGB 插值及无法等价处理的画刷抛 unsupportedFeature。失败不返回部分列表。宿主负责决定是否改用独立系统入口。
- [对照测试](Tests/SVGMVGRendererTests/ComparisonTests.swift) 从同一场景分别绘制系统 sRGB 和 Metal RGBA8，读取预乘像素。整页及中央半宽半高区域逐通道平均绝对误差须小于 3（0–255），任一通道偏差超过 32 的像素比例须低于 5.5%。Metal 局部与自身整页对应区域平均误差须小于 0.5。另取内部采样验证颜色、裁剪、方向及组透明度。
- 在包目录设置 MVG_TIGER 为外部 tiger.svg 绝对路径运行 swift test。iPad 模拟器使用 TEST_RUNNER_MVG_TIGER 指向同一文件，执行 xcodebuild -scheme MVG-Package -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test。缺失外部样本时跳过项单独报告。

## 上线前验收

完整绘制与多个有重叠边缘的瓦片逐像素对照，检查高倍率曲线、字形图集、彩色字形、透明组和跨页边界。分别记录冷启动、热缓存、连续拖动和反向翻页的 P50/P95、CPU 与 GPU 峰值及峰值在途数。覆盖三个并发窗口、设备不匹配、超预算、提交前后取消、GPU 失败、资源修订和关书后重放。稳定内容不得因选区变化重新编译。固定设备、样本与预算，真实 GPU 验收不能用协议替身代替。

## 版本与验证

[统一验收](../GraphicsContracts.md)规定接口边界和检查方法。[历史 V1](archive/DESIGN-V1.md)仅供查阅，不参与验收。
