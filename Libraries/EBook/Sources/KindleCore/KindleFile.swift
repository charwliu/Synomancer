/**
 * @file KindleFile.swift
 * @brief 定义 Kindle 容器错误类型、PalmDB/MOBI/KF8 文件头解析及按需记录读取能力。
 */

import PublicationCore
import CoreFoundation
import Foundation
import GraphicsCore

/**
 * @brief 读取或解析 Kindle（MOBI/AZW3/KF8）电子书时可能抛出的错误类型。
 */
public enum KindleFailure: Error, Equatable {
    /// @brief Kindle 文件结构损坏、偏移越界或格式不合法。
    case damagedKindleBook
    /// @brief 电子书受 DRM 加密保护，无法直接读取。
    case protectedBook
    /// @brief 电子书文本、字典、索引或单个资源超出了安全资源上限。
    case publicationResourceLimit
    /// @brief MOBI 文件头声明了不受支持的压缩算法。
    case unsupportedKindleCompression
    /// @brief MOBI 文件头声明了不受支持的文本字符编码。
    case unsupportedKindleEncoding
    /// @brief MOBI 文件头版本号超出支持范围（仅支持版本 1 至 8）。
    case unsupportedKindleVersion
}

/**
 * @brief Kindle PalmDB 容器读取器，负责索引 Palm 记录表并将文件句柄生命周期限定在单次读取内。
 *
 * 自动识别纯 MOBI、纯 KF8 以及包含主/次双文件头的混合 Kindle（Hybrid）容器，
 * 提供文本记录顺序解压、随机记录与媒体资源读取、固定版式 RESC 记录定位及封面预览提取。
 */
public struct KindleFile: Sendable {
    /**
     * @brief KF8（MOBI 版本 8）文件头中记录的关键结构化索引与流表位置。
     */
    public struct KF8Records: Sendable {
        /// @brief 骨架索引（SKEL INDX）相对于当前文件头的记录偏移；不存在时为 `nil`。
        public let skeleton: Int?
        /// @brief 片段索引（FRAG INDX）相对于当前文件头的记录偏移；不存在时为 `nil`。
        public let fragments: Int?
        /// @brief 目录导航索引（NCX INDX）相对于当前文件头的记录偏移；不存在时为 `nil`。
        public let navigation: Int?
        /// @brief 流表记录（FDST）相对于当前文件头的记录偏移；不存在时为 `nil`。
        public let flowTable: Int?
        /// @brief FDST 流表中声明的数据流总数。
        public let flowCount: Int
    }

    /**
     * @brief Kindle 容器支持的文本字符编码。
     */
    public enum Encoding: Int, Sendable {
        /// @brief Windows-1252（CP1252）单字节编码。
        case windows1252 = 1252
        /// @brief UTF-8 编码。
        case utf8 = 65001

        /**
         * @brief 将原始字节数据按当前编码解码为 Swift 字符串。
         *
         * 在 `.windows1252` 模式下，若系统解码失败则回退到逐字节映射表，
         * 并将 5 个未分配码位保留为对应控制字符以与 Web 阅读器行为一致。
         *
         * @param bytes 待解码的原始字节数据。
         * @return 解码得到的字符串。
         */
        public func decode(_ bytes: Data) -> String {
            switch self {
            case .utf8:
                return String(decoding: bytes, as: UTF8.self)
            case .windows1252:
                if let decoded = String(data: bytes, encoding: .windowsCP1252) { return decoded }
                // The five unassigned values are retained as control characters, as in the web reader.
                let scalars = bytes.map(Self.windowsScalar)
                return String(String.UnicodeScalarView(scalars))
            }
        }

        /**
         * @brief 将单个 Windows-1252 字节映射为对应的 Unicode 标量。
         *
         * @param byte 输入的单字节值。
         * @return 对应的 Unicode 标量（`0x80...0x9F` 区间按 CP1252 扩展表映射）。
         */
        public static func windowsScalar(_ byte: UInt8) -> Unicode.Scalar {
            Unicode.Scalar((0x80...0x9F).contains(byte) ? windowsExtensions[Int(byte) - 0x80] : UInt32(byte))!
        }

