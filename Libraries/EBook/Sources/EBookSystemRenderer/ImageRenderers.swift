import CoreGraphics
@_spi(Reader) import EBook
@_spi(Reader) import EBookRendering

@_spi(Reader) public typealias EBookFixedViewportRenderer = EBookArtworkRenderer<EBookFixedViewportSnapshot, CGImage>
@_spi(Reader) public typealias EBookFixedPageRenderer = EBookArtworkRenderer<EBookFixedPageSnapshot, CGImage>
@_spi(Reader) public typealias EBookTextPageRenderer = EBookArtworkRenderer<EBookTextPageSnapshot, CGImage>
@_spi(Reader) public typealias EBookTextSpreadRenderer = EBookArtworkRenderer<EBookTextSpreadSnapshot, CGImage>
@_spi(Reader) public typealias EBookTextViewportRenderer = EBookArtworkRenderer<EBookTextViewportSnapshot, CGImage>
