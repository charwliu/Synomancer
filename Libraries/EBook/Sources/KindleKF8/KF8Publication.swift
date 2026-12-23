/**
 * @file KF8Publication.swift
 * @brief 实现 KF8（AZW3）骨架/片段章节重组、流表与嵌入资源读取、字体解码及目录索引解析。
 */

import BookCompression
import EBookStyles
import PublicationCore
import KindleCore
import Foundation

/**
 * @brief KF8 出版物底层模型。
 *
 * 直接基于 KF8 的 `SKEL`/`FRAG` 索引与 `FDST` 流表重建阅读顺序与章节字节流，
 * 并保留每个章节片段在原始解压文本流中的字节范围映射以支持精确位置互转与链接定位。
 */
public struct KF8Publication: Sendable {
    /**
     * @brief 重组后 KF8 章节内的字节位置。
     */
    public struct Location: Equatable, Sendable {
        /**
         * @brief 创建一个 KF8 章节内字节位置。
         *
         * @param section 目标章节在 `sections` 中的零基索引。
         * @param byte 目标位置在重组后章节字节流中的偏移量。
         */
        public init(section: Int, byte: Int) {
            self.section = section
            self.byte = byte
        }

        /// @brief 目标章节在 `sections` 中的零基索引。
        public let section: Int
        /// @brief 目标位置在重组后章节字节流中的字节偏移。
        public let byte: Int
    }

    /**
     * @brief 从 KF8 `NCX` 索引解析出的目录大纲条目。
     */
    public struct OutlineItem: Sendable {
        /// @brief 条目在 NCX 索引中的顺序标识符。
        public let id: Int
        /// @brief 父级大纲条目标识符；顶层条目为 `nil`。
        public let parent: Int?
        /// @brief 去除首尾空白后的目录显示标题。
        public let title: String
        /// @brief 条目指向的章节字节位置；无法解析目标片段时为 `nil`。
        public let location: Location?
    }

    /**
     * @brief 单个 KF8 骨架章节的元数据与分段拼接计划。
     */
    public struct Section: Sendable {
        /// @brief 骨架索引条目的原始名称（如 `"SKEL0000000000"`）。
        public let id: String
        /// @brief 指示该章节是否为线性正文（包含至少一个内容片段）。
        public let isLinear: Bool
        /// @brief 拼接完成后的章节总字节数。
        public let byteCount: Int
        /// @brief 该章节涵盖的原始正文流连续字节范围（包含骨架与所属片段）。
        fileprivate let source: Range<Int>
        /// @brief 按最终输出顺序排列的骨架与片段切片列表。
        fileprivate let segments: [Segment]
    }

    /**
     * @brief 按需拼接完成的单个 KF8 章节，提供原始字节、DOM 解析及重组偏移与源偏移双向映射。
     */
    public struct Chapter: FragmentSource {
        /// @brief 拼接完成后的章节完整原始字节数据。
        public let bytes: Data
        /// @brief 章节文本使用的字符编码。
        public let encoding: KindleFile.Encoding
        /// @brief 该章节在阅读器中的稳定书脊标识符。
        public let spineID: String
        /// @brief 该章节骨架在原始正文流中的起始字节偏移。
        fileprivate let skeletonStart: Int
        /// @brief 构成该章节的有序片段切片列表。
        fileprivate let segments: [Segment]

        /// @brief 按 `encoding` 解码得到的章节完整标记文本。
        public var text: String { encoding.decode(bytes) }

        /**
         * @brief 从重组字节偏移处截取所属内容片段的一段标记文本（最多 16 KiB）。
         *
         * @param offset 重组章节字节流中的起始字节偏移。
         * @return 命中非骨架内容片段时返回解码后的局部标记字符串，否则返回 `nil`。
         */
        public func fragmentMarkup(from offset: Int) -> String? {
            guard offset >= 0, let segment = segments.first(where: {
                $0.reconstructedStart <= offset && offset < $0.reconstructedEnd
            }), segment.fragment != nil else { return nil }
            let end = min(segment.reconstructedEnd, offset + 16 * 1024)
            return encoding.decode(bytes.subdata(in: offset..<end))
        }

