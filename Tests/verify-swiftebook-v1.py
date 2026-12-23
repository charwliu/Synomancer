"""Verify the documented contracts without building or launching Synomancer."""

import hashlib
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
LIBRARIES = ROOT / "Libraries"


def check_topics():
    root = LIBRARIES / "SwiftEBook"
    topics = sorted((root / "docs").glob("*.md"))
    index = (root / "DESIGN.md").read_text(encoding="utf-8")
    product = (ROOT / "docs/Product Design.md").read_text(encoding="utf-8")
    if not topics or {p.name for p in topics} != set(re.findall(r"\]\(docs/([^/)]+\.md)\)", index)):
        raise ValueError("SwiftEBook topic index and files differ")
    for topic in topics:
        if f"](../Libraries/SwiftEBook/docs/{topic.name})" not in product:
            raise ValueError(f"Missing product design reference to {topic}")
        text = topic.read_text(encoding="utf-8")
        if not text.startswith("# ") or "](../DESIGN.md)" not in text:
            raise ValueError(f"Missing title or contract reference in {topic}")
        for link in re.findall(r"\]\(([^)]+)\)", text):
            if "://" not in link and not (topic.parent / unquote(link.split("#")[0])).is_file():
                raise ValueError(f"Missing target in {topic}: {link}")
    print(f"Checked {len(topics)} SwiftEBook topics and product references", flush=True)


def declarations(name, host=None):
    path = LIBRARIES / name / "DESIGN.md"
    doc = path.read_text(encoding="utf-8")
    for link in re.findall(r"\]\(([^)]+)\)", doc):
        if "://" not in link and not (path.parent / link).is_file():
            raise ValueError(f"Missing link in {path}: {link}")
    blocks = re.findall(r"^```swift\n(.*?)^```$", doc, re.M | re.S)
    if name == "SwiftMVG":
        # Section 6 is an application example outside the frozen module.
        if len(blocks) != 10:
            raise ValueError("Review SwiftMVG block boundaries")
        host.write_text(blocks.pop(5), encoding="utf-8")
    digest = hashlib.sha256("\n".join(blocks).encode()).hexdigest()
    if f"SHA-256 为 `{digest}`" not in doc:
        raise ValueError(f"{name} contract changed: {digest}")
    return blocks


