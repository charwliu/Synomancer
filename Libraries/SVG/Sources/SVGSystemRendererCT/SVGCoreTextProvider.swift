/**
 * @file SVGCoreTextProvider.swift
 * @brief 提供基于 CoreText 的 SVG 文本排版、字形塑形及通用字体族回退实现。
 */

import Foundation
import GraphicsCore
import SVGHBRenderer
import GraphicsCoreCT
import SVG
#if canImport(GraphicsCoreHB)
@_spi(FontTables) import GraphicsCoreHB
#endif

/**
 * @brief 基于 CoreText 的 SVG 文本排版与字形塑形提供者。
 *
 * @note 建议在同一份 SVG 文档中复用同一个实例，以便回退字体共享相同的 CoreText 字体注册表与缓存作用域。
 */
public struct SVGCoreTextProvider: SVGTextProvider, SVGTextShaper {
    /// @brief 管理字体查找、回退及字形提取的 CoreText 字体注册表。
    let registry: any CoreTextFontRegistry
#if canImport(GraphicsCoreHB)
    private let supplementaryFonts: HBFonts?
#endif

    /**
     * @brief 使用指定的 CoreText 字体注册表创建 SVG 文本提供者。
     *
     * @param registry CoreText 字体注册表，默认创建一个新的注册表实例。
     */
    public init(registry: any CoreTextFontRegistry = CoreTextFonts.makeRegistry()) {
        self.registry = registry
#if canImport(GraphicsCoreHB)
        supplementaryFonts = nil
#endif
    }

#if canImport(GraphicsCoreHB)
    /// Supply local OpenType files that Core Text cannot use, such as CBDT color fonts.
    /// The files are used only for fully covered ranges that explicitly request their family first.
    @_spi(AdditionalFonts)
    public init(registry: any CoreTextFontRegistry = CoreTextFonts.makeRegistry(),
                supplementaryFontFiles: [URL]) throws {
        self.registry = registry
        supplementaryFonts = supplementaryFontFiles.isEmpty ? nil
            : try HBFonts(files: supplementaryFontFiles, sharedScope: registry.scope)
    }
#endif

    /**
     * @brief 对 SVG 文本请求执行字形塑形并计算定位后的文本布局。
     *
     * @param request 包含文本内容、字体配置与排版定位规则的请求对象。
     * @return 完成塑形与坐标定位的 `SVGTextLayout`。
     * @throws 当字体构造、字形塑形或定位计算失败时抛出相应错误。
     */
    public func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
        try request.positioned(shape(request.input, font: request.font))
    }

    /**
     * @brief 将通用字体族名称映射为系统字体并调用 CoreText 执行文本塑形。
     *
     * @param input 待塑形的文本范围。
     * @param spec 原始字体请求配置（字体族、字重、字宽、变体、语言与 OpenType 特性等）。
     * @return 包含字形序列与运行变换信息的 `TextBlob`。
     * @throws 当字体描述符、字体请求构造或 CoreText 塑形失败时抛出相应错误。
     */
    package func shape(_ input: GraphicsCore.TextRange, font spec: FontRequest) throws -> TextBlob {
#if canImport(GraphicsCoreHB)
        if let supplementaryFonts,
           let blob = try supplementaryFonts.shapeFromPrimaryFamily(input, request: spec) {
            return blob
        }
#endif
        let base = spec.descriptor
        let generic = ["serif": "Times New Roman", "sans-serif": "Helvetica",
                       "monospace": "Courier New", "system-ui": "Helvetica"]
        var families = base.families.map { generic[$0.lowercased()] ?? $0 }
        if !families.contains("Times New Roman") { families.append("Times New Roman") }
        let descriptor = try FontDescriptor(families: families, face: base.face, weight: base.weight,
                                            width: base.width, variations: base.variations)
        let font = try FontRequest(descriptor: descriptor, size: spec.size, style: spec.style,
                                   language: spec.language, script: spec.script,
                                   features: spec.features, orientation: spec.orientation)
        return try registry.makeExtractor().shape(input, request: font)
    }
}

extension SVGCoreTextProvider: SVGImageDecoder {
    /// @brief 标识当前解码器关联的字体注册表作用域，用于区分图像缓存归属。
    package var imageScope: SIMD2<UInt64> { registry.scope }

    package func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
        try decodeSVGImage(bytes, type: type, id: id, maxPixels: maxPixels)
    }
}
