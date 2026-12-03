import Foundation

struct ReaderWebAppearance: Codable, Equatable, Sendable {
    enum Theme: String, Codable, Sendable { case light, paper, dark }
    enum Flow: String, Codable, Sendable { case paginated, scrolled }
    enum Font: String, Codable, Sendable { case publication, serif, sansSerif }
    enum LineSpacing: String, Codable, Sendable { case publication, compact, regular, relaxed }
    enum LetterSpacing: String, Codable, Sendable { case publication, tight, regular, wide }
    enum Margins: String, Codable, Sendable { case publication, narrow, regular, wide }
    enum Columns: String, Codable, Sendable { case automatic, single, double }
    enum FixedZoom: String, Codable, Sendable { case fitPage, fitWidth, actualSize }
    enum PageTurnEffect: String, Codable, Sendable { case curl, instant }

    var theme: Theme = .light
    var flow: Flow = .paginated
    var font: Font = .publication
    var textSize = 100
    var lineSpacing: LineSpacing = .publication
    var letterSpacing: LetterSpacing = .publication
    var margins: Margins = .publication
    var columns: Columns = .automatic
    var fixedZoom: FixedZoom = .fitPage
    var pageTurnEffect: PageTurnEffect?

    static let textSizes = 70...220

    mutating func restorePublicationTypography() {
        font = .publication
        textSize = 100
        lineSpacing = .publication
        letterSpacing = .publication
        margins = .publication
        columns = .automatic
    }
}
