import Foundation

/// Pairs adjacent linear pages in spine order while keeping authored left/right assignments.
struct ReaderEPUBSpread: Equatable {
    enum Side: Equatable { case left, right, center }

    struct Item {
        let section: Int
        var side: Side?
        var permitsSpread = true
        var fixed = true
        var cover = false
    }

    let left: Int?
    let right: Int?
    let joinsArtwork: Bool

    var sections: [Int] { [left, right].compactMap { $0 }.sorted() }

    static func side(for properties: Set<String>) -> Side? {
        if !properties.isDisjoint(with: ["page-spread-center", "rendition:page-spread-center"]) { return .center }
        if !properties.isDisjoint(with: ["page-spread-left", "rendition:page-spread-left", "facing-page-left"]) { return .left }
        if !properties.isDisjoint(with: ["page-spread-right", "rendition:page-spread-right", "facing-page-right"]) { return .right }
        return nil
    }

    static func plan(_ items: [Item], rightToLeft: Bool) -> [Int: ReaderEPUBSpread] {
        var result: [Int: ReaderEPUBSpread] = [:]
        let leading: Side = rightToLeft ? .right : .left
        let trailing: Side = rightToLeft ? .left : .right
        var pending: Item?
        func record(_ first: Item?, _ second: Item?) {
            let spread = ReaderEPUBSpread(left: (rightToLeft ? second : first)?.section,
                                          right: (rightToLeft ? first : second)?.section,
                                          joinsArtwork: first?.side == leading && second?.side == trailing)
            for section in spread.sections { result[section] = spread }
        }
        for item in items {
            guard item.fixed, item.permitsSpread, !item.cover, item.side != .center else {
                if let previous = pending { record(previous, nil) }
                pending = nil
                continue
            }
            if item.side == leading {
                if let previous = pending { record(previous, nil) }
                pending = item
            } else if let previous = pending {
                record(previous, item)
                pending = nil
            } else if item.side == trailing {
                record(nil, item)
            } else {
                pending = item
            }
        }
        if let pending { record(pending, nil) }
        return result
    }
}

/// Positions each original page separately and applies a common scale to the spread.
struct ReaderEPUBSpreadGeometry {
    struct Slot {
        let section: Int
        let rect: CGRect
    }

    let slots: [Slot]
    let canvas: CGSize
    let scale: CGFloat
    let seam: CGFloat?
    let viewport: CGSize
    let focusedBounds: CGRect?
    let focusedMagnification: CGFloat?

