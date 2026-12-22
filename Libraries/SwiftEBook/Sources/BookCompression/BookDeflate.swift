import Foundation
import zlib

/// Inflates size-checked ZIP entries, Kindle resources and inline PDF images.
public enum BookDeflate {
    public static func inflate(_ input: Data, size: Int, zlibHeader: Bool) throws -> Data? {
        guard let result = try prefix(input, size: size, zlibHeader: zlibHeader),
              result.consumed == input.count else { return nil }
        return result.data
    }

    // PDF inline data can be followed by more content operators in the same stream.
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
