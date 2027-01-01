import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
/**
 * @file EBookSVGResources.swift
 * @brief 以独立静态模式加载、校验并缓存出版物中的 SVG 文档、视图片段（`svgView` / `<view>`）及图像固有尺寸。
 */

import PublicationCore
import EBookStyles
import Foundation
import SVG

/**
 * @brief 图像的固有尺寸与固有纵横比描述。
 */
struct EBookImageIntrinsicSize {
    /// @brief 图像显式声明的非百分比固有宽度；未声明时为 `nil`。
    let width: Double?
    /// @brief 图像显式声明的非百分比固有高度；未声明时为 `nil`。
    let height: Double?
    /// @brief 图像的固有宽高比（`width / height`）；不可推导时为 `nil`。
    let ratio: Double?
}

/**
 * @brief 出版物 SVG 资源的静态模式加载与缓存管理器。
 *
 * 以独立于引用页面的样式作用域加载出版物内打包或内联的 SVG 文档，
 * 并负责解析 `svgView(...)` / `<view>` 片段视图、校验嵌入图像支持性及管理多级缓存。
 */
final class EBookSVGResources {
    /**
     * @brief SVG URL 片段指定的视图覆盖配置（支持 `svgView(...)` 语法或 `<view>` 元素）。
     */
    final class View {
        /// @brief 覆盖根 SVG `viewBox` 的视图边界矩形；未指定时为 `nil`。
        private(set) var bounds: Rect2D?
        /// @brief 覆盖根 SVG `preserveAspectRatio` 的对齐与适配参数；未指定时为 `nil`。
        private(set) var aspectRatio: String?
        /// @brief `svgView(transform(...))` 指定的根变换矩阵，默认为单位矩阵。
        private(set) var transform = Affine2D.identity

        /**
         * @brief 从 URL 片段字符串解析 SVG 视图覆盖配置。
         *
         * @param fragment 不含 `#` 前缀的片段标识符（长度上限 16,384 UTF-8 字节）。
         * @param chapter 目标 SVG 文档对应的章节结构。
         */
        init?(fragment: String, in chapter: EBookChapter) {
            guard fragment.utf8.count <= 16_384 else { return nil }
            if fragment.hasPrefix("svgView(") {
                guard let specification = EBookCSS.filterFunction(in: fragment[...]),
                      specification.rest.isEmpty else { return nil }
                let entries = EBookCSS.components(specification.arguments, separatedBy: ";")
                var names: Set<String> = []
                for entry in entries {
                    let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let function = EBookCSS.filterFunction(in: value[...]), function.rest.isEmpty,
                          names.insert(function.name).inserted else { return nil }
                    switch function.name {
                    case "viewbox":
                        guard let box = EBookFixedPage.viewBox(String(function.arguments)) else { return nil }
                        bounds = box
                    case "preserveaspectratio":
                        guard let ratio = Self.parseAspectRatio(function.arguments) else { return nil }
                        aspectRatio = ratio
                    case "transform":
                        guard !function.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              let matrix = EBookFixedPage.affine(String(function.arguments)) else { return nil }
                        transform = matrix
                    case "zoomandpan", "viewtarget":
                        // These SVG 1.1 attributes do not affect a static image.
                        continue
                    default: return nil
                    }
                }
                guard !names.isEmpty else { return nil }
            } else {
                guard let element = chapter.element(withFragment: fragment), element.name == "view",
                      element.namespace == EBookMarkup.svgNamespace else { return nil }
                bounds = EBookFixedPage.viewBox(element)
                aspectRatio = (element.attributes["preserveAspectRatio"] ?? element.attributes["preserveaspectratio"])
                    .flatMap { Self.parseAspectRatio($0[...]) }
            }
        }

