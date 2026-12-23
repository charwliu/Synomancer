"""Check the five package specifications without linking production backends."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "Libraries"
LOCK = LIB / "GraphicsContracts.lock.json"
CLIENT = ROOT / "Tests" / "SharedContractClient.swift"

# Source of each public module and permitted imports in its interface model.
MODULES = {
    "SwiftGraphicsCore": ("SwiftGraphicsCore", ""),
    "SwiftGraphicsCoreCG": ("SwiftGraphicsCore", "CoreGraphics SwiftGraphicsCore"),
    "SwiftGraphicsCoreCT": ("SwiftGraphicsCore", "CoreText SwiftGraphicsCore"),
    "SwiftCSS": ("SwiftCSS", "SwiftGraphicsCore"),
    "SwiftSVG": ("SwiftSVG", "Foundation SwiftCSS SwiftGraphicsCore"),
    "SVGSystemRenderer": ("SwiftSVG", "CoreGraphics SwiftSVG"),
    "SwiftEBook": ("SwiftEBook", "SwiftGraphicsCore SwiftSVG"),
    "EBookRenderer": ("SwiftEBook", "SwiftEBook"),
    "EBookSystemRenderer": ("SwiftEBook", "CoreGraphics EBookRenderer SwiftEBook SwiftGraphicsCore"),
    "SwiftMVG": ("SwiftMVG", "Metal SwiftGraphicsCore"),
    "SVGMVGRenderer": ("SwiftMVG", "SwiftMVG SwiftSVG SwiftGraphicsCore"),
    "EBookMVGRenderer": ("SwiftEBook", "EBookRenderer SwiftEBook SwiftGraphicsCore SwiftMVG SVGMVGRenderer"),
}
TARGETS = [
    ("macosx", "arm64-apple-macosx14.0"),
    ("iphoneos", "arm64-apple-ios17.0"),
]
PROBES = [
    ("SwiftGraphicsCore", "func f(_ r: TextRange) { _ = r.bounds }", None),
    ("SwiftGraphicsCore", "func f(_ m: TextIndexMap) throws { _ = try m.range(0..<1) }", "missing argument"),
    ("SwiftGraphicsCore", "func f(_ m: TextMapping, _ s: any FontSnapshot) throws { "
     "_ = try TextSnapshot(runs: [], fonts: s, mapping: m) }", "extra argument"),
    ("SwiftMVG", "let list = DisplayList()", "inaccessible"),
    ("SwiftMVG", "let tile = RenderedTile()", "inaccessible"),
    ("SwiftEBook", "let page = BookPage()", "inaccessible"),
    ("SwiftGraphicsCore", "let bad = TextRange()", "inaccessible"),
    ("SwiftEBook", "let spread = PageSpread()", "inaccessible"),
    ("SwiftSVG", "let scene = SVGScene()", "inaccessible"),
]


def check_links(path):
    text = path.read_text()
    for ref in re.findall(r"\]\(([^)]+)\)", text):
        if "://" not in ref and not (path.parent / unquote(ref.split("#")[0])).is_file():
            raise ValueError(f"{path}: unresolved link {ref}")
    return text


def extract():
    blocks = {name: [] for name in MODULES}
    check_links(LIB / "GraphicsContracts.md")
    for package in sorted({entry[0] for entry in MODULES.values()}):
        root = LIB / package
        paths = [root / "DESIGN.md"]
        if package in ("SwiftMVG", "SwiftEBook"):
            paths.append(root / "SHARED-API.md")
        for path in paths:
            text = check_links(path)
            snippets = re.findall(r"^```swift\n(.*?)^```$", text, re.M | re.S)
            if len(snippets) != text.count("```swift"):
                raise ValueError(f"{path}: malformed Swift fence")
            for snippet in snippets:
                header = snippet.partition("\n")[0]
                name = header.removeprefix("// Module: ")
                if header == name or name not in MODULES or MODULES[name][0] != package:
                    raise ValueError(f"{path}: invalid module {header}")
                blocks[name].append(snippet)
    topics = LIB / "SwiftEBook/docs"
    index = (topics.parent / "DESIGN.md").read_text()
    for topic in topics.glob("*.md"):
        check_links(topic)
        if f"](docs/{topic.name})" not in index:
            raise ValueError(f"Missing topic: {topic}")
    result = {}
    for name, parts in blocks.items():
        source = "\n".join(parts)
        imports = set()
        for line in source.splitlines():
            code = line.partition("//")[0].strip()
            if re.search(r"\bimport\b", code):
                match = re.fullmatch(r"import\s+(\w+)", code)
                if not match:
                    raise ValueError(f"{name}: use an explicit module import: {line}")
                imports.add(match[1])
        if not parts or imports != set(MODULES[name][1].split()):
            raise ValueError(f"{name}: check declarations and imports {imports}")
        if (imports & MODULES.keys()) - result.keys():
            raise ValueError(f"{name}: dependency order or cycle")
        result[name] = source
    return result


def verify(sdk, target, modules, root):
    work = root / sdk
    work.mkdir()
    sdk_dir = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
    cmd = ["xcrun", "swiftc", "-sdk", sdk_dir, "-target", target, "-swift-version", "6",
           "-warnings-as-errors", "-module-cache-path", str(work / "cache"), "-I", str(work)]

    def swift(*args):
        subprocess.run([*cmd, *args], cwd=work, check=True)

    for name, source in modules.items():
        src = work / f"{name}.swift"
        src.write_text(source)
        swift("-emit-module", "-module-name", name, src)
        if name == "EBookSystemRenderer":
            # No MVG module exists yet in this SDK's temporary search directory.
            swift("-typecheck", "-D", "SYSTEM_ONLY", CLIENT)
    swift("-typecheck", CLIENT)
    probe = work / "Probe.swift"
    for module, expression, expected in PROBES:
        probe.write_text(f"import {module}\n{expression}\n")
        run = subprocess.run([*cmd, "-typecheck", probe], cwd=work, text=True, capture_output=True)
        if expected is None:
            run.check_returncode()
        elif run.returncode != 1 or not any(
                "error:" in line and expected in line for line in run.stderr.splitlines()):
            raise RuntimeError(f"Unexpected result for {expression}: {run.stderr}")
    print(f"{target}: {len(modules)} modules, system-only and combined clients, "
          f"{len(PROBES)} boundary probes passed", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--freeze", action="store_true", help="Write reviewed fingerprints after both SDKs pass")
    args = parser.parse_args()
    sources = extract()
    baseline = {"version": 1, "modules": {
        name: {"package": MODULES[name][0], "sha256": hashlib.sha256(code.encode()).hexdigest()}
        for name, code in sources.items()
    }}
    if not args.freeze:
        frozen = json.loads(LOCK.read_text())
        if frozen != baseline:
            old, new = frozen["modules"], baseline["modules"]
            changed = sorted(key for key in old.keys() | new.keys() if old.get(key) != new.get(key))
            raise ValueError(f"Review interface changes before freezing: {changed}")
    with tempfile.TemporaryDirectory(prefix="graphics-contracts-") as folder:
        for sdk, target in TARGETS:
            verify(sdk, target, sources, Path(folder))
    if args.freeze:
        if extract() != sources:
            raise RuntimeError("Declarations changed during validation")
        with tempfile.NamedTemporaryFile(mode="w", dir=LIB, delete=False) as pending:
            pending.write(json.dumps(baseline, indent=2, sort_keys=True) + "\n")
        Path(pending.name).chmod(0o644)
        Path(pending.name).replace(LOCK)
    print("Interface freeze verified. Runtime rendering is not exercised.")


if __name__ == "__main__":
    main()
