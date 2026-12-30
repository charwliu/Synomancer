import CoreGraphics
import Foundation

/// Resolve the document's initial layer configuration by object identity.
/// Names are display labels and need not be unique.
final class OptionalContent {
    private static let categories: Set<String> = ["View", "Print", "Zoom", "Export", "Language"]
    // Keep the same locale for the lifetime of cached page programs and text snapshots.
    static let applicationLanguage = Locale.preferredLanguages.first ?? Locale.current.identifier

    private var states = [ResourceDict: Bool]()
    private var ignored = Set<ResourceDict>()
    private var decisions = [ResourceDict: Bool]()
    private var remaining = 65536

    init(_ page: ResourcePage, printing: Bool, zoom: CGFloat, language: String = OptionalContent.applicationLanguage) throws {
        guard let catalog = page.catalog, let properties = dict(catalog, "OCProperties"),
              let groups = list(properties, "OCGs"), let config = dict(properties, "D")
        else { throw PDFUnsupported("optional content configuration") }
        let active = try intents(config)
        let base = try has(config, "BaseState") ? require(name(config, "BaseState")) : "ON"
        guard base == "ON" || base == "OFF" else { throw PDFUnsupported("layer base state") }
        for group in try dictionaries(groups) {
            guard name(group, "Type") == "OCG",
                  states.updateValue(base == "ON", forKey: group) == nil
            else { throw PDFUnsupported("layer definition") }
            if try intents(group).isDisjoint(with: active) { ignored.insert(group) }
        }
        var assigned = Set<ResourceDict>()
        for key in ["ON", "OFF"] where has(config, key) {
            for group in try dictionaries(require(list(config, key))) {
                guard states[group] != nil, assigned.insert(group).inserted else {
                    throw PDFUnsupported("conflicting layer state")
                }
                states[group] = key == "ON"
            }
        }
        if has(config, "AS") {
            try applyUsage(require(list(config, "AS")), event: printing ? "Print" : "View",
                           zoom: zoom, language: language)
        }
    }

    private func intents(_ item: ResourceDict) throws -> Set<String> {
        guard has(item, "Intent") else { return ["View"] }
        if let value = name(item, "Intent") { return [value] }
        let array = try require(list(item, "Intent"), "layer intent")
        let count = resourceCount(array)
        guard count <= remaining else { throw PDFUnsupported("layer intent count") }
        remaining -= count
        var values = Set<String>()
        for index in 0..<count {
            var raw: String?
            guard resourceName(array, index, &raw), let raw else { throw PDFUnsupported("layer intent name") }
            values.insert(raw)
        }
        return values
    }

    static func usesZoom(_ document: CGPDFDocument) -> Bool {
        guard let catalog = document.catalog.map(ResourceDict.borrowed), let properties = dict(catalog, "OCProperties"),
              let config = dict(properties, "D"), let rules = list(config, "AS") else { return false }
        for i in 0..<min(resourceCount(rules), 4096) {
            var rule: ResourceDict?
            guard resourceDictionary(rules, i, &rule), let rule, name(rule, "Event") == "View",
                  let keys = list(rule, "Category") else { continue }
            for j in 0..<min(resourceCount(keys), categories.count) {
                var key: String?
                if resourceName(keys, j, &key), let key, key == "Zoom" { return true }
            }
        }
        return false
    }

    private func matchesZoom(_ category: ResourceDict, zoom: CGFloat) throws -> Bool {
        func bound(_ key: String, default fallback: CGFloat) throws -> CGFloat {
            guard has(category, key) else { return fallback }
            var value: CGFloat = 0
            guard resourceNumber(category, key, &value), value.isFinite, value >= 0 else {
                throw PDFUnsupported("layer zoom bound")
            }
            return value
        }
        let lower = try bound("min", default: 0)
        let upper = try bound("max", default: .infinity)
        guard zoom.isFinite, zoom > 0, lower < upper else { throw PDFUnsupported("layer zoom range") }
        return zoom >= lower && zoom < upper
    }

