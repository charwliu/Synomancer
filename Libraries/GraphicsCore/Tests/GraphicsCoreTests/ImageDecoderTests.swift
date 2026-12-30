import XCTest
import class GraphicsCore.ImageAnimationDecoder
@_spi(Rendering) @_spi(PDFRendering) import enum GraphicsCore.ImageDecoder
import struct GraphicsCore.ImageID
import struct GraphicsCore.RGBColor
import class GraphicsCore.RasterPixels

final class ImageDecoderTests: XCTestCase {
    // Lossless 2x1 OpenJPEG fixtures, one resolution, no chroma subsampling.
    func testJPEG2000ContainerAndCodestream() throws {
        let jp2 = try XCTUnwrap(Data(base64Encoded: rgbJP2, options: .ignoreUnknownCharacters))
        let start = try XCTUnwrap(jp2.range(of: Data("jp2c".utf8))).upperBound
        let j2k = Data(jp2[start...])
        for (data, mime) in [(jp2, "image/jp2"), (j2k, "image/j2k")] {
            let info = try XCTUnwrap(ImageDecoder.decode(data, mimeType: mime))
            XCTAssertEqual(info.size.width, 2)
            XCTAssertEqual(info.size.height, 1)
            XCTAssertEqual(info.frameCount, 1)
            XCTAssertNil(info.pixels)
            let pixels = try XCTUnwrap(ImageDecoder.decode(data, mimeType: mime, maxSize: 8)?.pixels)
            XCTAssertEqual(Array(pixels.bytes), [255, 0, 0, 255, 0, 255, 0, 255])
            let small = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 1)?.pixels)
            XCTAssertEqual(Array(small.bytes), [128, 128, 0, 255])
            XCTAssertNil(ImageDecoder.decode(data, frameIndex: 1))
            XCTAssertNil(ImageDecoder.decode(data, mimeType: "image/jpeg"))
            XCTAssertNil(ImageDecoder.decode(data.dropLast(8), maxSize: 2))
        }
        var oversized = j2k
        oversized.replaceSubrange(8..<12, with: [0, 0, 128, 1])
        XCTAssertNil(ImageDecoder.decode(oversized))
        var tiled = j2k
        tiled.replaceSubrange(8..<12, with: [0, 0, 16, 1])
        tiled.replaceSubrange(24..<28, with: [0, 0, 0, 1])
        XCTAssertNil(ImageDecoder.decode(tiled))
        var invalid = jp2
        invalid.replaceSubrange((start-8)..<(start-4), with: [0, 0, 0, 4])
        XCTAssertNil(ImageDecoder.decode(invalid))
    }

    func testJPEG2000PaletteExpansionLimit() throws {
        let source = try XCTUnwrap(Data(base64Encoded: grayJP2, options: .ignoreUnknownCharacters))
        let header = try XCTUnwrap(source.range(of: Data("jp2h".utf8))).lowerBound
        let end = try XCTUnwrap(source.range(of: Data("jp2c".utf8))).lowerBound - 4
        // One codestream component can expand to many full-size palette planes.
        func palette(_ columns: UInt8) -> Data {
            var data = source
            let size = 11 + columns * 2
            data[header - 1] += size
            data.insert(contentsOf: [0, 0, 0, size] + Array("pclr".utf8) + [0, 1, columns]
                + Array(repeating: UInt8(7), count: Int(columns))
                + Array(repeating: UInt8(0), count: Int(columns)), at: end)
            return data
        }
        XCTAssertNotNil(ImageDecoder.decode(palette(4)))
        XCTAssertNil(ImageDecoder.decode(palette(5)))
    }

    func testJPEG2000PrecisionAndAlpha() throws {
        let gray = try XCTUnwrap(Data(base64Encoded: grayJP2, options: .ignoreUnknownCharacters))
        let alpha = try XCTUnwrap(Data(base64Encoded: alphaJP2, options: .ignoreUnknownCharacters))
        let mono = try XCTUnwrap(ImageDecoder.decode(gray, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(mono.bytes), [128, 128, 128, 255, 255, 255, 255, 255])
        let rgba = try XCTUnwrap(ImageDecoder.decode(alpha, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(rgba.bytes), [128, 0, 0, 128, 0, 255, 0, 255])
        let small = try XCTUnwrap(ImageDecoder.decode(alpha, maxSize: 1)?.pixels)
        XCTAssertEqual(Array(small.bytes), [64, 128, 0, 192])
    }

    func testPDFJPEG2000Samples() throws {
        let gray = try XCTUnwrap(Data(base64Encoded: grayJP2, options: .ignoreUnknownCharacters))
        let alpha = try XCTUnwrap(Data(base64Encoded: alphaJP2, options: .ignoreUnknownCharacters))
        let ink = try XCTUnwrap(Data(base64Encoded: cmykJP2, options: .ignoreUnknownCharacters))
        func samples(_ bytes: Data, _ count: Int?) -> Data? {
            ImageDecoder.jpeg2000Samples(bytes, width: 2, height: 1, components: count)
        }
        XCTAssertEqual(samples(gray, 1), Data([128, 255]))
        XCTAssertEqual(samples(gray, nil), Data([128, 128, 128, 255, 255, 255]))
        XCTAssertEqual(samples(ink, nil), Data([0, 255, 255, 0, 0, 0]))
        XCTAssertEqual(samples(ink, 4)?.prefix(4), Data([255, 0, 0, 0]))
        XCTAssertNil(samples(ink, 3))
        XCTAssertNil(samples(alpha, nil))
        XCTAssertNil(samples(alpha, 4))
        XCTAssertNil(samples(Data(gray.prefix(42)), 1))
    }

    func testJPEG2000ColorModels() throws {
        // Independent components with JP2 enumerated color spaces 18 (sYCC) and 12 (CMYK).
        let ycc = try XCTUnwrap(Data(base64Encoded: yccJP2, options: .ignoreUnknownCharacters))
        let cmyk = try XCTUnwrap(Data(base64Encoded: cmykJP2, options: .ignoreUnknownCharacters))
        let rgb = try XCTUnwrap(ImageDecoder.decode(ycc, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(rgb.bytes), [254, 0, 0, 255, 128, 128, 128, 255])
        let ink = try XCTUnwrap(ImageDecoder.decode(cmyk, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(ink.bytes), [0, 255, 255, 255, 0, 0, 0, 255])
    }

    private let yccJP2 = """
    AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIAAwcHAAAAAAAP
    Y29scgEAAAAAABIAAACVanAyY/9P/1EALwAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAAAwcBAQcB
    AQcBAf9SAAwAAAABAAAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AA
    CgAAAAAAHQAB/5PH1AQGa8fUBAfbz7QIBB//2Q==
    """

    private let cmykJP2 = """
    AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIABAcHAAAAAAAP
    Y29scgEAAAAAAAwAAACganAyY/9P/1EAMgAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAABAcBAQcB
    AQcBAQcBAf9SAAwAAAABAAAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40
    /5AACgAAAAAAJQAB/5PfgCALsop/34AQCT/fgBAJP9+AGAWi3f/Z
    """

    private let rgbJP2 = """
    AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIAAwcHAAAAAAAP
    Y29scgEAAAAAABAAAACWanAyY/9P/1EALwAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAAAwcBAQcB
    AQcBAf9SAAwAAAABAQAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AA
    CgAAAAAAHgAB/5PPtAwHg3/fgBAMBd+AEABX/9k=
    """

    private let grayJP2 = """
    AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIAAQ8HAAAAAAAP
    Y29scgEAAAAAABEAAACGanAyY/9P/1EAKQAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAAAQ8BAf9S
    AAwAAAABAAAEBAAB/1wABECA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AACgAAAAAA
    FAAB/5PP/DAICxv/2Q==
    """

    private let alphaJP2 = """
    AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIABAcHAAAAAAAP
    Y29scgEAAAAAABAAAACeanAyY/9P/1EAMgAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAABAcBAQcB
    AQcBAQcBAf9SAAwAAAABAQAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40
    /5AACgAAAAAAIwAB/5PPtAwHg3/fgBAMBd+AEABXz7QICxf/2Q==
    """

    func testSharedColorAndRasterContract() throws {
        let color = try XCTUnwrap(RGBColor(.init(-0.25, 0.5, 1.5, 0.75), in: .extendedSRGB))
        XCTAssertEqual(try color.boundedSRGBA().components, .init(0, 0.5, 1, 0.75))
        XCTAssertEqual(color.converted(to: .linearP3)?.alpha, 0.75)
        XCTAssertNil(color.withAlpha(1.1))
        let bytes = Data([64, 128, 0, 0])
        XCTAssertNil(RasterPixels(width: 2, height: 1, bytesPerRow: 4, bytes: bytes))
        XCTAssertNil(RasterPixels(width: 1, height: 2, bytesPerRow: 4, bytes: bytes))
        let mask = try XCTUnwrap(RasterPixels(width: 2, height: 1, bytesPerRow: 4, bytes: bytes, isMask: true))
        XCTAssertTrue(mask.isMask)
        XCTAssertEqual(mask.bytesPerRow, 4)
        XCTAssertEqual(mask.space, .sRGB)
        let data = try XCTUnwrap(Data(base64Encoded: png, options: .ignoreUnknownCharacters))
        let metadata = try XCTUnwrap(ImageDecoder.decode(data))
        XCTAssertNil(metadata.pixels)
        XCTAssertEqual(metadata.frameCount, 1)
        XCTAssertNil(ImageDecoder.decode(data, frameIndex: -1))
    }

    // Synthetic linear-light sRGB primaries (gamma 1) and D65 gray profiles.
    // The color value 128 maps to sRGB 188, or 94 at half opacity.
    func testEmbeddedProfilesAndPremultiplication() throws {
        for (mime, sample) in [("image/webp", webp), ("image/png", png)] {
            let data = try XCTUnwrap(Data(base64Encoded: sample, options: .ignoreUnknownCharacters))
            let pixels = try XCTUnwrap(ImageDecoder.decode(data, mimeType: mime, maxSize: 2)?.pixels)
            XCTAssertEqual(Array(pixels.bytes), [94, 94, 94, 128, 0, 0, 0, 255], mime)
            let small = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 1)?.pixels)
            XCTAssertEqual(Array(small.bytes), [47, 47, 47, 192], mime)
            XCTAssertNil(ImageDecoder.decode(data.prefix(data.count / 2), maxSize: 2))
        }
        let gray = try XCTUnwrap(Data(base64Encoded: grayPNG, options: .ignoreUnknownCharacters))
        let pixels = try XCTUnwrap(ImageDecoder.decode(gray, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(pixels.bytes), [188, 188, 188, 255, 0, 0, 0, 255])
    }

    func testTIFFLZWOrientationAndBounds() throws {
        let data = try XCTUnwrap(Data(base64Encoded: tiff, options: .ignoreUnknownCharacters))
        let info = try XCTUnwrap(ImageDecoder.decode(data, mimeType: "image/tiff"))
        XCTAssertNil(info.pixels)
        XCTAssertEqual(info.size, .init(width: 1, height: 2))
        let pixels = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 8)?.pixels)
        XCTAssertEqual(pixels.width, 1)
        XCTAssertEqual(pixels.height, 2)
        XCTAssertEqual(Array(pixels.bytes), [188, 188, 188, 255, 0, 0, 0, 255])
        XCTAssertNil(ImageDecoder.decode(data.prefix(16), maxSize: 1))
        XCTAssertNil(ImageDecoder.decode(data, mimeType: "image/webp"))
        var broken = data
        broken.replaceSubrange(4..<8, with: [255, 255, 255, 255])
        XCTAssertNil(ImageDecoder.decode(broken, maxSize: 1))
    }

    func testTIFFStraightAlphaBeforeConversion() throws {
        let data = try XCTUnwrap(Data(base64Encoded: rgbaTIFF, options: .ignoreUnknownCharacters))
        let pixels = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(pixels.bytes), [94, 94, 94, 128, 2, 2, 2, 3])
        var huge = data
        huge.replaceSubrange(18..<22, with: [255, 255, 0, 0])
        XCTAssertNil(ImageDecoder.decode(huge))
    }

    func testReverseOrderJPEGFragments() throws {
        var data = try XCTUnwrap(Data(base64Encoded: jpeg, options: .ignoreUnknownCharacters))
        let pixels = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 1)?.pixels)
        XCTAssertEqual(Array(pixels.bytes), [188, 188, 188, 255])
        data[18] = 1 // duplicate sequence number invalidates only the profile
        let original = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 1)?.pixels)
        XCTAssertEqual(Array(original.bytes), [128, 128, 128, 255])
    }

    private let webp = """
        UklGRnICAABXRUJQVlA4WAoAAAAwAAAAAQAAAAAASUNDUDgCAAAAAAI4bGNtcwRAAABtbnRyUkdCIFhZWiAH6gAMABsADwAVAA9h
        Y3NwQVBQTAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA9tYAAQAAAADTLWxjbXMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAtkZXNjAAABCAAAADRjcHJ0AAABPAAAAEx3dHB0AAABiAAAABRjaGFkAAABnAAAACxyWFlaAAAB
        yAAAABRiWFlaAAAB3AAAABRnWFlaAAAB8AAAABRyVFJDAAACBAAAABBnVFJDAAACBAAAABBiVFJDAAACBAAAABBjaHJtAAACFAAA
        ACRtbHVjAAAAAAAAAAEAAAAMZW5VUwAAABgAAAAcAFIARwBCACAAYgB1AGkAbAB0AC0AaQBubWx1YwAAAAAAAAABAAAADGVuVVMA
        AAAwAAAAHABOAG8AIABjAG8AcAB5AHIAaQBnAGgAdAAsACAAdQBzAGUAIABmAHIAZQBlAGwAeVhZWiAAAAAAAAD21gABAAAAANMt
        c2YzMgAAAAAAAQxCAAAF3v//8yUAAAeTAAD9kP//+6H///2iAAAD3AAAwG5YWVogAAAAAAAAb6AAADj1AAADkFhZWiAAAAAAAAAk
        nwAAD4QAALbDWFlaIAAAAAAAAGKXAAC3hwAAGNlwYXJhAAAAAAAAAAAAAQAAY2hybQAAAAAAAwAAAACj1wAAVHsAAEzNAACZmgAA
        JmYAAA9cVlA4TBMAAAAvAQAAEA9QwAIW8H+AESoQ0f8AAA==
        """

    private let png = """
        iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAABY2lDQ1BsaW5lYXIAAHicdZG9S8NQFMVPP6SChTpUEHToUJ1aEHXo
        4KB16FKk1AoqLslr2gpJGpKUUlwFHQsOogh+/Q+6Ci4uToIiiH+AkyC6SInnGbFF7A1598fhnfvevQ8IZnRhOOF5wDBdu5jLJlbX
        1hORF0QxhhhGEFOEYy0UCnn0jY97BGS+S8ta/ff9G0NlzRFAYJA8KyzbJc+R803XkrxLjouaUiYfkVM2L0i+kbrq85Pkqs+vku1S
        cREIhsnD1R5We1jUbIMcJycNvSF+7iM7iWrmyjLzKP9xFJFDFgmoaGATOlykmc0+nqlvzxLqdAiuFlqwub+KGp0pqg040Jgr1DV+
        Olpy5n9n6VRmpv3q0Sww8Ox5bxNAZA/otD3v89TzOmdAiL1fmV1//QTIvFNvd7XkMRDbBi6uu5q6D1zusMVHS7GV39fg2f5cGCG5
        nD8ApS0+xy1wcAhMVlhr4wuNiWL+23It4wAAAA9JREFUeJxjaAACBgaG/wAOCAMA3gtsOgAAAABJRU5ErkJggg==
        """

    private let grayPNG = """
        iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAAAAADRSSBWAAAA3WlDQ1BsaW5lYXIAAHicdZC9CsIwFIVPQXAp1EEd1MEHUHASR8XB
        pYi/oOJSY/3Btoa0RXwvH8NN8CHETXD2pIqT3nBzLod8N7kBjLkn/DDVBPwgUp1BazqZzsrpG0wUYSEHyxGhbPV6Nv7G8wpD66Wq
        e/0/9zNSSzcU1BOzLqSKqHemfYgka6PBOrsbDdqs9RsyvheLD6tvNd1gPKQWmCWsoeDgiDIWiLGFhwhVasD5fnO1hOtiT0Zwl6QV
        iTU2ZCt0Y4RwqSv6LpeHo/6jd6tHP+lm5M/SUc53Knov4W0yLz/2Mh8AAAALSURBVHicY2hgAAABAwCBPkzFkwAAAABJRU5ErkJg
        gg==
        """

    private let tiff = """
        SUkqABAAAACAICBACCQEAAwAAAEDAAEAAAACAAAAAQEDAAEAAAABAAAAAgEDAAMAAACmAAAAAwEDAAEAAAAFAAAABgEDAAEAAAAC
        AAAAEQEEAAEAAAAIAAAAEgEDAAEAAAAGAAAAFQEDAAEAAAADAAAAFgEDAAEAAAABAAAAFwEEAAEAAAAHAAAAHAEDAAEAAAABAAAA
        c4cHADgCAACsAAAAAAAAAAgACAAIAAAAAjhsY21zBEAAAG1udHJSR0IgWFlaIAfqAAwAGwAPABUAD2Fjc3BBUFBMAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAD21gABAAAAANMtbGNtcwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAC2Rlc2MAAAEIAAAANGNwcnQAAAE8AAAATHd0cHQAAAGIAAAAFGNoYWQAAAGcAAAALHJYWVoAAAHIAAAAFGJYWVoAAAHcAAAA
        FGdYWVoAAAHwAAAAFHJUUkMAAAIEAAAAEGdUUkMAAAIEAAAAEGJUUkMAAAIEAAAAEGNocm0AAAIUAAAAJG1sdWMAAAAAAAAAAQAA
        AAxlblVTAAAAGAAAABwAUgBHAEIAIABiAHUAaQBsAHQALQBpAG5tbHVjAAAAAAAAAAEAAAAMZW5VUwAAADAAAAAcAE4AbwAgAGMA
        bwBwAHkAcgBpAGcAaAB0ACwAIAB1AHMAZQAgAGYAcgBlAGUAbAB5WFlaIAAAAAAAAPbWAAEAAAAA0y1zZjMyAAAAAAABDEIAAAXe
        ///zJQAAB5MAAP2Q///7of///aIAAAPcAADAblhZWiAAAAAAAABvoAAAOPUAAAOQWFlaIAAAAAAAACSfAAAPhAAAtsNYWVogAAAA
        AAAAYpcAALeHAAAY2XBhcmEAAAAAAAAAAAABAABjaHJtAAAAAAADAAAAAKPXAABUewAATM0AAJmaAAAmZgAAD1w=
        """

    private let jpeg = """
        /9j/4gEcSUNDX1BST0ZJTEUAAgIAYgB1AGkAbAB0AC0AaQBubWx1YwAAAAAAAAABAAAADGVuVVMAAAAwAAAAHABOAG8AIABjAG8A
        cAB5AHIAaQBnAGgAdAAsACAAdQBzAGUAIABmAHIAZQBlAGwAeVhZWiAAAAAAAAD21gABAAAAANMtc2YzMgAAAAAAAQxCAAAF3v//
        8yUAAAeTAAD9kP//+6H///2iAAAD3AAAwG5YWVogAAAAAAAAb6AAADj1AAADkFhZWiAAAAAAAAAknwAAD4QAALbDWFlaIAAAAAAA
        AGKXAAC3hwAAGNlwYXJhAAAAAAAAAAAAAQAAY2hybQAAAAAAAwAAAACj1wAAVHsAAEzNAACZmgAAJmYAAA9c/+IBPElDQ19QUk9G
        SUxFAAECAAACOGxjbXMEQAAAbW50clJHQiBYWVogB+oADAAbAA8AFQAPYWNzcEFQUEwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        APbWAAEAAAAA0y1sY21zAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAALZGVzYwAAAQgAAAA0
        Y3BydAAAATwAAABMd3RwdAAAAYgAAAAUY2hhZAAAAZwAAAAsclhZWgAAAcgAAAAUYlhZWgAAAdwAAAAUZ1hZWgAAAfAAAAAUclRS
        QwAAAgQAAAAQZ1RSQwAAAgQAAAAQYlRSQwAAAgQAAAAQY2hybQAAAhQAAAAkbWx1YwAAAAAAAAABAAAADGVuVVMAAAAYAAAAHABS
        AEcAQgAg/+AAEEpGSUYAAQEAAAEAAQAA/9sAQwAIBgYHBgUIBwcHCQkICgwUDQwLCwwZEhMPFB0aHx4dGhwcICQuJyAiLCMcHCg3
        KSwwMTQ0NB8nOT04MjwuMzQy/9sAQwEJCQkMCwwYDQ0YMiEcITIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy
        MjIyMjIyMjIyMjIy/8AAEQgAAQABAwEiAAIRAQMRAf/EABQAAQAAAAAAAAAAAAAAAAAAAAD/xAAUEAEAAAAAAAAAAAAAAAAAAAAA
        /8QAFAEBAAAAAAAAAAAAAAAAAAAAAP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AAAP/9k=
        """

    private let rgbaTIFF = """
        SUkqAAgAAAAMAAABBAABAAAAAgAAAAEBBAABAAAAAQAAAAIBAwAEAAAAngAAAAMBAwABAAAAAQAAAAYBAwABAAAAAgAAABEBBAAB
        AAAApgAAABUBAwABAAAABAAAABYBBAABAAAAAQAAABcBBAABAAAACAAAABwBAwABAAAAAQAAAFIBAwABAAAAAgAAAHOHBwA4AgAA
        rgAAAAAAAAAIAAgACAAIAICAgIBAQEADAAACOGxjbXMEQAAAbW50clJHQiBYWVogB+oADAAbAA8AFQAPYWNzcEFQUEwAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAPbWAAEAAAAA0y1sY21zAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAALZGVzYwAAAQgAAAA0Y3BydAAAATwAAABMd3RwdAAAAYgAAAAUY2hhZAAAAZwAAAAsclhZWgAAAcgAAAAUYlhZWgAAAdwA
        AAAUZ1hZWgAAAfAAAAAUclRSQwAAAgQAAAAQZ1RSQwAAAgQAAAAQYlRSQwAAAgQAAAAQY2hybQAAAhQAAAAkbWx1YwAAAAAAAAAB
        AAAADGVuVVMAAAAYAAAAHABSAEcAQgAgAGIAdQBpAGwAdAAtAGkAbm1sdWMAAAAAAAAAAQAAAAxlblVTAAAAMAAAABwATgBvACAA
        YwBvAHAAeQByAGkAZwBoAHQALAAgAHUAcwBlACAAZgByAGUAZQBsAHlYWVogAAAAAAAA9tYAAQAAAADTLXNmMzIAAAAAAAEMQgAA
        Bd7///MlAAAHkwAA/ZD///uh///9ogAAA9wAAMBuWFlaIAAAAAAAAG+gAAA49QAAA5BYWVogAAAAAAAAJJ8AAA+EAAC2w1hZWiAA
        AAAAAABilwAAt4cAABjZcGFyYQAAAAAAAAAAAAEAAGNocm0AAAAAAAMAAAAAo9cAAFR7AABMzQAAmZoAACZmAAAPXA==
        """

    func testTimedFrames() throws {
        for sample in [animatedGIF, animatedWebP] {
            let data = try XCTUnwrap(Data(base64Encoded: sample, options: .ignoreUnknownCharacters))
            let first = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 2))
            XCTAssertEqual(first.frameCount, 2)
            XCTAssertEqual(first.durationMilliseconds, 70)
            XCTAssertEqual(Array(try XCTUnwrap(first.pixels).bytes.prefix(4)), [255, 0, 0, 255])
            let metadata = try XCTUnwrap(ImageDecoder.decode(data, frameIndex: 1))
            XCTAssertNil(metadata.pixels)
            XCTAssertEqual(metadata.durationMilliseconds, 130)
            let second = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 1, frameIndex: 1))
            XCTAssertEqual(Array(try XCTUnwrap(second.pixels).bytes), [0, 0, 255, 255])
            XCTAssertNil(ImageDecoder.decode(data, frameIndex: 2))
            XCTAssertNil(ImageDecoder.decode(data, frameIndex: -1))
            let cursor = try XCTUnwrap(ImageAnimationDecoder(data, maxSize: 1))
            let poster = try XCTUnwrap(cursor.next())
            let next = try XCTUnwrap(cursor.next())
            XCTAssertEqual(poster.durationMilliseconds, 70)
            XCTAssertEqual(next.durationMilliseconds, 130)
            XCTAssertEqual(next.pixels?.bytes, second.pixels?.bytes)
            XCTAssertEqual(try XCTUnwrap(poster.pixels).bytes, Data([255, 0, 0, 255]))
            XCTAssertNil(cursor.next())
            XCTAssertNil(cursor.next())
            XCTAssertNil(ImageAnimationDecoder(data, maxSize: 0))
        }
    }

    func testJPEGCompressedTIFFAndCMYKProfiles() throws {
        // Page 0 has shared JPEG tables and subsampled YCbCr. Page 1 is CMYK.
        let pages = try XCTUnwrap(Data(base64Encoded: multiTIFF, options: .ignoreUnknownCharacters))
        let first = try XCTUnwrap(ImageDecoder.decode(pages, mimeType: "image/tiff", maxSize: 3))
        XCTAssertEqual(first.frameCount, 2)
        XCTAssertEqual(first.size, .init(width: 3, height: 2))
        let rgb = try XCTUnwrap(first.pixels).bytes
        XCTAssertGreaterThan(rgb[0], 245)
        XCTAssertLessThan(rgb[1], 10)
        XCTAssertLessThan(rgb[2], 10)
        XCTAssertNil(ImageDecoder.decode(pages, frameIndex: 2))

        // Synthetic CMYK-to-Lab LUT maps pure cyan to neutral L*=50, K=0.
        let jpeg = try XCTUnwrap(Data(base64Encoded: inkJPEG, options: .ignoreUnknownCharacters))
        for (data, index) in [(jpeg, 0), (pages, 1)] {
            let image = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 2, frameIndex: index))
            XCTAssertEqual(image.size, .init(width: 2, height: 1))
            let pixel = try XCTUnwrap(image.pixels).bytes
            for c in 0..<3 { XCTAssertEqual(Int(pixel[c]), 119, accuracy: 2) }
            XCTAssertEqual(pixel[3], 255)
        }
    }

    private let animatedGIF = """
        R0lGODlhAgABAPAAAP8AAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABwAAACwAAAAAAgABAAACAgQKACH5BAANAAAALAAAAAAC
        AAEAgAAA/wAAAAICBAoAOw==
        """

    private let animatedWebP = """
        UklGRoQAAABXRUJQVlA4WAoAAAACAAAAAQAAAAAAQU5JTQYAAAAAAP//AABBTk1GKAAAAAAAAAAAAAEAAAAAAEYAAAJWUDhMDwAA
        AC8BAAAABxD9j/4HIqL/AQBBTk1GKAAAAAAAAAAAAAEAAAAAAIIAAABWUDhMDwAAAC8BAAAABxDR//4HIqL/AQA=
        """

    private let multiTIFF = """
        SUkqADYAAAD/2P/AABEIAAIAAwMBIgACEQEDEQH/2gAMAwEAAhEDEQA/AOLooor5k/cT/9kAEgAAAQMAAQAAAAMAAAABAQMAAQAA
        AAIAAAACAQMAAwAAABQBAAADAQMAAQAAAAcAAAAGAQMAAQAAAAYAAAAKAQMAAQAAAAEAAAARAQQAAQAAAAgAAAASAQMAAQAAAAEA
        AAAVAQMAAQAAAAMAAAAWAQMAAQAAAAIAAAAXAQQAAQAAAC0AAAAcAQMAAQAAAAEAAAApAQMAAgAAAAAAAAA+AQUAAgAAAIgDAAA/
        AQUABgAAAJgDAABbAQcAPgIAAEoBAAASAgMAAgAAAAIAAgAUAgUABgAAABoBAADQAwAACAAIAAgAAAAAAAEAAAD/AAAAAQAAAIAA
        AAABAAAA/wAAAAEAAACAAAAAAQAAAP8AAAABAAAA/9j/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4n
        ICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy
        MjIyMjIyMjIyMjIyMjIyMjIyMjL/xAAfAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgv/xAC1EAACAQMDAgQDBQUEBAAAAX0B
        AgMABBEFEiExQQYTUWEHInEUMoGRoQgjQrHBFVLR8CQzYnKCCQoWFxgZGiUmJygpKjQ1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2Rl
        ZmdoaWpzdHV2d3h5eoOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4eLj5OXm5+jp
        6vHy8/T19vf4+fr/xAAfAQADAQEBAQEBAQEBAAAAAAAAAQIDBAUGBwgJCgv/xAC1EQACAQIEBAMEBwUEBAABAncAAQIDEQQFITEG
        EkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1
        dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4
        +fr/2TcaoAAAAAACK4cKAAAAIACF61EAAACAAMP1qAAAAAACzcxMAAAAAAHNzEwAAACAAM3MTAAAAAACj8L1AAAAABD/AAAA/wAA
        ABEAAAEDAAEAAAACAAAAAQEDAAEAAAABAAAAAgEDAAQAAACiBAAAAwEDAAEAAAABAAAABgEDAAEAAAAFAAAACgEDAAEAAAABAAAA
        EQEEAAEAAADIAwAAEgEDAAEAAAABAAAAFQEDAAEAAAAEAAAAFgEDAAEAAAABAAAAFwEEAAEAAAAIAAAAHAEDAAEAAAABAAAAKQED
        AAIAAAABAAAAPgEFAAIAAAAKBgAAPwEFAAYAAAAaBgAATAEDAAEAAAABAAAAc4cHAGABAACqBAAAAAAAAAgACAAIAAgAAAABYGxj
        bXMCEAAAc2NuckNNWUtMYWIgB+oADAAbAA8AJQAjYWNzcEFQUEwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAPbWAAEAAAAA0y1s
        Y21zAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACd3RwdAAAAJwAAAAUQTJCMAAAALAAAACw
        WFlaIAAAAAAAAPbWAAEAAAAA0y1tZnQyAAAAAAQDAgAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAgACAAD/
        /wAA//8AAP//AAD///8AgACAAAAAgACAAP8AgACAAAAAgACAAP8AgACAAAAAgACAAP8AgACAAAAAgACAAH+AgACAAAAAgACAAH+A
        gACAAAAAgACAAH+AgACAAAAAgACAAH+AgACAAAAAgACAAAAA//8AAP//AAD//zcaoAAAAAACK4cKAAAAIACF61EAAACAAMP1qAAA
        AAACzcxMAAAAAAHNzEwAAACAAM3MTAAAAAACj8L1AAAAABA=
        """

    private let inkJPEG = """
        /9j/7gAOQWRvYmUAZAAAAAAC/+IBcElDQ19QUk9GSUxFAAEBAAABYGxjbXMCEAAAc2NuckNNWUtMYWIgB+oADAAbAA8AJQAjYWNz
        cEFQUEwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAPbWAAEAAAAA0y1sY21zAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAACd3RwdAAAAJwAAAAUQTJCMAAAALAAAACwWFlaIAAAAAAAAPbWAAEAAAAA0y1tZnQyAAAAAAQDAgAA
        AQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAgACAAD//wAA//8AAP//AAD///8AgACAAAAAgACAAP8AgACAAAAA
        gACAAP8AgACAAAAAgACAAP8AgACAAAAAgACAAH+AgACAAAAAgACAAH+AgACAAAAAgACAAH+AgACAAAAAgACAAH+AgACAAAAAgACA
        AAAA//8AAP//AAD////bAEMAAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB
        AQEBAQEBAf/bAEMBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB
        Af/AABQIAAEAAgQBEQACEQEDEQEEEQD/xAAVAAEBAAAAAAAAAAAAAAAAAAAJCv/EABQQAQAAAAAAAAAAAAAAAAAAAAD/xAAVAQEB
        AAAAAAAAAAAAAAAAAAAJCv/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAOBAEAAhEDEQQAAD8AF8U6/hfw/9k=
        """

    func testAPNGPartialFramesAndDisposal() throws {
        let encoded = """
            iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAACGFjVEwAAAAEAAAAAHzNZtAAAAAaZmNUTAAAAAAAAAACAAAAAQAA
            AAAAAAAAAAEACgAA+Sm2eQAAAA5JREFUeJxj+M/A8B+EARH3A/3jxfXvAAAAGmZjVEwAAAABAAAAAQAAAAEAAAAAAAAAAAABAAoC
            AYQ9iBAAAAARZmRBVAAAAAJ4nGNgYPjfAAACgwGAULdWegAAABpmY1RMAAAAAwAAAAEAAAABAAAAAQAAAAAAAQAKAQD0D+dsAAAA
            EWZkQVQAAAAEeJxjYPjP8B8ABAEB/5oloioAAAAaZmNUTAAAAAUAAAABAAAAAQAAAAAAAAAAAAEACgAAwVB7lwAAABFmZEFUAAAA
            BnicY2Bg+P8fAAMCAf/s1yrMAAAAAElFTkSuQmCC
            """
        var data = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        let info = try XCTUnwrap(ImageDecoder.decode(data))
        XCTAssertEqual(info.frameCount, 4)
        XCTAssertEqual(info.durationMilliseconds, 100)
        let expected: [[UInt8]] = [
            [255, 0, 0, 255, 255, 0, 0, 255],
            [127, 0, 128, 255, 255, 0, 0, 255],
            [255, 0, 0, 255, 0, 255, 0, 255],
            [0, 0, 255, 255, 0, 0, 0, 0]
        ]
        let cursor = try XCTUnwrap(ImageAnimationDecoder(data, maxSize: 2))
        for pixels in expected {
            XCTAssertEqual(Array(try XCTUnwrap(cursor.next()?.pixels).bytes), pixels)
        }
        XCTAssertNil(cursor.next())
        for i in expected.indices.reversed() {
            let pixels = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 2, frameIndex: i)?.pixels)
            XCTAssertEqual(Array(pixels.bytes), expected[i])
        }
        data[data.count - 18] ^= 1
        XCTAssertNil(ImageAnimationDecoder(data, maxSize: 2))
        XCTAssertNil(ImageDecoder.decode(data, maxSize: 2, frameIndex: 3))
    }
}

