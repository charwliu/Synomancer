import GraphicsCore
import Foundation

public struct PDFAnnotationTextIconType: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let comment = Self(rawValue: "/Comment")
    public static let key = Self(rawValue: "/Key")
    public static let note = Self(rawValue: "/Note")
    public static let help = Self(rawValue: "/Help")
    public static let newParagraph = Self(rawValue: "/NewParagraph")
    public static let paragraph = Self(rawValue: "/Paragraph")
    public static let insert = Self(rawValue: "/Insert")
}

public enum PDFTextAnnotationIconType: Int, CaseIterable, Sendable {
    case comment, key, note, help, newParagraph, paragraph, insert

    private static let names: [PDFAnnotationTextIconType] = [
        .comment, .key, .note, .help, .newParagraph, .paragraph, .insert
    ]
    var token: String { Self.names[rawValue].rawValue }

    public init?(name: String) {
        let token = name.hasPrefix("/") ? name : "/" + name
        guard let index = Self.names.firstIndex(where: { $0.rawValue == token }) else { return nil }
        self.init(rawValue: index)
    }

    // The caller sets the fill color and opacity. Use paths so that authored
    // and synthesized appearances share geometry without a font resource.
    func appearance(in box: Rect2D) throws -> String {
        let path: String
        switch self {
        case .note:
            path = "1 1 14 14 re B 4 5 m 12 5 l 4 8 m 12 8 l 4 11 m 12 11 l S"
        case .comment:
            path = """
            1 5 m 1 14 l 15 14 l 15 5 l 8 5 l 4 1 l 4 5 l h B
            4 11 m 12 11 l 4 8 m 10 8 l S
            """
        case .key:
            path = """
            8 10 m 8 12.2 6.5 14 4.5 14 c .1 14 .1 6 4.5 6 c 5.5 6 6 6.5 7 7 c
            13 1 l 15 3 l 14 4 l 15 5 l 13 7 l 12 6 l h B 3.5 10 1.6 1.6 re S
            """
        case .help:
            path = """
            8 1 m 17.33 1 17.33 15 8 15 c -1.33 15 -1.33 1 8 1 c h B
            1.5 w 5.5 10 m 5.5 13.5 11 13.5 10.5 10 c 10 8 8 8 8 6 c S 8 4 m 8 3.9 l S
            """
        case .newParagraph, .paragraph:
            let arrow = self == .newParagraph ? "2 5 m 6 5 l 4 7 m 6 5 l 4 3 l S" : ""
            path = """
            1 1 14 14 re B 1.2 w 12.5 12 m 7 12 l 3.5 12 3.5 8 7 8 c 8 8 l S
            8 12 m 8 4 l 11 12 m 11 4 l S \(arrow)
            """
        case .insert:
            path = "1 3 m 8 14 l 15 3 l 12 3 l 8 9 l 4 3 l h B"
        }
        return try """
        q \(numberString(box.width / 16)) 0 0 \(numberString(box.height / 16)) \(pointString(box.origin)) cm
        [] 0 d 1 w 1 J 1 j 0 G \(path) Q

        """
    }
}
