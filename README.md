<p align="center">
  <img src="Applications/Synomancer/Assets.xcassets/AppIcon.appiconset/1024.png" alt="Synomancer App Icon" width="128" height="128">
</p>

# Synomancer · 思诺曼

在 Apple Silicon 上运行的阅读、笔记和 AI 应用。SwiftUI 客户端使用 KernStride 进行本地推理，远程文本对话支持 OpenAI 和兼容接口。

界面默认使用简体中文。在「设置 → 通用 → 界面语言」可立即切换为 English。

## 功能

- 管理和阅读 PDF、EPUB、MOBI 及无 DRM 的重排型 AZW3，支持续读、书签和批注，并可对扫描版 PDF 运行本地 OCR。
- 在「书库备份 → 打开备份以恢复」中查看冲突，选择 Inbox 或分类目录。确认后原件和历史修订写入该位置，原位置的文件保留。同名异版会另存，中断后可用相同备份和目录重试。
- 在书籍详情或操作菜单中打开「核验与定位文件…」，分别检查本机原件和所选修订。可搜索已授权目录或手动选择匹配文件。目标修订暂不可用时，可单独打开原版并保留原续读位置。
- 书库在前台定期核对目录原件和当前修订。外部改名后，唯一匹配的文件会自动重新关联。遇到文件被替换、多个匹配或撤权时，打开「核验与定位文件…」确认位置或恢复授权。
- 「核验与定位文件…」显示内容已变更时，选择「预览变化文件…」核对新书信息，确认后点击「登记为新书」。旧书保留书签、批注、阅读进度和历史引用，仍可按原指纹重新定位。
- 编辑授权目录中的 PDF 时，新修订保存在该目录根部的 `.Synomancer-Revisions/`，原件不变。跨设备使用时，请确保网盘同步了这个隐藏目录，并在接收端授权对应目录。
- 旧沙盒书籍可从「设置 → 书库 → 迁移旧书库…」逐本选择 Inbox 或分类目录。原件及历史修订全部校验后切换位置，保留沙盒副本、批注和阅读进度。中断后重新打开预览，选中未完成的书重试。
- 要把直接打开文件时留下的阅读记录加入当前书库，在「设置 → 书库」选择「归并直接打开记录…」。逐本选择原件，核对目标位置后确认。可选择改名或移动后的同一份文件，旧记录仍保留在本机。
- 新设备默认开启「与 iCloud 同步书库」。Mac 和 iPad 登录同一 Apple 账户并启用 iCloud Drive 后，Synomancer 会自动使用自己的 iCloud 容器，无需选目录。iCloud Drive 同步书籍原件和修订文件，CloudKit 同步书目、进度、书签和批注。导入的文档同步后，可在 Finder 或 iPad 的「文件 → iCloud 云盘 → Synomancer」看到应用程序资料库。
- 启用同步后，原主书库中已登记的原件和修订会复制到应用程序资料库，旧文件保留。新书默认进入与 `Books` 平级的 `Inbox`。普通笔记的 `Notes`、翻译稿的 `Translations` 和独立书籍来源仍使用各自现有的位置。尚未接入应用程序资料库的设备，可在「设置 → 书库 → 工作目录」为本机书库选择可写目录。
- 在「设置 → 书库 → 书籍来源」可以添加可写的 iCloud Drive 或其他目录。通过「书籍目录」浏览原件，或在导入预览里选择该来源作为目标。之前只读添加的来源可点「授权写入…」重新选择原目录，已有书目和阅读记录会保留。更早版本的只读书架仍可在书库设置中核验并重新授权。
- Mac 的「文件 → 打开」（`⌘O`）、「打开最近使用」和 Finder「打开方式」直接读取原件，阅读记录保存在本机。用「导入书籍」（`⇧⌘O`）或拖入文件可入库并预览目标位置。
- 在书库的 PDF 或 EPUB 选区和批注菜单中选择「加入收件箱」，确认摘录后可查看笔记或继续阅读。在「笔记 → 收件箱」按来源和时间筛选，打开笔记可返回原文。「新建闪念」用首行作为标题。笔记按已有设置同步，待处理状态仅保存在本机当前账户。
- 新建摘录时可切换「基础、检视、分析、主题」读法。切换只更换提示，保留已输入的感想。「分析」可按需插入小标题。感想和小标题均可留空。
- 私密笔记的问答仅使用可用的本地模型，关闭面板后结束临时会话。私密笔记不进入普通问答历史、项目、知识库或明文 Markdown 导出。组稿或导出时若已绑定的摘录来源不可用，请恢复原书或原卡片后重试，原笔记仍可在本地编辑。
- 在「笔记 → 收件箱」打开待处理项，使用「处理笔记」写文献笔记、新建永久笔记，或把来源链接和选定摘录追加到已有笔记。在「已处理」中可查看上次结果或撤销处理。撤销保留已保存的笔记和追加内容。
- 在 Mac 或 iPad 的「书库 → 知识库」新建知识库，从「编辑成员和名称」选择书籍、非私密笔记、已保存为笔记的研究成果及网页快照。点击「添加网页」输入公开 HTTPS 地址、标题并粘贴静态正文，Mac 也可联网获取。预览确认后快照留在本机，保存知识库后建立成员关系。删除知识库保留原资料。
- 在「书库 → 知识库 → 成员」查看来源状态。对书籍点「建立索引」，可暂停并继续。取消任务会保留已完成的页或章节。「已处理」包含扫描空页，「有文字」只统计已提取到可检索文字的页或章节。文件变化后请刷新状态并重新检索。
- 打开知识库的「检索范围」，按资料类型、笔记标签、索引状态筛选，或只搜索 PDF 的 OCR 文字。默认检索同时使用已有文字层索引和默认语言配置的 OCR 缓存。同一页只计一次，局部识别可能漏字。需要补充识别时请先在 PDF 阅读器中操作，再重新检索。
- 在「书库 → 知识库」检索后点「选片段提问」，勾选 1 至 8 个片段。确认模型、实际端点和将发送的消息后生成。Mac 可用本机 KernStride，双端可用已配置的 OpenAI 服务。点击回答下的出处核对原文，变更来源后请重新检索。问答仅保留在当前面板。
- 在「书库 → 知识库」打开已保存的知识库，点「从收藏加入」选择一个自建收藏。预览将加入的书籍、已有成员和跳过原因，确认后按收藏顺序追加。收藏与知识库各自维护成员，删除收藏不会删除知识库里的书籍。
- 在知识库的网页成员下点「更新网页快照」，Mac 可重新联网获取，Mac 和 iPad 均可手动粘贴同一网址的新正文。预览确认后只有当前库切换到新修订。打开快照可回看「上一修订」，Mac 研究任务的「资料快照」可直接打开引用时的版本。
- 点击知识库、PARA 或 Mac 研究任务选材时的检索结果标题、知识库问答的原文入口，可只读回看命中位置。PDF 文字层定位到选区，OCR 定位到识别区域，EPUB 和 Kindle 定位到原文，笔记及网页定位到匹配文字。来源发生变化或权限失效时请重新检索。
- 在「书库 → 知识库 → 导出目录」核对整个库的成员、版本、文件及缺项，确认并选择父目录。新目录中的 manifest.json 列出来源、相对路径、字节数及 SHA-256。笔记、研究成果、网页与可用附件以明文保存，书籍仅记录出处和版本。分享前请检查内容和目录权限。
- 从书库、笔记侧栏或 Mac 的本机知识库打开「PARA 分组」。可新建项目、领域和资源，在书籍详情、笔记菜单或知识库中把同一资料加入多个分组。归档后可恢复分组，也可在其他分组的「编辑分组与材料 → 材料来源」中复用归档材料。分组仅保存在本机当前账户。
- 打开在办或已归档项目，在「项目计划」下点「导出项目清单…」，预览全部材料后保存 JSON。清单包含项目说明和可用成员的标题及稳定标识。缺件或受限成员只显示序号和不可用状态。清单不包含正文或附件。
- 在「PARA 分组 → 项目 → 项目写作 → 组装草稿」按段选取项目笔记，调整大纲后预览并新建或追加。展开笔记的「组稿出处核对」查看取材修订和新版本。导出 Markdown 前可逐项核对出处。
- 外部编辑后若组稿出处显示待核对，先保留一份完整引文和对应出处行，等待历史修订与来源同步，再到「组稿出处核对 → 从历史修订恢复出处」。只恢复同一篇笔记中可唯一匹配的关联，正文保持不变。
- 在「PARA 分组 → 项目 → 项目写作 → 主题对照」输入问题，从项目或关联知识库选择材料。按 PDF 页、EPUB 章节与段落或笔记段落核验原文，再填写术语、回答、条件和综合判断。保存后在笔记的「主题对照原文」按行号回看引用的版本。
- 用 Markdown 整理书籍摘录和个人笔记，支持笔记双向链接。可以对书籍或笔记提问，并从回答中的引用跳回原文。
- Mac 聊天侧栏提供[研究任务](docs/ImplementationPlan.md)，默认本机推理，可检索知识库、逐次授权读取公开网页、逐轮审批 OpenAI 调用、按模型建议补证、替换失效来源、核验引用并导出简报。
- Mac 的「研究与译书」和 iPad 聊天侧栏的「研究」都可创建研究任务、引用知识库、逐轮批准 OpenAI 请求、查看执行结果，并从详情预览和导出运行归档。Mac 还可用本机 KernStride 运行研究。iPad 可输入公开 HTTPS 网址取材。两端的「运行归档」支持离线校验、导入和只读查看。
- 在 iPad 聊天侧栏的「Mac 任务接力」导出文字补全、代码审阅目标或译书 TeX 工程。把请求保存到双端可访问的目录，在 Mac 同一入口预览并确认后处理。Mac 可导出补全结果回 iPad，代码审阅沿用 Mac 的检查审批和归档，编译后的 PDF 可保存到双端可访问的交付目录。整书翻译继续从书库的「译成中文书」导出请求。
- Mac 和 iPad 可在书库多选两份或更多 PDF，从「所选书籍操作」选择「合并 PDF」，调整文件顺序，再保存合并后的副本。
- Mac 和 iPad 可并排打开同一份或两份 PDF，切换左右或上下布局，并联动滚动和缩放。在 iPad 从 PDF 的「页面」菜单进入「比较PDF」，或在书库选中两份 PDF 后选择「并排阅读」。点窗格标题可切换当前操作对象。双页阅读可单独显示封面。
- iPad 的 PDF 编辑模式可以使用触控板预览整段文字的描边，滚动时描边随指针位置更新。PDF 和 EPUB 可从页角添加和移除当前页的书签，双页中的书签可分别定位。
- Mac 聊天输入「把《书名》译成中文」或「启动译书」，在本机确认底本和模型后即可启动或关联已有任务。多个对话可独立跟踪同一任务，重启后打开原对话可找回进度。
- Mac 可从书籍菜单「译成中文书」或「研究任务 → 译书任务」启动本机逐段翻译，暂停、恢复、对照原文并导出未校对的 LaTeX 工程。完成后可在「校对与修订」逐段批准 OpenAI 校对，比较三栏内容并另存修订稿。
- 使用 OpenAI 官方 Responses 校对时，默认不存储响应。如需中断后补查，在「预览本段发送」中明确允许 OpenAI 存储本段请求与响应。获得可验证标识后可点「补查回执」查询建议和用量。无法确认时保留预算预留，不自动重发。
- iPad 在书籍菜单「译成中文书」建任务并导出请求。Mac 选择同一底本，接收请求并用 KernStride 翻译。可分次把译稿文件带回 iPad 对照、续接并导出 LaTeX。流程见[第九批交付](docs/ImplementationPlan.md)。
- Mac 和 iPad 的「对照与全书核对」可按页或节、缺项、疑似重复、术语和其他提示筛选。术语表按每行 `原词=译词` 填写。Mac「校对与修订 → 全书核对」可检查修订稿并返回对应译段。导出的 `coverage.txt` 列出每段状态和引用，`review.txt` 给出待核对原因。
- Mac 与 iPad 的译稿对照页可用「定位原文」核对底本，「书内引用」可打开目标段的译文与底本。新建重排任务导出可跳转的书内引用和简单脚注。链接附在译段末尾，无法确定目标时请查阅待核对清单。
- 新建 PDF 译书任务保留可识别的嵌入式位图和页内位置。在 Mac 或 iPad 对照页中，点图注旁的「定位原文」查看图注，点「定位原图」查看匹配的插图。整页扫描图、无法确认的关联和超限图片会提示人工核对。
- 新建的重排型译书任务保留标题、列表、图注、受支持的 PNG/JPEG 插图、MathML 公式和表格。可解析的表格保留表头、合并行列和空单元格，跨页时可重复表头。含新版结构化表格的工程需要 TeX Live 的 `tabularray` 宏包。导出或移动 LaTeX 工程时请保留 `assets/`，并按 `review.txt` 核对缺图、原注及无法还原的表格。
- Mac 在「设置 → 书库」选择并启用系统 TeX Live 的 `/Library/TeX/texbin/xelatex`，再从「译书任务 → 编译 TeX 工程」选择已导出的文件夹，生成 A4 PDF。编辑后可以单独重编，每次保留旧版本。
- Mac 和 iPad 另存译书工程、Mac 发布 PDF 时都会校验暂存文件，再独占新建目录。重名时自动换名。若目录不支持独占发布，请另选本机目录。
- 译稿、修订稿或编译完成的 PDF 可从「网盘…」预览 ZIP，在 iCloud Drive、OneDrive、Google Drive 或百度网盘客户端提供的可写目录中另存。同步由客户端完成。使用「iCloud 私有归档」可查询、取回或按预览版本确认覆盖，详见[第十八批交付](docs/ImplementationPlan.md#第十八批交付--四家网盘目录和-icloud-版本提交)。
- 本地多轮聊天、流式回答、思考区、图片理解及 macOS 快捷补全。
- Qwen4-35B-A3B 文本及图像理解，Qwen-Image 2.1 生图和编辑。
- macOS 离线语音识别、系统音色朗读和 Qwen3-TTS 预设音色。
- Hugging Face 下载、续传、分片校验和共享缓存。
- 多个具名 OpenAI 服务，以及仅绑定回环地址、需要令牌的本地聊天 API。

## 构建

在 Xcode 中打开 `Synomancer.xcodeproj`。两个应用 Target 共用源码、Libraries 分组和 SwiftPM 版本锁，按平台选择 Scheme。两个平台的产物均为 `Synomancer.app`。

| 平台 | 应用 Target | 调试 Scheme | 发布 Scheme | 专属依赖 |
| --- | --- | --- | --- | --- |
| macOS | Synomancer | Synomancer | Synomancer-Release | KernStride、BookTeXService、CodeCheckService |
| iPadOS | Synomancer-iPad | Synomancer-iPad | Synomancer-iPad-Release | KernStride TTS、MyFilesProvider |

Xcode 会解析整个工程的依赖。平台专属依赖只参与对应 Target 的构建。

### 复用构建和保留结果

使用 Python 3 运行 `Scripts/build.py`。macOS 和 iPad 分别复用 `.build/DerivedData` 和 `.build/DerivedData/iPad`，共享依赖保留在 `.build/SourcePackages`。依赖已就绪时可加 `--offline` 跳过自动解析和更新。

安装或分发签名版请使用 `.build/LastSuccess/mac/latest/Synomancer.app` 或 `.build/LastSuccess/ipad/latest/Synomancer.app`。脚本仅构建和验证。每个平台的签名版和未签名版各保留最近一次成功结果。同平台构建串行执行，验证通过后才切换 `latest` 并移除上一份结果。失败时保留上次成功版本，异常中断的临时目录在下次运行时清理。

`Tools/FixedPageQA` 中的 mouse、kindle、screen-marks、motion 脚本以及 `Tests/run-pdf-independent.sh` 沿用原命令，分别在 `.build/LastSuccess/<任务>/latest` 保留一次成功测试结果，PDF 测试的任务名为 `pdf`。做多轮对比时，先把需要保留的报告复制到构建目录之外。直接调用 Xcode 或 `xcodebuild` 不会触发上述保留流程。

### macOS

将 KernStride 和 Synomancer 放在同一父目录中。需要 Apple Silicon、macOS 27.2 及以上、Xcode 与 Metal 工具链、CMake、Ninja 和 LLVM 23。先按照 KernStride README 配置依赖。在 Synomancer 目录下执行以下命令。

```sh
cmake -S ../kernstride -B ../kernstride/cmake-build-release -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DKS_LLVM_ROOT=/opt/llvm/23.1 \
  -DENGINE_ENABLE_METAL_MATVEC=ON
cmake --build ../kernstride/cmake-build-release --target ks_chat kernstride
python3 Scripts/build.py mac --unsigned
```

首次构建需要解析和下载 Swift Package 依赖。最近一次成功的未签名构建位于
`.build/LastSuccess/mac-unsigned/latest/Synomancer.app`。
Xcode 的 Embed KernStride 阶段复制本地库、着色器所在的二进制、媒体程序和 LLVM 运行库。
可用 `KS_BUILD` 和 `KS_LLVM_ROOT` 覆盖构建目录及工具链路径。安装到日常使用的账户时，请保留原签名团队并执行 `python3 Scripts/build.py mac`。

### iPad

真机构建依赖相邻的 KernStride 仓库。按上面的步骤配置 KernStride 以准备 metal-cpp 头文件，然后构建 iPad 专用静态库和 Metal 着色器。模拟器使用系统朗读。

```sh
../kernstride/packaging/ios/build.sh
python3 Scripts/build.py ipad --unsigned
```

最近一次成功的未签名构建位于 `.build/LastSuccess/ipad-unsigned/latest/Synomancer.app`。构建可安装的版本时，在本机的 `Configurations/Signing.local.xcconfig` 中设置 `DEVELOPMENT_TEAM`，然后执行 `python3 Scripts/build.py ipad`。

在可安装的 iPad 构建中，主 App 和 `com.synomancer.notebook.MyFilesProvider` 扩展的签名配置都需包含 App Group `group.com.synomancer.notebook.myfiles`。首次启动 Synomancer 后，在阅读器侧栏打开 My Files。通过该页面导入的文件也会出现在系统「文件 → 位置 → Synomancer」；如侧栏隐藏该位置，可在「文件 → 浏览 → 编辑」启用。「在我的 iPad 上 → Synomancer」下的沙盒 `Documents` 继续作为本机阅读工作目录。

## 初次使用

1. 在设置 → Models → Hugging Face 中选择 **HF_HOME** 并授权访问。
   未配置时使用当前用户主目录下的 `.cache/huggingface/hub`；可自行选择其他磁盘。
2. 下载兼容模型，或选择已有的完整 HF 缓存，刷新模型列表后选择模型。
3. 在设置的 OpenAI 标签中启用服务，输入各自的 API Key，并选择账户可用的文本模型。
   各服务密钥分别保存在 Keychain；OpenAI 默认使用 Responses，也可切换 Chat Completions。
   OpenAI-compatible Services 可同时配置多个服务，聊天菜单按 `服务名称 · 模型ID` 区分。
   每个服务独立保存 Base URL、API Key、模型列表和 API 模式；同名模型或相同地址也不共享密钥。
   Base URL 填 API 根地址（含所需 `/v1` 等路径前缀）；远程端点要求 HTTPS，
   本地 loopback 可用 HTTP，无需认证可留空密钥。切换地址不沿用其他目的地的密钥，请求不跟随重定向。
   原单服务配置会迁移并保留已有会话；停用或删除服务后不会自动改投其他服务。
   HF Token 仅供本次下载使用。
   不要将凭证写进代码、配置示例、日志或提交信息。

本地模型推理不需要外部推理服务。Hugging Face 下载会访问网络；选择远程模型后，
会话文本会发送到所选 OpenAI/兼容服务端点。

## 文档与测试

- [KernStride 集成、权重和验证](docs/KernStride.md)
- [本地 API 与 OpenAI](docs/ChatAPI.md)
- [模型下载](docs/HuggingFaceDownloads.md)
- [阅读器设计](docs/Product%20Design.md) 与 [产品需求](docs/Product%20Requirements.md)