extension ImageDecoderTests {
    func testLinearPNG16LowBytesAndAlphaBeforeReduction() throws {
        // Two RGBA16 pixels (255,128,65535,A), A = 65535 and 32767.
        // Both dark channels would become zero if truncated to eight bits.
        let linear = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABEAYAAACksqPJAAAABGdBTUEAAYagMeiWXwAAABNJREFUeJxjYPjP0PAfCCB0/X8AUccKdyiWL0QAAAAASUVORK5CYII="
        let srgb = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABEAYAAACksqPJAAAABGdBTUEAAYagMeiWXwAAAAFzUkdCAK7OHOkAAAATSURBVHicY2D4z9DwHwggdP1/AFHHCncoli9EAAAAAElFTkSuQmCC"
        func pixels(_ data: Data, _ size: Int = 2) throws -> [UInt8] {
            Array(try XCTUnwrap(ImageDecoder.decode(data, maxSize: size)?.pixels).bytes)
        }
        var data = try XCTUnwrap(Data(base64Encoded: linear))
        XCTAssertEqual(try pixels(data), [13,6,255,255, 6,3,127,127])
        XCTAssertEqual(try pixels(data, 1), [9,5,191,191])
        data[45] ^= 1
        let fallback: [UInt8] = [0,0,255,255, 0,0,127,127]
        XCTAssertEqual(try pixels(data), fallback)
        XCTAssertEqual(try pixels(XCTUnwrap(Data(base64Encoded: srgb))), fallback)
    }

