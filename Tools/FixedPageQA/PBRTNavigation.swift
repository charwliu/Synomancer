
extension EBookSession {
    func showPassage(_ target: String) async throws {
        guard let section = spineByPath.first(where: { $0.key.hasSuffix("chapter001.xhtml") })?.value.first else { throw CocoaError(.fileReadNoSuchFile) }
        _ = try await move(to: Address(section: section, offset: 0), token: navigationID, reading: true)
        guard let chapter = layout?.chapter else { throw CocoaError(.fileReadCorruptFile) }
        let passage = (chapter.text.string as NSString).range(of: target)
        guard passage.location != NSNotFound else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await move(to: Address(section: section, offset: passage.location), token: navigationID, reading: true)
    }
}
