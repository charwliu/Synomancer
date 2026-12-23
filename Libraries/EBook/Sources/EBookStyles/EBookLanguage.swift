/**
 * @file EBookLanguage.swift
 * @brief 提供基于共享 `CSSLanguage` 的 BCP 47 语言标签与语言范围切分工具。
 */

@_spi(Parsing) import CSS

/**
 * @brief 电子书样式与选择器匹配使用的语言标签解析命名空间。
 */
public enum EBookLanguage {
    /**
     * @brief 将 BCP 47 语言标签或 `:lang()` 语言范围拆分为规范化子标签序列。
     *
     * @param value 待解析的语言标签或语言范围字符串。
     * @param asRange 是否按 CSS 语言范围语法（允许通配符 `*`）解析。
     * @return 解析得到的子标签子串数组；语法非法时返回 `nil`。
     */
    public static func subtags(_ value: String, asRange: Bool) -> [Substring]? {
        CSSLanguage.subtags(value, asRange: asRange)
    }
}
