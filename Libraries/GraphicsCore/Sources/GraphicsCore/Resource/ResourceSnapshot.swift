/**
 * @file ResourceSnapshot.swift
 * @brief 定义用于渲染管线隔离与预算控制的不可变图像及字体资源快照。
 */

/**
 * @brief 封装同一资源作用域下已去重、已校验预算的不可变图像与字体资源快照。
 */
public struct ResourceSnapshot: Sendable {
    /// @brief 快照所绑定的资源作用域 128 位标识。
    public let scope: SIMD2<UInt64>
    /// @brief 以 `ImageID` 为键索引的唯一图像资源表。
    public let images: [ImageID: ImageResource]
    /// @brief 可选的已冻结字体快照。
    public let fonts: (any FontSnapshot)?
    /// @brief 快照内所有图像像素数据与嵌入 ICC 配置文件占用的总字节数。
    public let imageBytes: Int
    /// @brief 已收录图像逻辑键名集合，用于区分资源缺失（`.missing`）与修订号过旧（`.stale`）。
    private let keys: Set<String>

    /**
     * @brief 使用指定作用域、图像列表、可选字体快照与图像内存上限初始化资源快照。
     *
     * @param scope 资源快照绑定的作用域标识。
     * @param images 待收录的图像资源数组；相同 `ImageID` 的重复项必须内容完全一致。
     * @param fonts 可选的已冻结字体快照，其中所有字体标识须属于同一作用域。
     * @param maxImageBytes 允许收录的图像像素与 ICC 配置文件总字节数上限，必须大于等于 `0`。
     * @throws ResourceError.limitExceeded 当 `maxImageBytes < 0` 或累计图像字节数超过上限时抛出。
     * @throws ResourceError.wrongScope 当任一图像或字体不属于 `scope` 时抛出。
     * @throws ResourceError.invalid 当重复出现相同 `ImageID` 但图像元数据或字节内容不一致时抛出。
     */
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

    /**
     * @brief 按图像标识从快照中查找对应的图像资源。
     *
     * @param id 目标图像标识。
     * @return 匹配的图像资源对象。
     * @throws ResourceError.wrongScope 当 `id.scope` 与快照作用域不匹配时抛出。
     * @throws ResourceError.stale 当快照包含同逻辑键 `id.key` 但修订版本号不同时抛出。
     * @throws ResourceError.missing 当快照中不存在对应图像资源时抛出。
     */
    public func image(_ id: ImageID) throws -> ImageResource {
        guard id.scope == scope else { throw ResourceError.wrongScope }
        guard let image = images[id] else {
            throw keys.contains(id.key) ? ResourceError.stale : ResourceError.missing
        }
        return image
    }
}
