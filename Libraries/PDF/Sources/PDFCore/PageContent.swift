import Foundation
import PDFObjectStore

extension Data {
    mutating func appendPageStream(_ part: Data) throws {
        // Some older OCR overlays begin with an undelimited restore. Other
        // producers intentionally split a single token across two streams.
        if !isEmpty, part.starts(with: "Q\nq\nBT\n3 Tr\n/SynomancerOCR".utf8) { append(10) }
        guard part.count <= (32 << 20) - count else { throw PDFUnsupported("content budget") }
        append(part)
    }
}

extension PDFObjectRef {
    /// Internal only. Reading clients must enforce document permissions before
    /// obtaining decoded page bytes.
    func pageContent() throws -> Data {
        guard let entry = value.dictionary?["Contents"] else { return Data() }
        let contents = try store.resolve(entry)
        if contents.raw == Data("null".utf8) { return Data() }
        let parts = contents.array ?? [entry]
        guard parts.count <= 4096 else { throw PDFUnsupported("stream count") }
        var output = Data(), budget = 128 << 20
        for part in parts {
            try Task.checkCancellation()
            let stream = try PDFObjectRef(store, part)
            try output.appendPageStream(stream.decodedResource(limit: 32 << 20, budget: &budget))
        }
        return output
    }

    func trueTypeBytes() throws -> Data {
        // Only an unfiltered, unencrypted FontFile2 can use Length1 as its
        // stored length. The store also verifies the exact stream terminator.
        if value.dictionary?["Length"] == nil, store.authenticatedProtection == nil {
            let bytes = try require(store.encodedStream(require(reference), value: value, trueType: true))
            guard bytes.count <= 32 << 20 else { throw PDFUnsupported("font byte limit") }
            return bytes
        }
        return try decodedResource()
    }

    func decodedResource(limit: Int = 32 << 20) throws -> Data {
        var budget = 128 << 20
        return try decodedResource(limit: limit, budget: &budget)
    }

    private func decodedResource(limit: Int, budget: inout Int) throws -> Data {
        var format = ImagePayloadFormat.raw
        return try decodeStream(limit: limit, budget: &budget, image: false, format: &format)
    }

    func imagePayload(format: inout ImagePayloadFormat) throws -> Data {
        var budget = 128 << 20
        return try decodeStream(limit: 64 << 20, budget: &budget, image: true, format: &format)
    }

    private func decodeStream(limit: Int, budget: inout Int, image: Bool, format: inout ImagePayloadFormat) throws -> Data {
        try Task.checkCancellation()
        let ref = try require(reference, "indirect stream")
        let (payload, fields) = try store.streamPayload(ref, value: value)
        var bytes = payload
        if let filter = try fields["Filter"].map(store.resolve), filter.raw != Data("null".utf8) {
            let names = filter.array ?? [filter]
            guard (1...16).contains(names.count) else { throw PDFUnsupported("content filters") }
            var params = [PDFValue]()
            if let options = try fields["DecodeParms"].map(store.resolve), options.raw != Data("null".utf8) {
                params = options.array ?? [options]
                guard params.count == names.count else { throw PDFUnsupported("content DecodeParms") }
            }
            for (i, key) in names.enumerated() {
                let name = try require(store.resolve(key).name, "content filter")
                if image, i == names.count - 1, ["CCITTFaxDecode", "CCF", "JBIG2Decode"].contains(name) {
                    let options = params.isEmpty ? nil : try PDFObjectRef(store, params[i], owner: reference)
                    return try PDFBilevel.decode(bytes, image: self, filter: name, options: options)
                }
                // Only terminal image codecs may consume compressed samples.
                // Decode their transport filters first, leaving ColorTransform
                // and the image dictionary for the raster decoder.
                if image, i == names.count - 1, ["DCTDecode", "DCT", "JPXDecode"].contains(name) {
                    format = name == "JPXDecode" ? .jpeg2000 : .jpegEncoded
                    break
                }
                var values = [String: Operand]()
                if !params.isEmpty {
                    let item = try store.resolve(params[i])
                    if item.raw != Data("null".utf8) {
                        for (key, value) in try require(item.dictionary, "content parameters") {
                            values[key] = .value(Double(try require(store.resolve(value).integer)))
                        }
                    }
                }
                let lzw = name == "LZWDecode" || name == "LZW"
                let change = lzw ? values.removeValue(forKey: "EarlyChange") : nil
                let predictor = try InlinePredictor(.properties(values))
                guard budget > 0 else { throw PDFUnsupported("content filter budget") }
                if lzw {
                    let early = try change.map { try require(Int(exactly: $0.scalar())) } ?? 1
                    bytes = try bytes.decodePageLZW(earlyChange: early, limit: min(budget, limit))
                } else {
                    bytes = try bytes.withUnsafeBytes { raw in
                        var lexer = Lexer(data: raw)
                        let result = try lexer.filtered(name, limit: min(budget, limit), exact: false, allowEmpty: true)
                        guard raw[lexer.i...].allSatisfy(lexer.space) else { throw PDFUnsupported("trailing content bytes") }
                        return result
                    }
                }
                budget -= bytes.count
                if predictor.kind != 1 {
                    guard lzw || name == "FlateDecode" || name == "Fl" else { throw PDFUnsupported("content predictor") }
                    try predictor.undo(&bytes)
                }
            }
        }
        guard bytes.count <= limit else { throw PDFUnsupported("resource byte limit") }
        return bytes
    }

}

extension Data {
    // PDF LZW packs codes most-significant bit first. Store the dictionary as
    // spans in the output so a clear-table code never retains old buffers.
    func decodePageLZW(earlyChange: Int, limit: Int) throws -> Data {
        guard earlyChange == 0 || earlyChange == 1 else { throw PDFUnsupported("LZW EarlyChange") }
        var result = Data()
        var spans = Array(repeating: 0..<0, count: 4096)
        var width = 9, next = 258, bit = 0
        var previous: Range<Int>?
        while bit + width <= count * 8 {
            if bit.isMultiple(of: 4096) { try Task.checkCancellation() }
            var code = 0
            for _ in 0..<width {
                code = code << 1 | Int((self[startIndex + bit / 8] >> (7 - bit % 8)) & 1)
                bit += 1
            }
            if code == 257 { return result }
            if code == 256 {
                width = 9
                next = 258
                previous = nil
                continue
            }
            let start = result.count
            if code < 256 {
                guard start < limit else { throw PDFUnsupported("LZW budget") }
                result.append(UInt8(code))
            } else {
                let span: Range<Int>
                if code < next { span = spans[code] }
                else if code == next, let previous { span = previous }
                else { throw PDFUnsupported("LZW code") }
                guard span.count + (code == next ? 1 : 0) <= limit - start else { throw PDFUnsupported("LZW budget") }
                let word = result.subdata(in: span)
                result.append(word)
                if code == next { result.append(word[0]) }
            }
            if let previous, next < 4096 {
                spans[next] = previous.lowerBound..<(start + 1)
                next += 1
                if width < 12, next + earlyChange == 1 << width { width += 1 }
            }
            previous = start..<result.count
        }
        throw PDFUnsupported("missing LZW end code")
    }
}
