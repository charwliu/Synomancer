public struct GlyphID: Hashable, Sendable {
    public let value: UInt32
    public init(_ value: UInt32) { self.value = value }
}

public enum WritingOrientation: Sendable { case horizontal, verticalRightToLeft, verticalLeftToRight }
public struct PositionedGlyph: Sendable {
    public let id: GlyphID
    public let position, advance: Point2D
    public let transform: Affine2D?
    public init(id: GlyphID, position: Point2D, advance: Point2D,
        transform: Affine2D? = nil) {
        self.id = id
        self.position = position
        self.advance = advance
        self.transform = transform
    }
}

public struct GlyphRun: Sendable {
    public let font: FontID
    public let fontSize: Double
    public let glyphs: [PositionedGlyph]
    public let orientation: WritingOrientation
    public let runToUser: Affine2D
    public init(font: FontID, fontSize: Double, glyphs: [PositionedGlyph],
        orientation: WritingOrientation, runToUser: Affine2D) throws {
        guard fontSize.isFinite, fontSize > 0 else { throw FontError.invalidRun }
        do {
            _ = try runToUser.checked()
            for glyph in glyphs {
                try glyph.position.validate()
                try glyph.advance.validate()
                _ = try glyph.transform?.checked()
            }
        } catch { throw FontError.invalidRun }
        self.font = font
        self.fontSize = fontSize
        self.glyphs = glyphs
        self.orientation = orientation
        self.runToUser = runToUser
    }
}

public struct TextSnapshot: Sendable {
    public let runs: [GlyphRun]
    public let fonts: any FontSnapshot
    public let mapping: TextMapping?
    public init(mapping: TextMapping, fonts: any FontSnapshot) throws {
        try Self.validate(mapping.runs, fonts: fonts)
        self.runs = mapping.runs
        self.mapping = mapping
        self.fonts = fonts
    }
    public init(drawingOnly runs: [GlyphRun], fonts: any FontSnapshot) throws {
        try Self.validate(runs, fonts: fonts)
        self.runs = runs
        self.mapping = nil
        self.fonts = fonts
    }

    private static func validate(_ runs: [GlyphRun], fonts: any FontSnapshot) throws {
        let available = fonts.fonts
        let used = Set(runs.map(\.font))
        if let scope = used.first?.scope {
            guard used.allSatisfy({ $0.scope == scope }), available.allSatisfy({ $0.scope == scope })
            else { throw FontError.wrongScope }
        }
        for id in used {
            guard available.contains(id), try fonts.face(id).id == id else { throw FontError.invalidResource }
        }
    }
}