    func testLinearPNGByteAlphaRoundsOnlyAfterReduction() throws {
        // gAMA=1. Gray (180,74) and RGB (224,255,6,106) beside transparent white.
        let gray = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAQAAABeK7cBAAAABGdBTUEAAYagMeiWXwAAAA1JREFUeJxj2OL1nwEABbEB/o/u/XYAAAAASUVORK5CYII="
        let rgba = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAABGdBTUEAAYagMeiWXwAAABFJREFUeJxjePCfLev///8MABkvBU0DqP2bAAAAAElFTkSuQmCC"
        let indexed = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAMAAADD/I+4AAAABGdBTUEAAYagMeiWXwAAAAZQTFRF4P8G////XJIcDwAAAAJ0Uk5TagDpgU4VAAAAC0lEQVR4nGNgYAQAAAQAAr96P0oAAAAASUVORK5CYII="
        func pixels(_ encoded: String, _ size: Int) throws -> [UInt8] {
            let data = try XCTUnwrap(Data(base64Encoded: encoded))
            return Array(try XCTUnwrap(ImageDecoder.decode(data, maxSize: size)?.pixels).bytes)
        }
        // 74 × sRGB(180/255) = 63.4537. Premultiplying rounded sRGB gives 64.
        XCTAssertEqual(try pixels(gray, 2), [63,63,63,74, 0,0,0,0])
        XCTAssertEqual(try pixels(gray, 1), [32,32,32,37])
        // The exact average of white at alpha 1 and 32 rounds from 16.5 to 17.
        let tie = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAQAAABeK7cBAAAABGdBTUEAAYagMeiWXwAAAA1JREFUeJxj+M/4XwEABiICIEOzFF8AAAAASUVORK5CYII="
        XCTAssertEqual(try pixels(tie, 1), [17,17,17,17])
        for image in [rgba, indexed] {
            XCTAssertEqual(try pixels(image, 2), [100,106,18,106, 0,0,0,0])
            XCTAssertEqual(try pixels(image, 1), [50,53,9,53])
        }
    }

