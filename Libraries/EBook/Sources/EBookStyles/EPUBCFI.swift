/**
 * @file EPUBCFI.swift
 * @brief 实现 EPUB Canonical Fragment Identifier（CFI）点/区间选择器的解析、序列化与源码文本断言回退定位。
 */

import PublicationCore
import Foundation
import os

/**
 * @brief 用于 EPUB 阅读定位的单点及同文档文本区间 CFI 选择器。
 *
 * 遵循 EPUB Canonical Fragment Identifiers 1.1 规范
 * （https://idpf.org/epub/linking/cfi/epub-cfi-20170105.html），
 * 支持包级路径步骤、文档内端点、字符偏移、侧向亲和参数（`;s=b`/`;s=a`）与前后文文本断言。
 */
public struct EPUBCFI: Equatable, Sendable {
    /**
     * @brief CFI 路径中的单个结构导航步进（如 `/6` 或 `/4[chapter1]`）。
     */
    public struct Step: Equatable, Sendable {
        /**
         * @brief 创建一个 CFI 路径步进。
         *
         * @param index 步进序号（偶数表示子元素节点，奇数表示字符数据块）。
         * @param id 可选的元素 XML `id` 断言，默认为 `nil`。
         */
        public init(index: Int, id: String? = nil) {
            self.index = index
            self.id = id
        }

        /// @brief 规范定义的节点序号（偶数为元素，奇数为文本数据块）。
        public let index: Int
        /// @brief 可选的元素 `id` 校验断言。
        public var id: String? = nil
    }

    /**
     * @brief 附着在文本字符偏移后的前后文校验断言（`[preceding,following]`）。
     */
    public struct TextAssertion: Equatable, Sendable {
        /**
         * @brief 创建一个文本上下文断言。
         *
         * @param preceding 目标位置之前的期望文本片段。
         * @param following 目标位置之后的可选期望文本片段。
         */
        public init(preceding: String, following: String?) {
            self.preceding = preceding
            self.following = following
        }

        /// @brief 位置之前的参考文本。
        public let preceding: String
        /// @brief 位置之后的可选参考文本。
        public let following: String?
    }

    /**
     * @brief 文档内部的单个 CFI 定位端点，包含节点步骤、可选字符偏移、亲和方向及文本断言。
     */
    public struct Endpoint: Equatable, Sendable {
        /// @brief 从文档根元素出发的 CFI 路径步骤序列。
        public let steps: [Step]
        /// @brief 指向奇数文本节点时的可选 UTF-16 字符偏移。
        public let offset: Int?
        /// @brief 可选的边界侧向亲和参数（`s=b` 或 `s=a`）。
        public let affinity: TextAffinity?
        /// @brief 可选的前后文文本校验断言。
        public let textAssertion: TextAssertion?

        /**
         * @brief 创建一个文档内部 CFI 端点。
         *
         * @param steps 文档内节点路径步骤序列。
         * @param offset 可选的文本字符偏移，默认为 `nil`。
         * @param affinity 可选的侧向亲和方向，默认为 `nil`。
         * @param textAssertion 可选的文本上下文断言，默认为 `nil`。
         */
        public init(steps: [Step], offset: Int? = nil, affinity: TextAffinity? = nil, textAssertion: TextAssertion? = nil) {
            self.steps = steps
            self.offset = offset
            self.affinity = affinity
            self.textAssertion = textAssertion
        }
    }

    /// @brief 包文档（OPF）中指向目标书脊条目的 CFI 步进序列（`!` 之前部分）。
    public let package: [Step]
    /// @brief 文档内的起始端点（或单点 CFI 的唯一端点）。
    public let start: Endpoint
    /// @brief 区间 CFI 的结束端点；单点 CFI 时为 `nil`。
    public let end: Endpoint?

    /**
     * @brief 使用包级路径和文档端点创建 `EPUBCFI` 实例。
     *
     * @param package 包文档中的书脊定位步进序列。
     * @param start 起始（或单点）端点。
     * @param end 可选的结束端点，默认为 `nil`。
     */
    public init(package: [Step], start: Endpoint, end: Endpoint? = nil) {
        self.package = package
        self.start = start
        self.end = end
    }