        /// @brief 章节内首个内容片段在重组字节流中的起始偏移；仅含骨架时为 `nil`。
        public var firstFragmentByte: Int? { segments.first { $0.fragment != nil }?.reconstructedStart }

        /**
         * @brief 将重组章节中的字节偏移映射回原始 KF8 正文流与所属片段的源位置点。
         *
         * @param byte 重组章节字节流中的偏移量。
         * @param affinity 处于相邻片段边界时的归属倾向（`.before` 偏向左侧片段）。
         * @return 对应的 `KF8SourcePoint`；偏移越界或无切片时返回 `nil`。
         */
        public func source(at byte: Int, affinity: TextAffinity) -> KF8SourcePoint? {
            guard (0...bytes.count).contains(byte),
                  let segment = segments.first(where: {
                      byte < $0.reconstructedEnd || (affinity == .before && byte == $0.reconstructedEnd)
                  }) ?? segments.last else { return nil }
            return segment.sourcePoint(at: byte, skeletonStart: skeletonStart)
        }

        /**
         * @brief 将原始 KF8 源位置点反查回重组章节中的字节偏移。
         *
         * @param point 原始正文流及片段信息描述的源位置点。
         * @param affinity 处于切片边界时的归属倾向。
         * @return 对应的重组字节偏移；若位置不属于本章节或相对偏移不匹配则返回 `nil`。
         */
        public func reconstructedByte(at point: KF8SourcePoint, affinity: TextAffinity) -> Int? {
            var boundary: Int?
            for segment in segments where segment.fragment?.id == point.fragmentID {
                let source = segment.source
                let start = segment.fragment?.source.lowerBound ?? skeletonStart
                guard (source.lowerBound...source.upperBound).contains(point.originalByte),
                      point.originalByte - start == point.byteInPart else { continue }
                let byte = segment.reconstructedStart + point.originalByte - source.lowerBound
                if affinity == .before ? point.originalByte > source.lowerBound : point.originalByte < source.upperBound {
                    return byte
                }
                boundary = byte
            }
            return boundary
        }

        /**
         * @brief 将重组后的章节标记解析为 `EBookMarkup.Node` DOM 树。
         *
         * @return 解析得到的文档根节点。
         * @throws KindleFailure 当标记结构严重损坏或超过解析资源上限时抛出对应错误。
         */
        public func markup() throws -> EBookMarkup.Node {
            do {
                return try EBookMarkup.readChapter(Data(text.utf8),
                    mediaType: encoding == .utf8 ? "application/xhtml+xml" : "text/html")
            } catch PublicationReadError.invalidPackage {
                throw KindleFailure.damagedKindleBook
            } catch PublicationReadError.resourceLimit {
                throw KindleFailure.publicationResourceLimit
            }
        }
    }

    /**
     * @brief 重组章节中的一个连续源字节切片（来自骨架或某个插入片段）。
     */
    fileprivate struct Segment: Sendable {
        /// @brief 该切片在原始 KF8 正文流中的半开字节范围。
        let source: Range<Int>
        /// @brief 所属内容片段描述符；若切片来自骨架则为 `nil`。
        let fragment: Fragment?
        /// @brief 该切片在重组后章节字节流中的起始偏移。
        var reconstructedStart: Int = 0

        /// @brief 该切片在重组后章节字节流中的结束偏移（开区间）。
        var reconstructedEnd: Int { reconstructedStart + source.count }

        /**
         * @brief 计算重组字节偏移对应的原始 KF8 源位置点。
         *
         * @param byte 重组字节流中的偏移量。
         * @param skeletonStart 所属章节骨架在原始正文流中的起始偏移。
         * @return 对应的 `KF8SourcePoint`。
         */
        func sourcePoint(at byte: Int, skeletonStart: Int) -> KF8SourcePoint {
            let original = source.lowerBound + byte - reconstructedStart
            return KF8SourcePoint(originalByte: original, fragmentID: fragment?.id,
                                        byteInPart: original - (fragment?.source.lowerBound ?? skeletonStart))
        }
    }

