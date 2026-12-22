import CoreGraphics
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// The original resource path and fragment are shared by the spine, navigation and future locators.
public struct EBookReference: Hashable, Sendable {
    public struct InlineImage: Sendable {
        public enum Format: String, Sendable {
            case png = "image/png", jpeg = "image/jpeg", gif = "image/gif", webP = "image/webp"
            case bmp = "image/bmp", tiff = "image/tiff", svg = "image/svg+xml"

            public var imageType: UTType {
                switch self {
                case .png: .png
                case .jpeg: .jpeg
                case .gif: .gif
                case .webP: .webP
                case .bmp: .bmp
                case .tiff: .tiff
                case .svg: .svg
                }
            }

            public var byteLimit: Int { (self == .svg ? 4 : 16) * 1024 * 1024 }
        }

        public let format: Format
        public let bytes: Data

        public init?(url: String) {
            guard EBookReference.isDataURL(url), let comma = url.firstIndex(of: ",") else { return nil }
            let header = url[url.index(url.startIndex, offsetBy: 5)..<comma]
            guard header.utf8.count <= 1024 else { return nil }
            let parameters = header.lowercased().split(separator: ";", omittingEmptySubsequences: false)
            guard let mediaType = parameters.first else { return nil }
            let type = mediaType == "image/jpg" ? "image/jpeg" : String(mediaType)
            guard let format = Format(rawValue: type) else { return nil }
            let base64 = parameters.last == "base64"
            let mediaParameters = parameters.dropFirst().dropLast(base64 ? 1 : 0)
            guard mediaParameters.allSatisfy({ $0.contains("=") }) else { return nil }
            let payload = url[url.index(after: comma)...]
            guard !payload.contains("#"),
                  let bytes = Self.decode(payload, base64: base64, limit: format.byteLimit),
                  !bytes.isEmpty else { return nil }
            self.format = format
            self.bytes = bytes
        }

        private static func decode(_ payload: Substring, base64: Bool, limit: Int) -> Data? {
            let maximum = base64 ? (limit + 2) / 3 * 4 : limit
            guard payload.utf8.count <= maximum * 3 else { return nil }
            var output = Data()
            output.reserveCapacity(min(payload.utf8.count, maximum))
            var iterator = payload.utf8.makeIterator()
            while let byte = iterator.next() {
                let decoded: UInt8
                if byte == 0x25 {
                    guard let high = iterator.next().flatMap(hex), let low = iterator.next().flatMap(hex) else { return nil }
                    decoded = high << 4 | low
                } else {
                    decoded = byte
                }
                if base64 && (decoded == 0x20 || (0x09...0x0D).contains(decoded)) { continue }
                guard output.count < maximum else { return nil }
                output.append(decoded)
            }
            guard base64 else { return output }
            if output.last != 0x3D, output.count % 4 != 0 {
                guard output.count % 4 != 1 else { return nil }
                output.append(contentsOf: repeatElement(0x3D, count: 4 - output.count % 4))
            }
            guard let data = Data(base64Encoded: output), data.count <= limit else { return nil }
            return data
        }

        private static func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
    }

    private static let inlineImagePrefix = "/data-image/"
    public let path: String
    public let fragment: String?
    public let sourceByte: Int?
    public let inlineImage: InlineImage?

    public init(path: String, fragment: String? = nil, sourceByte: Int? = nil) {
        self.path = path
        self.fragment = fragment
        self.sourceByte = sourceByte
        inlineImage = nil
    }

    public init?(inlineImageURL: String) {
        let url = inlineImageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let image = InlineImage(url: url) else { return nil }
        let digest = SHA256.hash(data: image.bytes).map { String(format: "%02x", $0) }.joined()
        // A leading slash distinguishes this key from paths in the publication archive.
        path = Self.inlineImagePrefix + digest + "/" + image.format.rawValue
        fragment = nil
        sourceByte = nil
        inlineImage = image
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.fragment == rhs.fragment && lhs.sourceByte == rhs.sourceByte
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(path)
        hasher.combine(fragment)
        hasher.combine(sourceByte)
    }

    // Archive paths cannot include NUL. Keep a decoded # in a filename distinct from a view fragment.
    public var imageCacheKey: String { path + "\u{0}" + (fragment ?? "") }

    public static func isDataURL(_ href: String) -> Bool {
        href.prefix(5).lowercased() == "data:"
    }

    public static func isInlineImagePath(_ path: String) -> Bool {
        path.hasPrefix(inlineImagePrefix)
    }

    public init?(href: String, from source: String) {
        let href = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = link.first else { return nil }
        let address = first.prefix(while: { $0 != "?" })
        var fragment: String?
        if link.count == 2, !link[1].isEmpty {
            guard let decoded = link[1].removingPercentEncoding else { return nil }
            fragment = decoded
        }
        if Self.isInlineImagePath(source) {
            // Data URLs have no relative resource base. Only local SVG fragment references resolve.
            guard first.isEmpty, fragment != nil else { return nil }
            self.init(path: source, fragment: fragment)
            return
        }
        guard !address.hasPrefix("/"), !address.prefix(while: { $0 != "/" }).contains(":"),
              !address.contains("\\") else { return nil }
        var parts = source.split(separator: "/").map(String.init)
        if !address.isEmpty {
            _ = parts.popLast()
            for encoded in address.split(separator: "/", omittingEmptySubsequences: false) {
                guard let part = encoded.removingPercentEncoding, !part.isEmpty, !part.contains("/"),
                      !part.contains("\\"), !part.contains("\0") else { return nil }
                switch part {
                case ".": continue
                case "..": guard parts.popLast() != nil else { return nil }
                default: parts.append(part)
                }
            }
        }
        guard !parts.isEmpty else { return nil }
        self.init(path: parts.joined(separator: "/").precomposedStringWithCanonicalMapping, fragment: fragment)
    }
}

/// A page-relative spatial media fragment from a book link.
public final class EBookInlineImageCache {
    private final class Entry {
        let reference: EBookReference?

        init(_ reference: EBookReference?) { self.reference = reference }
    }

    private let entries = NSCache<NSString, Entry>()

    public init() {
        entries.countLimit = 64
        entries.totalCostLimit = 24 * 1024 * 1024
    }

    public func reference(for url: String) -> EBookReference? {
        let key = url as NSString
        if let cached = entries.object(forKey: key) { return cached.reference }
        let reference = EBookReference(inlineImageURL: url)
        let cost = url.utf8.count + (reference?.inlineImage?.bytes.count ?? 0)
        entries.setObject(Entry(reference), forKey: key, cost: cost)
        return reference
    }
}
