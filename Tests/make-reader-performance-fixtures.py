#!/usr/bin/env python3
"""Build synthetic reader performance fixtures without distributing book assets."""

import argparse
import hashlib
from html import escape
import json
from pathlib import Path
import random
import struct
import subprocess
import tempfile
import textwrap
import zipfile
import zlib


MIB = 1024 * 1024
SEARCH_PHRASE = "meridian atlas sentinel"
BOOK_TEXT = (
    "The reading room opens before dawn. On each visit a librarian records the "
    "light, the weather, and the number of books returned overnight. At the far "
    "end of the hall a reader compares the observations with a paper map. "
    "Later in the morning the catalogue is checked again, and any corrections "
    "are entered alongside the original note."
)


class PDF:
    def __init__(self):
        self.objects = [b"<< /Type /Catalog /Pages 2 0 R >>", b""]
        self.pages = []

    def add(self, data):
        self.objects.append(data)
        return len(self.objects)

    def stream(self, data, attributes=b""):
        compressed = zlib.compress(data)
        return self.add(
            b"<< /Filter /FlateDecode /Length %d %s >>\nstream\n"
            % (len(compressed), attributes)
            + compressed
            + b"\nendstream"
        )

    def page(self, contents, resources):
        self.pages.append(
            self.add(
                b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
                b"/Resources %s /Contents %d 0 R >>" % (resources, contents)
            )
        )

    def write(self, path):
        self.objects[1] = b"<< /Type /Pages /Count %d /Kids [%s] >>" % (
            len(self.pages),
            b" ".join(b"%d 0 R" % number for number in self.pages),
        )
        offsets = [0]
        with path.open("wb") as output:
            output.write(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
            for number, data in enumerate(self.objects, 1):
                offsets.append(output.tell())
                output.write(b"%d 0 obj\n%s\nendobj\n" % (number, data))
            xref = output.tell()
            output.write(b"xref\n0 %d\n0000000000 65535 f \n" % len(offsets))
            for offset in offsets[1:]:
                output.write(b"%010d 00000 n \n" % offset)
            output.write(
                b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"
                % (len(offsets), xref)
            )


def write_text_pdf(path, page_count):
    document = PDF()
    font = document.add(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
    resources = b"<< /Font << /F1 %d 0 R >> >>" % font
    for page in range(1, page_count + 1):
        lines = [f"Field notes from the reading room, page {page:03d}", ""]
        if page % 10 == 0:
            lines += [f"Reference entry {page:03d}: {SEARCH_PHRASE}.", ""]
        for paragraph in range(1, 8):
            lines.extend(textwrap.wrap(f"Report {page}.{paragraph}. {BOOK_TEXT}", 90))
            lines.append("")
        text = "\n".join(f"({line}) Tj T*" for line in lines)
        commands = f"BT /F1 11 Tf 14 TL 55 736 Td\n{text}\nET"
        document.page(document.stream(commands.encode("ascii")), resources)
    document.write(path)


def write_scanned_pdf(path, temporary, pdftoppm):
    source = temporary / "scan-source.pdf"
    write_text_pdf(source, 500)
    document = PDF()
    contents = document.stream(b"q 612 0 0 792 0 0 cm /Scan Do Q")
    for first in range(1, 501, 20):
        prefix = temporary / "scan"
        subprocess.run(
            [
                pdftoppm, "-gray", "-r", "120", "-f", str(first),
                "-l", str(first + 19), str(source), str(prefix),
            ],
            check=True,
        )
        for image in sorted(temporary.glob("scan-*.pgm")):
            magic, dimensions, max_value, pixels = image.read_bytes().split(b"\n", 3)
            width, height = map(int, dimensions.split())
            if magic != b"P5" or max_value != b"255" or len(pixels) != width * height:
                raise ValueError(f"Unexpected raster format from pdftoppm in {image.name}")
            attributes = (
                b"/Type /XObject /Subtype /Image /ColorSpace /DeviceGray "
                b"/BitsPerComponent 8 /Width %d /Height %d"
            ) % (width, height)
            resource = document.stream(pixels, attributes)
            document.page(contents, b"<< /XObject << /Scan %d 0 R >> >>" % resource)
            image.unlink()
    document.write(path)


def png(width, height, seed):
    def chunk(kind, data):
        return (
            struct.pack(">I", len(data)) + kind + data
            + struct.pack(">I", zlib.crc32(kind + data))
        )

    # Uncorrelated fine detail makes resource sizes stable across source images.
    pixels = random.Random(seed).randbytes(width * height * 3)
    stride = width * 3
    rows = b"".join(b"\0" + pixels[i:i + stride] for i in range(0, len(pixels), stride))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
    )


def write_epub(path, *, image_count, image_side, chapters=80, fixed=False):
    title = "Reader Image Benchmark" if fixed else "Reader Text and Image Benchmark"
    xhtml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<html xmlns="http://www.w3.org/1999/xhtml" lang="en">'
        "<head><title>{title}</title>{viewport}</head><body>{body}</body></html>"
    )
    manifest = [
        '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" '
        'properties="nav"/>'
    ]
    spine, navigation = [], []
    with zipfile.ZipFile(path, "w") as book:
        def put(name, data, compression=zipfile.ZIP_DEFLATED):
            item = zipfile.ZipInfo(name)
            book.writestr(item, data, compress_type=compression)

        put("mimetype", "application/epub+zip", zipfile.ZIP_STORED)
        put(
            "META-INF/container.xml",
            '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
            '<rootfiles><rootfile full-path="OEBPS/content.opf" '
            'media-type="application/oebps-package+xml"/></rootfiles></container>',
        )
        for number in range(1, chapters + 1):
            name = f"chapter-{number:03d}"
            heading = f"Field notes {number:03d}"
            viewport = ""
            if fixed:
                viewport = (
                    f'<meta name="viewport" content="width={image_side}, '
                    f'height={image_side}"/>'
                )
                body = ""
            else:
                body = f"<h1>{heading}</h1>"
                if number % 10 == 0:
                    body += f"<p>Reference entry {number:03d}: {SEARCH_PHRASE}.</p>"
                body += "".join(f"<p>Report {number}.{i}. {BOOK_TEXT}</p>" for i in range(1, 17))
            if number <= image_count:
                image = f"plate-{number:03d}.png"
                put(
                    f"OEBPS/{image}", png(image_side, image_side, 1000 + number),
                    zipfile.ZIP_STORED,
                )
                manifest.append(f'<item id="img{number}" href="{image}" media-type="image/png"/>')
                style = (
                    ' style="position:absolute;inset:0;width:100%;height:100%"'
                    if fixed else ' style="max-width:100%"'
                )
                body += f'<img src="{image}" alt="Detail plate {number}"{style}/>'
            put(f"OEBPS/{name}.xhtml", xhtml.format(title=heading, viewport=viewport, body=body))
            manifest.append(f'<item id="{name}" href="{name}.xhtml" media-type="application/xhtml+xml"/>')
            spine.append(f'<itemref idref="{name}"/>')
            navigation.append(f'<li><a href="{name}.xhtml">{heading}</a></li>')
        put(
            "OEBPS/nav.xhtml",
            xhtml.format(
                title="Contents", viewport="",
                body='<nav xmlns:epub="http://www.idpf.org/2007/ops" epub:type="toc"><ol>'
                + "".join(navigation) + "</ol></nav>",
            ),
        )
        layout = '<meta property="rendition:layout">pre-paginated</meta>' if fixed else ""
        put(
            "OEBPS/content.opf",
            '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
            f'<dc:identifier id="bookid">urn:synomancer:perf:{escape(path.stem)}</dc:identifier>'
            f"<dc:title>{title}</dc:title><dc:language>en</dc:language>"
            '<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta>'
            f"{layout}</metadata><manifest>{''.join(manifest)}</manifest>"
            f"<spine>{''.join(spine)}</spine></package>",
        )


