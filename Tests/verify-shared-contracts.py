"""Check the nine package specifications and compare implemented public APIs."""
import argparse
from concurrent.futures import ThreadPoolExecutor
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
    "GraphicsCore": ("GraphicsCore", "Foundation"),
    "GraphicsCoreCG": ("GraphicsCore", "CoreGraphics GraphicsCore"),
    "GraphicsCoreCT": ("GraphicsCore", "CoreText GraphicsCore"),
    "CSS": ("CSS", "GraphicsCore"),
    "SVG": ("SVG", "Foundation CSS GraphicsCore"),
    "SwiftMath": ("SwiftMath", "GraphicsCore GraphicsCoreCT"),
    "MathSystemRenderer": ("SwiftMath", "GraphicsCore SwiftMath"),
    "SwiftMarkdown": ("SwiftMarkdown", "GraphicsCore SwiftMath"),
    "MarkdownRenderer": ("SwiftMarkdown", "SwiftMarkdown GraphicsCore"),
    "MarkdownSystemRenderer": ("SwiftMarkdown", "SwiftMarkdown MarkdownRenderer GraphicsCore MathSystemRenderer"),
    "SwiftText": ("SwiftText", "Foundation CryptoKit"),
    "SwiftTextProjection": ("SwiftText", "SwiftText GraphicsCore"),
    "SwiftTextMarkdown": ("SwiftText", "SwiftText SwiftTextProjection SwiftMarkdown"),
    "MVG": ("MVG", "Foundation GraphicsCoreHB Metal GraphicsCore"),
    "SVGRenderer": ("MVG", "MVG SVG SVGHBText GraphicsCore"),
    "MathMVGRenderer": ("SwiftMath", "SwiftMath MVG"),
    "MarkdownMVGRenderer": ("SwiftMarkdown", "SwiftMarkdown MarkdownRenderer GraphicsCore MVG MathMVGRenderer"),
}
# Freeze the SwiftPM products and their direct local target/product dependencies.
# EBookRenderer exposes its host-facing contract as Reader SPI.
PRODUCT_INTERFACES = {
    "PDFLabelCore": ("PDF", ""),
    "PDFCatalogCore": ("PDF", "PDFCore"),
    "PDFCore": ("PDF", "PDFObjectStore PDFLabelCore GraphicsCore GraphicsCoreHB"),
    "PDF": ("PDF", "PDFLabelCore PDFCatalogCore PDFCore GraphicsCore"),
    "PDFRenderer": ("MVG", "MVG GraphicsCore PDFCore"),
    "PDFViewer": ("MVG", "MVGPresentation PDFRenderer PDFCore"),
    "BookCompression": ("EBook", ""),
    "EBookLayout": ("EBook", "PublicationCore EBookStyles SwiftMathCore CSS GraphicsCore SVG GraphicsCoreHB"),
    "EBook": ("EBook", "PublicationCore EPUBCore KindleCore EBookStyles KindleKF8 KindleMOBI GraphicsCore EBookLayout"),
    "EBookRendering": ("EBook", "EBook"),
    "EBookSystemRenderer": ("EBook", "EBook EBookRendering EBookLayout EBookStyles PublicationCore "
                                    "GraphicsCore GraphicsCoreCG GraphicsCoreHBCG GraphicsCoreHB MVGCG"),
    "EBookRenderer": ("EBook", "EBook EBookLayout EBookRendering GraphicsCore MVGPresentation MVG SVGRenderer"),
}
EBOOK_DYNAMIC_PRODUCTS = {
    "EBookLayoutDynamic": ["EBookLayout"],
    "EBookRenderers": ["EBookSystemRenderer", "EBookRenderer"],
}
READER_SPI = {"EBookRenderer"}
SHIPPED = {
    "GraphicsCoreHB": ("GraphicsCore", "GraphicsCore"),
    "SVGHBText": ("SVG", "SVG GraphicsCore GraphicsCoreHB"),
    "MVGCG": ("MVG", "MVG SVGRenderer SVG"),
    **PRODUCT_INTERFACES,
}
PACKAGES = {owner for owner, _ in (*MODULES.values(), *SHIPPED.values())}
SUPPORT_PACKAGES = {"OpenSSLSupport"}
# Additional local dependencies behind public products, including internal targets.
INTERNAL = {
    "GraphicsCoreCT": {"GraphicsCoreCG"},
    "MathSystemRenderer": {"GraphicsCoreCG", "GraphicsCoreCT"},
    "SwiftMarkdown": {"GraphicsCoreCT"},
    "MarkdownSystemRenderer": {"GraphicsCoreCG", "GraphicsCoreCT"},
}
TARGETS = [
    ("macosx", "arm64-apple-macosx14.0"),
    ("iphoneos", "arm64-apple-ios17.0"),
]
PROBES = [
    ("GraphicsCore", "let space: ColorSpace = .displayP3", None),
    ("GraphicsCore", "let space: GraphicsSpace = .sRGB", "cannot find type"),
    ("GraphicsCore", "func f(_ r: TextRange) { _ = r.bounds }", None),
    ("GraphicsCore", "func f(_ m: TextIndexMap) throws { _ = try m.range(0..<1) }", "missing argument"),
    ("GraphicsCore", "func f(_ m: TextMapping, _ s: any FontResources) throws { "
     "_ = try TextBlob(runs: [], fonts: s, mapping: m) }", "extra argument"),
    ("GraphicsCore", "let g: GradientGeometry", "cannot find type"),
    ("MVG", "let p: RasterPaint", "cannot find type"),
    ("MVG", "func check(_ mode: Antialiasing) { "
     "switch mode { case .area, .msaa4, .msaa8, .msaa16: break } }", None),
    ("MVG", "let list = DisplayList()", "inaccessible"),
    ("MVG", "let prepared = PreparedScene()", "inaccessible"),
    ("MVG", "let scene = CompiledScene()", "inaccessible"),
    ("MVG", "let tile = RenderedTile()", "inaccessible"),
    ("GraphicsCore", "let bad = TextRange()", "inaccessible"),
    ("SwiftMath", "let box = MathBox()", "inaccessible"),
    ("SwiftMath", "let expr = MathExpression()", "inaccessible"),
    ("SwiftMarkdown", "let doc = MarkdownDocument()", "inaccessible"),
    ("SwiftMarkdown", "let page = MarkdownPage()", "inaccessible"),
    ("SwiftMarkdown", "func edit(_ d: MarkdownDocument) throws { "
     '_ = try d.replacing(0..<1, with: "") }', "cannot convert"),
    ("SwiftText", "let anchor = TextAnchor()", "missing argument"),
    ("SwiftText", "func bad(_ c: TextChunk) { _ = c.anchor.utf8 }", None),
    ("SwiftTextProjection", "let block = TextBlock()", "missing argument"),
    ("SwiftMarkdown", "func bad(_ d: MarkdownDocument) throws { _ = try d.applying([0]) }", "cannot convert"),
    ("SwiftMarkdown", "let result = MarkdownEditResult()", "inaccessible"),
    ("SwiftMath", "let node = MathNode()", "inaccessible"),
    ("SVG", "let scene = SVGScene()", "inaccessible"),
]


