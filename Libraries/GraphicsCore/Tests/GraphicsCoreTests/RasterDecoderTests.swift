import XCTest
import enum GraphicsCore.RasterDecoder

final class RasterDecoderTests: XCTestCase {
    // Synthetic linear-light sRGB primaries (gamma 1) and D65 gray profiles.
    // The color value 128 maps to sRGB 188, or 94 at half opacity.
    func testEmbeddedProfilesAndPremultiplication() throws {
        for (mime, sample) in [("image/webp", webp), ("image/png", png)] {
            let data = try XCTUnwrap(Data(base64Encoded: sample, options: .ignoreUnknownCharacters))
            let pixels = try XCTUnwrap(RasterDecoder.decode(data, mimeType: mime, maxSize: 2)?.pixels)
            XCTAssertEqual(Array(pixels.bytes), [94, 94, 94, 128, 0, 0, 0, 255], mime)
            let small = try XCTUnwrap(RasterDecoder.decode(data, maxSize: 1)?.pixels)
            XCTAssertEqual(Array(small.bytes), [47, 47, 47, 192], mime)
            XCTAssertNil(RasterDecoder.decode(data.prefix(data.count / 2), maxSize: 2))
        }
        let gray = try XCTUnwrap(Data(base64Encoded: grayPNG, options: .ignoreUnknownCharacters))
        let pixels = try XCTUnwrap(RasterDecoder.decode(gray, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(pixels.bytes), [188, 188, 188, 255, 0, 0, 0, 255])
    }

    func testTIFFLZWOrientationAndBounds() throws {
        let data = try XCTUnwrap(Data(base64Encoded: tiff, options: .ignoreUnknownCharacters))
        let info = try XCTUnwrap(RasterDecoder.decode(data, mimeType: "image/tiff"))
        XCTAssertNil(info.pixels)
        XCTAssertEqual(info.size, .init(width: 1, height: 2))
        let pixels = try XCTUnwrap(RasterDecoder.decode(data, maxSize: 8)?.pixels)
        XCTAssertEqual(pixels.width, 1)
        XCTAssertEqual(pixels.height, 2)
        XCTAssertEqual(Array(pixels.bytes), [188, 188, 188, 255, 0, 0, 0, 255])
        XCTAssertNil(RasterDecoder.decode(data.prefix(16), maxSize: 1))
        XCTAssertNil(RasterDecoder.decode(data, mimeType: "image/webp"))
        var broken = data
        broken.replaceSubrange(4..<8, with: [255, 255, 255, 255])
        XCTAssertNil(RasterDecoder.decode(broken, maxSize: 1))
    }

    func testTIFFStraightAlphaBeforeConversion() throws {
        let data = try XCTUnwrap(Data(base64Encoded: rgbaTIFF, options: .ignoreUnknownCharacters))
        let pixels = try XCTUnwrap(RasterDecoder.decode(data, maxSize: 2)?.pixels)
        XCTAssertEqual(Array(pixels.bytes), [94, 94, 94, 128, 2, 2, 2, 3])
        var huge = data
        huge.replaceSubrange(18..<22, with: [255, 255, 0, 0])
        XCTAssertNil(RasterDecoder.decode(huge))
    }

    func testReverseOrderJPEGFragments() throws {
        var data = try XCTUnwrap(Data(base64Encoded: jpeg, options: .ignoreUnknownCharacters))
        let pixels = try XCTUnwrap(RasterDecoder.decode(data, maxSize: 1)?.pixels)
        XCTAssertEqual(Array(pixels.bytes), [188, 188, 188, 255])
        data[18] = 1 // duplicate sequence number invalidates only the profile
        let original = try XCTUnwrap(RasterDecoder.decode(data, maxSize: 1)?.pixels)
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
}
