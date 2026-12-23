/**
 * @file BookDeflate.swift
 * @brief 提供带解压大小校验的 Deflate / zlib 流解压工具。
 */

import Foundation
import zlib

/**
 * @brief 用于解压经过大小校验的 ZIP 条目、Kindle 资源和内联 PDF 图像的命名空间。
 */
public enum BookDeflate {
    /**
     * @brief 完整解压输入数据，要求消费全部输入字节且解压结果长度严格匹配期望值。
     *
     * @param input 待解压的压缩字节数据。
     * @param size 期望的解压后字节长度。
     * @param zlibHeader 为 `true` 时按包含 zlib 头部解析；为 `false` 时按原始 Deflate 流解析。
     * @return 解压成功且完全消费输入时返回解压后的 `Data`；否则返回 `nil`。
     * @throws 当当前异步任务被取消时抛出 `CancellationError`。
     */
    public static func inflate(_ input: Data, size: Int, zlibHeader: Bool) throws -> Data? {
        guard let result = try prefix(input, size: size, zlibHeader: zlibHeader),
              result.consumed == input.count else { return nil }
        return result.data
    }

    /**
     * @brief 从输入数据起始处解压单个 Deflate / zlib 流并返回实际消费的输入字节数。
     *
     * 适用于 PDF 内联图像等场景：同一内容流中紧跟在压缩数据之后可能还包含其他绘制操作符。
     *
     * @param input 包含压缩流前缀的字节数据。
     * @param size 期望的解压后字节长度。
     * @param zlibHeader 为 `true` 时使用标准 zlib 封装头；为 `false` 时使用原始 Deflate 窗口。
     * @return 解压成功且输出长度精确等于 `size` 时返回 `(data, consumed)` 元组；否则返回 `nil`。
     * @throws 当当前异步任务被取消时抛出 `CancellationError`。
     */
    public static func prefix(_ input: Data, size: Int, zlibHeader: Bool) throws -> (data: Data, consumed: Int)? {
        guard !input.isEmpty, input.count <= UInt32.max, size >= 0, size < Int.max else { return nil }
        var stream = z_stream()
        let windowBits = zlibHeader ? MAX_WBITS : -MAX_WBITS
        guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        // One extra byte lets zlib consume the end marker and detects a false expanded size.
        var output = Data(count: size + 1)
        let complete = try input.withUnsafeBytes { inputBuffer in
            try output.withUnsafeMutableBytes { outputBuffer in
                stream.next_in = UnsafeMutablePointer(mutating: inputBuffer.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = UInt32(inputBuffer.count)
                let bytes = outputBuffer.bindMemory(to: UInt8.self)
                while stream.total_out < bytes.count {
                    try Task.checkCancellation()
                    let offset = Int(stream.total_out)
                    stream.next_out = bytes.baseAddress?.advanced(by: offset)
                    stream.avail_out = UInt32(min(256 * 1024, bytes.count - offset))
                    let status = zlib.inflate(&stream, Z_NO_FLUSH)
                    if status == Z_STREAM_END { return stream.total_out == size }
                    guard status == Z_OK else { break }
                }
                return false
            }
        }
        guard complete else { return nil }
        output.removeLast()
        return (output, Int(stream.total_in))
    }
}
