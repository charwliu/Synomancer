# SwiftEBook

Swift 6 本地包，支持 macOS 14 和 iOS 17 及以上版本，无第三方包依赖。[V1 设计](DESIGN.md) 给出了完整接口和迁移验收要求。

第一阶段提供两个 SwiftPM 产品。

- `SwiftEBook` 提供出版物、资源、导航和定位值类型，以及 `PublicationSource` 协议。内部的 EPUBCore 按需读取 OCF 资源，KindleCore 读取 PalmDB 记录、选择 MOBI6 或 KF8 版本并解码正文和索引。
- `BookCompression` 提供共享的 zlib 和原始 DEFLATE 解压。整段解压要求输入完全消耗，前缀解压返回实际消耗的字节数，供 PDF 内联图像等使用。

应用通过 `@_spi(Reader)` 接入底层解析。该过渡接口不属于冻结的公开 API。文件授权、书库错误提示和封面缩略图策略由宿主处理。章节重建、排版及显示仍在 Reader 中。当前包尚未提供完整的文档打开入口。

## 验证

在本目录运行包测试，模拟器名称可按本机配置替换。

```sh
swift test
xcodebuild -scheme SwiftEBook-Package -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5),OS=latest' test
```

在 Synomancer 仓库根目录运行 V1 契约校验和阅读器集成测试。

```sh
python3 Tests/verify-swiftebook-v1.py
bash Tests/run-reader-library-tests.sh --ebook-containers
bash Tests/run-reader-library-tests.sh --epub-render
```
