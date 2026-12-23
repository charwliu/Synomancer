"""Check the nine package specifications without linking production backends."""
import argparse
from graphlib import TopologicalSorter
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
    "SwiftMath": ("SwiftMath", "SwiftGraphicsCore SwiftGraphicsCoreCT"),
    "MathSystemRenderer": ("SwiftMath", "SwiftGraphicsCore SwiftMath"),
    "SwiftMarkdown": ("SwiftMarkdown", "SwiftGraphicsCore SwiftMath"),
    "MarkdownRenderer": ("SwiftMarkdown", "SwiftMarkdown SwiftGraphicsCore"),
    "MarkdownSystemRenderer": ("SwiftMarkdown", "SwiftMarkdown MarkdownRenderer SwiftGraphicsCore MathSystemRenderer"),
    "SwiftPDF": ("SwiftPDF", "SwiftGraphicsCore"),
    "PDFRenderer": ("SwiftPDF", "SwiftPDF SwiftGraphicsCore"),
    "PDFKitInteraction": ("SwiftPDF", "PDFKit SwiftPDF"),
    "SwiftEBook": ("SwiftEBook", "SwiftGraphicsCore SwiftSVG SwiftMath"),
    "EBookRenderer": ("SwiftEBook", "SwiftEBook"),
    "EBookSystemRenderer": ("SwiftEBook", "CoreGraphics EBookRenderer SwiftEBook SwiftGraphicsCore MathSystemRenderer"),
    "SwiftText": ("SwiftText", "Foundation CryptoKit"),
    "SwiftTextProjection": ("SwiftText", "SwiftText SwiftGraphicsCore"),
    "SwiftTextPDF": ("SwiftText", "SwiftText SwiftTextProjection SwiftPDF SwiftGraphicsCore"),
    "SwiftTextEBook": ("SwiftText", "SwiftText SwiftTextProjection SwiftEBook"),
    "SwiftTextMarkdown": ("SwiftText", "SwiftText SwiftTextProjection SwiftMarkdown"),
    "PDFMetalRenderer": ("SwiftPDF", "PDFRenderer Metal QuartzCore"),
    "SwiftMVG": ("SwiftMVG", "Metal SwiftGraphicsCore"),
    "SVGMVGRenderer": ("SwiftMVG", "SwiftMVG SwiftSVG SwiftGraphicsCore"),
    "MathMVGRenderer": ("SwiftMath", "SwiftMath SwiftMVG"),
    "MarkdownMVGRenderer": ("SwiftMarkdown", "SwiftMarkdown MarkdownRenderer SwiftGraphicsCore SwiftMVG MathMVGRenderer"),
    "EBookMVGRenderer": ("SwiftEBook", "EBookRenderer SwiftEBook SwiftGraphicsCore SwiftMVG SVGMVGRenderer MathMVGRenderer"),
}
# Additional local dependencies behind public products, including internal targets.
INTERNAL = {
    "SwiftGraphicsCoreCT": {"SwiftGraphicsCoreCG"},
    "SVGSystemRenderer": {"SwiftGraphicsCore", "SwiftGraphicsCoreCG", "SwiftGraphicsCoreCT"},
    "MathSystemRenderer": {"SwiftGraphicsCoreCG", "SwiftGraphicsCoreCT"},
    "SwiftMarkdown": {"SwiftGraphicsCoreCT"},
    "MarkdownSystemRenderer": {"SwiftGraphicsCoreCG", "SwiftGraphicsCoreCT"},
    "SwiftPDF": {"SwiftGraphicsCoreCG"},
    "SwiftEBook": {"SwiftCSS", "SwiftGraphicsCoreCT"},
    "EBookSystemRenderer": {"SVGSystemRenderer", "SwiftGraphicsCoreCG", "SwiftGraphicsCoreCT"},
    "EBookMVGRenderer": {"SwiftSVG"},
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
    ("SwiftMath", "let box = MathBox()", "inaccessible"),
    ("SwiftMath", "let expr = MathExpression()", "inaccessible"),
    ("SwiftPDF", "let key = PDFPageKey()", "inaccessible"),
    ("SwiftPDF", "let viewport = PDFViewport()", "inaccessible"),
    ("SwiftPDF", "let snapshot = PDFSnapshot()", "inaccessible"),
    ("SwiftMarkdown", "let doc = MarkdownDocument()", "inaccessible"),
    ("SwiftMarkdown", "let page = MarkdownPage()", "inaccessible"),
    ("SwiftMarkdown", "func edit(_ d: MarkdownDocument) throws { "
     '_ = try d.replacing(0..<1, with: "") }', "cannot convert"),
    ("SwiftText", "let anchor = TextAnchor()", "missing argument"),
    ("SwiftText", "func bad(_ c: TextChunk) { _ = c.anchor.utf8 }", None),
    ("SwiftTextProjection", "let block = TextBlock()", "missing argument"),
    ("SwiftPDF", "let line = PDFTextLine()", "inaccessible"),
    ("PDFRenderer", "func bad(_ f: PDFFrameRequest) { f.quality = .preview }", "cannot assign"),
    ("SwiftMarkdown", "func bad(_ d: MarkdownDocument) throws { _ = try d.applying([0]) }", "cannot convert"),
    ("SwiftMarkdown", "let result = MarkdownEditResult()", "inaccessible"),
    ("SwiftMath", "let node = MathNode()", "inaccessible"),
    ("SwiftSVG", "let scene = SVGScene()", "inaccessible"),
]


