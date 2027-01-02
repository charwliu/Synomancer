import CHarfBuzz
import Foundation
import os
import GraphicsCore
#if os(iOS)
import GraphicsCoreCJK
#endif

/// A snapshot of readable files and installed Apple fonts. Explicit directory
/// catalogs stay isolated. Build a new snapshot after installing fonts.
public final class HBSystemFonts: Sendable {
    public static let shared = HBSystemFonts()

    /// Keep PDF reproducible even in apps that also enable platform fonts for EPUB.
    @_spi(PDFText) public static let pdf = HBSystemFonts(directories: systemDirectories, platform: false)

    // Reading a standard PDF font should not materialize the multilingual
    // fallback catalog. Keep a separate scope so TTC slots cannot alias it.
    private static let pdfBaseFonts: HBFonts = {
        let scope = SIMD2(UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
        let directory = URL(fileURLWithPath: "/System/Library/Fonts", isDirectory: true)
        let files = ["Courier.ttc", "Helvetica.ttc", "Symbol.ttf", "Times.ttc", "ZapfDingbats.ttf"]
        let faces = files.enumerated().flatMap { slot, file in
            decode(directory.appendingPathComponent(file), scope: scope, slot: slot)
        }
        return HBFonts(scope: scope, ordered: faces)
    }()

    #if AppleFontAccess
    // System UI faces are available only when explicitly selected for authoring.
    private static let pdfSystemFonts: [HBSystemFontWeight: HBFonts] = {
        let scope = pdf.scope
        var fonts: [HBSystemFontWeight: HBFonts] = [:]
        for (index, weight) in HBSystemFontWeight.allCases.enumerated() {
            let id = FontID(scope: scope, instance: SIMD2(UInt64.max - 1, UInt64(index)))
            guard let native = InstalledFace(system: weight),
                  let face = try? OpenTypeFace(face: hb_font_get_face(native.font), id: id,
                                               localized: false, installed: native) else { continue }
            fonts[weight] = HBFonts(scope: scope, ordered: [face]).assigning(family: weight.fontName, unicodeRange: nil)
        }
        return fonts
    }()
    #endif

    /// Respect a font explicitly requested for authored text while keeping
    /// document substitution and the implicit fallback catalog unchanged.
    @_spi(PDFText) public static func pdfAuthoringFonts(
        for text: String, families: [String], preferred: String?
    ) throws -> HBFonts {
        #if AppleFontAccess
        if let preferred, let weight = HBSystemFontWeight(fontName: preferred),
           let system = pdfSystemFonts[weight] {
            return try pdf.fonts(for: text, families: families, embedded: [system])
        }
        #endif
        if let preferred, !preferred.isEmpty, pdf.matches(preferred).isEmpty,
           !shared.matches(preferred).isEmpty {
            return try shared.fonts(for: text, families: families)
        }
        return try pdf.fonts(for: text, families: families)
    }

    /// Only exact PostScript matches are eligible. Other platforms and
    /// installations may store these faces under different file names.
    @_spi(PDFText) public static func pdfFonts(postScriptNames names: [String]) throws -> HBFonts {
        if names.contains(where: { pdfBaseFonts.pdfFace(postScriptName: $0) != nil }) {
            return pdfBaseFonts
        }
        return try pdf.fonts(for: "", families: names)
    }

    public static var systemDirectories: [URL] {
        var roots = ["/System/Library/Fonts", "/Library/Fonts"]
        #if os(macOS)
        roots.append(NSHomeDirectory() + "/Library/Fonts")
        #endif
        // Downloaded CJK fonts can live outside the standard font tree.
        for directory in ["/System/Library/AssetsV2", "/System/Library/Assets", "/private/var/MobileAsset/AssetsV2"] {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            roots += entries.filter { $0.hasPrefix("com_apple_MobileAsset_Font") }.sorted().map { directory + "/" + $0 }
        }
        var directories = roots.map { URL(fileURLWithPath: $0, isDirectory: true) }
        #if os(iOS)
        // Sandboxed devices may expose Japanese faces but no Simplified Chinese face.
        directories.append(BundledFonts.directory)
        #endif
        return directories
    }

    public let scope: SIMD2<UInt64>
    private let faces: [OpenTypeFace]
    private let index: [String: [OpenTypeFace]]
    public let files: [URL]

    public init(directories: [URL] = HBSystemFonts.systemDirectories) {
        (scope, files, faces, index) = Self.catalog(directories, platform: directories == Self.systemDirectories)
    }

    private init(directories: [URL], platform: Bool) {
        (scope, files, faces, index) = Self.catalog(directories, platform: platform)
    }

    private static func catalog(_ directories: [URL], platform: Bool)
        -> (SIMD2<UInt64>, [URL], [OpenTypeFace], [String: [OpenTypeFace]]) {
        let scope = SIMD2(UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
        var files: [URL] = []
        var faces: [OpenTypeFace] = []
        var index: [String: [OpenTypeFace]] = [:]
        var seen = Set<URL>()
        var candidates: [URL] = []
        for directory in directories where directory.isFileURL {
            guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                              options: [.skipsHiddenFiles]) else { continue }
            let urls = entries.compactMap { $0 as? URL }.filter {
                ["otf", "ttf", "otc", "ttc"].contains($0.pathExtension.lowercased()) &&
                    $0.lastPathComponent.lowercased() != "lastresort.otf"
            }.sorted { $0.path < $1.path }
            for url in urls {
                let resolved = url.resolvingSymlinksInPath()
                if seen.insert(resolved).inserted { candidates.append(resolved) }
            }
        }
        // Decode independent files concurrently. Assign IDs from the ordered
        // candidates, never completion order. Invalid files simply leave gaps.
        let urls = candidates
        let workers = min(4, urls.count)
        let decoded = OSAllocatedUnfairLock(initialState: Array(repeating: [OpenTypeFace](), count: urls.count))
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for slot in stride(from: worker, to: urls.count, by: workers) {
                let members = autoreleasepool {
                    Self.decode(urls[slot], scope: scope, slot: slot)
                }
                decoded.withLock { $0[slot] = members }
            }
        }
        // Preserve directory, file and TTC order for family and fallback selection.
        for (slot, members) in decoded.withLock({ $0 }).enumerated() where !members.isEmpty {
            files.append(urls[slot])
            faces.append(contentsOf: members)
        }
        #if AppleFontAccess
        if platform { InstalledFace.supplement(&faces, scope: scope) }
        #endif
        for face in faces {
            for name in Set(face.names + face.namedStyles.compactMap(\.postScript)) {
                index[name, default: []].append(face)
            }
        }
        return (scope, files, faces, index)
    }

