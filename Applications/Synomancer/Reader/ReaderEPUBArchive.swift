import Foundation
import zlib

enum ReaderEPUBError: Error, Equatable {
    case invalidArchive
    case invalidPackage
    case protectedBook
    case resourceLimit
}

/// Indexes the OCF ZIP directory without extracting the book to disk.
/// https://www.w3.org/TR/epub-33/#sec-zip-container
struct ReaderEPUBArchive: Sendable {
    static let resourceLimit = 48 * 1024 * 1024
    private static let expansionLimit = 1536 * 1024 * 1024
    private static let entryLimit = 20_000

    private struct Entry: Sendable {
        var name: Data
        var flags: UInt16
        var method: UInt16
        var checksum: UInt32
        var compressed: Int
        var expanded: Int
        var offset: Int
    }

    private struct Directory {
        var count: Int
        var size: Int
        var start: Int
    }

    private let file: URL
    private let entries: [String: Entry]
    private let directoryStart: Int

    init(file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let length = Int(exactly: try handle.seekToEnd()), length >= 22 else {
            throw ReaderEPUBError.invalidArchive
        }
        let directory = try Self.findDirectory(in: handle, length: length)
        guard directory.count <= Self.entryLimit, directory.size <= Self.resourceLimit else {
            throw ReaderEPUBError.resourceLimit
        }
        self.file = file
        self.directoryStart = directory.start
        self.entries = try Self.readDirectory(directory, from: handle)
    }

    func hasContent(_ path: String) -> Bool {
        (entries[path]?.expanded ?? 0) > 0
    }

