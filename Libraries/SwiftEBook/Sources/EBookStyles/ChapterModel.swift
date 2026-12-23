/**
 * @file ChapterModel.swift
 * @brief 定义章节资源、书脊条目、目录导航以及 KF8/面板定位等核心出版物结构模型。
 */

import Foundation

/**
 * @brief 描述 KF8 原始文本流与骨架/片段分区内的源码字节位置。
 *
 * 各偏移均指插入片段标记之前解压后的原始文本流以及原始骨架或片段内的字节位置。
 */
public struct KF8SourcePoint: Codable, Equatable, Sendable {
    /**
     * @brief 创建一个 KF8 源码定位点。
     *
     * @param originalByte 解压后原始完整文本流中的字节偏移。
     * @param fragmentID 所属片段编号；位于骨架文本中时为 `nil`。
     * @param byteInPart 在对应骨架或片段内部的字节偏移。
     */
    public init(originalByte: Int, fragmentID: Int?, byteInPart: Int) {
        self.originalByte = originalByte
        self.fragmentID = fragmentID
        self.byteInPart = byteInPart
    }

    // Offsets refer to the decompressed original text stream and the original
    // skeleton or fragment, respectively, before inserting fragment markup.
    /// @brief 解压后原始文本流中的绝对字节偏移。
    public let originalByte: Int
    /// @brief 所属片段的标识；若位于主骨架内则为 `nil`。
    public let fragmentID: Int?
    /// @brief 在当前骨架或片段内部的相对字节偏移。
    public let byteInPart: Int

    /**
     * @brief 若当前定位点属于片段，返回该片段内的字节偏移；否则返回 `nil`。
     */
    public var fragmentByte: Int? { fragmentID == nil ? nil : byteInPart }
}

/**
 * @brief 描述 KF8 文档中的单个源码点或源码区间。
 */
public struct KF8SourceRange: Codable, Equatable, Sendable {
    /**
     * @brief 创建一个 KF8 源码区间。
     *
     * @param version 编码格式版本号，默认为 `1`。
     * @param start 区间起点位置。
     * @param end 可选的区间终点位置；点定位时为 `nil`。
     */
    public init(version: Int = 1, start: KF8SourcePoint, end: KF8SourcePoint?) {
        self.version = version
        self.start = start
        self.end = end
    }

    /// @brief 序列化结构版本号，默认为 `1`。
    public var version = 1
    /// @brief 区间起始源码定位点。
    public let start: KF8SourcePoint
    /// @brief 可选的区间结束源码定位点。
    public let end: KF8SourcePoint?
}

/**
 * @brief 描述固定版式漫画或区域导览中单个面板的稳定定位路径。
 */
public struct EBookPanelLocator: Codable, Equatable, Sendable {
    /**
     * @brief 创建一个面板定位器。
     *
     * @param document 面板所在的文档路径或标识。
     * @param path 由作者定义的路线索引及其嵌套列表项索引组成的路径。
     */
    public init(document: String, path: [Int]) {
        self.document = document
        self.path = path
    }

    /// @brief 面板所属文档的标识路径。
    public let document: String
    /// @brief 由作者编写的路线索引及后续嵌套列表项索引组成的路径数组。
    public let path: [Int]
}

/**
 * @brief 承载出版物清单资源、书脊项及目录导航结构体的命名空间枚举。
 */
public enum ChapterModel {
    /**
     * @brief 表示出版物清单（manifest）中的单个资源项。
     */
    public struct Resource: Sendable {
        /**
         * @brief 创建一个清单资源项。
         *
         * @param id 清单资源唯一 ID。
         * @param reference 指向归档内资源的规范化引用，解析失败时可为 `nil`。
         * @param mediaType 资源的 MIME 媒体类型。
         * @param properties 清单声明的资源属性集合（如 `nav`、`svg` 等）。
         * @param fallbackID 可选的回退资源清单 ID。
         */
        public init(id: String, reference: EBookReference?, mediaType: String, properties: Set<String>, fallbackID: String?) {
            self.id = id
            self.reference = reference
            self.mediaType = mediaType
            self.properties = properties
            self.fallbackID = fallbackID
        }

        /// @brief 清单中定义的资源标识符。
        public let id: String
        /// @brief 资源在出版物归档中的规范化路径引用。
        public let reference: EBookReference?
        /// @brief 资源的 MIME 类型字符串。
        public let mediaType: String
        /// @brief 清单属性标记集合。
        public let properties: Set<String>
        /// @brief 当主资源不受支持时使用的回退资源 ID。
        public let fallbackID: String?
    }

    /**
     * @brief 表示出版物阅读顺序书脊（spine）中的单个章节条目。
     */
    public struct SpineItem: Sendable {
        /**
         * @brief 创建一个书脊章节条目。
         *
         * @param resource 关联的清单资源描述。
         * @param elementID OPF 中 `itemref` 元素的可选 `id` 属性。
         * @param cfiSteps 从包文档根节点指向该书脊项的 EPUB CFI 路径步骤。
         * @param isLinear 是否属于主线性阅读流。
         * @param properties 书脊项属性集合（如对开左右页、版式覆盖属性等）。
         */
        public init(resource: Resource, elementID: String?, cfiSteps: [EPUBCFI.Step], isLinear: Bool, properties: Set<String>) {
            self.resource = resource
            self.elementID = elementID
            self.cfiSteps = cfiSteps
            self.isLinear = isLinear
            self.properties = properties
        }

