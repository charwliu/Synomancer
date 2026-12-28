"""Package lossless copies of the Adobe CMap resources distributed with poppler-data.

Run with the path to the local share/poppler/cMap directory. No network access.
"""

import json
import sys
import zlib
from pathlib import Path

FAMILIES = {
    "GB1": (
        "GB GB-EUC GBK-EUC GBK2K GBKp-EUC GBT GBT-EUC GBTpc-EUC GBpc-EUC UniGB-UCS2 "
        "UniGB-UTF16 UniGB-UTF32 UniGB-UTF8"
    ).split(),
    "CNS1": (
        "B5 B5pc CNS-EUC CNS1 CNS2 ETHK-B5 ETen-B5 ETenms-B5 HKdla-B5 HKdlb-B5 "
        "HKgccs-B5 HKm314-B5 HKm471-B5 HKscs-B5 UniCNS-UCS2 UniCNS-UTF16 "
        "UniCNS-UTF32 UniCNS-UTF8"
    ).split(),
    "Japan1": (
        "78 78-EUC 78-RKSJ 78ms-RKSJ 90ms-RKSJ 90msp-RKSJ 90pv-RKSJ Add Add-RKSJ EUC "
        "Ext Ext-RKSJ NWP RKSJ UniJIS-UCS2 UniJIS-UCS2-HW UniJIS-UTF16 UniJIS-UTF32 "
        "UniJIS-UTF8 UniJIS2004-UTF16 UniJIS2004-UTF32 UniJIS2004-UTF8 "
        "UniJISX0213-UTF32 UniJISX02132004-UTF32"
    ).split(),
    "Korea1": (
        "KSC KSC-EUC KSC-Johab KSCms-UHC KSCms-UHC-HW KSCpc-EUC UniKS-UCS2 "
        "UniKS-UTF16 UniKS-UTF32 UniKS-UTF8"
    ).split(),
}


def main(root):
    destination = Path(__file__).resolve().parents[1] / "Sources/PDFCore/CMaps"
    destination.mkdir(exist_ok=True)
    notices = {}
    encodings = {}
    for collection, families in FAMILIES.items():
        names = [f"{base}-{mode}" for base in families for mode in "HV"]
        if collection == "Japan1":
            names += ["H", "V", "83pv-RKSJ-H", "Hankaku", "Hiragana", "Katakana", "Roman", "WP-Symbol"]
        encodings.update(dict.fromkeys(names, collection))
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
    (destination / "Encodings.json").write_text(json.dumps(encodings, indent=2, sort_keys=True) + "\n")
    (destination / "LICENSE.txt").write_text("\n\n".join(
        ", ".join(names) + "\n" + notice for notice, names in notices.items()) + "\n")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
