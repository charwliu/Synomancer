/**
 * @file Extractor.swift
 * @brief 实现基于 CoreText 的文本字体匹配、行塑形以及字形运行、字形簇与光标位置提取。
 */

import CoreText
import Foundation
import GraphicsCore
import GraphicsCoreCG

/// @brief `GraphicsCore.TextRange` 的文件私有类型别名。
private typealias Span = GraphicsCore.TextRange
/// @brief 沿 Y 轴翻转坐标的二维仿射变换，用于将 CoreText 向上 Y 轴转换为向下 Y 轴坐标系。
private let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
/// @brief 交换 X/Y 轴的二维仿射变换，用于竖排文本行到用户坐标系的映射。
private let vertical = Affine2D(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)

/**
 * @brief 为 `Registry` 扩展基于 CoreText 实际排版结果的文本字体匹配能力。
 */
extension Registry {
    /**
     * @brief 对给定文本范围执行 CoreText 排版，按逻辑顺序返回各子范围实际命中的字体匹配结果。
     *
     * @param input 待匹配字体的文本范围。空范围直接返回空数组，非空范围的两端须对齐扩展字素簇边界。
     * @param request 字体匹配请求。
     * @return 按源文本逻辑顺序排列且合并了相邻相同字体的 `FontMatch` 数组。
     * @throws 当非空输入范围切分了扩展字素簇时抛出 `TextIndexError.splitGrapheme`；当存在缺失字形或无法完整覆盖输入范围时抛出 `FontError.missingGlyph`；当任务被取消或其他字体/索引转换失败时抛出相应错误。
     */
    func match(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> [FontMatch] {
        try Task.checkCancellation()
        guard !input.bounds.isEmpty else { return [] }
        let source = input.source
        func boundary(after offset: Int) throws -> Int {
            let point = try source.range(offset..<offset, in: input.unit)
            return try source.caret(at: point, affinity: .downstream).bounds.lowerBound
        }
        guard try boundary(after: input.bounds.lowerBound) == input.bounds.lowerBound,
              try boundary(after: input.bounds.upperBound) == input.bounds.upperBound
        else { throw TextIndexError.splitGrapheme }

        let (line, base) = try Extractor(registry: self).makeLine(input, request: request)
        var logical = [(source: Span, id: FontID)]()
        let length = try input.source.convert(input, to: .utf16).bounds.count
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            try Task.checkCancellation()
            guard let native = try NativeRun(run, within: 0..<length) else { continue }
            let bounds = (base + native.range.lowerBound)..<(base + native.range.upperBound)
            let span = try source.convert(source.range(bounds, in: .utf16), to: input.unit)
            logical.append((span, try identify(native.font)))
        }
        logical.sort { $0.source.bounds.lowerBound < $1.source.bounds.lowerBound }
        let fonts = try freeze(Set(logical.map(\.id)))
        var result = [FontMatch]()
        var cursor = input.bounds.lowerBound
        // A grapheme crossing a font boundary belongs to the face of its first
        // scalar for matching. Drawing still uses all actual Core Text runs.
        for (span, id) in logical {
            try Task.checkCancellation()
            guard span.bounds.lowerBound <= cursor else { throw FontError.missingGlyph }
            guard span.bounds.upperBound > cursor else { continue }
            let end = try boundary(after: span.bounds.upperBound)
            var start = cursor
            if let last = result.last, last.face.id == id {
                start = last.range.bounds.lowerBound
                result.removeLast()
            }
            let range = try source.range(start..<end, in: input.unit)
            result.append(FontMatch(range: range, face: try fonts.face(id)))
            cursor = end
        }
        guard cursor == input.bounds.upperBound else { throw FontError.missingGlyph }
        return result
    }
}

/**
 * @brief 基于 CoreText 的 `CoreTextGlyphExtractor` 内部实现，负责构造 `CTLine` 并提取文本绘制对象。
 */
struct Extractor: CoreTextGlyphExtractor {
    /// @brief 关联的 CoreText 字体注册表，用于解析请求字体、标识实际回退字体并冻结字体资源。
    let registry: Registry

    /**
     * @brief 根据输入文本范围与字体请求构造用于排版的 `CTLine` 及其在源文本中的 UTF-16 起始偏移。
     *
     * @param input 待排版的文本范围。
     * @param request 字体、语言、文字系统与书写方向请求配置。
     * @return 由创建的 `CTLine` 以及子串在源文本中的 UTF-16 起始位置组成的元组。
     * @throws 当索引转换或字体解析失败时抛出相应错误。
     */
    fileprivate func makeLine(_ input: Span, request: FontRequest) throws -> (CTLine, Int) {
        let source = input.source
        let bounds = try source.convert(input, to: .utf16).bounds
        let string = (source.text as NSString).substring(with: NSRange(bounds))
        let font = try registry.font(for: request)
        var attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font as Any]
        if request.features.values["kern"] == 0 {
            attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = 0
        }
        if let language = request.language ?? request.script.map({ "und-" + $0 }) {
            attributes[NSAttributedString.Key(kCTLanguageAttributeName as String)] = language
        }
        if request.orientation != .horizontal {
            attributes[NSAttributedString.Key(kCTVerticalFormsAttributeName as String)] = true
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        return (line, bounds.lowerBound)
    }

