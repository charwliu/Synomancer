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


def ppm(path, size):
    header, actual, maximum, samples = path.read_bytes().split(b"\n", 3)
    require((header, actual, maximum) == (b"P6", size, b"255"), f"Unexpected PPM header in {path}")
    require(len(samples) == 3 * int(size.split()[0]) * int(size.split()[1]), "Truncated image")
    return samples


def check_artwork(base, work):
    for kind in ("soft", "hard", "key", "inline", "flate", "repeat"):
        source = Path(f"{base}.{kind}.pdf")
        run("qpdf", "--check", source)
        stream = run("qpdf", "--qdf", "--object-streams=disable", source, "-")
        text = run("pdftotext", source, "-").split()
        expected = {"inline": [], "flate": [], "repeat": [b"PRIVATE", b"PUBLIC"]}.get(kind, [b"PUBLIC"])
        require(text == expected, f"{kind} unexpected text {text}")
        for marker in (b"WRONG", b"/Prev", b"/Subtype /Form", b"/EmbeddedFiles"):
            require(marker not in stream, f"{kind} retained {marker}")
        if kind != "repeat":
            require(b"PRIVATE" not in stream and b"414243444546" not in stream, f"{kind} source retained")
        run("pdfimages", source, work / kind)
        images = sorted(work.glob(f"{kind}-*"))
        require(len(images) == (1 if kind == "repeat" else 2), f"{kind} wrong image count")
        rgb = ppm(images[0], b"4 2")
        if kind == "repeat":
            require(rgb == b"ABCDEFGHIJKLMNOPQRSTUVWX", "Unmarked Form instance changed")
        elif kind in ("inline", "flate"):
            require(rgb == bytes(3) + b"I BCDEFGHIJKLMNOPQRST", "Wrong inline bounds")
            require(ppm(images[1], b"2 1") == b"AAABBB", "ASCIIHex image altered")
        else:
            require(b"/Interpolate true" not in stream, f"{kind} interpolation changed mask edges")
            page = run("pdftoppm", "-singlefile", "-r", "72", source).split(b"\n", 3)[-1]
            require(len(page) == 400 * 320 * 3, f"{kind} unexpected rendered dimensions")
            expected_red = {
                "soft": [0, 207, 255, 166, 166, 195, 195, 195],
                "hard": [0, 255, 71, 74, 77, 80, 255, 86],
                "key": [0, 255, 71, 74, 77, 80, 83, 86],
            }[kind]
            # Centers of the 4 x 2 source samples, composited over white at 72 dpi.
            for i, expected_value in enumerate(expected_red):
                x, y = 50 + 20 * (i % 4), 75 + 20 * (i // 4)
                require(abs(page[3 * (400 * y + x)] - expected_value) <= 3, f"{kind} rendered pixel {i}")
            opacity = ppm(images[1], b"4 2")
            alpha = {
                "soft": [255, 66, 0, 126, 127, 88, 89, 90],
                "hard": [255, 0, 255, 255, 255, 255, 0, 255],
                "key": [255, 0, 255, 255, 255, 255, 255, 255],
            }[kind]
            for i, a in enumerate(alpha):
                start = i * 3
                require(opacity[start:start + 3] == bytes([a]) * 3, f"{kind} wrong opacity at {i}")
                pixel = rgb[start:start + 3]
                if not a or i == 0:
                    require(pixel == bytes(3), f"{kind} exposed hidden RGB at {i}")
                else:
                    # Unpremultiplying fractional opacity introduces rounding in Quartz.
                    require(all(abs(v - (65 + start + c)) <= 3 for c, v in enumerate(pixel)),
                            f"{kind} wrong local resource or color at {i}")
        print(f"PASS {kind} content and extracted samples")


def check(base, work):
    check_artwork(base, work)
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
