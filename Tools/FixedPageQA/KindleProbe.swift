
extension EBookSession {
    func kindleProbe(section: Int?) async throws {
        guard let package, requiresMetal, package is KF8ReflowPublication || package is MOBI6Publication || package is EPUBPackage else {
            throw CocoaError(.fileReadCorruptFile)
        }
        print("NATIVE", type(of: package), package.spine.count)
        let indices = section.map { [$0] } ?? Array(package.spine.indices.prefix(60))
        for index in indices where package.spine.indices.contains(index) {
            let chapter = try package.chapter(at: index)
            print("SECTION", index, chapter.text.length)
            if section != nil || chapter.text.length > 1800 {
                _ = try await move(to: Address(section: index), token: navigationID, reading: true)
                return
            }
        }
        throw CocoaError(.fileReadUnknown)
    }
}
