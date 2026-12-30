"""Check the Reader SPI from built Release modules on both Apple platforms."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def fingerprint(root, platform, sdk, target, suffix):
    build = root / platform / "Build"
    products = build / "Products" / ("Release" + suffix)
    maps = build / "Intermediates.noindex" / ("GeneratedModuleMaps" + suffix)
    with tempfile.TemporaryDirectory() as temp:
        for module in ("CHarfBuzz", "CImageCodec", "CTextBoundary"):
            folder = Path(temp) / module
            folder.mkdir()
            (folder / "module.modulemap").write_bytes((maps / (module + ".modulemap")).read_bytes())
        sdk_path = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
        subprocess.run(["xcrun", "swift-symbolgraph-extract", "-target", target, "-sdk", sdk_path,
                        "-module-name", "MVGPresentation", "-include-spi-symbols",
                        "-skip-synthesized-members", "-output-dir", temp,
                        "-I", products, "-I", temp, "-F", products], check=True)
        rows = []
        for path in Path(temp).glob("MVGPresentation*.symbols.json"):
            graph = json.loads(path.read_text())
            for symbol in graph["symbols"]:
                declaration = "".join(part["spelling"] for part in symbol["declarationFragments"])
                rows.append([symbol["pathComponents"], symbol["kind"]["identifier"],
                             symbol["accessLevel"], symbol.get("spi", False), declaration])
        if not rows:
            raise ValueError("missing presentation symbols")
        data = json.dumps(sorted(rows), separators=(",", ":")).encode()
        return len(rows), hashlib.sha256(data).hexdigest()


if __name__ == "__main__":
    root = Path(sys.argv[1]).resolve()
    for args in [("mac", "macosx", "arm64-apple-macos14.0", ""),
                 ("pad", "iphoneos", "arm64-apple-ios17.0", "-iphoneos")]:
        result = fingerprint(root, *args)
        print(args[0], *result)
        expected = {
            "mac": (115, "e7be92116214d348079750e05abf2718229c2fa2dd6eb6342538475fccd0c35a"),
            "pad": (113, "b47f6c33b388c734ad1ccc1dec3e70f22af24732489494cb6d962058aed30072"),
        }
        if result != expected[args[0]]:
            raise SystemExit(f"{args[0]} MVGPresentation Reader SPI changed")