    /**
     * @brief `FRAG` 索引表中描述的单个待插入内容片段。
     */
    fileprivate struct Fragment: Sendable {
        /// @brief 片段编号（对应 `kindle:pos:fid:...` 中的 `fid`）。
        let id: Int
        /// @brief 相对于当前已重组章节起点的插入字节偏移。
        let insertAt: Int
        /// @brief 该片段在原始正文流中的字节范围。
        let source: Range<Int>
    }

    /**
     * @brief 单个片段编号在重组章节中的定位索引项。
     */
    private struct FragmentLocation: Sendable {
        /// @brief 该片段归属的章节零基索引。
        let section: Int
        /// @brief 该片段在章节中被切分或保留的全部重组切片。
        let segments: [Segment]
    }

    /// @brief 单个章节、流切片或解码资源的默认最大字节上限（48 MiB）。
    private static let resourceLimit = 48 * 1024 * 1024
    /// @brief 底层 Kindle 文件读取器。
    private let file: KindleFile
    /// @brief 每条解压文本记录在原始流中的累计结束字节偏移表（用于二分定位记录）。
    private let recordEnds: [Int]
    /// @brief 从 `FDST` 流表解析出的各数据流字节范围（流 0 为正文 HTML/XHTML 流）。
    private let flows: [Range<Int>]
    /// @brief 片段 ID 到所属章节及切片列表的查找表。
    private let fragments: [Int: FragmentLocation]
    /// @brief 按阅读顺序排列的全部 KF8 骨架章节元数据列表。
    public let sections: [Section]
    /// @brief 从可选 `NCX` 索引解析出的平铺目录大纲条目列表。
    public let outline: [OutlineItem]
    /// @brief 当前 KF8 文件头所在的 Palm 记录绝对索引。
    public var headerRecord: Int { file.headerRecord }
    /// @brief 电子书语言标识符；未声明时为 `nil`。
    public var language: String? { file.language }
    /// @brief 电子书阅读方向；未声明时为 `nil`。
    public var readingDirection: String? { file.readingDirection }

    /**
     * @brief 从已打开的 KF8 `KindleFile` 解析骨架、片段、流表与可选目录索引，构建出版物模型。
     *
     * @param file 指向 KF8（或混合容器 KF8 视图）的 `KindleFile` 实例。
     * @throws KindleFailure 当 KF8 索引、流表、骨架或片段结构损坏或超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public init(file: KindleFile) throws {
        self.file = file
        guard let records = file.kf8Records, let skeletonIndex = records.skeleton, let fragmentIndex = records.fragments else {
            throw KindleFailure.damagedKindleBook
        }
        let skeletons = try KindleIndex(at: skeletonIndex, in: file).entries
        let fragmentRows = try KindleIndex(at: fragmentIndex, in: file).entries
        guard !skeletons.isEmpty else { throw KindleFailure.damagedKindleBook }
        guard skeletons.count <= 20_000 else { throw KindleFailure.publicationResourceLimit }
        var ends: [Int] = []
        try file.readTextRecords { range, _ in ends.append(range.upperBound) }
        recordEnds = ends
        let flows = try Self.readFlows(records, file: file, textEnd: ends.last ?? 0)
        self.flows = flows
        let (sections, fragments) = try Self.makeSections(skeletons: skeletons, fragmentRows: fragmentRows, text: flows[0])
        self.sections = sections
        self.fragments = fragments
        var outline: [OutlineItem] = []
        if let navigation = records.navigation {
            do {
                let index = try KindleIndex(at: navigation, in: file)
                outline = Self.makeOutline(index, fragments: fragments)
            } catch KindleFailure.damagedKindleBook {
                // A broken optional outline does not make readable chapters unavailable.
            }
        }
        self.outline = outline
    }

    /**
     * @brief 读取并拼接指定索引的 KF8 章节字节内容。
     *
     * @param index 目标章节在 `sections` 中的零基索引。
     * @return 包含重组字节流与源切片映射的 `Chapter` 实例。
     * @throws KindleFailure 当索引越界、文本记录读取失败或章节大小超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func chapter(at index: Int) throws -> Chapter {
        guard sections.indices.contains(index) else { throw KindleFailure.damagedKindleBook }
        let section = sections[index]
        let source = try data(in: section.source)
        var result = Data()
        result.reserveCapacity(section.byteCount)
        for segment in section.segments {
            let start = segment.source.lowerBound - section.source.lowerBound
            result.append(source[start..<(start + segment.source.count)])
        }
        return Chapter(bytes: result, encoding: file.encoding, spineID: spineID(of: section),
                       skeletonStart: section.source.lowerBound, segments: section.segments)
    }

    /**
     * @brief 为指定章节生成稳定的 KF8 书脊标识符（格式 `"kf8:1:<headerRecord>:<section.id>"`）。
     *
     * @param section 目标章节元数据。
     * @return 唯一书脊标识符字符串。
     */
    public func spineID(of section: Section) -> String { "kf8:1:\(headerRecord):\(section.id)" }

