public struct ResourceSnapshot: Sendable {
    public let scope: SIMD2<UInt64>
    public let images: [ImageID: ImageResource]
    public let fonts: (any FontSnapshot)?
    public let imageBytes: Int
    private let keys: Set<String>

    public init(scope: SIMD2<UInt64>, images: [ImageResource], fonts: (any FontSnapshot)?,
        maxImageBytes: Int) throws {
        guard maxImageBytes >= 0 else { throw ResourceError.limitExceeded }
        guard fonts?.fonts.allSatisfy({ $0.scope == scope }) != false else {
            throw ResourceError.wrongScope
        }
        var unique = [ImageID: ImageResource]()
        var total = 0
        for image in images {
            guard image.id.scope == scope else { throw ResourceError.wrongScope }
            if let old = unique[image.id] {
                guard old.width == image.width, old.height == image.height,
                      old.rowBytes == image.rowBytes, old.format == image.format,
                      old.orientation == image.orientation, old.space == image.space,
                      old.bytes == image.bytes else { throw ResourceError.invalid }
                continue
            }
            let profileBytes: Int
            if case let .icc(profile) = image.space { profileBytes = profile.count }
            else { profileBytes = 0 }
            for cost in [image.bytes.count, profileBytes] {
                guard cost <= maxImageBytes - total else { throw ResourceError.limitExceeded }
                total += cost
            }
            unique[image.id] = image
        }
        self.scope = scope
        self.images = unique
        self.fonts = fonts
        self.keys = Set(unique.keys.map(\.key))
        self.imageBytes = total
    }
    public func image(_ id: ImageID) throws -> ImageResource {
        guard id.scope == scope else { throw ResourceError.wrongScope }
        guard let image = images[id] else {
            throw keys.contains(id.key) ? ResourceError.stale : ResourceError.missing
        }
        return image
    }
}