def version(program, argument):
    result = subprocess.run(
        [program, argument], check=True, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, text=True,
    )
    return result.stdout.splitlines()[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--ebook-convert", default="ebook-convert", help="Calibre CLI path")
    parser.add_argument("--pdftoppm", default="pdftoppm", help="Poppler CLI path")
    args = parser.parse_args()
    report = {
        "search_query": SEARCH_PHRASE,
        "tools": {
            "ebook_convert": version(args.ebook_convert, "--version"),
            "pdftoppm": version(args.pdftoppm, "-v"),
        },
        "files": {},
    }
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output) as scratch:
        temporary = Path(scratch)
        pdf = temporary / "text-300.pdf"
        epub = temporary / "reflow-10mib.epub"
        azw3 = temporary / "kf8-30mib.azw3"
        scan = temporary / "scan-500.pdf"
        images = temporary / "large-images.epub"
        write_text_pdf(pdf, 300)
        write_epub(epub, image_count=8, image_side=660)
        source = temporary / "kf8-source.epub"
        write_epub(source, image_count=24, image_side=660)
        subprocess.run(
            [args.ebook_convert, str(source), str(azw3), "--output-profile", "tablet"],
            check=True,
        )
        for path, expected in ((epub, 10 * MIB), (azw3, 30 * MIB)):
            if abs(path.stat().st_size - expected) > expected * 0.03:
                raise ValueError(f"{path.name} is {path.stat().st_size / MIB:.2f} MiB")
        write_scanned_pdf(scan, temporary, args.pdftoppm)
        write_epub(images, image_count=6, image_side=2048, chapters=6, fixed=True)
        for path in (pdf, epub, azw3, scan, images):
            with path.open("rb") as stream:
                report["files"][path.name] = {
                    "bytes": path.stat().st_size,
                    "sha256": hashlib.file_digest(stream, "sha256").hexdigest(),
                }
            path.replace(args.output / path.name)
        (args.output / "fixtures.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