    /**
     * @brief 将 `kindle:pos:fid:<base32>:off:<base32>` 形式的内部链接解析为重组章节位置。
     *
     * @param link KF8 内部位置链接字符串。
     * @return 解析成功的 `Location`；格式不匹配或目标片段不存在时返回 `nil`。
     */
    public func location(for link: String) -> Location? {
        let components = link.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 6, components[0] == "kindle", components[1] == "pos",
              components[2] == "fid", components[4] == "off", let id = Self.base32(components[3]),
              let offset = Self.base32(components[5]) else { return nil }
        return Self.location(fragment: id, offset: offset, in: fragments)
    }

    /**
     * @brief 将重组章节位置直接映射为对应的原始 KF8 源位置点（无需读取章节字节内容）。
     *
     * @param location 重组章节中的字节位置。
     * @return 对应的 `KF8SourcePoint`；章节或字节偏移越界时返回 `nil`。
     */
    public func source(at location: Location) -> KF8SourcePoint? {
        guard sections.indices.contains(location.section) else { return nil }
        let section = sections[location.section]
        guard (0...section.byteCount).contains(location.byte),
              let segment = section.segments.first(where: { location.byte < $0.reconstructedEnd }) ?? section.segments.last else {
            return nil
        }
        return segment.sourcePoint(at: location.byte, skeletonStart: section.source.lowerBound)
    }

    /**
     * @brief 按 `kindle:embed:<base32>` 或 `kindle:flow:<base32>` 引用读取关联资源字节数据。
     *
     * @param reference Kindle 资源引用字符串。
     * @param limit 允许读取的最大字节数，默认为 48 MiB。
     * @return 读取到的原始资源数据；引用格式不受支持或流索引不存在时返回 `nil`。
     * @throws KindleFailure 当底层记录或流读取失败或超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    public func resource(for reference: String, limit: Int = 48 * 1024 * 1024) throws -> Data? {
        switch ResourceAddress(reference) {
        case .embed(let index):
            return try file.resource(at: index - 1, limit: limit)
        case .flow(let index) where flows.indices.contains(index):
            return try data(in: flows[index], limit: limit)
        default:
            return nil
        }
    }

    /**
     * @brief 将样式表或字体引用 URL 规范化为去掉查询/片段后的 `EBookReference`。
     *
     * @param href 原始 `kindle:embed:...` 或 `kindle:flow:...` 链接。
     * @return 规范化后的资源引用；非有效 Kindle 资源链接时返回 `nil`。
     */
    public static func styleResource(_ href: String) -> EBookReference? {
        switch ResourceAddress(href) {
        case .embed(let index): return EBookReference(path: "kindle:embed:" + String(index, radix: 32))
        case .flow(let index): return EBookReference(path: "kindle:flow:" + String(index, radix: 32))
        case nil: return nil
        }
    }