        /**
         * @brief 校验并规范化 `preserveAspectRatio` 属性值子串。
         *
         * @param value 原始属性值子串。
         * @return 规范化后的对齐与 `meet`/`slice` 组合字符串；语法无效时返回 `nil`。
         */
        private static func parseAspectRatio(_ value: Substring) -> String? {
            let tokens = value.split(whereSeparator: \.isWhitespace).drop(while: { $0 == "defer" })
            guard let first = tokens.first, tokens.count <= 2,
                  tokens.dropFirst().allSatisfy({ $0 == "meet" || $0 == "slice" }) else { return nil }
            let alignments: Set<Substring> = ["none", "xMinYMin", "xMidYMin", "xMaxYMin",
                                              "xMinYMid", "xMidYMid", "xMaxYMid", "xMinYMax", "xMidYMax", "xMaxYMax"]
            return alignments.contains(first) ? tokens.joined(separator: " ") : nil
        }
    }

    /**
     * @brief 已解析的独立静态 SVG 文档及其样式、DOM 索引与固有尺寸元数据。
     */
    struct Document {
        /// @brief 仅包含自给自足的静态 SVG 文档表示；依赖出版物上下文的资源仍由宿主持有。
        let artwork: SVGDocument?
        /// @brief SVG 文档解析生成的章节结构。
        let chapter: EBookChapter
        /// @brief 仅作用于该 SVG 文档内部的嵌入式样式表。
        let stylesheet: EBookCSS
        /// @brief 文档元素路径到直接子节点列表的索引映射。
        let children: [[Int]: [EBookChapter.Element]]
        /// @brief 文档的固有尺寸与纵横比信息（选中视图片段时可能更新）。
        var intrinsicSize: EBookImageIntrinsicSize
        /// @brief 文档是否具备可确定的纵横比。
        var hasAspectRatio: Bool
        /// @brief 当前生效的片段视图覆盖；未指定视图时为 `nil`。
        var view: View?

        /**
         * @brief 在当前文档副本上应用指定片段视图，并据此重新推导自然呈现尺寸。
         *
         * @param view 解析得到的 SVG 视图覆盖配置。
         * @param naturalSize 未应用视图前文档的自然尺寸。
         * @return 应用视图覆盖后应使用的自然尺寸。
         */
        mutating func select(_ view: View, naturalSize: Size2D) -> Size2D {
            self.view = view
            guard let box = view.bounds, !box.isEmpty else { return naturalSize }
            let ratio = box.width / box.height
            guard ratio.isFinite, ratio > 0 else { return naturalSize }
            hasAspectRatio = true
            let width = intrinsicSize.width
            let height = intrinsicSize.height
            if let width, let height, width > 0, height > 0 { return naturalSize }
            intrinsicSize = .init(width: width, height: height, ratio: ratio)
            let natural = if let width, width > 0 { Size2D(width: width, height: width / ratio) }
                else if let height, height > 0 { Size2D(width: height * ratio, height: height) }
                else { box.size }
            // Keep derived ratios usable even for unusually narrow authored view boxes.
            return (natural.width > 0 && natural.width <= 32_768 && natural.height > 0 && natural.height <= 32_768)
                ? natural : naturalSize
        }

        /// @brief 构造供裁切、标记与图案解析器使用的文档作用域视图。
        var scope: Scope { Scope(chapter: chapter, css: stylesheet, children: children) }
    }

    /**
     * @brief 嵌入式 SVG 图像的加载与校验状态。
     */
    enum Image {
        /// @brief 资源不存在、无法读取或无效的内联图像已降级为空缺。
        case missing
        /// @brief 资源包含不受支持的特性或超出资源限制。
        case unsupported
        /// @brief 资源加载并校验通过，附带文档实例与自然呈现尺寸。
        case document(Document, size: Size2D)

        /// @brief 指示当前状态是否可被渲染管线接受（非 `.unsupported` 时为 `true`）。
        var supported: Bool {
            if case .unsupported = self { return false }
            return true
        }
    }

    /**
     * @brief 封装单个文档内 SVG 元素查询与样式求值上下文的作用域对象。
     */
    struct Scope {
        /// @brief 所属文档的章节结构。
        let chapter: EBookChapter
        /// @brief 所属文档的样式表。
        let css: EBookCSS
        /// @brief 元素路径到直接子节点数组的索引表。
        let children: [[Int]: [EBookChapter.Element]]

