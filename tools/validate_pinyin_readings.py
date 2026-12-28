#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Validate the shared pinyin_readings.txt table.

Format: one line per character:

    <char>\t<tone display readings>\t<tone-numbered readings>\t<normal readings>

Tone-numbered readings are lowercase ASCII pinyin with a trailing 1-5 digit
(5 for neutral tone), e.g. ma1, lv4, de5.

This table is a committed source input shared by the Python generator and the
C++ deploy-time data builder. It is no longer derived from pypinyin.
"""
import re
import sys

TONED_RE = re.compile(r"^[a-z]+[1-5]$")


def split_field(value):
    if not value:
        return []
    return [item for item in value.split(",") if item]


def validate(path):
    count = 0
    seen = set()
    with open(path, "r", encoding="utf-8") as f:
        for lineno, raw in enumerate(f, 1):
            line = raw.rstrip("\r\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) != 4:
                raise ValueError(f"{path}:{lineno}: expected 4 tab-separated columns")
            ch = parts[0]
            if len(ch) != 1:
                raise ValueError(f"{path}:{lineno}: expected a single character")
            if ch in seen:
                raise ValueError(f"{path}:{lineno}: duplicate character {ch!r}")
            seen.add(ch)
            tone = split_field(parts[1])
            numbered = split_field(parts[2])
            normal = split_field(parts[3])
            if not tone and not numbered and not normal:
                raise ValueError(f"{path}:{lineno}: empty readings for {ch!r}")
            for value in numbered:
                if not TONED_RE.match(value):
                    raise ValueError(
                        f"{path}:{lineno}: invalid tone-numbered reading {value!r}")
            count += 1
    if count == 0:
        raise ValueError(f"{path}: no readings found")
    return count


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "data/pinyin_readings.txt"
    try:
        count = validate(path)
    except (OSError, ValueError) as exc:
        print(exc, file=sys.stderr)
        return 1
    print(f"pinyin_readings.txt valid: {count} characters")
    return 0


if __name__ == "__main__":
    sys.exit(main())
