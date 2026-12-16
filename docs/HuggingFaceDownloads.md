# Hugging Face 模型下载

设置 → Models → Hugging Face → **下载 HF 模型**。输入 `namespace/model` 和 Revision（默认 `main`），先点击“检查模型”查看文件数量、总大小和固定的 commit，再点击“下载到 HF_HOME”。默认缓存为 `~/.cache/huggingface/hub`，与聊天、图像和 Qwen3-TTS 共用。

首次下载需要在 macOS 文件夹选择器中选择 HF_HOME，授予写入权限；此前的模型读取授权仅允许读取。可以选择 `huggingface` 根目录或 `hub` 目录，前者的模型保存到其 `hub` 子目录。后续下载复用保存的授权。

受限或私有仓库可以填写有访问权限的 HF Token。Token 仅保存在 App 本次运行的内存中，不写入设置或日志。受限仓库需要先在 Hugging Face 网页接受访问条款。

受限仓库在未授权的文件列表中可能将 LFS 哈希隐藏为 `********`。App 会用不跟随 CDN 重定向的 HEAD 请求读取真实哈希、文件大小和 commit；无权限时提示填写 Token 和申请仓库访问，不把隐藏哈希误报为损坏文件，也不会使用 Git LFS 指针的哈希校验权重。若 App 无法读取终端保存的 HF 凭据，请在下载区域填写 Token。参考 [HF 受限模型访问说明](https://huggingface.co/docs/hub/models-gated)。

下载采用原生 Swift 和 Hugging Face Swift SDK 获取文件列表，串行流式写入缓存；不调用 Python 或 `hf` CLI。关闭设置窗口后下载继续，点击“停止”保留当前文件的 `.incomplete`。网络中断后也保留收到的字节，再次点击下载时通过 HTTP Range 续传；若服务器不支持 Range，则安全重下当前文件。已完成的文件直接复用。若仓库 commit 已改变，新版本的不同文件可能需要重新下载。

文件完成时检查大小和哈希：LFS 文件使用 SHA-256，普通文件使用 Git blob SHA-1。校验失败的当前文件不会发布为完成文件；其他完成的文件保留。缓存使用标准 `models--namespace--model/{blobs,snapshots,refs}` 结构和相对符号链接，可与 HF CLI 共用。

默认筛选常见模型文件。“下载全部仓库文件”可覆盖筛选。可运行的模型见 [KernStride 集成说明](KernStride.md)。
