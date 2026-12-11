<p align="center">
  <img src="Applications/Synomancer/Assets.xcassets/AppIcon.appiconset/1024.png" alt="Synomancer App Icon" width="128" height="128">
</p>

# Synomancer · 思诺曼

在 Apple Silicon 上运行的阅读、笔记与本地 AI 应用，使用 SwiftUI、Swift 和 MLX 构建。
聊天、图片生成与编辑、语音识别和朗读均可在设备上运行，也可选用 OpenAI 和 Google Gemini 文本模型。

## 功能

- 管理和阅读 PDF、EPUB、MOBI 及无 DRM 的重排型 AZW3，支持续读、书签和批注，并可对扫描版 PDF 运行本地 OCR。
- 用 Markdown 整理书籍摘录和个人笔记，支持笔记双向链接。可以对书籍或笔记提问，并从回答中的引用跳回原文。
- 本地多轮聊天、流式回答、思考区、图片理解及 macOS 快捷补全。
- Muse Glimmer MXFP8、受支持的 Qwen/Gemma 模型，以及原生 Qwen GGUF 推理。
  模型兼容性以[聊天文档](docs/LocalChat.md)和[模型库说明](docs/MLXModelLibrary.md)为准。
- FLUX / Qwen 图像生成与编辑，Qwen3-ASR 和 Qwen3-TTS 本地语音管线。
- 原生 Hugging Face 模型下载，支持续传、分片校验及共享 HF 缓存。
- 可选 OpenAI / Gemini 文本聊天，支持同时配置多个具名 OpenAI 兼容服务（独立 Base URL、API Key、模型列表），以及仅绑定 loopback、需要访问令牌的本地模型 API。

不同模型需要不同的内存容量、权重格式和访问权限；下载完成不代表该架构已受支持。
仓库不包含模型权重、个人配置、访问凭证、录音或验收日志。

## MoE 模型的分层优化

对已适配的 MoE 模型，按模型架构和权重格式选择原生执行路径。其中，
Qwen3.8-Flash-Next IQ3_S 的 GGUF 后端提供以下分层优化：

| 层级 | 支持的优化 |
| --- | --- |
| 权重与内存 | 映射 GGUF 分片，按需读取命中的路由专家并使用有预算上限的 LRU 缓存；PLE 嵌入按行读取。 |
| 逐层计算 | 逐层选择专家并控制临时缓冲的生命周期；预填充使用分组量化 GEMM，解码使用量化 GEMV，保留专家权重的压缩格式。 |
| 算子与解码 | 使用 SIMD top-10 路由、GDN 卷积/SiLU、专家结果合并等 Metal 融合算子；兼容权重在温度 0 时可启用经主模型验证的 MTP 推测解码。 |
| 任务调度 | 聊天与图像任务共享执行门控；开始图像任务前释放已加载的聊天权重，控制模型同时驻留带来的内存占用。 |

可在设置 → Chat Models → **Flash-Next 专家缓存** 中调整缓存预算，
权衡内存驻留与按需读取的开销。不同模型路径采用的优化不同；
支持的导出格式、MTP 条件、内存限制和实测结果见[本地聊天文档](docs/LocalChat.md)。

### 分页与全驻留的内存和性能

2026-10-15 的同机 A/B 记录：M4 Max、128 GB 统一内存，原始 IQ3_S 权重与完整
Q8_0 MTP sidecar，47 token 输入、256 token 输出。两种模式均加载草稿模型，
并启用当时的四项融合算子（mask `15`；当前默认为 `11`）。排除前四轮预热后，
每种驻留/解码配置取三次吞吐的中位数；解码不含预填充提供的首 token。

| Native 模式 | 解码后物理足迹（GB） | 普通解码（token/s） | MTP 解码（token/s） |
| --- | ---: | ---: | ---: |
| 全驻留 | 91.0–91.2 | 39.65 | 67.65 |
| PLE 按行分页 + 16 GiB 专家缓存 | 29.6–29.9 | 11.65 | 22.99 |

