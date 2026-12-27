"""Build a local shared Regular SC subset for the two matched prose fixtures."""

from pathlib import Path
import subprocess
import sys
import zipfile


def main():
    directory, collection = map(Path, sys.argv[1:])
    codepoints = set()
    for name, path in [("English", "text/part0002.html"), ("Chinese", "OEBPS/Text/part0011.xhtml")]:
        with zipfile.ZipFile(directory / f"{name}.epub") as book:
            codepoints.update(map(ord, book.read(path).decode("utf-8")))
    extra = ",".join(f"{value:X}" for value in sorted(codepoints) if value > 0x24F)
    # Noto Serif CJK static Super OTC, face 12 = NotoSerifCJKsc-Regular.
    subprocess.run([
        "hb-subset", str(collection), "--face-index=12",
        f"--unicodes=0-24F,2000-206F,3000-303F,{extra}",
        f"--output-file={directory / 'Bench.otf'}",
    ], check=True)


if __name__ == "__main__":
    main()