    init?(spread: ReaderEPUBSpread, dimensions: [Int: CGSize], viewport: CGSize, zoom: ReaderWebAppearance.FixedZoom,
          magnification: CGFloat = 1, regions: [Int: CGRect]? = nil) {
        let left = spread.left.flatMap { dimensions[$0] }
        let right = spread.right.flatMap { dimensions[$0] }
        guard let leftSize = left ?? right, let rightSize = right ?? left else { return nil }
        self.viewport = viewport
        let gutter: CGFloat = spread.joinsArtwork ? 0 : 12
        let width = leftSize.width + rightSize.width
        let height = max(leftSize.height, rightSize.height)
        let fitWidth = max(1, viewport.width - gutter) / width
        let preset = switch zoom {
        case .fitPage: min(fitWidth, viewport.height / height)
        case .fitWidth: fitWidth
        case .actualSize: CGFloat(1)
        }
        let focus: CGRect?
        if let regions {
            guard spread.joinsArtwork, let left = spread.left, let right = spread.right,
                  let leftRegion = regions[left], let rightRegion = regions[right] else { return nil }
            let leftBounds = CGRect(x: leftRegion.minX * leftSize.width, y: leftRegion.minY * leftSize.height,
                                    width: leftRegion.width * leftSize.width, height: leftRegion.height * leftSize.height)
            let rightBounds = CGRect(x: leftSize.width + rightRegion.minX * rightSize.width, y: rightRegion.minY * rightSize.height,
                                     width: rightRegion.width * rightSize.width, height: rightRegion.height * rightSize.height)
            focus = leftBounds.union(rightBounds)
        } else {
            focus = nil
        }
        let scale = focus.map { min(preset * 8, viewport.width / $0.width, viewport.height / $0.height) } ?? preset * magnification
        self.scale = scale
        let spreadWidth = width * scale + gutter
        let spreadHeight = height * scale
        canvas = CGSize(width: max(viewport.width, spreadWidth), height: max(viewport.height, spreadHeight))
        let x = (canvas.width - spreadWidth) / 2
        let y = (canvas.height - spreadHeight) / 2
        let boundary = x + leftSize.width * scale
        var slots: [Slot] = []
        if let section = spread.left, let left {
            slots.append(Slot(section: section, rect: CGRect(x: x, y: y, width: left.width * scale, height: left.height * scale)))
        }
        if let section = spread.right, let right {
            slots.append(Slot(section: section, rect: CGRect(x: boundary + gutter, y: y,
                                                             width: right.width * scale, height: right.height * scale)))
        }
        self.slots = slots
        seam = spread.joinsArtwork ? boundary : nil
        focusedBounds = focus.map {
            CGRect(x: x + $0.minX * scale, y: y + $0.minY * scale, width: $0.width * scale, height: $0.height * scale)
        }
        focusedMagnification = focus.map { _ in scale / preset }
    }

    func rect(for section: Int) -> CGRect? { slots.first { $0.section == section }?.rect }

    func page(at point: CGPoint) -> (section: Int, point: ReaderPagePoint)? {
        guard seam != point.x, let slot = slots.first(where: { $0.rect.contains(point) }) else { return nil }
        return (slot.section, ReaderPagePoint(x: (point.x - slot.rect.minX) / slot.rect.width,
                                             y: (point.y - slot.rect.minY) / slot.rect.height))
    }

    func focus(in visible: CGRect, preferredSection: Int) -> (section: Int, point: ReaderPagePoint)? {
        guard !visible.isEmpty else { return nil }
        if let center = page(at: CGPoint(x: visible.midX, y: visible.midY)) { return center }
        let sections = [preferredSection] + slots.map(\.section).filter { $0 != preferredSection }
        for section in sections {
            guard let rect = rect(for: section) else { continue }
            let exposed = rect.intersection(visible)
            guard !exposed.isEmpty else { continue }
            return (section, ReaderPagePoint(x: (exposed.midX - rect.minX) / rect.width,
                                              y: (exposed.midY - rect.minY) / rect.height))
        }
        return nil
    }

    func panOffset(for section: Int, point: ReaderPagePoint, at viewportPoint: CGPoint) -> CGPoint? {
        guard let rect = rect(for: section) else { return nil }
        return Self.panOffset(for: rect, point: point, canvas: canvas, viewport: viewport, at: viewportPoint)
    }

    var focusedPanOffset: CGPoint? {
        focusedBounds.map {
            Self.panOffset(for: $0, point: .init(x: 0.5, y: 0.5), canvas: canvas, viewport: viewport,
                           at: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
        }
    }

    static func panOffset(for rect: CGRect, point: ReaderPagePoint, canvas: CGSize, viewport: CGSize,
                          at viewportPoint: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, canvas.width - viewport.width), max(0, rect.minX + rect.width * point.x - viewportPoint.x)),
                y: min(max(0, canvas.height - viewport.height), max(0, rect.minY + rect.height * point.y - viewportPoint.y)))
    }
}

struct ReaderEPUBSpreadRegion: Equatable {
    let plan: ReaderEPUBSpread
    let regions: [Int: CGRect]
}

struct ReaderEPUBFixedSpread {
    let plan: ReaderEPUBSpread
    let geometry: ReaderEPUBSpreadGeometry
    let layouts: [Int: ReaderEPUBLayout]

