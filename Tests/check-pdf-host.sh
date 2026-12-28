#!/usr/bin/env bash
# Audit the linked app, including product frameworks and any Xcode debug dylib.
set -euo pipefail
app=${1:?Pass the path to a built Synomancer.app}
if [[ -f "$app/Contents/Info.plist" ]]; then
    root="$app/Contents"
    bin="$root/MacOS"
else
    root="$app"
    bin="$root"
fi
name=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$root/Info.plist")
inspect() {
    local file=$1 links symbols
    links=$(xcrun otool -L "$file")
    symbols=$(xcrun nm -u "$file")
    if grep -E 'PDFKit[./]|OBJC_(META)?CLASS_\$_PDF(Document|Page|View|Selection|Annotation|Outline|Destination|Action|ThumbnailView)' <<<"$links $symbols"; then
        echo "Unexpected PDFKit reference in $file" >&2
        exit 1
    fi
    echo "Checked $file"
}
inspect "$bin/$name"
shopt -s nullglob
for file in "$bin"/*.debug.dylib "$root"/Frameworks/*.dylib; do
    inspect "$file"
done
for framework in "$root"/Frameworks/*.framework; do
    file=$(basename "$framework" .framework)
    inspect "$framework/$file"
done