    func testPNGGrayGammaBeforePremultiplication() throws {
        // Four gray/alpha pairs: (128,255), (64,128), (1,255), (255,0).
        let linear = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAABCAQAAABTNcdGAAAABGdBTUEAAYagMeiWXwAAABFJREFUeJxjaPjv0MD4/z8DABQBBD/QOpPTAAAAAElFTkSuQmCC"
        let srgb = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAABCAQAAABTNcdGAAAABGdBTUEAAYagMeiWXwAAAAFzUkdCAK7OHOkAAAARSURBVHicY2j479DA+P8/AwAUAQQ/0DqT0wAAAABJRU5ErkJggg=="
        let zero = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAABCAQAAABTNcdGAAAABGdBTUEAAAAAiyVgTQAAABFJREFUeJxjaPjv0MD4/z8DABQBBD/QOpPTAAAAAElFTkSuQmCC"
        func pixels(_ data: Data) throws -> [UInt8] {
            Array(try XCTUnwrap(ImageDecoder.decode(data, maxSize: 4)?.pixels).bytes)
        }
        let data = try XCTUnwrap(Data(base64Encoded: linear))
        XCTAssertEqual(try pixels(data), [188,188,188,255, 69,69,69,128, 13,13,13,255, 0,0,0,0])
        // A different fallback exponent before iCCP must not change the ICC result.
        var profiled = try XCTUnwrap(Data(base64Encoded: grayPNG, options: .ignoreUnknownCharacters))
        let gammaTwo: [UInt8] = [0, 0, 0, 4, 103, 65, 77, 65, 0, 3, 13, 64, 74, 17, 225, 201]
        profiled.insert(contentsOf: gammaTwo, at: 33)
        XCTAssertEqual(try pixels(profiled), [188, 188, 188, 255, 0, 0, 0, 255])
        var corrupt = data
        corrupt[45] ^= 1 // gAMA CRC
        var srgbFallback = data
        srgbFallback.replaceSubrange(41..<49, with: [0, 0, 177, 143, 11, 252, 97, 5]) // 45455 and CRC
        for sample in [corrupt, srgbFallback, try XCTUnwrap(Data(base64Encoded: srgb)), try XCTUnwrap(Data(base64Encoded: zero))] {
            XCTAssertEqual(try pixels(sample), [128,128,128,255, 32,32,32,128, 1,1,1,255, 0,0,0,0])
        }
    }
}