def check_links(path):
    text = path.read_text()
    for ref in re.findall(r"\]\(([^)]+)\)", text):
        if "://" not in ref and not (path.parent / unquote(ref.split("#")[0])).is_file():
            raise ValueError(f"{path}: unresolved link {ref}")
    return text


def check_products():
    """Check today's local packages independently of the target module graph."""
    document = (LIB / "GraphicsContracts.md").read_text()
    heading = "## 当前 SwiftPM 产品与依赖"
    if document.splitlines().count(heading) != 1:
        raise ValueError(f"Expected one {heading} section in GraphicsContracts.md")
    table = document.split(heading, 1)[1].split("\n## ", 1)[0]
    rows = {}
    for line in table.splitlines():
        if line.startswith("| Swift"):
            name, products, dependencies = (part.strip() for part in line.strip("|").split("|"))
            if name in rows:
                raise ValueError(f"Duplicate package: {name}")
            local = [] if dependencies == "无" else sorted(dependencies.split("、"))
            rows[name] = (sorted(products.split("、")), local)
    actual = {}
    for name in sorted({entry[0] for entry in MODULES.values()}):
        root = LIB / name
        if not (root / "Package.swift").is_file():
            continue
        manifest = json.loads(subprocess.check_output(
            ["swift", "package", "--package-path", root, "dump-package"]))
        if manifest["name"] != name:
            raise ValueError(f"{root}: unexpected package name {manifest['name']}")
        dependencies = []
        for entry in manifest["dependencies"]:
            for local in entry.get("fileSystem", []):
                path = Path(local["path"]).resolve()
                if path.parent != LIB.resolve() or not (path / "Package.swift").is_file():
                    raise ValueError(f"{name}: missing or non-sibling local package {path}")
                dependencies.append(path.name)
        actual[name] = (sorted(product["name"] for product in manifest["products"]), sorted(dependencies))
    if rows != actual:
        raise ValueError(f"Update current SwiftPM product table to match {actual}")
    print(f"{len(actual)} local package manifests checked", flush=True)


def check_graph():
    owners = {name: entry[0] for name, entry in MODULES.items()}
    graph = {package: set() for package in owners.values()}
    seen = set()
    if INTERNAL.keys() - owners.keys():
        raise ValueError("Unknown internal product")
    for name, (package, allowed) in MODULES.items():
        imports = set(allowed.split())
        local = (imports & owners.keys()) | INTERNAL.get(name, set())
        if local - seen:
            raise ValueError(f"{name}: unknown or out-of-order dependencies {local - seen}")
        if "Metal" in imports and name not in {"PDFMetalRenderer", "SwiftMVG"}:
            raise ValueError(f"{name}: system path imports Metal")
        graph[package].update(owners[dep] for dep in local if owners[dep] != package)
        seen.add(name)
    TopologicalSorter(graph).prepare()
    table = {}
    for row in (LIB / "SwiftGraphicsCore/DESIGN.md").read_text().splitlines():
        if row.startswith("| SwiftGraphicsCore |") or row.startswith("| [Swift"):
            _, label, deps, _, _ = row.split("|")
            owner = label.strip().strip("[").split("]")[0]
            if owner in table:
                raise ValueError(f"Duplicate dependency row: {owner}")
            entries = deps.strip().split("、")
            if "SwiftMVG" in entries or any(d.startswith("可选 ") and d != "可选 SwiftMVG" for d in entries):
                raise ValueError(f"{owner}: only SwiftMVG is an optional local backend")
            table[owner] = {d.removeprefix("可选 ") for d in entries if d != "无"}
    if graph != table:
        raise ValueError(f"Check documented package dependencies against {graph}")


