# FixedPageQA 真机可视化验证

使用带本地签名配置的 Mac 和已解锁的 13 英寸 iPad Pro。按 [EBook 第 42 阶段](../../Libraries/EBook/DESIGN.md) 准备两本本地样书，将副本分别命名为 `English.epub` 和 `Chinese.epub`。在仓库根目录运行以下命令。

```sh
EBOOK_REAL_PROFILE_DIR="/path/to/books" bash Tools/FixedPageQA/review.sh "<iPad UDID>"
```

脚本在 `.build/FixedPageQA` 生成 Release 工程，运行 `testCaptureBookReview`，再独立启动查看器。每本书保留前三页和四个滚动位置，每个位置保留首次非首帧采样的 System、Metal 和差异图。设备保留最近一组完整结果，卸载 FixedPageQA 可清除。样书和生成的画面仅供本地验证。

轻触切换面板，滑动切换采样位置。竖屏按 2064 × 2752 像素展示，横屏等比缩放。差异图按 RGBA 的最大通道差着色，黑色表示相同，黄色放大八倍，红色表示超过 32。

静态对照显示采集耗时，包含 Metal 图像交付，不含图片导出和屏幕显示。比较版本性能时单独运行 `testRealBookWindowProfile`，避免采集过程的编码和磁盘活动影响后续帧。

## 中英文纯文字相位对照

用静态 Noto Serif CJK Super OTC 的第 12 号字面（SC Regular）和 Homebrew 的 `hb-subset` 在样书目录生成本地字体子集。

```sh
export EBOOK_REAL_PROFILE_DIR="/path/to/books"
python3 Tools/FixedPageQA/prepare_font.py "$EBOOK_REAL_PROFILE_DIR" ~/Library/Fonts/NotoSerifCJK.ttc
bash Tools/FixedPageQA/review.sh "<iPad UDID>" --matched
```

`testCaptureMatchedProse` 把两章的原文重排为统一的满页段落。左右滑动或点按「精确」「4 × 4」切换相位。Core Graphics 和 Metal 绘制同一份 HarfBuzz 排版，差异图比较两者的输出。暂停连续绘制后，面板显示采集的首次绘制耗时和图集命中率。单独运行 `testMatchedProseProfile` 可跳过 PNG 导出并测量首次和三次重复绘制。重复绘制直接复用字形实例时没有图集查询。

### 连续绘制

在 `--matched` 模式下选择 HB Core Graphics 或 HB Metal，顶部决定预览画面，底部同时保留两条路径最近一次完整采样的结果。两条路径预热后各自独占至少一秒，交替重复，每条路径约两秒更新一次。蓝色标出当前计时路径。每次以实际完成整页绘制的帧数除以采样经过的秒数。预览只取最新图像，最多每秒更新 30 次，绘制循环不等待显示刷新。

计时复用排版快照和字形资源，绕过整页纹理缓存。HB + Core Graphics 每帧生成新图像，HB + Metal 每帧等待 GPU 完成并交付可读取的图像。满足行对齐和内存预算时，图像直接引用共享缓冲区，读回时间为零。其他情况仍计入复制耗时。结果反映同页重复绘制吞吐量，不含首次排版和页面切换。切换样书、相位或预览路径会重新预热。切换至差异图、暂停或应用失去前台时停止循环。轻触隐藏面板可继续绘制。

## 真机性能与精度回归

准备好上述两本样书和 `Bench.otf` 后，运行以下命令。测试使用签名的 Release 包，不导出 PNG，也不会启动连续预览。

```sh
EBOOK_REAL_PROFILE_DIR="/path/to/books" bash Tools/FixedPageQA/review.sh "<iPad UDID>" --profile
```

- `Single` 比较英文原书第 2 页和中文原书第 1 页。每种绘制器各测首帧和三次重绘，计时不含排版、快照构建与像素比较。
- `Matched` 使用统一字体、字号和版心，分别测量 Core Graphics、Metal 精确位置和 Metal 默认的双轴四分之一像素量化。
- `Book42` 覆盖真实翻页和连续滚动。翻页可能直接命中整页缓存或采用预取结果，滚动可复用已有像素。这两类延迟和单页重绘分开统计。
- `mean` 是每个 RGBA 通道的平均绝对误差（0–255），`outliers` 是至少一个通道误差超过 32 的像素占比。每次比较要求前者小于 3，后者小于 5.5%。

### 13 英寸 iPad Pro（M5）实测

以 `5b42bee3` 为基线，两版均应用 QA 链接修复。两者使用同一套样书与 Release 配置，单独构建，按串行、并行、并行、串行、串行、并行的顺序在同一设备上运行。页面为 1032 × 1376 pt，输出为 2064 × 2752 像素。下表是并行版的绘制耗时中位数，单位为毫秒。每种绘制器每页有 3 次首帧和 9 次重绘，滚动各有 36 次采样。

| 原书样本 | Core Graphics 首帧 | Metal 首帧 | Core Graphics 重绘 | Metal 重绘 | Core Graphics 滚动 | Metal 滚动 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Effortless English | 201.84 | 7.92 | 201.65 | 2.10 | 153.56 | 9.12 |
| 财务自由之路 | 47.03 | 11.09 | 46.33 | 1.91 | 54.60 | 4.10 |

英文第 1 页含图文，单独观察 `Book42 English first`。最多四路并行准备矢量管线后，准备耗时（`warm`）中位数由 16.41 降至 6.38 毫秒，首帧由 32.31 降至 22.18 毫秒。首帧指本轮新渲染器首次绘制，系统可能复用驱动缓存。探索阶段曾测到 493.62 毫秒的首次图文绘制，未清空设备缓存复现该状态，不能据此估计全冷启动收益。

每轮比较 62 组图像，六轮逐场景的两项误差指标一致。相对 Core Graphics，最大平均通道误差为 0.5984，最高超差像素占比为 0.0386%（向上取整）。统一版心的英文和中文各排 29 行，Metal 精确位置的平均误差分别为 0.0499 和 0.0693，默认 4 × 4 量化为 0.3324 和 0.2850。计时包含图像交付，不含屏幕呈现。