        /// @brief 书脊条目引用的底层清单资源。
        public let resource: Resource
        /// @brief 书脊元素在包文档中的可选 XML ID。
        public let elementID: String?
        /// @brief 指向该书脊项的包级 EPUB CFI 步骤序列。
        public let cfiSteps: [EPUBCFI.Step]
        /// @brief 指示该条目是否参与顺序线性阅读。
        public let isLinear: Bool
        /// @brief 书脊级渲染与排版属性集合。
        public let properties: Set<String>

        /**
         * @brief 基于包级 CFI 索引生成的稳定书脊定位标识符。
         */
        public var fixedLocationID: String { "epub-spine:" + cfiSteps.map { String($0.index) }.joined(separator: "/") }

        /**
         * @brief 为 Kindle 格式章节构造兼容虚拟 CFI 步骤的书脊条目。
         *
         * @param index 章节的零基序号。
         * @param id 资源标识符。
         * @param mediaType 资源的 MIME 类型。
         * @param isLinear 是否属于线性阅读流。
         * @param properties 可选的书脊属性集合，默认为空集合。
         * @return 构造好的 `SpineItem` 实例。
         */
        public static func kindle(index: Int, id: String, mediaType: String, isLinear: Bool, properties: Set<String> = []) -> SpineItem {
            let resource = Resource(id: id, reference: EBookReference(path: String(index)),
                                    mediaType: mediaType, properties: [], fallbackID: nil)
            // Old Kindle readers also used the section number in these virtual CFI steps.
            let steps = [EPUBCFI.Step(index: 6, id: nil), EPUBCFI.Step(index: (index + 1) * 2, id: nil)]
            return SpineItem(resource: resource, elementID: nil, cfiSteps: steps, isLinear: isLinear, properties: properties)
        }
    }

    /**
     * @brief 表示目录、页码列表或区域导览中的单个树形导航节点。
     */
    public struct NavigationItem: Equatable, Sendable {
        /**
         * @brief 创建一个导航节点。
         *
         * @param title 显示给用户的导航标题。
         * @param target 跳转目标资源引用；纯分组标题时可为 `nil`。
         * @param children 子级导航节点列表。
         * @param companionTarget 可选的伴随跳转目标（如对开配套或文本层目标），默认为 `nil`。
         * @param panelLocator 可选的固定版式面板定位器，默认为 `nil`。
         */
        public init(title: String, target: EBookReference?, children: [NavigationItem], companionTarget: EBookReference? = nil, panelLocator: EBookPanelLocator? = nil) {
            self.title = title
            self.target = target
            self.children = children
            self.companionTarget = companionTarget
            self.panelLocator = panelLocator
        }

        /// @brief 导航条目的显示标题。
        public let title: String
        /// @brief 导航条目指向的目标文档与片段引用。
        public let target: EBookReference?
        /// @brief 下级子导航条目列表。
        public let children: [NavigationItem]
        /// @brief 可选的伴随目标引用。
        public var companionTarget: EBookReference?
        /// @brief 可选的面板级定位信息。
        public var panelLocator: EBookPanelLocator?
    }

    /**
     * @brief 聚合整本出版物的目录、印刷页码表与区域导览路线集合。
     */
    public struct Navigation: Sendable {
        /**
         * @brief 创建一个出版物导航集合。
         *
         * @param contents 主目录（TOC）树列表，默认为空数组。
         * @param pages 印刷页码对照列表（page-list），默认为空数组。
         * @param regionRoutes 固定版式区域/面板导览路线列表，默认为空数组。
         */
        public init(contents: [NavigationItem] = [], pages: [NavigationItem] = [], regionRoutes: [RegionRoute] = []) {
            self.contents = contents
            self.pages = pages
            self.regionRoutes = regionRoutes
        }

        /**
         * @brief 表示一条具名或匿名的固定版式区域/面板阅读路线。
         */
        public struct RegionRoute: Sendable {
            /**
             * @brief 创建一条区域导览路线。
             *
             * @param title 路线的可选显示标题。
             * @param items 路线中包含的导航项序列。
             */
            public init(title: String?, items: [NavigationItem]) {
                self.title = title
                self.items = items
            }

            /// @brief 区域导览路线的可选标题。
            public let title: String?
            /// @brief 按顺序排列的区域导航节点列表。
            public let items: [NavigationItem]
        }

        /// @brief 主目录（TOC）顶级条目列表。
        public var contents: [NavigationItem] = []
        /// @brief 印刷页码列表条目。
        public var pages: [NavigationItem] = []
        /// @brief 区域导览路线集合。
        public var regionRoutes: [RegionRoute] = []
    }
}