    private static func decode(_ url: URL, scope: SIMD2<UInt64>, slot: Int) -> [OpenTypeFace] {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let blob = catalogBlob(at: url) else { return [] }
        defer { hb_blob_destroy(blob) }
        let count = hb_face_count(blob)
        guard count > 0, count <= 4096 else { return [] }
        return (0..<count).compactMap { member in
            let id = FontID(scope: scope, instance: SIMD2(UInt64(slot), UInt64(member)))
            guard let face = try? OpenTypeFace(blob: blob, index: member, id: id, localized: true),
                  !face.names.isEmpty else { return nil }
            return face
        }
    }

    // The bundled HarfBuzz file reader uses a growing heap buffer. Only
    // map immutable system files. User-installed fonts can be truncated
    // while a snapshot is alive and must keep their private copy.
    private static func catalogBlob(at url: URL) -> OpaquePointer? {
        #if canImport(Darwin)
        var immutable = url.path.hasPrefix("/System/Library/Fonts/")
        #if os(iOS)
        if url.pathExtension.lowercased() == "ttc" {
            let bundled = BundledFonts.directory.appendingPathComponent(url.lastPathComponent)
            immutable = immutable || url == bundled.resolvingSymlinksInPath()
        }
        #endif
        if immutable,
           let bytes = try? NSData(contentsOf: url, options: .alwaysMapped),
           bytes.length > 0, let length = UInt32(exactly: bytes.length) {
            // Every TTC member can outlive the catalog. The last HB blob
            // reference releases the mapping, including on creation failure.
            return hb_blob_create_or_fail(bytes.bytes.assumingMemoryBound(to: CChar.self), length,
                                          HB_MEMORY_MODE_READONLY, Unmanaged.passRetained(bytes).toOpaque()) {
                if let owner = $0 { Unmanaged<NSData>.fromOpaque(owner).release() }
            }
        }
        #endif
        return hb_blob_create_from_file_or_fail(url.path)
    }

    public func matches(_ name: String) -> [FontID] {
        index[name.lowercased()]?.map(\.id) ?? []
    }

    /// Decode once per publication. These faces are never inserted into the system index.
    public func embedded(_ data: Data) throws -> HBFonts {
        try HBFonts(files: [], sharedScope: scope, embedded: [data])
    }

    /// Keep the shaping set small. The catalog retains immutable HB faces and
    /// their backing files, while embedded data belongs only to this call.
    public func fonts(for text: String, families: [String], languages: [String] = [],
                      embedded: [HBFonts] = []) throws -> HBFonts {
        var chosen: [OpenTypeFace] = []
        var seen = Set<FontID>()
        func add(_ list: [OpenTypeFace]) {
            for face in list where seen.insert(face.id).inserted { chosen.append(face) }
        }
        func family(_ name: String) { add(index[name.lowercased()] ?? []) }
        for fonts in embedded {
            guard fonts.scope == scope else { throw FontError.invalidResource }
            add(fonts.ordered)
        }
        let installedStart = chosen.count
        for name in families {
            let key = name.lowercased()
            family(key)
            if let companion = CJKFallback.handwrittenCompanion(key)
                ?? index[key]?.first?.names.compactMap(CJKFallback.handwrittenCompanion).first {
                family(companion)
            }
        }
        if chosen.count == installedStart {
            for name in ["helvetica", "arial", "noto sans", "dejavu sans"] where chosen.count == installedStart { family(name) }
            if chosen.count == installedStart, let first = faces.first { add([first]) }
        }
        let characters = Set(text.filter { !$0.isWhitespace && $0 != "\u{fffc}" })
        if characters.contains(where: { CJKFallback.usesLocalizedFace($0, japanese: true) }) {
            let kana = characters.contains(where: CJKFallback.containsKana)
            var suffixes = ["sc"]
            for language in languages + ["und"] {
                suffixes.append(CJKFallback.familySuffix(for: language, containsKana: kana))
            }
            for suffix in suffixes {
                for name in CJKFallback.preferredFamilies(suffix: suffix) where index[name] != nil {
                    family(name)
                    break
                }
            }
        }
        let preferred = ["geeza pro", "arial hebrew", "devanagari sangam mn", "thonburi",
                         "apple color emoji", "apple symbols", "arial unicode ms"]
        for character in characters.sorted() {
            if chosen[installedStart...].contains(where: { $0.covers(character) }) { continue }
            try Task.checkCancellation()
            if let match = preferred.first(where: { index[$0]?.contains(where: { $0.covers(character) }) == true }) {
                family(match)
            } else if let face = faces.first(where: { $0.covers(character) }) {
                add([face])
            }
        }
        guard !chosen.isEmpty else { throw FontError.missingGlyph }
        return HBFonts(scope: scope, ordered: chosen)
    }
}