def document_anchors(text):
    anchors = set(re.findall(r'<a\s+id="([^"]+)"', text))
    counts = {}
    for title in re.findall(r"^#{1,6} (.+)$", text, re.M):
        slug = re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
        count = counts.get(slug, 0)
        anchors.add(f"{slug}-{count}" if count else slug)
        counts[slug] = count + 1
    return anchors


def check_links(path, *, designs_only=False):
    text = path.read_text()
    module_docs = {"DESIGN.md", "IMPLEMENTATION.md"}
    for ref in re.findall(r"\]\(([^)]+)\)", text):
        if "://" in ref:
            continue
        name, _, anchor = unquote(ref).partition("#")
        target = path.parent / name if name else path
        if designs_only and target.name not in module_docs:
            continue
        if not target.exists() or (anchor and not target.is_file()):
            raise ValueError(f"{path}: unresolved link {ref}")
        if anchor and target.name in module_docs and anchor not in document_anchors(target.read_text()):
            raise ValueError(f"{path}: missing heading {ref}")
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
        if line.startswith("| ") and not line.startswith(("| 当前包 |", "| ---")):
            name, products, dependencies = (part.strip() for part in line.strip("|").split("|"))
            if name in rows:
                raise ValueError(f"Duplicate package: {name}")
            local = [] if dependencies == "无" else sorted(dependencies.split("、"))
            rows[name] = (sorted(products.split("、")), local)
    actual = {}
    for name in sorted(PACKAGES | SUPPORT_PACKAGES):
        root = LIB / name
        manifest = json.loads(subprocess.check_output(
            ["swift", "package", "--package-path", root, "--scratch-path",
             ROOT / ".build" / "contracts-manifests" / name, "dump-package"]))
        if manifest["name"] != name:
            raise ValueError(f"{root}: unexpected package name {manifest['name']}")
        dependencies = []
        for entry in manifest["dependencies"]:
            for local in entry.get("fileSystem", []):
                path = Path(local["path"]).resolve()
                if path.parent != LIB.resolve() or not (path / "Package.swift").is_file():
                    raise ValueError(f"{name}: missing or non-sibling local package {path}")
                dependencies.append(path.name)
        products = {product["name"]: product for product in manifest["products"]}
        if name == "EBook":
            for product, modules in EBOOK_DYNAMIC_PRODUCTS.items():
                definition = products.get(product, {})
                if definition.get("targets") != modules or definition.get("type") != {"library": ["dynamic"]}:
                    raise ValueError(f"{name}: {product} no longer exports the expected dynamic library: {modules}")
        targets = {target["name"]: target["dependencies"] for target in manifest["targets"]}
        for module, (owner, imports) in PRODUCT_INTERFACES.items():
            if owner != name:
                continue
            if products.get(module, {}).get("targets") != [module]:
                raise ValueError(f"{name}: product {module} must export the target of the same name")
            declared = {values[0] for dependency in targets[module] for values in dependency.values()}
            if declared != set(imports.split()):
                raise ValueError(f"{name}: {module} direct dependencies changed: {sorted(declared)}")
        actual[name] = (sorted(products), sorted(dependencies))
    if rows != actual:
        raise ValueError(f"Update current SwiftPM product table to match {actual}")
    print(f"{len(PACKAGES)} contract packages and {len(SUPPORT_PACKAGES)} support package manifests checked",
          flush=True)


