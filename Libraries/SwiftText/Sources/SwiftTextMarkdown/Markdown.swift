import SwiftText

extension TextUnit {
    /// The preview supplies its logical text and readable blocks so speech
    /// ranges can be used directly for selection, scrolling and highlighting.
    public static func markdown(_ projection: String, readableUTF16: [Range<Int>]) throws -> Self {
        try Self(projection, origin: .markdown, visibleUTF16: readableUTF16, policy: "markdown-preview/1")
    }
}
