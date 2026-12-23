# SwiftMVG · 共享核心设计

**首版接口**　声明范围、验证命令及模块指纹见[九包接口契约](../GraphicsContracts.md)。

**目标**　直接使用 [共享核心绘制接口](SHARED-API.md)，与 [SwiftEBook](../SwiftEBook/SHARED-API.md) 共享同一资源和定位模型。绘制入口统一消费共享模型。调用方自行解析 SVG、计算 CSS 样式和排版，Metal 后端不处理文本编码或重建字形簇。

## 模块与记录

当前 [SwiftMVG 包](Package.swift) 只提供 SwiftMVG 产品，包含 [SVG 解析](Sources/SwiftMVG/SVGDocument.swift) 和 [CSS 背景绘制](Sources/SwiftMVG/CSSBackground.swift)。迁移后，SwiftMVG 核心依赖 SwiftGraphicsCore 和 Metal。独立 SVGMVGRenderer Target 同时导入 SwiftSVG、SwiftMVG 和共享核心。依赖由适配器指向场景和录制模块，SwiftSVG 不导入 SwiftMVG。自定义图形客户端只链接核心即可。SwiftPDF 的 Metal 呈现独立于这两个包。SVGSystemRenderer 仍由 SwiftSVG 提供。高精度变换先在 CPU 组合并消除瓦片原点，再下转局部 Float。填充、图像、文字、透明组严格保持记录顺序，禁止为合批跨越其他命令。

## 上线前验收

完整绘制与多个有重叠边缘的瓦片逐像素对照，检查高倍率曲线、字形图集、彩色字形、透明组和跨页边界。分别记录冷启动、热缓存、连续拖动和反向翻页的 P50/P95、CPU 与 GPU 峰值及峰值在途数。覆盖三个并发窗口、设备不匹配、超预算、提交前后取消、GPU 失败、资源修订和关书后重放。稳定内容不得因选区变化重新编译。固定设备、样本与预算，真实 GPU 验收不能用协议替身代替。

## 版本与验证

[统一验收](../GraphicsContracts.md)规定接口边界和检查方法。[历史 V1](archive/DESIGN-V1.md)仅供查阅，不参与验收。
