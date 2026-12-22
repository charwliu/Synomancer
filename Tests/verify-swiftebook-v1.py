"""Verify the documented contracts without building or launching Synomancer."""

import hashlib
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIBRARIES = ROOT / "Libraries"


def declarations(name):
    path = LIBRARIES / name / "DESIGN.md"
    doc = path.read_text(encoding="utf-8")
    for link in re.findall(r"\]\(([^)]+)\)", doc):
        if "://" not in link and not (path.parent / link).is_file():
            raise ValueError(f"Missing link in {path}: {link}")
    blocks = re.findall(r"^```swift\n(.*?)^```$", doc, re.M | re.S)
    if name == "SwiftMVG":
        # Section 6 is an application example outside the frozen module.
        if len(blocks) != 9:
            raise ValueError("Review SwiftMVG block boundaries")
        del blocks[5]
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
        output = ["-emit-library", "-static"] if sdk == "macosx" and name == "SwiftEBook" else []
        compile_swift("-emit-module", "-module-name", name, *output, path, *sources)

    blocks = declarations("SwiftEBook")
    expected = ["SwiftEBook"] * 4 + ["EBookSystemRenderer", "EBookMVGRenderer"]
    if [b.splitlines()[0] for b in blocks] != [f"// Module: {name}" for name in expected]:
        raise ValueError("Review SwiftEBook V1 module boundaries")
    core, layout, budget, request, system, bridge = blocks
    module("SwiftEBook", "\n".join([core, layout, budget, request]))
    client = ROOT / "Tests" / "SwiftEBookV1Tests.swift"
    compile_swift("-parse-as-library", "-typecheck", client)
    if sdk == "macosx":
        compile_swift("-parse-as-library", client, "-L", ".", "-lSwiftEBook", "-o", "checks")
        subprocess.run([folder / "checks"], cwd=folder, check=True)

    module("EBookSystemRenderer", system)
    compile_swift("-parse-as-library", "-typecheck", "-D", "CHECK_SYSTEM", client)

    # Combine existing value types with future declarations. No kernels run here.
    mvg = "\n".join(declarations("SwiftMVG")).replace("import SwiftMVG\n", "")
    mvg += "\nextension Bundle { static var module: Bundle { .main } }\n"
    sources = sorted((LIBRARIES / "SwiftMVG/Sources/SwiftMVG").glob("*.swift"))
    module("SwiftMVG", mvg, sources)
    module("EBookMVGRenderer", bridge)
    compile_swift("-parse-as-library", "-typecheck", "-D", "CHECK_MVG", client)
    compile_swift("-parse-as-library", "-typecheck", "-D", "CHECK_SYSTEM", "-D", "CHECK_MVG", client)
    print(f"Swift 6 contract clients passed on {target}")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="ebook-v1-") as tmp:
        verify(Path(tmp) / "mac", "macosx", "arm64-apple-macosx14.0")
        verify(Path(tmp) / "ios", "iphoneos", "arm64-apple-ios17.0")