        /**
         * @brief 计算指定元素合并呈现属性（含 `marker` 简写展开）与 CSS 声明后的完整样式字典。
         *
         * @param element 目标 SVG 元素。
         * @param instanceRoot 通过 `<use>` 实例化时的目标根元素路径。
         * @param instanceVariables 通过 `<use>` 传递的 CSS 自定义变量。
         * @param instancePathData 可选的实例覆盖路径数据（`d`）。
         * @return 合并后的属性与样式字典，CSS 声明优先于呈现属性。
         */
        func properties(of element: EBookChapter.Element, instanceRoot: [Int]? = nil,
                        instanceVariables: EBookCSS.Variables = [:], instancePathData: String? = nil) -> [String: String] {
            let declarations = css.svgDeclarations(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                                   instancePathData: instancePathData)
            return EBookSVGMarkers.presentationAttributes(element.attributes).merging(declarations) { _, value in value }
        }
    }

    /**
     * @brief 封装文档加载 `Result` 的 `NSCache` 容器对象。
     */
    private final class Entry {
        /// @brief 文档读取与解析的结果（成功为可选文档，失败为错误）。
        let result: Result<Document?, any Error>

        /**
         * @brief 使用解析结果初始化缓存条目。
         *
         * @param result 文档读取结果。
         */
        init(_ result: Result<Document?, any Error>) { self.result = result }
    }

    /**
     * @brief 封装 `Image` 校验状态的 `NSCache` 容器对象。
     */
    private final class ImageEntry {
        /// @brief 缓存的图像状态枚举值。
        let image: Image

        /**
         * @brief 使用图像状态初始化缓存条目。
         *
         * @param image 图像加载状态。
         */
        init(_ image: Image) { self.image = image }
    }

    /// @brief 所属出版物接口。
    private let publication: any LayoutPublication
    /// @brief 内联 `data:` URL 图像的去重引用缓存。
    private let inlineImages = EBookInlineImageCache()
    /// @brief 按资源路径缓存的已解析 SVG 文档。
    private let documents = NSCache<NSString, Entry>()
    /// @brief 按包含片段的缓存键存储的已校验 SVG 图像状态。
    private let images = NSCache<NSString, ImageEntry>()
    /// @brief 按图像缓存键存储的 `<object>` 光栅图像可解码性缓存。
    private let objectRasters = NSCache<NSString, NSNumber>()

    /**
     * @brief 使用指定出版物初始化 SVG 资源管理器。
     *
     * @param publication 提供资源字节流、样式支持与语言信息的出版物实例。
     */
    init(publication: any LayoutPublication) {
        self.publication = publication
        documents.countLimit = 32
        images.countLimit = 32
        objectRasters.countLimit = 256
    }

    /**
     * @brief 检查 `<object>` 等宿主元素引用的 SVG 或光栅图像资源是否可用。
     *
     * @param reference 目标图像资源引用。
     * @return SVG 校验为 `.document` 或光栅图像可解码时返回 `true`，否则返回 `false`。
     */
    func supportsObjectImage(_ reference: EBookReference) -> Bool {
        if publication.isSVGImage(reference) {
            if case .document = image(for: reference) { return true }
            return false
        }
        guard !Task.isCancelled else { return false }
        let key = reference.imageCacheKey as NSString
        if let cached = objectRasters.object(forKey: key) { return cached.boolValue }
        let available = EBookLayout.isDecodableRasterImage(reference, in: publication)
        if !Task.isCancelled { objectRasters.setObject(NSNumber(value: available), forKey: key) }
        return available
    }

