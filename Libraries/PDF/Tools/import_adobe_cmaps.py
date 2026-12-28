"""Package lossless copies of the Adobe CMap resources distributed with poppler-data.

Run with the path to the local share/poppler/cMap directory. No network access.
"""

import sys
import zlib
from pathlib import Path

FAMILIES = {
    "GB1": ["UniGB-UCS2", "UniGB-UTF8", "UniGB-UTF16", "UniGB-UTF32", "GB-EUC", "GBK-EUC"],
    "CNS1": ["UniCNS-UCS2", "UniCNS-UTF8", "UniCNS-UTF16", "UniCNS-UTF32", "B5pc", "ETen-B5"],
    "Japan1": ["UniJIS-UCS2", "UniJIS-UTF8", "UniJIS-UTF16", "UniJIS-UTF32", "90ms-RKSJ"],
    "Korea1": ["UniKS-UCS2", "UniKS-UTF8", "UniKS-UTF16", "UniKS-UTF32", "KSC-EUC"],
}


def main(root):
    destination = Path(__file__).resolve().parents[1] / "Sources/PDFCore/CMaps"
    destination.mkdir(exist_ok=True)
    notices = {}
    for collection, families in FAMILIES.items():
        names = [f"{base}-{mode}" for base in families for mode in "HV"]
        for name in names + [f"Adobe-{collection}-UCS2"]:
            data = (root / f"Adobe-{collection}" / name).read_bytes()
            notice = "\n".join(line[13:].strip() for line in data.decode("ascii").splitlines()
                               if line.startswith("%%Copyright:"))
            if "Redistribution and use" not in notice:
                raise ValueError(name)
            notices.setdefault(notice, []).append(name)
            compressor = zlib.compressobj(level=9, wbits=-15)
            encoded = compressor.compress(data) + compressor.flush()
            assert zlib.decompress(encoded, -15) == data
            (destination / f"{name}.deflate").write_bytes(encoded)
    (destination / "LICENSE.txt").write_text("\n\n".join(
        ", ".join(names) + "\n" + notice for notice, names in notices.items()) + "\n")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