    /**
     * @brief 按指定字体请求对输入文本范围执行塑形并提取 `TextBlob`。
     *
     * @param input 待塑形的文本范围。
     * @param request 字体与书写方向请求配置。
     * @return 包含字形运行、字形簇、光标映射及冻结字体的 `TextBlob`。
     * @throws 当行构造、字体解析、字形提取或索引转换失败时抛出相应错误。
     */
    func shape(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextBlob {
        let (line, base) = try makeLine(input, request: request)
        let transform = request.orientation == .horizontal ? flip : vertical
        return try read(line, transform: transform, source: input.source, unit: input.unit,
                        base: base, orientation: request.orientation)
    }

    /**
     * @brief 从外部提供的 `CTLine` 提取字形运行、字形簇与光标位置信息。
     *
     * @param line 已排版的 CoreText 文本行。
     * @param lineToUser 从行坐标系到用户坐标系的仿射变换。
     * @param source 对应文本行的源文本索引映射表。
     * @param unit 目标输出使用的文本索引单位。
     * @return 提取得到的 `TextBlob`。
     * @throws 当索引越界、缺失字形、变换非法或任务被取消时抛出相应错误。
     */
    func extract(_ line: CTLine, lineToUser: Affine2D, source: TextIndexMap,
                 unit: TextIndexUnit) throws -> TextBlob {
        try read(line, transform: lineToUser, source: source, unit: unit, base: 0, orientation: nil)
    }

    /**
     * @brief 遍历 `CTLine` 中的所有 `CTRun` 与光标偏移，统一构建 `TextBlob`。
     *
     * @param line 待解析的 `CTLine`。
     * @param transform 从 CoreText 行坐标系到用户坐标系的仿射变换。
     * @param source 源文本索引映射表。
     * @param unit 输出范围与光标所使用的索引单位。
     * @param base `line` 字符串起点在 `source` 中的 UTF-16 偏移量。
     * @param orientation 显式指定的书写方向；为 `nil` 时根据每个 run 的竖排属性自动推断。
     * @return 完整的 `TextBlob`。
     * @throws 当任务被取消、索引越界或不可用、字形缺失、变换非法或`TextBlob` 构建失败时抛出相应错误。
     */
    private func read(_ line: CTLine, transform: Affine2D, source: TextIndexMap,
                      unit: TextIndexUnit, base: Int, orientation: WritingOrientation?) throws -> TextBlob {
        try Task.checkCancellation()
        let affine = try GraphicsCG.transform(transform)
        let range = try checked(CTLineGetStringRange(line))
        guard range.upperBound <= Int.max - base else { throw TextIndexError.outOfBounds }
        func span(_ native: Range<Int>) throws -> Span {
            let absolute = (base + native.lowerBound)..<(base + native.upperBound)
            return try source.convert(source.range(absolute, in: .utf16), to: unit)
        }
        let coverage = try span(range)
        var utf16: NSString?
        func clusterSpan(_ start: Int, _ end: Int) throws -> Span {
            // In the middle of a run Core Text can omit U+200B entirely.
            // Keep those bytes out of the preceding glyph's source, without
            // stripping combining marks, variation selectors or ZWJ.
            var stop = end
            if end - start > 1 {
                let text = utf16 ?? (source.text as NSString)
                utf16 = text
                while stop > start + 1 && text.character(at: base + stop - 1) == 0x200B {
                    stop -= 1
                }
            }
            return try span(start..<stop)
        }
        var runs = [GlyphRun]()
        var clusters = [GlyphCluster]()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            try Task.checkCancellation()
            guard let native = try NativeRun(run, within: range) else { continue }
            let local = native.range
            _ = try span(local)
            let ids = native.ids
            let count = ids.count
            let all = CFRange(location: 0, length: count)
            var points = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [Int](repeating: 0, count: count)
            CTRunGetPositions(run, all, &points)
            CTRunGetAdvances(run, all, &advances)
            CTRunGetStringIndices(run, all, &indices)
            guard indices.allSatisfy(local.contains) else { throw TextIndexError.unavailable }
            var glyphs = [PositionedGlyph]()
            glyphs.reserveCapacity(count)
            // Delimit clusters in logical order, then emit consecutive glyphs
            // in visual order. RTL indices can decrease or be non-monotonic.
            let starts = Set(indices).sorted()
            var spans = [Int: Span]()
            for (start, end) in zip(starts, starts.dropFirst() + [local.upperBound]) {
                spans[start] = try clusterSpan(start, end)
            }
            var start = 0
            while start < count {
                var end = start + 1
                while end < count && indices[end] == indices[start] { end += 1 }
                guard let logical = spans[indices[start]] else { throw TextIndexError.unavailable }
                // Core Text emits 0xffff for invisible controls such as U+200B.
                // Preserve its logical boundary but never replay it as a glyph.
                let first = glyphs.count
                for i in start..<end where ids[i] != .max {
                    glyphs.append(PositionedGlyph(id: GraphicsCore.GlyphID(UInt32(ids[i])),
                                                  position: Point2D(x: points[i].x, y: -points[i].y),
                                                  advance: Point2D(x: advances[i].width, y: -advances[i].height)))
                }
                if first < glyphs.count {
                    clusters.append(GlyphCluster(source: logical, runIndex: runs.count, glyphRange: first..<glyphs.count))
                }
                start = end
            }
            guard !glyphs.isEmpty else { continue }
            let matrix = try GraphicsCG.transform(CTRunGetTextMatrix(run))
            let placement = try Geometry64.compose(transform, Geometry64.compose(matrix, flip))
            let font = native.font
            runs.append(try GlyphRun(font: registry.identify(font), fontSize: CTFontGetSize(font),
                                     glyphs: glyphs, orientation: orientation ?? (native.upright ? .verticalRightToLeft : .horizontal),
                                     runToUser: placement))
        }
        var carets = [TextCaret]()
        var failure: Error?
        CTLineEnumerateCaretOffsets(line) { offset, index, leading, stop in
            do {
                guard range.contains(index) else { throw TextIndexError.unavailable }
                let edge = leading ? index : index + 1
                let affinity: TextAffinity = leading ? .downstream : .upstream
                let point = try span(edge..<edge)
                guard try source.caret(at: point, affinity: affinity) == point else { return }
                let position = try GraphicsCG.point(CGPoint(x: offset, y: 0).applying(affine))
                carets.append(TextCaret(point: point, affinity: affinity, position: position))
            } catch {
                failure = error
                stop.pointee = true
            }
        }
        if let failure { throw failure }
        let mapping = try TextMapping(runs: runs, coverage: coverage, clusters: clusters, carets: carets)
        return try TextBlob(mapping: mapping, fonts: registry.freeze(Set(runs.map(\.font))))
    }
}