    /**
     * @brief 将相对 URL、出版物路径或 `data:` URL 解析为标准化的 `EBookReference`。
     *
     * @param url 原始图像引用 URL。
     * @param source 发起引用的源文档路径。
     * @return 解析后的资源引用；无法解析时返回 `nil`。
     */
    func imageReference(_ url: String, from source: String) -> EBookReference? {
        if EBookReference.isDataURL(url) { return inlineImages.reference(for: url) }
        if EBookReference.isInlineImagePath(source) { return EBookReference(href: url, from: source) }
        return publication.styleResource(url, from: source)
    }

    /**
     * @brief 判断带片段的 SVG 引用是否指向有效的 `svgView(...)` 或 `<view>` 视图。
     *
     * @param reference 待检查的资源引用。
     * @return 存在片段且在对应 SVG 文档中解析为合法视图时返回 `true`。
     */
    func isImageView(_ reference: EBookReference) -> Bool {
        guard let fragment = reference.fragment, let document = try? document(for: reference) else { return false }
        return View(fragment: fragment, in: document.chapter) != nil
    }

    /**
     * @brief 解析 CSS `mask-image` 的目标资源引用及其是否为 SVG 图像。
     *
     * @param url 遮罩图像 URL。
     * @param source 发起引用的源文档路径。
     * @return 包含解析后地址与 `isSVG` 标志的元组；引用无效或指向自引用视图时返回 `nil`。
     */
    func maskImage(_ url: String, from source: String) -> (address: EBookReference, isSVG: Bool)? {
        guard let reference = imageReference(url, from: source) else { return nil }
        if reference.fragment != nil {
            // A selected image view renders the SVG root, which cannot mask itself.
            guard reference.path != source, isImageView(reference) else { return nil }
        }
        return (reference, publication.isSVGImage(reference))
    }

    /**
     * @brief 加载并缓存指定引用对应的基础 SVG 文档（忽略片段标识符）。
     *
     * @param reference 目标 SVG 资源引用。
     * @return 解析得到的 `Document`；非 SVG 资源或数据缺失时返回 `nil`。
     * @throws 当任务取消、包结构非法或超出资源大小限制时抛出错误。
     */
    func document(for reference: EBookReference) throws -> Document? {
        try Task.checkCancellation()
        guard publication.isSVGImage(reference) else { return nil }
        let key = reference.path as NSString
        if let entry = documents.object(forKey: key) { return try entry.result.get() }
        let result = Result { try read(reference.fragment == nil ? reference : EBookReference(path: reference.path)) }
        if !Task.isCancelled { documents.setObject(Entry(result), forKey: key) }
        return try result.get()
    }

    /**
     * @brief 加载、校验并缓存指定引用的嵌入式 SVG 图像状态（含片段视图选择）。
     *
     * @param reference 目标 SVG 图像引用。
     * @return 对应的 `Image` 状态（`.missing`、`.unsupported` 或 `.document`）。
     */
    func image(for reference: EBookReference) -> Image {
        let key = reference.imageCacheKey as NSString
        if let entry = images.object(forKey: key) { return entry.image }
        let image: Image
        if let fragment = reference.fragment {
            let base = self.image(for: EBookReference(path: reference.path))
            if case .document(var document, let size) = base, let view = View(fragment: fragment, in: document.chapter) {
                let selectedSize = document.select(view, naturalSize: size)
                image = .document(document, size: selectedSize)
            } else {
                image = base
            }
        } else {
            image = validateImage(reference)
        }
        // Invalid inline artwork falls back at the host element without invalidating the book.
        let result: Image = reference.inlineImage != nil && !image.supported ? .missing : image
        if !Task.isCancelled { images.setObject(ImageEntry(result), forKey: key) }
        return result
    }

    /**
     * @brief 对无片段的基础 SVG 引用执行加载、尺寸推导与固定版面支持性校验。
     *
     * @param reference 基础 SVG 资源引用。
     * @return 校验后的 `Image` 状态。
     */
    private func validateImage(_ reference: EBookReference) -> Image {
        do {
            guard let document = try document(for: reference) else { return .missing }
            guard let fallback = document.chapter.fixedPageSize,
                  let size = EBookFixedPage.dimensions(document.chapter, viewport: .init(width: fallback.width, height: fallback.height), embeddedSVG: true),
                  EBookFixedPage.supports(document.chapter, css: document.stylesheet, embeddedSVGSize: size) else { return .unsupported }
            return .document(document, size: size)
        } catch PublicationReadError.invalidPackage {
            return .unsupported
        } catch PublicationReadError.resourceLimit {
            return .unsupported
        } catch {
            return .missing
        }
    }

