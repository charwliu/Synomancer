/**
 * @file ChapterLoader.swift
 * @brief 定义在单个出版物修订内共享已解析章节与合并并发读取请求的章节加载器。
 */

import PublicationCore
import Foundation

/**
 * @brief 在同一已打开出版物修订的多个调用方之间共享已解析章节的加载器。
 *
 * 运行在主执行器（`@MainActor`）上，对同一书脊章节索引的并发请求执行去重合并（in-flight coalescing），
 * 并保留最近完成的少量章节缓存；当所有等待者均取消时自动取消底层读取任务。
 */
@MainActor
public final class EBookChapterLoader {
    /// @brief 等待某章节加载完成的续体类型别名。
    private typealias Waiter = CheckedContinuation<EBookChapter, any Error>

    /**
     * @brief 记录单个正在进行的章节异步读取任务及其所有等待续体。
     */
    private struct Read {
        /// @brief 本次读取请求的唯一标识，用于防止过期任务回写新请求状态。
        let id: UUID
        /// @brief 执行章节读取与解析的后台任务句柄。
        let task: Task<Void, Never>
        /// @brief 按等待者标识索引的挂起续体映射表。
        var waiters: [UUID: Waiter]
    }

    /// @brief 按书脊索引异步读取并解析章节的底层闭包。
    private let read: @MainActor (Int) async throws -> EBookChapter
    /// @brief 按书脊索引映射的进行中读取请求表。
    private var inFlight: [Int: Read] = [:]
    /// @brief 最近完成解析的章节小型 FIFO 缓存（最多保留 2 章）。
    private var completed: [EBookChapter] = []
    /// @brief 标记加载器是否已关闭；关闭后所有挂起及后续请求都将抛出 `CancellationError`。
    private var closed = false
    #if READER_LIBRARY_TESTS
    /// @brief 测试用计数器，记录已回调 `finish` 的读取次数。
    public private(set) var finishedReads = 0
    #endif

    /**
     * @brief 使用指定的章节读取闭包初始化章节加载器。
     *
     * @param read 根据书脊索引异步加载并返回 `EBookChapter` 的闭包。
     */
    public init(read: @escaping @MainActor (Int) async throws -> EBookChapter) {
        self.read = read
    }

    /**
     * @brief 异步获取指定书脊索引对应的已解析章节。
     *
     * 若目标章节已在最近完成缓存中则立即返回；若已有同索引的进行中读取则加入等待队列复用结果；
     * 否则启动新的读取任务，并校验返回章节的 `spineIndex` 与请求索引一致。
     * 支持细粒度任务取消：单个调用方取消仅唤醒自身抛出 `CancellationError`，仅当无剩余等待者时才取消底层任务。
     *
     * @param section 目标章节的书脊索引。
     * @return 解析完成的 `EBookChapter`。
     * @throws `CancellationError` 当调用任务被取消或加载器已关闭时抛出。
     * @throws `PublicationReadError.invalidPackage` 当底层读取返回的章节书脊索引与请求不一致时抛出，或透传底层读取错误。
     */
    public func chapter(at section: Int) async throws -> EBookChapter {
        try Task.checkCancellation()
        let waiter = UUID()
        let chapter: EBookChapter = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !closed, !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // A completion cannot publish between the cache lookup and waiter registration.
                if let chapter = completed.first(where: { $0.spineIndex == section }) {
                    continuation.resume(returning: chapter)
                    return
                }
                if inFlight[section] != nil {
                    inFlight[section]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task { [weak self, read] in
                    do {
                        try Task.checkCancellation()
                        let chapter = try await read(section)
                        guard chapter.spineIndex == section else { throw PublicationReadError.invalidPackage }
                        self?.finish(section, id: id, with: .success(chapter))
                    } catch {
                        self?.finish(section, id: id, with: .failure(error))
                    }
                }
                inFlight[section] = Read(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { @MainActor in self.cancel(waiter, in: section) }
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        return chapter
    }

    /**
     * @brief 在主执行器上完成一次进行中的章节读取，更新缓存并唤醒所有关联等待者。
     *
     * @param section 已完成的书脊章节索引。
     * @param id 本次读取请求的唯一标识，用于校验其仍是当前活动请求。
     * @param result 读取成功得到的章节或失败错误。
     */
    private func finish(_ section: Int, id: UUID, with result: Result<EBookChapter, any Error>) {
        #if READER_LIBRARY_TESTS
        finishedReads += 1
        #endif
        guard inFlight[section]?.id == id, let request = inFlight.removeValue(forKey: section) else { return }
        if case .success(let chapter) = result {
            completed.append(chapter)
            if completed.count > 2 { completed.removeFirst() }
        }
        for waiter in request.waiters.values { waiter.resume(with: result) }
    }

    /**
     * @brief 取消指定章节读取中的单个等待者；若该章节已无其他等待者，则同步取消底层读取任务。
     *
     * @param waiter 被取消等待者的唯一标识。
     * @param section 等待者所属的书脊章节索引。
     */
    private func cancel(_ waiter: UUID, in section: Int) {
        guard let continuation = inFlight[section]?.waiters.removeValue(forKey: waiter) else { return }
        if inFlight[section]?.waiters.isEmpty == true {
            inFlight.removeValue(forKey: section)?.task.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    /**
     * @brief 关闭章节加载器，清空已缓存章节并取消所有进行中的读取任务与等待者。
     *
     * 所有尚未完成的等待者都会立即收到 `CancellationError`。
     */
    public func close() {
        closed = true
        completed.removeAll()
        let requests = inFlight.values
        inFlight.removeAll()
        for request in requests {
            request.task.cancel()
            for waiter in request.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }

    #if READER_LIBRARY_TESTS
    /**
     * @brief 查询指定书脊章节当前进行中读取任务的标识及等待者数量（仅测试构建可见）。
     *
     * @param section 目标书脊章节索引。
     * @return 若存在进行中请求则返回 `(id, waiters)` 元组；否则返回 `nil`。
     */
    public func pendingRead(in section: Int) -> (id: UUID, waiters: Int)? {
        inFlight[section].map { ($0.id, $0.waiters.count) }
    }
    #endif
}
