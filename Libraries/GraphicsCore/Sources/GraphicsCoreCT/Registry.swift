/**
 * @file Registry.swift
 * @brief 实现基于 CoreText 的线程安全字体注册表、内存字体注册、字体选择及字体资源冻结逻辑。
 */

import CoreText
import Foundation
import GraphicsCore

/**
 * @brief 生成 128 位随机令牌，用于标识注册表作用域或单个字体实例。
 *
 * @return 包含两个随机 `UInt64` 分量的 `SIMD2<UInt64>` 令牌。
 */
private func token() -> SIMD2<UInt64> {
    SIMD2(.random(in: .min ... .max), .random(in: .min ... .max))
}

/**
 * @brief 基于 CoreText 的 `CoreTextFontRegistry` 内部实现，管理字体注册、查询、解析与字体资源冻结。
 *
 * @note 仅注册表自身持有可变查找表；`CTFont` 实例本身不可变，因此原生字体匹配与塑形均在注册表锁外执行。
 */
final class Registry: CoreTextFontRegistry, @unchecked Sendable {
    /// @brief 当前注册表的唯一作用域令牌，写入由其签发的所有 `FontID`。
    let scope = token()
    /// @brief 保护内部查找表与本地内嵌字体列表的互斥锁。
    private let lock = NSLock()
    /// @brief 已注册 `FontID` 到原生字体封装 `NativeFace` 的映射表。
    private var faces = [FontID: NativeFace]()
    /// @brief `CTFont` 到已分配 `FontID` 的反向映射表，用于去重复用。
    private var ids = [CTFont: FontID]()
    /// @brief 内存字体字节数据与字面索引到 `FontID` 的去重缓存表。
    private var registrations = [Data: [Int: FontID]]()
    /// @brief 通过 `register(bytes:faceIndex:)` 注册的文档级内嵌 `CTFont` 列表。
    private var local = [CTFont]()

    /**
     * @brief 创建绑定到当前注册表的 CoreText 字形提取器。
     *
     * @return 新建的 `CoreTextGlyphExtractor` 实例。
     */
    func makeExtractor() -> any CoreTextGlyphExtractor { Extractor(registry: self) }

    /**
     * @brief 在持有锁的前提下将 `NativeFace` 插入查找表，若底层 `CTFont` 已存在则复用原 `FontID`。
     *
     * @param face 待插入的原生字体封装。
     * @return 对应于该字体的 `FontID`。
     */
    private func insert(_ face: NativeFace) -> FontID {
        if let id = ids[face.font] { return id }
        let id = FontID(scope: scope, instance: token())
        faces[id] = face
        ids[face.font] = id
        return id
    }

    /**
     * @brief 为给定的 `CTFont` 查询或分配所属注册表作用域内的 `FontID`。
     *
     * @param actualFont 实际的 CoreText 字体实例。
     * @return 该字体对应的 `FontID`。
     * @throws 字号或字体度量无效时抛出 `FontError.invalidResource`，变换矩阵含非有限值时抛出 `GraphicsValueError.nonFinite`。
     */
    func identify(_ actualFont: CTFont) throws -> FontID {
        if let existing = lock.withLock({ ids[actualFont] }) { return existing }
        let face = try NativeFace(actualFont)
        return lock.withLock { insert(face) }
    }

    /**
     * @brief 从内存中的字体文件字节流注册指定字面索引的字体，仅对当前注册表生效。
     *
     * @param bytes 原始字体数据字节数组（如 TTF/OTF/TTC）。
     * @param faceIndex 字体集合中的字面索引（从 0 开始）。
     * @return 注册成功或已缓存的 `FontID`。
     * @throws 当数据为空、索引越界或无法解析字体描述符时抛出 `FontError.invalidResource`；当任务被取消时抛出取消错误。
     */
    func register(bytes: [UInt8], faceIndex: Int) throws -> FontID {
        try Task.checkCancellation()
        guard !bytes.isEmpty, faceIndex >= 0 else { throw FontError.invalidResource }
        let data = Data(bytes)
        if let id = lock.withLock({ registrations[data]?[faceIndex] }) { return id }
        // Data descriptors do not register the font with the application or OS.
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              descriptors.indices.contains(faceIndex) else { throw FontError.invalidResource }
        let face = try NativeFace(CTFontCreateWithFontDescriptor(descriptors[faceIndex], 12, nil))
        try Task.checkCancellation()
        return lock.withLock {
            if let id = registrations[data]?[faceIndex] { return id }
            let id = insert(face)
            registrations[data, default: [:]][faceIndex] = id
            local.append(face.font)
            return id
        }
    }

    /**
     * @brief 冻结指定 `FontID` 集合并生成不可变的 `FontResources`。
     *
     * @param ids 需要冻结的字体标识集合。
     * @return 持有对应 `NativeFace` 引用的 `FontResources` 实例。
     * @throws 当任一 `FontID` 作用域不匹配时抛出 `FontError.wrongScope`；当任一 `FontID` 未在当前注册表中注册时抛出 `FontError.invalidResource`；当任务被取消时抛出取消错误。
     */
    func freeze(_ ids: Set<FontID>) throws -> any FontResources {
        try Task.checkCancellation()
        let selected = try lock.withLock {
            var selected = [FontID: NativeFace]()
            for id in ids {
                guard id.scope == scope else { throw FontError.wrongScope }
                guard let native = faces[id] else { throw FontError.invalidResource }
                selected[id] = native
            }
            return selected
        }
        return FrozenFonts(scope: scope, faces: selected)
    }

