@_spi(Parsing) import CSS

public enum EBookLanguage {
    public static func subtags(_ value: String, asRange: Bool) -> [Substring]? {
        CSSLanguage.subtags(value, asRange: asRange)
    }
}