def verify(folder, sdk, target):
    folder.mkdir()
    sdk_path = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
    compiler = ["xcrun", "--sdk", sdk, "swiftc", "-swift-version", "6", "-warnings-as-errors",
                "-target", target, "-sdk", sdk_path, "-module-cache-path", str(folder / "cache"),
                "-I", str(folder)]

    def compile_swift(*args):
        subprocess.run([*compiler, *args], cwd=folder, check=True)

    def module(name, code, sources=()):
        path = folder / f"{name}.swift"
        path.write_text(code, encoding="utf-8")
        link = sdk == "macosx" and name in ("SwiftEBook", "EBookRenderer", "SwiftMVG")
        output = ["-emit-library", "-static"] if link else []
        compile_swift("-emit-module", "-module-name", name, *output, path, *sources)

    blocks = declarations("SwiftEBook")
    expected = ["SwiftEBook"] * 6 + ["EBookSystemRenderer", "EBookMVGRenderer", "EBookRenderer"]
    if [b.splitlines()[0] for b in blocks] != [f"// Module: {name}" for name in expected]:
        raise ValueError("Review SwiftEBook V1 module boundaries")
    *base, system, bridge, coordinator = blocks
    # Compare the implemented subset before compiling the full design contract.
    model = LIBRARIES / "SwiftEBook" / "Sources" / "PublicationCore" / "Publication.swift"
    frozen_model = base[0].split("\n", 1)[1].split("public protocol EBookPublication:", 1)[0]
    if model.read_text(encoding="utf-8").strip() != frozen_model.strip():
        raise ValueError("PublicationCore differs from the frozen SwiftEBook V1 model")
    sources = model.parents[1]
    request = (sources / "SwiftEBook/RenderRequest.swift").read_text(encoding="utf-8")
    # The request uses a subset of the layout, session and display-unit declarations.
    for declaration in re.split(r"(?m)(?=^public )", request)[1:]:
        if declaration.strip() not in "\n".join(base):
            raise ValueError(f"SwiftEBook V1 mismatch: {declaration.splitlines()[0]}")
    renderer = (sources / "EBookRenderer/RenderCoordinator.swift").read_text(encoding="utf-8")
    if renderer.strip() != coordinator.split("\n", 1)[1].strip():
        raise ValueError("EBookRenderer differs from the frozen V1 coordinator")
    drawing = (sources / "EBookSystemRenderer/SystemPageRenderer.swift").read_text(encoding="utf-8")
    if system[system.index("public protocol EBookPageDrawing"):].strip() not in drawing:
        raise ValueError("EBookSystemRenderer differs from the frozen V1 drawing protocol")
    module("SwiftEBook", "\n".join(base))
    client = ROOT / "Tests" / "SwiftEBookV1Tests.swift"
    compile_swift("-parse-as-library", "-typecheck", client)
    module("EBookRenderer", coordinator)
    compile_swift("-parse-as-library", "-typecheck", "-D", "CHECK_COORDINATOR", client)
    if sdk == "macosx":
        compile_swift("-parse-as-library", "-D", "CHECK_COORDINATOR", client,
                      "-L", ".", "-lSwiftEBook", "-lEBookRenderer", "-o", "checks")
        subprocess.run([folder / "checks"], cwd=folder, check=True)

    module("EBookSystemRenderer", system)
    compile_swift("-parse-as-library", "-typecheck", "-D", "CHECK_SYSTEM", client)

    # Check the real package surface first. No kernels run here.
    host = folder / "Host.swift"
    blocks = declarations("SwiftMVG", host)
    implemented, boundary, pending = blocks[4].partition("public struct PreparedScene:")
    contract = "\n".join([*blocks[:4], implemented]).replace("import SwiftMVG\n", "")
    actual = LIBRARIES / "SwiftMVG/Sources/SwiftMVG/Contracts.swift"
    if not boundary or actual.read_text(encoding="utf-8").strip() != contract.strip():
        raise ValueError("SwiftMVG phase one declarations differ from V1")
    bundle = "import Foundation\nextension Bundle { static var module: Bundle { .main } }\n"
    sources = sorted((LIBRARIES / "SwiftMVG/Sources/SwiftMVG").glob("*.swift"))
    module("SwiftMVG", bundle, sources)
    readme = (LIBRARIES / "SwiftMVG/README.md").read_text(encoding="utf-8")
    examples = re.findall(r"^```swift\n(.*?)^```$", readme, re.M | re.S)
    for name in ("drawPage", "drawTile"):
        example = folder / f"{name}.swift"
        example.write_text(next(code for code in examples if f"func {name}(" in code), encoding="utf-8")
        compile_swift("-parse-as-library", "-typecheck", example)
    resources = ROOT / "Tests" / "SwiftMVGResourceTests.swift"
    compile_swift("-parse-as-library", "-typecheck", resources)
    if sdk == "macosx":
        compile_swift("-parse-as-library", resources, "-L", ".", "-lSwiftMVG", "-o", "resources")
        subprocess.run([folder / "resources"], cwd=folder, check=True)

    # Only the later phases still need declarations supplied by the design.
    pending_api = "import Metal\n" + "\n".join([boundary + pending, *blocks[5:]])
    module("SwiftMVG", bundle + pending_api, sources)
    # Refer to the initializer itself, so failures cannot be due to missing arguments.
    opaque = ["DisplayList", "CompiledScene", "PreparedScene", "RenderedTile", "EncodedRender"]
    probe = folder / "Construction.swift"
    probe.write_text("import SwiftMVG\n" + "".join(
        f"let construct{kind} = {kind}.init\n" for kind in opaque
    ), encoding="utf-8")
    result = subprocess.run([*compiler, "-typecheck", probe], cwd=folder, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    errors = [line for line in result.stdout.splitlines() if ": error:" in line]
    if result.returncode != 1 or len(errors) != len(opaque) or any(
        not any(f"'{kind}'" in line and "inaccessible" in line for line in errors)
        for kind in opaque
    ):
        raise RuntimeError(f"Unexpected initializer visibility on {target}:\n{result.stdout}")

    module("EBookMVGRenderer", bridge)
    compile_swift("-parse-as-library", "-typecheck", "-D", "CHECK_MVG", client)
    compile_swift("-parse-as-library", "-typecheck", "-D", "CHECK_SYSTEM", "-D", "CHECK_MVG",
                  "-D", "CHECK_COORDINATOR", client, host)
    print(f"Swift 6 contract clients passed on {target}")


if __name__ == "__main__":
    check_topics()
    with tempfile.TemporaryDirectory(prefix="ebook-v1-") as tmp:
        verify(Path(tmp) / "mac", "macosx", "arm64-apple-macosx14.0")
        verify(Path(tmp) / "ios", "iphoneos", "arm64-apple-ios17.0")
