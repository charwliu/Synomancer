#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

build_dir=".build/ReaderLibraryTests"
reader_dir="Applications/Synomancer/Reader"
legacy_fixture="Tests/Fixtures/LegacyWebReader"
app="$build_dir/ReaderLibraryTests.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
/usr/bin/ditto "$legacy_fixture/ReaderRuntime.bundle" "$app/Resources/ReaderRuntime.bundle"
/usr/bin/ditto "$reader_dir/ReaderChineseLexicon.bundle" "$app/Resources/ReaderChineseLexicon.bundle"
/usr/bin/ditto "$reader_dir/ReaderMathFonts.bundle" "$app/Resources/ReaderMathFonts.bundle"
/usr/bin/ditto "$reader_dir/ReaderCodeSyntax.bundle" "$app/Resources/ReaderCodeSyntax.bundle"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>xyz.vixal.Synomancer.ReaderLibraryTests</string>
  <key>CFBundleExecutable</key><string>ReaderLibraryTests</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST

sources=(
    ReaderAIAnswer ReaderAIAnswerTitleDraft ReaderAIBookSummary ReaderAICitation ReaderAIConversationHistory ReaderAINoteProvenance ReaderAIPDFCitation ReaderAIQuestion ReaderBackup ReaderBookGeneration ReaderBookIdentity ReaderCitedPDFView ReaderCitedPDFResolution ReaderCloudAssetJournal ReaderCloudAssets ReaderCloudMerge ReaderCloudRetry ReaderCollectionOrder ReaderDatabase ReaderGitHubNotes
    ReaderEbookPageFooter ReaderEbookPosition ReaderMacWindowSlot EBookAnchor EPUBArchive EBookChapter EBookCSS EPUBImport
    EPUBPackage EBookPageView EBookSession EBookSpeech EBookSpineSelection EBookSpread EBookText ReaderReflowSession
    KF8ReflowPublication KindleFile
    ReaderCodeHighlighter ReaderModules
    MOBI6Publication
    ReaderBookFolder ReaderKnowledge ReaderKnowledgeExport ReaderKnowledgeQuestion ReaderPARA ReaderLibrary ReaderMarkdownDocument ReaderMarkdownNotes ReaderMarkdownTable ReaderMarkdownWorkspace ReaderFailure ReaderModels ReaderNoteAppendGraph ReaderNoteAttachment ReaderNotebook ReaderNoteExcerpt ReaderNoteLifecycle ReaderNoteSearch ReaderNoteTag ReaderPersonalNote
    ReaderPDFAnnotationChanges ReaderPDFAnnotations ReaderPDFKitAnnotations ReaderPDFMarks ReaderPDFBodyText ReaderPDFCommands ReaderPDFContentWriter ReaderPDFEditing ReaderPDFPageObjects ReaderPDFNavigation ReaderPageJumpView ReaderPDFOCRWordSelection ReaderPDFPageContent ReaderPDFPageLabels ReaderPDFPrinting ReaderPDFScript
    ReaderPDFNarration ReaderPDFRecognition ReaderPDFRevision ReaderPDFSearch ReaderPDFSpeech ReaderPDFTextLayer ReaderPDFTrackpadSlide ReaderPDFTranslation ReaderPDFKitSelection ReaderPDFWordSelection ReaderReadingPositionWriter
    ReaderNoteEmbed ReaderNoteGraph ReaderNoteLinkCompletion ReaderNoteLinkIndex ReaderNoteLinkPreview ReaderNoteViewport ReaderNoteWikiLink ReaderRawMarkdownEditor ReaderStickyTextEditor
    ReaderHomeIndex ReaderLANWire ReaderPublicationValidation ReaderSearch ReaderHandoff ReaderTabs ReaderTranslationText ReaderWebAppearance ReaderWordSelection
    ReaderWebSpeech
    EBookContinuousSpine ReaderPageCurlMesh ReaderPageTurnScene
)
reader_files=()
for source in "${sources[@]}"; do
    reader_files+=("$reader_dir/$source.swift")
done

if [[ "${1:-}" == "--knowledge" && "$#" -eq 3 ]]; then
    reader_files+=(-D KNOWLEDGE_MODEL_TEST Applications/Synomancer/Services/{KernStride,LocalChatService,LocalChatModelCache,SpeechCacheAccess}.swift)
    mkdir -p "$app/Frameworks"
    cp "${KS_BUILD:-../kernstride/cmake-build-release}/libks_chat.dylib" "$app/Frameworks/"
fi

