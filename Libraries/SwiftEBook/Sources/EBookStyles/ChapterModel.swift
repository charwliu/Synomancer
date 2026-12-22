import Foundation

public struct KF8SourcePoint: Codable, Equatable, Sendable {
    public init(originalByte: Int, fragmentID: Int?, byteInPart: Int) {
        self.originalByte = originalByte
        self.fragmentID = fragmentID
        self.byteInPart = byteInPart
    }

    // Offsets refer to the decompressed original text stream and the original
    // skeleton or fragment, respectively, before inserting fragment markup.
    public let originalByte: Int
    public let fragmentID: Int?
    public let byteInPart: Int

    public var fragmentByte: Int? { fragmentID == nil ? nil : byteInPart }
}

public struct KF8SourceRange: Codable, Equatable, Sendable {
    public init(version: Int = 1, start: KF8SourcePoint, end: KF8SourcePoint?) {
        self.version = version
        self.start = start
        self.end = end
    }

    public var version = 1
    public let start: KF8SourcePoint
    public let end: KF8SourcePoint?
}

public struct EBookPanelLocator: Codable, Equatable, Sendable {
    public init(document: String, path: [Int]) {
        self.document = document
        self.path = path
    }

    public let document: String
    /// The authored route index followed by the nested list-item indices.
    public let path: [Int]
}

public enum ChapterModel {
    public struct Resource: Sendable {
        public init(id: String, reference: EBookReference?, mediaType: String, properties: Set<String>, fallbackID: String?) {
            self.id = id
            self.reference = reference
            self.mediaType = mediaType
            self.properties = properties
            self.fallbackID = fallbackID
        }

        public let id: String
        public let reference: EBookReference?
        public let mediaType: String
        public let properties: Set<String>

        public let fallbackID: String?
    }

    public struct SpineItem: Sendable {
        public init(resource: Resource, elementID: String?, cfiSteps: [EPUBCFI.Step], isLinear: Bool, properties: Set<String>) {
            self.resource = resource
            self.elementID = elementID
            self.cfiSteps = cfiSteps
            self.isLinear = isLinear
            self.properties = properties
        }

        public let resource: Resource
        public let elementID: String?
        public let cfiSteps: [EPUBCFI.Step]
        public let isLinear: Bool
        public let properties: Set<String>

        public var fixedLocationID: String { "epub-spine:" + cfiSteps.map { String($0.index) }.joined(separator: "/") }

        public static func kindle(index: Int, id: String, mediaType: String, isLinear: Bool, properties: Set<String> = []) -> SpineItem {
            let resource = Resource(id: id, reference: EBookReference(path: String(index)),
                                    mediaType: mediaType, properties: [], fallbackID: nil)
            // Old Kindle readers also used the section number in these virtual CFI steps.
            let steps = [EPUBCFI.Step(index: 6, id: nil), EPUBCFI.Step(index: (index + 1) * 2, id: nil)]
            return SpineItem(resource: resource, elementID: nil, cfiSteps: steps, isLinear: isLinear, properties: properties)
        }
    }

    public struct NavigationItem: Equatable, Sendable {
        public init(title: String, target: EBookReference?, children: [NavigationItem], companionTarget: EBookReference? = nil, panelLocator: EBookPanelLocator? = nil) {
            self.title = title
            self.target = target
            self.children = children
            self.companionTarget = companionTarget
            self.panelLocator = panelLocator
        }

        public let title: String
        public let target: EBookReference?
        public let children: [NavigationItem]
        public var companionTarget: EBookReference?
        public var panelLocator: EBookPanelLocator?
    }

    public struct Navigation: Sendable {
        public init(contents: [NavigationItem] = [], pages: [NavigationItem] = [], regionRoutes: [RegionRoute] = []) {
            self.contents = contents
            self.pages = pages
            self.regionRoutes = regionRoutes
        }

        public struct RegionRoute: Sendable {
            public init(title: String?, items: [NavigationItem]) {
                self.title = title
                self.items = items
            }

            public let title: String?
            public let items: [NavigationItem]
        }

        public var contents: [NavigationItem] = []
        public var pages: [NavigationItem] = []
        public var regionRoutes: [RegionRoute] = []
    }
}
