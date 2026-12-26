# KernStride 集成

请先按 [构建步骤](../README.md#构建) 生成运行库和 macOS Release 包。模型文件保留在用户选择的 HF_HOME。应用支持 Hugging Face 根目录、hub 和本地快照。切换版本无需删除原有模型、会话或密钥。

| 功能 | 模型与运行方式 |
| --- | --- |
| 聊天、快捷补全、本地文本 API | Qwen4-35B-A3B。推荐 `Synomancer/Qwen4-35B-A3B-oQ4e-mtp-bf16`。支持兼容的 8bit、官方 BF16 和 GGUF 文本模型。 |
| 图片理解 | 使用含视觉塔和预处理配置的 Qwen4 快照。每次请求最多 8 张图片。 |
| 生图、参考图编辑 | Qwen-Image 2.1。可选 `Synomancer/Qwen-Image-2.1-KS-Q4`。尺寸为 256–2048 的 32 倍数。保留 Apple VideoToolbox 超分。 |
| 语音输入 | KernStride 使用 macOS 已安装的离线识别资源，语言按系统首选语言和地区选择。 |
| 朗读 | 书籍和聊天共用设置 → Speech → Read Aloud，默认使用 Native 系统音色。选用 KernStride 时，Speech Model 默认是 `Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice` BF16 快照，需包含 speech_tokenizer。也可选择 KernStride 的系统音色。 |
| 远程文本 | [OpenAI Responses 和 Chat Completions](ChatAPI.md)，各服务保留独立地址和凭据。 |

聊天用的 Safetensors 快照需要 `model.safetensors.index.json`，索引中的分片必须位于快照根目录。GGUF 文本模型需要 v3 格式和 `qwen4exp` 架构。扫描时在文件头的前 64 KiB 内查找架构信息，同一目录按文件名选择首个匹配的文件。完整权重由引擎在加载时校验。

## iPad 进程内朗读

在朗读设置中选择 KernStride · Qwen3-TTS 1.7B。默认 INT8 直接读取 KernStride 预量化权重。用装有 NumPy 的 Python 3 在 Mac 上转换官方 `Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice` 快照，输出目录需尚未创建。

```sh
python3 ../kernstride/packaging/ios/pack_tts.py /path/to/official-snapshot /path/to/CustomVoice-INT8
```

- 将整个 CustomVoice-INT8 目录复制到 iPad，在朗读设置中选中它。保留 `model.int8.safetensors`、`config.json`、`vocab.json` 和 `speech_tokenizer`。无需传输原始主模型。旧 MLX 权重和 0.6B 模型不兼容。
- BF16 需要选择包含原始 `model.safetensors` 的官方快照目录。两种模式都使用原始语音解码器，输出 24 kHz 单声道浮点音频。
- 书籍和聊天共用串行的设备会话，保留文件授权直到关闭。音频队列最多暂存两个待消费的块。取消后等待推理结束再复用模型。
- 执行 `Tests/build-ipad-speech-tests.sh` 生成独立的测试应用。用开发证书签名安装后，在它的 Documents/model 放入 INT8 目录内容。仅测试 INT8 时传入 `--int8-only`。默认还需放入原始 `model.safetensors`，测试分别用两种精度合成，取消英文朗读并重放相同中文，检查采样率、有限值及重放一致性。输出为 `app-8.f32` 和 `app-16.f32`。测试程序退出后可用离线转写核对内容。

### iPad 声音克隆

在「设置 → 语音 → 朗读」选择 KernStride 和「Qwen3-TTS 声音克隆」。
使用 `Qwen/Qwen3-TTS-12Hz-1.7B-Base` BF16 模型及其 `speech_tokenizer`。
选择 1–30 秒的参考音频并填写对应逐字稿。逐字稿留空时使用参考音频的说话人特征。
Base 模型目录和 CustomVoice 模型目录分别保存。

#### 正式版听测

在 iPad Pro 13 英寸（M5）的 Synomancer 1.0.1（构建 4）中，从同一份 EPUB
正文工具栏的「朗读」入口复测以下中英文混合文本。

> 今天的计划很简单，first we grab a coffee，然后去河边散步。Let's meet at the entrance at three.

本次使用 12.89 秒中文参考音频和完整逐字稿。新参考的前 6.76 秒与先前参考的
PCM 逐字节一致。用户在 iPad 正式版上听测后反馈，使用较长参考和完整逐字稿时，
合成音色比先前使用 6.76 秒参考时更接近原参考音频。

### Mac 和 iPad 的内置声音克隆参考

选择「Qwen3-TTS 声音克隆」后，默认按朗读语言选择内置音色。英语段使用英文
参考和完整逐字稿，其余语言使用中文参考。也可手动固定使用内置中文或英文音色。
自选参考音频和逐字稿优先，可在语音设置中选择「使用内置参考音色」恢复。

可试听当前参考音频，也可直接录制 1–30 秒。录制结束后，使用系统设备端语音识别
按选定语言生成逐字稿。转换完成后可编辑文字，已有自选音频也可生成逐字稿。
若设备首次需要该语言的识别资源，系统会先下载资源。转写失败时仍可保留录音并手动填写。

本地构建 Mac 和 iPad 版本前，将 `seedtts_ref_zh_2.wav` 复制为
`Applications/Synomancer/DefaultVoiceClone.wav`，将 `seedtts_ref_en_1.wav` 复制到同一目录。
两个应用 Target 会将录音打包为本地资源，完整逐字稿与各自的录音配套。
录音由本地构建环节提供。自动模式在只有一份内置录音时使用该录音。

iPad 的 Base 模型在驻留期间保留最近两个「参考音色、语言」组合的 Talker KV
前缀。首次使用某个组合时建立前缀，命中时直接绑定其缓冲区并计算剩余的正文行
和音频帧。模型释放时同时释放槽位。

#### iPad 年份和金额复测

iPad Pro 13 英寸 M5 上的独立测试版以 1× 语速朗读。使用 Qwen3-TTS 1.7B Base
BF16、内置中英文参考和对应的完整逐字稿。依次朗读中英文 `1289` 短句以建立两份
前缀，再朗读包含 `1958` 和 `$31,500` 的中文译文与英文原句。合成器收到原标点
和阿拉伯数字。

两轮都在模型保持驻留期间测量。首包耗时从进入对应段的进程内合成接口前到
收到第一块 PCM。对关闭和开启前缀缓存的原始 24 kHz 单声道 Float32 PCM 逐字节比较。

| 句子 | 关闭缓存首包 | 热槽位首包 | 复用行数 | PCM 字节数 | 对比 |
| --- | ---: | ---: | ---: | ---: | --- |
| 中文年份和金额 | 2.167 秒 | 1.635 秒 | 65 | 783,360 | 逐字节一致 |
| 英文年份和金额 | 1.376 秒 | 1.038 秒 | 44 | 860,160 | 逐字节一致 |

两句 `1289` 热身文本也逐字节一致。播放器未记录缓冲耗尽，两轮渲染时间戳连续。
这组数据来自独立测试版。

### Mac 声音设计（BF16）

将 `Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign` 的 BF16 快照和 `speech_tokenizer`
放在共享 HF_HOME 内。在 Mac 的「设置 → 语音 → 朗读」选择 KernStride 和
「Qwen3-TTS 声音克隆」，打开「声音设计（BF16）」。填写音色描述和样音逐字稿，
选择中文或英文，然后生成并试听。保存为克隆参考时，应用将 WAV 与生成时使用的
逐字稿一起设为当前参考。正文朗读使用 Base BF16 和保存的参考。

#### 双端独立测试版复测

Mac 和 iPad 使用同一份 8.88 秒、24 kHz 单声道的 VoiceDesign 参考 WAV，
以及同一份完整逐字稿。回读 iPad 的参考 WAV，确认与 Mac 朗读所选的参考文件
逐字节一致。两端从同一份 EPUB 的正文工具栏以 1× 朗读以下内容。

> 今天的计划很简单，first we grab a coffee，然后去河边散步。Let's meet at the entrance at three.

- Mac 验证了设置页生成样音、启动试听，以及保存音频和对应逐字稿。正文朗读从
  工具栏启动后正常结束。Mac 的读音核对来自同一输入的离线合成转写，系统播放音频未采集。
- iPad 使用已有的独立声克隆测试版导入同一参考，用户确认正文听测正常。

#### Mac Base PCM 回归

同一份 Base BF16 模型、参考 WAV、逐字稿和混合正文分别通过接入 VoiceDesign
前后的 Mac KernStride 库合成。原始 24 kHz 单声道 Float32 PCM 均为 7.92 秒、
760,320 字节，`cmp` 确认两份输出逐字节一致。
SHA-256 为 `e0f1623bf599ba1568473e0043813549052c67643b136c673f412af29634ae8c`。
此项校验比较 Mac 新旧 Base 推理库的输出。

### Mac 声音克隆段间停顿

Mac 书籍朗读为下一段预缓冲 PCM。声音克隆的后续段落在缓冲中已有起声、且
前导低振幅音频超过 250 毫秒时，播放器将前导静音缩短到 150 毫秒用于衔接。
裁剪用约 −54 dBFS 的单采样峰值判断起声，仅作用于播放缓冲。

《禁闭岛》中英文 EPUB 在 Mac 正式版 Synomancer 1.0.1（构建 4）从正文朗读
入口以 1× 播完。使用 Qwen3-TTS 1.7B Base、语言自动选择、中文参考
`seedtts_ref_zh_2.wav` 和完整逐字稿。

同一配置使用内嵌的 KernStride 和同一朗读链路做静音复测。在变速节点输出采集
24 kHz PCM，以 10 毫秒为一窗、连续三窗 RMS 至少 0.0032（满幅为 1）定位
稳定发声。中文末尾「改变」收声到英文 “He closed his eyes” 起声间隔为
**0.76 秒**。首批英文 PCM 在中文段播完前约 1.54 秒已到缓冲区。该样本裁剪
了 0 帧，0.76 秒是复测得到的段间隔。正式版系统声音未录制。

### Mac 双 PDF 窗口滚动时的朗读

独立串行 PCM 播放队列负责接收、预排程和送出音频。阅读器主线程忙于滚动和渲染时，
已加载的朗读请求仍能向播放器补充 PCM。Mac 上的本地 BF16 Qwen 朗读在
0.5 秒播放缓冲之外，另预留一批声学帧对应的 0.64 秒 PCM。若起播前发现出包变慢，
或播放中缓冲耗尽，目标缓冲提高到 3 秒。恢复时继续消费当前请求的 PCM。

在 Mac 正式版从一个 PDF 的正文工具栏以 1× 朗读，同时将另一个 PDF 从第 1 页
快速滚动到第 25 页。切回朗读窗口时仍在播放，队列日志记录到 **0 次缓冲耗尽**。
这轮未录制正式版系统声音。

使用同一份 Qwen3-TTS 1.7B Base BF16 模型、参考音频和逐字稿，对同一组中英文
文本比较修复前后的原始 24 kHz 单声道 Float32 PCM。普通及持续 Metal 压测叠加
1.6 秒主线程阻塞的复测均**逐字节一致**。叠加负载的复测仍记录到 **1 次缓冲耗尽**，
播放器补足缓冲后继续播放。

#### 增加一批 BF16 PCM 储备后的复测

持续 Metal 压测使用同一份 Qwen3-TTS 1.7B Base BF16 模型、参考音频和完整
逐字稿，朗读韩立正文全部 13 个自然段。前后各生成 3,757,440 帧 24 kHz
单声道 Float32 PCM，逐段比较均**逐字节一致**。新版记录到 **0 次缓冲耗尽**，
旧版在本轮相同压测中也未复现耗尽。从首次收到 PCM 到播放器起声分别为
0.485 秒和 1.047 秒，增加约 **0.56 秒**。

Mac 正式版使用包含上述 13 段正文的五页 PDF 进行双窗口复测。一个窗口以 1×
朗读，另一个窗口在同一份正文的副本上快速来回滚动。朗读窗口持续播放到末页，
队列日志记录到 **0 次缓冲耗尽**。这轮未录制正式版系统声音。

## 生命周期

`LocalChatService` 独占 `libks_chat.dylib` 的 C++ 会话。通过 `ks_chat_run_v1` 传递结构化角色和正文。模板控制符与用户文本分别编码。上下文上限为 65,536 个词元。温度为零且有兼容的 BF16 草稿文件时可启用 MTP。采样、停止串、流式输出和取消共用同一回调。当前 ks_chat_run_v1 在 C++ 侧过滤推理区和协议标记，回调只提供可见正文。Swift 流式缓冲从空串开始，避免重复添加思考标记而隐藏正式回答。取消或异常会释放会话。前缀完全匹配时可复用文本状态。

本地聊天默认温度为 0，默认开启 MTP。已有的温度和开关设置会保留，可在设置的 Models 页恢复默认值。主模型接受至少一个草稿词元后，回答下方显示“MTP · 已生效”。完成后显示接受数和提议数。已验证但未接受、未产生草稿、手动关闭、温度非零和缺少权重分别标明。旧消息和 OpenAI 回答不补写状态。

生成图片前先释放聊天会话。图像和语音识别通过应用内的 Helpers/kernstride 执行，
KernStride 系统音色使用 ks_speech_worker。任务临时文件位于独立目录，结束时清理。
用户另行启用的 Local API 只提供回环文本对话。

macOS 的本地 Qwen3-TTS BF16 使用 libks_chat.dylib 提供的进程内语音会话。共享引擎
在专用串行队列加载并复用模型，按块输出 PCM。停止朗读会取消当前合成，权重可供下次请求
复用。发生内存压力或切换模型时，引擎可以释放当前权重。书籍朗读在当前段播放时提前
准备下一段。

旧 mlx 提供方标识映射到本地入口，但仅列出 KernStride 支持的模型。旧 Gemini 和 Ollama 会话可读取，生成时提示重新选择。未配置本地模型时仍可使用已配置的 OpenAI 服务。历史模型库、旧测试和转换工具不参与 App 构建。

## 验证

从 Synomancer 仓库执行。前两项不需要真实权重，OpenAI 测试使用本机回环模拟响应。第三项可加一张测试图片路径。第四项需要在新的可写测试目录中放置 input.png，并安装中文系统音色及离线识别资源。

```sh
Tests/run-kernstride-tests.sh
python3 Tests/run-swiftdata-tests.py
Tests/run-kernstride-tests.sh "$HF_HOME" Synomancer/Qwen4-35B-A3B-oQ4e-mtp-bf16
Tests/run-kernstride-media.sh "$HF_HOME" "$TEST_DIRECTORY"
```
