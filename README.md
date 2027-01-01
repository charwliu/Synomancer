<p align="center">
  <img src="Applications/Synomancer/Assets.xcassets/AppIcon.appiconset/1024.png" alt="Synomancer App Icon" width="128" height="128">
  <img src="Applications/Synomancer/Assets.xcassets/ChineseWordmark.imageset/synomancer-chinese.svg" alt="思诺曼中文标志" width="128" height="128">
</p>

# Synomancer · 思诺曼

Synomancer 是面向 Apple Silicon Mac 和 iPad 的阅读、笔记与 AI 应用。你可以把书中的选段保存为笔记，从多本书中检索材料，再从回答和译稿跳回原文。

[使用指南](docs/Usage.md) · [构建](#构建) · [初次使用](#初次使用) · [文档与测试](#文档与测试)

## 功能

| 场景 | 可以做什么 |
| --- | --- |
| [阅读与批注](docs/Usage.md#打开书籍与阅读-pdf) | 阅读 PDF、EPUB、MOBI 和无 DRM 的重排型 AZW3。支持 PDF 双窗比较、书签、批注与扫描页 OCR。 |
| [管理书库](docs/Usage.md#书库同步与目录授权) | 通过 iCloud 同步书目、文件、阅读进度和批注。可授权外部目录、核验原件、恢复备份，编辑 PDF 时保留原件与修订。 |
| [笔记与写作](docs/Usage.md#摘录与笔记) | 从选区创建摘录，在收件箱整理 Markdown 笔记，建立双向链接，用 PARA 分组和项目大纲组装草稿。 |
| [知识库](docs/Usage.md#知识库与引用) | 检索书籍、笔记、OCR 文字和网页快照，选择片段提问，核对出处并回看引用版本。 |
| [研究与译书](docs/Usage.md#翻译与校对) | 在 Mac 上逐段翻译、对照校订并导出 LaTeX 工程或编译 PDF。iPad 可以发起译书请求、接收译稿和核对原文。 |
| [AI 与语音](docs/Usage.md#本地模型与远程服务) | Mac 支持本地多轮对话、快捷补全、图像理解与编辑、离线语音识别和朗读。两端都可配置 OpenAI 或兼容服务。 |

界面默认使用简体中文，可在「设置 → 通用 → 界面语言」切换为 English。

## 构建

需要 Xcode、Metal 工具链、Python 3。部署目标为 macOS 27.2 和 iPadOS 27.0。请将本项目与 `kernstride` 放在同一父目录，Xcode 会解析相邻的 `../kernstride/swift/speech` 包。

如果检出的版本包含 `Libraries/GraphicsCore/Sources/GraphicsCoreCJK/Fonts/SourceHan*.ttc`，请安装 Git LFS，在项目根目录下载并校验三套思源字体（约 409 MB）。没有这些资源的版本可跳过此步。

```sh
git lfs install --local
git lfs pull
git lfs fsck --objects HEAD
```

在 Xcode 中打开 `Synomancer.xcodeproj`。两个应用 Target 共用源码、Libraries 分组和 SwiftPM 版本锁，按平台选择 Scheme。两个平台的产物均为 `Synomancer.app`。

| 平台 | 应用 Target | 调试 Scheme | 发布 Scheme | 专属依赖 |
| --- | --- | --- | --- | --- |
| macOS | Synomancer | Synomancer | Synomancer-Release | KernStride、BookTeXService、CodeCheckService |
| iPadOS | Synomancer-iPad | Synomancer-iPad | Synomancer-iPad-Release | KernStride TTS、MyFilesProvider |

Xcode 会解析整个工程的依赖。平台专属依赖只参与对应 Target 的构建。

### macOS

还需要 CMake、Ninja 和 LLVM 23。先按照 KernStride README 配置依赖。在 Synomancer 目录下执行以下命令。

```sh
cmake -S ../kernstride -B ../kernstride/cmake-build-release -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DKS_LLVM_ROOT=/opt/llvm/23.1 \
  -DENGINE_ENABLE_METAL_MATVEC=ON
cmake --build ../kernstride/cmake-build-release --target ks_chat kernstride
xcodebuild -project Synomancer.xcodeproj -scheme Synomancer-Release \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath .build/DerivedData \
  -clonedSourcePackagesDirPath .build/SourcePackages/Mac \
  CODE_SIGNING_ALLOWED=NO build
```

首次构建需要解析和下载 Swift Package 依赖。构建产物位于
`.build/DerivedData/Build/Products/Release/Synomancer.app`。
Xcode 的 Embed KernStride 阶段复制本地库、着色器所在的二进制、媒体程序和 LLVM 运行库。
可用 `KS_BUILD` 和 `KS_LLVM_ROOT` 覆盖构建目录及工具链路径。签名构建请设置自己的开发团队并去掉 `CODE_SIGNING_ALLOWED=NO`。

### iPad

真机构建依赖相邻的 KernStride 仓库。按上面的步骤配置 KernStride 以准备 metal-cpp 头文件，然后构建 iPad 专用静态库和 Metal 着色器。模拟器使用系统朗读。

```sh
../kernstride/packaging/ios/build.sh
xcodebuild -project Synomancer.xcodeproj -scheme Synomancer-iPad-Release \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath .build/DerivedData/iPad \
  -clonedSourcePackagesDirPath .build/SourcePackages/iPad \
  CODE_SIGNING_ALLOWED=NO build
```

构建产物位于 `.build/DerivedData/iPad/Build/Products/Release-iphoneos/Synomancer.app`。构建可安装的版本时，去掉 `CODE_SIGNING_ALLOWED=NO`，并在本机的 `Configurations/Signing.local.xcconfig` 中设置 `DEVELOPMENT_TEAM`。

在可安装的 iPad 构建中，主 App 和 `com.synomancer.notebook.MyFilesProvider` 扩展的签名配置都需包含 App Group `group.com.synomancer.notebook.myfiles`。首次启动 Synomancer 后，在阅读器侧栏打开 My Files。通过该页面导入的文件也会出现在系统「文件 → 位置 → Synomancer」。如侧栏隐藏该位置，可在「文件 → 浏览 → 编辑」启用。「在我的 iPad 上 → Synomancer」下的沙盒 `Documents` 继续作为本机阅读工作目录。

### 可选的构建脚本

如果检出的版本包含 `Scripts/build.py`，可用以下命令替换上面的 `xcodebuild` 步骤。依赖已就绪时可加 `--offline`。准备好本机签名配置后，去掉 `--unsigned` 即可构建签名版。

```sh
python3 Scripts/build.py mac --unsigned
python3 Scripts/build.py ipad --unsigned
```

脚本会复用构建缓存。未签名产物位于 `.build/LastSuccess/mac-unsigned/latest/` 和 `.build/LastSuccess/ipad-unsigned/latest/`，签名产物位于 `.build/LastSuccess/mac/latest/` 和 `.build/LastSuccess/ipad/latest/`。各目录只保留最近一次成功结果，直接运行 Xcode 或 `xcodebuild` 时请使用上文的 DerivedData 路径。

## 初次使用

- **阅读**　Mac 按 `⌘O` 直接打开原件，按 `⇧⌘O` 导入书库。先查看[书库同步设置](docs/Usage.md#书库同步与目录授权)，新设备默认开启 iCloud 同步。阅读书籍无需配置模型或 API Key。
- **本地推理**　在 Mac 的「设置 → Models → Hugging Face」授权 HF_HOME，下载模型或复用已有缓存，刷新列表后选择模型。支持 Qwen4-35B-A3B 文本与图像理解、Qwen-Image 2.1 生图和编辑、Qwen3-TTS 预设音色。模型权重单独下载，HF Token 仅用于当次下载。
- **远程对话**　在「设置 → OpenAI」添加服务，填写 API 根地址和密钥，选择模型。默认使用 Responses，也可切换到 Chat Completions。各服务的密钥独立存放在 Keychain。远程地址要求 HTTPS，回环地址可使用 HTTP。

选择远程模型后，会话文本会发送到所选端点。私密笔记问答只使用可用的本地模型。不要把密钥、个人签名配置或模型文件提交到仓库。

## 文档与测试

| 主题 | 入口 |
| --- | --- |
| 阅读与同步 | [阅读 PDF](docs/Usage.md#打开书籍与阅读-pdf) · [书库同步](docs/Usage.md#书库同步与目录授权) · [电子书](Libraries/EBook/DESIGN.md) |
| 图形与排版 | [MVG 与 Metal](Libraries/MVG/DESIGN.md) · [SVG](Libraries/SVG/DESIGN.md) · [PDF](Libraries/PDF/DESIGN.md) · [共享接口](Libraries/GraphicsContracts.md) |
| 模型与服务 | [KernStride](docs/KernStride.md) · [模型下载](docs/HuggingFaceDownloads.md) · [本地 API 与 OpenAI](docs/ChatAPI.md) |
| 产品与贡献 | [产品设计](docs/Product%20Design.md) · [功能需求](docs/Product%20Requirements.md) · [开发约定](AGENTS.md) |

### SVG 静态渲染回归

从项目根目录运行 `python3 Tests/run-resvg.py --help` 可查看 resvg 参考图测试的选项。

以下 SVG 2 WPT 回归适用于同时包含 `Tests/run-wpt-svg.py` 和 `Tests/run-wpt-svg-extended.py` 的版本。测试使用 HarfBuzz 排版和 Metal 渲染，Python 环境需要 NumPy 和 fontTools。

```sh
# 离线检查选例规则和验收脚本
python3 -m unittest discover -s Tests -p 'test*wpt*.py'

# 在有 Metal 的 Mac 上运行原集，再使用同一份缓存运行扩展集
python3 Tests/run-wpt-svg.py
python3 Tests/run-wpt-svg-extended.py
```

首次运行原集会下载固定版本的 WPT 文件、Ahem 和图片资源。两条渲染命令均可追加 `--ipad <模拟器 UDID>`。脚本会核对本机字体摘要，原集需要 Arial 与 Courier New，扩展集另需苹方和日文字体，并从 WPT Git 对象读取 FreeSans。

第 446 阶段的 `wpt-svg-baseline.json` 冻结了 293 对，其中 291 对逐字节一致，两个 marker 用例合计差 24 个像素。第 447–452 阶段的 `wpt-svg-extended.json` 单独记录 27 项，其中 16 项逐字节一致，2 项要求语言字形有差异，9 项仍有阈值内差异。两组均在 macOS 和 iPad 模拟器上验证过，仅覆盖选定的静态用例。

## 许可

项目采用 [BSD 3-Clause](LICENSE)。第三方代码、字体和其他资源遵循各自的许可，见[第三方许可目录](docs/licenses)和各资源随附的许可文件。