    /**
     * @brief 检查当前 CFI 的包级路径是否与给定书脊项的包级步骤匹配。
     *
     * 要求步骤数量与序号完全一致；当已保存步骤带有 `id` 断言时，也要求与实际步骤的 `id` 一致。
     *
     * @param steps 待比对的书脊包级步骤序列。
     * @return 匹配返回 `true`，否则返回 `false`。
     */
    public func matchesPackage(_ steps: [Step]) -> Bool {
        package.count == steps.count && zip(package, steps).allSatisfy { saved, actual in
            saved.index == actual.index && (saved.id == nil || saved.id == actual.id)
        }
    }

    /**
     * @brief 从 `epubcfi(...)` 选择器字符串解析单点或同文档区间 CFI。
     *
     * 限制总长度不超过 8192 字节并校验感叹号解引用、逗号区间语法与路径深度限制。
     *
     * @param selector 完整的 `epubcfi(...)` 字符串。
     */
    public init?(_ selector: String) {
        guard selector.utf8.count <= 8192, selector.hasPrefix("epubcfi("), selector.hasSuffix(")") else { return nil }
        var scanner = Scanner(bytes: Array(selector.dropFirst(8).dropLast().utf8))
        guard let package = scanner.path(), !package.steps.isEmpty, package.offset == nil,
              scanner.consume("!"), let common = scanner.path() else { return nil }
        self.package = package.steps
        if scanner.atEnd {
            guard !common.steps.isEmpty else { return nil }
            start = common
            end = nil
            return
        }
        guard common.offset == nil, common.affinity == nil, scanner.consume(","), let lower = scanner.path(),
              scanner.consume(","), let upper = scanner.path(), scanner.atEnd else { return nil }
        guard let start = Self.join(common, lower), let end = Self.join(common, upper) else { return nil }
        self.start = start
        self.end = end
    }

    /**
     * @brief 将当前 CFI 序列化为符合规范的 `epubcfi(...)` 选择器字符串。
     *
     * 对于区间 CFI，自动提取公共父前缀并保留起止双方的终端步进，以兼容旧版阅读器对两端偏移的解码。
     */
    public var selector: String {
        let root = Self.serialize(package)
        guard let end else { return "epubcfi(\(root)!\(Self.serialize(start)))" }
        var shared = 0
        // Keep the terminal step on both sides so older readers can decode both offsets.
        while shared + 1 < min(start.steps.count, end.steps.count), start.steps[shared] == end.steps[shared] {
            shared += 1
        }
        let common = Self.serialize(Array(start.steps.prefix(shared)))
        let lower = Endpoint(steps: Array(start.steps.dropFirst(shared)), offset: start.offset, affinity: start.affinity,
                             textAssertion: start.textAssertion)
        let upper = Endpoint(steps: Array(end.steps.dropFirst(shared)), offset: end.offset, affinity: end.affinity,
                             textAssertion: end.textAssertion)
        return "epubcfi(\(root)!\(common),\(Self.serialize(lower)),\(Self.serialize(upper)))"
    }

    /**
     * @brief 将区间 CFI 的公共前缀端点与局部尾部端点拼接为完整端点，并校验深度及奇数文本步进约束。
     *
     * @param prefix 公共前缀端点。
     * @param tail 起始或结束局部端点。
     * @return 拼接后的完整 `Endpoint`；违反规范约束时返回 `nil`。
     */
    private static func join(_ prefix: Endpoint, _ tail: Endpoint) -> Endpoint? {
        let steps = prefix.steps + tail.steps
        guard !steps.isEmpty, steps.count <= Scanner.depthLimit,
              tail.offset == nil || steps.last?.index.isMultiple(of: 2) == false else { return nil }
        return Endpoint(steps: steps, offset: tail.offset, affinity: tail.affinity, textAssertion: tail.textAssertion)
    }