def check_graph():
    products = {**MODULES, **SHIPPED,
                "MVGPresentation": ("MVG", "MVG"),
                "GraphicsCoreHBCG": ("GraphicsCore", "GraphicsCoreCG GraphicsCoreHB"),
                "SwiftMathCore": ("SwiftMath", ""),
                "SwiftTextPDF": ("SwiftText", "SwiftText PDFCore"),
                "SwiftTextEBook": ("SwiftText", "SwiftText EBook")}
    owners = {name: entry[0] for name, entry in products.items()}
    graph = {package: set() for package in PACKAGES}
    if INTERNAL.keys() - owners.keys():
        raise ValueError("Unknown internal product")
    product_graph = {}
    for name, (package, allowed) in products.items():
        imports = set(allowed.split())
        local = (imports & owners.keys()) | INTERNAL.get(name, set())
        if "Metal" in imports and name != "MVG":
            raise ValueError(f"{name}: system path imports Metal")
        product_graph[name] = local
        graph[package].update(owners[dep] for dep in local if owners[dep] != package)
    TopologicalSorter(product_graph).prepare()
    TopologicalSorter(graph).prepare()
    table = {}
    for row in (LIB / "GraphicsCore/DESIGN.md").read_text().splitlines():
        if row.startswith("| GraphicsCore |") or row.startswith("| ["):
            _, label, deps, _, _ = row.split("|")
            owner = label.strip().strip("[").split("]")[0]
            if owner in table:
                raise ValueError(f"Duplicate dependency row: {owner}")
            entries = deps.strip().split("、")
            if "MVG" in entries or any(d.startswith("可选 ") and d != "可选 MVG" for d in entries):
                raise ValueError(f"{owner}: only MVG is an optional local backend")
            table[owner] = {d.removeprefix("可选 ") for d in entries if d != "无"}
    if graph != table:
        raise ValueError(f"Check documented package dependencies against {graph}")


