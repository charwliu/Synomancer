"""Build a local, six-animation EPUB using the test suite's two solid colors."""
import base64
import re
import struct
import sys
import zipfile
import zlib
from pathlib import Path

source = Path("Libraries/EBook/Tests/EBookTests/LayoutTests.swift").read_text()
samples = dict(re.findall(r'\("(gif|png|webp)", """(.*?)"""\)', source.split("private var timedImages:")[1], re.S))
gif, web, png = (base64.b64decode(samples[key]) for key in ("gif", "webp", "png"))


def chunk(tag, payload):
    return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", zlib.crc32(tag + payload))


def animation(ext):
    if ext == "gif":
        header, frames = gif.split(b"\x21\xf9", 1)
        pair = b"\x21\xf9" + frames[:-1].replace(b"\x21\xf9\x04\x00\x0d", b"\x21\xf9\x04\x00\x07")
        return header + pair * 60 + b";"
    if ext == "webp":
        header, frames = web.split(b"ANMF", 1)
        pair = bytearray(b"ANMF" + frames)
        pair[pair.index(b"ANMF", 4) + 20] = 70
        body = header[8:] + pair * 60
        return b"RIFF" + struct.pack("<I", len(body)) + body
    body = png[:33] + chunk(b"acTL", struct.pack(">II", 120, 0))
    colors = (bytes([255, 0, 0, 255]), bytes([0, 0, 255, 255]))
    for i in range(120):
        body += chunk(b"fcTL", struct.pack(">IIIIIHHBB", max(0, 2*i-1), 160, 96, 0, 0, 7, 100, 0, 0))
        raw = zlib.compress((b"\0" + colors[i % 2] * 160) * 96)
        body += chunk(b"fdAT", struct.pack(">I", 2*i) + raw) if i else chunk(b"IDAT", raw)
    return body + chunk(b"IEND", b"")


with zipfile.ZipFile(sys.argv[1], "w") as book:
    book.writestr("mimetype", "application/epub+zip")
    book.writestr("META-INF/container.xml", """<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        <rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>""")
    items = []
    flags = []
    for i, ext in enumerate(("gif", "webp", "png") * 2):
        path = f"flag{i}.{ext}"
        book.writestr(path, animation(ext))
        items.append(f'<item id="i{i}" href="{path}" media-type="image/{ext}"/>')
        flags.append(f'<p><img src="{path}" width="160" height="96" alt="Signal {i}"/></p>')
    for i in range(2):
        items.append(f'<item id="s{i}" href="s{i}.xhtml" media-type="application/xhtml+xml"/>')
        book.writestr(f"s{i}.xhtml", f"""<html xmlns="http://www.w3.org/1999/xhtml"><head>
            <title>Signals {i}</title><style>p {{text-align:center;margin:6px;}}</style></head>
            <body><p>Signal flags {i}</p><p>Watch each flag change color.</p>
            {''.join(flags)}<p>End of signals {i}</p></body></html>""")
    book.writestr("book.opf", f"""<package version="3.0" xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">urn:qa:signals</dc:identifier>
        <dc:title>Signal flags</dc:title><dc:language>en</dc:language></metadata>
        <manifest>{''.join(items)}</manifest><spine><itemref idref="s0"/><itemref idref="s1"/></spine></package>""")
