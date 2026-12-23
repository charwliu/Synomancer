/**
 * @file EBookPoint.swift
 * @brief 定义底层出版物读取错误类型以及遵循 EPUB CFI 规范的字符数据定位点。
 */

/**
 * @brief 读取电子书底层容器、包结构或标记文档时可能抛出的基础错误。
 */
public enum PublicationReadError: Error, Equatable {
    /// @brief 容器归档损坏、格式非法或校验和失败。
    case invalidArchive
    /// @brief 出版物包清单、元数据或章节标记文档不符合规范。
    case invalidPackage
    /// @brief 书籍受 DRM 保护或条目被加密，无法读取明文内容。
    case protectedBook
    /// @brief 归档条目数、单资源体积、总解压体积或 DOM 规模超出安全上限。
    case resourceLimit
}


/**
 * @brief 表示标记文档字符数据块内的一个定位点，字符偏移遵循 EPUB CFI 规范按 UTF-16 码元计数。
 *
 * @note 规范参考：https://idpf.org/epub/linking/cfi/epub-cfi-20170105.html
 */
public struct EBookPoint: Equatable, Sendable {
    /// @brief 从文档根到目标字符数据节点的偶数/奇数步骤路径序列。
    public let path: [Int]
    /// @brief 目标字符数据块内的 UTF-16 字符偏移量。
    public let offset: Int

    /**
     * @brief 创建一个字符数据定位点。
     *
     * @param path 指向目标字符数据块的节点步骤路径。
     * @param offset 目标字符数据块内的 UTF-16 码元偏移量。
     */
    public init(path: [Int], offset: Int) {
        self.path = path
        self.offset = offset
    }
}
