import Foundation
@_spi(PDFRendering) import GraphicsCore
import PDFObjectStore

enum PDFBilevel {
    static func decode(_ data: Data, image: PDFObjectRef, filter: String, options: PDFObjectRef?) throws -> Data {
        try Task.checkCancellation()
        let width = try require(image["Width"]?.integer, "bilevel width")
        let height = try require(image["Height"]?.integer, "bilevel height")
        guard (1...65535).contains(width), (1...65535).contains(height), width * height <= 64 << 20,
              (1...64 << 20).contains(data.count), image["BitsPerComponent"]?.integer == 1 ||
                (image.value.dictionary?["BitsPerComponent"] == nil && image["ImageMask"]?.value.raw == Data("true".utf8))
        else { throw PDFUnsupported("bilevel image dimensions or depth") }
        let count = ((width + 7) >> 3) * height
        let jbig = filter == "JBIG2Decode"
        var k = 0, damaged = 0
        var settings = [String: Bool]()
        var globals = Data()
        if let options, options.value.raw != Data("null".utf8) {
            let fields = try require(options.value.dictionary, "bilevel parameters")
            if jbig {
                if fields["JBIG2Globals"] != nil {
                    let stream = try require(options["JBIG2Globals"], "JBIG2 globals")
                    guard stream.reference != image.reference else { throw PDFUnsupported("recursive JBIG2 globals") }
                    globals = try stream.decodedResource(limit: 16 << 20)
                }
            } else {
                for key in ["K", "Columns", "Rows", "DamagedRowsBeforeError"] where fields[key] != nil {
                    let n = try require(options[key]?.integer, key)
                    switch key {
                    case "K": k = n
                    case "Columns" where n == width, "Rows" where n == 0 || n == height: break
                    case "DamagedRowsBeforeError" where n >= 0: damaged = n
                    default: throw PDFUnsupported("fax parameter " + key)
                    }
                }
                for key in ["EndOfLine", "EncodedByteAlign", "EndOfBlock", "BlackIs1"] where fields[key] != nil {
                    let token = try require(options[key]?.value.raw)
                    guard token == Data("false".utf8) || token == Data("true".utf8) else { throw PDFUnsupported(key) }
                    settings[key] = token == Data("true".utf8)
                }
            }
        }
        do {
            let pixels: Data
            if jbig {
                pixels = try ImageDecoder.jbig2Samples(data, globals: globals, width: width, height: height)
            } else {
                pixels = try ImageDecoder.faxSamples(data, width: width, height: height, k: k,
                    endOfLine: settings["EndOfLine"] ?? false, byteAlign: settings["EncodedByteAlign"] ?? false,
                    blackIsOne: settings["BlackIs1"] ?? false, damagedRowsBeforeError: damaged)
            }
            guard pixels.count == count else { throw PDFUnsupported("bilevel row size") }
            return pixels
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PDFUnsupported(filter + " image: " + String(describing: error))
        }
    }
}