    /**
     * @brief 读取指定引用对应的样式表资源并按电子书字符编码解码为文本。
     *
     * @param reference Kindle 样式表资源引用（通常为 `kindle:flow:...`）。
     * @param limit 允许读取的最大字节数。
     * @return 解码后的 CSS 文本；资源不存在时返回 `nil`。
     * @throws KindleFailure 当读取失败或超出大小上限时抛出错误。
     */
    public func stylesheet(for reference: String, limit: Int) throws -> String? {
        try resource(for: reference, limit: limit).map { file.encoding.decode($0) }
    }

    /**
     * @brief 读取并解混淆/解压嵌入在 `kindle:embed:...` 记录中的 KF8 字体数据。
     *
     * @param reference 嵌入字体资源引用。
     * @param limit 解码后字体允许的最大字节数。
     * @return 解码后的字体原始字节（如 TTF/OTF/WOFF）；非嵌入字体记录时返回 `nil`。
     * @throws KindleFailure 当字体记录损坏、解压失败或超出大小上限时抛出错误。
     */
    public func fontData(for reference: String, limit: Int) throws -> Data? {
        guard case .embed(let index) = ResourceAddress(reference) else { return nil }
        let maximum = min(max(0, limit), Self.resourceLimit)
        let record = try file.resource(at: index - 1, limit: maximum + 65_536)
        return try Self.decodedFont(record, limit: maximum)
    }

    /**
     * @brief 解析并解码 Kindle `FONT` 封装记录（支持 XOR 去混淆与 zlib 解压）。
     *
     * @param record 原始资源记录字节数据。
     * @param limit 解码后字体允许的最大字节数。
     * @return 解码后的字体字节数据；若记录不以 `"FONT"` 开头则返回 `nil`。
     * @throws KindleFailure 当 `FONT` 头部字段非法、zlib 解压失败或解压尺寸不符/超限时抛出错误。
     */
    public static func decodedFont(_ record: Data, limit: Int) throws -> Data? {
        guard record.kindleMatches("FONT", at: 0) else { return nil }
        guard record.count >= 24 else { throw KindleFailure.damagedKindleBook }
        let size = record.kindleUInt32(at: 4)
        let flags = record.kindleUInt32(at: 8)
        let start = record.kindleUInt32(at: 12)
        guard flags & ~3 == 0, (24..<record.count).contains(start), size > 0 else { throw KindleFailure.damagedKindleBook }
        guard size <= min(limit, Self.resourceLimit) else { throw KindleFailure.publicationResourceLimit }

        var payload = record.subdata(in: start..<record.count)
        if flags & 2 != 0 {
            let length = record.kindleUInt32(at: 16)
            let keyStart = record.kindleUInt32(at: 20)
            guard (24..<start).contains(keyStart), (1...(start - keyStart)).contains(length) else {
                throw KindleFailure.damagedKindleBook
            }
            let prefixLength = length == 16 ? 1024 : 1040
            for index in 0..<min(prefixLength, payload.count) { payload[index] ^= record[keyStart + index % length] }
        }
        if flags & 1 != 0 {
            guard let font = try BookDeflate.inflate(payload, size: size, zlibHeader: true) else {
                throw KindleFailure.damagedKindleBook
            }
            return font
        }
        guard payload.count == size else { throw KindleFailure.damagedKindleBook }
        return payload
    }

    /**
     * @brief 解析后的 KF8 内部资源地址。
     */
    private enum ResourceAddress {
        /// @brief 指向资源区的嵌入资源（1 基编号）。
        case embed(Int)
        /// @brief 指向 `FDST` 流表中的数据流（0 基编号）。
        case flow(Int)

        /**
         * @brief 从 `kindle:embed:<base32>` 或 `kindle:flow:<base32>` 引用字符串解析地址。
         *
         * @param reference 原始引用字符串（允许附带 `?` 查询串或 `#` 片段标识）。
         */
        init?(_ reference: String) {
            let address = reference.prefix(while: { $0 != "?" && $0 != "#" })
                .split(separator: ":", omittingEmptySubsequences: false)
            guard address.count == 3, address[0] == "kindle", let index = KF8Publication.base32(address[2]) else { return nil }
            switch address[1] {
            case "embed" where index > 0: self = .embed(index)
            case "flow": self = .flow(index)
            default: return nil
            }
        }
    }

