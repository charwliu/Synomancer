"""List Swift declaration candidates, then type-check common calls without linking an app."""
import argparse
from collections import defaultdict
import json
from pathlib import Path
import subprocess
import tempfile


CLIENT = """#if REFERENCE_PDFKIT
import PDFKit
#else
import PDFCore
import PDFViewer
#endif
import Foundation
import CoreGraphics
#if os(macOS)
import AppKit
typealias SourceImage = NSImage
#else
import UIKit
typealias SourceImage = UIImage
#endif

@MainActor func imagePage(_ image: SourceImage) {
    let _: PDFPage? = PDFPage(image: image)
    let options: [PDFPage.ImageInitializationOption: Any] = [
        .rotation: 90, .mediaBox: CGRect(x: 0, y: 0, width: 120, height: 80),
        .compressionQuality: 0.8, .upscaleIfSmaller: true
    ]
    let _: PDFPage? = PDFPage(image: image, options: options)
}

final class CustomPage: PDFPage {
    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        super.draw(with: box, to: context)
    }
}
final class CustomAnnotation: PDFAnnotation {}
final class PageDelegate: NSObject, PDFDocumentDelegate {
    func `class`(forAnnotationType kind: String) -> AnyClass {
        kind == "Circle" ? CustomAnnotation.self : PDFAnnotation.self
    }
    func classForPage() -> AnyClass { CustomPage.self }
    func documentDidUnlock(_ notification: Notification) {
        _ = notification.name == .PDFDocumentDidUnlock
    }
}

@available(macOS 15, iOS 18, *)
@MainActor func check(_ document: PDFDocument, _ first: PDFPage, _ last: PDFPage, _ view: PDFView) {
    let thumbnails = PDFThumbnailView(frame: .zero)
    thumbnails.backgroundColor = .clear
    view.backgroundColor = .white
    #if os(macOS)
    let _: NSColor = view.backgroundColor
    #else
    let _: UIColor = view.backgroundColor
    view.isFindInteractionEnabled = true
    let interaction: UIFindInteraction = view.findInteraction
    interaction.presentFindNavigator(showingReplace: false)
    interaction.findNext()
    interaction.findPrevious()
    view.isFindInteractionEnabled = false
    if view.isUsingPageViewController { view.usePageViewController(false) }
    view.displayDirection = .horizontal
    view.usePageViewController(true, withViewOptions: [UIPageViewController.OptionsKey.interPageSpacing: 12])
    view.displayDirection = .vertical
    view.usePageViewController(false)
    #endif
    view.pageShadowsEnabled = true
    for quality in [PDFInterpolationQuality.none, .low, .high] { view.interpolationQuality = quality }
    let _: [Notification.Name] = [.PDFViewAnnotationWillHit, .PDFViewAnnotationHit,
                                  .PDFViewCopyPermission, .PDFViewPrintPermission]
    #if os(macOS)
    view.print(with: .shared, autoRotate: true)
    view.print(with: .shared, autoRotate: false, pageScaling: .pageScaleToFit)
    #endif
    let _: AnyClass = document.pageClass
    let point = CGPoint(x: 3, y: 4)
    let _: PDFAreaOfInterest = view.areaOfInterest(for: point)
    let _: Bool? = first.annotation(at: point)?.isActivatableTextField
    if let annotation = first.annotation(at: point) {
        let _: Any? = annotation.border?.borderKeyValues[PDFBorderKey.lineWidth]
        annotation.border?.draw(in: annotation.bounds)
        func restoreBorder(_ coder: NSCoder) -> PDFBorder? { PDFBorder(coder: coder) }
        let _: (NSCoder) -> PDFBorder? = restoreBorder
        let _: NSCoding? = annotation.border
        let _: NSCoding = annotation
        func restoreAnnotation(_ coder: NSCoder) -> PDFAnnotation? { PDFAnnotation(coder: coder) }
        let _: (NSCoder) -> PDFAnnotation? = restoreAnnotation
        let ends: [PDFAnnotationLineEndingStyle] = [.diamond, .closedArrow]
        _ = annotation.setValue(ends, forAnnotationKey: .lineEndingStyles)
        _ = annotation.setValue(PDFAnnotationHighlightingMode.push, forAnnotationKey: .highlightingMode)
        annotation.caption = "Submit"
        annotation.backgroundColor = .red
        annotation.isHighlighted = true
    }
    let units: [PDFSelectionGranularity] = [.character, .word, .line]
    let _: PDFSelection? = first.selection(from: point, to: .zero)
    for unit in units {
        guard let selected = document.selection(from: first, at: point, to: last, at: .zero, with: unit) else { continue }
        let _: PDFOutline? = document.outlineItem(for: selected)
        view.setCurrentSelection(selected, animate: false)
        selected.draw(for: first, with: .cropBox, active: true)
    }
}
"""