    /**
     * @brief 从出版物读取原始 SVG 字节流并解析为静态模式 `Document`。
     *
     * 限制单文件大小不超过 4 MB，解析根 `<svg>` 节点、构建章节树与独立样式表，并提取固有尺寸与纵横比。
     *
     * @param reference 目标 SVG 资源引用。
     * @return 解析完成的 `Document`；资源不存在时返回 `nil`。
     * @throws 当读取失败、根节点非 `<svg>`、超出大小限制或标记解析出错时抛出错误。
     */
    private func read(_ reference: EBookReference) throws -> Document? {
        guard let data = try publication.imageData(for: reference, limit: 4 * 1024 * 1024) else { return nil }
        let root = try EBookMarkup.read(data)
        guard root.name == "svg", root.namespace == nil || root.namespace == EBookMarkup.svgNamespace else {
            throw PublicationReadError.invalidPackage
        }
        var builder = EBookChapterBuilder(support: publication.chapterStyles, reference: reference)
        try builder.read(root, publicationLanguage: publication.language, fixedMarkup: true)
        func length(_ key: String) -> Double? {
            guard let value = EBookFixedPage.length(root.attributes[key]), value > 0 else { return nil }
            return value
        }
        let width = length("width")
        let height = length("height")
        let fallback = Size2D(width: width ?? 300, height: height ?? 150)
        let chapter = builder.finish(spineIndex: 0, packageSteps: [], imagePage: nil,
                                     fixedMarkup: true, fixedPageSize: .init(width: fallback.width, height: fallback.height))
        guard let element = chapter.elements.first else { throw PublicationReadError.invalidPackage }
        let stylesheet = EBookCSS(embeddedSVG: chapter)
        let style = stylesheet.declarations(for: element)
        func intrinsicLength(_ key: String) -> Double? {
            guard let value = style[key] ?? root.attributes[key],
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("%"),
                  let length = EBookFixedPage.length(value), length >= 0 else { return nil }
            return length
        }
        let intrinsicWidth = intrinsicLength("width")
        let intrinsicHeight = intrinsicLength("height")
        let ratio: Double?
        if let intrinsicWidth, intrinsicWidth > 0, let intrinsicHeight, intrinsicHeight > 0 {
            ratio = intrinsicWidth / intrinsicHeight
        } else if let box = EBookFixedPage.viewBox(element), !box.isEmpty {
            ratio = box.width / box.height
        } else { ratio = nil }
        let intrinsicSize = EBookImageIntrinsicSize(width: intrinsicWidth, height: intrinsicHeight,
                                                        ratio: ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        let hasAspectRatio = EBookFixedPage.viewBox(element).map { !$0.isEmpty } == true || (width != nil && height != nil)
        let artwork: SVGDocument?
        if chapter.elements.allSatisfy({ element in
            !EBookMarkup.svgTextRoots.contains(element.name)
                && !["image", "switch", "foreignobject"].contains(element.name)
                && element.attributes.keys.allSatisfy {
                    !["systemlanguage", "requiredextensions", "requiredfeatures", "shape-rendering"].contains($0.lowercased())
                }
        }), let parsed = try? SVGDocument(data: data, source: reference.path,
                                         limits: SVGLimits(inputBytes: 4 * 1024 * 1024)),
           parsed.references.isEmpty {
            artwork = parsed
        } else {
            artwork = nil
        }
        return Document(artwork: artwork, chapter: chapter, stylesheet: stylesheet, children: children,
                        intrinsicSize: intrinsicSize, hasAspectRatio: hasAspectRatio)
    }
}
