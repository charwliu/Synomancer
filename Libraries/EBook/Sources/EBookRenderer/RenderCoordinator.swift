/**
 * @file RenderCoordinator.swift
 * @brief 定义异步页面渲染路径协调器、绘制操作别名及回退原因。
 */

import CoreGraphics
#if EBOOK_HB_ONLY
@_spi(Reader) import EBookHB
#else
@_spi(Reader) import EBook
#endif

/**
 * @brief 描述矢量/GPU 渲染路径无法完成绘制而回退到系统渲染器的原因。
 */
public enum EBookFallbackReason: Error, Sendable {
    /// @brief 页面包含当前加速渲染后端不支持的排版或图形特性。
    case unsupported
    /// @brief 渲染所需的字形、图像或着色资源缺失。
    case missingResource
    /// @brief 渲染负载超出内存、图元或耗时预算限制。
    case budget
    /// @brief GPU 设备不可用或执行过程中发生图形硬件错误。
    case gpu
}

/**
 * @brief 记录一次页面渲染最终实际采用的执行路径。
 */
public enum EBookRenderPath: Sendable {
    /// @brief 直接由系统渲染器完成绘制。
    case system
    /// @brief 成功由 MVG（Metal 矢量图形）加速路径完成绘制。
    case mvg
    /// @brief MVG 路径因指定原因回退，最终由系统渲染器完成绘制。
    case fallback(EBookFallbackReason)
}

/// @brief 异步消费不可变页面快照并产出渲染结果的可发送绘制闭包类型别名。
public typealias EBookDrawOperation<Output: Sendable> =
    @Sendable (any EBookPageSnapshot) async throws -> Output

/**
 * @brief 协调 MVG 加速渲染与系统兜底渲染的异步渲染调度器。
 *
 * 当配置了 `mvg` 绘制操作时优先尝试加速渲染；若其抛出 `EBookFallbackReason`，
 * 则自动无缝回退到 `system` 渲染路径并记录回退原因；其余错误与任务取消将直接向上传播。
 */
public struct EBookRenderCoordinator<Output: Sendable>: Sendable {
    /// @brief 兜底使用的系统渲染操作。
    private let system: EBookDrawOperation<Output>
    /// @brief 可选的 MVG 优先渲染操作；为 `nil` 时直接走系统渲染路径。
    private let mvg: EBookDrawOperation<Output>?

    /**
     * @brief 使用系统渲染操作和可选的 MVG 渲染操作创建渲染协调器。
     *
     * @param system 必选的系统兜底绘制操作。
     * @param mvg 可选的 MVG 加速绘制操作，默认为 `nil`。
     */
    public init(system: @escaping EBookDrawOperation<Output>,
                mvg: EBookDrawOperation<Output>? = nil) {
        self.system = system
        self.mvg = mvg
    }

    /**
     * @brief 执行页面快照渲染并返回渲染产物及实际采用的渲染路径。
     *
     * 在每个关键阶段均检查任务取消状态，确保取消能够及时中止渲染流程。
     *
     * @param snapshot 待渲染的不可变页面快照。
     * @return 元组 `(output, path)`，分别表示渲染输出结果与最终采用的执行路径。
     * @throws `CancellationError` 当任务在渲染前后被取消时抛出；或透传渲染操作抛出的非回退错误。
     */
    public func render(_ snapshot: any EBookPageSnapshot) async throws
        -> (output: Output, path: EBookRenderPath) {
        try await renderPage(snapshot, system: system, mvg: mvg)
    }
}

@_spi(Reader) public typealias EBookFixedViewportRenderer = EBookArtworkRenderer<EBookFixedViewportSnapshot>
@_spi(Reader) public typealias EBookFixedPageRenderer = EBookArtworkRenderer<EBookFixedPageSnapshot>
@_spi(Reader) public typealias EBookTextPageRenderer = EBookArtworkRenderer<EBookTextPageSnapshot>
@_spi(Reader) public typealias EBookTextSpreadRenderer = EBookArtworkRenderer<EBookTextSpreadSnapshot>
@_spi(Reader) public typealias EBookTextViewportRenderer = EBookArtworkRenderer<EBookTextViewportSnapshot>

@_spi(Reader) public struct EBookArtworkRenderer<Snapshot: Sendable>: Sendable {
    public typealias Draw = @Sendable (Snapshot) async throws -> CGImage
    private let system: Draw
    private let mvg: Draw?

    public init(system: @escaping Draw, mvg: Draw? = nil) {
        self.system = system
        self.mvg = mvg
    }

    public func render(_ snapshot: Snapshot) async throws -> (output: CGImage, path: EBookRenderPath) {
        try await renderPage(snapshot, system: system, mvg: mvg)
    }
}

private func renderPage<Snapshot: Sendable, Output: Sendable>(
    _ snapshot: Snapshot, system: @Sendable (Snapshot) async throws -> Output,
    mvg: (@Sendable (Snapshot) async throws -> Output)?
) async throws -> (output: Output, path: EBookRenderPath) {
    try Task.checkCancellation()
    var path = EBookRenderPath.system
    if let mvg {
        do {
            let result = try await mvg(snapshot)
            try Task.checkCancellation()
            return (result, .mvg)
        } catch let reason as EBookFallbackReason {
            try Task.checkCancellation()
            path = .fallback(reason)
        }
    }
    let result = try await system(snapshot)
    try Task.checkCancellation()
    return (result, path)
}