        /// @brief Windows-1252 在 `0x80...0x9F` 区间的 32 个 Unicode 码点映射表。
        private static let windowsExtensions: [UInt32] = [
            0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
            0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
            0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
            0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178
        ]
    }

    /**
     * @brief 解析后的 MOBI/KF8 文件头及 EXTH 扩展元数据快照。
     */
    private struct Header: Sendable {
        /// @brief MOBI 格式版本号（1 至 8，8 表示 KF8）。
        let version: Int
        /// @brief 正文及元数据使用的字符编码。
        let encoding: Encoding
        /// @brief 正文记录使用的压缩类型。
        let compression: KindleCompression.Kind
        /// @brief 解压后正文的声明总字节长度。
        let textLength: Int
        /// @brief 正文记录总条数。
        let textRecordCount: Int
        /// @brief 文本记录尾部附加数据位标志（多字节重叠与尾随项计数）。
        let trailingFlags: Int
        /// @brief HUFF 字典起始记录相对偏移。
        let huffmanRecord: Int
        /// @brief HUFF/CDIC 字典记录总数。
        let huffmanRecordCount: Int
        /// @brief 首个图像/字体等非文本资源记录的绝对索引。
        let resourceStart: Int?
        /// @brief 混合容器中指向 KF8 次文件头的记录索引（来自 EXTH 121）。
        let secondHeader: Int?
        /// @brief 书名（优先采用 EXTH 503，否则回退至文件头内嵌标题）。
        let title: String?
        /// @brief 作者列表（来自 EXTH 100）。
        let authors: [String]
        /// @brief 书籍语言标识符（优先采用 EXTH 524，否则按 Windows LCID 转换）。
        let language: String?
        /// @brief 候选封面与缩略图相对于 `resourceStart` 的资源偏移列表。
        let coverOffsets: [Int]
        /// @brief KF8 专属结构化记录索引集合；非 KF8 版本为 `nil`。
        let kf8Records: KF8Records?
        /// @brief 是否为固定版式（Fixed-Layout）电子书。
        let isFixedLayout: Bool
        /// @brief 固定版式声明的原始页面分辨率（来自 EXTH 126）。
        let originalResolution: Size2D?
        /// @brief 声明的阅读方向（小写化，来自 EXTH 527，如 `"rtl"`）。
        let readingDirection: String?