def extract():
    check_graph()
    blocks = {name: [] for name in MODULES}
    check_links(LIB / "GraphicsContracts.md")
    check_links(ROOT / "docs/Product Design.md", designs_only=True)
    for path in sorted((LIB / "SwiftText/Sources/SwiftText").glob("*.swift")):
        blocks["SwiftText"].append(path.read_text())
    for package in sorted(PACKAGES):
        root = LIB / package
        if package in ("MVG", "EBook"):
            check_links(root / "README.md")
        path = root / "DESIGN.md"
        text = check_links(path)
        check_links(root / "IMPLEMENTATION.md")
        headings = re.findall(r"^## (.+)$", text, re.M)
        if (headings.count("冻结接口") != 1 or headings.count("实施进展") != 1
                or headings[-1] != "实施进展"):
            raise ValueError(f"{path}: expected one frozen interface and a final progress section")
        # Integration examples may use Swift fences outside the frozen contract.
        frozen = re.split(r"^## ", text.split("\n## 冻结接口\n", 1)[1], maxsplit=1, flags=re.M)[0]
        snippets = re.findall(r"^```swift\n(.*?)^```$", frozen, re.M | re.S)
        if len(snippets) != frozen.count("```swift\n"):
            raise ValueError(f"{path}: malformed Swift fence")
        for snippet in snippets:
            header = snippet.partition("\n")[0]
            name = header.removeprefix("// Module: ")
            if header == name or name not in MODULES or MODULES[name][0] != package:
                raise ValueError(f"{path}: invalid module {header}")
            blocks[name].append(snippet)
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


def read_mvg_graph(directory, name):
    """Include extensions on imported types, which Swift emits into separate files."""
    symbols, edges = {}, set()
    primary = directory / f"{name}.symbols.json"
    for path in [primary, *sorted(directory.glob(f"{name}@*.symbols.json"))]:
        graph = json.loads(path.read_text())
        for symbol in graph["symbols"]:
            key = symbol["identifier"]["precise"]
            signature = "".join(p["spelling"] for p in symbol["declarationFragments"])
            value = (symbol["kind"]["identifier"], symbol["accessLevel"], signature)
            if key in symbols and symbols[key] != value:
                raise ValueError(f"{name}: conflicting declarations for {key}")
            symbols[key] = value
        for relation in graph["relationships"]:
            if relation["kind"] in {"conformsTo", "inheritsFrom", "requirementOf", "optionalRequirementOf"}:
                edges.add((relation["kind"], relation["source"], relation["target"]))
    if not symbols:
        raise ValueError(f"{name}: empty public interface")
    return symbols, edges


def compare_mvg(name, expected, actual):
    wanted, expected_edges = expected
    found, actual_edges = actual
    changes = [f"{key}: {wanted.get(key)} -> {found.get(key)}"
               for key in sorted(wanted.keys() | found.keys()) if wanted.get(key) != found.get(key)]
    changes.extend(f"missing relationship {edge}" for edge in sorted(expected_edges - actual_edges))
    changes.extend(f"extra relationship {edge}" for edge in sorted(actual_edges - expected_edges))
    if changes:
        raise ValueError(f"{name} public API mismatch:\n" + "\n".join(changes))


def graph_fingerprint(graph):
    symbols, edges = graph
    data = json.dumps([sorted(symbols.items()), sorted(edges)], separators=(",", ":"))
    return hashlib.sha256(data.encode()).hexdigest()


def clang_imports(work):
    clang = work / "hb-imports"
    clang.mkdir()
    for name in ("CHarfBuzz", "CTextBoundary", "CImageCodec"):
        header = LIB / "GraphicsCore" / "Sources" / name / "include" / f"{name}.h"
        (clang / name).mkdir()
        (clang / name / "module.modulemap").write_text(f'module {name} {{ header "{header}" export * }}\n')
    return clang


def package_options(package, jobs):
    return ["--package-path", str(LIB / package),
            "--scratch-path", str(ROOT / ".build" / package.lower()), "-j", str(jobs)]


