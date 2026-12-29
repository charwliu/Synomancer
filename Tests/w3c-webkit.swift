// Local WebKit oracle for the W3C Arabic fixtures. Render the document as
// an SVG image, preserving transparency and the original CSS pixel grid.
import AppKit
import WebKit

let app = NSApplication.shared
let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()
let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360), configuration: config)
let render = """
const doc = new DOMParser().parseFromString(xml, 'image/svg+xml');
if (doc.querySelector('parsererror,script,foreignObject')) throw Error('Invalid SVG');
async function pixels(embedded) {
    const style = doc.createElementNS('http://www.w3.org/2000/svg', 'style');
    style.textContent = embedded ?
        "@font-face{font-family:TestAmiri;src:url(data:font/ttf;base64,"+font+")} #test-body-content text{font-family:TestAmiri !important}" :
        "#test-body-content text{font-family:serif !important}";
    doc.documentElement.append(style);
    const image = new Image(480,360);
    doc.documentElement.setAttribute('width','480');
    doc.documentElement.setAttribute('height','360');
    image.src = 'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(new XMLSerializer().serializeToString(doc));
    await image.decode();
    const canvas = document.createElement('canvas');
    canvas.width=480; canvas.height=360;
    canvas.getContext('2d').drawImage(image,0,0,480,360);
    style.remove();
    return canvas.toDataURL('image/png').split(',')[1];
}
const a = await pixels(true);
if (a === await pixels(false)) throw Error('No effect from embedded Amiri');
return a;
"""
Task { @MainActor in
    do {
        let args = CommandLine.arguments
        guard args.count == 4 else { fatalError("Expected fixtures directory, Amiri file, output directory") }
        let root = URL(fileURLWithPath: args[1])
        let font = try Data(contentsOf: URL(fileURLWithPath: args[2])).base64EncodedString()
        let output = URL(fileURLWithPath: args[3])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for number in 5...7 {
            let stem = "text-intro-0\(number)-t"
            let xml = try String(contentsOf: root.appendingPathComponent("svg/\(stem).svg"), encoding: .utf8)
            let result = try await view.callAsyncJavaScript(render, arguments: ["xml": xml, "font": font],
                in: nil, contentWorld: .page)
            guard let text = result as? String, let data = Data(base64Encoded: text),
                  let image = NSBitmapImageRep(data: data), image.pixelsWide == 480, image.pixelsHigh == 360,
                  image.hasAlpha else { throw CocoaError(.fileReadCorruptFile) }
            try data.write(to: output.appendingPathComponent(stem + ".png"))
            print(stem, data.count)
        }
        exit(0)
    } catch {
        print(error as NSError, (error as NSError).userInfo)
        exit(1)
    }
}
app.run()