        /**
         * @brief 从记录 0 或混合容器边界记录中解析 MOBI 文件头与 EXTH 元数据。
         *
         * @param bytes 文件头记录的原始字节数据。
         * @param expectsKF8 是否要求该文件头必须为 KF8（版本 8）格式。
         * @throws KindleFailure 当文件头损坏、受 DRM 保护或版本/编码/压缩不受支持时抛出错误。
         */
        init(_ bytes: Data, expectsKF8: Bool = false) throws {
            guard bytes.count >= 40, bytes.kindleMatches("MOBI", at: 16) else { throw KindleFailure.damagedKindleBook }
            guard bytes.kindleUInt16(at: 12) == 0 else { throw KindleFailure.protectedBook }
            let headerEnd = 16 + bytes.kindleUInt32(at: 20)
            let version = bytes.kindleUInt32(at: 36)
            guard (40...bytes.count).contains(headerEnd),
                  !expectsKF8 || version == 8, version != 8 || headerEnd >= 256 else {
                throw KindleFailure.damagedKindleBook
            }
            guard (1...8).contains(version) else { throw KindleFailure.unsupportedKindleVersion }
            guard let encoding = Encoding(rawValue: bytes.kindleUInt32(at: 28)) else {
                throw KindleFailure.unsupportedKindleEncoding
            }
            guard let compression = KindleCompression.Kind(rawValue: bytes.kindleUInt16(at: 0)) else {
                throw KindleFailure.unsupportedKindleCompression
            }
            self.version = version
            self.encoding = encoding
            self.compression = compression
            textLength = bytes.kindleUInt32(at: 4)
            textRecordCount = bytes.kindleUInt16(at: 8)
            guard textRecordCount > 0 else { throw KindleFailure.damagedKindleBook }

            func field(_ offset: Int) -> Int? {
                offset + 4 <= headerEnd ? bytes.kindleUInt32(at: offset) : nil
            }
            trailingFlags = field(240) ?? 0
            huffmanRecord = field(112) ?? 0
            huffmanRecordCount = field(116) ?? 0
            resourceStart = field(108).flatMap(Self.recordIndex)
            kf8Records = version == 8 ? KF8Records(skeleton: field(252).flatMap(Self.recordIndex),
                                                  fragments: field(248).flatMap(Self.recordIndex),
                                                  navigation: field(244).flatMap(Self.recordIndex),
                                                  flowTable: field(192).flatMap(Self.recordIndex),
                                                  flowCount: field(196) ?? 0) : nil

            let titleStart = field(84) ?? 0
            let titleLength = field(88) ?? 0
            guard titleStart <= bytes.count, titleLength <= bytes.count - titleStart else {
                throw KindleFailure.damagedKindleBook
            }
            let metadata = try Self.extendedMetadata(in: bytes, at: headerEnd, encoding: encoding,
                                                     enabled: (field(128) ?? 0) & 0x40 != 0)
            secondHeader = metadata.boundary.flatMap(Self.recordIndex)
            title = metadata.title ?? Self.metadataText(bytes, at: titleStart, length: titleLength, encoding: encoding)
            authors = metadata.authors
            language = metadata.language ?? field(92).flatMap(Self.languageIdentifier)
            coverOffsets = [metadata.cover, metadata.thumbnail].compactMap { $0.flatMap(Self.recordIndex) }
            isFixedLayout = metadata.fixedLayout?.lowercased() == "true"
            originalResolution = metadata.originalResolution.flatMap(Self.resolution)
            readingDirection = metadata.readingDirection?.lowercased()
        }

        /**
         * @brief 将 `"宽x高"` 形式的分辨率文本解析为 `Size2D`。
         *
         * @param value EXTH 126 中的原始分辨率字符串。
         * @return 宽高均在 `1...32_768` 范围内的尺寸；格式无效时返回 `nil`。
         */
        private static func resolution(_ value: String) -> Size2D? {
            let fields = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
            guard fields.count == 2,
                  let width = Double(fields[0].trimmingCharacters(in: .whitespaces)),
                  let height = Double(fields[1].trimmingCharacters(in: .whitespaces)),
                  (1...32_768).contains(width), (1...32_768).contains(height) else { return nil }
            return Size2D(width: width, height: height)
        }

        /**
         * @brief 暂存从 EXTH 扩展头中提取的各项元数据字段。
         */
        private struct ExtendedMetadata {
            /// @brief EXTH 121：混合容器 KF8 边界记录偏移。
            var boundary: Int?
            /// @brief EXTH 503：更新后的书名。
            var title: String?
            /// @brief EXTH 100：作者名称列表（最多保留 64 项）。
            var authors: [String] = []
            /// @brief EXTH 524：语言标签。
            var language: String?
            /// @brief EXTH 201：封面资源偏移。
            var cover: Int?
            /// @brief EXTH 202：缩略图资源偏移。
            var thumbnail: Int?
            /// @brief EXTH 122：固定版式标志文本。
            var fixedLayout: String?
            /// @brief EXTH 126：原始分辨率文本。
            var originalResolution: String?
            /// @brief EXTH 527：页面翻页/阅读方向文本。
            var readingDirection: String?
        }

