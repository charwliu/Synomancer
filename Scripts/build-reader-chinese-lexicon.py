#!/usr/bin/env python3
"""Pack the pinned Jieba dictionary into the reader's memory-mapped lexicon."""

import argparse
import hashlib
import math
from pathlib import Path
import struct


SOURCE_SHA256 = "b16011275c42955ccd81fc1adecc93a59dbb7926af69d93fc95d4943d40f6aad"


def is_han(character):
    value = ord(character)
    return value == 0x3007 or any(start <= value <= end for start, end in (
        (0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xF900, 0xFAFF),
        (0x20000, 0x2EE5F), (0x2F800, 0x2FA1F), (0x30000, 0x323AF),
    ))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dictionary", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    source = args.dictionary.read_bytes()
    if hashlib.sha256(source).hexdigest() != SOURCE_SHA256:
        parser.error("expected Jieba v0.42.1 extra_dict/dict.txt.big")

    frequencies = {}
    for row in source.decode("utf-8").splitlines():
        word, frequency, *_ = row.split()
        if all(map(is_han, word)) and int(frequency) > 0:
            frequencies[word] = int(frequency)
    total = math.log(sum(frequencies.values()))
    entries = sorted((word.encode(), round((total - math.log(frequency)) * 4096))
                     for word, frequency in frequencies.items())
    with args.output.open("wb") as output:
        output.write(struct.pack("<4sIII", b"RCW1", len(entries), max(map(len, frequencies)), round(total * 4096)))
        offset = 0
        for entry, cost in entries:
            output.write(struct.pack("<II", offset, cost))
            offset += len(entry)
        for entry, _ in entries:
            output.write(entry)


if __name__ == "__main__":
    main()
