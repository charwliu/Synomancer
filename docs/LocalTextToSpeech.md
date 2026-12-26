> **历史实现**　此页保留迁移前的设计、授权信息和测量记录。当前版本请看 [KernStride 集成说明](KernStride.md)。

# 本地朗读

设置 → Speech → Read Aloud → Speech Model 选择 **Local Qwen3-TTS 1.7B**。
缓存使用设置 → Models → Hugging Face → **HF_HOME**，与 ASR 共用，默认
`~/.cache/huggingface/hub`。首次需要通过 **Choose HF_HOME Folder…**
授权外部目录；若已授权同一目录，无需重选。
若首次朗读/录音无法读取 HF_HOME，macOS 会弹出授权文件夹选择器，选择缓存根目录
后继续原操作。取消选择器会取消当前操作；已授权且可读取时不重复弹出。

当前接入 **Qwen3-TTS 1.7B CustomVoice**，支持其九个预设音色。
Automatic 语言根据文字选择中文或英文；自动音色分别使用 Vivian / Ryan。
可指定中文、英文或预设音色。系统语音可通过 Speech Model 切换回来。

## 书籍朗读

macOS 上的书籍和聊天朗读共用「设置 → 语音 → Read Aloud」。
默认使用 Native。切到 KernStride 后，可在 Speech Model 中选择 Qwen3-TTS 或系统音色，默认选用 Qwen3-TTS。
引擎和模型的选择从下一次朗读开始生效。
没有语言标签的中文段落也会自动选用中文音色。
同一段中遇到中文和英文时，朗读会按原文顺序切换音色。
编辑菜单和阅读工具栏中的「朗读」使用同一个会话和播放速度。
调整速度会立即作用于正在播放的段落。

构建签名 macOS Release 后，运行 `Tests/run-reader-speech-tests.sh` 可在 App Sandbox 中用静音输出验证两种引擎。

### iPad