    /**
     * @brief 将路径步进序列序列化为 `/index[id]...` 形式的字符串。
     *
     * @param steps 待序列化的步进数组。
     * @return 序列化后的 CFI 路径片段。
     */
    private static func serialize(_ steps: [Step]) -> String {
        steps.map { step in
            let assertion = step.id.map { "[\(escape($0))]" } ?? ""
            return "/\(step.index)\(assertion)"
        }.joined()
    }

    /**
     * @brief 将完整文档端点序列化为包含路径、可选字符偏移、文本断言及侧向参数的 CFI 片段。
     *
     * @param endpoint 待序列化的文档端点。
     * @return 序列化后的端点字符串。
     */
    private static func serialize(_ endpoint: Endpoint) -> String {
        let offset = endpoint.offset.map { ":\($0)" } ?? ""
        let side = endpoint.affinity.map { $0 == .before ? ";s=b" : ";s=a" } ?? ""
        if let last = endpoint.steps.last, let id = last.id, !side.isEmpty, endpoint.offset == nil {
            let prefix = serialize(Array(endpoint.steps.dropLast()))
            return "\(prefix)/\(last.index)[\(escape(id))\(side)]"
        }
        let assertion = endpoint.textAssertion.map { escape($0.preceding) + ($0.following.map { "," + escape($0) } ?? "") } ?? ""
        let brackets = assertion.isEmpty && side.isEmpty ? "" : "[\(assertion)\(side)]"
        return serialize(endpoint.steps) + offset + brackets
    }

