public enum PublicationReadError: Error, Equatable {
    case invalidArchive
    case invalidPackage
    case protectedBook
    case resourceLimit
}


/// A point in a character-data chunk, counted in UTF-16 per EPUB CFI.
/// https://idpf.org/epub/linking/cfi/epub-cfi-20170105.html
public struct EBookPoint: Equatable, Sendable {
    public let path: [Int]
    public let offset: Int
    public init(path: [Int], offset: Int) {
        self.path = path
        self.offset = offset
    }
}
