"""Assemble a standalone probe with the production blit path, without modifying the app."""
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[1]
fixture = (root / "Libraries/EBook/Tests/EBookTests/ProseFixture.swift").read_text()
fixture = fixture[:fixture.index("extension FileLayoutBook")]
fixture = fixture.replace('let language: String? = "en"', "let language: String?")
source = (root / "Applications/Synomancer/Reader/EBookAnimationSurface.swift").read_text()
drawable = source[source.index("@MainActor private struct EBookDrawable"):source.index("extension EBookDrawable: UIViewRepresentable")]
drawable = drawable[:drawable.rindex("#if os(iOS)")]
submit = "MVGFrameScheduler.submit(command, drawable: drawable)"
completion = "view?.complete(id, time: time)"
if drawable.count(submit) != 1 or drawable.count(completion) != 1:
    raise ValueError("review EBookDrawable submission and recovery probes")
drawable = drawable.replace(submit, "let attempt = view.retryCount\n        Probe.observe(command, drawable, attempt)\n        " + submit)
drawable = drawable.replace(completion, "view?.complete(id, time: time.map { Probe.missed($0, attempt) ? 0 : $0 })")
host = (root / "Tests/PDFSurfaceBenchmark.swift").read_text()
memory = host[host.index("func footprint()"):host.index("\n}", host.index("func footprint()")) + 2]
memory += "\n" + memory.replace("func footprint()", "func resident()").replace("ledger_phys_footprint_peak", "phys_footprint")
timing = host[host.index("@MainActor func measureTextures"):host.index("@MainActor func runView")]
app = host[host.index("#if os(macOS)\n    @main struct Host"):]
probe = (root / "Tests/EPUBPresentationBenchmark.swift").read_text()
Path(sys.argv[1]).write_text("\n".join([fixture, memory, probe, drawable, timing, app]))
