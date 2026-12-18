#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Generate src/ids_reverse_data_tables.h from generate_data_v6.py constants.

Usage (from plugins/ids-reverse):

    python3 tools/gen_cpp_tables.py \
      | clang-format --style=Chromium \
        --assume-filename=src/ids_reverse_data_tables.h \
      > src/ids_reverse_data_tables.h
"""
import ast
import contextlib
import io
import os
import re
import sys
import textwrap
import unicodedata

with contextlib.redirect_stdout(io.StringIO()):
    import generate_data_v6 as g

SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "generate_data_v6.py")


def cstr(s):
    return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'


def vstr(items):
    return '{' + ', '.join(cstr(x) for x in items) + '}'


def extract(name):
    with open(SRC, "r", encoding="utf-8") as f:
        src = f.read()
    m = re.search(r"^    %s = (\{.*?^\s*\})\s*$" % re.escape(name), src,
                  re.M | re.S)
    if not m:
        raise SystemExit("cannot find " + name)
    return ast.literal_eval(textwrap.dedent(m.group(1)))


order = extract("RADICAL_PREFERRED_ORDER")
custom_trees = extract("INTUITIVE_CUSTOM_TREES")

# Characters whose NFKD decomposition is needed by StripTone(): all tone
# readings and all stroke display strings.
tone_chars = set()
for info in g.STROKE_DATA.values():
    tone_chars.update(info["py_display"])
try:
    with open(os.path.join(g.DATA_DIR, "pinyin_readings.txt"), "r",
              encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 2:
                tone_chars.update(parts[1])
except FileNotFoundError:
    pass
tone_decomp = {}
for c in sorted(tone_chars):
    norm = unicodedata.normalize("NFKD", c)
    if norm != c:
        tone_decomp[ord(c)] = norm

out = []
out.append('// Generated from tools/generate_data_v6.py. Do not edit by hand.')
out.append('// Regenerate with: python3 tools/gen_cpp_tables.py | '
           'clang-format --style=Chromium > src/ids_reverse_data_tables.h')
out.append('#ifndef RIME_IDS_REVERSE_IDS_REVERSE_DATA_TABLES_H_')
out.append('#define RIME_IDS_REVERSE_IDS_REVERSE_DATA_TABLES_H_')
out.append('')
out.append('#include <array>')
out.append('#include <cstdint>')
out.append('#include <map>')
out.append('#include <string>')
out.append('#include <vector>')
out.append('')
out.append('namespace ids_reverse {')
out.append('namespace tables {')
out.append('')
out.append('struct StrokeInfo {')
out.append('  const char* name;')
out.append('  const char* py_display;')
out.append('  std::vector<std::string> pys;')
out.append('  uint32_t cp;')
out.append('};')
out.append('')

out.append('inline const std::vector<std::vector<std::string>>& '
           'EquivGroups() {')
out.append('  static const std::vector<std::vector<std::string>> kGroups = {')
for group in g.EQUIV_GROUPS:
    out.append('      ' + vstr(sorted(group)) + ',')
out.append('  };')
out.append('  return kGroups;')
out.append('}')
out.append('')

out.append('inline const std::map<int, std::string>& CurlyMap() {')
out.append('  static const std::map<int, std::string> kMap = {')
for k in sorted(g.CURLY_MAP):
    out.append('      {%d, %s},' % (k, cstr(g.CURLY_MAP[k])))
out.append('  };')
out.append('  return kMap;')
out.append('}')
out.append('')

out.append('inline const std::map<std::string, StrokeInfo>& StrokeData() {')
out.append('  static const std::map<std::string, StrokeInfo> kMap = {')
for ch in sorted(g.STROKE_DATA):
    v = g.STROKE_DATA[ch]
    out.append('      {%s, {%s, %s, %s, 0x%X}},' %
               (cstr(ch), cstr(v['name']), cstr(v['py_display']),
                vstr(v['pys']), v['cp']))
out.append('  };')
out.append('  return kMap;')
out.append('}')
out.append('')

out.append('inline const std::map<std::string, std::vector<std::string>>& '
           'RadicalPinyin() {')
out.append('  static const std::map<std::string, std::vector<std::string>> '
           'kMap = {')
for ch in sorted(g.RADICAL_PINYIN):
    out.append('      {%s, %s},' % (cstr(ch), vstr(g.RADICAL_PINYIN[ch])))
out.append('  };')
out.append('  return kMap;')
out.append('}')
out.append('')

out.append('inline const std::vector<std::string>& BasicRadicals() {')
out.append('  static const std::vector<std::string> kSet = ' +
           vstr(sorted(g.BASIC_RADICALS)) + ';')
out.append('  return kSet;')
out.append('}')
out.append('')

out.append('inline const std::vector<std::string>& StrokeChars() {')
out.append('  static const std::vector<std::string> kSet = ' +
           vstr(sorted(g.STROKE_CHARS)) + ';')
out.append('  return kSet;')
out.append('}')
out.append('')

out.append('inline const std::array<const char*, 17>& BlockNames() {')
out.append('  static const std::array<const char*, 17> kNames = ' +
           vstr(g.BLOCK_NAMES) + ';')
out.append('  return kNames;')
out.append('}')
out.append('')

out.append('inline const std::map<uint32_t, std::string>& ToneDecomp() {')
out.append('  static const std::map<uint32_t, std::string> kMap = {')
for cp in sorted(tone_decomp):
    out.append('      {0x%X, %s},' % (cp, cstr(tone_decomp[cp])))
out.append('  };')
out.append('  return kMap;')
out.append('}')
out.append('')

out.append('inline const std::map<std::string, std::vector<std::string>>& '
           'RadicalPreferredOrder() {')
out.append('  static const std::map<std::string, std::vector<std::string>> '
           'kMap = {')
for py in sorted(order):
    out.append('      {%s, %s},' % (cstr(py), vstr(order[py])))
out.append('  };')
out.append('  return kMap;')
out.append('}')
out.append('')

out.append('inline const std::map<std::string, '
           'std::vector<std::vector<std::string>>>& IntuitiveCustomTrees() {')
out.append('  static const std::map<std::string, '
           'std::vector<std::vector<std::string>>> kMap = {')
for ch in sorted(custom_trees):
    trees = custom_trees[ch]
    inner = '{{{}}}'.format(', '.join(vstr(t) for t in trees))
    out.append('      {%s, %s},' % (cstr(ch), inner))
out.append('  };')
out.append('  return kMap;')
out.append('}')
out.append('')

out.append('}  // namespace tables')
out.append('}  // namespace ids_reverse')
out.append('')
out.append('#endif  // RIME_IDS_REVERSE_IDS_REVERSE_DATA_TABLES_H_')

sys.stdout.write('\n'.join(out) + '\n')
