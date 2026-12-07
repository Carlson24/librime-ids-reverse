#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Export single-character NFKD mappings for CJK compatibility ideographs.

The data generator uses unicodedata.normalize('NFKD', ch) to resolve
compatibility ideographs and radicals. C++ cannot call Python's Unicode
database, so this table contains every 1:1 mapping in the ranges used by the
generator. Format: <source code point>\t<target code point> in uppercase hex.
"""
import sys
import unicodedata

RANGES = (
    (0xF900, 0xFAFF),    # CJK Compatibility Ideographs
    (0x2F800, 0x2FA1F),  # CJK Compatibility Ideographs Supplement
    (0x2E80, 0x2EFF),    # CJK Radicals Supplement
    (0x2F00, 0x2FDF),    # Kangxi Radicals
    (0x31C0, 0x31EF),    # CJK Strokes
)


def main():
    sys.stdout.write("# Derived from Unicode NFKD data: source and target "
                     "code points.\n")
    for start, end in RANGES:
        for cp in range(start, end + 1):
            ch = chr(cp)
            norm = unicodedata.normalize("NFKD", ch)
            if len(norm) == 1 and norm != ch:
                sys.stdout.write("%X\t%X\n" % (cp, ord(norm)))


if __name__ == "__main__":
    main()
