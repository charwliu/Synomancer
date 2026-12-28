extension SceneBuilder {
    private static let textReferenceTargets = renderableElements.union([
        "altGlyph", "altGlyphDef", "altGlyphItem", "clipPath", "color-profile", "cursor", "defs", "desc",
        "filter", "font", "font-face", "font-face-format", "font-face-name", "font-face-src", "font-face-uri",
        "glyph", "glyphRef", "hkern", "linearGradient", "marker", "mask", "metadata", "missing-glyph", "mpath",
        "pattern", "radialGradient", "stop", "style", "symbol", "textPath", "title", "tref", "tspan", "view", "vkern",
        "feBlend", "feColorMatrix", "feComponentTransfer", "feComposite", "feConvolveMatrix", "feDiffuseLighting",
        "feDisplacementMap", "feDistantLight", "feDropShadow", "feFlood", "feFuncA", "feFuncB", "feFuncG", "feFuncR",
        "feGaussianBlur", "feImage", "feMerge", "feMergeNode", "feMorphology", "feOffset", "fePointLight",
        "feSpecularLighting", "feSpotLight", "feTile", "feTurbulence"
    ])

    func referencedText(from id: Int) throws -> String? {
        guard let href = document.nodes[id].href, let reference = SVGTextReference(href) else { return nil }
        let source: SVGDocument
        if let file = reference.file {
            let key = try SVGDocument.resourceKey(base: document.base(for: id), reference: file)
            guard let other = try suppliedSVGDocument(key) else { return nil }
            source = other
        } else {
            guard document.ids[reference.fragment] != id else { return nil }
            source = document
        }
        if source.ids[reference.fragment] == nil, let literal = source.foreignText[reference.fragment] {
            try gradients.charge(literal.utf8.count)
            return literal.isEmpty ? nil : literal
        }
        guard let target = source.ids[reference.fragment],
              Self.textReferenceTargets.contains(source.nodes[target].name) else { return nil }

        // Copy literal character data only. In particular, a tref in the
        // source subtree cannot expand its own reference or load a resource.
        var result = ""
        func append(_ index: Int) throws {
            try gradients.charge()
            let node = source.nodes[index]
            let bytes = node.text.utf8
            var start = bytes.startIndex
            var previous = 0
            for (child, offset) in zip(node.children, node.childOffsets) {
                let count = offset - previous
                try gradients.charge(count)
                let end = bytes.index(start, offsetBy: count)
                result += String(decoding: bytes[start..<end], as: UTF8.self)
                try append(child)
                start = end
                previous = offset
            }
            try gradients.charge(bytes.count - previous)
            result += String(decoding: bytes[start...], as: UTF8.self)
        }
        try append(target)
        return result.isEmpty ? nil : result
    }

    func suppliedSVGDocument(_ key: String) throws -> SVGDocument? {
        if let cached = textReferenceDocuments[key] { return cached }
        guard SVGTextReference.isSVGFile(key), let resource = supplied[key] else { return nil }
        guard resource.bytes.count <= encodedRemaining, resource.revision.utf8.count <= 4096 else {
            throw SVGError.limitExceeded
        }
        encodedRemaining -= resource.bytes.count
        let source = try SVGDocument(xml: resource.bytes, source: key, limits: document.limits)
        try gradients.charge(source.nodes.count)
        textReferenceDocuments[key] = source
        return source
    }
}
