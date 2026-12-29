import BookCompression
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFCore
import PDFViewer
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import class PDFRenderer.PDFMetalDocument

indirect enum PDFAppearanceValue {
    case raw(Data)
    case reference(Int)
    case array([Self])
    case dictionary([String: Self])
}

struct PDFAppearanceResource {
    let dictionary: [String: PDFAppearanceValue]
    let stream: Data?
}

func pdfName(_ value: UnsafePointer<CChar>) -> String {
    let bytes = UnsafeRawBufferPointer(start: value, count: strlen(value))
    return bytes.map { byte in
        if (33...126).contains(byte), ![35, 37, 40, 41, 47, 60, 62, 91, 93, 123, 125].contains(byte) {
            return String(UnicodeScalar(byte))
        }
        return String(format: "#%02X", byte)
    }.joined()
}

struct PDFAppearanceCapture {
    private var streams: [CGPDFStreamRef: Int] = [:]
    private var streamBytes = 0
    private var objectCount = 0
    private(set) var resources: [PDFAppearanceResource] = []

    mutating func appearance(_ source: CGPDFDictionaryRef) throws -> PDFAppearanceValue {
        try .dictionary(dictionary(source, depth: 0))
    }

    mutating func namedValue(in source: CGPDFDictionaryRef, name: String) throws -> PDFAppearanceValue? {
        var value: CGPDFObjectRef?
        CGPDFDictionaryApplyBlock(source, { key, object, _ in
            guard pdfName(key) == name else { return true }
            value = object
            return false
        }, nil)
        return try value.map { try copy($0, depth: 0) }
    }

    mutating func fields(_ source: CGPDFDictionaryRef, keeping keys: Set<String>) throws -> [String: PDFAppearanceValue] {
        var values: [String: PDFAppearanceValue] = [:]
        for key in keys {
            var value: CGPDFObjectRef?
            if CGPDFDictionaryGetObject(source, key, &value), let value {
                values[key] = try copy(value, depth: 0)
            }
        }
        return values
    }

    private mutating func dictionary(_ source: CGPDFDictionaryRef, depth: Int,
                                     ignoring: Set<String> = []) throws -> [String: PDFAppearanceValue] {
        var values: [String: PDFAppearanceValue] = [:]
        var failure: (any Error)?
        CGPDFDictionaryApplyBlock(source, { name, object, _ in
            let key = pdfName(name)
            guard !ignoring.contains(key) else { return true }
            do {
                values[key] = try copy(object, depth: depth + 1)
                return true
            } catch {
                failure = error
                return false
            }
        }, nil)
        if let failure { throw failure }
        return values
    }

    private mutating func copy(_ object: CGPDFObjectRef, depth: Int) throws -> PDFAppearanceValue {
        guard depth <= 64, objectCount < 100_000 else { throw ReaderFailure.unsupportedPDFEdit }
        objectCount += 1
        let type = CGPDFObjectGetType(object)
        switch type {
        case .null:
            return .raw(Data("null".utf8))
        case .boolean:
            var value: CGPDFBoolean = 0
            if CGPDFObjectGetValue(object, type, &value) { return .raw(Data((value == 0 ? "false" : "true").utf8)) }
        case .integer:
            var value: CGPDFInteger = 0
            if CGPDFObjectGetValue(object, type, &value) { return .raw(Data(String(value).utf8)) }
        case .real:
            var value: CGPDFReal = 0
            if CGPDFObjectGetValue(object, type, &value), value.isFinite {
                return .raw(Data(String(format: "%.16f", locale: Locale(identifier: "en_US_POSIX"), value).utf8))
            }
        case .name:
            var value: UnsafePointer<CChar>?
            if CGPDFObjectGetValue(object, type, &value), let value { return .raw(Data("/\(pdfName(value))".utf8)) }
        case .string:
            var value: CGPDFStringRef?
            if CGPDFObjectGetValue(object, type, &value), let value { return .raw(hexString(value)) }
        case .array:
            var value: CGPDFArrayRef?
            if CGPDFObjectGetValue(object, type, &value), let value {
                return try .array((0..<CGPDFArrayGetCount(value)).map { index in
                    var element: CGPDFObjectRef?
                    guard CGPDFArrayGetObject(value, index, &element), let element else {
                        throw ReaderFailure.unsupportedPDFEdit
                    }
                    return try copy(element, depth: depth + 1)
                })
            }
        case .dictionary:
            var value: CGPDFDictionaryRef?
            if CGPDFObjectGetValue(object, type, &value), let value {
                return try .dictionary(dictionary(value, depth: depth))
            }
        case .stream:
            var value: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, type, &value), let value {
                return try .reference(copyStream(value, depth: depth))
            }
        @unknown default:
            break
        }
        throw ReaderFailure.unsupportedPDFEdit
    }

    private mutating func copyStream(_ source: CGPDFStreamRef, depth: Int) throws -> Int {
        if let existing = streams[source] { return existing }
        var format: CGPDFDataFormat = .raw
        guard let keys = CGPDFStreamGetDictionary(source), let bytes = CGPDFStreamCopyData(source, &format) as Data?,
              bytes.count <= 256 * 1024 * 1024 - streamBytes else { throw ReaderFailure.unsupportedPDFEdit }
        streamBytes += bytes.count
        let index = resources.count
        streams[source] = index
        resources.append(.init(dictionary: [:], stream: nil))
        var values = try dictionary(keys, depth: depth, ignoring: ["Length", "Filter", "DecodeParms"])
        values["Length"] = .raw(Data(String(bytes.count).utf8))
        switch format {
        case .raw: break
        case .jpegEncoded: values["Filter"] = .raw(Data("/DCTDecode".utf8))
        case .JPEG2000: values["Filter"] = .raw(Data("/JPXDecode".utf8))
        @unknown default: throw ReaderFailure.unsupportedPDFEdit
        }
        if format != .raw {
            var parameters: CGPDFObjectRef?
            var array: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(keys, "DecodeParms", &array), let array, CGPDFArrayGetCount(array) > 0 {
                CGPDFArrayGetObject(array, CGPDFArrayGetCount(array) - 1, &parameters)
            } else {
                CGPDFDictionaryGetObject(keys, "DecodeParms", &parameters)
            }
            if let parameters { values["DecodeParms"] = try copy(parameters, depth: depth + 1) }
        }
        resources[index] = .init(dictionary: values, stream: bytes)
        return index
    }

    private func hexString(_ string: CGPDFStringRef) -> Data {
        let digits = Array("0123456789ABCDEF".utf8)
        var encoded = Data([60])
        if let bytes = CGPDFStringGetBytePtr(string) {
            for byte in UnsafeBufferPointer(start: bytes, count: CGPDFStringGetLength(string)) {
                encoded.append(digits[Int(byte >> 4)])
                encoded.append(digits[Int(byte & 15)])
            }
        }
        encoded.append(62)
        return encoded
    }
}

struct PDFObjectReference: Hashable {
    let number: Int
    let generation: Int
    var token: String { "\(number) \(generation) R" }
}

struct PDFValue {
    indirect enum Kind {
        case integer(Int)
        case reference(PDFObjectReference)
        case name(String)
        case dictionary([String: PDFValue])
        case array([PDFValue])
        case scalar
    }

    let range: Range<Int>
    let kind: Kind
}

struct PDFInlineImage {
    let width: Int
    let height: Int
    let channels: Int
    let samples: Data
}

struct PDFScanner {
    // JPEG APP/COM payloads may contain both EOI and PDF operator bytes.
    // Walk length-delimited markers and byte-stuffed scan data, never search for EI.
    private mutating func inlineJPEG(width: Int, height: Int, channels: Int) throws -> Data {
        let failure = ReaderFailure.unsupportedPDFEdit
        let start = cursor
        guard consume([255, 216]) else { throw failure }
        var scanning = false
        var frame = false
        var scans = 0
        while cursor < bytes.count {
            if scanning {
                guard let next = bytes[cursor...].firstIndex(of: 255) else { throw failure }
                cursor = next
            }
            guard consume([255]) else { throw failure }
            while consume([255]) {}
            guard cursor < bytes.count else { throw failure }
            let marker = bytes[cursor]
            cursor += 1
            if scanning && (marker == 0 || (208...215).contains(marker)) { continue }
            if marker == 217 {
                guard frame, scans > 0 else { throw failure }
                let input = bytes.subdata(in: start..<cursor)
                guard let provider = CGDataProvider(data: input as CFData),
                      let image = CGImage(jpegDataProviderSource: provider, decode: nil,
                                          shouldInterpolate: false, intent: .defaultIntent),
                      image.width == width, image.height == height, image.colorSpace?.numberOfComponents == channels,
                      let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                      let pixels = ctx.data else { throw failure }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return Data(bytes: pixels, count: width * height * 4)
            }
            guard cursor + 2 <= bytes.count else { throw failure }
            func word(_ offset: Int) -> Int { Int(bytes[offset]) * 256 + Int(bytes[offset + 1]) }
            let length = word(cursor)
            guard length >= 2, length <= bytes.count - cursor else { throw failure }
            scanning = false
            switch marker {
            case 192, 193, 194:
                guard !frame, length == 8 + 3 * channels, bytes[cursor + 2] == 8,
                      word(cursor + 3) == height, word(cursor + 5) == width, bytes[cursor + 7] == channels else { throw failure }
                frame = true
            case 218:
                guard frame, length >= 8, scans < 128 else { throw failure }
                scans += 1
                scanning = true
            case 196, 219, 221, 224...239, 254: break
            default: throw failure
            }
            cursor += length
        }
        throw failure
    }