    /**
     * @brief 对 CFI 断言中的保留标点（`^[](),;=`）前置脱字符 `^` 进行转义。
     *
     * @param value 原始断言字符串。
     * @return 转义后的安全断言字符串。
     */
    private static func escape(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            if "^[](),;=".unicodeScalars.contains(scalar) { result.append("^") }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /**
     * @brief 按文档顺序提取的原始 XML 字符数据视图，不含排版插入的块级换行或替代文本。
     *
     * 用于校验 CFI 文本断言，并在文档结构轻微变化导致原 DOM 路径失效时通过唯一前后文匹配重新定位。
     */
    public struct SourceText: Sendable {
        /**
         * @brief 线程安全的惰性 `SourceText` 加载器，使用非公平锁缓存首次解析结果。
         */
        public final class Loader: Sendable {
            /// @brief 受锁保护的可选缓存结果。
            private let cached = OSAllocatedUnfairLock(initialState: Optional<SourceText>.none)
            /// @brief 按需构建 `SourceText` 的同步读取闭包。
            private let read: @Sendable () throws -> SourceText

            /**
             * @brief 使用指定的同步加载闭包创建惰性源码文本加载器。
             *
             * @param read 首次请求时执行解析的闭包。
             */
            public init(read: @escaping @Sendable () throws -> SourceText) { self.read = read }

            /**
             * @brief 获取已缓存的 `SourceText`；若尚未加载则同步执行构建并缓存结果。
             *
             * @return 章节的原始 XML 字符数据视图。
             * @throws 透传底层 `read` 闭包抛出的解析或取消错误。
             */
            public func source() throws -> SourceText {
                try cached.withLock { source in
                    if let source { return source }
                    let loaded = try read()
                    source = loaded
                    return loaded
                }
            }
        }

        /**
         * @brief 记录单个非空 XML 文本节点在合并原始字符流中的 UTF-16 区间。
         */
        private struct Chunk: Sendable {
            /// @brief 该文本节点对应的 CFI 路径。
            let path: [Int]
            /// @brief 在未折叠原始字符流中的 UTF-16 范围。
            let raw: Range<Int>
        }

        /**
         * @brief 维护空白折叠后字符串与原始连续空白区间之间映射关系的辅助结构。
         */
        private struct Collapsed: Sendable {
            /**
             * @brief 记录一段长度大于 1 的原始空白在折叠前后对应的位置。
             */
            struct Space: Sendable {
                /// @brief 原始字符串中该连续空白的 UTF-16 范围。
                let raw: Range<Int>
                /// @brief 折叠后字符串中对应单个空格的 UTF-16 索引。
                let index: Int
            }

            /// @brief 连续 ASCII 空白折叠为单个空格后的字符串。
            let string: String
            /// @brief 所有长度大于 1 的折叠空白区间（按位置升序排列）。
            let spaces: [Space]

            /**
             * @brief 将原始字符串中的连续空格、制表、回车和换行折叠为单个空格并记录区间映射。
             *
             * @param value 待折叠的原始字符串。
             * @throws `CancellationError` 当处理长文本期间任务被取消时抛出。
             */
            init(_ value: String) throws {
                var units: [UInt16] = []
                var runs: [Space] = []
                var firstSpace: Int?
                var length = 0
                for (index, unit) in value.utf16.enumerated() {
                    if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                    length += 1
                    switch unit {
                    case 9, 10, 13, 32:
                        if firstSpace == nil {
                            firstSpace = index
                            units.append(32)
                        }
                    default:
                        if let start = firstSpace, index - start > 1 {
                            runs.append(.init(raw: start..<index, index: units.count - 1))
                        }
                        firstSpace = nil
                        units.append(unit)
                    }
                }
                if let start = firstSpace, length - start > 1 {
                    runs.append(.init(raw: start..<length, index: units.count - 1))
                }
                string = String(decoding: units, as: UTF16.self)
                spaces = runs
            }

            /**
             * @brief 将原始字符流中的偏移转换为折叠字符串中的前缀结束位置与后缀起始位置。
             *
             * 当点位于一段被折叠的空白区间内部时，前后两侧均包含该折叠空格。
             *
             * @param raw 原始字符流中的 UTF-16 偏移。
             * @return `(prefixEnd, suffixStart)` 偏移元组。
             */
            func bounds(at raw: Int) -> (prefixEnd: Int, suffixStart: Int) {
                let index = SourceText.firstIndex(spaces.count) { spaces[$0].raw.lowerBound >= raw }
                guard index > 0 else { return (raw, raw) }
                let run = spaces[index - 1]
                if raw < run.raw.upperBound { return (run.index + 1, run.index) }
                let offset = run.index + 1 + raw - run.raw.upperBound
                return (offset, offset)
            }

            /**
             * @brief 将折叠字符串中的字符索引反映射回原始字符流中的 UTF-16 偏移。
             *
             * @param index 折叠字符串中的 UTF-16 索引。
             * @param sharedSpace 指示前后断言是否共享了同一个折叠空格。
             * @param affinity 当处于共享空白区间内部时用于选取偏前或偏后边界的亲和方向。
             * @return 对应的原始 UTF-16 偏移；共享空格无对应多字符空白区间时返回 `nil`。
             */
            func rawOffset(at index: Int, sharedSpace: Bool, affinity: TextAffinity) -> Int? {
                let next = SourceText.firstIndex(spaces.count) { spaces[$0].index >= index }
                if sharedSpace {
                    guard next < spaces.count, spaces[next].index == index else { return nil }
                    let run = spaces[next].raw
                    return affinity == .before ? run.upperBound - 1 : run.lowerBound + 1
                }
                guard next > 0 else { return index }
                let run = spaces[next - 1]
                return run.raw.upperBound + index - run.index - 1
            }
        }

        /// @brief 按文档顺序排列的所有非空 XML 文本块列表。
        private let chunks: [Chunk]
        /// @brief 空文本位置路径到原始流偏移的映射表，用于解析指向相邻元素间空文本槽位的点。
        private let emptyChunks: [[Int]: Int]
        /// @brief 合并全部 XML 文本后的空白折叠视图。
        private let text: Collapsed

        /**
         * @brief 遍历 XML 标记树，按 CFI 奇偶步进规则收集所有文本块与空文本槽位并构建折叠视图。
         *
         * @param root 章节 XML 标记树的根节点。
         * @throws `CancellationError` 当遍历或折叠期间任务被取消时抛出。
         */
        public init(_ root: EBookMarkup.Node) throws {
            var chunks: [Chunk] = []
            var emptyChunks: [[Int]: Int] = [:]
            var pieces: [String] = []
            var offset = 0
            func walk(_ node: EBookMarkup.Node, path: [Int]) throws {
                try Task.checkCancellation()
                var step = 1
                var chunkStart = offset
                for content in node.content {
                    switch content {
                    case .element(let child):
                        if chunkStart == offset { emptyChunks[path + [step]] = offset }
                        try walk(child, path: path + [step + 1])
                        step += 2
                        chunkStart = offset
                    case .text(let value) where !value.isEmpty:
                        let end = offset + value.utf16.count
                        chunks.append(.init(path: path + [step], raw: offset..<end))
                        pieces.append(value)
                        offset = end
                    case .text:
                        break
                    }
                }
                if chunkStart == offset { emptyChunks[path + [step]] = offset }
            }
            try walk(root, path: [])
            self.chunks = chunks
            self.emptyChunks = emptyChunks
            text = try Collapsed(pieces.joined())
        }

        /**
         * @brief 利用文本上下文断言校验候选定位点，或在原路径失配时在全文中执行唯一匹配回退定位。
         *
         * 优先在给定的 `point` 处校验折叠后的前后文是否吻合；若不吻合，则在折叠全文中搜索 `preceding + following`
         *（自动处理两者共享同一折叠空格的情况），仅当全章存在唯一匹配时返回转换后的逻辑偏移。
         *
         * @param assertion CFI 携带的前后文文本断言。
         * @param point 由路径步骤直接解析得到的候选 `EBookPoint`；路径已失效时可为 `nil`。
         * @param affinity 边界归属亲和方向。
         * @param logicalOffset 将 DOM `EBookPoint` 映射为章节逻辑 UTF-16 偏移的转换闭包。
         * @return 解析确认后的章节逻辑 UTF-16 偏移；断言不匹配或存在多处歧义匹配时返回 `nil`。
         */
        public func resolve(_ assertion: TextAssertion, at point: EBookPoint?, affinity: TextAffinity,
                     logicalOffset: (EBookPoint) -> Int?) -> Int? {
            guard let before = try? Collapsed(assertion.preceding).string,
                  let after = try? Collapsed(assertion.following ?? "").string else { return nil }
            let source = text.string as NSString
            if let point, let slot = rawOffset(of: point) {
                let bounds = text.bounds(at: slot.offset)
                if Self.matches(before, in: source, at: bounds.prefixEnd - before.utf16.count),
                   Self.matches(after, in: source, at: bounds.suffixStart) {
                    if slot.isEmpty { return translated(slot.offset, affinity: affinity, logicalOffset: logicalOffset) }
                    return logicalOffset(point)
                }
            }
            // The two assertions can share a collapsed space when the stored point was inside a whitespace run.
            let sharedSpace = before.utf16.last == 32 && after.utf16.first == 32
            let split = before.utf16.count - (sharedSpace ? 1 : 0)
            let needle = before + (sharedSpace ? (after as NSString).substring(from: 1) : after)
            guard !needle.isEmpty else { return nil }
            var start = 0
            var result: Int?
            while start < source.length {
                guard !Task.isCancelled else { return nil }
                let match = source.range(of: needle, options: .literal, range: NSRange(start..<source.length))
                guard match.location != NSNotFound else { break }
                if let raw = text.rawOffset(at: match.location + split, sharedSpace: sharedSpace, affinity: affinity) {
                    guard result == nil else { return nil }
                    result = raw
                }
                start = match.location + 1
            }
            return result.flatMap { translated($0, affinity: affinity, logicalOffset: logicalOffset) }
        }

        /**
         * @brief 检查折叠源字符串在指定 UTF-16 起始位置处是否按字面完全匹配目标子串。
         *
         * @param value 待匹配的子串（空串始终视为匹配）。
         * @param source 折叠后的整章 `NSString`。
         * @param start 期望匹配的起始 UTF-16 位置。
         * @return 越界返回 `false`，字面一致返回 `true`。
         */
        private static func matches(_ value: String, in source: NSString, at start: Int) -> Bool {
            let length = value.utf16.count
            guard start >= 0, length <= source.length - start else { return false }
            return length == 0 || source.compare(value, options: .literal,
                range: NSRange(location: start, length: length)) == .orderedSame
        }

        /**
         * @brief 查找给定 `EBookPoint` 在原始字符流中的偏移以及其是否位于空文本槽位。
         *
         * @param point 待查询的 DOM 定位点。
         * @return `(offset, isEmpty)` 元组；未找到对应文本块或偏移越界时返回 `nil`。
         */
        private func rawOffset(of point: EBookPoint) -> (offset: Int, isEmpty: Bool)? {
            if point.offset == 0, let empty = emptyChunks[point.path] { return (empty, true) }
            let index = Self.firstIndex(chunks.count) { !chunks[$0].path.lexicographicallyPrecedes(point.path) }
            guard index < chunks.count, chunks[index].path == point.path,
                  (0...chunks[index].raw.count).contains(point.offset) else { return nil }
            return (chunks[index].raw.lowerBound + point.offset, false)
        }

        /**
         * @brief 将原始字符流偏移还原为 `EBookPoint` 并调用回调得到最终逻辑偏移。
         *
         * 若偏移恰落在相邻两个文本块的交界处，根据 `affinity` 决定优先尝试左侧末尾还是右侧开头。
         *
         * @param raw 原始字符流中的 UTF-16 偏移。
         * @param affinity 边界归属亲和方向。
         * @param logicalOffset 将 `EBookPoint` 转为逻辑偏移的闭包。
         * @return 转换得到的逻辑 UTF-16 偏移；无法映射时返回 `nil`。
         */
        private func translated(_ raw: Int, affinity: TextAffinity, logicalOffset: (EBookPoint) -> Int?) -> Int? {
            let index = Self.firstIndex(chunks.count) { chunks[$0].raw.upperBound >= raw }
            guard index < chunks.count else { return nil }
            let left = chunks[index]
            let point = EBookPoint(path: left.path, offset: raw - left.raw.lowerBound)
            guard raw == left.raw.upperBound, index + 1 < chunks.count else { return logicalOffset(point) }
            let next = EBookPoint(path: chunks[index + 1].path, offset: 0)
            return affinity == .before ? logicalOffset(point) ?? logicalOffset(next) : logicalOffset(next) ?? logicalOffset(point)
        }

        /**
         * @brief 在 `[0, count)` 范围内执行二分查找，返回首个满足单调谓词的最小下标。
         *
         * @param count 搜索空间上界。
         * @param predicate 单调布尔谓词。
         * @return 首个使 `predicate` 返回 `true` 的下标；全不满足时返回 `count`。
         */
        private static func firstIndex(_ count: Int, where predicate: (Int) -> Bool) -> Int {
            var lower = 0
            var upper = count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if predicate(middle) { upper = middle } else { lower = middle + 1 }
            }
            return lower
        }
    }

