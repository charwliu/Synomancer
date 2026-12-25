import Foundation

@main
struct SpeechTextChunksTests {
    static func main() {
        func compact(_ value: String) -> String { String(value.filter { !$0.isWhitespace }) }
        let first = String(repeating: "这是第一段，段内有多个句子。", count: 60)
        let second = "第二段由两条 Markdown 文本行组成。\r\n第二行仍属于第二段。"
        precondition(first.utf8.count > 768 && first.count > 256)
        precondition(SpeechTextChunks.split(first + "\r\n \t\r\n" + second) ==
                     [first, second.replacingOccurrences(of: "\r\n", with: "\n")])
        let exactLimit = String(repeating: "汉", count: 2730) + "ab"
        precondition(exactLimit.utf8.count == 8192 && SpeechTextChunks.split(exactLimit) == [exactLimit])
        precondition(SpeechTextChunks.split(exactLimit + "c") == [exactLimit, "c"])
        precondition(SpeechTextChunks.split(exactLimit + "🙂") == [exactLimit, "🙂"])

        let chinese = String(repeating: "这是生成的中文答案，需要完整朗读，不能遗漏任何段落。", count: 130)
        let english = String(repeating: "This generated answer should be read aloud without losing words. ", count: 180)
        for text in [chinese, english, "emoji 👨‍👩‍👧‍👦 中文和 English " + chinese] {
            let parts = SpeechTextChunks.split(text)
            precondition(parts.count > 1 && parts.allSatisfy { $0.utf8.count <= 8192 })
            precondition(parts[0].last == "." || parts[0].last == "。")
            precondition(compact(parts.joined(separator: " ")) == compact(text))
        }
        let markdown = "# 标题\n- **重点**\n[说明](https://example.com)\n```swift\nprint(1)\n```"
        precondition(compact(SpeechTextChunks.split(markdown).joined()) == "标题重点说明print(1)")
        precondition(SpeechTextChunks.split("   \n").isEmpty)
        print("PASS: whole paragraphs, 8,192-byte UTF-8 boundary, oversized text, and Markdown cleanup")
    }
}