    // ISO 32000-1 §8.11.4.4. Resolve exact matches over this rule's targets
    // before considering preferred regional variants, regardless of array order.
    private func languageStates(_ targets: [ResourceDict], language: String) throws -> [ResourceDict: Bool] {
        func parts(_ tag: String) -> [Substring] {
            tag.lowercased().split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "_" }
        }
        let requested = parts(language)
        var exact = Set<ResourceDict>()
        var matches = [ResourceDict: Bool]()
        for group in targets where !ignored.contains(group) {
            guard let usage = dict(group, "Usage"), has(usage, "Language") else { continue }
            let category = try require(dict(usage, "Language"), "layer language")
            let value = try require(string(category, "Lang", limit: 512), "layer language tag")
            let tag = parts(value)
            guard let primary = tag.first, primary.utf8.allSatisfy({ (97...122).contains($0) }),
                  tag.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } })
            else { throw PDFUnsupported("layer language tag") }
            let preferred = try has(category, "Preferred") ? require(name(category, "Preferred")) : "OFF"
            guard preferred == "ON" || preferred == "OFF" else { throw PDFUnsupported("layer language preference") }
            if tag == requested { exact.insert(group) }
            matches[group] = primary == requested.first && preferred == "ON"
        }
        if !exact.isEmpty {
            for group in matches.keys { matches[group] = exact.contains(group) }
        }
        return matches
    }

    private func applyUsage(_ applications: ResourceList, event: String, zoom: CGFloat, language: String) throws {
        var recommendations = [ResourceDict: Bool]()
        for rule in try dictionaries(applications) {
            let trigger = try require(name(rule, "Event"), "layer event")
            guard ["View", "Print", "Export"].contains(trigger) else { throw PDFUnsupported("layer event") }
            guard trigger == event else { continue }
            let categories = try require(list(rule, "Category"), "layer categories")
            let count = resourceCount(categories)
            guard (1...Self.categories.count).contains(count) else { throw PDFUnsupported("layer categories") }
            var keys = Set<String>()
            for i in 0..<count {
                var raw: String?
                guard resourceName(categories, i, &raw), let raw else { throw PDFUnsupported("layer category") }
                let key = raw
                guard Self.categories.contains(key), keys.insert(key).inserted else {
                    throw PDFUnsupported("layer category")
                }
            }
            // ISO 32000-1, table 103: an omitted target list affects no groups.
            guard has(rule, "OCGs") else { continue }
            let targets = try dictionaries(require(list(rule, "OCGs")))
            var languages = [ResourceDict: Bool]()
            if keys.remove("Language") != nil { languages = try languageStates(targets, language: language) }
            for group in targets {
                guard states[group] != nil else { throw PDFUnsupported("unknown usage layer") }
                guard !ignored.contains(group), has(group, "Usage") else { continue }
                let usage = try require(dict(group, "Usage"))
                var enabled = languages[group]
                for key in keys where has(usage, key) {
                    let category = try require(dict(usage, key))
                    if key == "Zoom" {
                        let matches = try matchesZoom(category, zoom: zoom)
                        enabled = (enabled ?? true) && matches
                        continue
                    }
                    let entry = key + "State"
                    guard has(category, entry) else { continue }
                    let value = try require(name(category, entry))
                    guard value == "ON" || value == "OFF" else { throw PDFUnsupported("layer usage state") }
                    enabled = (enabled ?? true) && value == "ON"
                }
                if let enabled { recommendations[group] = (recommendations[group] ?? true) && enabled }
            }
        }
        for (group, enabled) in recommendations { states[group] = enabled }
    }

    private func dictionaries(_ array: ResourceList) throws -> [ResourceDict] {
        let count = resourceCount(array)
        guard count <= 4096, count <= remaining else { throw PDFUnsupported("layer count") }
        remaining -= count
        return try (0..<count).map { i in
            var group: ResourceDict?
            guard resourceDictionary(array, i, &group), let group else { throw PDFUnsupported("layer reference") }
            return group
        }
    }

    // A nonmatching intent contributes no operand, even under Not or AllOff.
    private func state(_ group: ResourceDict) throws -> Bool? {
        if ignored.contains(group) { return nil }
        return try require(states[group], "unknown layer")
    }

    func visible(_ item: ResourceDict) throws -> Bool {
        if ignored.contains(item) { return true }
        if let value = states[item] ?? decisions[item] { return value }
        guard decisions.count < 4096, name(item, "Type") == "OCMD" else {
            throw PDFUnsupported("layer membership")
        }
        let result: Bool
        if has(item, "VE") {
            result = try expression(require(list(item, "VE")), depth: 0) ?? true
        } else {
            let members: [ResourceDict]
            if let group = dict(item, "OCGs") {
                members = [group]
            } else {
                members = try dictionaries(require(list(item, "OCGs")))
            }
            guard !members.isEmpty else { throw PDFUnsupported("empty layer membership") }
            let values = try members.compactMap(state)
            let policy = try has(item, "P") ? require(name(item, "P")) : "AnyOn"
            switch policy {
            case "AnyOn": result = values.isEmpty || values.contains(true)
            case "AnyOff": result = values.isEmpty || values.contains(false)
            case "AllOn": result = !values.contains(false)
            case "AllOff": result = !values.contains(true)
            default: throw PDFUnsupported("layer policy")
            }
        }
        decisions[item] = result
        return result
    }

    private func expression(_ array: ResourceList, depth: Int) throws -> Bool? {
        let count = resourceCount(array)
        var op: String?
        guard depth < 32, (2...4096).contains(count), count <= remaining,
              resourceName(array, 0, &op), let op else { throw PDFUnsupported("layer expression") }
        remaining -= count
        let operation = op
        guard operation == "And" || operation == "Or" || (operation == "Not" && count == 2) else {
            throw PDFUnsupported("layer operator")
        }
        var result: Bool?
        for i in 1..<count {
            var group: ResourceDict?
            var nested: ResourceList?
            let operand: Bool?
            if resourceDictionary(array, i, &group), let group {
                operand = try state(group)
            } else if resourceArray(array, i, &nested), let nested {
                operand = try expression(nested, depth: depth + 1)
            } else { throw PDFUnsupported("layer operand") }
            guard let value = operand else { continue }
            if operation == "Not" { return !value }
            result = operation == "And" ? (result ?? true) && value : (result ?? false) || value
        }
        return result
    }
}