    /**
     * @brief 解析 `epubcfi(...)` 内部语法的字节级线性扫描器。
     */
    private struct Scanner {
        /// @brief 允许解析的最大路径步进深度上限，防止畸形输入导致资源滥用。
        static let depthLimit = 128
        /// @brief 去除 `epubcfi(` 与 `)` 外壳后的 UTF-8 字节数组。
        let bytes: [UInt8]
        /// @brief 当前扫描字节游标。
        private var index = 0

        /**
         * @brief 使用 UTF-8 字节数组初始化 CFI 扫描器。
         *
         * @param bytes 待扫描的 CFI 内部字节序列。
         */
        init(bytes: [UInt8]) { self.bytes = bytes }

        /// @brief 指示扫描游标是否已到达输入末尾。
        var atEnd: Bool { index == bytes.count }

        /// @brief 当前游标处的字节；到达末尾时为 `nil`。
        private var byte: UInt8? { atEnd ? nil : bytes[index] }

        /**
         * @brief 若当前字节与指定 ASCII 标量匹配则消费该字节。
         *
         * @param target 期望匹配的 ASCII Unicode 标量。
         * @return 匹配并前进游标返回 `true`，否则返回 `false`。
         */
        mutating func consume(_ target: Unicode.Scalar) -> Bool {
            guard byte == UInt8(exactly: target.value) else { return false }
            index += 1
            return true
        }