    init?(plan: ReaderEPUBSpread, chapters: [ReaderEPUBChapter], package: any ReaderReflowPublication,
          configuration: ReaderEPUBLayout.Configuration, regions: [Int: CGRect]? = nil) throws {
        var dimensions: [Int: CGSize] = [:]
        for chapter in chapters {
            guard let size = try ReaderEPUBLayout.fixedDimensions(chapter, in: package, viewport: configuration.viewport) else { return nil }
            dimensions[chapter.spineIndex] = size
        }
        guard plan.sections.allSatisfy({ dimensions[$0] != nil }),
              let geometry = ReaderEPUBSpreadGeometry(spread: plan, dimensions: dimensions, viewport: configuration.viewport,
                                                     zoom: configuration.appearance.fixedZoom,
                                                     magnification: configuration.fixedMagnification, regions: regions) else { return nil }
        self.plan = plan
        self.geometry = geometry
        var layouts: [Int: ReaderEPUBLayout] = [:]
        for chapter in chapters {
            guard let rect = geometry.rect(for: chapter.spineIndex) else { continue }
            var settings = configuration
            settings.viewport = rect.size
            settings.fixedScale = geometry.scale
            settings.fixedDocumentViewport = configuration.viewport
            layouts[chapter.spineIndex] = try ReaderEPUBLayout(package: package, chapter: chapter, configuration: settings)
        }
        self.layouts = layouts
    }
}

extension ReaderReflowPublication {
    func kindleFixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: ReaderEPUBSpread] {
        guard supportsFixedSpreads,
              columns == .double || (columns == .automatic && viewport.width >= 680 && viewport.width > viewport.height)
        else { return [:] }
        let linear = spine.indices.filter { spine[$0].isLinear }
        return ReaderEPUBSpread.plan(linear.map { index in
            let side = ReaderEPUBSpread.side(for: spine[index].properties)
            return .init(section: index, side: side, cover: index == linear.first && side == nil)
        }, rightToLeft: readingDirection == "rtl")
    }

    func fixedSection(for location: ReaderLocation, revision: String) -> Int? {
        guard let point = location.pagePoint, (0...1).contains(point.x), (0...1).contains(point.y),
              let spineID = location.spineID, location.publicationRevision == nil || location.publicationRevision == revision else { return nil }
        return spine.firstIndex { item in
            item.fixedLocationID == spineID && location.resource == contentResource(for: item)?.reference?.path
        }
    }
}

extension ReaderEPUBPackage {
    func fixedSpreads(viewport: CGSize, columns: ReaderWebAppearance.Columns) -> [Int: ReaderEPUBSpread] {
        guard columns != .single else { return [:] }
        let landscape = viewport.width > viewport.height
        let automatic = landscape && viewport.width >= 680
        let linear = spine.indices.filter { spine[$0].isLinear }
        let coverPaths = Set(coverReferences.map(\.path))
        return ReaderEPUBSpread.plan(linear.map { index in
            let item = spine[index]
            let media = contentResource(for: item)
            let side = ReaderEPUBSpread.side(for: item.properties)
            let permits: Bool
            let override = ["none", "both", "landscape", "portrait", "auto"].first { item.properties.contains("rendition:spread-\($0)") }
            switch override ?? spread {
            case "none": permits = false
            case "landscape": permits = landscape
            case "portrait": permits = !landscape
            case "both": permits = true
            default: permits = columns == .double || automatic
            }
            let cover = media?.properties.contains("cover-image") == true ||
                media?.reference.map { coverPaths.contains($0.path) } == true ||
                item.resource.reference.map { coverPaths.contains($0.path) } == true ||
                (index == linear.first && side == nil)
            return ReaderEPUBSpread.Item(section: index, side: side, permitsSpread: permits,
                                         fixed: isFixedPage(item), cover: cover)
        }, rightToLeft: readingDirection == "rtl")
    }
}
