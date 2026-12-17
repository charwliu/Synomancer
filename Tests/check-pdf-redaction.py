"""Check the synthetic outputs written by --pdf-group with READER_REDACTION_FIXTURE set."""

import argparse
from pathlib import Path
import subprocess
import tempfile


def run(*args):
    return subprocess.check_output(args)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check(base, work):
    for kind in ("plain", "mixed", "jpeg", "history"):
        source = base if kind == "plain" else Path(f"{base}.{kind}.pdf")
        run("qpdf", "--check", source)
        stream = run("qpdf", "--qdf", "--object-streams=disable", source, "-")
        text = run("pdftotext", source, "-").split()
        expected = [b"PUBLIC", b"UNCHANGED"] if kind == "plain" else [b"ANCHOR", b"PUBLIC", b"FIXED", b"LAST"]
        require(text == expected, f"{kind} unexpected searchable text {text}")
        for marker in ("SENSITIVE", "PRIVATE", "ANNO_ONLY", "ATTACH_ONLY", "/EmbeddedFiles", "/Prev"):
            for encoding in ("ascii", "utf-16be"):
                value = marker.encode(encoding)
                require(value not in stream and value.hex().encode() not in stream.lower(),
                        f"{kind} retained {marker}")
        prefix = work / kind
        run("pdfimages", source, prefix)
        images = sorted(work.glob(f"{kind}-*"))
        count = {"plain": 0, "mixed": 1, "jpeg": 1, "history": 2}[kind]
        require(len(images) == count, f"{kind} expected {count} images")
        if kind in ("mixed", "jpeg"):
            header, size, maximum, rgb = images[0].read_bytes().split(b"\n", 3)
            require((header, size, maximum) == (b"P6", b"4 2", b"255") and len(rgb) == 24,
                    f"{kind} unexpected image dimensions or format")
            if kind == "mixed":
                require(rgb == bytes(6) + b"GHIJKLMNOPQRSTUVWX", "Raw RGB samples mismatch")
            else:
                require(rgb[:6] == bytes([255]) * 6, "JPEG mask retained samples")
                require(all(rgb[i] > 230 and max(rgb[i + 1:i + 3]) < 20 for i in range(6, 24, 3)),
                        "JPEG retained area changed")
        print(f"PASS {kind} structure, text, markers and extracted images")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path, help="Path used for READER_REDACTION_FIXTURE")
    with tempfile.TemporaryDirectory() as directory:
        check(parser.parse_args().fixture.resolve(), Path(directory))