    /**
     * @brief 按解压后原始流中的字节范围按需读取并拼接跨记录字节切片。
     *
     * @param range 原始解压文本流中的目标半开字节范围。
     * @param limit 允许读取的最大字节数，默认为 48 MiB。
     * @return 精确对应 `range` 的字节数据。
     * @throws KindleFailure 当范围越界、记录长度与索引不一致或超过大小上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private func data(in range: Range<Int>, limit: Int = 48 * 1024 * 1024) throws -> Data {
        guard range.count <= min(limit, Self.resourceLimit) else { throw KindleFailure.publicationResourceLimit }
        guard !range.isEmpty else { return Data() }
        guard let textEnd = recordEnds.last, range.lowerBound >= 0, range.upperBound <= textEnd else {
            throw KindleFailure.damagedKindleBook
        }
        var lower = 0
        var upper = recordEnds.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if recordEnds[middle] <= range.lowerBound { lower = middle + 1 } else { upper = middle }
        }
        return try file.withTextRecordReader { read in
            var data = Data()
            data.reserveCapacity(range.count)
            for index in lower..<recordEnds.count {
                let start = index > 0 ? recordEnds[index - 1] : 0
                let end = recordEnds[index]
                let record = try read(index)
                guard record.count == end - start else { throw KindleFailure.damagedKindleBook }
                let slice = max(range.lowerBound, start)..<min(range.upperBound, end)
                data.append(record[(slice.lowerBound - start)..<(slice.upperBound - start)])
                if end >= range.upperBound { break }
            }
            return data
        }
    }

    /**
     * @brief 读取并验证 KF8 `FDST` 流表，返回各数据流在解压文本流中的字节范围。
     *
     * @param records KF8 文件头记录位置信息。
     * @param file 底层 Kindle 文件读取器。
     * @param textEnd 解压后全部文本记录的累计总字节长度。
     * @return 按流索引顺序排列的连续非重叠字节范围列表。
     * @throws KindleFailure 当 `FDST` 记录缺失、魔数/数量/区间非法或流数量超限时抛出错误。
     */
    private static func readFlows(_ records: KindleFile.KF8Records, file: KindleFile,
                                  textEnd: Int) throws -> [Range<Int>] {
        // KindleGen uses an out-of-range FDST pointer on some single-flow books.
        guard records.flowCount > 1 else { return [0..<textEnd] }
        guard let position = records.flowTable else { throw KindleFailure.damagedKindleBook }
        let bytes = try file.record(at: position)
        guard bytes.count >= 12, bytes.kindleMatches("FDST", at: 0) else { throw KindleFailure.damagedKindleBook }
        let start = bytes.kindleUInt32(at: 4)
        let count = bytes.kindleUInt32(at: 8)
        guard count <= 20_000 else { throw KindleFailure.publicationResourceLimit }
        guard (12...bytes.count).contains(start), count == records.flowCount, count <= (bytes.count - start) / 8 else {
            throw KindleFailure.damagedKindleBook
        }
        var end = 0
        var flows: [Range<Int>] = []
        for index in 0..<count {
            let offset = start + index * 8
            let lower = bytes.kindleUInt32(at: offset)
            let upper = bytes.kindleUInt32(at: offset + 4)
            guard lower == end, lower <= upper, upper <= textEnd else { throw KindleFailure.damagedKindleBook }
            flows.append(lower..<upper)
            end = upper
        }
        return flows
    }

