from pathlib import Path
import sys

root = Path(sys.argv[1]).resolve()
config = root.parents[1] / 'Configurations/App.xcconfig'
if root == Path(__file__).resolve().parents[2] / 'Applications/Synomancer' or not any(
    line.strip() == 'PRODUCT_BUNDLE_IDENTIFIER = com.synomancer.ebook.formula.qa'
    for line in config.read_text().splitlines()
):
    sys.exit('TurnSelection needs a disposable QA project with its own bundle identifier')
entry = root / 'SynomancerApp.swift'
surface = root / 'Reader/EBookReadingSurface.swift'
session = root / 'Reader/EBookSession.swift'

def replace(path, pairs):
    text = path.read_text()
    for old, new in pairs:
        if text.count(old) != 1:
            sys.exit(f"Expected exactly one instrumentation site in {path}: {old}")
        text = text.replace(old, new)
    path.write_text(text)

replace(entry, [('@main\nenum SynomancerLauncher', 'enum SynomancerLauncher')])
replace(surface, [
    ('            published = output\n            Self.renderLog', '''            published = output
            TurnSample.page = session.pageIndex
            TurnSample.published = CACurrentMediaTime()
            print("PAGE", session.pageIndex)
            Self.renderLog'''),
    ('            let neighbor = EBookNativePage(layout: target.0', '''            if TurnSample.skip { return }
            let captureStart = CACurrentMediaTime()
            let neighbor = EBookNativePage(layout: target.0'''),
    ('if let prepared, !probe.hasAnimations { metalWindow.prefetch(prepared) }', '''if let prepared, !probe.hasAnimations { metalWindow.prefetch(prepared) }
            print("CAPTURE", sheet.index, (captureStart - TurnSample.published)*1000, (CACurrentMediaTime()-captureStart)*1000)'''),
    ('if let range { context.fill(background(range), with: .color(ink)) }', '''if let range {
                    let start = CACurrentMediaTime()
                    context.fill(background(range), with: .color(ink))
                    if Thread.isMainThread { MainActor.assumeIsolated { TurnSample.painted(range, since: start) } }
                }''')])
replace(session, [('if let self, progressPagination?.id == id { countingPages = false }',
                   'if let self, progressPagination?.id == id { countingPages = false; print("COUNT_DONE", ProcessInfo.processInfo.systemUptime - TurnSample.published) }')])
if 'private actor EBookPageIndexCache' in session.read_text():
    replace(session, [
        ('URL.cachesDirectory.appending(path: "EPUBPageIndex")', 'URL.cachesDirectory.appending(path: "TurnSelectionQA-PageIndex-2")'),
        ('let restoredCount = entries.count', '''let restoredCount = entries.count
            print("INDEX_LOAD", restoredCount, sections.count, CACurrentMediaTime())'''),
        ('guard let result = try? await self?.readProgressPages', '''print("INDEX_START", section, TurnSample.active, CACurrentMediaTime())
                    guard let result = try? await self?.readProgressPages'''),
        ('indexedPages.merge(batch)', '''print("INDEX_BATCH", completed, batch.count, TurnSample.active, CACurrentMediaTime())
                    indexedPages.merge(batch)'''),
        ('countingPages = false; print("COUNT_DONE"', 'countingPages = false; TurnSample.indexDone = true; print("TOTAL", ebookPageCount ?? -1, CACurrentMediaTime()); print("COUNT_DONE"')])
with surface.open('a') as f:
    f.write('\n@main\n' + Path(__file__).with_name('TurnSelection.swift').read_text())
