#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Export pypinyin readings used by generate_data_v4.py to a text table.

Format: one line per character:

    <char>\t<tone reading,comma,separated>\t<normal reading,comma,separated>

Generated with pypinyin==0.55.0. The C++ deploy task reads this table so
data generation does not need Python at deploy time. The Python generator
keeps using pypinyin directly.
"""
import json
import os
import sys

from pypinyin import pinyin, Style
import pypinyin


def alpha(value):
    return value.isalpha()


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
        if not tone_list and not normal_list:
            continue
        lines.append("%s\t%s\t%s" % (ch, ",".join(tone_list),
                                     ",".join(normal_list)))

    sys.stdout.write("# Derived from pypinyin 0.55.0 (MIT): "
                     "tone readings and toneless readings.\n")
    sys.stdout.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