    // Verify the sample count and the filter terminator before resuming tokenization.
    // Never search arbitrary binary data for the two bytes "EI".
    mutating func inlineImage() throws -> PDFInlineImage {
        let failure = ReaderFailure.unsupportedPDFEdit
        let names = ["Width": "W", "Height": "H", "BitsPerComponent": "BPC", "ColorSpace": "CS", "Filter": "F"]
        var fields = [String: PDFValue.Kind]()
        while true {
            guard let token = try contentValue() else { throw failure }
            if token.keyword == "ID" { break }
            guard case .name(let key) = token.value.kind else { throw failure }
            let field = names[key] ?? key
            guard ["W", "H", "BPC", "CS", "F"].contains(field), fields[field] == nil else { throw failure }
            fields[field] = try value().kind
        }
        guard case .integer(let w) = fields["W"], case .integer(let h) = fields["H"],
              (1...16384).contains(w), (1...16384).contains(h), w * h <= 16_000_000,
              case .integer(8) = fields["BPC"], case .name(let space) = fields["CS"],
              cursor < bytes.count, Self.whitespace(bytes[cursor]) else { throw failure }
        let channels: Int
        switch space {
        case "RGB", "DeviceRGB": channels = 3
        case "G", "DeviceGray": channels = 1
        default: throw failure
        }
        if !consume([13, 10]) { cursor += 1 }
        let count = w * h * channels
        var samples = Data()
        var decodedChannels = channels
        if case .name(let filter) = fields["F"], ["DCT", "DCTDecode"].contains(filter) {
            samples = try inlineJPEG(width: w, height: h, channels: channels)
            decodedChannels = 4
        } else if case .name(let filter) = fields["F"], ["Fl", "FlateDecode"].contains(filter) {
            guard let result = try BookDeflate.prefix(bytes[cursor...], size: count, zlibHeader: true) else { throw failure }
            samples = result.data
            cursor += result.consumed
        } else if let filter = fields["F"] {
            guard case .name(let name) = filter, ["AHx", "ASCIIHexDecode"].contains(name) else { throw failure }
            var high: UInt8?
            while cursor < bytes.count, bytes[cursor] != 62 {
                let byte = bytes[cursor]
                cursor += 1
                if Self.whitespace(byte) { continue }
                let digit: UInt8
                switch byte {
                case 48...57: digit = byte - 48
                case 65...70: digit = byte - 55
                case 97...102: digit = byte - 87
                default: throw failure
                }
                if let first = high {
                    guard samples.count < count else { throw failure }
                    samples.append(first << 4 | digit)
                    high = nil
                } else { high = digit }
            }
            guard consume([62]), high == nil, samples.count == count else { throw failure }
        } else {
            guard count <= bytes.count - cursor else { throw failure }
            samples = bytes.subdata(in: cursor..<(cursor + count))
            cursor += count
        }
        guard cursor < bytes.count, Self.whitespace(bytes[cursor]), try token() == "EI" else { throw failure }
        return PDFInlineImage(width: w, height: h, channels: decodedChannels, samples: samples)
    }

    let bytes: Data
    var cursor: Int

    mutating func contentValue() throws -> (value: PDFValue, keyword: String?)? {
        skipWhitespace()
        guard cursor < bytes.count else { return nil }
        let value = try value()
        let byte = bytes[value.range.lowerBound]
        guard case .scalar = value.kind,
              byte != 40, byte != 60 else { return (value, nil) }
        let token = String(decoding: bytes[value.range], as: UTF8.self)
        return (value, Double(token) != nil || ["true", "false", "null"].contains(token) ? nil : token)
    }

    mutating func token() throws -> String {
        skipWhitespace()
        let start = cursor
        while cursor < bytes.count, !Self.delimiter(bytes[cursor]) { cursor += 1 }
        guard cursor > start else { throw ReaderFailure.unsupportedPDFEdit }
        return String(decoding: bytes[start..<cursor], as: UTF8.self)
    }

    mutating func value(depth: Int = 0) throws -> PDFValue {
        skipWhitespace()
        guard depth < 64, cursor < bytes.count else { throw ReaderFailure.unsupportedPDFEdit }
        let start = cursor
        let kind: PDFValue.Kind
        if consume([60, 60]) {
            var values: [String: PDFValue] = [:]
            while true {
                skipWhitespace()
                if consume([62, 62]) { break }
                let key = try name()
                values[key] = try value(depth: depth + 1)
            }
            kind = .dictionary(values)
        } else if consume([91]) {
            var values: [PDFValue] = []
            while true {
                skipWhitespace()
                if consume([93]) { break }
                values.append(try value(depth: depth + 1))
            }
            kind = .array(values)
        } else if bytes[cursor] == 47 {
            kind = .name(try name())
        } else if consume([40]) {
            var level = 1
            while level > 0, cursor < bytes.count {
                let byte = bytes[cursor]
                cursor += 1
                switch byte {
                case 40: level += 1
                case 41: level -= 1
                case 92: cursor = min(cursor + 1, bytes.count)
                default: break
                }
            }
            guard level == 0 else { throw ReaderFailure.unsupportedPDFEdit }
            kind = .scalar
        } else if consume([60]) {
            while cursor < bytes.count && bytes[cursor] != 62 { cursor += 1 }
            guard consume([62]) else { throw ReaderFailure.unsupportedPDFEdit }
            kind = .scalar
        } else {
            let first = try token()
            if let number = Int(first) {
                let saved = cursor
                if number > 0, let next = try? token(), let generation = Int(next),
                   (0...65_535).contains(generation), (try? token()) == "R" {
                    kind = .reference(PDFObjectReference(number: number, generation: generation))
                } else {
                    cursor = saved
                    kind = .integer(number)
                }
            } else { kind = .scalar }
        }
        return PDFValue(range: start..<cursor, kind: kind)
    }

    private mutating func name() throws -> String {
        guard consume([47]) else { throw ReaderFailure.unsupportedPDFEdit }
        let start = cursor
        while cursor < bytes.count, !Self.delimiter(bytes[cursor]) { cursor += 1 }
        guard cursor > start, cursor - start <= 1024 else { throw ReaderFailure.unsupportedPDFEdit }
        // Keep PDF name escapes in their serialized form.
        return String(decoding: bytes[start..<cursor], as: UTF8.self)
    }

    private mutating func skipWhitespace() {
        while cursor < bytes.count {
            if Self.whitespace(bytes[cursor]) {
                cursor += 1
            } else if bytes[cursor] == 37 {
                while cursor < bytes.count && bytes[cursor] != 10 && bytes[cursor] != 13 { cursor += 1 }
            } else { break }
        }
    }

    private mutating func consume(_ token: [UInt8]) -> Bool {
        guard cursor + token.count <= bytes.count, bytes[cursor..<(cursor + token.count)].elementsEqual(token)
        else { return false }
        cursor += token.count
        return true
    }

    private static func whitespace(_ byte: UInt8) -> Bool {
        byte == 0 || byte == 9 || byte == 10 || byte == 12 || byte == 13 || byte == 32
    }

    private static func delimiter(_ byte: UInt8) -> Bool {
        whitespace(byte) || [37, 40, 41, 47, 60, 62, 91, 93, 123, 125].contains(byte)
    }
}

struct PDFBodyTextShows {
    struct Position {
        let range: Range<Int>
        let matrix: CGAffineTransform
        let graphics: CGAffineTransform
    }

    struct Show {
        let position: Position?
        let origin: CGPoint
        let operand: Range<Int>
        let replacement: Data
        let font: String?
        let foreground: ReaderPDFAnnotationStyle.Color?
    }

    private struct State {
        var graphics = CGAffineTransform.identity
        var leading: CGFloat = 0
        var rendering = 0
        var font: String?
        var foreground: ReaderPDFAnnotationStyle.Color? = .init(red: 0, green: 0, blue: 0, alpha: 1)
        var colorSpace: CGColorSpace?
    }

    let shows: [Show]
    let relativeStarts: [Position]

