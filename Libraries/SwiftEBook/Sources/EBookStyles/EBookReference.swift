/**
 * @file EBookReference.swift
 * @brief 定义出版物资源引用、内联 Data URL 图像解码及内存缓存。
 */

import CoreGraphics
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/**
 * @brief 指向出版物内部资源或内联 Data URL 图像的规范化引用。
 *
 * 原始资源路径与可选片段标识符由书脊、目录导航以及定位系统共同使用。
 */
public struct EBookReference: Hashable, Sendable {
    /**
     * @brief 从内联 `data:` URL 解码得到的图像格式与原始字节负载。
     */
    public struct InlineImage: Sendable {
        /**
         * @brief 支持的内联图像 MIME 格式枚举。
         */
        public enum Format: String, Sendable {
            /// @brief PNG 位图（`image/png`）。
            case png = "image/png"
            /// @brief JPEG 位图（`image/jpeg`）。
            case jpeg = "image/jpeg"
            /// @brief GIF 位图（`image/gif`）。
            case gif = "image/gif"
            /// @brief WebP 位图（`image/webp`）。
            case webP = "image/webp"
            /// @brief BMP 位图（`image/bmp`）。
            case bmp = "image/bmp"
            /// @brief TIFF 位图（`image/tiff`）。
            case tiff = "image/tiff"
            /// @brief SVG 矢量图（`image/svg+xml`）。
            case svg = "image/svg+xml"

            /**
             * @brief 当前格式对应的系统统一类型标识符（`UTType`）。
             */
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

            /**
             * @brief 当前格式允许解码的最大字节数上限（SVG 为 4 MiB，位图为 16 MiB）。
             */
            public var byteLimit: Int { (self == .svg ? 4 : 16) * 1024 * 1024 }
        }

        /// @brief 解码后的图像媒体格式。
        public let format: Format
        /// @brief 解码后的原始图像二进制数据。
        public let bytes: Data

        /**
         * @brief 解析并解码 `data:` 协议的内联图像 URL。
         *
         * 校验 MIME 头长度与参数语法，兼容 `image/jpg` 别名，支持百分号转义与 Base64 编码，
         * 并强制检查格式对应的解码字节上限且拒绝包含 `#` 片段符的负载。
         *
         * @param url 完整的 `data:` URL 字符串。
         */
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

        /**
         * @brief 对 `data:` URL 逗号之后的负载执行百分号解码及可选的 Base64 解码。
         *
         * @param payload 逗号之后的数据负载子串。
         * @param base64 是否按 Base64 编码解码（会自动忽略 ASCII 空白并补齐合法填充 `=`）。
         * @param limit 允许解码产出的最大字节数。
         * @return 解码成功的数据；格式非法或超出大小限制时返回 `nil`。
         */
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

        /**
         * @brief 将单个 ASCII 十六进制字符字节转换为 `0...15` 数值。
         *
         * @param byte ASCII 编码的字节值。
         * @return 对应的半字节数值；非十六进制字符时返回 `nil`。
         */
        private static func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
    }

    /// @brief 内联图像虚拟路径前缀，以斜杠开头以区分归档内相对路径。
    private static let inlineImagePrefix = "/data-image/"
    /// @brief 规范化后的归档内资源路径或内联图像虚拟路径。
    public let path: String
    /// @brief 可选的 URL 片段标识符（如元素 ID 或 SVG 视图片段，已做百分号解码）。
    public let fragment: String?
    /// @brief 可选的源码字节定位偏移（主要用于 Kindle 内部跳转）。
    public let sourceByte: Int?
    /// @brief 当本引用源自 `data:` URL 时承载解码后的内联图像数据。
    public let inlineImage: InlineImage?

    /**
     * @brief 使用归档路径、可选片段标识符和可选源码字节偏移初始化资源引用。
     *
     * @param path 归档内资源路径。
     * @param fragment 可选的片段标识符，默认为 `nil`。
     * @param sourceByte 可选的源码字节偏移，默认为 `nil`。
     */
    public init(path: String, fragment: String? = nil, sourceByte: Int? = nil) {
        self.path = path
        self.fragment = fragment
        self.sourceByte = sourceByte
        inlineImage = nil
    }

    /**
     * @brief 从 `data:` 协议的内联图像 URL 构造资源引用。
     *
     * 基于解码字节的 SHA-256 摘要与 MIME 类型生成唯一虚拟路径，便于与归档图像统一缓存。
     *
     * @param inlineImageURL 内联图像 `data:` URL 字符串。
     */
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