def symbols(work, module, flags):
    folder = work / module
    folder.mkdir()
    subprocess.run(["xcrun", "swift-symbolgraph-extract", *flags, "-module-name", module,
                    "-skip-synthesized-members", "-skip-inherited-docs", "-output-dir", folder], check=True)
    main = folder / f"{module}.symbols.json"
    if not main.is_file() or not json.loads(main.read_text())["symbols"]:
        raise RuntimeError(f"No symbols for {module}")
    for graph in sorted(folder.glob("*.symbols.json")):
        for item in json.loads(graph.read_text())["symbols"]:
            yield {
                "module": module, "path": ".".join(item["pathComponents"]),
                "identifier": item["identifier"]["precise"], "kind": item["kind"]["identifier"],
                "declaration": "".join(f["spelling"] for f in item.get("declarationFragments", [])),
                "availability": item.get("availability", [])
            }


def audit(work, derived, sdk, target, suffix):
    platform = work / sdk
    platform.mkdir()
    release = "Release" + suffix
    build = derived.resolve() / "Build"
    products = build / "Products" / release
    maps = build / "Intermediates.noindex/GraphicsCore.build" / release
    sdk_path = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
    flags = ["-sdk", sdk_path, "-target", target, "-module-cache-path", platform / "cache"]
    project = [*flags, "-I", products]
    for name in ("CImageCodec", "CHarfBuzz", "CTextBoundary"):
        path = maps / f"{name}-t.build" / f"{name}.modulemap"
        if not path.is_file():
            raise FileNotFoundError(path)
        project.extend(["-Xcc", f"-fmodule-map-file={path}"])
    probe = platform / "Selection.swift"
    probe.write_text(CLIENT)
    for config in [flags + ["-D", "REFERENCE_PDFKIT"], project]:
        subprocess.run(["xcrun", "swiftc", "-typecheck", "-swift-version", "6", *config, probe], check=True)
    index = defaultdict(list)
    for module in ("PDFCore", "PDFViewer"):
        for symbol in symbols(platform, module, project):
            index[symbol["path"]].append(symbol)
    rows = [{"sdk": item, "candidates": index.get(item["path"], [])}
            for item in symbols(platform, "PDFKit", flags)]
    rows.sort(key=lambda row: (row["sdk"]["path"], row["sdk"]["identifier"]))
    return {"target": target, "selectionClient": "typechecked", "declarations": rows}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mac-derived", type=Path, required=True)
    parser.add_argument("--ipad-derived", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        result = [audit(work, args.mac_derived, "macosx", "arm64-apple-macos14.0", ""),
                  audit(work, args.ipad_derived, "iphoneos", "arm64-apple-ios17.0", "-iphoneos")]
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    for item in result:
        rows = item["declarations"]
        print(item["target"], len(rows), "SDK declarations,",
              sum(not row["candidates"] for row in rows), "without a matching path")


if __name__ == "__main__":
    main()