def extract():
    check_graph()
    blocks = {name: [] for name in MODULES}
    check_links(LIB / "GraphicsContracts.md")
    for path in sorted((LIB / "SwiftText/Sources/SwiftText").glob("*.swift")):
        blocks["SwiftText"].append(path.read_text())
    for package in sorted({entry[0] for entry in MODULES.values()}):
        root = LIB / package
        paths = [root / "DESIGN.md"]
        if package in ("SwiftMVG", "SwiftEBook"):
            check_links(root / "README.md")
            paths.append(root / "SHARED-API.md")
        for path in paths:
            text = check_links(path)
            snippets = re.findall(r"^```swift\n(.*?)^```$", text, re.M | re.S)
            if len(snippets) != text.count("```swift\n"):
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
        swift("-emit-module", "-module-name", name, "-package-name", MODULES[name][0], src)
        if name == "SwiftTextMarkdown":
            swift("-typecheck", CLIENT.with_name("TextContractClient.swift"))
        if name == "EBookSystemRenderer":
            # No MVG module exists yet in this SDK's temporary search directory.
            swift("-typecheck", "-D", "SYSTEM_ONLY", CLIENT)
        if name == "PDFMetalRenderer":
            swift("-typecheck", "-D", "PDF_ONLY", CLIENT)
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
    print(f"{target}: {len(modules)} modules, system-only, PDF Metal, combined and SwiftText clients, "
          f"{len(PROBES)} boundary probes passed", flush=True)


def implementation_hashes():
    package = LIB / "SwiftText"
    files = [package / "Package.swift", *sorted((package / "Sources").rglob("*.swift"))]
    return {str(path.relative_to(package)): hashlib.sha256(path.read_bytes()).hexdigest() for path in files}


def check_behavior():
    package = LIB / "SwiftText"
    options = ["--package-path", str(package), "--scratch-path", str(ROOT / ".build/swifttext"), "-j", "6"]
    subprocess.run(["swift", "test", *options], check=True)
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
    ios = ["--triple", TARGETS[1][1], "--sdk", sdk]
    subprocess.run(["swift", "build", *options, *ios], check=True)
    # These examples import the shipping PDFKit and Reader SPI adapters, not the stubs.
    text = (package / "DESIGN.md").read_text()
    examples = re.findall(r"^```swift-example\n(.*?)^```$", text, re.M | re.S)
    adapters = {"SwiftTextPDF", "SwiftTextEBook"}
    imports = {line.split()[-1] for example in examples for line in example.splitlines()
               if re.fullmatch(r"(?:@_spi\(Reader\) )?import \w+", line.strip())}
    if len(examples) < 2 or not adapters <= imports or len(examples) != text.count("```swift-example\n"):
        raise ValueError("Missing or malformed SwiftText examples")
    with tempfile.TemporaryDirectory(prefix="swifttext-examples-") as folder:
        for platform, target in TARGETS:
            flags = ios if platform == "iphoneos" else []
            output = Path(subprocess.check_output(
                ["swift", "build", *options, *flags, "--show-bin-path"], text=True).strip())
            sdk_path = subprocess.check_output(["xcrun", "--sdk", platform, "--show-sdk-path"], text=True).strip()
            for index, example in enumerate(examples):
                path = Path(folder) / f"Example{index}.swift"
                path.write_text(example)
                subprocess.run(["xcrun", "swiftc", "-typecheck", "-swift-version", "6", "-warnings-as-errors",
                                "-target", target, "-sdk", sdk_path, "-I", output, "-I", output / "Modules",
                                path], check=True)
            print(f"{target}: {len(examples)} SwiftText examples checked", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--freeze", action="store_true", help="Write reviewed fingerprints after both SDKs pass")
    parser.add_argument("--behavior", action="store_true", help="Also test SwiftText and build its iOS products")
    args = parser.parse_args()
    check_products()
    sources = extract()
    baseline = {"version": 3, "swiftTextFiles": implementation_hashes(), "modules": {
        name: {"package": MODULES[name][0], "imports": sorted(MODULES[name][1].split()),
               "internal": sorted(INTERNAL.get(name, set())),
               "sha256": hashlib.sha256(code.encode()).hexdigest()}
        for name, code in sources.items()
    }}
    if not args.freeze:
        frozen = json.loads(LOCK.read_text())
        if frozen != baseline:
            old, new = frozen["modules"], baseline["modules"]
            changed = sorted(key for key in old.keys() | new.keys() if old.get(key) != new.get(key))
            before, after = frozen.get("swiftTextFiles", {}), baseline["swiftTextFiles"]
            changed += sorted(key for key in before.keys() | after.keys() if before.get(key) != after.get(key))
            raise ValueError(f"Review interface changes before freezing: {changed}")
    with tempfile.TemporaryDirectory(prefix="graphics-contracts-") as folder:
        for sdk, target in TARGETS:
            verify(sdk, target, sources, Path(folder))
    if args.freeze or args.behavior:
        check_behavior()
    if args.freeze:
        if extract() != sources or implementation_hashes() != baseline["swiftTextFiles"]:
            raise RuntimeError("Declarations changed during validation")
        with tempfile.NamedTemporaryFile(mode="w", dir=LIB, delete=False) as pending:
            pending.write(json.dumps(baseline, indent=2, sort_keys=True) + "\n")
        Path(pending.name).chmod(0o644)
        Path(pending.name).replace(LOCK)
    print("Interface freeze verified. Runtime rendering is not exercised.")


if __name__ == "__main__":
    main()