        /**
         * @brief 解析紧随 MOBI 头之后的 EXTH 扩展元数据区块。
         *
         * @param bytes 完整文件头记录字节数据。
         * @param start EXTH 区块起始字节偏移。
         * @param encoding 元数据字符串使用的字符编码。
         * @param enabled 文件头 EXTH 标志位是否指示存在 EXTH 区块。
         * @return 解析得到的扩展元数据集合；未启用时返回空结构。
         * @throws KindleFailure 当 EXTH 标识、长度或条目边界非法时抛出错误。
         * @throws CancellationError 当任务被取消时抛出取消错误。
         */
        private static func extendedMetadata(in bytes: Data, at start: Int, encoding: Encoding,
                                             enabled: Bool) throws -> ExtendedMetadata {
            var metadata = ExtendedMetadata()
            guard enabled else { return metadata }
            guard bytes.count - start >= 12, bytes.kindleMatches("EXTH", at: start) else {
                throw KindleFailure.damagedKindleBook
            }
            let size = bytes.kindleUInt32(at: start + 4)
            let count = bytes.kindleUInt32(at: start + 8)
            guard (12...(bytes.count - start)).contains(size), count <= (size - 12) / 8 else {
                throw KindleFailure.damagedKindleBook
            }
            let end = start + size
            var offset = start + 12
            for entry in 0..<count {
                if entry.isMultiple(of: 1024) { try Task.checkCancellation() }
                guard end - offset >= 8 else { throw KindleFailure.damagedKindleBook }
                let type = bytes.kindleUInt32(at: offset)
                let length = bytes.kindleUInt32(at: offset + 4)
                guard (8...(end - offset)).contains(length) else { throw KindleFailure.damagedKindleBook }
                let payload = offset + 8
                switch type {
                case 121:
                    guard length == 12, metadata.boundary == nil else { throw KindleFailure.damagedKindleBook }
                    metadata.boundary = bytes.kindleUInt32(at: payload)
                case 201 where length == 12:
                    metadata.cover = bytes.kindleUInt32(at: payload)
                case 202 where length == 12:
                    metadata.thumbnail = bytes.kindleUInt32(at: payload)
                case 100, 122, 126, 503, 524, 527:
                    if let value = metadataText(bytes, at: payload, length: length - 8, encoding: encoding) {
                        if type == 100, metadata.authors.count < 64 { metadata.authors.append(value) }
                        if type == 122 { metadata.fixedLayout = value }
                        if type == 126 { metadata.originalResolution = value }
                        if type == 503 { metadata.title = value }
                        if type == 524, metadata.language == nil { metadata.language = String(value.prefix(128)) }
                        if type == 527 { metadata.readingDirection = value }
                    }
                default: break
                }
                offset += length
            }
            return metadata
        }

        /**
         * @brief 解码并清理文件头或 EXTH 中的文本字段。
         *
         * 截断至最多 4096 字节，在不将 `<` 解释为标签的前提下解码 HTML 字符实体，
         * 并去除首尾空白与控制字符。
         *
         * @param bytes 原始记录字节数据。
         * @param offset 文本起始字节偏移。
         * @param length 文本声明字节长度。
         * @param encoding 解码使用的字符编码。
         * @return 清理后的非空文本；若为空则返回 `nil`。
         */
        private static func metadataText(_ bytes: Data, at offset: Int, length: Int, encoding: Encoding) -> String? {
            guard length > 0 else { return nil }
            var value = encoding.decode(bytes.subdata(in: offset..<(offset + min(length, 4096))))
            if value.contains("&") {
                // Decode references without interpreting markup in the metadata as elements.
                let escaped = value.replacingOccurrences(of: "<", with: "&lt;")
                let wrapped = Data("<html><body>\(escaped)</body></html>".utf8)
                value = (try? EBookMarkup.readChapter(wrapped, mediaType: "text/html").rawText) ?? value
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            return trimmed.isEmpty ? nil : trimmed
        }

        /**
         * @brief 将 32 位记录索引字段规范化为可选索引（`0xFFFFFFFF` 表示缺失）。
         *
         * @param value 读取出的无符号 32 位整数值。
         * @return 有效索引值，若等于 `UInt32.max` 则返回 `nil`。
         */
        private static func recordIndex(_ value: Int) -> Int? {
            value == Int(UInt32.max) ? nil : value
        }

        /**
         * @brief 将 MOBI 文件头中的 Windows 语言代码（LCID）转换为 BCP-47 风格语言标签。
         *
         * @param code 文件头偏移 92 处读取的语言代码字段。
         * @return 对应的语言或地区标识符；无效或为 0 时返回 `nil`。
         */
        private static func languageIdentifier(_ code: Int) -> String? {
            let lcid = UInt32(code & 0xFFFF)
            guard lcid != 0 else { return nil }
            let isPrimaryOnly = lcid < 0x400
            guard let identifier = CFLocaleCreateLocaleIdentifierFromWindowsLocaleCode(kCFAllocatorDefault,
                                                                                       isPrimaryOnly ? lcid | 0x400 : lcid)
            else { return nil }
            let locale = Locale(identifier: identifier.rawValue as String)
            return isPrimaryOnly ? locale.language.languageCode?.identifier : locale.identifier.replacingOccurrences(of: "_", with: "-")
        }
    }

