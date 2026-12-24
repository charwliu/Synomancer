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
    ReaderAIAnswer ReaderAIAnswerTitleDraft ReaderAIBookSummary ReaderAICitation ReaderAIConversationHistory ReaderAINoteProvenance ReaderAIPDFCitation ReaderAIQuestion ReaderBackup ReaderBookGeneration ReaderCitedPDFView ReaderCloudAssetJournal ReaderCloudAssets ReaderCloudMerge ReaderCloudRetry ReaderCollectionOrder ReaderDatabase ReaderGitHubNotes
    ReaderEbookPageFooter ReaderEbookPosition ReaderMacWindowSlot EBookAnchor EPUBArchive EBookChapter EBookCSS EPUBImport
    EPUBPackage EBookPageView EBookSession EBookSpeech EBookSpineSelection EBookSpread EBookText ReaderReflowSession
    KF8ReflowPublication KindleFile
    ReaderCodeHighlighter ReaderModules
    MOBI6Publication
    ReaderBookFolder ReaderKnowledge ReaderKnowledgeExport ReaderKnowledgeQuestion ReaderPARA ReaderLibrary ReaderMarkdownDocument ReaderMarkdownNotes ReaderMarkdownTable ReaderMarkdownWorkspace ReaderModels ReaderNoteAppendGraph ReaderNoteAttachment ReaderNotebook ReaderNoteExcerpt ReaderNoteLifecycle ReaderNoteSearch ReaderNoteTag ReaderPersonalNote
    ReaderPDFAnnotations ReaderPDFBodyText ReaderPDFEditing ReaderPDFNavigation ReaderPDFOCRWordSelection ReaderPDFPageContent ReaderPDFPageLabels ReaderPDFPrinting ReaderPDFScript
    ReaderPDFRecognition ReaderPDFRevision ReaderPDFSearch ReaderPDFSpeech ReaderPDFTextLayer ReaderPDFTrackpadSlide ReaderPDFTranslation ReaderPDFWordSelection ReaderReadingPositionWriter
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
# Resolve and compile the upstream parser through SwiftPM. The remaining reader
# modules still use this script's standalone swiftc build.
markdown_build="$PWD/$build_dir/UpstreamMarkdown"
markdown_package=(--package-path Libraries/SwiftMarkdown --scratch-path "$markdown_build" -c release)
swift build "${markdown_package[@]}" --target SwiftMarkdown
markdown_products=$(swift build "${markdown_package[@]}" --show-bin-path)
markdown_imports=(-I "$markdown_products" -I "$markdown_products/Modules"
    -I "$markdown_build/checkouts/swift-markdown/Sources/CAtomic/include"
    -I "$markdown_build/checkouts/swift-cmark/src/include"
    -I "$markdown_build/checkouts/swift-cmark/extensions/include")
build_reader_module "$module_dir" SwiftMarkdown SwiftMarkdown "${module_flags[@]}" "${markdown_imports[@]}"
ebook_flags+=("${markdown_imports[@]}" "$module_dir/libSwiftMarkdown.a")
if [[ -f "$markdown_products/Markdown.o" ]]; then
    ebook_flags+=("$markdown_products/Markdown.o" "$markdown_products/CAtomic.o"
        "$markdown_products/cmark-gfm.o" "$markdown_products/cmark-gfm-extensions.o")
else
    for target in Markdown CAtomic cmark_gfm cmark_gfm_extensions; do
        for object in "$markdown_products/$target.build/"*.o; do ebook_flags+=("$object"); done
    done
fi
build_reader_module "$module_dir" PDF PDF "${module_flags[@]}"
ebook_flags+=("$module_dir/libPDF.a")
xcrun swiftc "${ebook_flags[@]}" -j 4 -swift-version 6 -D READER_LIBRARY_TESTS -O -module-cache-path "$build_dir/ModuleCache" \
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