    init(_ bytes: Data, page: CGPDFPage? = nil, isolateLines: Bool = false) throws {
        var scanner = PDFScanner(bytes: bytes, cursor: 0)
        let stream = page.map(CGPDFContentStreamCreateWithPage)
        defer { if let stream { CGPDFContentStreamRelease(stream) } }

        func colorSpace(named name: String) -> CGColorSpace? {
            switch name {
            case "DeviceGray": return CGColorSpaceCreateDeviceGray()
            case "DeviceRGB": return CGColorSpaceCreateDeviceRGB()
            case "DeviceCMYK": return CGColorSpaceCreateDeviceCMYK()
            default: break
            }
            guard let stream, let resource = CGPDFContentStreamGetResource(stream, "ColorSpace", name) else { return nil }
            var array: CGPDFArrayRef?
            var kind: UnsafePointer<CChar>?
            var profile: CGPDFStreamRef?
            guard CGPDFObjectGetValue(resource, .array, &array), let array,
                  CGPDFArrayGetName(array, 0, &kind), let kind, String(cString: kind) == "ICCBased",
                  CGPDFArrayGetStream(array, 1, &profile), let profile else { return nil }
            var format = CGPDFDataFormat.raw
            guard let data = CGPDFStreamCopyData(profile, &format), format == .raw else { return nil }
            return CGColorSpace(iccData: data)
        }
        var state = State()
        var graphicsStack: [State] = []
        var line: CGAffineTransform?
        var operands: [PDFValue] = []
        var position: Position?
        var relativeStarts = [Position]()
        var shows: [Show] = []
        while let token = try scanner.contentValue() {
            guard let keyword = token.keyword else {
                guard operands.count < 512 else { throw ReaderFailure.unsupportedPDFBodyText }
                operands.append(token.value)
                continue
            }
            func numbers(_ count: Int) throws -> [CGFloat] {
                guard operands.count == count else { throw ReaderFailure.unsupportedPDFBodyText }
                return try operands.map {
                    guard let value = Double(String(decoding: bytes[$0.range], as: UTF8.self)), value.isFinite else {
                        throw ReaderFailure.unsupportedPDFBodyText
                    }
                    return CGFloat(value)
                }
            }
            func foreground(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> ReaderPDFAnnotationStyle.Color {
                .init(red: min(1, max(0, red)), green: min(1, max(0, green)), blue: min(1, max(0, blue)), alpha: 1)
            }
            // Td, TD, T* and the quote operators inherit the previous line matrix.
            // Anchor each relative step at its original matrix before moving any line.
            if isolateLines, let line, ["Td", "TD", "T*", "'", "\""].contains(keyword) {
                let start = operands.first?.range.lowerBound ?? token.value.range.lowerBound
                let anchor = Position(range: start..<start, matrix: line, graphics: state.graphics)
                position = anchor
                relativeStarts.append(anchor)
            }
            switch keyword {
            case "BI":
                guard isolateLines, operands.isEmpty else { throw ReaderFailure.unsupportedPDFBodyText }
                _ = try scanner.inlineImage()
            case "q":
                graphicsStack.append(state)
            case "Q":
                guard let previous = graphicsStack.popLast() else { throw ReaderFailure.unsupportedPDFBodyText }
                state = previous
            case "cm", "Tm":
                let n = try numbers(6)
                let transform = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
                if keyword == "cm" { state.graphics = transform.concatenating(state.graphics) }
                else {
                    line = transform
                    position = Position(range: operands[0].range.lowerBound..<token.value.range.upperBound,
                                        matrix: transform, graphics: state.graphics)
                }
            case "BT":
                position = nil
                line = .identity
            case "ET":
                line = nil
            case "Td", "TD":
                let n = try numbers(2)
                if keyword == "TD" { state.leading = -n[1] }
                line = line?.translatedBy(x: n[0], y: n[1])
            case "TL":
                state.leading = try numbers(1)[0]
            case "Tf":
                if let operand = operands.first, case .name(let font) = operand.kind { state.font = font }
            case "g":
                let gray = try numbers(1)[0]
                state.foreground = foreground(gray, gray, gray)
            case "rg":
                let rgb = try numbers(3)
                state.foreground = foreground(rgb[0], rgb[1], rgb[2])
            case "k":
                let cmyk = try numbers(4)
                let source = CGColor(colorSpace: CGColorSpaceCreateDeviceCMYK(), components: cmyk + [1])
                let rgb = source?.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)
                state.foreground = rgb?.components.map { foreground($0[0], $0[1], $0[2]) }
            case "cs":
                if let operand = operands.first, case .name(let name) = operand.kind {
                    state.colorSpace = colorSpace(named: name)
                } else {
                    state.colorSpace = nil
                }
                state.foreground = nil
            case "sc", "scn":
                if let space = state.colorSpace, let values = try? numbers(space.numberOfComponents),
                   let color = CGColor(colorSpace: space, components: values + [1]),
                   let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
                   let components = rgb.components {
                    state.foreground = foreground(components[0], components[1], components[2])
                } else {
                    state.foreground = nil
                }
            case "Tr":
                let value = try numbers(1)[0]
                guard (0...7).contains(value) else { throw ReaderFailure.unsupportedPDFBodyText }
                state.rendering = Int(value)
            case "T*":
                line = line?.translatedBy(x: 0, y: -state.leading)
            case "Tj", "TJ", "'", "\"":
                if keyword == "'" || keyword == "\"" { line = line?.translatedBy(x: 0, y: -state.leading) }
                if let line, let operand = operands.last, state.rendering < 3 {
                    let placement = line.concatenating(state.graphics)
                    if abs(placement.b) < 0.001, abs(placement.c) < 0.001, placement.a > 0, placement.d > 0 {
                        let hasString: Bool
                        if case .array(let values) = operand.kind {
                            hasString = values.contains { bytes[$0.range.lowerBound] == 40 || bytes[$0.range.lowerBound] == 60 }
                        } else {
                            hasString = operand.range.count > 2 && (bytes[operand.range.lowerBound] == 40
                                || bytes[operand.range.lowerBound] == 60)
                        }
                        if hasString {
                            shows.append(Show(position: position, origin: CGPoint(x: placement.tx, y: placement.ty), operand: operand.range,
                                              replacement: Data((keyword == "TJ" ? "[]" : "()").utf8), font: state.font,
                                              foreground: state.foreground))
                        }
                    }
                }
            default:
                break
            }
            operands.removeAll(keepingCapacity: true)
        }
        self.shows = shows
        self.relativeStarts = relativeStarts
    }

    func line(near bounds: CGRect) throws -> [Show] {
        let margin = min(2, bounds.height / 8)
        let candidates = shows.filter {
            $0.origin.x >= bounds.minX - margin && $0.origin.x <= bounds.maxX + margin
                && $0.origin.y >= bounds.minY - margin && $0.origin.y <= bounds.maxY
        }
        guard let start = candidates.min(by: {
            abs($0.origin.x - bounds.minX) < abs($1.origin.x - bounds.minX)
        }), abs(start.origin.x - bounds.minX) <= margin else { throw ReaderFailure.unsupportedPDFBodyText }
        return candidates.filter { abs($0.origin.y - start.origin.y) <= 0.75 }
    }
}

extension ReaderPDFBodyText {
    private static func selectedLines(for original: Line, in lines: [PDFReadingLine]) throws -> [PDFReadingLine] {
        let failure = ReaderFailure.unsupportedPDFBodyText
        let count = original.paragraphRanges?.count ?? 1
        guard count > 0, count <= lines.count, count <= 1024 else { throw failure }
        // The legacy editor's UTF-16 offsets can include different line separators.
        // Anchor to its hit point and require the whole source string to match.
        let columns: [[PDFReadingLine]]
        if count == 1 {
            columns = [lines]
        } else {
            let rows = lines.enumerated().map { i, line in
                ReaderPDFTranslation.Line(text: line.text, page: 0,
                    bounds: CGRect(x: line.bounds.minX, y: -line.bounds.maxY,
                                   width: line.bounds.width, height: line.bounds.height), sourceRange: i..<(i + 1))
            }
            columns = ReaderPDFTranslation.searchColumns(in: rows, keepsWrappedSpanningRows: true).map { column in
                column.flatMap { $0 }.compactMap { row in row.sourceRange.map { lines[$0.lowerBound] } }
            }
        }
        var match: [PDFReadingLine]?
        for column in columns where column.count >= count {
            for start in 0...(column.count - count) {
                let slice = column[start..<(start + count)]
                guard slice.contains(where: { $0.bounds.insetBy(dx: -1, dy: -1).contains(original.point) }) else { continue }
                var text = ""
                for line in slice {
                    if text.isEmpty { text = line.text } else { ReaderTranslationText.append(line.text, to: &text) }
                }
                guard text == original.string.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
                guard match == nil else { throw failure }
                match = Array(slice)
            }
        }
        guard let match else { throw failure }
        return match
    }

    static func removeText(_ original: Line, on page: PDFReadingPage, geometry: PageGeometry,
                                   at index: Int, in source: Data, from content: inout Data) throws -> (Data, CGFloat?, CGRect, String) {
        let lines = try page.lines(geometry: geometry)
        let selected = try selectedLines(for: original, in: lines)
        let removed = Set(selected.map(\.range))
        let retained = lines.filter { !removed.contains($0.range) }
        let remainder = NSMutableString(string: page.text)
        for range in removed.sorted(by: { $0.lowerBound > $1.lowerBound }) {
            remainder.deleteCharacters(in: NSRange(range))
        }
        let remaining = comparable(remainder as String)
        let operators = try PDFBodyTextShows(content)
        let shows = try selected.flatMap { try operators.line(near: $0.bounds) }
        var replaced = Set<Range<Int>>()
        for show in shows.sorted(by: { $0.operand.lowerBound > $1.operand.lowerBound }) {
            if replaced.insert(show.operand).inserted { content.replaceSubrange(show.operand, with: show.replacement) }
        }

        var check = try IncrementalPDF(source: source)
        try check.replaceBodyContent(content, generated: nil, on: index)
        let stripped = try check.finish()
        let strippedPage = try PDFReadingSnapshot(data: stripped).text(index + 1)
        let proof = try strippedPage.lines(geometry: geometry)
        guard comparable(strippedPage.text) == remaining, proof.count == retained.count,
              zip(retained, proof).allSatisfy({ $0.text == $1.text && $0.bounds == $1.bounds })
        else { throw ReaderFailure.unsupportedPDFBodyText }
        let bounds = selected.reduce(CGRect.null) { $0.union($1.bounds) }
        return (stripped, shows.first?.origin.y, bounds, remaining)
    }