    /// @brief 单条记录及独立 MOBI6 文本允许的最大字节上限（48 MiB）。
    private static let recordLimit = 48 * 1024 * 1024
    /// @brief KF8 解压后全部正文流允许的最大累计字节上限（1536 MiB）。
    private static let expandedKF8Limit = 1536 * 1024 * 1024

    /// @brief 底层电子书文件在本地文件系统中的 URL。
    private let file: URL
    /// @brief PalmDB 各记录在文件中的起始偏移数组（末尾附加文件总长度作为哨兵）。
    private let offsets: [UInt64]
    /// @brief 当前选用的有效文件头（混合容器中优先指向 KF8 次文件头）。
    private let header: Header
    /// @brief 首个媒体/字体等资源记录在 PalmDB 中的绝对索引（始终取自主文件头）。
    private let resourceStart: Int?
    /// @brief 容器格式种类（独立 Kindle 或混合 Kindle）。
    public let container: EBookContainerKind
    /// @brief 电子书标题；未声明时为 `nil`。
    public var title: String? { header.title }
    /// @brief 电子书作者名称列表。
    public var authors: [String] { header.authors }
    /// @brief 当前生效的 MOBI/KF8 文件头所在的 Palm 记录绝对索引。
    public let headerRecord: Int
    /// @brief 指示当前读取视图是否使用 KF8（版本 8）格式。
    public var usesKF8: Bool { header.version == 8 }
    /// @brief 正文与索引使用的字符编码。
    public var encoding: Encoding { header.encoding }
    /// @brief 电子书语言标识符；未声明时为 `nil`。
    public var language: String? { header.language }
    /// @brief 电子书阅读方向（如 `"rtl"`）；未声明时为 `nil`。
    public var readingDirection: String? { header.readingDirection }
    /// @brief 指示电子书是否声明为固定版式（Fixed-Layout）。
    public var isFixedLayout: Bool { header.isFixedLayout }
    /// @brief 固定版式声明的原始分辨率；未声明时为 `nil`。
    public var originalResolution: Size2D? { header.originalResolution }
    /// @brief KF8 专属索引与流表记录位置；非 KF8 时为 `nil`。
    public var kf8Records: KF8Records? { header.kf8Records }
    /// @brief 从 `headerRecord` 起算的可用记录总数。
    public var recordCount: Int { offsets.count - 1 - headerRecord }