在 `Synomancer.xcodeproj` 中选择 `Synomancer-iPad-Release` 构建 iPad 版，命令见 [构建说明](../README.md#ipad)。

在「设置 → 语音 → 朗读」中选择 **On-device Qwen3-TTS**，再通过 **Choose Qwen3-TTS Model Folder…**
选择「文件」中的 CustomVoice 模型目录。目录应包含 `config.json`、`vocab.json`、模型权重和
`speech_tokenizer/` 语音编解码权重。也可选择包含完整快照和 blobs 的 Hugging Face 缓存目录。
系统默认使用 **Native**。模型在 iPad 本机运行，App 不会自动下载权重。
iPad 优先在 App 容器的 `Library/Application Support/Synomancer/Local Speech Models` 查找本机模型。
App 将这个模型目录排除在设备备份之外。恢复设备后可重新导入模型。
也可以在朗读设置中选择文件夹。该选择仅影响本机朗读。

iPad 版按顺序合成中英文，生成首批 PCM 后即可播放，播放队列满时会暂停生成下一批。
建议使用 8-bit CustomVoice 权重。如果设备当时的可用内存仍不足，可换用更小的 CustomVoice。

## 自动朗读模式

聊天工具栏的 **自动朗读** 开关，或设置 → Speech → Read Aloud → **自动朗读**，
开启后会在新回答完成并保存后自动朗读正式答案，沿用所选 Speech Model、
语言和音色。开关默认关闭，选择会保留到下次启动。
思考段不朗读；打开旧会话、取消生成、失败的响应及快捷补全不会自动播放。
发送新问题、新建或切换会话、关闭模式时会停止当前自动朗读。
macOS 的朗读状态与停止按钮位于 App 顶部工具栏，
在“自动朗读”和“新会话”按钮左侧；聊天区保留各条消息的朗读入口。
停止本次播放会保留自动朗读模式，供下一次回答使用。
TTS 音频仍按下面的流式方式播放；开始合成前会等待文字回答完成。

## 流式播放

点击消息朗读按钮后，使用 `synthesizeStream` 持续接收音频块，直接排入
AVAudioEngine / AVAudioPlayerNode 的 24 kHz 单声道 Float32 PCM 队列。
App 首块生成 6 个真实 codec 帧，后续每 12 帧生成音频；每帧代表约 80 ms，
首块包含正常的因果启动裁剪。播放前预缓冲至少 0.6 秒；最后不足预缓冲长度的
短句也会在生成结束时开始播放。实际首声延迟还包括模型准备、文本预填充和设备启动。
语音 codec 的注意力 K/V、前置卷积及波形卷积历史跨音频块保留，避免每隔几个词
重新初始化解码器。启动不足四帧时等待真实帧，不补虚构的零编号 codec 帧。
样本位置根据实际波形长度计算，每个有效样本只输出一次。
无需等待完整句子或整篇答案，也不写临时 WAV 文件。

聊天朗读先清理 Markdown 标记。Mac 和 iPad 的 Qwen 聊天及文档朗读按自然段提交，
合成文本在 8192 个 UTF-8 字节以内时整段发送。超限时优先在句尾或空白处拆分，
并保留 UTF-8 字符边界。顺序请求携带段落编号，同一朗读会话复用上一段的 Qwen Talker 上下文。
Mac 和 iPad 的跨段上下文预算分别为 8704 和 4096 个位置，iPad 的 Talker KV 以 FP16 存储。
KernStride 在下一段进入上下文前预留余量，空间不足或语言、音色变化时重置。
合成时降低旧段在注意力中的权重，让新段的文字和结束位置主导当前语音。
返回的音频包含段落编号和 PCM 帧位置，高亮与续读位置随该段实际播放更新。
播放队列限制为约四秒 PCM 加一个音频块，
为解码抖动和下一文本段的预填充保留余量。当前段的模型输出由音频流缓冲，
播放器仍使用同一个节点顺序排队。若队列确实耗尽，暂停并重新预缓冲后继续播放。
macOS/visionOS App 顶部工具栏显示准备/生成状态和停止按钮；iOS 在聊天区显示。
生成和播放均可停止，错误会显示提示。
播放器保留整段回答最后 20 毫秒 PCM；生成完成后只对这段末尾音频做余弦淡出，
从真实末尾振幅平滑降到零，再排入 50 毫秒静音后释放音频设备。
中间的音频块和文本段不单独淡出，不会因这一处理新增句内停顿；
模型用空音频块标记 EOS 时也会正确释放保留的尾部样本。
停止会取消生产任务、清空播放队列；旧 GPU 任务退出后才能复用模型开启新请求。
生成进度超过 120 秒没有更新会自动结束并提示错误。

采用模型默认采样参数；贪心采样在实测中可能漏读，不用于 App 的朗读。

## 模型与运行配置

只读加载 Hugging Face 缓存中的 CustomVoice 模型和语音 tokenizer。
优先使用模型 snapshot 的 `speech_tokenizer`，也支持独立的
`Qwen/Qwen3-TTS-Tokenizer-12Hz` 缓存。无需复制缓存文件，不自动下载模型。
本机已有 `mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16`，以及配套 codec。
请选择包含全部模型和 blobs 的 hub 根目录。

模型通过 Swift + MLX 在本机执行，不上传朗读文本，不改写源模型，
不修改聊天推理的全局 GPU 内存设置。加载 BF16 权重时，在内存中将 Talker
和 Code Predictor 的线性层量化到 8bit；语音 codec 保持原精度。
首次需要加载、量化和预热，后续复用模型。
较长中文回读中，Talker 4bit 出现内容缺失；当前使用 8bit 保留完整朗读。

Xcode 中选择 **Synomancer-Release** scheme 运行。该 scheme 使用 Release 配置，
不附加调试器；原来的 Synomancer scheme 保留 Debug 用于开发。
命令行构建可使用：

```sh
xcodebuild -project Synomancer.xcodeproj -scheme Synomancer-Release \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath .build/DerivedData \
  -clonedSourcePackagesDirPath .build/SourcePackages/Mac \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile build
```

构建产物为 `.build/DerivedData/Build/Products/Release/Synomancer.app`。

## 验证

`Tests/AutomaticResponseSpeechTests.swift` 验证模式开关、思考过滤、取消和替换任务。
`Tests/SpeechPlaybackTailTests.swift` 验证末尾淡出、空 EOS、短音频、跨块样本连续性，
并可使用 `.build/TTSTestAudio` 中的真实中英文 TTS 音频验证末尾处理。
`--chat-store` 用真实聊天推理和模拟语音输出验证完成回调只触发一次、历史不重播、
取消或错误不朗读；`--playback` 用真实本地 TTS 和静音输出验证自动启动和停止播放。

构建后，运行真实离线中英文流式合成、时间测量与 ASR 内容回读：

```sh
python3 Tests/run-asr-tests.py \
  --derived-data .build/DerivedData --source-packages .build/SourcePackages \
  --configuration Release \
  --cache ~/.cache/huggingface/hub --tts-streaming
```

此测试只读加载 TTS 和 ASR 缓存，测量非流式 RTF、流式首块/首个非静音块延迟
及 RTF，验证连续 codec 帧、有限数值、最终块和 ASR 内容关键字，不播放声音。
测试音频位于被 Git 忽略的 `.build/TTSTestAudio`。
`--tts` 保留非流式合成、音频解码及取消检查。

使用相同参数将 `--tts-streaming` 换为 `--playback`，可通过真实 App 服务和静音
AVAudioEngine 验证首段完成前开始播放、停止后立即重启、完整播放及完成回调。
`--components-only` 验证缓存布局和 ASR 缓冲区回归。
实际扬声器听感和目录授权需手动验证。
上游版本与适配记录见 [语音库历史适配记录](licenses/speech-swift-SOURCE.md)。

### 短词标点修复验收

验证版本为 Synomancer `d8010572`，内嵌 KernStride `87494975`。

- **正式 App 朗读听测**：用户在 Mac 和 iPad 的正常朗读入口确认，全角「啊！」及
  带外层引号的同一短词均正常，整组未听到卡顿或误截断。此项为人工听测，
  未采集播放器断供计数。
- **长句 PCM 校验**：使用相同的 Qwen3-TTS CustomVoice 模型和 `vivian` 音色
  合成「你好，今天我们来测试本地语音合成的推理速度。」在 Mac 和 iPad 测试版上，
  INT8 的 107,520 个采样和 BF16 的 92,160 个采样分别与此前的 24 kHz 单声道
  Float32 基线逐字节一致，同一精度的两端输出也逐字节一致。正式 Mac 包内的
  语音 helper 另通过 INT8 PCM16 流式校验。

### 半角短词提前停止验收

听测使用已安装的 Synomancer `a72316ca` 正式版，该构建同时包含孤立引号处理。
独立测试版的 KernStride 提交为 `73a90d1f`。

- **正式版听测**。用户在 Mac 和 iPad 的正常朗读入口确认，半角 `啊!` 和带外层引号的
  `「啊!」` 均正常，整组未听到多余语音、卡顿或误截断。这次人工听测未采集播放器断供计数。
- **长句 PCM 校验**。使用 Qwen3-TTS CustomVoice 模型和 `vivian` 音色合成
  「你好，今天我们来测试本地语音合成的推理速度。」Mac 正式包内的语音 helper 输出
  107,520 个 24 kHz 单声道 INT8 PCM16 采样，与 Float32 基线按同一规则转换后的结果
  逐字节一致。Mac 和 iPad 独立测试版的 INT8 和 BF16 长句 Float32 PCM 分别与此前
  基线逐字节一致，同一精度的两端输出也逐字节一致。iPad 正式包没有直接导出 PCM，
  iPad 的字节校验来自独立测试版。

### iPad BF16 声音克隆段间停顿验收

在 iPad Pro 13 英寸（M5）上使用 Qwen3-TTS 1.7B Base BF16、24.35 秒内置中文
参考音频和对应的完整逐字稿，以 1× 播放《禁闭岛 · 中英中三段朗读复测》。

#### 正式版听测

用户从 Synomancer 1.0.1（构建 4，内嵌 KernStride `b0e3a2d7`）的正文工具栏
「朗读」入口播完三段，确认两处段间停顿自然，整组没有听到卡顿或误截断。
iPad 正式包没有直接导出 PCM。

#### 同库测试版段间计时与 PCM 校验

独立 iPad 测试版链接了与正式包相同的 KernStride 静态库和 Metal 着色器。使用
播放器变速节点的 24 kHz PCM 定位前段收声和后段起声，连续三个 10 毫秒窗口的
RMS 达到 0.0032（满幅为 1）作为稳定发声判据。中文到英文的间隔为 **0.98 秒**，
英文到新增中文的间隔为 **0.31 秒**。段内缓冲耗尽为 0 次。

用 `cmp` 逐段比较合成回调的 24 kHz 单声道 Float32 PCM。三段分别为
468,480、629,760 和 873,600 帧，均与启用多行 BF16 预填充优化前的同段
PCM 逐字节一致。

### 双语音色与数字朗读复测

同一个自定义音色可分别保存中文和英文参考音频及逐字稿。Qwen Base 根据段落语言选择参考，
仅有一组时在两种语言中复用该组。旧的单组音色保留原有音频、逐字稿和选择状态。
「内置音色」使用同一套语言选择规则。录制时可先编辑对应语言的照读文字，
录完后直接用作逐字稿。照读文字留空时使用自动转写。

Mac 和 iPad 的独立测试版使用同一份 Qwen3-TTS 1.7B Base BF16 模型，以 1×
经 App 的朗读流播放。分别选择「内置音色」和使用相同两组参考音频、完整逐字稿的自定义音色。
四段合成输入中的数字和货币符号保留原样。用 Qwen3-ASR 和 Whisper 离线回读，
两端的中文及英文 1289 都用对应语言发音，1958 与 $31,500 在两个语言版本里均能正确回读。

| 段落 | Mac PCM 采样数 | iPad PCM 采样数 |
| --- | ---: | ---: |
| 这里一共有 1289 本书。 | 67,200 | 63,360 |
| We counted 1289 books in total. | 117,120 | 120,960 |
| 六十三年过去了，他仍住在 1958 年花 $31,500买下的那栋两层楼房里。 | 205,440 | 195,840 |
| After sixty-three years, he still lives in the same two-story home that he bought in 1958 for $31,500. | 220,800 | 215,040 |

在每台设备内，用 cmp 逐段对照两种音色设置从合成回调取得的 24 kHz 单声道 Float32 PCM，
四段均逐字节一致。iPad 四段也与此前按语言选择内置参考的数字用例基线逐字节一致。
验证覆盖独立测试版的自动朗读和离线回读，麦克风实录及正式包播放未纳入此次复测。

## 接缝回归

```sh
python3 Tests/run-asr-tests.py \
  --derived-data .build/DerivedData --source-packages .build/SourcePackages \
  --configuration Release --cache ~/.cache/huggingface/hub \
  --tts-continuity
```

用真实 speech tokenizer 权重和同一组确定性 codec IDs，对比整段和分块解码，
包括启动不足四帧、不规则块和卷积上下文窗口切换。此数值测试不代表语音内容测试。
96 帧参考波形为 181,440 个样本；原路径额外产生 1,920 个启动样本，
对齐后的相对 RMS 误差约 0.73。修复后样本数完全一致，相对误差约 `4e-6`，
不通过重复样本、插入静音或淡化处理掩盖解码错误。
实际中英文内容使用 `--tts-streaming` 的本地 ASR 回读检查；
`--playback` 静音播放完整多段答案，并检查播放队列 underrun 次数。