/**
 * @brief 将 `CFRange` 校验并转换为 Swift 的半开整数区间 `Range<Int>`。
 *
 * @param range 待转换的 CoreFoundation 范围。
 * @return 对应的半开区间 `Range<Int>`。
 * @throws 当起点或长度为负数，或者相加发生整数溢出时抛出 `TextIndexError.unavailable`。
 */
private func checked(_ range: CFRange) throws -> Range<Int> {
    guard range.location >= 0, range.length >= 0, range.length <= Int.max - range.location
    else { throw TextIndexError.unavailable }
    return range.location..<(range.location + range.length)
}

/**
 * @brief 经过合法性校验的单个 `CTRun` 封装，包含 UTF-16 范围、字体、字形 ID 列表及竖排标志。
 */
private struct NativeRun {
    /// @brief 该 run 在所属 `CTLine` 字符串中的 UTF-16 半开区间。
    let range: Range<Int>
    /// @brief 该 run 实际使用的 CoreText 字体对象。
    let font: CTFont
    /// @brief 该 run 包含的原生 `CGGlyph` 编号数组。
    let ids: [CGGlyph]
    /// @brief 该 run 是否启用了 CoreText 竖排字形（`kCTVerticalFormsAttributeName`）。
    let upright: Bool

    /**
     * @brief 解析并校验单个 `CTRun`。
     *
     * @param run 待检查的 CoreText 字形运行。
     * @param line 所属 `CTLine` 的合法 UTF-16 字符串区间。
     * @throws 当字符串范围越界或缺失有效 `CTFont` 属性时抛出 `TextIndexError.unavailable`；当命中 LastResort 回退字体或包含 `.notdef`/越界字形编号时抛出 `FontError.missingGlyph`。
     * @note 若该 run 不包含字形或挂载了 `CTRunDelegate`，则返回 `nil` 以跳过该运行。
     */
    init?(_ run: CTRun, within line: Range<Int>) throws {
        let attributes = CTRunGetAttributes(run) as NSDictionary
        let count = CTRunGetGlyphCount(run)
        if count == 0 || attributes[kCTRunDelegateAttributeName] != nil { return nil }
        range = try checked(CTRunGetStringRange(run))
        guard range.lowerBound >= line.lowerBound, range.upperBound <= line.upperBound,
              let raw = attributes[kCTFontAttributeName], CFGetTypeID(raw as CFTypeRef) == CTFontGetTypeID()
        else { throw TextIndexError.unavailable }
        font = raw as! CTFont
        upright = (attributes[kCTVerticalFormsAttributeName] as? NSNumber)?.boolValue == true
        var glyphs = [CGGlyph](repeating: 0, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        let limit = CTFontGetGlyphCount(font)
        let name = (CTFontCopyPostScriptName(font) as String).lowercased()
        guard name != "lastresort", name != ".lastresort",
              glyphs.allSatisfy({ $0 == .max || ($0 != 0 && $0 < limit) })
        else { throw FontError.missingGlyph }
        ids = glyphs
    }
}
