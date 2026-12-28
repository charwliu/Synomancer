import CoreGraphics

/// Resolve the document's initial layer configuration by object identity.
/// Names are display labels and need not be unique.
final class OptionalContent {
    private var states = [Dict: Bool]()
    private var decisions = [Dict: Bool]()
    private var remaining = 65536

    init(_ page: CGPDFPage, printing: Bool) throws {
        guard let catalog = page.document?.catalog, let properties = dict(catalog, "OCProperties"),
              let groups = list(properties, "OCGs"), let config = dict(properties, "D"),
              !has(config, "Intent") || name(config, "Intent") == "View"
        else { throw PDFUnsupported("optional content configuration") }
        let base = try has(config, "BaseState") ? require(name(config, "BaseState")) : "ON"
        guard base == "ON" || base == "OFF" else { throw PDFUnsupported("layer base state") }
        for group in try dictionaries(groups) {
            guard name(group, "Type") == "OCG",
                  !has(group, "Intent") || name(group, "Intent") == "View",
                  states.updateValue(base == "ON", forKey: group) == nil
            else { throw PDFUnsupported("layer definition") }
        }
        var assigned = Set<Dict>()
        for key in ["ON", "OFF"] where has(config, key) {
            for group in try dictionaries(require(list(config, key))) {
                guard states[group] != nil, assigned.insert(group).inserted else {
                    throw PDFUnsupported("conflicting layer state")
                }
                states[group] = key == "ON"
            }
        }
        if has(config, "AS") {
            try applyUsage(require(list(config, "AS")), event: printing ? "Print" : "View")
        }
    }

    private func applyUsage(_ applications: List, event: String) throws {
        for rule in try dictionaries(applications) {
            let trigger = try require(name(rule, "Event"), "layer event")
            guard ["View", "Print", "Export"].contains(trigger) else { throw PDFUnsupported("layer event") }
            guard trigger == event else { continue }
            let categories = try require(list(rule, "Category"), "layer categories")
            let count = CGPDFArrayGetCount(categories)
            guard (1...2).contains(count) else { throw PDFUnsupported("layer categories") }
            var keys = Set<String>()
            for i in 0..<count {
                var raw: UnsafePointer<CChar>?
                guard CGPDFArrayGetName(categories, i, &raw), let raw else { throw PDFUnsupported("layer category") }
                let key = String(cString: raw)
                guard (key == "View" || key == "Print"), keys.insert(key).inserted else {
                    throw PDFUnsupported("layer category")
                }
            }
            let targets: [Dict]
            if has(rule, "OCGs") {
                targets = try dictionaries(require(list(rule, "OCGs")))
            } else {
                guard states.count <= remaining else { throw PDFUnsupported("layer usage budget") }
                remaining -= states.count
                targets = Array(states.keys)
            }
            for group in targets {
                guard states[group] != nil else { throw PDFUnsupported("unknown usage layer") }
                guard has(group, "Usage") else { continue }
                let usage = try require(dict(group, "Usage"))
                var enabled: Bool?
                for key in keys where has(usage, key) {
                    let category = try require(dict(usage, key))
                    let entry = key + "State"
                    guard has(category, entry) else { continue }
                    let value = try require(name(category, entry))
                    guard value == "ON" || value == "OFF" else { throw PDFUnsupported("layer usage state") }
                    enabled = (enabled ?? true) && value == "ON"
                }
                if let enabled { states[group] = enabled }
            }
        }
    }

    private func dictionaries(_ array: List) throws -> [Dict] {
        let count = CGPDFArrayGetCount(array)
        guard count <= 4096, count <= remaining else { throw PDFUnsupported("layer count") }
        remaining -= count
        return try (0..<count).map { i in
            var group: Dict?
            guard CGPDFArrayGetDictionary(array, i, &group), let group else { throw PDFUnsupported("layer reference") }
            return group
        }
    }

    private func state(_ group: Dict) throws -> Bool {
        try require(states[group], "unknown layer")
    }

    func visible(_ item: Dict) throws -> Bool {
        if let value = states[item] ?? decisions[item] { return value }
        guard decisions.count < 4096, name(item, "Type") == "OCMD" else {
            throw PDFUnsupported("layer membership")
        }
        let result: Bool
        if has(item, "VE") {
            result = try expression(require(list(item, "VE")), depth: 0)
        } else {
            let values: [Bool]
            if let group = dict(item, "OCGs") {
                values = [try state(group)]
            } else {
                values = try dictionaries(require(list(item, "OCGs"))).map(state)
            }
            guard !values.isEmpty else { throw PDFUnsupported("empty layer membership") }
            let policy = try has(item, "P") ? require(name(item, "P")) : "AnyOn"
            switch policy {
            case "AnyOn": result = values.contains(true)
            case "AnyOff": result = values.contains(false)
            case "AllOn": result = !values.contains(false)
            case "AllOff": result = !values.contains(true)
            default: throw PDFUnsupported("layer policy")
            }
        }
        decisions[item] = result
        return result
    }

    private func expression(_ array: List, depth: Int) throws -> Bool {
        let count = CGPDFArrayGetCount(array)
        var op: UnsafePointer<CChar>?
        guard depth < 32, (2...4096).contains(count), count <= remaining,
              CGPDFArrayGetName(array, 0, &op), let op else { throw PDFUnsupported("layer expression") }
        remaining -= count
        let operation = String(cString: op)
        guard operation == "And" || operation == "Or" || (operation == "Not" && count == 2) else {
            throw PDFUnsupported("layer operator")
        }
        var result = operation == "And"
        for i in 1..<count {
            var group: Dict?
            var nested: List?
            let value: Bool
            if CGPDFArrayGetDictionary(array, i, &group), let group {
                value = try state(group)
            } else if CGPDFArrayGetArray(array, i, &nested), let nested {
                value = try expression(nested, depth: depth + 1)
            } else { throw PDFUnsupported("layer operand") }
            if operation == "Not" { return !value }
            result = operation == "And" ? result && value : result || value
        }
        return result
    }
}

/// Resolve only when a layer is referenced, and cache invalid configurations
/// too. A page may contain thousands of annotations sharing one configuration.
final class PageLayers {
    private let page: CGPDFPage
    private let printing: Bool
    private(set) var referenced = false
    private lazy var configuration = Result { try OptionalContent(page, printing: printing) }

    init(_ page: CGPDFPage, printing: Bool = false) {
        self.page = page
        self.printing = printing
    }

    func visible(_ item: Dict) throws -> Bool {
        referenced = true
        return try configuration.get().visible(item)
    }

    func allows(_ item: Dict) throws -> Bool {
        guard has(item, "OC") else { return true }
        return try visible(require(dict(item, "OC"), "optional content reference"))
    }
}

extension Interpreter {
    func layerVisible(_ item: Dict) throws -> Bool {
        let visible = try layers.visible(item)
        if !visible { suppressedLayers += 1 }
        return visible
    }
}
