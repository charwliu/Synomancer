import Foundation
import PublicationCore

public protocol ChapterResources: Sendable {
    var externalStyleCache: EBookCSS.RuleCache? { get }
    func styleResource(_ href: String, from source: String) -> EBookReference?
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String?
}

public extension ChapterResources {
    var externalStyleCache: EBookCSS.RuleCache? { nil }
}

public protocol FragmentSource: Sendable {
    var spineID: String { get }
    var firstFragmentByte: Int? { get }
    func fragmentMarkup(from offset: Int) -> String?
    func source(at byte: Int, affinity: TextAffinity) -> KF8SourcePoint?
    func reconstructedByte(at point: KF8SourcePoint, affinity: TextAffinity) -> Int?
}

public protocol ByteSource: Sendable {
    func byte(at point: EBookPoint, affinity: TextAffinity) -> Int?
    func point(at byte: Int, affinity: TextAffinity) -> EBookPoint?
}

/// Parsing keeps the host's supported graphics vocabulary for the lifetime of a chapter.
public protocol ChapterStyleSupport: Sendable {
    static var formulaLabel: String { get }
    static var additionalProperties: Set<String> { get }
    static func viewport(_ chapter: EBookChapter, embeddedSVG: Bool) -> CGSize?
    static func objectImageProbe(_ publication: any ChapterResources) -> ((EBookReference) -> Bool)?
    static func supportsPathSize(_ value: String) -> Bool
    static func supportsPath(_ value: String) -> Bool
    static func supportsPaintOrder(_ value: String) -> Bool
    static func supportsPointerEvents(_ value: String) -> Bool
    static func supportsObjectPlacement(_ value: String, property: String) -> Bool
    static func supportsShadow(_ value: String) -> Bool
    static func supportsBackground(_ property: String, _ value: String) -> Bool
    static func supportsSampling(_ value: String) -> Bool
    static func clipValue(_ value: String) -> String?
    static func isShorthand(_ property: String) -> Bool
    static func isFlexProperty(_ property: String) -> Bool
    static func expand(_ property: String, value: String, pending: Bool) -> [String: String]
}