内存区间覆盖普通/MTP 的测量结果，是解码完成时的进程物理足迹，非运行峰值或 RSS；
GB 使用十进制，缓存预算 GiB 使用二进制。16 GiB 只约束保留的专家缓冲，
基础权重、草稿模型、上下文和临时计算另占内存。分页降低了这组样例的内存驻留，
同时增加按需读取和暂存开销；缓存冷热、上下文及系统负载均影响速度。
全驻留测量中还出现了明显的吞吐漂移，完整范围与正确性检查见
[A/B 测试记录](docs/LocalChat.md#native-decode-fusion-strata-mlx-pr-9)。
这组驻留对照与下方跨后端记录属于不同优化阶段，统计口径以各表为准。

## 与 llama.cpp / Python MLX 的性能对照

以下为 2026 年 10 月的同机历史记录：Apple M4 Max、128 GB 统一内存，
同一 Qwen3.8-Flash-Next IQ3_S 混合量化权重，47 token 输入、256 token 输出、
温度 0。每项预热一次后取三次均值；模型保持加载，关闭请求间提示缓存复用。
预填充不含冷加载，解码吞吐不含预填充提供的首 token，输出均通过 256 token 对照。

| 后端 | 普通预填充（秒） | 普通解码（token/s） | MTP 预填充（秒） | MTP 解码（token/s） |
| --- | ---: | ---: | ---: | ---: |
| Synomancer Native Swift + MLX（全驻留优化路径） | 0.423 | 46.42 | 0.438 | 83.31 |
| Python MLX 参考实现 | 0.482 | 43.68 | 0.493 | 73.74 |
| llama.cpp（本地修补版） | 0.287 | 38.56 | 0.282 | 78.57 |

llama.cpp 使用 `8a1a9b5` 加 MTP 内存分配修补，Metal 全层卸载、12 线程、
batch/ubatch 512、Flash Attention；MTP 使用完整的修复版 sidecar，最多三个草稿 token。
Python 行是本项目的 GGUF/MLX 参考实现。各后端顺序测量，系统负载和运行时序会影响结果；
表中记录对应全驻留优化阶段，当前默认的专家分页模式另有内存/速度权衡。
各版本、其他模型和长上下文需分别测量，不能据此推断普遍加速比例。
Native 与 Python 的更多测试条件及分页数据见[性能记录](docs/LocalChat.md#bounded-gguf-weight-residency)。

## 构建

当前 macOS target 要求 Apple Silicon、macOS 27 和具有相应 SDK 的 Xcode。
使用 Swift 6；在 Xcode 中打开 `Synomancer.xcodeproj`，选择 **Synomancer-Release**。
签名和开发团队在自己的 Xcode 设置中配置。

无需签名的本机 Release 构建：

```sh
git clone git@github.com:charwliu/Synomancer.git
cd Synomancer
xcodebuild -project Synomancer.xcodeproj -scheme Synomancer-Release \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath .build/DerivedData \
  -clonedSourcePackagesDirPath .build/SourcePackages \
  CODE_SIGNING_ALLOWED=NO build
```

首次构建需要解析和下载 Swift Package 依赖。构建产物位于
`.build/DerivedData/Build/Products/Release/Synomancer.app`。
`Libraries/` 中包含本地包及历史适配；当前聊天模型库来自 Xcode 固定的 SPM 依赖，
不要把历史 MLX 目录当作当前运行时入口。

## 初次使用

设置按 General、Models、OpenAI、Gemini、Speech 和 Local API 六个标签分组。

1. 在设置 → Models → Hugging Face 中选择 **HF_HOME** 并授权访问。
   未配置时使用当前用户主目录下的 `.cache/huggingface/hub`；可自行选择其他磁盘。
2. 下载兼容模型，或选择已有的完整 HF 缓存，刷新模型列表后选择模型。
3. 在设置的 OpenAI 或 Gemini 标签中启用服务，输入各自的 API Key，并选择账户可用的文本模型。
   两者密钥分别保存在 Keychain；OpenAI 默认使用 Responses，也可切换 Chat Completions。
   OpenAI-compatible Services 可同时配置多个服务，聊天菜单按 `服务名称 · 模型ID` 区分。
   每个服务独立保存 Base URL、API Key、模型列表和 API 模式；同名模型或相同地址也不共享密钥。
   Base URL 填 API 根地址（含所需 `/v1` 等路径前缀）；远程端点要求 HTTPS，
   本地 loopback 可用 HTTP，无需认证可留空密钥。切换地址不沿用其他目的地的密钥，请求不跟随重定向。
   原单服务配置会迁移并保留已有会话；停用或删除服务后不会自动改投其他服务。
   HF Token 仅供本次下载使用。
   不要将凭证写进代码、配置示例、日志或提交信息。

本地模型推理不需要外部推理服务。Hugging Face 下载会访问网络；选择远程模型后，
会话文本会发送到所选 OpenAI/兼容服务端点或 Google。

## 文档与测试

| 内容 | 文档 |
| --- | --- |
| 产品设计与阅读器 | [Product Design.md](docs/Product%20Design.md) |
| 产品需求与迭代范围 | [Product Requirements.md](docs/Product%20Requirements.md) |
| 本地聊天与 Muse Native | [LocalChat.md](docs/LocalChat.md) |
| MLX 模型库和量化适配 | [MLXModelLibrary.md](docs/MLXModelLibrary.md) |
| 图像生成与编辑 | [LocalImages.md](docs/LocalImages.md) |
| HF 下载与缓存 | [HuggingFaceDownloads.md](docs/HuggingFaceDownloads.md) |
| OpenAI、Gemini 与本地 API | [ChatAPI.md](docs/ChatAPI.md) |
| 语音识别 | [LocalSpeechRecognition.md](docs/LocalSpeechRecognition.md) |
| 朗读 | [LocalTextToSpeech.md](docs/LocalTextToSpeech.md) |

先构建 Release，再按各文档运行 `Tests/` 下的独立测试。多个聊天/图像测试共用
`SynomancerASRSmoke`，须顺序运行。合成检查不能代替真实模型推理；后者需要
兼容硬件和完整权重。输出、临时数据库及测试日志统一保存在忽略 Git 的 `.build/`。

贡献约定见 [AGENTS.md](AGENTS.md)。各本地包及第三方适配保留各自的许可与来源说明。