    func data(for path: String, limit: Int = Self.resourceLimit) throws -> Data? {
        guard let entry = entries[path] else { return nil }
        try Task.checkCancellation()
        guard entry.expanded <= limit else { throw ReaderEPUBError.resourceLimit }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let local = try Self.read(handle, at: entry.offset, count: 30)
        guard local.u32(0) == 0x04034b50, local.u16(6) == entry.flags,
              local.u16(8) == entry.method, local.u16(26) == entry.name.count else {
            throw ReaderEPUBError.invalidArchive
        }
        let nameStart = entry.offset + 30
        let start = nameStart + entry.name.count + Int(local.u16(28))
        guard start <= directoryStart, entry.compressed <= directoryStart - start,
              try Self.read(handle, at: nameStart, count: entry.name.count) == entry.name else {
            throw ReaderEPUBError.invalidArchive
        }
        // A data descriptor can carry these fields when the writer streams the entry.
        if entry.flags & 8 == 0 {
            let compressed = local.u32(18)
            let expanded = local.u32(22)
            guard local.u32(14) == entry.checksum,
                  compressed == UInt32.max || compressed == entry.compressed,
                  expanded == UInt32.max || expanded == entry.expanded else {
                throw ReaderEPUBError.invalidArchive
            }
        }
        let input = try Self.read(handle, at: start, count: entry.compressed)
        let output = entry.method == 0 ? input : try ReaderDeflate.inflate(input, size: entry.expanded, zlibHeader: false)
        guard let output, output.count == entry.expanded, output.withUnsafeBytes({
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))
        }) == entry.checksum else {
            throw ReaderEPUBError.invalidArchive
        }
        return output
    }

    private static func findDirectory(in handle: FileHandle, length: Int) throws -> Directory {
        let start = max(0, length - 22 - 65_535)
        let tail = try read(handle, at: start, count: length - start)
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            tail.u32($0) == 0x06054b50 && Int(tail.u16($0 + 20)) == tail.count - $0 - 22
        }), tail.u16(end + 4) == 0, tail.u16(end + 6) == 0,
           tail.u16(end + 8) == tail.u16(end + 10) else {
            throw ReaderEPUBError.invalidArchive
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

    private static func zip64Directory(in handle: FileHandle, end: Int) throws -> Directory {
        guard end >= 20 else { throw ReaderEPUBError.invalidArchive }
        let locator = try read(handle, at: end - 20, count: 20)
        guard locator.u32(0) == 0x07064b50, locator.u32(4) == 0, locator.u32(16) == 1,
              let start = Int(exactly: locator.u64(8)), start <= end - 76 else {
            throw ReaderEPUBError.invalidArchive
        }
        let record = try read(handle, at: start, count: 56)
        guard record.u32(0) == 0x06064b50, record.u64(4) >= 44, record.u64(4) == end - 32 - start,
              record.u32(16) == 0, record.u32(20) == 0, record.u64(24) == record.u64(32) else {
            throw ReaderEPUBError.invalidArchive
        }
        return try checkedDirectory(count: record.u64(32), size: record.u64(40), start: record.u64(48), end: start)
    }

    private static func checkedDirectory(count: UInt64, size: UInt64, start: UInt64, end: Int) throws -> Directory {
        guard count > 0, let count = Int(exactly: count), let size = Int(exactly: size),
              let start = Int(exactly: start), start <= end, size <= end - start else {
            throw ReaderEPUBError.invalidArchive
        }
        return Directory(count: count, size: size, start: start)
    }

    private static func readDirectory(_ directory: Directory, from handle: FileHandle) throws -> [String: Entry] {
        let contents = try read(handle, at: directory.start, count: directory.size)
        var entries: [String: Entry] = [:]
        var names: Set<String> = []
        var position = 0
        var expandedTotal = 0
        for _ in 0..<directory.count {
            try Task.checkCancellation()
            guard contents.count - position >= 46, contents.u32(position) == 0x02014b50 else {
                throw ReaderEPUBError.invalidArchive
            }
            let nameStart = position + 46
            let extraStart = nameStart + Int(contents.u16(position + 28))
            let commentStart = extraStart + Int(contents.u16(position + 30))
            let next = commentStart + Int(contents.u16(position + 32))
            guard next <= contents.count, extraStart > nameStart else { throw ReaderEPUBError.invalidArchive }
            let name = contents.subdata(in: nameStart..<extraStart)
            guard let rawPath = String(data: name, encoding: .utf8), !rawPath.contains("\\"),
                  !rawPath.contains("\0"), contents.u32(position + 38) >> 28 != 0xa else {
                throw ReaderEPUBError.invalidArchive
            }
            let isDirectory = rawPath.hasSuffix("/")
            let path = String(isDirectory ? rawPath.dropLast() : rawPath[...]).precomposedStringWithCanonicalMapping
            guard path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".."
            }), names.insert(path).inserted else { throw ReaderEPUBError.invalidArchive }

            let flags = contents.u16(position + 8)
            if flags & 0x2041 != 0 { throw ReaderEPUBError.protectedBook }
            let method = contents.u16(position + 10)
            guard method == 0 || method == 8 else { throw ReaderEPUBError.invalidArchive }
            let sizes = try entrySizes(contents, at: position, extra: extraStart..<commentStart)
            guard sizes.expanded <= resourceLimit, sizes.compressed <= resourceLimit + 65_536,
                  sizes.expanded <= expansionLimit - expandedTotal else { throw ReaderEPUBError.resourceLimit }
            guard sizes.offset <= directory.start - 30, method != 0 || sizes.compressed == sizes.expanded else {
                throw ReaderEPUBError.invalidArchive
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

    private static func entrySizes(_ data: Data, at position: Int, extra: Range<Int>) throws
        -> (expanded: Int, compressed: Int, offset: Int)
    {
        let fields = [data.u32(position + 24), data.u32(position + 20), data.u32(position + 42)]
        let disk = data.u16(position + 34)
        guard disk == 0 || disk == UInt16.max else { throw ReaderEPUBError.invalidArchive }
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
                    throw ReaderEPUBError.invalidArchive
                }
                start += 8
                return value
            }
            guard disk == 0 || (end - start >= 4 && data.u32(start) == 0) else { break }
            return (values[0], values[1], values[2])
        }
        throw ReaderEPUBError.invalidArchive
    }

    private static func read(_ handle: FileHandle, at offset: Int, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw ReaderEPUBError.invalidArchive
        }
        return data
    }
}

/// Inflates size-checked ZIP entries, Kindle resources and inline PDF images.
enum ReaderDeflate {
    static func inflate(_ input: Data, size: Int, zlibHeader: Bool) throws -> Data? {
        guard let result = try prefix(input, size: size, zlibHeader: zlibHeader),
              result.consumed == input.count else { return nil }
        return result.data
    }

    // PDF inline data can be followed by more content operators in the same stream.
    static func prefix(_ input: Data, size: Int, zlibHeader: Bool) throws -> (data: Data, consumed: Int)? {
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

private extension Data {
    func u16(_ offset: Int) -> UInt16 {
        withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    }

    func u32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    func u64(_ offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
}