    /**
     * @brief 根据 `SKEL` 骨架条目与 `FRAG` 片段条目构建全部章节拼接计划与片段反查表。
     *
     * @param skeletons `SKEL` 索引解码条目列表。
     * @param fragmentRows `FRAG` 索引解码条目列表。
     * @param text 主正文流（流 0）的合法字节范围。
     * @return 由章节列表与片段定位查找表组成的二元组。
     * @throws KindleFailure 当骨架或片段偏移重叠、越界、片段 ID 重复或章节超限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private static func makeSections(skeletons: [KindleIndex.Entry], fragmentRows: [KindleIndex.Entry],
                                     text: Range<Int>) throws -> ([Section], [Int: FragmentLocation]) {
        var sections: [Section] = []
        var locations: [Int: FragmentLocation] = [:]
        var firstFragment = 0
        var previousEnd = text.lowerBound
        for (section, row) in skeletons.enumerated() {
            try Task.checkCancellation()
            guard let count = row.value(1), count <= fragmentRows.count - firstFragment,
                  let extent = row.tags[6], extent.count >= 2 else { throw KindleFailure.damagedKindleBook }
            let start = extent[0]
            let skeletonEnd = start + extent[1]
            guard start >= previousEnd, start < skeletonEnd, skeletonEnd <= text.upperBound else {
                throw KindleFailure.damagedKindleBook
            }
            let nextFragment = firstFragment + count
            var fragments: [Fragment] = []
            var rawEnd = skeletonEnd
            for row in fragmentRows[firstFragment..<nextFragment] {
                guard let insertion = decimal(row.name), insertion >= start, row.value(3) == section,
                      let id = row.value(4), let extent = row.tags[6], extent.count >= 2 else {
                    throw KindleFailure.damagedKindleBook
                }
                let lower = skeletonEnd + extent[0]
                let upper = lower + extent[1]
                guard lower >= rawEnd, upper <= text.upperBound else { throw KindleFailure.damagedKindleBook }
                fragments.append(Fragment(id: id, insertAt: insertion - start, source: lower..<upper))
                rawEnd = upper
            }
            guard rawEnd - start <= Self.resourceLimit else { throw KindleFailure.publicationResourceLimit }
            let (segments, length) = try splice(skeleton: start..<skeletonEnd, fragments: fragments)
            sections.append(Section(id: row.name, isLinear: count > 0, byteCount: length,
                                    source: start..<rawEnd, segments: segments))
            let byFragment = Dictionary(grouping: segments.compactMap { segment in
                segment.fragment.map { ($0.id, segment) }
            }, by: { $0.0 })
            for fragment in fragments {
                guard locations[fragment.id] == nil else { throw KindleFailure.damagedKindleBook }
                locations[fragment.id] = FragmentLocation(section: section, segments: byFragment[fragment.id]?.map(\.1) ?? [])
            }
            firstFragment = nextFragment
            previousEnd = rawEnd
        }
        guard firstFragment == fragmentRows.count else { throw KindleFailure.damagedKindleBook }
        return (sections, locations)
    }

    /**
     * @brief 将各内容片段按声明的插入偏移依次切入骨架范围，生成最终顺序切片表并计算重组起始偏移。
     *
     * @param skeleton 当前章节骨架在原始正文流中的字节范围。
     * @param fragments 归属于当前章节的内容片段列表。
     * @return 由有序重组切片数组与重组后总字节长度组成的二元组。
     * @throws KindleFailure 当插入偏移越界或重复靠前插入导致工作量超出安全上限时抛出错误。
     * @throws CancellationError 当任务被取消时抛出取消错误。
     */
    private static func splice(skeleton: Range<Int>, fragments: [Fragment]) throws -> ([Segment], Int) {
        var pieces = [Segment(source: skeleton, fragment: nil)]
        var length = skeleton.count
        var insertionIndex = 0
        var currentOffset = 0
        var spliceWork = 0
        for fragment in fragments {
            try Task.checkCancellation()
            let offset = fragment.insertAt
            guard (0...length).contains(offset) else { throw KindleFailure.damagedKindleBook }
            if fragment.source.isEmpty { continue }
            if offset < currentOffset {
                insertionIndex = 0
                currentOffset = 0
            }
            while insertionIndex < pieces.count, currentOffset + pieces[insertionIndex].source.count <= offset {
                currentOffset += pieces[insertionIndex].source.count
                insertionIndex += 1
                spliceWork += 1
            }
            // Normally only the remaining skeleton moves. Bound repeated edits near the start.
            spliceWork += pieces.count - insertionIndex
            guard spliceWork <= 4_000_000 else { throw KindleFailure.publicationResourceLimit }
            let inserted = Segment(source: fragment.source, fragment: fragment)
            if offset > currentOffset {
                let piece = pieces[insertionIndex]
                let split = piece.source.lowerBound + offset - currentOffset
                pieces[insertionIndex] = Segment(source: piece.source.lowerBound..<split, fragment: piece.fragment)
                let tail = Segment(source: split..<piece.source.upperBound, fragment: piece.fragment)
                pieces.insert(contentsOf: [inserted, tail], at: insertionIndex + 1)
                insertionIndex += 2
            } else {
                pieces.insert(inserted, at: insertionIndex)
                insertionIndex += 1
            }
            currentOffset = offset + fragment.source.count
            length += fragment.source.count
        }
        var start = 0
        for index in pieces.indices {
            pieces[index].reconstructedStart = start
            start += pieces[index].source.count
        }
        return (pieces, length)
    }

