/**
 * @file EPUBArchive.swift
 * @brief 实现无需整包解压到磁盘的 EPUB OCF ZIP 归档索引与按需校验读取。
 */

import BookCompression
import PublicationCore
import Foundation
import zlib

/**
 * @brief 在不将电子书解压到磁盘的前提下，对 EPUB OCF ZIP 中央目录建立索引并按需安全读取条目的只读归档器。
 *
 * 支持标准 ZIP 与 ZIP64 扩展记录，内置路径规范化校验、加密/符号链接拒绝、CRC-32 完整性校验以及防 ZIP 炸弹体积上限。
 *
 * @note 规范参考：https://www.w3.org/TR/epub-33/#sec-zip-container
 */
public struct EPUBArchive: Sendable {
    /// @brief 单个归档条目或中央目录默认允许的最大解压字节数（48 MiB）。
    public static let resourceLimit = 48 * 1024 * 1024
    /// @brief 整本归档累计允许的最大总解压字节数（1.5 GiB），用于防御 ZIP 炸弹。
    private static let expansionLimit = 1536 * 1024 * 1024
    /// @brief 归档内允许索引的最大条目总数（20,000）。
    private static let entryLimit = 20_000

    /**
     * @brief 中央目录中单个文件条目的元数据索引记录。
     */
    private struct Entry: Sendable {
        /// @brief 中央目录中原始未规范化的 UTF-8 文件名字节序列，用于与本地文件头逐字节比对。
        var name: Data
        /// @brief ZIP 通用位标志（General Purpose Bit Flag）。
        var flags: UInt16
        /// @brief 压缩方法标识（仅支持 `0` 存储与 `8` Deflate）。
        var method: UInt16
        /// @brief 条目未压缩数据的期望 CRC-32 校验和。
        var checksum: UInt32
        /// @brief 归档内存储的压缩后字节数。
        var compressed: Int
        /// @brief 声明的解压后原始字节数。
        var expanded: Int
        /// @brief 本地文件头在归档文件中的字节偏移量。
        var offset: Int
    }

    /**
     * @brief ZIP 中央目录的定位与规模摘要。
     */
    private struct Directory {
        /// @brief 中央目录声明的总条目数量。
        var count: Int
        /// @brief 中央目录占据的总字节大小。
        var size: Int
        /// @brief 中央目录在文件中的起始字节偏移量。
        var start: Int
    }

    /// @brief 底层 EPUB 文件的本地 URL。
    private let file: URL
    /// @brief 规范化路径到文件条目索引记录的映射字典。
    private let entries: [String: Entry]
    /// @brief 中央目录起始偏移，用于界定本地数据区的合法上界。
    private let directoryStart: Int

    /**
     * @brief 打开指定 EPUB 文件并索引其 ZIP 中央目录。
     *
     * @param file 本地 EPUB 归档文件 URL。
     * @throws `PublicationReadError.invalidArchive` 当文件过小、中央目录缺失、结构损坏或路径非法时抛出。
     * @throws `PublicationReadError.resourceLimit` 当条目数、目录大小或总解压体积超出安全上限时抛出。
     * @throws `PublicationReadError.protectedBook` 当检测到加密条目时抛出。
     * @throws 文件系统 I/O 错误或 `CancellationError`。
     */
    public init(file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let length = Int(exactly: try handle.seekToEnd()), length >= 22 else {
            throw PublicationReadError.invalidArchive
        }
        let directory = try Self.findDirectory(in: handle, length: length)
        guard directory.count <= Self.entryLimit, directory.size <= Self.resourceLimit else {
            throw PublicationReadError.resourceLimit
        }
        self.file = file
        self.directoryStart = directory.start
        self.entries = try Self.readDirectory(directory, from: handle)
    }

    /**
     * @brief 检查归档中是否存在指定路径的非空文件条目。
     *
     * @param path 归档内规范化后的相对路径。
     * @return 条目存在且解压后字节数大于 0 时返回 `true`，否则返回 `false`。
     */
    public func hasContent(_ path: String) -> Bool {
        (entries[path]?.expanded ?? 0) > 0
    }

