#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${TEX_TEST_SIGN_IDENTITY:?Set TEX_TEST_SIGN_IDENTITY to a development signing identity}"
mkdir -p .build
dir=$(mktemp -d "$PWD/.build/texsmoke.XXXXXX")
# Use a distinct app and service so the smoke test never touches Synomancer preferences.
app="$dir/BookTeXSmoke.app"
svc="$app/Contents/XPCServices/BookTeXService.xpc"
mkdir -p "$app/Contents/MacOS" "$svc/Contents/MacOS"
sed 's/com.synomancer.notebook/com.synomancer.booktexsmoke/g' Applications/Synomancer/Services/BookTeX.swift > "$dir/BookTeX.swift"
sed -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.synomancer.booktexsmoke.BookTeXService/g' -e 's/$(EXECUTABLE_NAME)/BookTeXService/g' -e 's/$(PRODUCT_NAME)/BookTeXService/g' Tools/BookTeXService/Info.plist > "$svc/Contents/Info.plist"
echo '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>BookTeXSmoke</string><key>CFBundleIdentifier</key><string>com.synomancer.booktexsmoke</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > "$app/Contents/Info.plist"
echo '<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>' > "$dir/sandbox.plist"
cat > "$dir/Smoke.swift" <<'SWIFT'
import Foundation
import ImageIO
import CoreGraphics
@main struct Smoke {
 static func main() async {
  do {
   let client = try BookTeXClient()
   let data = try await client.register("/Library/TeX/texbin/xelatex")
   let compiler = try PropertyListDecoder().decode(BookTeX.Compiler.self, from: data)
   print("registered")
   let canvas = CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
   canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
   let png = NSMutableData()
   let writer = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
   CGImageDestinationAddImage(writer, canvas.makeImage()!, nil)
   precondition(CGImageDestinationFinalize(writer))
   let source = #"\documentclass[a4paper,fontset=fandol]{ctexbook}\usepackage{graphicx,tabularray}\begin{document}中文测试\begin{longtblr}{colspec={XX},hlines}\SetCell[c=2]{l} {表头} & \\ 甲 & 乙 \\\end{longtblr}\includegraphics{assets/figure-1.png}\end{document}"#
   let job = BookTeX.Request(id: UUID(), compiler: compiler, input: try .init(files: [
       "main.tex": Data(source.utf8), "assets/figure-1.png": png as Data]))
   let result = try await client.compile(job)
   if result.error != nil { print(result.log.suffix(512)) }
   let bytes = try BookTeXPublication.validate(result, job: job)
   print("XPC A4", bytes.count)
   let cancelJob = BookTeX.Request(id: UUID(), compiler: compiler, input: job.input)
   let task = Task { try await client.compile(cancelJob) }
   for _ in 0..<40 {
    try await Task.sleep(for: .milliseconds(50))
    if await client.progress(cancelJob.id) > 0 { client.cancel(cancelJob.id); break }
   }
   let canceled = try await task.value
   guard canceled.error != nil && canceled.pdf == nil else { exit(2) }
   print("cancel OK")
   try await checkDelivery(registration: data)
  } catch { print(error); exit(1) }
 }
}
SWIFT
swiftc -swift-version 6 "$dir/BookTeX.swift" Tools/BookTeXService/*.swift -o "$svc/Contents/MacOS/BookTeXService"
swiftc -swift-version 6 "$dir/BookTeX.swift" Applications/Synomancer/Services/{BookTeXClient,BookPublication,AgentReceiptRecovery,BookTranslation,TranslationWorkspace,BookTranslationCoverage,BookTranslationExport,BookProof,BookTranslationWorker}.swift Tests/TranslationDeliveryFixture.swift "$dir/Smoke.swift" -o "$app/Contents/MacOS/BookTeXSmoke"
codesign -f -s "$TEX_TEST_SIGN_IDENTITY" --options runtime "$svc"
codesign -f -s "$TEX_TEST_SIGN_IDENTITY" --options runtime --entitlements "$dir/sandbox.plist" "$app"
"$app/Contents/MacOS/BookTeXSmoke"