    /**
     * @brief 打开并索引指定的 Kindle 文件。
     *
     * 读取 PalmDB 记录偏移表并解析主文件头；若检测到包含 KF8 次文件头的混合容器，
     * 则自动切换到 KF8 次文件头并保留主文件头的资源起始偏移。
     *
     * @param file 本地 Kindle 电子书文件 URL。
     * @throws KindleFailure 当文件头、记录偏移表损坏或受 DRM 保护时抛出错误。
     * @throws Error 当底层文件 I/O 失败时抛出系统错误。
     */
    public init(file: URL) throws {
        self.file = file
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let end = try input.seekToEnd()
        let prefix = try Self.read(input, at: 0, count: 78)
        guard prefix.kindleMatches("BOOKMOBI", at: 60) else { throw KindleFailure.damagedKindleBook }
        let count = prefix.kindleUInt16(at: 76)
        let tableEnd = UInt64(78 + count * 8)
        guard count > 1, tableEnd <= end else { throw KindleFailure.damagedKindleBook }
        let table = try Self.read(input, at: 78, count: count * 8)
        var offsets: [UInt64] = []
        offsets.reserveCapacity(count + 1)
        for index in 0..<count {
            let position = UInt64(table.kindleUInt32(at: index * 8))
            guard position >= (offsets.last ?? tableEnd), position <= end else { throw KindleFailure.damagedKindleBook }
            offsets.append(position)
        }
        offsets.append(end)
        self.offsets = offsets

        let primary = try Header(Self.record(0, from: input, offsets: offsets))
        guard primary.textRecordCount < count else { throw KindleFailure.damagedKindleBook }
        resourceStart = primary.resourceStart
        if primary.version != 8, let secondary = primary.secondHeader {
            guard secondary > primary.textRecordCount, secondary < count else { throw KindleFailure.damagedKindleBook }
            let selected = try Header(Self.record(secondary, from: input, offsets: offsets), expectsKF8: true)
            guard selected.textRecordCount < count - secondary else { throw KindleFailure.damagedKindleBook }
            container = .hybridKindle
            headerRecord = secondary
            header = selected
        } else {
            container = .kindle
            headerRecord = 0
            header = primary
        }
    }