source Tests/build-ebook-modules.sh
module_dir="$build_dir/EBook"
module_flags=(-enable-testing -D READER_LIBRARY_TESTS -O -module-cache-path "$build_dir/ModuleCache")
build_ebook_modules "$module_dir" "${module_flags[@]}"
build_reader_module "$module_dir" PDF PDFLabelCore "${module_flags[@]}"
ebook_flags+=("$module_dir/libPDFLabelCore.a")
# PDFCore is linked even for EPUB session tests. Mirror its SwiftPM CMap bundle.
swift package --package-path Libraries/PDF resolve
pdf_ssl="$PWD/Libraries/PDF/.build/artifacts/opensslsupport/OpenSSL/OpenSSL.xcframework/macos-arm64_x86_64"
module_flags+=(-F "$pdf_ssl")
ebook_flags+=(-F "$pdf_ssl" -Xlinker -rpath -Xlinker "$pdf_ssl")
build_reader_module "$module_dir" PDF PDFObjectStore "${module_flags[@]}"
/usr/bin/ditto Libraries/PDF/Sources/PDFCore/CMaps "$app/Resources/CMaps"
cat > "$module_dir/PDFResources.swift" <<'SWIFT'
import Foundation
extension Bundle { static var module: Bundle { .main } }
SWIFT
build_reader_module "$module_dir" PDF PDFCore "${module_flags[@]}" "$module_dir/PDFResources.swift"
build_reader_module "$module_dir" PDF PDFCatalogCore "${module_flags[@]}"
ebook_flags+=("$module_dir/libPDFCatalogCore.a")
ebook_flags+=("$module_dir/libPDFObjectStore.a" "$module_dir/libPDFCore.a")
# Standalone swiftc does not synthesize SwiftPM's resource bundle accessor.
# Keep MVGPresentation vertex and fragment functions out of MVG's compute kernel scan.
xcrun --sdk macosx --toolchain Metal metal -target air64-apple-macos14.0 \
    Libraries/MVG/Sources/MVG/Kernels/*.metal -o "$app/Resources/default.metallib"
mkdir -p "$app/Resources/MVGPresentation.bundle"
xcrun --sdk macosx --toolchain Metal metal -target air64-apple-macos14.0 \
    Libraries/MVG/Sources/MVGPresentation/Shaders/*.metal -o "$app/Resources/MVGPresentation.bundle/default.metallib"
cat > "$module_dir/MVGPresentationResources.swift" <<'SWIFT'
import Foundation
extension Bundle {
    static let module = Bundle(url: Bundle.main.url(forResource: "MVGPresentation", withExtension: "bundle")!)!
}
SWIFT
build_reader_module "$module_dir" MVG PDFRenderer "${module_flags[@]}"
build_reader_module "$module_dir" MVG MVGPresentation "${module_flags[@]}" "$module_dir/MVGPresentationResources.swift"
build_reader_module "$module_dir" EBook EBookRenderer "${module_flags[@]}"
ebook_flags+=("$module_dir/libPDFRenderer.a" "$module_dir/libEBookRenderer.a")
build_reader_module "$module_dir" SwiftMarkdown SwiftMarkdown "${module_flags[@]}"
build_reader_module "$module_dir" MVG PDFViewer "${module_flags[@]}"
ebook_flags+=("$module_dir/libPDFViewer.a" "$module_dir/libMVGPresentation.a")
build_reader_module "$module_dir" PDF PDF "${module_flags[@]}" Tests/PDFKitAdapters/{PDFKitLayout,PDFPageBuffer}.swift
ebook_flags+=("$module_dir/libSwiftMarkdown.a" "$module_dir/libPDF.a")
for module in SwiftText SwiftTextPDF SwiftTextEBook SwiftTextMarkdown; do
    build_reader_module "$module_dir" SwiftText "$module" "${module_flags[@]}"
    ebook_flags+=("$module_dir/lib$module.a")
done
xcrun swiftc -swift-version 6 -module-cache-path "$build_dir/ModuleCache" -emit-library -static -emit-module -module-name KernStrideSpeechText \
    "../kernstride/swift/speech/Sources/KernStrideSpeechText/QwenSpeechText.swift" -o "$module_dir/libKernStrideSpeechText.a"
if [[ "${1:-}" == "--pdf-annotation-extras" ]]; then
    reader_files+=(-D READER_LIBRARY_WINDOW_HOST)
fi
xcrun swiftc "${ebook_flags[@]}" -j 4 -swift-version 6 -D READER_LIBRARY_TESTS -O -module-cache-path "$build_dir/ModuleCache" -I "$module_dir" "$module_dir/libKernStrideSpeechText.a" \
    "$legacy_fixture/ReaderWebResources.swift" \
    Tests/ReaderLibraryTests.swift Tests/ReaderLANTests.swift Tests/ReaderCloudAssetJournalTests.swift Tests/ReaderPageCurlMeshTests.swift \
    Applications/Synomancer/Utilities/{AppInterfaceLanguage,UserVisiblePath}.swift \
    Applications/Synomancer/Services/{TranslationSource,PDFTranslationSource,BookTranslation,TranslationWorkspace,AgentReceiptRecovery}.swift \
    Applications/Synomancer/Services/AssistantMessageContent.swift \
    Applications/Synomancer/Services/SpeechReadingStream.swift \
    Applications/Synomancer/Services/SpeechReadingVoice.swift \
    "${reader_files[@]}" -o "$app/MacOS/ReaderLibraryTests"

if [[ "${1:-}" == "--full-volume" && "$#" -eq 1 ]]; then
    case_dir=$(mktemp -d "$PWD/$build_dir/full-volume.XXXXXX")
    volume_name="ReaderQA-${case_dir##*.}"
    image="$case_dir/ReaderQA.dmg"
    attachment="$case_dir/attachment.plist"
    device=""
    cleanup() {
        if [[ -n "$device" ]] && ! hdiutil detach "$device"; then
            printf 'Could not detach the test image %s\n' "$image" >&2
            exit 1
        fi
        rm -f "$attachment" "$image"
        rmdir "$case_dir"
    }
    trap cleanup EXIT
    hdiutil create -size 96m -fs APFS -volname "$volume_name" "$image"
    hdiutil attach -plist -nobrowse -noverify -owners off "$image" > "$attachment"
    device=$(/usr/bin/plutil -extract system-entities.0.dev-entry raw -o - "$attachment")
    set -- --full-volume "/Volumes/$volume_name"
fi

"$app/MacOS/ReaderLibraryTests" "$@"
