import Foundation
import CSS

extension SVGDocument {
    // Resolve only package-relative keys. No URL loading or filesystem normalization.
    private func styleKey(base: String, reference: String) throws -> String {
        for part in [base, reference] {
            guard part.utf8.count <= 4096 else { throw SVGError.limitExceeded }
            guard !part.isEmpty, !part.hasPrefix("/"), !part.contains("\\"),
                  !part.contains(":"), !part.contains("?"), !part.contains("#"),
                  !part.contains("%"), part.unicodeScalars.allSatisfy({ $0.value >= 32 }) else {
                throw SVGError.forbiddenResource
            }
        }
        var path: [Substring] = []
        for part in base.split(separator: "/").dropLast() + reference.split(separator: "/") {
            switch part {
            case ".": continue
            case "..":
                guard path.popLast() != nil else { throw SVGError.forbiddenResource }
            default: path.append(part)
            }
        }
        guard !path.isEmpty else { throw SVGError.forbiddenResource }
        return path.joined(separator: "/")
    }

    func resolvedSheets(_ sheets: [CSSSheet], resources: [String: SVGResource]) throws -> [CSSSheet] {
        var cache: [String: CSSSheet] = [:]
        var remaining = limits.inputBytes
        var imports = min(limits.visits, 256)
        return try sheets.map { sheet in
            guard !sheet.imports.isEmpty else { return sheet }
            return try sheet.expandingImports { base, reference in
                guard imports > 0 else { throw SVGError.limitExceeded }
                imports -= 1
                let key = try styleKey(base: base, reference: reference)
                guard let resource = resources[key] else { throw SVGError.missingResource(key) }
                guard resource.bytes.count <= remaining else { throw SVGError.limitExceeded }
                remaining -= resource.bytes.count
                if let cached = cache[key] { return cached }
                guard let text = String(data: resource.bytes, encoding: .utf8) else { throw SVGError.invalidDocument }
                let child = try CSSSheet(text, source: key)
                cache[key] = child
                return child
            }
        }
    }
}
