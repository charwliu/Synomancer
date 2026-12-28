/**
 * @file StyleSheets.swift
 * @brief 实现 SVG 外部样式表相对资源键规范化与 `@import` 规则展开逻辑。
 */

import Foundation
import CSS

extension SVGDocument {
    /**
     * @brief 将相对路径引用基于基准资源键解析并规范化为包内资源键。
     *
     * @param base 当前基准样式表或文档的包内相对路径键。
     * @param reference 目标样式表的相对路径引用。
     * @return 规范化后的包内相对资源键（以 `/` 分隔）。
     * @throws SVGError 当路径超长时抛出 `SVGError.limitExceeded`；当包含协议、查询、片段、转义字符、根路径越界或空结果时抛出 `SVGError.forbiddenResource`。
     * @note 仅解析包内相对键，不执行任何 URL 加载或文件系统路径规范化。
     */
    static func resourceKey(base: String, reference: String, directoryBase: Bool = false) throws -> String {
        for part in [base, reference] {
            guard part.utf8.count <= 4096 else { throw SVGError.limitExceeded }
            guard !part.isEmpty, !part.hasPrefix("/"), !part.contains("\\"),
                  !part.contains(":"), !part.contains("?"), !part.contains("#"),
                  !part.contains("%"), part.unicodeScalars.allSatisfy({ $0.value >= 32 }) else {
                throw SVGError.forbiddenResource
            }
        }
        var path: [Substring] = []
        let directory = base.split(separator: "/").dropLast(base.hasSuffix("/") ? 0 : 1)
        for part in directory + reference.split(separator: "/") {
            switch part {
            case ".": continue
            case "..":
                guard path.popLast() != nil else { throw SVGError.forbiddenResource }
            default: path.append(part)
            }
        }
        if directoryBase, path.isEmpty { return "./" }
        guard !path.isEmpty else { throw SVGError.forbiddenResource }
        let result = path.joined(separator: "/") + (directoryBase ? "/" : "")
        guard result.utf8.count <= 4096 else { throw SVGError.limitExceeded }
        return result
    }

    /**
     * @brief 递归展开样式表集合中的 `@import` 规则，从本地资源映射中加载并缓存子样式表。
     *
     * @param sheets 待展开的初始 CSS 样式表列表。
     * @param resources 以包内相对路径为键的外部资源字典。
     * @return 所有 `@import` 已展开后的样式表数组。
     * @throws SVGError 当导入次数或总字节数超限、目标资源缺失、路径非法或 UTF-8 解码失败时抛出。
     */
    func resolvedSheets(_ sheets: [CSSSheet], resources: [String: SVGResource]) throws -> [CSSSheet] {
        var cache: [String: CSSSheet] = [:]
        var remaining = limits.inputBytes
        var imports = min(limits.visits, 256)
        return try sheets.map { sheet in
            guard !sheet.imports.isEmpty else { return sheet }
            return try sheet.expandingImports { base, reference in
                guard imports > 0 else { throw SVGError.limitExceeded }
                imports -= 1
                let key = try Self.resourceKey(base: base, reference: reference)
                guard let resource = resources[key] else { throw SVGError.missingResource(key) }
                guard resource.bytes.count <= remaining else { throw SVGError.limitExceeded }
                remaining -= resource.bytes.count
                if let cached = cache[key] { return cached }
                guard let text = String(data: resource.bytes, encoding: .utf8) else { throw SVGError.invalidDocument }
                let child = try CSSSheet(text, source: key)
                cache[key] = child
                return child
            }
        }
    }
}