    static func inlineTarget(_ source: Data, index: Int, location: CGPoint) throws -> PDFViewerParagraph {
        guard let document = PDFCore.PDFDocument(data: source), let page = document.page(at: index),
              let ref = page.pageRef, page.rotation == 0 else { throw ReaderFailure.unsupportedPDFBodyText }
        defer { withExtendedLifetime(document) {} }
        let map = try PageGeometry(ref).userToPage
        let point = location.applying(map.inverted())
        let paragraph = paragraphs(on: page).first { $0.bounds.insetBy(dx: -1, dy: -1).contains(point) }
        let selection = paragraph?.selection(at: point, on: page)
        guard selection != nil || (paragraph == nil && Self.selection(at: point, on: page) == nil)
        else { throw ReaderFailure.unsupportedPDFBodyText }
        let original = selection?.source
        var fontName: String?
        var size: CGFloat = 13
        var foreground: PDFInkColor?
        if let first = selection?.lines.first {
            if let attributes = first.attributedString, attributes.length > 0 {
                #if os(macOS)
                let font = attributes.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                #else
                let font = attributes.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
                #endif
                fontName = font?.fontName
                size = min(144, max(4, font?.pointSize ?? 13))
            }
            if let color = try? PDFBodyTextShows(pageContent(ref), page: ref)
                .line(near: first.bounds(for: page)).first?.foreground {
                foreground = PDFInkColor(red: color.red, green: color.green, blue: color.blue)
            }
        }
        return PDFViewerParagraph(text: original?.string ?? "", frame: paragraph?.bounds.applying(map),
                                  font: fontName, size: size, color: foreground) { data, text, box, face, size, ink, alignment in
            let style = ReaderPDFTextStyle(fontName: face.isEmpty ? nil : face, size: size,
                foreground: .init(red: ink.r, green: ink.g, blue: ink.b, alpha: 1))
            let edit = Edit(pageID: String(index), original: original, text: text,
                            frame: box.applying(map.inverted()), style: style,
                            alignment: Alignment(rawValue: alignment) ?? .left)
            return try replacing(edit, on: index, source: data)
        }
    }

    static func write(_ edit: Edit, on index: Int, into file: URL) throws {
        let source = try Data(contentsOf: file, options: .mappedIfSafe)
        let bytes = try replacing(edit, on: index, source: source)
        if bytes != source { try bytes.write(to: file, options: .atomic) }
    }

    private static func replacing(_ edit: Edit, on index: Int, source: Data) throws -> Data {
        guard edit.isValid else { throw ReaderFailure.unsupportedPDFBodyText }
        guard let document = PDFCore.PDFDocument(data: source), document.allowsDocumentChanges,
              let target = document.page(at: index), let pageRef = target.pageRef
        else { throw ReaderFailure.unsupportedPDFBodyText }
        defer { withExtendedLifetime(document) {} }
        let geometry = try PageGeometry(pageRef)
        let page = try target.readingPage()
        let crop = geometry.userBounds
        guard crop.insetBy(dx: -0.5, dy: -0.5).contains(CGPoint(x: edit.frame.minX, y: edit.frame.maxY))
        else { throw ReaderFailure.unsupportedPDFBodyText }
        var content = try pageContent(pageRef)
        var baseline: CGFloat?
        var remaining = comparable(page.text)
        if let original = edit.original {
            let (_, originalBaseline, bounds, rest) = try removeText(original, on: page, geometry: geometry,
                                                                     at: index, in: source, from: &content)
            baseline = originalBaseline.map { $0 + edit.frame.maxY - bounds.maxY }
            remaining = rest
        }

        let added = comparable(edit.text)
        guard edit.original != nil || !added.isEmpty else { return source }
        let generated = try added.isEmpty ? nil : typeset(edit, baseline: baseline, page: crop)
        var output = try IncrementalPDF(source: source)
        try output.replaceBodyContent(content, generated: generated, on: index)
        let bytes = try output.finish()
        guard let proof = PDFCore.PDFDocument(data: bytes), proof.pageCount == document.pageCount,
              let changed = proof.page(at: index) else { throw ReaderFailure.unsupportedPDFBodyText }
        let result = try comparable(changed.readingPage().text)
        if added.isEmpty {
            guard result == remaining else { throw ReaderFailure.unsupportedPDFBodyText }
        } else {
            var search = result.startIndex..<result.endIndex
            var matched = false
            while let inserted = result.range(of: added, range: search) {
                if String(result[..<inserted.lowerBound]) + String(result[inserted.upperBound...]) == remaining {
                    matched = true
                    break
                }
                search = inserted.upperBound..<result.endIndex
            }
            guard matched else { throw ReaderFailure.unsupportedPDFBodyText }
        }
        return bytes
    }

    static func pageContent(_ page: CGPDFPage) throws -> Data {
        guard let dictionary = page.dictionary else { throw ReaderFailure.unsupportedPDFBodyText }
        var result = Data()
        func append(_ stream: CGPDFStreamRef) throws {
            var format = CGPDFDataFormat.raw
            guard let data = CGPDFStreamCopyData(stream, &format) as Data?, format == .raw,
                  data.count < 32 * 1024 * 1024 - result.count else { throw ReaderFailure.unsupportedPDFBodyText }
            result.append(data)
            result.append(10)
        }
        var stream: CGPDFStreamRef?
        var streams: CGPDFArrayRef?
        if CGPDFDictionaryGetStream(dictionary, "Contents", &stream), let stream {
            try append(stream)
        } else if CGPDFDictionaryGetArray(dictionary, "Contents", &streams), let streams {
            for index in 0..<CGPDFArrayGetCount(streams) {
                guard CGPDFArrayGetStream(streams, index, &stream), let stream else {
                    throw ReaderFailure.unsupportedPDFBodyText
                }
                try append(stream)
            }
        }
        return result
    }
}

