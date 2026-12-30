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
start = drawable.index("    func makeSurface()")
body = drawable.index("        view.isPaused", start)
end = drawable.index("        return view", body)
drawable = drawable[:start] + "    static func configure(_ view: Surface) {\n" + drawable[body:end] + drawable[end + len("        return view"):]
if drawable.count("command.present(drawable)") != 1:
    raise ValueError("review EBookDrawable submission probe")
if drawable.count("guard drawable.presentedTime == 0") != 1:
    raise ValueError("review EBookDrawable recovery probe")
drawable = drawable.replace("guard drawable.presentedTime == 0", "guard Probe.missed(drawable.presentedTime, attempt)")
drawable = drawable.replace("command.present(drawable)", "Probe.observe(command, drawable, view.retryCount)\n        command.present(drawable)")
host = (root / "Tests/PDFSurfaceBenchmark.swift").read_text()
memory = host[host.index("func footprint()"):host.index("\n}", host.index("func footprint()")) + 2]
memory += "\n" + memory.replace("func footprint()", "func resident()").replace("ledger_phys_footprint_peak", "phys_footprint")
app = host[host.index("#if os(macOS)\n    @main struct Host"):]
probe = (root / "Tests/EPUBPresentationBenchmark.swift").read_text()
Path(sys.argv[1]).write_text("\n".join([fixture, memory, probe, drawable, app]))