        /**
         * @brief 扫描一条由若干 `/index[id]` 步进、可选 `:offset` 字符偏移及文本/侧向断言组成的路径端点。
         *
         * @return 解析得到的 `Endpoint`；违反语法或超过深度上限时返回 `nil`。
         */
        mutating func path() -> Endpoint? {
            var steps: [Step] = []
            var affinity: TextAffinity?
            while consume("/") {
                guard affinity == nil, steps.count < Self.depthLimit, let number = integer() else { return nil }
                var step = Step(index: number)
                if consume("[") {
                    guard let assertion = assertion(), assertion.values.count == 1 else { return nil }
                    step.id = assertion.values.first.flatMap { $0.isEmpty ? nil : $0 }
                    affinity = assertion.affinity
                }
                steps.append(step)
            }
            var offset: Int?
            var textAssertion: TextAssertion?
            if consume(":") {
                guard steps.last?.index.isMultiple(of: 2) != true, let value = integer(), affinity == nil else { return nil }
                offset = value
                if consume("[") {
                    guard let assertion = assertion() else { return nil }
                    affinity = assertion.affinity
                    let preceding = assertion.values[0]
                    let following = assertion.values.dropFirst().first
                    if !preceding.isEmpty || following?.isEmpty == false {
                        textAssertion = TextAssertion(preceding: preceding, following: following)
                    }
                }
            }
            return Endpoint(steps: steps, offset: offset, affinity: affinity, textAssertion: textAssertion)
        }