/// Resolve only when a layer is referenced, and cache invalid configurations
/// too. A page may contain thousands of annotations sharing one configuration.
final class PageLayers {
    private let page: ResourcePage
    private let printing: Bool
    private let zoom: CGFloat
    private(set) var referenced = false
    private lazy var configuration = Result { try OptionalContent(page, printing: printing, zoom: zoom) }

    init(_ page: ResourcePage, printing: Bool = false, displayZoom: CGFloat? = nil) {
        zoom = printing ? 1 : displayZoom ?? 1
        self.page = page
        self.printing = printing
    }

    func visible(_ item: ResourceDict) throws -> Bool {
        referenced = true
        return try configuration.get().visible(item)
    }

    func allows(_ item: ResourceDict) throws -> Bool {
        guard has(item, "OC") else { return true }
        return try visible(require(dict(item, "OC"), "optional content reference"))
    }
}

extension Interpreter {
    func layerVisible(_ item: ResourceDict) throws -> Bool {
        let visible = try layers.visible(item)
        if !visible { suppressedLayers += 1 }
        return visible
    }
}

extension PageLayers {
    convenience init(_ page: CGPDFPage, printing: Bool = false, displayZoom: CGFloat? = nil) {
        self.init(.borrowed(page), printing: printing, displayZoom: displayZoom)
    }

    func allows(_ item: Dict) throws -> Bool { try allows(.borrowed(item)) }
}

extension OptionalContent {
    convenience init(_ page: CGPDFPage, printing: Bool, zoom: CGFloat, language: String = OptionalContent.applicationLanguage) throws {
        try self.init(.borrowed(page), printing: printing, zoom: zoom, language: language)
    }

    func visible(_ item: Dict) throws -> Bool { try visible(.borrowed(item)) }
}