def build_product(package, sdk_dir, target, *, module=None):
    flags = [*package_options(package, 5), "--triple", target, "--sdk", sdk_dir]
    subprocess.run(["swift", "build", *flags, *(["--target", module] if module else [])], check=True)
    return Path(subprocess.check_output(["swift", "build", *flags, "--show-bin-path"], text=True).strip())


def import_flags(product, clang):
    return ["-I", product, "-I", product / "Modules", "-I", clang, "-F", product]


def extract_graph(work, sdk_dir, target, name, label, flags):
    directory = work / f"{name}-{label}"
    directory.mkdir()
    spi = ["-include-spi-symbols"] if name in READER_SPI else []
    subprocess.run(["xcrun", "swift-symbolgraph-extract", "-target", target, "-sdk", sdk_dir,
                    "-module-cache-path", work / "cache", "-module-name", name,
                    "-skip-synthesized-members", "-output-dir", directory, *spi, *flags],
                   cwd=work, check=True)
    return read_mvg_graph(directory, name)


def verify_mvg(work, sdk_dir, target, cmd, product):
    # Keep the documentation models separate from the SwiftPM products.
    paths = [product, product / "Modules", work / "hb-imports"]
    flags = import_flags(product, paths[-1])
    model = work / "mvg-model"
    model.mkdir()

    for name in ("MVG", "SVGRenderer"):
        subprocess.run([*cmd, "-I", model, "-I", work, *flags, "-emit-module", "-module-name", name, "-package-name", "MVG",
                        "-emit-module-path", model / f"{name}.swiftmodule", work / f"{name}.swift"],
                       cwd=work, check=True)
        expected = extract_graph(work, sdk_dir, target, name, "contract", ["-I", model, "-I", work, *flags])
        actual = extract_graph(work, sdk_dir, target, name, "product", flags)
        compare_mvg(f"{target}: {name}", expected, actual)
        print(f"{target}: {name} matched {len(actual[0])} public symbols and {len(actual[1])} relationships",
              flush=True)
    # The standalone client must only see real SwiftPM dependencies.
    subprocess.run([*cmd, *flags,
                    "-parse-as-library", "-typecheck", CLIENT.with_name("MVGResourceTests.swift")],
                   cwd=work, check=True)
    # Compile the rich text examples separately from the declaration models.
    doc = (LIB / "GraphicsCore" / "DESIGN.md").read_text()
    examples = re.findall(r"^```swift-example\n(.*?)^```$", doc, re.M | re.S)
    if len(examples) < 2 or len(examples) != doc.count("```swift-example\n"):
        raise ValueError("Missing or malformed GraphicsCore examples")
    for index, example in enumerate(examples):
        path = work / f"RichText{index}.swift"
        path.write_text("import Foundation\nimport GraphicsCore\nimport GraphicsCoreHB\n"
                        "func example(fonts: HBFonts, body: FontRequest, heading: FontRequest, "
                        "reading: FontRequest, outline: [PathElement2D]) throws {\n"
                        + example + "\n_ = page\n}\n")
        subprocess.run([*cmd, *flags,
                        "-typecheck", path], cwd=work, check=True)
    return paths


def verify_products(work, sdk_dir, target, cmd, mvg):
    products = {"MVG": mvg}
    for owner in ("PDF", "EBook"):
        products[owner] = build_product(owner, sdk_dir, target)
    products["SVG"] = build_product("SVG", sdk_dir, target, module="SVGHBText")
    clang = work / "hb-imports"
    shipped = {}
    for name, (owner, _) in SHIPPED.items():
        flags = import_flags(products["MVG" if owner == "GraphicsCore" else owner], clang)
        graph = extract_graph(work, sdk_dir, target, name, "product", flags)
        shipped[name] = graph_fingerprint(graph)
        print(f"{target}: {name} exported {len(graph[0])} symbols and {len(graph[1])} relationships", flush=True)

    for owner, client in (("PDF", "PDFCoreContractClient.swift"),
                          ("MVG", "PDFPresentationContractClient.swift"),
                          ("EBook", "EBookContractClient.swift")):
        subprocess.run([*cmd, *import_flags(products[owner], clang), "-parse-as-library",
                        "-typecheck", CLIENT.with_name(client)], cwd=work, check=True)

    probe = work / "StandalonePDFBoundary.swift"
    for module in ("MVG", "PDFRenderer", "PDFViewer"):
        probe.write_text(f"import {module}\n")
        result = subprocess.run([*cmd, *import_flags(products["PDF"], clang), "-typecheck", probe],
                                cwd=work, capture_output=True, text=True)
        if result.returncode != 1 or f"no such module '{module}'" not in result.stderr:
            raise RuntimeError(f"{target}: standalone PDF unexpectedly resolved {module}: {result.stderr}")
    print(f"{target}: standalone PDF, PDF presentation and EBook product clients passed", flush=True)
    return shipped