extension ReaderPDFPageContent {
    static func formGeometry(_ dict: CGPDFDictionaryRef, failure: Error) throws -> (CGAffineTransform, CGRect) {
        func values(_ key: String, count: Int) throws -> [CGFloat] {
            var array: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dict, key, &array), let array, CGPDFArrayGetCount(array) == count else { throw failure }
            return try (0..<count).map { i in
                var value: CGPDFReal = 0
                guard CGPDFArrayGetNumber(array, i, &value), abs(value) < 1e7 else { throw failure }
                return value
            }
        }
        var entry: CGPDFObjectRef?
        for key in ["OC", "Ref", "OPI"] {
            guard !CGPDFDictionaryGetObject(dict, key, &entry) else { throw failure }
        }
        let v = try values("BBox", count: 4)
        guard v[2] > v[0], v[3] > v[1] else { throw failure }
        let box = CGRect(x: v[0], y: v[1], width: v[2] - v[0], height: v[3] - v[1])
        guard CGPDFDictionaryGetObject(dict, "Matrix", &entry) else { return (.identity, box) }
        let m = try values("Matrix", count: 6)
        return (CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5]), box)
    }

    private struct ImageDraw {
        let image: PlacedImage
        let range: Range<Int>
        // Form bounds include the local Matrix and BBox. The inserted cm
        // precedes Do and therefore uses only the caller's graphics matrix.
        var caller: CGAffineTransform? = nil
    }

    static func imageResources(on page: CGPDFPage, key: String = "XObject") -> CGPDFDictionaryRef? {
        var dictionary = page.dictionary
        for _ in 0..<64 {
            guard let current = dictionary else { break }
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(current, "Resources", &resources), let resources {
                var xObjects: CGPDFDictionaryRef?
                CGPDFDictionaryGetDictionary(resources, key, &xObjects)
                return xObjects
            }
            dictionary = nil
            CGPDFDictionaryGetDictionary(current, "Parent", &dictionary)
        }
        return nil
    }

    private static func imageDraws(in content: Data, resources: CGPDFDictionaryRef?,
                                   includingDegenerate: Bool = false, grouped: Bool = false) throws -> [ImageDraw] {
        var imageNames = Set<String>()
        var forms = [String: CGAffineTransform]()
        if let resources {
            CGPDFDictionaryApplyBlock(resources, { name, object, _ in
                var stream: CGPDFStreamRef?
                var subtype: UnsafePointer<CChar>?
                if CGPDFObjectGetValue(object, .stream, &stream), let stream,
                   let keys = CGPDFStreamGetDictionary(stream),
                   CGPDFDictionaryGetName(keys, "Subtype", &subtype), let subtype {
                    if String(cString: subtype) == "Image" {
                        imageNames.insert(pdfName(name))
                    } else if grouped, String(cString: subtype) == "Form",
                              let (matrix, box) = try? formGeometry(keys, failure: ReaderFailure.unsupportedPDFEdit) {
                        let unit = CGAffineTransform(a: box.width, b: 0, c: 0, d: box.height, tx: box.minX, ty: box.minY)
                        forms[pdfName(name)] = unit.concatenating(matrix)
                    }
                }
                return true
            }, nil)
        }
        guard grouped || !imageNames.isEmpty else { return [] }

        var scanner = PDFScanner(bytes: content, cursor: 0)
        var operands: [PDFValue] = []
        var transforms: [CGAffineTransform] = []
        var transform = CGAffineTransform.identity
        var occurrences: [String: Int] = [:]
        var draws: [ImageDraw] = []
        while let token = try scanner.contentValue() {
            guard let keyword = token.keyword else {
                if operands.count < 8 { operands.append(token.value) }
                continue
            }
            switch keyword {
            case "q":
                transforms.append(transform)
            case "Q":
                guard let restored = transforms.popLast() else { throw ReaderFailure.unsupportedPDFEdit }
                transform = restored
            case "cm":
                let values = operands.compactMap { Double(String(decoding: content[$0.range], as: UTF8.self)) }
                guard operands.count == 6, values.count == 6, values.allSatisfy(\.isFinite) else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                transform = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3],
                                              tx: values[4], ty: values[5]).concatenating(transform)
            case "Do":
                if let nameToken = operands.last, case .name(let name) = nameToken.kind,
                   imageNames.contains(name) || forms[name] != nil {
                    let key = forms[name] == nil ? name : "/form/" + name
                    let occurrence = occurrences[key, default: 0]
                    occurrences[key] = occurrence + 1
                    let image = PlacedImage(id: .init(name: key, occurrence: occurrence),
                                            transform: forms[name]?.concatenating(transform) ?? transform)
                    let determinant = transform.a * transform.d - transform.b * transform.c
                    let usable = determinant.isFinite && abs(determinant) > 0.000001
                        && [image.bounds.minX, image.bounds.minY, image.bounds.width, image.bounds.height]
                            .allSatisfy { $0.isFinite && abs($0) <= 1e7 }
                    if includingDegenerate || usable {
                        draws.append(.init(image: image, range: nameToken.range.lowerBound..<token.value.range.upperBound,
                                           caller: transform))
                    }
                }
            case "BI":
                guard grouped, operands.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
                _ = try scanner.inlineImage()
                // A slash cannot occur unescaped in a serialized PDF resource name.
                let key = "/inline"
                let id = ImageID(name: key, occurrence: occurrences[key, default: 0])
                occurrences[key, default: 0] += 1
                let image = PlacedImage(id: id, transform: transform)
                guard !image.bounds.isEmpty, abs(transform.a * transform.d - transform.b * transform.c) > 1e-6
                else { throw ReaderFailure.unsupportedPDFEdit }
                draws.append(.init(image: image, range: token.value.range.lowerBound..<scanner.cursor))
            default:
                break
            }
            operands.removeAll(keepingCapacity: true)
        }
        return draws
    }

    static func placedImages(on raw: CGPDFPage) -> [PlacedImage] {
        guard let resources = imageResources(on: raw),
              let content = try? ReaderPDFBodyText.pageContent(raw) else { return [] }
        return (try? imageDraws(in: content, resources: resources).map(\.image)) ?? []
    }

    static func removingImage(_ id: ImageID, on index: Int, page: CGPDFPage, source: Data) throws -> Data {
        guard let resources = imageResources(on: page) else { throw ReaderFailure.unsupportedPDFEdit }
        var content = try ReaderPDFBodyText.pageContent(page)
        let draws = try imageDraws(in: content, resources: resources, includingDegenerate: true)
        guard let draw = draws.first(where: { $0.image.id == id }) else { throw ReaderFailure.unsupportedPDFEdit }
        content.replaceSubrange(draw.range, with: [UInt8(32)])
        var output = try IncrementalPDF(source: source)
        // Imported PDF forms and patterns can share page resources. Only prune an app-created name.
        let appImage = id.name.hasPrefix("SynomancerImage") || id.name.hasPrefix("SynomancerText")
        let unused = appImage && !draws.contains { $0.image.id.name == id.name && $0.image.id != id }
        try output.replaceBodyContent(content, generated: nil, on: index, removingImageName: unused ? id.name : nil)
        return try output.finish()
    }

    static func imagePixels(for id: ImageID, on raw: CGPDFPage, maximumSide: Int = 4096) throws -> CGImage {
        guard let resources = imageResources(on: raw) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var width: CGPDFInteger = 0
        var height: CGPDFInteger = 0
        CGPDFDictionaryApplyBlock(resources, { name, object, _ in
            guard pdfName(name) == id.name else { return true }
            var stream: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, .stream, &stream), let stream, let keys = CGPDFStreamGetDictionary(stream) {
                CGPDFDictionaryGetInteger(keys, "Width", &width)
                CGPDFDictionaryGetInteger(keys, "Height", &height)
            }
            return false
        }, nil)
        guard width > 0, height > 0 else { throw ReaderFailure.unsupportedPDFEdit }
        let scale = min(1, CGFloat(maximumSide) / CGFloat(max(width, height)))
        let pixelWidth = max(1, Int((CGFloat(width) * scale).rounded()))
        let pixelHeight = max(1, Int((CGFloat(height) * scale).rounded()))
        var box = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let blank = NSMutableData()
        guard let consumer = CGDataConsumer(data: blank),
              let writer = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        writer.beginPDFPage(nil)
        writer.endPDFPage()
        writer.closePDF()

        // Render the isolated image without paper so its transparency mask survives editing.
        var output = try IncrementalPDF(source: blank as Data)
        let drawing = Data("q \(pixelWidth) 0 0 \(pixelHeight) 0 0 cm /Image Do Q\n".utf8)
        try output.writeImageContent(drawing, resource: (resources, id.name, "Image"), on: 0)
        let bytes = try output.finish()
        guard let provider = CGDataProvider(data: bytes as CFData), let imagePDF = CGPDFDocument(provider),
              let imagePage = imagePDF.page(at: 1),
              let bitmap = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        try PDFMetalDocument.drawBody(imagePage, in: bitmap, opaque: false)
        guard let pixels = bitmap.makeImage() else { throw ReaderFailure.unsupportedPDFEdit }
        return pixels
    }

    static func writeImage(_ edit: Image, on index: Int, into file: URL) throws {
        let source = try Data(contentsOf: file, options: .mappedIfSafe)
        guard let document = PDFCore.PDFDocument(data: source), document.allowsDocumentChanges,
              let target = document.page(at: index), let pageRef = target.pageRef
        else { throw ReaderFailure.unsupportedPDFEdit }
        defer { withExtendedLifetime(document) {} }
        let geometry = try PageGeometry(pageRef)
        let before = try target.readingPage().text
        let bytes: Data
        if edit.removesTarget == true {
            guard let target = edit.target else { throw ReaderFailure.unsupportedPDFEdit }
            bytes = try removingImage(target, on: index, page: pageRef, source: source)
        } else {
            bytes = try writingImage(edit, on: index, geometry: geometry, pageRef: pageRef, source: source)
        }
        guard let proof = PDFCore.PDFDocument(data: bytes), proof.pageCount == document.pageCount,
              let changed = proof.page(at: index), try changed.readingPage().text.utf8.elementsEqual(before.utf8)
        else { throw ReaderFailure.unsupportedPDFEdit }
        try bytes.write(to: file, options: .atomic)
    }

    private static func writingImage(_ edit: Image, on index: Int, geometry: PageGeometry, pageRef: CGPDFPage,
                                     source: Data) throws -> Data {
        let content = try ReaderPDFBodyText.pageContent(pageRef)
        let region = try edit.region.clipped(to: geometry.userBounds)
        var output = try IncrementalPDF(source: source)
        if let target = edit.target {
            try updateImage(edit, target: target, region: region, content: content, page: pageRef,
                            on: index, output: &output)
        } else {
            let image = try edit.graphicsImage()
            try output.replaceBodyContent(content, generated: imagePDF(image, in: region, geometry: geometry),
                                          on: index, imageName: edit.name ?? ImageID.makeName())
        }
        return try output.finish()
    }

    private static func updateImage(_ edit: Image, target: ImageID, region: CGRect, content: Data, page: CGPDFPage,
                                    on index: Int, output: inout IncrementalPDF) throws {
        guard let resources = imageResources(on: page),
              let draw = try imageDraws(in: content, resources: resources).first(where: { $0.image.id == target })
        else { throw ReaderFailure.unsupportedPDFEdit }
        let bitmap = try edit.data.map { _ in try edit.graphicsImage() }
        let ratio = edit.preserveAspectRatio == true ? bitmap.map { CGFloat($0.width) / CGFloat($0.height) } : nil
        let matrix = draw.image.transformed(to: region, quarterTurns: edit.quarterTurns ?? 0, aspectRatio: ratio)
            .concatenating(draw.image.transform.inverted())
        let components = [matrix.a, matrix.b, matrix.c, matrix.d, matrix.tx, matrix.ty]
        guard components.allSatisfy(\.isFinite) else { throw ReaderFailure.unsupportedPDFEdit }
        let transform = components.map { String(format: "%.10f", locale: Locale(identifier: "en_US_POSIX"), $0) }
            .joined(separator: " ")
        let name = bitmap == nil ? target.name : edit.name ?? ImageID.makeName()
        var updated = content
        updated.replaceSubrange(draw.range, with: Data("q \(transform) cm /\(name) Do Q".utf8))
        if let bitmap {
            let newImage = try imagePDF(bitmap, in: PlacedImage.unitSquare, geometry: nil)
            guard let provider = CGDataProvider(data: newImage as CFData), let pdf = CGPDFDocument(provider),
                  let page = pdf.page(at: 1), let resources = imageResources(on: page),
                  let draw = try imageDraws(in: ReaderPDFBodyText.pageContent(page), resources: resources).first
            else { throw ReaderFailure.unsupportedPDFEdit }
            try withExtendedLifetime(pdf) {
                try output.writeImageContent(updated, resource: (resources, draw.image.id.name, name), on: index)
            }
        } else {
            try output.replaceBodyContent(updated, generated: nil, on: index)
        }
    }

    private static func imagePDF(_ image: CGImage, in region: CGRect, geometry: PageGeometry?) throws -> Data {
        let rotation = geometry?.rotation ?? 0
        let sideways = !rotation.isMultiple(of: 180)
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let scale = min((sideways ? region.height : region.width) / width,
                        (sideways ? region.width : region.height) / height)
        let imageSize = CGSize(width: width * scale, height: height * scale)
        let generated = NSMutableData()
        var box = geometry?.userBounds ?? region
        guard let consumer = CGDataConsumer(data: generated as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { throw ReaderFailure.unsupportedPDFEdit }
        context.beginPDFPage(nil)
        context.translateBy(x: region.midX, y: region.midY)
        context.rotate(by: CGFloat(rotation) * .pi / 180)
        context.draw(image, in: CGRect(x: -imageSize.width / 2, y: -imageSize.height / 2,
                                       width: imageSize.width, height: imageSize.height))
        context.endPDFPage()
        context.closePDF()
        return generated as Data
    }
}

