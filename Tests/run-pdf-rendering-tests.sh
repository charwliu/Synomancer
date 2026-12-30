#!/usr/bin/env bash
# Standalone PDFKit tests. No library access, model dependencies or app signing settings.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-mac}
out=.build/PDFRenderingTestsQA
mkdir -p "$out"
sources=(-D PDF_DIRECT_TEST Libraries/GraphicsCore/Sources/GraphicsCore/Geometry/Geometry.swift Libraries/PDF/Sources/PDFLabelCore/PDFPageStops.swift Libraries/PDF/Sources/PDF/PDF{Presentation,Rendering,PageLayout}.swift Tests/PDFKitAdapters/PDF{KitLayout,PageBuffer,RenderWorker}.swift Tests/ReaderPDFRenderingTests.swift Tests/ReaderPDFMetalTests.swift)
if [[ ${PDF_FRAME_TRACE:-0} == 1 ]]; then sources+=(-D PDF_FRAME_TRACE); fi
case "$mode" in
    mac)
        xcrun swiftc -O -swift-version 6 -D PDF_RENDER_WINDOW "${sources[@]}" -o "$out/WindowTests"
        shift || true
        exec "$out/WindowTests" "$@"
        ;;
    simulator) sdk=iphonesimulator; target=arm64-apple-ios18.0-simulator ;;
    device-build) sdk=iphoneos; target=arm64-apple-ios18.0 ;;
    *) echo "Usage: $0 [mac [--stability [--motion] | --three-windows FILE [--require-metal] | --markup-audit [--acceptance --builtin --fullscreen --scroll-audit [--uncapped] | --acceptance [--paced] [--builtin --fullscreen [--direct]] | --hold-first | --hold-six] ORIGINAL ANNOTATED | --benchmark FILE | --paced FILE | --compare-offscreen --stream-pages --compare-pdf FILE | --compare-display [--stream-pages] [--compare-pdf FILE [--export-frame PATH]] [--three-first] [--screen INDEX] [--follow-display | --low-input]] | simulator [UDID] | device-build]" >&2; exit 2 ;;
esac

app="$out/$sdk/PDFRenderQA.app"
bundle=com.synomancer.PDFRenderQA
mkdir -p "$app"
xcrun --sdk "$sdk" swiftc -O -swift-version 6 -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    "${sources[@]}" -o "$app/PDFRenderQA"
python3 - "$app" "$sdk" "$bundle" <<'PY'
import plistlib
import sys

settings = dict(
    CFBundleExecutable="PDFRenderQA", CFBundleIdentifier=sys.argv[3], CFBundleName="PDFRenderQA",
    CFBundlePackageType="APPL", CFBundleShortVersionString="1.0", CFBundleVersion="1",
    MinimumOSVersion="18.0", UIDeviceFamily=[2], UILaunchScreen={},
    UIApplicationSceneManifest=dict(UIApplicationSupportsMultipleScenes=False, UISceneConfigurations={}),
    CFBundleSupportedPlatforms=["iPhoneSimulator" if sys.argv[2] == "iphonesimulator" else "iPhoneOS"],
    UISupportedInterfaceOrientations=["UIInterfaceOrientation" + name for name in
                                      ("Portrait", "LandscapeLeft", "LandscapeRight", "PortraitUpsideDown")],
)
with open(sys.argv[1] + "/Info.plist", "wb") as stream:
    plistlib.dump(settings, stream)
PY

if [[ "$mode" == device-build ]]; then
    echo "Unsigned test bundle: $app"
    exit 0
fi
device=${2:-booted}
codesign -s - -f "$app"
xcrun simctl install "$device" "$app"
log="$out/simulator.log"
xcrun simctl launch --terminate-running-process --console "$device" "$bundle" >"$log" 2>&1 &
launcher=$!
cleanup() {
    xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
    wait "$launcher" || true
    cat "$log"
}
trap cleanup EXIT
for ((i=0; i<120; i++)); do
    if grep -q '^PDF_DEVICE_TESTS_PASS' "$log"; then exit 0; fi
    if ! kill -0 "$launcher" 2>/dev/null || grep -q '^PDF_DEVICE_TESTS_FAIL' "$log"; then exit 1; fi
    sleep 1
done
echo "Timed out waiting for PDF rendering results" >&2
exit 1