    /**
     * @brief 依次读取并解压全部文本记录，通过回调交付每条记录在原始解压流中的字节范围与内容。
     *
     * 回调报告的范围对应字符解码前的原始解压字节偏移；单个多字节 UTF-8 序列可能跨越相邻记录边界。
     *
     * @param consume 接收每条已解压文本记录的累计字节范围与原始数据的闭包。
     * @throws KindleFailure 当正文总长度超过上限、解压失败或实际总字节数小于文件头声明长度时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func readTextRecords(_ consume: (Range<Int>, Data) throws -> Void) throws {
        let limit = usesKF8 ? Self.expandedKF8Limit : Self.recordLimit
        guard header.textLength <= limit else { throw KindleFailure.publicationResourceLimit }
        var end = 0
        try withTextRecordReader { read in
            for index in 0..<header.textRecordCount {
                let decoded = try read(index)
                guard decoded.count <= limit - end else { throw KindleFailure.publicationResourceLimit }
                let next = end + decoded.count
                try consume(end..<next, decoded)
                end = next
            }
        }
        guard end > 0, end >= header.textLength else { throw KindleFailure.damagedKindleBook }
    }

    /**
     * @brief 在单次文件句柄作用域内构建文本解压上下文，供调用方按索引按需读取任意文本记录。
     *
     * @param operation 接收按零基文本记录索引解压数据的读取闭包的执行块。
     * @return `operation` 闭包的返回值。
     * @throws KindleFailure 当记录索引越界、字典初始化失败或记录解压失败时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func withTextRecordReader<T>(_ operation: ((Int) throws -> Data) throws -> T) throws -> T {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let compression = try KindleCompression(header.compression, dictionaryCount: header.huffmanRecordCount) { index in
            try Self.record(headerRecord + header.huffmanRecord + index, from: input, offsets: offsets)
        }
        return try operation { index in
            try Task.checkCancellation()
            guard (0..<header.textRecordCount).contains(index) else { throw KindleFailure.damagedKindleBook }
            let record = try Self.record(headerRecord + index + 1, from: input, offsets: offsets)
            return try compression.decode(try Self.textPayload(in: record, flags: header.trailingFlags))
        }
    }

    /**
     * @brief 读取相对于当前有效文件头（`headerRecord`）的指定 Palm 记录原始字节。
     *
     * @param index 相对于 `headerRecord` 的零基记录索引。
     * @return 对应记录的原始字节数据。
     * @throws KindleFailure 当索引越界或记录大小超出上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func record(at index: Int) throws -> Data {
        try Task.checkCancellation()
        guard (0..<recordCount).contains(index) else { throw KindleFailure.damagedKindleBook }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try Self.record(headerRecord + index, from: input, offsets: offsets)
    }

    /**
     * @brief 读取相对于主文件头资源起始偏移（`resourceStart`）的媒体或字体资源记录。
     *
     * @param index 相对于 `resourceStart` 的零基资源索引。
     * @param limit 调用方允许的最大字节数（会与容器级 `recordLimit` 取较小值）。
     * @return 对应资源记录的原始字节数据。
     * @throws KindleFailure 当容器不含资源区、索引越界或资源超出大小上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func resource(at index: Int, limit: Int) throws -> Data {
        try Task.checkCancellation()
        guard let resourceStart, index >= 0, index < offsets.count - 1 - resourceStart else {
            throw KindleFailure.damagedKindleBook
        }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try Self.record(resourceStart + index, from: input, offsets: offsets, limit: min(limit, Self.recordLimit))
    }

    /**
     * @brief 扫描容器中的资源记录，查找用于固定版式书脊属性（如跨页设置）的 `RESC` 记录。
     *
     * @return 找到的首条 `RESC` 记录完整字节数据；未找到时返回 `nil`。
     * @throws KindleFailure 当读取到的 `RESC` 记录损坏或超过 4 MiB 上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func fixedLayoutSpineRecord() throws -> Data? {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let start = max(headerRecord + 1, resourceStart ?? headerRecord + 1)
        guard start < offsets.count - 1 else { return nil }
        for index in start..<(offsets.count - 1) {
            try Task.checkCancellation()
            guard offsets[index + 1] - offsets[index] >= 16 else { continue }
            let prefix = try Self.read(input, at: offsets[index], count: 4)
            if prefix.kindleMatches("RESC", at: 0) {
                return try Self.record(index, from: input, offsets: offsets, limit: 4 * 1024 * 1024)
            }
        }
        return nil
    }

    /**
     * @brief 按文件头声明的封面与缩略图候选偏移依次尝试生成封面预览数据。
     *
     * @param makePreview 将原始封面资源字节转换为预览数据的回调闭包。
     * @return 首个成功生成的封面预览字节数据；无可用封面时返回 `nil`。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func coverPreview(using makePreview: (Data) -> Data?) throws -> Data? {
        var cover: Data?
        if let resourceStart {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            for offset in header.coverOffsets {
                try Task.checkCancellation()
                let resource = try? Self.record(resourceStart + offset, from: input, offsets: offsets, limit: 8 * 1024 * 1024)
                if let preview = resource.flatMap(makePreview) {
                    cover = preview
                    break
                }
            }
        }
        return cover
    }

    /**
     * @brief 从已打开的文件句柄中按绝对索引读取单条 Palm 记录。
     *
     * @param index PalmDB 中的绝对零基记录索引。
     * @param file 已打开的只读文件句柄。
     * @param offsets 全部记录起始偏移及文件尾哨兵数组。
     * @param limit 允许读取的最大字节数，默认为 `recordLimit`。
     * @return 记录的原始字节数据。
     * @throws KindleFailure 当索引越界或记录长度超出 `limit` 时抛出错误。
     */
    private static func record(_ index: Int, from file: FileHandle, offsets: [UInt64],
                               limit: Int = recordLimit) throws -> Data {
        guard index >= 0, index < offsets.count - 1 else { throw KindleFailure.damagedKindleBook }
        let length = offsets[index + 1] - offsets[index]
        guard length <= UInt64(limit) else { throw KindleFailure.publicationResourceLimit }
        return try read(file, at: offsets[index], count: Int(length))
    }