private struct FormInvocation {
    let name: String
    let range: Range<Int>
    let content: Data
}

struct IncrementalPDF {
    struct Page {
        let reference: PDFObjectReference
        let entries: [String: PDFValue]
        let resources: PDFValue?
    }

    let source: Data
    private let startXref: Int
    let objects: [PDFObjectReference: Int]
    let unwrittenObjects: Set<PDFObjectReference>
    let trailer: [String: PDFValue]
    var catalogFields: [String: Data]?
    private var nextObject: Int
    var appended: [PDFObjectReference: Data] = [:]

    init(source: Data) throws {
        self.source = source
        guard source.starts(with: Data("%PDF-".utf8)),
              let start = source.range(of: Data("startxref".utf8), options: .backwards,
                                       in: max(0, source.count - 32_768)..<source.count)?.upperBound else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var end = PDFScanner(bytes: source, cursor: start)
        guard let xref = Int(try end.token()), xref > 0, xref < source.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        startXref = xref
        var locations: [PDFObjectReference: Int] = [:]
        var unwritten = Set<PDFObjectReference>()
        var visited = Set<Int>()
        var knownNumbers = Set<Int>()
        var trailer: [String: PDFValue] = [:]
        var offset: Int? = xref
        while let current = offset {
            guard current > 0, current < source.count, visited.insert(current).inserted, visited.count <= 128 else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            var scanner = PDFScanner(bytes: source, cursor: current)
            guard try scanner.token() == "xref" else { throw ReaderFailure.unsupportedPDFEdit }
            while true {
                let header = try scanner.token()
                if header == "trailer" { break }
                guard let first = Int(header), (0...10_000_000).contains(first),
                      let count = Int(try scanner.token()), (0...1_000_000).contains(count) else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                for number in first..<(first + count) {
                    guard let address = Int(try scanner.token()), let generation = Int(try scanner.token()),
                          (0...65_535).contains(generation) else { throw ReaderFailure.unsupportedPDFEdit }
                    let flag = try scanner.token()
                    if knownNumbers.insert(number).inserted, flag == "n", number > 0 {
                        let reference = PDFObjectReference(number: number, generation: generation)
                        if address > 0, address < source.count { locations[reference] = address }
                        if address == 0 { unwritten.insert(reference) }
                    }
                }
            }
            guard case .dictionary(let entries) = try scanner.value().kind, entries["XRefStm"] == nil,
                  entries["Encrypt"] == nil else { throw ReaderFailure.unsupportedPDFEdit }
            for (key, value) in entries where trailer[key] == nil { trailer[key] = value }
            if let previous = entries["Prev"], case .integer(let index) = previous.kind { offset = index }
            else { offset = nil }
        }
        guard let declared = trailer["Size"], case .integer(let size) = declared.kind,
              (1...10_000_000).contains(size) else { throw ReaderFailure.unsupportedPDFEdit }
        self.trailer = trailer
        nextObject = max(size, (knownNumbers.max() ?? 0) + 1)
        objects = locations
        unwrittenObjects = unwritten
    }

    // Quartz can emit /Interpolate true even for a CGImage created with
    // shouldInterpolate=false. This blurs binary masks into neighboring pixels.
    // Remove only that dictionary entry from newly generated image objects.
    // Padding preserves xref offsets and avoids adding a recoverable revision.
    func withoutImageInterpolation() throws -> Data {
        guard trailer["Prev"] == nil else { throw ReaderFailure.unsupportedPDFEdit }
        var result = source
        let key = Data("/Interpolate".utf8)
        for reference in objects.keys {
            try Task.checkCancellation()
            let value = try object(reference)
            guard case .dictionary(let fields) = value.kind,
                  case .name("Image") = fields["Subtype"]?.kind,
                  let flag = fields["Interpolate"], raw(flag) == Data("true".utf8) else { continue }
            guard let name = source.range(of: key, options: .backwards,
                                          in: value.range.lowerBound..<flag.range.lowerBound),
                  source[name.upperBound..<flag.range.lowerBound].allSatisfy({ [9, 10, 12, 13, 32].contains($0) })
            else { throw ReaderFailure.unsupportedPDFEdit }
            let range = name.lowerBound..<flag.range.upperBound
            result.replaceSubrange(range, with: repeatElement(UInt8(32), count: range.count))
        }
        return result
    }

    func pages() throws -> [Page] {
        guard let root = trailer["Root"], let tree = try dictionary(root)["Pages"] else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var pages: [Page] = []
        var visited = Set<PDFObjectReference>()
        func visit(_ entry: PDFValue, inherited: PDFValue?, depth: Int) throws {
            guard depth < 64, case .reference(let reference) = entry.kind, visited.insert(reference).inserted else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let values = try dictionary(entry)
            let resources = values["Resources"] ?? inherited
            if let kids = values["Kids"], case .array(let children) = try resolved(kids).kind {
                for child in children { try visit(child, inherited: resources, depth: depth + 1) }
            } else if let type = values["Type"], case .name("Page") = type.kind {
                pages.append(Page(reference: reference, entries: values, resources: resources))
            } else { throw ReaderFailure.unsupportedPDFEdit }
        }
        try visit(tree, inherited: nil, depth: 0)
        return pages
    }

    mutating func replaceBodyContent(_ content: Data, generated: Data?, on index: Int, imageName: String? = nil,
                                     removingImageName: String? = nil) throws {
        let pages = try pages()
        guard pages.indices.contains(index) else { throw ReaderFailure.unsupportedPDFBodyText }
        let page = pages[index]
        var entries = page.entries.mapValues(raw)
        var updated = content
        if let generated {
            var resources = try page.resources.map { try dictionary($0).mapValues(raw) } ?? [:]
            let added = try importBodyText(generated, into: &resources, prior: page.resources, imageName: imageName)
            entries["Resources"] = serialize(resources)
            updated = Data("q\n".utf8)
            updated.append(content)
            updated.append(Data("\nQ\n".utf8))
            updated.append(added)
        } else if let removingImageName, let original = page.resources {
            let old = try dictionary(original)
            if let xObject = old["XObject"] {
                var xObjects = try dictionary(xObject).mapValues(raw)
                // Leave an empty page-local XObject dictionary when the final reference is removed.
                xObjects.removeValue(forKey: removingImageName)
                var resources = old.mapValues(raw)
                resources["XObject"] = serialize(xObjects)
                entries["Resources"] = serialize(resources)
            }
        }
        writePageContent(updated, entries: entries, on: page)
    }

    // Copy only the selected chain of Do invocations. Neither the original
    // shared Form nor the caller's other references are overwritten.
    fileprivate mutating func moveChild(on index: Int, pageContent: Data, chain: [FormInvocation], leaf: Data) throws {
        let all = try pages()
        guard all.indices.contains(index), !chain.isEmpty, let root = all[index].resources else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var tables = [[String: PDFValue]]()
        var forms = [[String: PDFValue]]()
        var current = root
        for (i, invocation) in chain.enumerated() {
            let table = try dictionary(current)
            guard let objects = table["XObject"], let item = try dictionary(objects)[invocation.name] else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let fields = try dictionary(item)
            guard case .name("Form") = fields["Subtype"]?.kind, fields["F"] == nil else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            tables.append(table)
            forms.append(fields)
            if i + 1 < chain.count {
                guard let next = fields["Resources"] else { throw ReaderFailure.unsupportedPDFEdit }
                current = next
            }
        }
        var body = leaf
        var childResources: Data?
        for i in chain.indices.reversed() {
            var fields = forms[i].mapValues(raw)
            fields.removeValue(forKey: "Filter")
            fields.removeValue(forKey: "DecodeParms")
            fields.removeValue(forKey: "DL")
            if let childResources { fields["Resources"] = childResources }
            fields["Length"] = Data(String(body.count).utf8)
            let copy = append(serialize(fields) + Data("\nstream\n".utf8) + body + Data("\nendstream".utf8))
            var table = tables[i].mapValues(raw)
            guard let original = tables[i]["XObject"] else { throw ReaderFailure.unsupportedPDFEdit }
            var objects = try dictionary(original).mapValues(raw)
            let name = "SynForm" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            objects[name] = Data(copy.token.utf8)
            table["XObject"] = serialize(objects)
            childResources = serialize(table)
            body = i == 0 ? pageContent : chain[i - 1].content
            body.replaceSubrange(chain[i].range, with: Data(" /\(name) Do ".utf8))
        }
        var entries = all[index].entries.mapValues(raw)
        entries["Resources"] = childResources
        writePageContent(body, entries: entries, on: all[index])
    }