    /**
     * @brief 解析字体请求并返回主字体的 `FontFace` 描述与归一化度量信息。
     *
     * @param request 字体解析请求。
     * @return 解析得到的 `FontFace`。
     * @throws 当无法匹配字体、字体属性非法或任务被取消时抛出相应错误。
     */
    func resolve(_ request: FontRequest) throws -> FontFace {
        let font = try font(for: request)
        let id = try identify(font)
        return try freeze([id]).face(id)
    }

    /**
     * @brief 根据字体请求解析并构建配置好回退链、OpenType 特性、可变轴与倾斜矩阵的 `CTFont`。
     *
     * @param request 包含字体族回退列表、字号、样式、特性与可变轴设置的字体请求。
     * @return 构建完成的原生 `CTFont`。
     * @throws 当未找到任何候选字体、可变轴标识或取值越界，或斜体角度绝对值不小于 90 度时抛出 `FontError.invalidResource`；当任务被取消时抛出取消错误。
     */
    func font(for request: FontRequest) throws -> CTFont {
        try Task.checkCancellation()
        let embedded = lock.withLock { local }
        let selection = Selection(request: request)
        var candidates = [CTFont]()
        for family in request.descriptor.families {
            if let font = selection.choose(family, from: embedded) {
                candidates.append(font)
            }
        }
        guard let first = candidates.first else { throw FontError.invalidResource }
        var attributes = [CFString: Any]()
        if candidates.count > 1 {
            attributes[kCTFontCascadeListAttribute] = candidates.dropFirst().map(CTFontCopyFontDescriptor)
        }
        if !request.features.values.isEmpty {
            attributes[kCTFontFeatureSettingsAttribute] = request.features.values.map {
                [kCTFontOpenTypeFeatureTag: $0.key, kCTFontOpenTypeFeatureValue: $0.value] as [CFString: Any]
            }
        }
        if !request.descriptor.variations.isEmpty {
            let axes = CTFontCopyVariationAxes(first) as? [[CFString: Any]] ?? []
            var settings = [NSNumber: Double]()
            for (tag, value) in request.descriptor.variations {
                let id = NSNumber(value: tag.utf8.reduce(UInt32.zero) { ($0 << 8) | UInt32($1) })
                guard let axis = axes.first(where: { $0[kCTFontVariationAxisIdentifierKey] as? NSNumber == id }),
                      let low = axis[kCTFontVariationAxisMinimumValueKey] as? Double,
                      let high = axis[kCTFontVariationAxisMaximumValueKey] as? Double,
                      low <= value, value <= high else { throw FontError.invalidResource }
                settings[id] = value
            }
            attributes[kCTFontVariationAttribute] = settings
        }
        var matrix = CTFontGetMatrix(first)
        if case .oblique(let degrees) = request.style {
            guard abs(degrees) < 90 else { throw FontError.invalidResource }
            matrix.c = tan(degrees * .pi / 180)
        }
        let descriptor = attributes.isEmpty ? nil : CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateCopyWithAttributes(first, request.size, &matrix, descriptor)
    }
}

/**
 * @brief 根据 `FontRequest` 的字重、字宽与样式特征在本地内嵌字体与系统字体中择优匹配候选字体。
 */
private struct Selection {
    /// @brief 待匹配的字体请求。
    let request: FontRequest

    /// @brief 由字体请求转换得到的 CoreText 特征字典（字重、字宽与倾斜度）。
    var traits: [CFString: Double] {
        let weight = request.descriptor.weight
        let italic: Bool
        if case .italic = request.style { italic = true } else { italic = false }
        return [kCTFontWeightTrait: (weight - 400) / (weight < 400 ? 500 : 750),
                kCTFontWidthTrait: min(1, request.descriptor.width - 1),
                kCTFontSlantTrait: italic ? 0.2 : 0]
    }

    /**
     * @brief 按指定字体族名称优先从本地内嵌字体中择优查找，未命中时回退至系统 CoreText 字体查找。
     *
     * @param family 目标字体族名称（同时支持匹配 PostScript 名与全名）。
     * @param embedded 当前注册表已注册的文档级内嵌字体列表。
     * @return 最匹配的 `CTFont` 实例；若均未匹配则返回 `nil`。
     */
    func choose(_ family: String, from embedded: [CTFont]) -> CTFont? {
        func matches(_ font: CTFont) -> Bool {
            let names = [CTFontCopyFamilyName(font), CTFontCopyPostScriptName(font),
                         CTFontCopyFullName(font)].map { $0 as String }
            guard names.contains(where: { $0.caseInsensitiveCompare(family) == .orderedSame }) else { return false }
            guard let face = request.descriptor.face else { return true }
            let style = CTFontCopyName(font, kCTFontStyleNameKey) as String?
            return style?.caseInsensitiveCompare(face) == .orderedSame ||
                names.dropFirst().contains { $0.caseInsensitiveCompare(face) == .orderedSame }
        }
        let desired = traits
        func distance(_ font: CTFont) -> Double {
            let actual = CTFontCopyTraits(font) as NSDictionary
            return desired.reduce(0) { $0 + abs((actual[$1.key] as? Double ?? 0) - $1.value) }
        }
        if let local = embedded.filter(matches).min(by: { distance($0) < distance($1) }) { return local }
        var attrs: [CFString: Any] = [kCTFontFamilyNameAttribute: family, kCTFontTraitsAttribute: desired]
        if let face = request.descriptor.face { attrs[kCTFontStyleNameAttribute] = face }
        let descriptor = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
        let candidate = CTFontCreateWithFontDescriptor(descriptor, request.size, nil)
        if matches(candidate) { return candidate }
        let named = CTFontCreateWithName((request.descriptor.face ?? family) as CFString, request.size, nil)
        return matches(named) ? named : nil
    }
}
