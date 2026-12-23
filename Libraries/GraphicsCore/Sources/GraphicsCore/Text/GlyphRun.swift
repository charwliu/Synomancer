/**
 * @file GlyphRun.swift
 * @brief 定义字形标识、书写方向、已定位字形、字形串以及带字体资源的文本绘制对象。
 */

/**
 * @brief 表示字体内部单个字形的无符号整数标识（GID）。
 */
public struct GlyphID: Hashable, Sendable {
    /// @brief 字体内的原始 32 位字形索引值。
    public let value: UInt32

    /**
     * @brief 使用原始字形索引值初始化字形标识。
     *
     * @param value 字体内的 32 位无符号字形索引值。
     */
    public init(_ value: UInt32) { self.value = value }
}

/**
 * @brief 描述字形串排版时采用的文本书写方向。
 */
public enum WritingOrientation: Sendable {
    /// @brief 水平书写方向（沿水平基线排布）。
    case horizontal
    /// @brief 竖排书写方向，列序自右向左推进。
    case verticalRightToLeft
    /// @brief 竖排书写方向，列序自左向右推进。
    case verticalLeftToRight
}

/**
 * @brief 表示字形串中已确定坐标位置、步进增量及可选局部变换的单个字形。
 */
public struct PositionedGlyph: Sendable {
    /// @brief 字形标识。
    public let id: GlyphID
    /// @brief 字形在字形串局部坐标系中的绘制原点位置（`position`）与排版步进向量（`advance`）。
    public let position, advance: Point2D
    /// @brief 可选的字形级附加仿射变换矩阵；为 `nil` 时不施加额外变换。
    public let transform: Affine2D?

    /**
     * @brief 初始化单个已定位的字形记录。
     *
     * @param id 字形标识。
     * @param position 字形在字形串局部坐标系中的绘制原点位置。
     * @param advance 字形的排版步进增量向量。
     * @param transform 可选的字形级仿射变换，默认为 `nil`。
     */
    public init(id: GlyphID, position: Point2D, advance: Point2D,
        transform: Affine2D? = nil) {
        self.id = id
        self.position = position
        self.advance = advance
        self.transform = transform
    }
}

/**
 * @brief 表示共享同一字体、字号、书写方向与坐标变换的一组已定位字形序列。
 */
public struct GlyphRun: Sendable {
    /// @brief 该字形串使用的字体标识。
    public let font: FontID
    /// @brief 字体字号（有限正数）。
    public let fontSize: Double
    /// @brief 按顺序排列的已定位字形列表。
    public let glyphs: [PositionedGlyph]
    /// @brief 字形串的书写方向。
    public let orientation: WritingOrientation
    /// @brief 将字形串局部坐标映射至用户坐标系的仿射变换矩阵。
    public let runToUser: Affine2D

    /**
     * @brief 校验参数合法性并构造一个字形串。
     *
     * @param font 使用的字体标识。
     * @param fontSize 字体字号，必须为有限正数。
     * @param glyphs 已定位字形序列，其位置、步进向量与可选变换均须合法且有限。
     * @param orientation 字形串的书写方向。
     * @param runToUser 从字形串局部空间到用户空间的仿射变换矩阵。
     * @throws FontError.invalidRun 当字号非有限正数，或变换矩阵、字形位置/步进校验失败时抛出。
     */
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

/**
 * @brief 不可变的文本绘制对象，持有已定位的字形串、字体资源和可选的源文本映射。
 */
public struct TextBlob: Sendable {
    /// @brief 组成该文本绘制对象的字形串列表。
    public let runs: [GlyphRun]
    /// @brief 用于解析所有字形串字体标识的不可变字体资源。
    public let fonts: any FontResources
    /// @brief 可选的源文本与字形之间的双向映射；仅用于绘制时该映射为 `nil`。
    public let mapping: TextMapping?

    /**
     * @brief 使用完整的文本映射与字体资源构造支持文本查询与渲染的文本绘制对象。
     *
     * @param mapping 包含字形串、文本覆盖范围、簇与插入点信息的文本映射。
     * @param fonts 包含所有字形串所用字体的资源集合。
     * @throws FontError.wrongScope 当字体作用域不一致时抛出。
     * @throws FontError.invalidResource 当字体资源缺少所需字体或解析出的字体标识不匹配时抛出。
     */
    public init(mapping: TextMapping, fonts: any FontResources) throws {
        try Self.validate(mapping.runs, fonts: fonts)
        self.runs = mapping.runs
        self.mapping = mapping
        self.fonts = fonts
    }

    /**
     * @brief 构造仅用于渲染绘制、不包含源文本索引映射的文本绘制对象。
     *
     * @param runs 待渲染的字形串列表。
     * @param fonts 包含所有字形串所用字体的资源集合。
     * @throws FontError.wrongScope 当字体作用域不一致时抛出。
     * @throws FontError.invalidResource 当字体资源缺少所需字体或解析出的字体标识不匹配时抛出。
     */
    public init(drawingOnly runs: [GlyphRun], fonts: any FontResources) throws {
        try Self.validate(runs, fonts: fonts)
        self.runs = runs
        self.mapping = nil
        self.fonts = fonts
    }

    /**
     * @brief 校验字形串引用的全部字体均处于同一作用域且可在字体资源中正确解析。
     *
     * @param runs 待校验的字形串列表。
     * @param fonts 供字形串查询字体的资源集合。
     * @throws FontError.wrongScope 当字形串使用的字体或资源集合中的可用字体跨作用域混用时抛出。
     * @throws FontError.invalidResource 当字体资源缺失所需字体或返回的字体面标识不匹配时抛出。
     */
    private static func validate(_ runs: [GlyphRun], fonts: any FontResources) throws {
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