    /**
     * @brief 比较两个资源引用是否指向同一路径、片段及源码字节位置。
     *
     * @param lhs 左侧资源引用。
     * @param rhs 右侧资源引用。
     * @return 当 `path`、`fragment` 与 `sourceByte` 均相等时返回 `true`。
     */
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.fragment == rhs.fragment && lhs.sourceByte == rhs.sourceByte
    }

    /**
     * @brief 将路径、片段与源码字节偏移混入哈希计算器。
     *
     * @param hasher 目标哈希计算器。
     */
    public func hash(into hasher: inout Hasher) {
        hasher.combine(path)
        hasher.combine(fragment)
        hasher.combine(sourceByte)
    }

    // Archive paths cannot include NUL. Keep a decoded # in a filename distinct from a view fragment.
    /**
     * @brief 生成用于图像缓存索引的唯一键。
     *
     * 使用 NUL 字符（`\u{0}`）分隔 `path` 与 `fragment`，确保文件名中解码出的 `#` 不会与视图片段冲突。
     */
    public var imageCacheKey: String { path + "\u{0}" + (fragment ?? "") }

    /**
     * @brief 判断链接字符串是否以大小写无关的 `data:` 协议开头。
     *
     * @param href 待检查的链接字符串。
     * @return 若为 `data:` URL 返回 `true`。
     */
    public static func isDataURL(_ href: String) -> Bool {
        href.prefix(5).lowercased() == "data:"
    }

    /**
     * @brief 判断路径是否为本类型生成的内联图像虚拟路径。
     *
     * @param path 待检查的资源路径。
     * @return 若以 `/data-image/` 开头返回 `true`。
     */
    public static func isInlineImagePath(_ path: String) -> Bool {
        path.hasPrefix(inlineImagePrefix)
    }

    /**
     * @brief 将相对或同文档链接相对于来源文档路径解析并规范化为出版物内部资源引用。
     *
     * 会去除查询串、解码片段与路径段、折叠 `.` 与 `..` 目录跳转、拒绝外部协议或越界根目录的路径，
     * 并将最终路径转换为规范组合形式（NFC）。当 `source` 为内联图像虚拟路径时，仅允许解析同文档 `#fragment` 引用。
     *
     * @param href 原始超链接或资源 `href` 字符串。
     * @param source 发起引用的基准文档路径。
     */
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

/**
 * @brief 基于 `NSCache` 的内联 `data:` 图像解析结果内存缓存。
 *
 * 缓存由 `data:` URL 字符串解码得到的 `EBookReference`（含无效 URL 的负缓存结果），
 * 限制条目数上限为 64 且总字节开销上限为 24 MiB，避免重复 Base64 解码与 SHA-256 哈希计算。
 */
public final class EBookInlineImageCache {
    /**
     * @brief 包装可选资源引用的引用类型缓存条目，用于支持负缓存（`nil`）。
     */
    private final class Entry {
        /// @brief 缓存的解码后内联图像引用；解码失败时为 `nil`。
        let reference: EBookReference?

        /**
         * @brief 使用可选的资源引用初始化缓存条目。
         *
         * @param reference 已解析的内联图像引用或 `nil`。
         */
        init(_ reference: EBookReference?) { self.reference = reference }
    }

    /// @brief 底层内存受限缓存容器。
    private let entries = NSCache<NSString, Entry>()

    /**
     * @brief 创建一个带有默认容量与内存开销限制的内联图像缓存。
     */
    public init() {
        entries.countLimit = 64
        entries.totalCostLimit = 24 * 1024 * 1024
    }

    /**
     * @brief 查询或解码指定 `data:` URL 对应的内联图像资源引用。
     *
     * 若命中缓存则直接返回缓存结果；否则执行解码并按 URL 长度与解码字节数之和计入缓存开销。
     *
     * @param url 待解析的 `data:` 协议图像 URL。
     * @return 解析成功的 `EBookReference`；若 URL 非法或不受支持则返回 `nil`。
     */
    public func reference(for url: String) -> EBookReference? {
        let key = url as NSString
        if let cached = entries.object(forKey: key) { return cached.reference }
        let reference = EBookReference(inlineImageURL: url)
        let cost = url.utf8.count + (reference?.inlineImage?.bytes.count ?? 0)
        entries.setObject(Entry(reference), forKey: key, cost: cost)
        return reference
    }
}