def synthesized_error_description(symbol):
    return (symbol["pathComponents"][-1:] == ["localizedDescription"]
            and "::SYNTHESIZED::" in symbol["identifier"]["precise"])


def verify(sdk, target, modules, root):
    work = root / sdk
    work.mkdir()
    sdk_dir = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
    base_cmd = ["xcrun", "swiftc", "-sdk", sdk_dir, "-target", target, "-swift-version", "6",
                "-warnings-as-errors", "-module-cache-path", str(work / "cache")]
    cmd = [*base_cmd, "-I", str(work), "-I", str(clang_imports(work))]

    def swift(*args):
        subprocess.run([*cmd, *args], cwd=work, check=True)

    def public_symbols(name, sources, label):
        directory = work / label
        directory.mkdir(exist_ok=True)
        swift("-emit-module", "-module-name", name, "-package-name", MODULES[name][0],
              "-emit-symbol-graph", "-emit-symbol-graph-dir", directory, *sources)
        graph = json.loads((directory / f"{name}.symbols.json").read_text())
        symbols = graph["symbols"]
        # Private Foundation imports add Error.localizedDescription to the
        # implementation graph. Keep explicitly declared members, even on errors.
        if name in {"GraphicsCore", "CSS"}:
            symbols = [s for s in symbols if not synthesized_error_description(s)]
        return {symbol["identifier"]["precise"]: "".join(
            part["spelling"] for part in symbol["declarationFragments"]
        ) for symbol in symbols}

    for name, source in modules.items():
        src = work / f"{name}.swift"
        src.write_text(source)
        if name == "MVG":
            continue  # Compile both declarations together before loading either product.
        if name == "SVGRenderer":
            mvg = build_product("MVG", sdk_dir, target)
            folders = verify_mvg(work, sdk_dir, target, base_cmd, mvg)
            for folder in folders:
                cmd.extend(["-I", str(folder)])
        elif name in {"GraphicsCore", "GraphicsCoreCG", "GraphicsCoreCT", "CSS", "SVG"}:
            # Leave the shipping module in the search path for all downstream clients.
            expected = public_symbols(name, [src], "contract")
            files = sorted((LIB / MODULES[name][0] / "Sources" / name).rglob("*.swift"))
            actual = public_symbols(name, files, "implementation")
            if expected != actual:
                changes = [(expected.get(key), actual.get(key)) for key in sorted(expected.keys() | actual.keys())
                           if expected.get(key) != actual.get(key)]
                raise ValueError(f"{target}: {name} public API mismatch: {changes}")
            print(f"{target}: {name} matched {len(actual)} public symbols", flush=True)
        else:
            swift("-emit-module", "-module-name", name, "-package-name", MODULES[name][0], src)
        if name == "SwiftTextMarkdown":
            swift("-typecheck", CLIENT.with_name("TextContractClient.swift"))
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
    print(f"{target}: {len(modules)} models, combined and SwiftText clients, "
          f"{len(PROBES)} boundary probes passed", flush=True)
    return verify_products(work, sdk_dir, target, base_cmd, mvg)


def implementation_hashes():
    package = LIB / "SwiftText"
    files = [package / "Package.swift", *sorted((package / "Sources").rglob("*.swift"))]
    return {str(path.relative_to(package)): hashlib.sha256(path.read_bytes()).hexdigest() for path in files}