extension ImageDecoderTests {
    func testPNGColorGammaAndProfiles() throws {
        // The same three RGB triples in RGB8, RGBA8 and indexed PNG with tRNS.
        let rgb = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAIAAACUgoPjAAAABGdBTUEAAYagMeiWXwAAABJJREFUeJxjaHBgVDjwn6FBAAAQHQMxQMxmcQAAAABJRU5ErkJggg=="
        let rgba = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAAb4BS0AAAABGdBTUEAAYagMeiWXwAAABVJREFUeJxjaHBg/K9w4H8DQ4MAAwAiKASwS+RsfgAAAABJRU5ErkJggg=="
        let indexed = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAMAAAAsPuSGAAAABGdBTUEAAYagMeiWXwAAAAlQTFRFgEABIMD/AIAQfFRD5QAAAAN0Uk5T/4AAf21oeAAAAAxJREFUeJxjYGBkAgAACAAENuCwpgAAAABJRU5ErkJggg=="
        func decode(_ data: Data) throws -> [UInt8] {
            Array(try XCTUnwrap(ImageDecoder.decode(data, maxSize: 3)?.pixels).bytes)
        }
        let opaque: [UInt8] = [188, 137, 13, 255, 99, 225, 255, 255, 0, 188, 71, 255]
        let alpha: [UInt8] = [188, 137, 13, 255, 50, 113, 128, 128, 0, 0, 0, 0]
        let raw: [UInt8] = [128, 64, 1, 255, 16, 96, 128, 128, 0, 0, 0, 0]
        XCTAssertEqual(try decode(XCTUnwrap(Data(base64Encoded: rgb))), opaque)
        XCTAssertEqual(try decode(XCTUnwrap(Data(base64Encoded: indexed))), alpha)
        let data = try XCTUnwrap(Data(base64Encoded: rgba))
        XCTAssertEqual(try decode(data), alpha)

        let id = try ImageID(scope: .zero, key: "map", revision: 1)
        XCTAssertTrue(ImageDecoder.isLinearPNG(data))
        XCTAssertNil(try ImageDecoder.linearPNG(data, id: id, maxPixels: 2))
        let map = try XCTUnwrap(ImageDecoder.linearPNG(data, id: id, maxPixels: 3))
        XCTAssertEqual(map.bytes, [128, 64, 1, 255, 32, 192, 255, 128, 0, 128, 16, 0])

        let srgb: [UInt8] = [0, 0, 0, 1, 115, 82, 71, 66, 0, 174, 206, 28, 233]
        let cicp: [UInt8] = [0, 0, 0, 4, 99, 73, 67, 80, 1, 13, 0, 1, 156, 105, 59, 50]
        for tag in [srgb, cicp] {
            for offset in [33, 49] {
                var tagged = data
                tagged.insert(contentsOf: tag, at: offset)
                XCTAssertFalse(ImageDecoder.isLinearPNG(tagged))
                XCTAssertEqual(try decode(tagged), raw)
                tagged[offset + tag.count - 1] ^= 1
                XCTAssertEqual(try decode(tagged), alpha)
            }
        }
        var profiled = try XCTUnwrap(Data(base64Encoded: png, options: .ignoreUnknownCharacters))
        let gammaTwo: [UInt8] = [0, 0, 0, 4, 103, 65, 77, 65, 0, 3, 13, 64, 74, 17, 225, 201]
        profiled.insert(contentsOf: gammaTwo, at: 33)
        XCTAssertEqual(try decode(profiled), [94, 94, 94, 128, 0, 0, 0, 255])
        profiled.insert(contentsOf: cicp, at: 33)
        XCTAssertEqual(try decode(profiled), [64, 64, 64, 128, 0, 0, 0, 255])

        // Full-range linear RGB overrides a conflicting fallback exponent.
        let linear: [UInt8] = [0, 0, 0, 4, 99, 73, 67, 80, 1, 8, 0, 1, 154, 162, 249, 217]
        var explicit = data
        explicit.replaceSubrange(33..<49, with: gammaTwo + linear)
        XCTAssertEqual(try decode(explicit), alpha)

        // Valid chunk CRC and compression, but the payload is not an ICC profile.
        let invalid: [UInt8] = [0, 0, 0, 21, 105, 67, 67, 80, 68, 101, 109, 111, 0, 0, 120, 156, 203, 203, 47, 81, 240, 116, 118, 6, 0, 10, 11, 2, 65, 131, 222, 62, 101]
        var fallback = data
        fallback.insert(contentsOf: invalid, at: 33)
        XCTAssertFalse(ImageDecoder.isLinearPNG(fallback))
        XCTAssertEqual(try decode(fallback), alpha)

        // sRGB primaries with red and blue exchanged, D65 white.
        let swapped: [UInt8] = [0, 0, 0, 32, 99, 72, 82, 77, 0, 0, 122, 38, 0, 0, 128, 132, 0, 0, 58, 152, 0, 0, 23, 112, 0, 0, 117, 48, 0, 0, 234, 96, 0, 0, 250, 0, 0, 0, 128, 232, 95, 221, 109, 53]
        var alternate = data
        alternate.insert(contentsOf: swapped, at: 33)
        XCTAssertFalse(ImageDecoder.isLinearPNG(alternate))
        XCTAssertEqual(try decode(alternate), [13, 137, 188, 255, 128, 113, 50, 128, 0, 0, 0, 0])
        alternate.replaceSubrange(85..<93, with: [0, 0, 177, 143, 11, 252, 97, 5]) // gAMA 45455
        XCTAssertEqual(try decode(alternate), [1, 64, 128, 255, 128, 96, 16, 128, 0, 0, 0, 0])
        alternate.insert(contentsOf: srgb, at: 33)
        XCTAssertEqual(try decode(alternate), raw)
    }
}