    mutating func writeImageContent(_ content: Data, resource: (CGPDFDictionaryRef, String, String),
                                    on index: Int) throws {
        let pages = try pages()
        guard pages.indices.contains(index) else { throw ReaderFailure.unsupportedPDFEdit }
        let page = pages[index]
        let old = try page.resources.map { try dictionary($0) } ?? [:]
        var resources = old.mapValues(raw)
        var xObjects = try old["XObject"].map { try dictionary($0).mapValues(raw) } ?? [:]
        let (source, original, name) = resource
        var capture = PDFAppearanceCapture()
        let image = try capture.namedValue(in: source, name: original)
        guard xObjects[name] == nil, let image, Self.isImageName(name) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var references: [Int: PDFObjectReference] = [:]
        xObjects[name] = importAppearance(image, resources: capture.resources, references: &references)
        resources["XObject"] = serialize(xObjects)
        var entries = page.entries.mapValues(raw)
        entries["Resources"] = serialize(resources)
        writePageContent(content, entries: entries, on: page)
    }

    private static func isImageName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private mutating func writePageContent(_ content: Data, entries: [String: Data], on page: Page) {
        var entries = entries
        let stream = append(Data("<< /Length \(content.count) >>\nstream\n".utf8) + content + Data("\nendstream".utf8))
        entries["Contents"] = Data(stream.token.utf8)
        appended[page.reference] = serialize(entries)
    }

    private mutating func importBodyText(_ generated: Data, into resources: inout [String: Data],
                                         prior: PDFValue?, imageName: String?) throws -> Data {
        guard let provider = CGDataProvider(data: generated as CFData), let document = CGPDFDocument(provider),
              let page = document.page(at: 1), let dictionary = page.dictionary else {
            throw ReaderFailure.unsupportedPDFBodyText
        }
        var rawResources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &rawResources), let rawResources else {
            throw ReaderFailure.unsupportedPDFBodyText
        }
        var capture = PDFAppearanceCapture()
        guard case .dictionary(let captured) = try capture.appearance(rawResources) else {
            throw ReaderFailure.unsupportedPDFBodyText
        }
        let oldResources = try prior.map { try self.dictionary($0) } ?? [:]
        var renames: [String: String] = [:]
        var references: [Int: PDFObjectReference] = [:]
        let prefix = "SynomancerText" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        for (category, entries) in captured where category != "ProcSet" {
            guard case .dictionary(let entries) = entries else { throw ReaderFailure.unsupportedPDFBodyText }
            var merged = try oldResources[category].map { try self.dictionary($0).mapValues(raw) } ?? [:]
            for (name, value) in entries {
                let renamed = category == "XObject" && entries.count == 1 ? imageName ?? prefix + name : prefix + name
                guard merged[renamed] == nil, imageName != renamed || Self.isImageName(renamed) else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                renames[name] = renamed
                merged[renamed] = importAppearance(value, resources: capture.resources, references: &references)
            }
            resources[category] = serialize(merged)
        }
        let source = try ReaderPDFBodyText.pageContent(page)
        var scanner = PDFScanner(bytes: source, cursor: 0)
        var result = Data()
        var start = 0
        while let token = try scanner.contentValue() {
            guard case .name(let name) = token.value.kind, let renamed = renames[name] else { continue }
            result.append(source[start..<token.value.range.lowerBound])
            result.append(Data("/\(renamed)".utf8))
            start = token.value.range.upperBound
        }
        result.append(source[start...])
        return result
    }

    var hasChanges: Bool { !appended.isEmpty }

    func finish() throws -> Data {
        guard let root = trailer["Root"], !appended.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
        var output = source
        output.append(10)
        var offsets: [(PDFObjectReference, Int)] = []
        for reference in appended.keys.sorted(by: { $0.number < $1.number }) {
            offsets.append((reference, output.count))
            output.append(Data("\(reference.number) \(reference.generation) obj\n".utf8))
            output.append(appended[reference]!)
            output.append(Data("\nendobj\n".utf8))
        }
        let newXref = output.count
        output.append(Data("xref\n".utf8))
        for (entry, position) in offsets {
            output.append(Data("\(entry.number) 1\n".utf8))
            output.append(Data(String(format: "%010d %05d n \n", position, entry.generation).utf8))
        }
        var newTrailer: [String: Data] = [
            "Root": raw(root), "Size": Data(String(nextObject).utf8), "Prev": Data(String(startXref).utf8),
        ]
        for key in ["Info", "ID"] {
            if let value = trailer[key] { newTrailer[key] = raw(value) }
        }
        output.append(Data("trailer\n".utf8))
        output.append(serialize(newTrailer))
        output.append(Data("\nstartxref\n\(newXref)\n%%EOF\n".utf8))
        return output
    }

    mutating func importAppearance(_ value: PDFAppearanceValue, resources: [PDFAppearanceResource],
                                           references: inout [Int: PDFObjectReference]) -> Data {
        switch value {
        case .raw(let bytes):
            return bytes
        case .array(let elements):
            var bytes = Data("[".utf8)
            for element in elements {
                bytes.append(32)
                bytes.append(importAppearance(element, resources: resources, references: &references))
            }
            bytes.append(Data(" ]".utf8))
            return bytes
        case .dictionary(let entries):
            let values = entries.mapValues { importAppearance($0, resources: resources, references: &references) }
            return serialize(values)
        case .reference(let index):
            if let reference = references[index] { return Data(reference.token.utf8) }
            let reference = append(Data())
            references[index] = reference
            let resource = resources[index]
            var bytes = importAppearance(.dictionary(resource.dictionary), resources: resources, references: &references)
            if let stream = resource.stream {
                bytes.append(Data("\nstream\n".utf8))
                bytes.append(stream)
                bytes.append(Data("\nendstream".utf8))
            }
            appended[reference] = bytes
            return Data(reference.token.utf8)
        }
    }

    mutating func append(_ value: Data) -> PDFObjectReference {
        let reference = PDFObjectReference(number: nextObject, generation: 0)
        nextObject += 1
        appended[reference] = value
        return reference
    }

    func dictionary(_ value: PDFValue) throws -> [String: PDFValue] {
        guard case .dictionary(let items) = try resolved(value).kind else { throw ReaderFailure.unsupportedPDFEdit }
        return items
    }

    func resolved(_ value: PDFValue) throws -> PDFValue {
        guard case .reference(let reference) = value.kind else { return value }
        return try object(reference)
    }

    func object(_ reference: PDFObjectReference) throws -> PDFValue {
        guard let offset = objects[reference] else { throw ReaderFailure.unsupportedPDFEdit }
        var scanner = PDFScanner(bytes: source, cursor: offset)
        guard Int(try scanner.token()) == reference.number, Int(try scanner.token()) == reference.generation,
              try scanner.token() == "obj" else { throw ReaderFailure.unsupportedPDFEdit }
        return try scanner.value()
    }

    func raw(_ value: PDFValue) -> Data { source.subdata(in: value.range) }

    func serialize(_ fields: [String: Data]) -> Data {
        var bytes = Data("<<".utf8)
        for key in fields.keys.sorted() {
            bytes.append(Data(" /\(key) ".utf8))
            if let value = fields[key] { bytes.append(value) }
        }
        bytes.append(Data(" >>".utf8))
        return bytes
    }
}

extension ReaderPDFPageContent {
    private struct ChildDraw {
        let object: Object
        let chain: [FormInvocation]
        let range: Range<Int>
        let placement: CGAffineTransform
        let clip: CGRect
    }

    private static func children(on ref: CGPDFPage) throws -> [ChildDraw] {
        let failure = ReaderFailure.unsupportedPDFEdit
        var remaining = 32 * 1024 * 1024
        var forms = 512
        var result = [ChildDraw]()
        func visit(_ data: Data, objects: CGPDFDictionaryRef?, transform: CGAffineTransform, clip: CGRect,
                   chain: [FormInvocation], path: String) throws {
            guard data.count <= remaining, chain.count <= 12 else { throw failure }
            remaining -= data.count
            var scanner = PDFScanner(bytes: data, cursor: 0)
            while let token = try scanner.contentValue() {
                if token.keyword == "BI" { _ = try scanner.inlineImage() }
                if token.keyword == "W" || token.keyword == "W*" { return }
            }
            let draws = try imageDraws(in: data, resources: objects, grouped: true)
            for (slot, draw) in draws.enumerated() {
                try Task.checkCancellation()
                let key = path + "/" + String(slot)
                let placement = (draw.caller ?? draw.image.transform).concatenating(transform)
                if draw.image.id.name.hasPrefix("/form/") {
                    let name = String(draw.image.id.name.dropFirst(6))
                    var stream: CGPDFStreamRef?
                    var resources: CGPDFDictionaryRef?
                    var nested: CGPDFDictionaryRef?
                    guard let objects, !name.contains("#"), CGPDFDictionaryGetStream(objects, name, &stream),
                          let stream, let dict = CGPDFStreamGetDictionary(stream),
                          CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources else { continue }
                    CGPDFDictionaryGetDictionary(resources, "XObject", &nested)
                    let (matrix, box) = try formGeometry(dict, failure: failure)
                    let next = matrix.concatenating(placement)
                    let limit = clip.intersection(box.applying(next))
                    guard !limit.isEmpty, (next.a == 0 && next.d == 0) || (next.b == 0 && next.c == 0) else { continue }
                    guard forms > 0 else { throw failure }
                    forms -= 1
                    var format = CGPDFDataFormat.raw
                    guard let bytes = CGPDFStreamCopyData(stream, &format) as Data?, format == .raw else { throw failure }
                    let step = FormInvocation(name: name, range: draw.range, content: bytes)
                    try visit(bytes, objects: nested, transform: next, clip: limit, chain: chain + [step], path: key)
                } else if !chain.isEmpty {
                    let bounds = PlacedImage.unitSquare.applying(placement)
                    guard clip.contains(bounds) else { continue }
                    guard result.count < 4096 else { throw failure }
                    let item = Object(bounds: bounds, text: nil, image: .init(name: key, occurrence: 0))
                    result.append(.init(object: item, chain: chain, range: draw.range, placement: placement, clip: clip))
                }
            }
        }
        try visit(ReaderPDFBodyText.pageContent(ref), objects: imageResources(on: ref), transform: .identity,
                  clip: PageGeometry(ref).userBounds, chain: [], path: "/child")
        return result
    }