def check_behavior():
    package = LIB / "SwiftText"
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
    ios = ["--triple", TARGETS[1][1], "--sdk", sdk]

    def build_and_test(root):
        flags = package_options(root.name, 3)
        subprocess.run(["swift", "test", *flags], check=True)
        subprocess.run(["swift", "build", *flags, *ios], check=True)
        return flags

    # The two longest suites have independent build trees. Keep the total
    # SwiftPM job count bounded while exercising their Metal clients.
    names = PACKAGES - {package.name}
    with ThreadPoolExecutor(max_workers=2) as workers:
        list(workers.map(build_and_test, (LIB / name for name in sorted(names))))
    options = build_and_test(package)
    check_swifttext_examples(options, ios)


def check_swifttext_examples(options, ios):
    # The examples load the shipping adapters and their SwiftPM dependencies.
    text = (LIB / "SwiftText" / "DESIGN.md").read_text()
    examples = re.findall(r"^```swift-example\n(.*?)^```$", text, re.M | re.S)
    adapters = {"SwiftTextPDF", "SwiftTextEBook"}
    imports = {line.split()[-1] for example in examples for line in example.splitlines()
               if re.fullmatch(r"(?:@_spi\(Reader\) )?import \w+", line.strip())}
    if len(examples) < 2 or not adapters <= imports or len(examples) != text.count("```swift-example\n"):
        raise ValueError("Missing or malformed SwiftText examples")
    with tempfile.TemporaryDirectory(prefix="swifttext-examples-") as folder:
        clang = clang_imports(Path(folder))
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
                                "-I", clang, "-F", output, path], check=True)
            print(f"{target}: {len(examples)} SwiftText examples checked", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--freeze", action="store_true", help="Write reviewed fingerprints after both SDKs pass")
    parser.add_argument("--behavior", action="store_true", help="Also run all nine macOS package test suites and build their iOS products")
    args = parser.parse_args()
    check_products()
    sources = extract()
    baseline = {"version": 5, "swiftTextFiles": implementation_hashes(), "modules": {
        name: {"package": MODULES[name][0], "imports": sorted(MODULES[name][1].split()),
               "internal": sorted(INTERNAL.get(name, set())),
               "sha256": hashlib.sha256(code.encode()).hexdigest()}
        for name, code in sources.items()
    }}
    if not args.freeze:
        frozen = json.loads(LOCK.read_text())
        if {k: v for k, v in frozen.items() if k != "shipped"} != baseline:
            old, new = frozen["modules"], baseline["modules"]
            changed = sorted(key for key in old.keys() | new.keys() if old.get(key) != new.get(key))
            before, after = frozen.get("swiftTextFiles", {}), baseline["swiftTextFiles"]
            changed += sorted(key for key in before.keys() | after.keys() if before.get(key) != after.get(key))
            raise ValueError(f"Review interface changes before freezing: {changed}")
    baseline["shipped"] = {
        name: {"package": owner, "dependencies": sorted(deps.split()), "symbols": {},
               **({"includesSPI": True} if name in READER_SPI else {})}
        for name, (owner, deps) in SHIPPED.items()
    }
    with tempfile.TemporaryDirectory(prefix="graphics-contracts-") as folder:
        for sdk, target in TARGETS:
            values = verify(sdk, target, sources, Path(folder))
            for name, digest in values.items():
                baseline["shipped"][name]["symbols"][target] = digest
    if not args.freeze and frozen != baseline:
        old, new = frozen.get("shipped", {}), baseline["shipped"]
        changed = sorted(name for name in old.keys() | new.keys() if old.get(name) != new.get(name))
        raise ValueError(f"Shipped interfaces or dependencies changed: {changed}. Review before freezing.")
    if args.freeze or args.behavior:
        check_behavior()
    if args.freeze:
        check_products()
        if extract() != sources or implementation_hashes() != baseline["swiftTextFiles"]:
            raise RuntimeError("Declarations changed during validation")
        with tempfile.NamedTemporaryFile(mode="w", dir=LIB, delete=False) as pending:
            pending.write(json.dumps(baseline, indent=2, sort_keys=True) + "\n")
        Path(pending.name).chmod(0o644)
        Path(pending.name).replace(LOCK)
    print("Interface freeze verified.")


if __name__ == "__main__":
    main()