        /**
         * @brief 扫描 1 至 10 位十进制非负整数。
         *
         * @return 解析得到的整数值；无数字或位数超出上限时返回 `nil`。
         */
        private mutating func integer() -> Int? {
            let start = index
            while let byte, (48...57).contains(byte) { index += 1 }
            guard start < index, index - start <= 10 else { return nil }
            return Int(String(decoding: bytes[start..<index], as: UTF8.self))
        }

        /**
         * @brief 扫描方括号 `[...]` 内的断言字段（支持逗号分隔的最多两个值、分号参数及 `^` 转义）直到匹配 `]`。
         *
         * @return `(values, affinity)` 元组，包含反转义后的断言字段和解析出的 `;s=b`/`;s=a` 亲和方向；语法非法时返回 `nil`。
         */
        private mutating func assertion() -> (values: [String], affinity: TextAffinity?)? {
            var fields: [[UInt8]] = [[]]
            var parameters: [[UInt8]] = []
            while let byte {
                index += 1
                switch byte {
                case UInt8(ascii: "]"):
                    let affinity: TextAffinity?
                    switch parameters.lazy.map({ String(decoding: $0, as: UTF8.self) }).first(where: { $0.hasPrefix("s=") }) {
                    case "s=b": affinity = .before
                    case "s=a": affinity = .after
                    default: affinity = nil
                    }
                    return (fields.map { String(decoding: $0, as: UTF8.self) }, affinity)
                case UInt8(ascii: ";"):
                    parameters.append([])
                case UInt8(ascii: ",") where parameters.isEmpty:
                    guard fields.count == 1 else { return nil }
                    fields.append([])
                case UInt8(ascii: "^"):
                    guard let escaped = self.byte, Self.escapable.contains(escaped) else { return nil }
                    index += 1
                    if parameters.isEmpty { fields[fields.count - 1].append(escaped) }
                    else { parameters[parameters.count - 1].append(escaped) }
                default:
                    if parameters.isEmpty { fields[fields.count - 1].append(byte) }
                    else { parameters[parameters.count - 1].append(byte) }
                }
            }
            return nil
        }

        /// @brief 允许在 CFI 断言中通过 `^` 转义的特殊标点字节集合。
        private static let escapable = Set("^[](),;=".utf8)
    }
}