    /**
     * @brief 从文件句柄的指定偏移精确读取指定数量的字节。
     *
     * @param file 已打开的只读文件句柄。
     * @param offset 文件内起始字节偏移。
     * @param count 期望读取的字节数。
     * @return 精确长度为 `count` 的字节数据。
     * @throws KindleFailure 当实际可读字节不足 `count` 时抛出错误。
     */
    private static func read(_ file: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: count), data.count == count else { throw KindleFailure.damagedKindleBook }
        return data
    }

    /**
     * @brief 根据 MOBI 文件头的尾随标志剥离单条文本记录末尾的附加条目与多字节字符重叠区。
     *
     * @param record 原始文本记录字节数据。
     * @param flags 文件头偏移 240 处的 `trailingFlags` 位标志。
     * @return 剥离尾部附加数据后的纯压缩文本负载。
     * @throws KindleFailure 当尾随变长长度编码非法或超出记录范围时抛出错误。
     */
    private static func textPayload(in record: Data, flags: Int) throws -> Data {
        var end = record.count
        for _ in 0..<(flags >> 1).nonzeroBitCount {
            var length = 0
            var width = 0
            for index in stride(from: end - 1, through: max(0, end - 4), by: -1) {
                let byte = record[index]
                length |= Int(byte & 0x7F) << (width * 7)
                width += 1
                if byte & 0x80 != 0 { break }
            }
            guard width > 0, length >= width, length <= end else { throw KindleFailure.damagedKindleBook }
            end -= length
        }
        if flags & 1 != 0 {
            guard end > 0 else { throw KindleFailure.damagedKindleBook }
            let length = 1 + Int(record[end - 1] & 3)
            guard length <= end else { throw KindleFailure.damagedKindleBook }
            end -= length
        }
        return record.prefix(end)
    }
}

/**
 * @brief 为 `Data` 提供 Kindle 二进制格式的大端整数读取与魔数匹配辅助方法。
 */
extension Data {
    /**
     * @brief 从指定偏移读取固定宽度的大端无符号整数。
     *
     * @note 调用方须在读取定长字段前先校验外层表或文件头的字节边界。
     * @param offset 起始字节偏移。
     * @param width 读取的字节宽度。
     * @return 解析出的大端整数值。
     */
    fileprivate func kindleInteger(at offset: Int, width: Int) -> Int {
        (offset..<(offset + width)).reduce(0) { ($0 << 8) | Int(self[$1]) }
    }

    /**
     * @brief 从指定偏移读取 16 位大端无符号整数。
     *
     * @param offset 起始字节偏移（调用方需保证至少剩余 2 字节）。
     * @return 转换后的 `Int` 值。
     */
    public func kindleUInt16(at offset: Int) -> Int { kindleInteger(at: offset, width: 2) }

    /**
     * @brief 从指定偏移读取 32 位大端无符号整数。
     *
     * @param offset 起始字节偏移（调用方需保证至少剩余 4 字节）。
     * @return 转换后的 `Int` 值。
     */
    public func kindleUInt32(at offset: Int) -> Int { kindleInteger(at: offset, width: 4) }

    /**
     * @brief 检查指定偏移处的字节序列是否与给定的 ASCII/UTF-8 魔数标记完全匹配。
     *
     * @param marker 期望匹配的标记字符串（如 `"MOBI"`、`"EXTH"`、`"INDX"`）。
     * @param offset 起始检查偏移。
     * @return 若偏移合法且后续字节与标记一致则返回 `true`，否则返回 `false`。
     */
    public func kindleMatches(_ marker: String, at offset: Int) -> Bool {
        let bytes = marker.utf8
        return startIndex <= offset && offset <= endIndex && bytes.count <= endIndex - offset
            && self[offset..<(offset + bytes.count)].elementsEqual(bytes)
    }
}