    static func objects(on page: CGPDFPage) throws -> [Object] {
        let geometry = try PageGeometry(page)
        // Inline image streams may not have an interpretable text layer.
        // In that case expose only drawings with independently located operators.
        let lines = try? PDFReadingPage.nativeText(on: page).lines(geometry: geometry)
        let images = try imageDraws(in: ReaderPDFBodyText.pageContent(page),
                                    resources: imageResources(on: page), grouped: true)
        var result = (lines ?? []).compactMap { line -> Object? in
            guard !ReaderPDFBodyText.comparable(line.text).isEmpty else { return nil }
            return Object(bounds: line.bounds, text: line.text, image: nil)
        }
        result += images.map { Object(bounds: $0.image.bounds, text: nil, image: $0.image.id) }
        if images.contains(where: { $0.image.id.name.hasPrefix("/form/") }) {
            result += (try? children(on: page).map(\.object)) ?? []
        }
        return result
    }

    static func translate(_ edit: Translation, on index: Int, into file: URL) throws {
        let failure = ReaderFailure.unsupportedPDFEdit
        let source = try Data(contentsOf: file)
        guard ((2...256).contains(edit.items.count) || (edit.items.count == 1 && edit.items[0].isChild)),
              edit.dx.isFinite, edit.dy.isFinite, edit.dx != 0 || edit.dy != 0,
              let doc = PDFCore.PDFDocument(data: source), doc.allowsDocumentChanges,
              let raw = doc.page(at: index)?.pageRef
        else { throw failure }
        defer { withExtendedLifetime(doc) {} }
        let crop = try PageGeometry(raw).userBounds
        var content = try ReaderPDFBodyText.pageContent(raw)
        let original = try objects(on: raw)
        let operators = try PDFBodyTextShows(content, isolateLines: true)
        var changes = [Range<Int>: Data]()
        var selected = Set<Int>()
        func local(_ transform: CGAffineTransform) throws -> CGPoint {
            let det = transform.a * transform.d - transform.b * transform.c
            guard abs(det) > 1e-8 else { throw failure }
            let point = CGPoint(x: (edit.dx * transform.d - edit.dy * transform.c) / det,
                                y: (edit.dy * transform.a - edit.dx * transform.b) / det)
            guard abs(point.x) < 1e7, abs(point.y) < 1e7 else { throw failure }
            return point
        }
        func numbers(_ values: [CGFloat]) -> String {
            values.map { String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), Double($0)) }.joined(separator: " ")
        }
        if let item = edit.items.first(where: \.isChild) {
            guard edit.items.count == 1, let child = try children(on: raw).first(where: { $0.object == item }),
                  var body = child.chain.last?.content else { throw failure }
            let target = item.bounds.offsetBy(dx: edit.dx, dy: edit.dy)
            guard child.clip.contains(target) else { throw failure }
            let delta = try local(child.placement)
            let prefix = Data("q 1 0 0 1 \(numbers([delta.x, delta.y])) cm ".utf8)
            let replacement = prefix + body[child.range] + Data(" Q".utf8)
            body.replaceSubrange(child.range, with: replacement)
            var writer = try IncrementalPDF(source: source)
            try writer.moveChild(on: index, pageContent: content, chain: child.chain, leaf: body)
            let result = try writer.finish()
            guard let provider = CGDataProvider(data: result as CFData), let check = CGPDFDocument(provider),
                  check.numberOfPages == doc.pageCount, let updated = check.page(at: index + 1) else { throw failure }
            defer { withExtendedLifetime(check) {} }
            let before = original.filter(\.isChild)
            let proof = try objects(on: updated)
            // Copy-on-write renames the edited Form and renumbers later uses of
            // the original resource. Compare invocation order and geometry.
            let unchanged = original.filter { !$0.isChild }
            let checked = proof.filter { !$0.isChild }
            guard unchanged.count == checked.count, zip(unchanged, checked).allSatisfy({ old, new in
                old.isForm ? new.isForm && old.bounds == new.bounds : old == new
            }) else { throw failure }
            let after = proof.filter(\.isChild)
            guard before.count == after.count else { throw failure }
            for (old, new) in zip(before, after) {
                let expected = old == item ? target : old.bounds
                guard old.image == new.image, abs(new.bounds.minX - expected.minX) < 0.1,
                      abs(new.bounds.minY - expected.minY) < 0.1, abs(new.bounds.width - expected.width) < 0.1,
                      abs(new.bounds.height - expected.height) < 0.1 else { throw failure }
            }
            try result.write(to: file, options: .atomic)
            return
        }
        func setMatrix(_ position: PDFBodyTextShows.Position, delta: CGPoint) throws {
            let m = position.matrix
            let values = [m.a, m.b, m.c, m.d, m.tx + delta.x, m.ty + delta.y]
            guard values.allSatisfy({ abs($0) < 1e7 }) else { throw failure }
            changes[position.range] = Data((" " + numbers(values) + " Tm ").utf8)
        }
        guard operators.relativeStarts.count <= 50_000 else { throw failure }
        if edit.items.contains(where: { $0.text != nil }) {
            for start in operators.relativeStarts { try setMatrix(start, delta: .zero) }
        }
        let draws = try imageDraws(in: content, resources: imageResources(on: raw), grouped: true)
        for item in edit.items {
            try Task.checkCancellation()
            guard let id = original.firstIndex(of: item), original.lastIndex(of: item) == id,
                  selected.insert(id).inserted, crop.contains(item.bounds.offsetBy(dx: edit.dx, dy: edit.dy)) else { throw failure }
            if item.text != nil, edit.items.contains(where: { $0.isForm && $0.bounds.intersects(item.bounds) }) {
                throw failure
            }
            if let image = item.image {
                guard let draw = draws.first(where: { $0.image.id == image }) else { throw failure }
                let delta = try local(draw.caller ?? draw.image.transform)
                var value = Data("q 1 0 0 1 \(numbers([delta.x, delta.y])) cm ".utf8)
                value.append(content[draw.range])
                value.append(Data(" Q".utf8))
                changes[draw.range] = value
            } else {
                for show in try operators.line(near: item.bounds) {
                    guard let position = show.position else { throw failure }
                    try setMatrix(position, delta: local(position.graphics))
                }
            }
        }
        var rebuilt = Data()
        var cursor = 0
        for (range, value) in changes.sorted(by: { $0.key.lowerBound < $1.key.lowerBound }) {
            guard range.lowerBound >= cursor else { throw failure }
            rebuilt.append(content[cursor..<range.lowerBound])
            rebuilt.append(value)
            cursor = range.upperBound
        }
        rebuilt.append(content[cursor...])
        content = rebuilt
        var writer = try IncrementalPDF(source: source)
        try writer.replaceBodyContent(content, generated: nil, on: index)
        let result = try writer.finish()
        guard let proof = CGDataProvider(data: result as CFData), let reopened = CGPDFDocument(proof),
              reopened.numberOfPages == doc.pageCount, let revised = reopened.page(at: index + 1) else { throw failure }
        defer { withExtendedLifetime(reopened) {} }
        var remaining = try objects(on: revised)
        guard remaining.count == original.count else { throw failure }
        let forms = edit.items.filter(\.isForm)
        for (id, item) in original.enumerated() {
            // Move the outer invocation once. Its text is also enumerated
            // as page lines, so account for these when checking the result.
            let insideForm = (item.text != nil || item.isChild) && forms.contains { $0.bounds.contains(item.bounds) }
            let target = selected.contains(id) || insideForm ? item.bounds.offsetBy(dx: edit.dx, dy: edit.dy) : item.bounds
            guard let match = remaining.firstIndex(where: {
                $0.text == item.text && $0.image == item.image && abs($0.bounds.minX - target.minX) < 0.1 &&
                abs($0.bounds.minY - target.minY) < 0.1 && abs($0.bounds.width - target.width) < 0.1 &&
                abs($0.bounds.height - target.height) < 0.1
            }) else { throw failure }
            remaining.remove(at: match)
        }
        try result.write(to: file, options: .atomic)
    }
}