    /**
     * @brief 从 KF8 `NCX` 索引表构建目录大纲条目列表。
     *
     * @param index 已解析的 `NCX` `KindleIndex` 对象。
     * @param fragments 片段 ID 到重组章节位置的查找表。
     * @return 有效的目录大纲条目数组。
     */
    private static func makeOutline(_ index: KindleIndex,
                                    fragments: [Int: FragmentLocation]) -> [OutlineItem] {
        index.entries.enumerated().compactMap { offset, row in
            guard let key = row.value(3), let title = index.strings[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            let parent = row.value(21).flatMap { $0 < offset ? $0 : nil }
            let destination = row.tags[6].flatMap { values in
                values.count >= 2 ? location(fragment: values[0], offset: values[1], in: fragments) : nil
            }
            return OutlineItem(id: offset, parent: parent, title: title, location: destination)
        }
    }

    /**
     * @brief 根据片段编号和片段内偏移计算重组章节中的最终字节位置。
     *
     * @param id 目标片段编号（`fid`）。
     * @param offset 目标位置相对于该片段原始起点的字节偏移（`off`）。
     * @param fragments 片段定位查找表。
     * @return 对应的 `Location`；片段不存在或偏移不在任何切片范围内时返回 `nil`。
     */
    private static func location(fragment id: Int, offset: Int, in fragments: [Int: FragmentLocation]) -> Location? {
        guard let fragment = fragments[id], let first = fragment.segments.first?.fragment else { return nil }
        let original = first.source.lowerBound + offset
        guard let span = fragment.segments.first(where: { $0.source.contains(original) }) else { return nil }
        return Location(section: fragment.section, byte: span.reconstructedStart + original - span.source.lowerBound)
    }

    /**
     * @brief 严格解析非空纯 ASCII 十进制非负整数字符串。
     *
     * @param value 待解析字符串。
     * @return 对应的整数值；包含非数字字符或为空时返回 `nil`。
     */
    private static func decimal(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    /**
     * @brief 严格解析 Kindle 使用的 Base32 编号字符串（`0-9`、`A-V`/`a-v`，结果不超过 `UInt32.max`）。
     *
     * @param value 待解析子字符串（长度不超过 10 字节）。
     * @return 对应的非负整数值；格式非法或溢出 32 位无符号范围时返回 `nil`。
     */
    private static func base32(_ value: Substring) -> Int? {
        guard !value.isEmpty, value.utf8.count <= 10 else { return nil }
        var result = 0
        for byte in value.utf8 {
            let digit: Int
            switch byte {
            case 48...57: digit = Int(byte - 48)
            case 65...86: digit = Int(byte - 65) + 10
            case 97...118: digit = Int(byte - 97) + 10
            default: return nil
            }
            result = result * 32 + digit
        }
        return result <= Int(UInt32.max) ? result : nil
    }
}
