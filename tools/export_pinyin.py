#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Export pypinyin readings used by generate_data_v6.py to a text table.

Format: one line per character:

    <char>\t<tone display readings>\t<tone-numbered readings>\t<normal readings>

Tone-numbered readings are lowercase ASCII pinyin with a trailing 1-5 digit
(5 for neutral tone), e.g. ma1, lv4, de5.

Generated with pypinyin==0.55.0. The C++ deploy task reads this table so
data generation does not need Python at deploy time. The Python generator
keeps using pypinyin directly.
"""
import json
import os
import re
import sys

from pypinyin import pinyin, Style
import pypinyin

TONED_RE = re.compile(r"^[a-z]+[1-5]$")


def alpha(value):
    return value.isalpha()


def toned_readings(ch):
    res = pinyin(ch, style=Style.TONE3, heteronym=True, errors="ignore",
                 neutral_tone_with_five=True)
    out = []
    seen = set()
    for value in (res[0] if res else []):
        if not value:
            continue
        value = value.replace("ü", "v").replace("Ü", "V").lower()
        if TONED_RE.match(value) and value not in seen:
            seen.add(value)
            out.append(value)
    return out


def main():
    data_dir = os.path.dirname(pypinyin.__file__)
    dict_path = os.path.join(data_dir, "pinyin_dict.json")
    with open(dict_path, "r", encoding="utf-8") as f:
        entries = json.load(f)

    lines = []
    for key in sorted(entries, key=int):
        ch = chr(int(key))
        tone = pinyin(ch, style=Style.TONE, heteronym=True, errors="ignore")
        normal = pinyin(ch, style=Style.NORMAL, heteronym=True, errors="ignore")
        tone_list = [x for x in (tone[0] if tone else []) if x]
        normal_list = [x for x in (normal[0] if normal else []) if alpha(x)]
        toned_list = toned_readings(ch)
        if not tone_list and not normal_list and not toned_list:
            continue
        lines.append("%s\t%s\t%s\t%s" % (ch, ",".join(tone_list),
                                         ",".join(toned_list),
                                         ",".join(normal_list)))

    sys.stdout.write("# Derived from pypinyin 0.55.0 (MIT): "
                     "tone display, tone-numbered and toneless readings.\n")
    sys.stdout.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
