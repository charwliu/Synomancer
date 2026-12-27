# FixedPageQA 真机可视化验证

使用带本地签名配置的 Mac 和已解锁的 13 英寸 iPad Pro。按 [EBook 第 42 阶段](../../Libraries/EBook/DESIGN.md) 准备两本本地样书，将副本分别命名为 `English.epub` 和 `Chinese.epub`。在仓库根目录运行以下命令。

```sh
EBOOK_REAL_PROFILE_DIR="/path/to/books" bash Tools/FixedPageQA/review.sh "<iPad UDID>"
```

脚本在 `.build/FixedPageQA` 生成 Release 工程，运行 `testCaptureBookReview`，再独立启动查看器。每本书保留前三页和四个滚动位置，每个位置保留首次非首帧采样的 System、Metal 和差异图。设备保留最近一组完整结果，卸载 FixedPageQA 可清除。样书和生成的画面仅供本地验证。

轻触切换面板，滑动切换采样位置。竖屏按 2064 × 2752 像素展示，横屏等比缩放。差异图按 RGBA 的最大通道差着色，黑色表示相同，黄色放大八倍，红色表示超过 32。

渲染 FPS 为 1000 除以该帧绘制毫秒数，包含 Metal 读回，不含图片导出和屏幕显示。该值不代表屏幕刷新率。比较版本性能时单独运行 `testRealBookWindowProfile`，避免采集过程的编码和磁盘活动影响后续帧。

## 中英文纯文字相位对照

用静态 Noto Serif CJK Super OTC 的第 12 号字面（SC Regular）和 Homebrew 的 `hb-subset` 在样书目录生成本地字体子集。

```sh
export EBOOK_REAL_PROFILE_DIR="/path/to/books"
python3 Tools/FixedPageQA/prepare_font.py "$EBOOK_REAL_PROFILE_DIR" ~/Library/Fonts/NotoSerifCJK.ttc
bash Tools/FixedPageQA/review.sh "<iPad UDID>" --matched
```

`testCaptureMatchedProse` 把两章的原文重排为统一的满页段落。左右滑动或点按「精确」「4 × 1」切换相位。CT 系统独立排版，用于观察整体阅读效果。HB 基准与 HB Metal 使用相同的 HB 排版，差异图只比较后两者。面板显示每种相位各自的首次绘制和图集命中率。单独运行 `testMatchedProseProfile` 可跳过 PNG 导出并测量首次和三次重复绘制。重复绘制直接复用字形实例时没有图集查询。
