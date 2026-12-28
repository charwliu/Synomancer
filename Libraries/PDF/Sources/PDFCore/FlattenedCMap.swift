import Foundation
import PDFObjectStore

extension PDFObjectStore {
    /// Some readers resolve usecmap only against installed maps. Give edited
    /// fonts standalone maps and leave the original shared resources intact.
    func flattenedCMaps(_ page: Int, runs: [CorrectionIndex.Run]) throws -> [String: Data] {
        let selected = runs.filter { $0.font.inheritedUnicode || $0.font.cidEncoding?.inherited == true }
        guard !selected.isEmpty else { return [:] }
        var ancestor = try require(object(pages[page - 1]).dictionary)
        var depth = 0
        while ancestor["Resources"] == nil, let parent = ancestor["Parent"] {
            depth += 1
            guard depth < 64 else { throw PDFUnsupported("font resource depth") }
            ancestor = try dictionary(parent)
        }
        let resources = try dictionary(require(ancestor["Resources"]))
        let fonts = try dictionary(require(resources["Font"]))
        var replacements = [String: Data]()
        for run in selected where replacements[run.resource] == nil {
            let fields = try dictionary(require(fonts[run.resource]))
            var patch = [String: Data]()
            if run.font.cidEncoding?.inherited == true {
                patch["Encoding"] = try standaloneMap(run.font, unicode: false)
            }
            if run.font.inheritedUnicode {
                patch["ToUnicode"] = try standaloneMap(run.font, unicode: true)
            }
            let ref = try allocate()
            try replace(ref, with: Self.encode(fields, replacing: patch))
            replacements[run.resource] = Data(ref.token.utf8)
        }
        let updated = try Self.encode(fonts, replacing: replacements)
        return ["Resources": try Self.encode(resources, replacing: ["Font": updated])]
    }

    private func standaloneMap(_ font: PageFont, unicode: Bool) throws -> Data {
        let ref = try allocate()
        let name = "SynomancerMap" + ref.token.prefix { $0.isNumber }
        let info = unicode ? "<< /Registry (Adobe) /Ordering (UCS) /Supplement 0 >>" : font.systemInfo
        let mode = font.verticalMetrics == nil ? 0 : 1
        var body = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo \(info) def
        /CMapName /\(name) def
        /CMapType \(unicode ? 2 : 1) def
        /WMode \(mode) def

        """
        func emit<T>(_ op: String, _ entries: [T], line: (T) -> String) throws {
            for start in stride(from: 0, to: entries.count, by: 100) {
                try Task.checkCancellation()
                let block = entries[start...].prefix(100)
                body += "\(block.count) begin\(op)\n"
                for item in block { body += line(item) + "\n" }
                body += "end\(op)\n"
                guard body.utf8.count <= 4 << 20 else { throw PDFUnsupported("flattened CMap size") }
            }
        }
        let spaces = font.cidEncoding?.spaces ?? [0...(font.simple ? 255 : 65535)]
        try emit("codespacerange", spaces) {
            "<\(font.encodedHex($0.lowerBound))> <\(font.encodedHex($0.upperBound))>"
        }
        if unicode {
            let values = try require(font.unicode)
            try emit("bfchar", values.sorted { $0.key < $1.key }) { code, value in
                let hex = value.utf16.map { String(format: "%04X", $0) }.joined()
                return "<\(font.encodedHex(code))> <\(hex)>"
            }
        } else {
            let encoding = try require(font.cidEncoding)
            let overrides = encoding.cids.sorted { $0.key < $1.key }
            if encoding.identity {
                // Split the implicit identity range around the explicit overrides.
                var gaps = [ClosedRange<Int>]()
                var next = 0
                for (code, _) in overrides {
                    if next < code { gaps.append(next...(code - 1)) }
                    next = code + 1
                }
                if next <= 65535 { gaps.append(next...65535) }
                try emit("cidrange", gaps) {
                    "<\(font.encodedHex($0.lowerBound))> <\(font.encodedHex($0.upperBound))> \($0.lowerBound)"
                }
            }
            try emit("cidchar", overrides) { code, cid in
                "<\(font.encodedHex(code))> \(cid)"
            }
        }
        body += "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
        let fields = unicode ? "" : "/Type /CMap /CMapName /\(name) /CIDSystemInfo \(info) /WMode \(mode)"
        let stream = "<< \(fields) /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        try replace(ref, with: Data(stream.utf8))
        return Data(ref.token.utf8)
    }
}