    /**
     * @brief 按需读取并校验指定归档条目的完整未压缩数据。
     *
     * 会校验本地文件头与中央目录的一致性、解压后精确长度以及 CRC-32 校验和。
     *
     * @param path 归档内规范化后的相对路径。
     * @param limit 允许读取的最大解压字节数上限，默认为 `EPUBArchive.resourceLimit`。
     * @return 条目存在时返回校验通过的未压缩字节数据；路径不存在时返回 `nil`。
     * @throws `PublicationReadError.resourceLimit` 当条目解压大小超过 `limit` 时抛出。
     * @throws `PublicationReadError.invalidArchive` 当本地文件头不匹配、解压失败或 CRC-32 校验失败时抛出。
     * @throws 文件系统 I/O 错误或 `CancellationError`。
     */
    public func data(for path: String, limit: Int = Self.resourceLimit) throws -> Data? {
        guard let entry = entries[path] else { return nil }
        try Task.checkCancellation()
        guard entry.expanded <= limit else { throw PublicationReadError.resourceLimit }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let local = try Self.read(handle, at: entry.offset, count: 30)
        guard local.u32(0) == 0x04034b50, local.u16(6) == entry.flags,
              local.u16(8) == entry.method, local.u16(26) == entry.name.count else {
            throw PublicationReadError.invalidArchive
        }
        let nameStart = entry.offset + 30
        let start = nameStart + entry.name.count + Int(local.u16(28))
        guard start <= directoryStart, entry.compressed <= directoryStart - start,
              try Self.read(handle, at: nameStart, count: entry.name.count) == entry.name else {
            throw PublicationReadError.invalidArchive
        }
        // A data descriptor can carry these fields when the writer streams the entry.
        if entry.flags & 8 == 0 {
            let compressed = local.u32(18)
            let expanded = local.u32(22)
            guard local.u32(14) == entry.checksum,
                  compressed == UInt32.max || compressed == entry.compressed,
                  expanded == UInt32.max || expanded == entry.expanded else {
                throw PublicationReadError.invalidArchive
            }
        }
        let input = try Self.read(handle, at: start, count: entry.compressed)
        let output = entry.method == 0 ? input : try BookDeflate.inflate(input, size: entry.expanded, zlibHeader: false)
        guard let output, output.count == entry.expanded, output.withUnsafeBytes({
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))
        }) == entry.checksum else {
            throw PublicationReadError.invalidArchive
        }
        return output
    }

    /**
     * @brief 从文件尾部反向扫描 EOCD 记录以定位 ZIP 中央目录（必要时转交 ZIP64 解析）。
     *
     * @param handle 已打开的归档只读文件句柄。
     * @param length 归档文件总字节长度。
     * @return 校验通过的中央目录位置与大小描述。
     * @throws `PublicationReadError.invalidArchive` 当未找到合法单卷 EOCD 或目录边界越界时抛出。
     */
    private static func findDirectory(in handle: FileHandle, length: Int) throws -> Directory {
        let start = max(0, length - 22 - 65_535)
        let tail = try read(handle, at: start, count: length - start)
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            tail.u32($0) == 0x06054b50 && Int(tail.u16($0 + 20)) == tail.count - $0 - 22
        }), tail.u16(end + 4) == 0, tail.u16(end + 6) == 0,
           tail.u16(end + 8) == tail.u16(end + 10) else {
            throw PublicationReadError.invalidArchive
        }
        let count = tail.u16(end + 10)
        let size = tail.u32(end + 12)
        let offset = tail.u32(end + 16)
        let endOffset = start + end
        if count == .max || size == .max || offset == .max {
            return try zip64Directory(in: handle, end: endOffset)
        }
        return try checkedDirectory(count: UInt64(count), size: UInt64(size), start: UInt64(offset), end: endOffset)
    }

    /**
     * @brief 解析 ZIP64 EOCD 定位器与 ZIP64 中央目录结束记录。
     *
     * @param handle 已打开的归档只读文件句柄。
     * @param end 标准 EOCD 记录在文件中的起始字节偏移量。
     * @return 校验通过的 ZIP64 中央目录位置与大小描述。
     * @throws `PublicationReadError.invalidArchive` 当 ZIP64 签名、卷号或偏移校验失败时抛出。
     */
    private static func zip64Directory(in handle: FileHandle, end: Int) throws -> Directory {
        guard end >= 20 else { throw PublicationReadError.invalidArchive }
        let locator = try read(handle, at: end - 20, count: 20)
        guard locator.u32(0) == 0x07064b50, locator.u32(4) == 0, locator.u32(16) == 1,
              let start = Int(exactly: locator.u64(8)), start <= end - 76 else {
            throw PublicationReadError.invalidArchive
        }
        let record = try read(handle, at: start, count: 56)
        guard record.u32(0) == 0x06064b50, record.u64(4) >= 44, record.u64(4) == end - 32 - start,
              record.u32(16) == 0, record.u32(20) == 0, record.u64(24) == record.u64(32) else {
            throw PublicationReadError.invalidArchive
        }
        return try checkedDirectory(count: record.u64(32), size: record.u64(40), start: record.u64(48), end: start)
    }

    /**
     * @brief 校验中央目录条目数、大小与起始偏移未溢出且完全落在 EOCD 之前。
     *
     * @param count 声明的条目总数。
     * @param size 声明的中央目录字节大小。
     * @param start 声明的中央目录起始偏移量。
     * @param end 中央目录允许延伸的最大结束偏移量。
     * @return 通过安全边界检查的 `Directory` 实例。
     * @throws `PublicationReadError.invalidArchive` 当任意字段为零、无法转为 `Int` 或超出范围时抛出。
     */
    private static func checkedDirectory(count: UInt64, size: UInt64, start: UInt64, end: Int) throws -> Directory {
        guard count > 0, let count = Int(exactly: count), let size = Int(exactly: size),
              let start = Int(exactly: start), start <= end, size <= end - start else {
            throw PublicationReadError.invalidArchive
        }
        return Directory(count: count, size: size, start: start)
    }

    /**
     * @brief 遍历中央目录全部记录，校验路径安全、压缩方式及体积上限后构建文件索引字典。
     *
     * 会拒绝重复路径、含反斜杠/空字符/`..`/`.` 的路径、UNIX 符号链接以及加密标志位非零的条目。
     *
     * @param directory 已定位的中央目录范围。
     * @param handle 已打开的归档只读文件句柄。
     * @return 规范化路径到 `Entry` 的映射字典（不含目录条目）。
     * @throws `PublicationReadError.invalidArchive` 当目录头签名、路径或压缩参数非法时抛出。
     * @throws `PublicationReadError.protectedBook` 当遇到加密条目时抛出。
     * @throws `PublicationReadError.resourceLimit` 当单条目或累计解压大小超过上限时抛出。
     * @throws `CancellationError` 当任务被取消时抛出。
     */
    private static func readDirectory(_ directory: Directory, from handle: FileHandle) throws -> [String: Entry] {
        let contents = try read(handle, at: directory.start, count: directory.size)
        var entries: [String: Entry] = [:]
        var names: Set<String> = []
        var position = 0
        var expandedTotal = 0
        for _ in 0..<directory.count {
            try Task.checkCancellation()
            guard contents.count - position >= 46, contents.u32(position) == 0x02014b50 else {
                throw PublicationReadError.invalidArchive
            }
            let nameStart = position + 46
            let extraStart = nameStart + Int(contents.u16(position + 28))
            let commentStart = extraStart + Int(contents.u16(position + 30))
            let next = commentStart + Int(contents.u16(position + 32))
            guard next <= contents.count, extraStart > nameStart else { throw PublicationReadError.invalidArchive }
            let name = contents.subdata(in: nameStart..<extraStart)
            guard let rawPath = String(data: name, encoding: .utf8), !rawPath.contains("\\"),
                  !rawPath.contains("\0"), contents.u32(position + 38) >> 28 != 0xa else {
                throw PublicationReadError.invalidArchive
            }
            let isDirectory = rawPath.hasSuffix("/")
            let path = String(isDirectory ? rawPath.dropLast() : rawPath[...]).precomposedStringWithCanonicalMapping
            guard path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".."
            }), names.insert(path).inserted else { throw PublicationReadError.invalidArchive }

            let flags = contents.u16(position + 8)
            if flags & 0x2041 != 0 { throw PublicationReadError.protectedBook }
            let method = contents.u16(position + 10)
            guard method == 0 || method == 8 else { throw PublicationReadError.invalidArchive }
            let sizes = try entrySizes(contents, at: position, extra: extraStart..<commentStart)
            guard sizes.expanded <= resourceLimit, sizes.compressed <= resourceLimit + 65_536,
                  sizes.expanded <= expansionLimit - expandedTotal else { throw PublicationReadError.resourceLimit }
            guard sizes.offset <= directory.start - 30, method != 0 || sizes.compressed == sizes.expanded else {
                throw PublicationReadError.invalidArchive
            }
            if !isDirectory {
                entries[path] = Entry(name: name, flags: flags, method: method, checksum: contents.u32(position + 16),
                                      compressed: sizes.compressed, expanded: sizes.expanded, offset: sizes.offset)
            }
            expandedTotal += sizes.expanded
            position = next
        }
        return entries
    }

    /**
     * @brief 解析单条中央目录记录的解压大小、压缩大小与本地头偏移（支持 ZIP64 扩展字段）。
     *
     * @param data 中央目录原始字节缓冲区。
     * @param position 当前中央目录记录在 `data` 中的起始偏移。
     * @param extra 该记录附加字段（Extra Field）的字节区间。
     * @return 包含 `(expanded, compressed, offset)` 的三元组。
     * @throws `PublicationReadError.invalidArchive` 当多卷归档、ZIP64 扩展缺失或 64 位数值溢出时抛出。
     */
    private static func entrySizes(_ data: Data, at position: Int, extra: Range<Int>) throws
        -> (expanded: Int, compressed: Int, offset: Int)
    {
        let fields = [data.u32(position + 24), data.u32(position + 20), data.u32(position + 42)]
        let disk = data.u16(position + 34)
        guard disk == 0 || disk == UInt16.max else { throw PublicationReadError.invalidArchive }
        guard fields.contains(UInt32.max) || disk == UInt16.max else {
            return (Int(fields[0]), Int(fields[1]), Int(fields[2]))
        }
        var start = extra.lowerBound
        while extra.upperBound - start >= 4 {
            let kind = data.u16(start)
            let size = Int(data.u16(start + 2))
            start += 4
            let end = start + size
            guard end <= extra.upperBound else { break }
            if kind != 1 {
                start = end
                continue
            }
            let values = try fields.map { field -> Int in
                guard field == UInt32.max else { return Int(field) }
                guard end - start >= 8, let value = Int(exactly: data.u64(start)) else {
                    throw PublicationReadError.invalidArchive
                }
                start += 8
                return value
            }
            guard disk == 0 || (end - start >= 4 && data.u32(start) == 0) else { break }
            return (values[0], values[1], values[2])
        }
        throw PublicationReadError.invalidArchive
    }

    /**
     * @brief 从文件句柄指定偏移量精确读取固定字节数。
     *
     * @param handle 已打开的归档只读文件句柄。
     * @param offset 文件内起始读取偏移量。
     * @param count 期望读取的字节数量。
     * @return 精确长度为 `count` 的字节数据。
     * @throws `PublicationReadError.invalidArchive` 当到达文件尾导致读取字节数不足时抛出。
     */
    private static func read(_ handle: FileHandle, at offset: Int, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw PublicationReadError.invalidArchive
        }
        return data
    }
}

private extension Data {
    /**
     * @brief 从指定字节偏移处以小端序读取未对齐的 `UInt16` 整数。
     *
     * @param offset 起始字节偏移量。
     * @return 解析得到的无符号 16 位整数。
     */
    func u16(_ offset: Int) -> UInt16 {
        withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    }

    /**
     * @brief 从指定字节偏移处以小端序读取未对齐的 `UInt32` 整数。
     *
     * @param offset 起始字节偏移量。
     * @return 解析得到的无符号 32 位整数。
     */
    func u32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    /**
     * @brief 从指定字节偏移处以小端序读取未对齐的 `UInt64` 整数。
     *
     * @param offset 起始字节偏移量。
     * @return 解析得到的无符号 64 位整数。
     */
    func u64(_ offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
}
