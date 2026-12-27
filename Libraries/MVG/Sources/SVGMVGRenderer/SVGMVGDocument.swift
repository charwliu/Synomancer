import struct GraphicsCore.Rect2D
import Foundation
#if MVG_HB_ONLY
import MVGHB
#else
import MVG
#endif
import SVG

/// One laid-out viewport. All page requests reuse the same immutable recording.
public struct SVGMVGDocument: MVGDocument, MVGPage {
    private let list: DisplayList
    public let pageCount = 1
    public var bounds: Rect2D { list.bounds }

    public init(scene: SVGScene) throws {
        list = try SVGRecorder.record(scene)
    }

    public func page(at index: Int) async throws -> any MVGPage {
        try Task.checkCancellation()
        guard index == 0 else { throw MVGError.invalidResource }
        return self
    }

    public func displayList() async throws -> DisplayList {
        try Task.checkCancellation()
        return list
    }
}
