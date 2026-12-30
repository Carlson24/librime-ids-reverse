//
// ids_reverse_data_builder.cc — 部署期 IDS5 v6 数据生成器。
//
// 这是 tools/generate_data_v6.py 的 C++ 移植。目标是与 Python 版本逐字节
// 一致；tests/compare_data_builder.sh 负责对拍。
//
#include "ids_reverse_data_builder.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <string_view>
#include <tuple>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include <rime/common.h>

#include "ids_reverse_data_tables.h"
#include "ids_reverse_search.h"
#include "ids_text.h"

namespace ids_reverse {

namespace {

using Weight = int64_t;
using Counts = std::unordered_map<std::string, int>;

constexpr uint32_t kMaxCp = 0x33500;
constexpr uint32_t kIds5Version = 6;
constexpr size_t kPostingHead = 1024;
constexpr int kAtomMaxDepth = 8;

struct PinyinEntry {
  std::vector<std::string> tone;
  std::vector<std::string> numbered;
  std::vector<std::string> normal;
};

struct MetaRec {
  uint32_t cp = 0;
  uint32_t weight = 0;
  uint8_t block = 0;
  uint32_t depth = 0;
  std::string py;
  std::string ids;
  std::string keys;
};

struct KeyTmp {
  uint8_t mult = 1;
  uint32_t head_off = 0;
  uint32_t head_cnt = 0;
  uint32_t full_off = 0;
  uint32_t full_cnt = 0;
  uint8_t kind = 0;
};

bool StartsWith(const std::string& s, const char* prefix) {
  return s.rfind(prefix, 0) == 0;
}

std::string Trim(const std::string& s) {
  size_t b = 0;
  size_t e = s.size();
  while (b < e && static_cast<unsigned char>(s[b]) <= 0x20)
    ++b;
  while (e > b && static_cast<unsigned char>(s[e - 1]) <= 0x20)
    --e;
  return s.substr(b, e - b);
}

std::vector<std::string> Split(const std::string& s, char sep) {
  std::vector<std::string> out;
  size_t start = 0;
  while (true) {
    size_t pos = s.find(sep, start);
    if (pos == std::string::npos) {
      out.push_back(s.substr(start));
      break;
    }
    out.push_back(s.substr(start, pos - start));
    start = pos + 1;
  }
  return out;
}

std::vector<std::string> SplitWhitespace(const std::string& s) {
  std::vector<std::string> out;
  size_t i = 0;
  while (i < s.size()) {
    while (i < s.size() && static_cast<unsigned char>(s[i]) <= 0x20)
      ++i;
    size_t start = i;
    while (i < s.size() && static_cast<unsigned char>(s[i]) > 0x20)
      ++i;
    if (i > start)
      out.push_back(s.substr(start, i - start));
  }
  return out;
}

std::string Join(const std::vector<std::string>& parts, const char* sep) {
  std::string out;
  for (size_t i = 0; i < parts.size(); ++i) {
    if (i)
      out += sep;
    out += parts[i];
  }
  return out;
}

std::string Join(const std::set<std::string>& parts, const char* sep) {
  size_t total = 1;
  for (const auto& p : parts)
    total += p.size() + 1;
  std::string out;
  out.reserve(total);
  bool first = true;
  for (const auto& p : parts) {
    if (!first)
      out += sep;
    first = false;
    out += p;
  }
  return out;
}

uint32_t FirstCp(const std::string& s) {
  size_t i = 0;
  return DecodeNext(s, &i);
}

bool IsSingleChar(const std::string& s) {
  return Utf8Length(s) == 1;
}

bool IsTonedPinyin(const std::string& s) {
  if (s.size() < 2)
    return false;
  for (size_t i = 0; i + 1 < s.size(); ++i) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    if (c < 'a' || c > 'z')
      return false;
  }
  unsigned char last = static_cast<unsigned char>(s.back());
  return last >= '1' && last <= '5';
}

bool IsIdsOperator(uint32_t cp) {
  // 与 generate_data_v6.py 的 idc 集合一致。
  if (cp >= 0x2FF0 && cp <= 0x2FFF)
    return true;
  return cp == 0x303E || cp == 0x31EF || cp == 0xFF1F;
}

bool IsValidComp(const std::string& comp) {
  size_t i = 0;
  uint32_t cp = DecodeNext(comp, &i);
  return cp > 127 && i == comp.size() && comp != "{" && comp != "}";
}

const std::unordered_set<std::string>& StrokeSet() {
  static const std::unordered_set<std::string> kSet = [] {
    std::unordered_set<std::string> set;
    for (const auto& s : tables::StrokeChars())
      set.insert(s);
    return set;
  }();
  return kSet;
}

const std::unordered_set<std::string>& BasicRadicalSet() {
  static const std::unordered_set<std::string> kSet = [] {
    std::unordered_set<std::string> set;
    for (const auto& s : tables::BasicRadicals())
      set.insert(s);
    return set;
  }();
  return kSet;
}

bool IsStrokeChar(const std::string& c) {
  if (c.empty())
    return false;
  if (StrokeSet().count(c))
    return true;
  size_t i = 0;
  uint32_t cp = DecodeNext(c, &i);
  return i == c.size() && cp >= 0x31C0 && cp <= 0x31EF;
}

bool IsBasicRadical(const std::string& c) {
  return BasicRadicalSet().count(c) != 0;
}

uint8_t BlockId(uint32_t cp) {
  // 顺序与 tables::BlockNames() 一致。
  if (cp >= 0x4E00 && cp <= 0x9FFF)
    return 0;
  if (cp >= 0x3400 && cp <= 0x4DBF)
    return 1;
  if (cp >= 0x20000 && cp <= 0x2A6DF)
    return 2;
  if (cp >= 0x2A700 && cp <= 0x2B739)
    return 3;
  if (cp >= 0x2B740 && cp <= 0x2B81D)
    return 4;
  if (cp >= 0x2B820 && cp <= 0x2CEAD)
    return 5;
  if (cp >= 0x2CEB0 && cp <= 0x2EBE0)
    return 6;
  if (cp >= 0x30000 && cp <= 0x3134A)
    return 7;
  if (cp >= 0x31350 && cp <= 0x323AF)
    return 8;
  if (cp >= 0x2EBF0 && cp <= 0x2EE5D)
    return 9;
  if (cp >= 0x323B0 && cp <= 0x3347F)
    return 10;
  if (cp >= 0xF900 && cp <= 0xFAFF)
    return 11;
  if (cp >= 0x2F800 && cp <= 0x2FA1F)
    return 12;
  if (cp >= 0x2E80 && cp <= 0x2EFF)
    return 13;
  if (cp >= 0x2F00 && cp <= 0x2FDF)
    return 14;
  if (cp >= 0x31C0 && cp <= 0x31EF)
    return 15;
  return 16;
}

Weight CalculateWeight(const std::string& ch,
                       const std::unordered_map<std::string, Weight>& weights) {
  auto it = weights.find(ch);
  if (ch == "𰻝") {
    auto base = weights.find("𰻞");
    if (base != weights.end())
      return base->second - 1;
  }
  if (it != weights.end())
    return it->second;
  uint32_t cp = FirstCp(ch);
  if (cp >= 0x4E00 && cp <= 0x9FFF)
    return 1000000 - static_cast<int64_t>(cp - 0x4E00);
  if (cp >= 0xF900 && cp <= 0xFAFF)
    return 200000 - static_cast<int64_t>(cp - 0xF900);
  if (cp >= 0x3400 && cp <= 0x4DBF)
    return 500000 - static_cast<int64_t>(cp - 0x3400);
  if (cp >= 0x2F00 && cp <= 0x2FDF)
    return 400000 - static_cast<int64_t>(cp - 0x2F00);
  if (cp >= 0x2E80 && cp <= 0x2EFF)
    return 300000 - static_cast<int64_t>(cp - 0x2E80);
  if (cp >= 0x31C0 && cp <= 0x31EF)
    return 350000 - static_cast<int64_t>(cp - 0x31C0);
  if (cp >= 0x2F800 && cp <= 0x2FA1F)
    return 150000 - static_cast<int64_t>(cp - 0x2F800);
  return std::max<int64_t>(1, 100000 - (static_cast<int64_t>(cp) - 0x20000));
}

std::string RemoveAsciiParenGroups(const std::string& in) {
  std::string out;
  for (size_t i = 0; i < in.size();) {
    if (in[i] == '(') {
      size_t close = in.find(')', i + 1);
      if (close == std::string::npos) {
        out.push_back(in[i++]);
      } else {
        i = close + 1;
      }
      continue;
    }
    out.push_back(in[i++]);
  }
  return out;
}

std::string ReplaceCurly(
    const std::string& in,
    const std::function<std::string(const std::string&)>& mapper) {
  std::string out;
  for (size_t i = 0; i < in.size();) {
    if (in[i] == '{') {
      size_t close = in.find('}', i + 1);
      if (close != std::string::npos) {
        std::string inner = in.substr(i + 1, close - i - 1);
        if (!inner.empty() && inner.find('{') == std::string::npos &&
            inner.find('}') == std::string::npos) {
          out += mapper(inner);
          i = close + 1;
          continue;
        }
      }
    }
    out.push_back(in[i++]);
  }
  return out;
}

std::string ReplaceCurlyInner(const std::string& in) {
  return ReplaceCurly(in, [](const std::string& inner) { return inner; });
}

std::string StripTrailingParenTag(const std::string& in) {
  size_t open = in.rfind('(');
  if (open == std::string::npos || in.empty() || in.back() != ')')
    return in;
  if (open + 1 >= in.size() - 1)
    return in;
  for (size_t i = open + 1; i + 1 < in.size(); ++i) {
    char c = in[i];
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || c == '.' || c == ',' || c == '_' ||
          c == '-'))
      return in;
  }
  return in.substr(0, open);
}

std::string StripSliceBrackets(const std::string& in) {
  std::string out;
  out.reserve(in.size());
  for (size_t i = 0; i < in.size();) {
    if (in[i] == '[') {
      size_t close = in.find(']', i + 1);
      if (close != std::string::npos && close > i + 1) {
        bool valid = true;
        for (size_t k = i + 1; k < close; ++k) {
          char c = in[k];
          if (!((c >= '0' && c <= '9') || c == ':' || c == '-')) {
            valid = false;
            break;
          }
        }
        if (valid) {
          i = close + 1;
          continue;
        }
      }
    }
    out.push_back(in[i++]);
  }
  return out;
}

std::string ReplaceHashParen(const std::string& in) {
  std::string out;
  for (size_t i = 0; i < in.size();) {
    if (in[i] == '#') {
      if (i + 1 < in.size() && in[i + 1] == '(') {
        size_t close = in.find(')', i + 2);
        if (close != std::string::npos) {
          std::string inner = in.substr(i + 2, close - i - 2);
          if (!inner.empty() && inner.find('(') == std::string::npos &&
              inner.find(')') == std::string::npos) {
            for (char ch : inner) {
              if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
                    (ch >= '0' && ch <= '9') || ch == '.' || ch == ',' ||
                    ch == '_' || ch == '-')) {
                out.push_back(ch);
              }
            }
            i = close + 1;
            continue;
          }
        }
      }
      ++i;  // Python 随后 replace('#', '') 会删除它
      continue;
    }
    out.push_back(in[i++]);
  }
  return out;
}

std::string BabelStoneCurly(const std::string& inner) {
  bool digits = !inner.empty();
  for (char c : inner) {
    if (c < '0' || c > '9') {
      digits = false;
      break;
    }
  }
  if (digits) {
    int num = 0;
    try {
      num = std::stoi(inner);
    } catch (...) {
      return std::string();
    }
    if (num == 88)
      return "亼";
    auto it = tables::CurlyMap().find(num);
    return it == tables::CurlyMap().end() ? std::string() : it->second;
  }
  if (Utf8Length(inner) == 1 && FirstCp(inner) > 127)
    return inner;
  return std::string();
}

std::string CpLower(uint32_t cp) {
  if (cp >= 'A' && cp <= 'Z')
    return std::string(1, static_cast<char>(cp + 32));
  return CpToUtf8(cp);
}

std::string NumberedTone(const std::string& s) {
  std::string replaced;
  size_t i = 0;
  while (i < s.size()) {
    size_t old = i;
    uint32_t cp = DecodeNext(s, &i);
    if (cp == 0x00FC || cp == 0x00DC)  // ü / Ü
      replaced.push_back('v');
    else
      replaced += CpToUtf8(cp);
    if (i == old)
      break;
  }

  std::string letters;
  char tone = 0;
  bool bad = false;
  i = 0;
  while (i < replaced.size() && !bad) {
    size_t old = i;
    uint32_t cp = DecodeNext(replaced, &i);
    std::string seq;
    auto it = tables::ToneDecomp().find(cp);
    if (it != tables::ToneDecomp().end())
      seq = it->second;
    else
      seq = CpToUtf8(cp);
    size_t j = 0;
    while (j < seq.size()) {
      size_t old2 = j;
      uint32_t c = DecodeNext(seq, &j);
      if (c >= 0x0300 && c <= 0x036F) {
        char digit = 0;
        if (c == 0x0304)
          digit = '1';
        else if (c == 0x0301)
          digit = '2';
        else if (c == 0x030C)
          digit = '3';
        else if (c == 0x0300)
          digit = '4';
        else {
          bad = true;
          break;
        }
        if (tone != 0) {
          bad = true;
          break;
        }
        tone = digit;
      } else {
        if (c >= 'A' && c <= 'Z')
          c += 32;
        if (c < 'a' || c > 'z') {
          bad = true;
          break;
        }
        letters.push_back(static_cast<char>(c));
      }
      if (j == old2)
        break;
    }
    if (i == old)
      break;
  }
  if (bad || letters.empty())
    return std::string();
  if (tone == 0)
    tone = '5';
  std::string out = letters;
  out.push_back(tone);
  return IsTonedPinyin(out) ? out : std::string();
}

class Builder {
 public:
  Builder(const IdsDataBuildOptions& options,
          const std::map<std::string, PinyinEntry>& pinyin,
          const std::map<uint32_t, uint32_t>& nfkd)
      : options_(options), pinyin_(pinyin), nfkd_(nfkd) {}

  IdsDataBuildResult Run();

 private:
  bool LoadEquivalent();
  bool ParseBabelstone();
  bool ParseZitools(const fs::path& path, bool primary);
  void InjectIntuitiveTrees();
  void InjectSupplementary();
  void BuildCounts();
  void BuildInverted();
  void BuildPinyinToComps();
  void BuildMeta();
  void BuildDenseSpace();
  void BuildPinyinToChars();
  void BuildLeavesAndAtoms();
  void BuildTokens();
  bool WriteBinary();

  const Counts& GetCounts(const std::string& ch,
                          std::set<std::string>* visiting,
                          std::unordered_map<std::string, Counts>* memo);
  std::vector<std::vector<std::string>> ExpandDirect(
      const std::vector<std::string>& subs) const;
  const std::string& MetaCanon(const std::string& c) const;
  std::string MetaKey(const std::vector<std::string>& comps) const;
  std::set<std::string> CharReadings(const std::string& ch, uint32_t cp) const;
  std::string ResolveUnified(uint32_t cp) const;
  const std::vector<std::string>& TopLeavesCanon(const std::string& c);
  std::vector<std::string> AtomDecompTop(uint32_t cp);
  std::vector<std::string> AtomDecompLeaves(
      const std::vector<std::string>& raw_leaves);

  const IdsDataBuildOptions& options_;
  const std::map<std::string, PinyinEntry>& pinyin_;
  const std::map<uint32_t, uint32_t>& nfkd_;

  std::unordered_map<uint32_t, uint32_t> eq_unified_;
  std::unordered_map<std::string, std::string> char_primary_ids_;
  std::unordered_map<std::string, std::vector<std::string>> char_tree_;
  std::unordered_map<std::string, std::vector<std::vector<std::string>>>
      char_all_trees_;

  std::map<std::string, Counts> all_char_counts_;
  std::unordered_map<std::string, Counts> expanded_counts_;

  std::unordered_map<std::string, Weight> weights_;
  std::unordered_map<std::string,
                     std::vector<std::pair<std::string_view, Weight>>>
      inverted_;
  std::map<std::string, std::string> sorted_inverted_;
  std::map<std::string, std::set<std::string>> pinyin_to_comps_;
  std::vector<MetaRec> meta_records_;
  std::unordered_map<uint32_t, size_t> meta_by_cp_;
  std::unordered_map<std::string, std::string> meta_canon_;

  std::vector<uint32_t> chars_;
  std::unordered_map<uint32_t, uint32_t> id_of_cp_;
  std::unordered_map<uint32_t, Weight> freq_by_cp_;
  std::map<std::string, std::vector<uint32_t>> pinyin_to_chars_;

  std::unordered_map<uint32_t, std::vector<std::string>> leaves_orig_;
  std::unordered_map<uint32_t, std::vector<std::string>> leaves_canon_;
  std::unordered_map<uint32_t, std::vector<std::string>> atoms_by_cp_;
  struct AltTreeRaw {
    std::vector<std::string> leaves;
    std::vector<std::string> atoms;
  };
  std::unordered_map<uint32_t, std::vector<AltTreeRaw>> alt_trees_by_cp_;

  std::vector<std::string> tokens_;
  std::unordered_map<std::string, uint16_t> tok_id_;

  std::vector<uint8_t> post_;
  std::vector<uint8_t> leaves_;
  std::vector<uint8_t> atoms_;
  std::vector<uint8_t> cold_;
  std::vector<uint8_t> cold_idx_;
  std::vector<uint8_t> chars_blob_;
  std::vector<uint32_t> var_mask_;
  std::vector<uint32_t> var_offsets_;
  std::vector<uint8_t> var_blob_;
  std::vector<uint8_t> cp2id_;
  std::vector<uint8_t> id2cp_;
  std::vector<uint8_t> tokens_blob_;
  std::vector<uint8_t> tok_canon_;
  std::vector<uint8_t> atomic_set_;
  std::vector<uint8_t> leaf_struct_;
  std::vector<uint8_t> leaf_idx_;
  std::vector<uint8_t> alt_off_blob_;
  std::vector<uint8_t> alt_blob_;
  std::vector<uint8_t> py_blob_;
  std::vector<uint8_t> py_char_blob_;
  std::vector<uint8_t> py_post_rec_blob_;
  std::vector<uint8_t> py_post_data_blob_;
  std::vector<uint8_t> key_rec_;
  std::vector<uint32_t> key_lookup_;
  std::vector<uint8_t> var_off_blob_;
};

void AppendU16(std::vector<uint8_t>* out, uint16_t v) {
  out->push_back(static_cast<uint8_t>(v & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
}

void AppendU32(std::vector<uint8_t>* out, uint32_t v) {
  out->push_back(static_cast<uint8_t>(v & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 16) & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 24) & 0xFF));
}

void AppendU64(std::vector<uint8_t>* out, uint64_t v) {
  for (int i = 0; i < 8; ++i)
    out->push_back(static_cast<uint8_t>((v >> (8 * i)) & 0xFF));
}

void AppendBytes(std::vector<uint8_t>* out, const std::string& s) {
  out->insert(out->end(), s.begin(), s.end());
}

bool ReadLines(const fs::path& path, std::vector<std::string>* lines) {
  std::ifstream in(path, std::ios::binary);
  if (!in)
    return false;
  std::string line;
  while (std::getline(in, line)) {
    if (!line.empty() && line.back() == '\r')
      line.pop_back();
    lines->push_back(line);
  }
  return true;
}

bool LoadPinyinTable(const fs::path& path,
                     std::map<std::string, PinyinEntry>* out) {
  std::vector<std::string> lines;
  if (!ReadLines(path, &lines))
    return false;
  for (const auto& line : lines) {
    if (line.empty() || line[0] == '#')
      continue;
    auto parts = Split(line, '\t');
    if (parts.size() < 4 || !IsSingleChar(parts[0]))
      continue;
    PinyinEntry e;
    if (!parts[1].empty())
      e.tone = Split(parts[1], ',');
    if (!parts[2].empty())
      e.numbered = Split(parts[2], ',');
    if (!parts[3].empty())
      e.normal = Split(parts[3], ',');
    (*out)[parts[0]] = std::move(e);
  }
  return !out->empty();
}

bool LoadNfkd(const fs::path& path, std::map<uint32_t, uint32_t>* out) {
  std::vector<std::string> lines;
  if (!ReadLines(path, &lines))
    return false;
  for (const auto& line : lines) {
    if (line.empty() || line[0] == '#')
      continue;
    auto parts = Split(line, '\t');
    if (parts.size() < 2)
      continue;
    try {
      uint32_t src = static_cast<uint32_t>(std::stoul(parts[0], nullptr, 16));
      uint32_t dst = static_cast<uint32_t>(std::stoul(parts[1], nullptr, 16));
      (*out)[src] = dst;
    } catch (...) {
    }
  }
  return !out->empty();
}

const std::string& Builder::MetaCanon(const std::string& c) const {
  auto it = meta_canon_.find(c);
  return it == meta_canon_.end() ? c : it->second;
}

std::string Builder::MetaKey(const std::vector<std::string>& comps) const {
  std::string out;
  size_t total = comps.size();
  for (const auto& c : comps)
    total += MetaCanon(c).size();
  out.reserve(total);
  for (size_t i = 0; i < comps.size(); ++i) {
    if (i)
      out += ',';
    out += MetaCanon(comps[i]);
  }
  return out;
}

std::vector<std::vector<std::string>> Builder::ExpandDirect(
    const std::vector<std::string>& subs) const {
  std::vector<std::vector<std::string>> results;
  if (subs.empty())
    return results;
  results.push_back(subs);
  std::deque<std::vector<std::string>> queue;
  queue.push_back(subs);
  while (!queue.empty() && results.size() < 16) {
    std::vector<std::string> curr = queue.front();
    queue.pop_front();
    for (size_t i = 0; i < curr.size(); ++i) {
      const std::string& c = curr[i];
      if (IsBasicRadical(c))
        continue;
      auto it = char_tree_.find(c);
      if (it == char_tree_.end())
        continue;
      const auto& children = it->second;
      if (children.empty() || (children.size() == 1 && children[0] == c))
        continue;
      std::vector<std::string> next;
      next.reserve(curr.size() + children.size() - 1);
      next.insert(next.end(), curr.begin(), curr.begin() + i);
      next.insert(next.end(), children.begin(), children.end());
      next.insert(next.end(), curr.begin() + i + 1, curr.end());
      if (next.size() >= 2 && subs.size() > 2) {
        bool all_stroke = true;
        for (const auto& x : next) {
          if (!IsStrokeChar(x)) {
            all_stroke = false;
            break;
          }
        }
        if (all_stroke)
          continue;
      }
      if (std::find(results.begin(), results.end(), next) == results.end()) {
        results.push_back(next);
        queue.push_back(next);
        if (results.size() >= 16)
          break;
      }
    }
  }
  return results;
}

std::string Builder::ResolveUnified(uint32_t cp) const {
  auto nfkd = nfkd_.find(cp);
  if (nfkd != nfkd_.end() && nfkd->second != cp)
    return CpToUtf8(nfkd->second);
  auto eq = eq_unified_.find(cp);
  if (eq != eq_unified_.end())
    return CpToUtf8(eq->second);
  if (cp == 0x2E80)
    return "冫";
  return std::string();
}

const std::vector<std::string>& Builder::TopLeavesCanon(const std::string& c) {
  static const std::vector<std::string> kEmpty;
  uint32_t cp = FirstCp(c);
  auto id = id_of_cp_.find(cp);
  if (id == id_of_cp_.end())
    return kEmpty;
  auto it = leaves_canon_.find(cp);
  if (it == leaves_canon_.end() || it->second.empty())
    return kEmpty;
  return it->second;
}

std::vector<std::string> Builder::AtomDecompTop(uint32_t cp) {
  std::map<std::string, std::vector<std::string>> cache;
  std::set<std::string> visiting;
  const auto& atomic = AtomicComponents();
  std::function<std::vector<std::string>(const std::string&, int)> rec =
      [&](const std::string& c, int depth) -> std::vector<std::string> {
    auto hit = cache.find(c);
    if (hit != cache.end())
      return hit->second;
    if (depth > kAtomMaxDepth || visiting.count(c) || atomic.count(c)) {
      return {c};
    }
    const auto& lv = TopLeavesCanon(c);
    if (lv.size() <= 1) {
      std::vector<std::string> r = {c};
      cache[c] = r;
      return r;
    }
    visiting.insert(c);
    std::vector<std::string> out;
    for (const auto& leaf : lv) {
      if (leaf == c || visiting.count(leaf)) {
        out.push_back(leaf);
      } else {
        auto sub = rec(leaf, depth + 1);
        out.insert(out.end(), sub.begin(), sub.end());
      }
    }
    visiting.erase(c);
    cache[c] = out;
    return out;
  };
  return rec(Canon(CpToUtf8(cp)), 0);
}

std::vector<std::string> Builder::AtomDecompLeaves(
    const std::vector<std::string>& raw_leaves) {
  std::map<std::string, std::vector<std::string>> cache;
  std::set<std::string> visiting;
  const auto& atomic = AtomicComponents();
  std::function<std::vector<std::string>(const std::string&, int)> rec =
      [&](const std::string& c, int depth) -> std::vector<std::string> {
    auto hit = cache.find(c);
    if (hit != cache.end())
      return hit->second;
    if (depth > kAtomMaxDepth || visiting.count(c) || atomic.count(c)) {
      return {c};
    }
    const auto& lv = TopLeavesCanon(c);
    if (lv.size() <= 1) {
      std::vector<std::string> r = {c};
      cache[c] = r;
      return r;
    }
    visiting.insert(c);
    std::vector<std::string> out;
    for (const auto& leaf : lv) {
      if (leaf == c || visiting.count(leaf)) {
        out.push_back(leaf);
      } else {
        auto sub = rec(leaf, depth + 1);
        out.insert(out.end(), sub.begin(), sub.end());
      }
    }
    visiting.erase(c);
    cache[c] = out;
    return out;
  };
  std::vector<std::string> out;
  for (const auto& leaf : raw_leaves) {
    auto sub = rec(Canon(leaf), 0);
    out.insert(out.end(), sub.begin(), sub.end());
  }
  return out;
}

std::set<std::string> Builder::CharReadings(const std::string& ch,
                                            uint32_t cp) const {
  std::set<std::string> readings;
  auto it = pinyin_.find(ch);
  if (it != pinyin_.end()) {
    for (const auto& py : it->second.numbered) {
      if (IsTonedPinyin(py))
        readings.insert(py);
    }
  }
  if (readings.empty()) {
    auto rec = meta_by_cp_.find(cp);
    if (rec != meta_by_cp_.end()) {
      const auto& py_display = meta_records_[rec->second].py;
      for (const auto& token : Split(py_display, ' ')) {
        if (token.empty())
          continue;
        std::string py = NumberedTone(token);
        if (IsTonedPinyin(py))
          readings.insert(py);
      }
    }
  }
  if (readings.empty()) {
    std::string canon = ResolveUnified(cp);
    if (!canon.empty() && canon != ch) {
      auto cit = pinyin_.find(canon);
      if (cit != pinyin_.end()) {
        for (const auto& py : cit->second.numbered) {
          if (IsTonedPinyin(py))
            readings.insert(py);
        }
      }
    }
  }
  return readings;
}

bool Builder::LoadEquivalent() {
  std::vector<std::string> lines;
  if (!ReadLines(options_.sources.equivalent_unified, &lines))
    return true;  // 可选
  for (const auto& raw : lines) {
    std::string line = Trim(raw);
    if (line.empty() || line[0] == '#')
      continue;
    auto parts = Split(line, ';');
    if (parts.size() < 2)
      continue;
    std::string src = Trim(parts[0]);
    auto targets = SplitWhitespace(Trim(parts[1]));
    if (targets.empty())
      continue;
    uint32_t target = 0;
    try {
      target = static_cast<uint32_t>(std::stoul(targets[0], nullptr, 16));
    } catch (...) {
      continue;
    }
    size_t dots = src.find("..");
    if (dots != std::string::npos) {
      try {
        uint32_t start =
            static_cast<uint32_t>(std::stoul(src.substr(0, dots), nullptr, 16));
        uint32_t end = static_cast<uint32_t>(
            std::stoul(src.substr(dots + 2), nullptr, 16));
        for (uint32_t cp = start; cp <= end; ++cp)
          eq_unified_[cp] = target;
      } catch (...) {
      }
    } else {
      try {
        uint32_t cp = static_cast<uint32_t>(std::stoul(src, nullptr, 16));
        eq_unified_[cp] = target;
      } catch (...) {
      }
    }
  }
  return true;
}

bool Builder::ParseBabelstone() {
  std::vector<std::string> lines;
  if (!ReadLines(options_.sources.babelstone, &lines))
    return false;
  for (const auto& raw : lines) {
    std::string line = Trim(raw);
    if (line.empty() || line[0] == '#')
      continue;
    auto parts = Split(line, '\t');
    if (parts.size() < 3 || !StartsWith(parts[0], "U+"))
      continue;
    const std::string& ch = parts[1];
    std::string selected = parts[2];
    for (size_t i = 2; i < parts.size(); ++i) {
      const std::string& p = parts[i];
      if (p.find("(G") != std::string::npos ||
          (p.find('^') != std::string::npos && !StartsWith(selected, "^"))) {
        selected = p;
        break;
      }
    }
    auto clean_babelstone = [](const std::string& raw_seq) {
      std::string s = RemoveAsciiParenGroups(raw_seq);
      std::string replaced;
      replaced.reserve(s.size());
      for (char c : s) {
        if (c != '^' && c != '$')
          replaced.push_back(c);
      }
      return Trim(ReplaceCurly(replaced, BabelStoneCurly));
    };
    auto extract_subs = [&](const std::string& seq) {
      std::vector<std::string> out;
      for (const auto& tok : Utf8Chars(seq)) {
        uint32_t cp = FirstCp(tok);
        if (IsIdsOperator(cp) || tok == ch || !IsValidComp(tok))
          continue;
        out.push_back(tok);
      }
      return out;
    };
    std::string clean = clean_babelstone(selected);
    if (char_primary_ids_.find(ch) == char_primary_ids_.end())
      char_primary_ids_[ch] = clean;

    auto& all_trees = char_all_trees_[ch];
    std::set<std::vector<std::string>> seen_sigs(all_trees.begin(),
                                                 all_trees.end());
    std::vector<std::string> subs = extract_subs(clean);
    if (!subs.empty()) {
      if (char_tree_.find(ch) == char_tree_.end())
        char_tree_[ch] = subs;
      if (seen_sigs.insert(subs).second)
        all_trees.push_back(subs);
    }
    auto tree_it = char_tree_.find(ch);
    const size_t prim_len =
        tree_it == char_tree_.end() ? 0 : tree_it->second.size();
    for (size_t i = 2; i < parts.size(); ++i) {
      const std::string& alt_raw = parts[i];
      if (alt_raw == selected || alt_raw.find("？") != std::string::npos ||
          alt_raw.find("㇯") != std::string::npos) {
        continue;
      }
      std::vector<std::string> alt_subs =
          extract_subs(clean_babelstone(alt_raw));
      if (alt_subs.empty() || (alt_subs.size() == 1 && prim_len >= 2))
        continue;
      if (seen_sigs.insert(alt_subs).second)
        all_trees.push_back(std::move(alt_subs));
    }
  }
  return true;
}

bool Builder::ParseZitools(const fs::path& path, bool primary) {
  std::vector<std::string> lines;
  if (!ReadLines(path, &lines))
    return true;  // 可选
  for (const auto& raw : lines) {
    std::string line = Trim(raw);
    if (line.empty() || line[0] == '#')
      continue;
    auto parts = Split(line, '\t');
    if (parts.size() < 2 || !IsSingleChar(parts[0]) ||
        StartsWith(parts[0], "U+"))
      continue;
    const std::string& ch = parts[0];
    std::vector<std::pair<size_t, std::string>> all_raw;
    for (size_t col = 1; col < parts.size(); ++col) {
      for (const auto& item : Split(parts[col], ';')) {
        std::string v = Trim(item);
        if (!v.empty())
          all_raw.emplace_back(col - 1, v);
      }
    }
    if (all_raw.empty())
      continue;

    std::string selected = all_raw[0].second;
    for (const auto& item : all_raw) {
      if (item.first == 0 && (item.second.find("(.)") != std::string::npos ||
                              item.second.find("(G)") != std::string::npos ||
                              item.second.find("(.,") != std::string::npos)) {
        selected = item.second;
        break;
      }
    }
    std::string clean = Trim(StripTrailingParenTag(selected));
    clean = StripSliceBrackets(ReplaceHashParen(clean));
    clean = Trim(ReplaceCurlyInner(clean));
    if (clean.empty())
      clean = ch;

    bool valid_ids = !clean.empty() && IsIdsOperator(FirstCp(clean));
    auto prior = char_primary_ids_.find(ch);
    bool prior_valid = prior != char_primary_ids_.end() &&
                       !prior->second.empty() &&
                       IsIdsOperator(FirstCp(prior->second));
    if (valid_ids) {
      if (primary || !prior_valid)
        char_primary_ids_[ch] = clean;
    } else if (!prior_valid) {
      char_primary_ids_[ch] = ch;
    }

    std::vector<std::string> primary_tokens;
    for (const auto& tok : Utf8Chars(clean)) {
      uint32_t cp = FirstCp(tok);
      if (IsIdsOperator(cp) || tok == ch || HasWhitespace(tok) ||
          !IsValidComp(tok))
        continue;
      primary_tokens.push_back(tok);
    }
    if (!primary_tokens.empty()) {
      if (primary || char_tree_.find(ch) == char_tree_.end())
        char_tree_[ch] = primary_tokens;
    }
    auto& all = char_all_trees_[ch];
    auto seen = [&](const std::vector<std::string>& v) {
      return std::find(all.begin(), all.end(), v) != all.end();
    };
    if (!primary_tokens.empty() && !seen(primary_tokens)) {
      if (primary)
        all.insert(all.begin(), primary_tokens);
      else
        all.push_back(primary_tokens);
    }
    for (const auto& item : all_raw) {
      std::string c_clean = Trim(StripTrailingParenTag(item.second));
      c_clean = StripSliceBrackets(ReplaceHashParen(c_clean));
      c_clean = Trim(ReplaceCurlyInner(c_clean));
      if (c_clean.empty() || c_clean == ch)
        continue;
      std::vector<std::string> tokens;
      for (const auto& tok : Utf8Chars(c_clean)) {
        uint32_t cp = FirstCp(tok);
        if (IsIdsOperator(cp) || tok == ch || HasWhitespace(tok) ||
            !IsValidComp(tok))
          continue;
        tokens.push_back(tok);
      }
      if (!tokens.empty() && !seen(tokens))
        all.push_back(tokens);
    }
  }
  return true;
}

void Builder::InjectIntuitiveTrees() {
  for (const auto& kv : tables::IntuitiveCustomTrees()) {
    const std::string& ch = kv.first;
    const auto& trees = kv.second;
    if (trees.empty())
      continue;
    if (char_tree_.find(ch) == char_tree_.end())
      char_tree_[ch] = trees[0];
    for (const auto& t : trees)
      char_all_trees_[ch].push_back(t);
  }
}

void Builder::InjectSupplementary() {
  const std::vector<std::pair<uint32_t, uint32_t>> ranges = {
      {0x2F00, 0x2FD5},
      {0x2E80, 0x2EF3},
      {0x31C0, 0x31E3},
      {0xF900, 0xFAFF},
      {0x2F800, 0x2FA1F}};
  for (const auto& range : ranges) {
    for (uint32_t cp = range.first; cp <= range.second; ++cp) {
      std::string ch = CpToUtf8(cp);
      if (char_tree_.find(ch) != char_tree_.end() &&
          char_primary_ids_.find(ch) != char_primary_ids_.end())
        continue;
      auto stroke = tables::StrokeData().find(ch);
      if (stroke != tables::StrokeData().end()) {
        char_primary_ids_[ch] = stroke->second.name;
        std::string canon = ResolveUnified(cp);
        auto canon_tree = char_tree_.find(canon);
        if (!canon.empty() && canon_tree != char_tree_.end()) {
          char_tree_[ch] = canon_tree->second;
          char_all_trees_[ch].push_back(canon_tree->second);
        } else {
          char_tree_[ch] = {ch};
          char_all_trees_[ch].push_back({ch});
        }
        continue;
      }
      std::string canon = ResolveUnified(cp);
      if (canon.empty())
        continue;
      auto cp_primary = char_primary_ids_.find(canon);
      if (cp_primary != char_primary_ids_.end())
        char_primary_ids_[ch] = cp_primary->second;
      else
        char_primary_ids_[ch] = canon;
      auto canon_tree = char_tree_.find(canon);
      if (canon_tree != char_tree_.end())
        char_tree_[ch] = canon_tree->second;
      else
        char_tree_[ch] = {canon};
    }
  }
}

const Counts& Builder::GetCounts(
    const std::string& ch,
    std::set<std::string>* visiting,
    std::unordered_map<std::string, Counts>* memo) {
  static const Counts kEmpty;
  auto hit = memo->find(ch);
  if (hit != memo->end())
    return hit->second;
  if (visiting->count(ch))
    return kEmpty;
  visiting->insert(ch);
  Counts counts;
  auto tree = char_tree_.find(ch);
  if (tree != char_tree_.end()) {
    for (const auto& sub : tree->second) {
      counts[sub] += 1;
      const Counts& sub_counts = GetCounts(sub, visiting, memo);
      for (const auto& kv : sub_counts)
        counts[kv.first] += kv.second;
    }
  }
  visiting->erase(ch);
  return memo->emplace(ch, std::move(counts)).first->second;
}

void Builder::BuildCounts() {
  std::unordered_map<std::string, Counts> memo;
  memo.reserve(char_tree_.size() * 2);
  for (const auto& kv : char_tree_) {
    const std::string& ch = kv.first;
    std::set<std::string> visiting;
    Counts base = GetCounts(ch, &visiting, &memo);
    auto alt_it = char_all_trees_.find(ch);
    if (alt_it != char_all_trees_.end()) {
      for (const auto& alt_subs : alt_it->second) {
        Counts alt;
        for (const auto& sub : alt_subs) {
          alt[sub] += 1;
          std::set<std::string> v;
          const Counts& sub_counts = GetCounts(sub, &v, &memo);
          for (const auto& c : sub_counts)
            alt[c.first] += c.second;
        }
        for (const auto& c : alt) {
          auto bit = base.find(c.first);
          if (bit == base.end() || bit->second < c.second)
            base[c.first] = c.second;
        }
      }
    }
    all_char_counts_.emplace(ch, std::move(base));
  }
}

void Builder::BuildInverted() {
  inverted_.reserve(20000);
  std::map<std::string, Weight> weights;
  std::vector<std::string> lines;
  if (ReadLines(options_.sources.charset, &lines)) {
    int rank = 0;
    for (const auto& line : lines) {
      size_t tab = line.find('\t');
      if (tab == std::string::npos)
        continue;
      std::string ch = Trim(line.substr(0, tab));
      if (IsSingleChar(ch)) {
        ++rank;
        weights_[ch] = 2000000 - rank;
      }
    }
  }

  std::unordered_map<std::string, std::vector<const std::vector<std::string>*>>
      comp_groups;
  for (const auto& group : tables::EquivGroups()) {
    for (const auto& c : group)
      comp_groups[c].push_back(&group);
  }

  for (const auto& kv : all_char_counts_) {
    const std::string& ch = kv.first;
    const Counts& counts = kv.second;
    Weight w = CalculateWeight(ch, weights_);
    Counts expanded = counts;
    std::vector<const std::vector<std::string>*> touched;
    for (const auto& item : counts) {
      auto groups = comp_groups.find(item.first);
      if (groups == comp_groups.end())
        continue;
      for (const auto* group : groups->second) {
        if (std::find(touched.begin(), touched.end(), group) != touched.end())
          continue;
        touched.push_back(group);
        int max_in_group = 0;
        for (const auto& c : *group) {
          auto it = counts.find(c);
          if (it != counts.end() && it->second > max_in_group)
            max_in_group = it->second;
        }
        if (max_in_group <= 0)
          continue;
        for (const auto& c : *group) {
          auto it = expanded.find(c);
          if (it == expanded.end())
            expanded[c] = max_in_group;
          else if (it->second < max_in_group)
            it->second = max_in_group;
        }
      }
    }
    for (const auto& comp : expanded) {
      if (!IsValidComp(comp.first))
        continue;
      inverted_[comp.first].emplace_back(ch, w);
      if (!IsStrokeChar(comp.first)) {
        int limit = std::min(comp.second + 1, 5);
        for (int k = 2; k < limit; ++k) {
          std::string key = comp.first;
          key += '*';
          key += std::to_string(k);
          inverted_[key].emplace_back(ch, w);
        }
      }
    }
    expanded_counts_.emplace(ch, std::move(expanded));
  }

  for (auto& kv : inverted_) {
    auto& list = kv.second;
    std::stable_sort(
        list.begin(), list.end(),
        [](const auto& a, const auto& b) { return a.second > b.second; });
    std::string chars;
    chars.reserve(list.size());
    for (const auto& item : list)
      chars.append(item.first.data(), item.first.size());
    sorted_inverted_[kv.first] = std::move(chars);
  }
}

void Builder::BuildPinyinToComps() {
  for (const auto& kv : sorted_inverted_) {
    const std::string& comp = kv.first;
    if (comp.find('*') != std::string::npos)
      continue;
    auto radical = tables::RadicalPinyin().find(comp);
    if (radical != tables::RadicalPinyin().end()) {
      for (const auto& py : radical->second)
        pinyin_to_comps_[py].insert(comp);
      continue;
    }
    auto entry = pinyin_.find(comp);
    if (entry == pinyin_.end())
      continue;
    for (const auto& py : entry->second.numbered) {
      if (IsTonedPinyin(py))
        pinyin_to_comps_[py].insert(comp);
    }
  }
  for (const auto& kv : tables::RadicalPinyin()) {
    for (const auto& py : kv.second)
      pinyin_to_comps_[py].insert(kv.first);
  }
}

void Builder::BuildMeta() {
  for (const auto& group : tables::EquivGroups()) {
    if (group.empty())
      continue;
    std::string rep = *std::min_element(group.begin(), group.end());
    for (const auto& c : group)
      meta_canon_[c] = rep;
  }

  for (const auto& kv : char_primary_ids_) {
    const std::string& ch = kv.first;
    const std::string& seq = kv.second;
    std::string py;
    std::string clean;
    auto stroke = tables::StrokeData().find(ch);
    if (stroke != tables::StrokeData().end()) {
      py = stroke->second.py_display;
      clean = stroke->second.name;
    } else {
      auto join_readings = [](const std::vector<std::string>& tones,
                              const std::string& self) {
        std::vector<std::string> filtered;
        for (const auto& tone : tones) {
          if (!tone.empty() && tone != self)
            filtered.push_back(tone);
        }
        return Join(filtered, " ");
      };
      auto entry = pinyin_.find(ch);
      if (entry != pinyin_.end() && !entry->second.tone.empty())
        py = join_readings(entry->second.tone, ch);
      if (py.empty()) {
        std::string canon = ResolveUnified(FirstCp(ch));
        if (!canon.empty()) {
          auto centry = pinyin_.find(canon);
          if (centry != pinyin_.end() && !centry->second.tone.empty())
            py = join_readings(centry->second.tone, canon);
          else
            py.clear();
        } else {
          py.clear();
        }
      }
      clean = ReplaceCurlyInner(seq);
    }

    std::set<std::string> direct_keys;
    auto alt_it = char_all_trees_.find(ch);
    if (alt_it != char_all_trees_.end() && !alt_it->second.empty()) {
      for (const auto& subs : alt_it->second) {
        if (subs.empty())
          continue;
        for (const auto& var : ExpandDirect(subs))
          direct_keys.insert(MetaKey(var));
      }
    } else {
      auto tree = char_tree_.find(ch);
      if (tree != char_tree_.end()) {
        for (const auto& var : ExpandDirect(tree->second))
          direct_keys.insert(MetaKey(var));
      }
    }

    uint32_t tot_comps = 0;
    auto counts = all_char_counts_.find(ch);
    if (counts != all_char_counts_.end())
      tot_comps = static_cast<uint32_t>(counts->second.size());

    auto exp = expanded_counts_.find(ch);
    if (exp != expanded_counts_.end()) {
      for (const auto& item : exp->second) {
        const std::string& comp = item.first;
        int cnt = item.second;
        const std::string& c_canon = MetaCanon(comp);
        if (cnt >= 2 && IsValidComp(comp) && !IsStrokeChar(comp) &&
            !IsStrokeChar(c_canon)) {
          std::string key;
          key.reserve(static_cast<size_t>(cnt) * (c_canon.size() + 1));
          for (int k = 0; k < cnt; ++k) {
            if (k)
              key += ',';
            key += c_canon;
          }
          direct_keys.insert(std::move(key));
        }
      }
    }

    MetaRec rec;
    rec.cp = FirstCp(ch);
    rec.weight = static_cast<uint32_t>(CalculateWeight(ch, weights_));
    rec.block = BlockId(rec.cp);
    rec.depth = tot_comps;
    rec.py = py;
    rec.ids = clean;
    rec.keys = Join(direct_keys, "|");
    meta_records_.push_back(std::move(rec));
  }
}

void Builder::BuildDenseSpace() {
  for (size_t i = 0; i < meta_records_.size(); ++i) {
    if (meta_records_[i].cp < kMaxCp)
      meta_by_cp_[meta_records_[i].cp] = i;
    freq_by_cp_[meta_records_[i].cp] = meta_records_[i].weight;
  }
  std::unordered_set<uint32_t> cps;
  cps.reserve(meta_by_cp_.size() * 2 + 20000);
  for (const auto& kv : meta_by_cp_)
    cps.insert(kv.first);
  for (const auto& kv : sorted_inverted_) {
    size_t i = 0;
    while (i < kv.second.size()) {
      uint32_t cp = DecodeNext(kv.second, &i);
      if (cp != 0 && cp < kMaxCp)
        cps.insert(cp);
    }
  }
  chars_.assign(cps.begin(), cps.end());
  std::sort(chars_.begin(), chars_.end(), [&](uint32_t a, uint32_t b) {
    Weight fa = 0;
    Weight fb = 0;
    auto ia = freq_by_cp_.find(a);
    if (ia != freq_by_cp_.end())
      fa = ia->second;
    auto ib = freq_by_cp_.find(b);
    if (ib != freq_by_cp_.end())
      fb = ib->second;
    if (fa != fb)
      return fa > fb;
    return a < b;
  });
  for (uint32_t i = 0; i < chars_.size(); ++i)
    id_of_cp_[chars_[i]] = i;
}

void Builder::BuildPinyinToChars() {
  // Collect unsorted sets; sorting is finalized in WriteBinary once leaf_df and
  // post_df are computed.
  std::map<std::string, std::set<uint32_t>> pend;
  for (uint32_t i = 0; i < chars_.size(); ++i) {
    std::string ch = CpToUtf8(chars_[i]);
    for (const auto& py : CharReadings(ch, chars_[i]))
      pend[py].insert(i);
  }
  for (const auto& kv : pinyin_to_comps_) {
    for (const auto& comp : kv.second) {
      if (!IsSingleChar(comp))
        continue;
      uint32_t cp = FirstCp(comp);
      auto id = id_of_cp_.find(cp);
      if (id != id_of_cp_.end())
        pend[kv.first].insert(id->second);
    }
  }
  for (auto& kv : pend) {
    pinyin_to_chars_[kv.first] =
        std::vector<uint32_t>(kv.second.begin(), kv.second.end());
  }
}

void Builder::BuildLeavesAndAtoms() {
  std::map<uint32_t, std::string> primary;
  for (const auto& kv : meta_by_cp_)
    primary[kv.first] = meta_records_[kv.second].ids;
  for (uint32_t cp : chars_) {
    std::vector<std::string> raw;
    auto it = primary.find(cp);
    if (it != primary.end()) {
      for (const auto& c : Utf8Chars(it->second)) {
        if (!IsIdsOperator(FirstCp(c)) && IsValidComp(c))
          raw.push_back(c);
      }
    }
    if (raw.empty())
      raw.push_back(CpToUtf8(cp));
    std::vector<std::string> canon;
    canon.reserve(raw.size());
    for (const auto& c : raw)
      canon.push_back(Canon(c));
    leaves_orig_[cp] = raw;
    leaves_canon_[cp] = canon;
  }
  // 与 Python 一致：先为所有字建立 leaves_canon，再计算原子分解与备用树。
  for (uint32_t cp : chars_)
    atoms_by_cp_[cp] = AtomDecompTop(cp);

  for (uint32_t cp : chars_) {
    std::string ch = CpToUtf8(cp);
    auto alt_it = char_all_trees_.find(ch);
    if (alt_it == char_all_trees_.end())
      continue;
    std::set<std::vector<std::string>> seen_alt;
    seen_alt.insert(leaves_canon_[cp]);
    std::vector<AltTreeRaw> alts;
    for (const auto& alt_raw : alt_it->second) {
      std::vector<std::string> alt_clean;
      std::vector<std::string> alt_canon;
      for (const auto& c : alt_raw) {
        if (!IsIdsOperator(FirstCp(c)) && IsValidComp(c) && c != ch) {
          alt_clean.push_back(c);
          alt_canon.push_back(Canon(c));
        }
      }
      if (alt_clean.empty() || !seen_alt.insert(std::move(alt_canon)).second)
        continue;
      std::vector<std::string> alt_atoms = AtomDecompLeaves(alt_clean);
      if (!alt_atoms.empty())
        alts.push_back({std::move(alt_clean), std::move(alt_atoms)});
    }
    if (!alts.empty())
      alt_trees_by_cp_[cp] = std::move(alts);
  }
}

void Builder::BuildTokens() {
  std::unordered_set<std::string> token_set;
  token_set.reserve(20000);
  for (const auto& kv : sorted_inverted_) {
    std::string base = kv.first;
    size_t star = base.find('*');
    if (star != std::string::npos)
      base = base.substr(0, star);
    token_set.insert(base);
  }
  for (const auto& kv : pinyin_to_comps_) {
    for (const auto& comp : kv.second)
      token_set.insert(comp);
  }
  for (const auto& rec : meta_records_) {
    for (const auto& var : Split(rec.keys, '|')) {
      for (const auto& c : Split(var, ',')) {
        if (!c.empty())
          token_set.insert(c);
      }
    }
  }
  for (uint32_t cp : chars_) {
    for (const auto& c : leaves_orig_[cp])
      token_set.insert(c);
    for (const auto& c : atoms_by_cp_[cp])
      token_set.insert(c);
    auto ait = alt_trees_by_cp_.find(cp);
    if (ait != alt_trees_by_cp_.end()) {
      for (const auto& alt : ait->second) {
        for (const auto& c : alt.leaves)
          token_set.insert(c);
        for (const auto& c : alt.atoms)
          token_set.insert(c);
      }
    }
  }
  std::unordered_set<std::string> with_canon;
  with_canon.reserve(token_set.size() * 2);
  for (const auto& t : token_set) {
    with_canon.insert(t);
    with_canon.insert(Canon(t));
  }
  tokens_.assign(with_canon.begin(), with_canon.end());
  std::sort(tokens_.begin(), tokens_.end());
  tok_id_.reserve(tokens_.size() * 2);
  for (uint32_t i = 0; i < tokens_.size(); ++i)
    tok_id_[tokens_[i]] = static_cast<uint16_t>(i);
}

IdsDataBuildResult Builder::Run() {
  IdsDataBuildResult result;
  auto fail = [&](const std::string& error) {
    result.ok = false;
    result.error = error;
    return result;
  };
  char_primary_ids_.reserve(140000);
  char_tree_.reserve(140000);
  char_all_trees_.reserve(140000);
  weights_.reserve(10000);
  meta_canon_.reserve(300);

  auto tick = [&](const char* step, auto&& fn) {
    auto start = std::chrono::steady_clock::now();
    bool ok = fn();
    if (options_.verbose) {
      auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                    std::chrono::steady_clock::now() - start)
                    .count();
      LOG(INFO) << "ids_reverse: " << step << " (" << ms << " ms)";
    }
    return ok;
  };

  if (!tick("equivalent", [&] { return LoadEquivalent(); }))
    return fail("cannot load EquivalentUnifiedIdeograph");
  if (!tick("ids_raw", [&] { return ParseBabelstone(); }))
    return fail("cannot load IDS_raw.TXT");
  if (!tick("zitools_lv2",
            [&] { return ParseZitools(options_.sources.zitools_lv2, false); }))
    return fail("cannot load ids_zitools.txt");
  if (!tick("zitools_lv1",
            [&] { return ParseZitools(options_.sources.zitools_lv1, true); }))
    return fail("cannot load ids_lv1.txt");
  InjectIntuitiveTrees();
  InjectSupplementary();

  expanded_counts_.reserve(140000);
  tick("counts", [&] {
    BuildCounts();
    return true;
  });
  tick("inverted", [&] {
    BuildInverted();
    return true;
  });
  tick("pinyin_comps", [&] {
    BuildPinyinToComps();
    return true;
  });
  tick("meta", [&] {
    BuildMeta();
    return true;
  });
  meta_by_cp_.reserve(120000);
  freq_by_cp_.reserve(120000);
  tick("dense", [&] {
    BuildDenseSpace();
    return true;
  });
  leaves_orig_.reserve(120000);
  leaves_canon_.reserve(120000);
  atoms_by_cp_.reserve(120000);
  tick("pinyin_chars", [&] {
    BuildPinyinToChars();
    return true;
  });
  tick("leaves", [&] {
    BuildLeavesAndAtoms();
    return true;
  });
  tick("tokens", [&] {
    BuildTokens();
    return true;
  });

  if (tokens_.size() > 65534)
    return fail("too many tokens");
  if (tokens_.size() > 65534)
    return fail("too many tokens");
  if (!tick("write", [&] { return WriteBinary(); }))
    return fail("cannot write output file");

  result.ok = true;
  result.stats.chars = static_cast<uint32_t>(chars_.size());
  result.stats.tokens = static_cast<uint32_t>(tokens_.size());
  result.stats.keys = static_cast<uint32_t>(key_rec_.size() / 20);
  std::error_code ec;
  result.stats.bytes = fs::file_size(options_.output, ec);
  return result;
}

bool Builder::WriteBinary() {
  const uint32_t n = static_cast<uint32_t>(chars_.size());
  const uint32_t nt = static_cast<uint32_t>(tokens_.size());

  chars_blob_.reserve(static_cast<size_t>(n) * 16 + 32);
  cold_idx_.reserve(static_cast<size_t>(n) * 4 + 32);
  leaves_.reserve(700000);
  atoms_.reserve(1400000);
  cold_.reserve(1700000);
  var_blob_.reserve(520000);
  id2cp_.reserve(static_cast<size_t>(n) * 4 + 32);
  tokens_blob_.reserve(160000);
  tok_canon_.reserve(static_cast<size_t>(nt) * 2 + 32);
  atomic_set_.reserve(300);
  leaf_struct_.reserve(16 + static_cast<size_t>(n) * 8);
  py_blob_.reserve(30000);
  py_char_blob_.reserve(230000);
  post_.reserve(7600000);
  key_rec_.reserve(350000);

  var_mask_.assign((n + 31) / 32, 0);
  var_offsets_.clear();
  var_blob_.clear();

  std::map<uint32_t, std::vector<uint32_t>> variant_lists;
  {
    std::vector<std::string> lines;
    if (ReadLines(options_.sources.variants, &lines)) {
      for (const auto& raw : lines) {
        std::string line = Trim(raw);
        if (line.empty() || line[0] == '#')
          continue;
        size_t tab = line.find('\t');
        if (tab == std::string::npos)
          continue;
        std::string base = line.substr(0, tab);
        if (!IsSingleChar(base))
          continue;
        uint32_t base_cp = FirstCp(base);
        if (id_of_cp_.find(base_cp) == id_of_cp_.end())
          continue;
        std::set<uint32_t> seen;
        std::vector<uint32_t> ids;
        for (const auto& v : SplitWhitespace(line.substr(tab + 1))) {
          if (!IsSingleChar(v))
            continue;
          uint32_t vcp = FirstCp(v);
          if (vcp == base_cp || id_of_cp_.find(vcp) == id_of_cp_.end())
            continue;
          if (!seen.insert(vcp).second)
            continue;
          ids.push_back(id_of_cp_[vcp]);
        }
        if (!ids.empty())
          variant_lists[base_cp] = std::move(ids);
      }
    }
  }

  chars_blob_.clear();
  cold_idx_.clear();
  leaves_.clear();
  atoms_.clear();
  cold_.clear();
  std::vector<uint16_t> char_to_tok(n, 65535);
  for (uint32_t i = 0; i < n; ++i) {
    uint32_t cp = chars_[i];
    const MetaRec* rec = nullptr;
    auto mit = meta_by_cp_.find(cp);
    if (mit != meta_by_cp_.end())
      rec = &meta_records_[mit->second];
    uint32_t freq = rec ? rec->weight : 0;
    uint8_t block = rec ? rec->block : 0;
    uint8_t depth = rec ? static_cast<uint8_t>(rec->depth & 0xFF) : 0;
    const std::string& py = rec ? rec->py : std::string();
    const std::string& ids = rec ? rec->ids : std::string();

    std::string ch = CpToUtf8(cp);
    uint16_t ctok = 65535;
    auto ct = tok_id_.find(ch);
    if (ct != tok_id_.end()) {
      ctok = ct->second;
    } else {
      auto cc = tok_id_.find(Canon(ch));
      if (cc != tok_id_.end())
        ctok = cc->second;
    }
    char_to_tok[i] = ctok;

    const auto& leaf_tokens_str = leaves_orig_[cp];
    std::vector<uint16_t> leaf_tokens;
    leaf_tokens.reserve(leaf_tokens_str.size());
    for (const auto& t : leaf_tokens_str) {
      auto it = tok_id_.find(t);
      leaf_tokens.push_back(it == tok_id_.end() ? 65535 : it->second);
    }
    uint32_t leaf_off = static_cast<uint32_t>(leaves_.size());
    AppendU16(&leaves_, static_cast<uint16_t>(leaf_tokens.size()));
    for (uint16_t t : leaf_tokens)
      AppendU16(&leaves_, t);
    if (leaves_.size() & 1)
      leaves_.push_back(0);

    const auto& atom_str = atoms_by_cp_[cp];
    std::vector<uint16_t> atom_tokens;
    atom_tokens.reserve(atom_str.size());
    for (const auto& t : atom_str) {
      auto it = tok_id_.find(t);
      atom_tokens.push_back(it == tok_id_.end() ? 65535 : it->second);
    }
    uint32_t atom_off = static_cast<uint32_t>(atoms_.size());
    AppendU16(&atoms_, static_cast<uint16_t>(atom_tokens.size()));
    for (uint16_t t : atom_tokens)
      AppendU16(&atoms_, t);
    if (atoms_.size() & 1)
      atoms_.push_back(0);

    uint32_t cold_off = static_cast<uint32_t>(cold_.size());
    AppendU16(&cold_, static_cast<uint16_t>(py.size()));
    AppendBytes(&cold_, py);
    AppendU16(&cold_, static_cast<uint16_t>(ids.size()));
    AppendBytes(&cold_, ids);

    AppendU32(&chars_blob_, freq);
    AppendU16(&chars_blob_, ctok);
    chars_blob_.push_back(depth);
    chars_blob_.push_back(block);
    AppendU32(&chars_blob_, leaf_off);
    AppendU32(&chars_blob_, atom_off);
    AppendU32(&cold_idx_, cold_off);

    auto vit = variant_lists.find(cp);
    if (vit != variant_lists.end() && !vit->second.empty()) {
      var_mask_[i >> 5] |= 1u << (i & 31);
      var_offsets_.push_back(static_cast<uint32_t>(var_blob_.size()));
      AppendU16(&var_blob_, static_cast<uint16_t>(vit->second.size()));
      for (uint32_t vid : vit->second)
        AppendU32(&var_blob_, vid);
    }
  }

  cp2id_.assign(static_cast<size_t>(kMaxCp) * 4, 0);
  for (const auto& kv : id_of_cp_) {
    size_t off = static_cast<size_t>(kv.first) * 4;
    cp2id_[off + 0] = static_cast<uint8_t>(kv.second + 1);
    cp2id_[off + 1] = static_cast<uint8_t>((kv.second + 1) >> 8);
    cp2id_[off + 2] = static_cast<uint8_t>((kv.second + 1) >> 16);
    cp2id_[off + 3] = static_cast<uint8_t>((kv.second + 1) >> 24);
  }
  id2cp_.clear();
  for (uint32_t cp : chars_)
    AppendU32(&id2cp_, cp);

  tokens_blob_.clear();
  AppendU16(&tokens_blob_, static_cast<uint16_t>(nt));
  for (const auto& t : tokens_) {
    AppendU16(&tokens_blob_, static_cast<uint16_t>(t.size()));
    AppendBytes(&tokens_blob_, t);
    AppendU32(&tokens_blob_, Utf8Length(t) == 1 ? FirstCp(t) : 0);
  }
  tok_canon_.clear();
  std::vector<uint16_t> tok_canon_vec;
  tok_canon_vec.reserve(nt);
  for (const auto& t : tokens_) {
    auto it = tok_id_.find(Canon(t));
    uint16_t ct = it == tok_id_.end() ? tok_id_[t] : it->second;
    tok_canon_vec.push_back(ct);
    AppendU16(&tok_canon_, ct);
  }
  std::set<uint16_t> atomic_ids;
  for (const auto& c : AtomicComponents()) {
    auto it = tok_id_.find(c);
    if (it != tok_id_.end())
      atomic_ids.insert(it->second);
  }
  atomic_set_.clear();
  AppendU16(&atomic_set_, static_cast<uint16_t>(atomic_ids.size()));
  for (uint16_t t : atomic_ids)
    AppendU16(&atomic_set_, t);

  leaf_struct_.clear();
  std::vector<std::pair<uint32_t, uint32_t>> leaf_records;
  leaf_records.reserve(static_cast<size_t>(n) + n / 5);
  std::set<std::vector<uint16_t>> seen_ls;
  for (uint32_t i = 0; i < n; ++i) {
    uint32_t cp = chars_[i];
    seen_ls.clear();
    std::vector<uint16_t> toks;
    toks.reserve(leaves_canon_[cp].size());
    for (const auto& c : leaves_canon_[cp])
      toks.push_back(tok_id_[c]);
    std::sort(toks.begin(), toks.end());
    seen_ls.insert(toks);
    leaf_records.emplace_back(LeafStructHash(toks.data(), toks.size()), i);
    auto ait = alt_trees_by_cp_.find(cp);
    if (ait != alt_trees_by_cp_.end()) {
      for (const auto& alt : ait->second) {
        std::vector<uint16_t> atoks;
        atoks.reserve(alt.leaves.size());
        for (const auto& c : alt.leaves)
          atoks.push_back(tok_id_[Canon(c)]);
        std::sort(atoks.begin(), atoks.end());
        if (seen_ls.insert(atoks).second) {
          leaf_records.emplace_back(LeafStructHash(atoks.data(), atoks.size()),
                                    i);
        }
      }
    }
  }
  std::sort(leaf_records.begin(), leaf_records.end());
  AppendU32(&leaf_struct_, static_cast<uint32_t>(leaf_records.size()));
  for (const auto& rec : leaf_records) {
    AppendU32(&leaf_struct_, rec.first);
    AppendU32(&leaf_struct_, rec.second);
  }

  std::vector<uint32_t> alt_mask((n + 31) / 32, 0);
  std::vector<uint32_t> alt_offsets;
  alt_blob_.clear();
  alt_off_blob_.clear();
  for (uint32_t i = 0; i < n; ++i) {
    uint32_t cp = chars_[i];
    auto ait = alt_trees_by_cp_.find(cp);
    if (ait == alt_trees_by_cp_.end() || ait->second.empty())
      continue;
    alt_mask[i >> 5] |= 1u << (i & 31);
    alt_offsets.push_back(static_cast<uint32_t>(alt_blob_.size()));
    AppendU16(&alt_blob_, static_cast<uint16_t>(ait->second.size()));
    for (const auto& alt : ait->second) {
      AppendU16(&alt_blob_, static_cast<uint16_t>(alt.leaves.size()));
      for (const auto& c : alt.leaves)
        AppendU16(&alt_blob_, tok_id_[c]);
      AppendU16(&alt_blob_, static_cast<uint16_t>(alt.atoms.size()));
      for (const auto& c : alt.atoms)
        AppendU16(&alt_blob_, tok_id_[c]);
    }
  }
  for (uint32_t w : alt_mask)
    AppendU32(&alt_off_blob_, w);
  for (uint32_t off : alt_offsets)
    AppendU32(&alt_off_blob_, off);

  std::vector<uint64_t> leaf_filt(8192, 0);
  std::vector<uint32_t> leaf_blo(4096, 0xFFFFFFFFu);
  std::vector<uint32_t> leaf_bhi(4096, 0);
  for (uint32_t idx = 0; idx < leaf_records.size(); ++idx) {
    uint32_t h = leaf_records[idx].first;
    uint32_t slot = (h ^ (h >> 13)) & 0x7FFFFu;
    leaf_filt[slot >> 6] |= (1ull << (slot & 63));
    uint32_t b = h >> 20;
    if (leaf_blo[b] == 0xFFFFFFFFu)
      leaf_blo[b] = idx;
    leaf_bhi[b] = idx + 1;
  }
  leaf_idx_.clear();
  leaf_idx_.reserve(8192 * 8 + 4096 * 8);
  for (uint64_t w : leaf_filt)
    AppendU64(&leaf_idx_, w);
  for (uint32_t v : leaf_blo)
    AppendU32(&leaf_idx_, v);
  for (uint32_t v : leaf_bhi)
    AppendU32(&leaf_idx_, v);

  py_blob_.clear();
  AppendU16(&py_blob_, static_cast<uint16_t>(pinyin_to_comps_.size()));
  for (const auto& kv : pinyin_to_comps_) {
    const std::string& py = kv.first;
    std::set<uint16_t> id_set;
    for (const auto& comp : kv.second) {
      auto it = tok_id_.find(comp);
      if (it != tok_id_.end())
        id_set.insert(it->second);
      auto c2 = tok_id_.find(Canon(comp));
      if (c2 != tok_id_.end())
        id_set.insert(c2->second);
    }
    std::vector<uint16_t> ids(id_set.begin(), id_set.end());
    std::string base_py = py;
    if (!base_py.empty() && base_py.back() >= '1' && base_py.back() <= '5')
      base_py.pop_back();
    auto order = tables::RadicalPreferredOrder().find(base_py);
    auto sort_key = [&](uint16_t id) {
      const std::string& c = tokens_[id];
      if (order != tables::RadicalPreferredOrder().end()) {
        auto pos = std::find(order->second.begin(), order->second.end(), c);
        if (pos != order->second.end()) {
          return std::make_tuple(
              0, static_cast<int64_t>(pos - order->second.begin()),
              static_cast<int>(0), static_cast<uint32_t>(0));
        }
      }
      int tier = (IsBasicRadical(c) || IsStrokeChar(c) ||
                  tables::StrokeData().count(c))
                     ? 1
                     : 2;
      uint32_t cp = IsSingleChar(c) ? FirstCp(c) : 0;
      Weight w = cp ? CalculateWeight(c, weights_) : 0;
      int blk = cp ? static_cast<int>(BlockId(cp)) : 16;
      return std::make_tuple(tier, -w, blk, cp);
    };
    std::stable_sort(ids.begin(), ids.end(), [&](uint16_t a, uint16_t b) {
      return sort_key(a) < sort_key(b);
    });
    AppendU16(&py_blob_, static_cast<uint16_t>(py.size()));
    AppendBytes(&py_blob_, py);
    AppendU16(&py_blob_, static_cast<uint16_t>(ids.size()));
    for (uint16_t id : ids)
      AppendU16(&py_blob_, id);
  }

  post_.clear();
  std::map<uint16_t, std::vector<KeyTmp>> by_token;
  std::vector<uint32_t> post_mult1_by_tok(nt, 0);
  uint32_t bitset_bytes = ((n + 63) / 64) * 8;
  uint32_t bitmap_threshold =
      std::max<uint32_t>(kPostingHead, bitset_bytes / 4);
  for (const auto& kv : sorted_inverted_) {
    std::string key = kv.first;
    std::string base = key;
    int mult = 1;
    size_t star = key.rfind('*');
    if (star != std::string::npos) {
      base = key.substr(0, star);
      try {
        mult = std::stoi(key.substr(star + 1));
      } catch (...) {
        continue;
      }
    }
    auto tok = tok_id_.find(base);
    if (tok == tok_id_.end())
      continue;
    std::vector<uint32_t> ids;
    ids.reserve(kv.second.size());
    size_t pos = 0;
    while (pos < kv.second.size()) {
      uint32_t cp = DecodeNext(kv.second, &pos);
      auto id = id_of_cp_.find(cp);
      if (id != id_of_cp_.end())
        ids.push_back(id->second);
    }
    uint32_t cnt = static_cast<uint32_t>(ids.size());
    uint32_t head_cnt = std::min<uint32_t>(cnt, kPostingHead);
    while (post_.size() % 8)
      post_.push_back(0);
    uint32_t head_off = static_cast<uint32_t>(post_.size());
    for (uint32_t i = 0; i < head_cnt; ++i)
      AppendU32(&post_, ids[i]);
    uint8_t kind = cnt > bitmap_threshold ? 1 : 0;
    while (post_.size() % 8)
      post_.push_back(0);
    uint32_t full_off = static_cast<uint32_t>(post_.size());
    if (kind == 0) {
      std::vector<uint32_t> sorted = ids;
      std::sort(sorted.begin(), sorted.end());
      for (uint32_t id : sorted)
        AppendU32(&post_, id);
    } else {
      std::vector<uint64_t> words(bitset_bytes / 8, 0);
      for (uint32_t id : ids)
        words[id >> 6] |= (1ull << (id & 63));
      for (uint64_t w : words)
        AppendU64(&post_, w);
    }
    if (mult == 1)
      post_mult1_by_tok[tok->second] = cnt;
    by_token[tok->second].push_back({static_cast<uint8_t>(mult & 0xFF),
                                     head_off, head_cnt, full_off, cnt, kind});
  }

  key_lookup_.assign(nt + 1, 0);
  key_rec_.clear();
  for (uint32_t t = 0; t < nt; ++t) {
    key_lookup_[t] = static_cast<uint32_t>(key_rec_.size() / 20);
    auto it = by_token.find(static_cast<uint16_t>(t));
    if (it == by_token.end())
      continue;
    std::stable_sort(
        it->second.begin(), it->second.end(),
        [](const KeyTmp& a, const KeyTmp& b) { return a.mult < b.mult; });
    for (const auto& rec : it->second) {
      key_rec_.push_back(rec.mult);
      key_rec_.push_back(rec.kind);
      AppendU16(&key_rec_, 0);
      AppendU32(&key_rec_, rec.head_off);
      AppendU32(&key_rec_, rec.head_cnt);
      AppendU32(&key_rec_, rec.full_off);
      AppendU32(&key_rec_, rec.full_cnt);
    }
  }
  key_lookup_[nt] = static_cast<uint32_t>(key_rec_.size() / 20);

  // PY_CHAR：部件优先排序（先按 top_leaf_df / post_df，再按 (-freq, cp)）。
  std::vector<uint32_t> leaf_df(nt, 0);
  for (uint32_t i = 0; i < n; ++i) {
    uint32_t cp = chars_[i];
    std::vector<uint16_t> seen_t;
    for (const auto& c : leaves_canon_[cp]) {
      uint16_t ct = tok_canon_vec[tok_id_[c]];
      if (std::find(seen_t.begin(), seen_t.end(), ct) == seen_t.end()) {
        seen_t.push_back(ct);
        leaf_df[ct] += 1;
      }
    }
  }
  for (auto& kv : pinyin_to_chars_) {
    std::sort(kv.second.begin(), kv.second.end(), [&](uint32_t a, uint32_t b) {
      auto key = [&](uint32_t cid) {
        uint16_t ctok = char_to_tok[cid];
        uint32_t ldf = 0;
        uint32_t pdf = 0;
        if (ctok < nt) {
          uint16_t ct = tok_canon_vec[ctok];
          ldf = leaf_df[ct];
          pdf = std::max(post_mult1_by_tok[ctok], post_mult1_by_tok[ct]);
        }
        int has_leaf = ldf > 0 ? 1 : 0;
        int has_post = pdf > 0 ? 1 : 0;
        int64_t score =
            static_cast<int64_t>(ldf) * 8 + static_cast<int64_t>(pdf);
        return std::make_tuple(-has_leaf, -has_post, -score, cid);
      };
      return key(a) < key(b);
    });
  }

  py_char_blob_.clear();
  AppendU16(&py_char_blob_, static_cast<uint16_t>(pinyin_to_chars_.size()));
  for (const auto& kv : pinyin_to_chars_) {
    AppendU16(&py_char_blob_, static_cast<uint16_t>(kv.first.size()));
    AppendBytes(&py_char_blob_, kv.first);
    AppendU16(&py_char_blob_, static_cast<uint16_t>(kv.second.size()));
    for (uint32_t id : kv.second)
      AppendU32(&py_char_blob_, id);
  }

  // PY_POST (IDS5 v6)：基于 PY
  // 部件读音表的音节级倒排位图/数组，含跨字重数 1..4。
  const uint32_t num_py = static_cast<uint32_t>(pinyin_to_comps_.size());
  std::vector<std::vector<uint16_t>> py_tok_lists(num_py);
  std::vector<std::vector<uint16_t>> self_pys_by_tok(nt);
  {
    uint16_t p_i = 0;
    for (const auto& kv : pinyin_to_comps_) {
      std::set<uint16_t> id_set;
      for (const auto& comp : kv.second) {
        auto it = tok_id_.find(comp);
        if (it != tok_id_.end())
          id_set.insert(it->second);
        auto c2 = tok_id_.find(Canon(comp));
        if (c2 != tok_id_.end())
          id_set.insert(c2->second);
      }
      py_tok_lists[p_i].assign(id_set.begin(), id_set.end());
      for (uint16_t tk : py_tok_lists[p_i])
        self_pys_by_tok[tk].push_back(p_i);
      ++p_i;
    }
  }
  std::vector<std::vector<uint16_t>> self_pys(n);
  for (uint32_t cid = 0; cid < n; ++cid) {
    uint16_t ctok = char_to_tok[cid];
    if (ctok >= nt)
      continue;
    uint16_t ct = tok_canon_vec[ctok];
    if (ct == ctok) {
      self_pys[cid] = self_pys_by_tok[ctok];
    } else {
      std::set<uint16_t> merged(self_pys_by_tok[ctok].begin(),
                                self_pys_by_tok[ctok].end());
      merged.insert(self_pys_by_tok[ct].begin(), self_pys_by_tok[ct].end());
      self_pys[cid].assign(merged.begin(), merged.end());
    }
  }
  std::vector<std::vector<std::vector<uint32_t>>> trees_of_cid(n);
  for (uint32_t cid = 0; cid < n; ++cid) {
    std::string ch = CpToUtf8(chars_[cid]);
    std::set<std::vector<uint32_t>> seen_t;
    auto add_tree = [&](const std::vector<std::string>& lv) {
      std::vector<uint32_t> sub;
      sub.reserve(lv.size());
      for (const auto& c : lv) {
        if (!IsSingleChar(c))
          continue;
        auto it = id_of_cp_.find(FirstCp(c));
        if (it != id_of_cp_.end())
          sub.push_back(it->second);
      }
      if ((sub.size() > 1 || (sub.size() == 1 && sub[0] != cid)) &&
          seen_t.insert(sub).second) {
        trees_of_cid[cid].push_back(std::move(sub));
      }
    };
    auto tit = char_tree_.find(ch);
    if (tit != char_tree_.end())
      add_tree(tit->second);
    auto ait = char_all_trees_.find(ch);
    if (ait != char_all_trees_.end()) {
      for (const auto& alt : ait->second)
        add_tree(alt);
    }
  }

  using PyCounts = std::vector<std::pair<uint16_t, uint8_t>>;
  std::vector<PyCounts> dp_memo(n);
  std::vector<uint8_t> dp_done(n, 0);
  std::vector<uint8_t> dp_visiting(n, 0);
  auto self_counts = [&](uint32_t cid) {
    PyCounts out;
    out.reserve(self_pys[cid].size());
    for (uint16_t p_i : self_pys[cid])
      out.emplace_back(p_i, 1);
    return out;
  };
  std::function<PyCounts(uint32_t)> dp_py_counts =
      [&](uint32_t cid) -> PyCounts {
    if (dp_done[cid])
      return dp_memo[cid];
    if (dp_visiting[cid] || trees_of_cid[cid].empty())
      return self_counts(cid);
    dp_visiting[cid] = 1;
    std::map<uint16_t, uint8_t> best;
    for (uint16_t p_i : self_pys[cid])
      best[p_i] = 1;
    for (const auto& tree : trees_of_cid[cid]) {
      std::map<uint16_t, uint32_t> acc;
      for (uint32_t sub : tree) {
        PyCounts sub_c = dp_py_counts(sub);
        for (const auto& kv : sub_c)
          acc[kv.first] += kv.second;
      }
      for (const auto& kv : acc) {
        uint8_t v = kv.second > 4 ? 4 : static_cast<uint8_t>(kv.second);
        auto it = best.find(kv.first);
        if (it == best.end() || v > it->second)
          best[kv.first] = v;
      }
    }
    dp_visiting[cid] = 0;
    PyCounts res;
    res.reserve(best.size());
    for (const auto& kv : best)
      res.emplace_back(kv.first, kv.second);
    dp_memo[cid] = res;
    dp_done[cid] = 1;
    return res;
  };

  const uint32_t n_words = bitset_bytes / 8;
  std::vector<std::vector<std::vector<uint64_t>>> py_bitmaps(
      num_py, std::vector<std::vector<uint64_t>>(4));
  auto ensure_bm = [&](uint32_t p_i, int m_idx) -> std::vector<uint64_t>& {
    auto& bm = py_bitmaps[p_i][m_idx];
    if (bm.empty())
      bm.assign(n_words, 0);
    return bm;
  };
  for (uint32_t cid = 0; cid < n; ++cid) {
    PyCounts d = dp_py_counts(cid);
    for (const auto& kv : d) {
      uint16_t p_i = kv.first;
      uint8_t c_val = kv.second;
      for (int m = 1; m <= c_val; ++m) {
        ensure_bm(p_i, m - 1)[cid >> 6] |= (1ull << (cid & 63));
      }
    }
  }
  auto or_post_into = [&](const KeyTmp& rec, std::vector<uint64_t>& bm) {
    if (rec.kind == 0) {
      const uint8_t* p = post_.data() + rec.full_off;
      for (uint32_t k = 0; k < rec.full_cnt; ++k) {
        uint32_t id = static_cast<uint32_t>(p[k * 4]) |
                      (static_cast<uint32_t>(p[k * 4 + 1]) << 8) |
                      (static_cast<uint32_t>(p[k * 4 + 2]) << 16) |
                      (static_cast<uint32_t>(p[k * 4 + 3]) << 24);
        if (id < n)
          bm[id >> 6] |= (1ull << (id & 63));
      }
    } else {
      const uint8_t* p = post_.data() + rec.full_off;
      for (uint32_t w = 0; w < n_words; ++w) {
        uint64_t v = 0;
        for (int b = 0; b < 8; ++b)
          v |= (static_cast<uint64_t>(p[w * 8 + b]) << (8 * b));
        bm[w] |= v;
      }
    }
  };
  for (uint32_t p_i = 0; p_i < num_py; ++p_i) {
    for (uint16_t tk : py_tok_lists[p_i]) {
      auto bit = by_token.find(tk);
      if (bit == by_token.end())
        continue;
      for (const auto& rec : bit->second) {
        if (rec.mult >= 1 && rec.mult <= 4 && rec.full_cnt > 0)
          or_post_into(rec, ensure_bm(p_i, rec.mult - 1));
      }
    }
  }

  py_post_data_blob_.clear();
  py_post_rec_blob_.clear();
  AppendU16(&py_post_rec_blob_, static_cast<uint16_t>(num_py));
  AppendU16(&py_post_rec_blob_, 0);
  std::vector<uint32_t> py_rec_lookup(num_py + 1, 0);
  std::vector<uint8_t> py_rec_entries;
  for (uint32_t p_i = 0; p_i < num_py; ++p_i) {
    py_rec_lookup[p_i] = static_cast<uint32_t>(py_rec_entries.size() / 12);
    for (int m = 1; m <= 4; ++m) {
      const auto& bm = py_bitmaps[p_i][m - 1];
      if (bm.empty())
        continue;
      uint32_t cnt = 0;
      for (uint32_t w = 0; w < n_words; ++w) {
        uint64_t bits = bm[w];
        while (bits) {
          uint32_t bit = 0;
          uint64_t tbits = bits;
          while ((tbits & 1ull) == 0) {
            tbits >>= 1;
            ++bit;
          }
          uint32_t id = (w << 6) + bit;
          if (id < n)
            ++cnt;
          bits &= (bits - 1);
        }
      }
      if (cnt == 0)
        continue;
      while (py_post_data_blob_.size() % 8)
        py_post_data_blob_.push_back(0);
      uint32_t off = static_cast<uint32_t>(py_post_data_blob_.size());
      uint8_t kind = cnt > bitmap_threshold ? 1 : 0;
      if (kind == 0) {
        for (uint32_t w = 0; w < n_words; ++w) {
          uint64_t bits = bm[w];
          while (bits) {
            uint32_t bit = 0;
            uint64_t tbits = bits;
            while ((tbits & 1ull) == 0) {
              tbits >>= 1;
              ++bit;
            }
            uint32_t id = (w << 6) + bit;
            if (id < n)
              AppendU32(&py_post_data_blob_, id);
            bits &= (bits - 1);
          }
        }
      } else {
        for (uint64_t w : bm)
          AppendU64(&py_post_data_blob_, w);
      }
      py_rec_entries.push_back(static_cast<uint8_t>(m));
      py_rec_entries.push_back(kind);
      AppendU16(&py_rec_entries, 0);
      AppendU32(&py_rec_entries, off);
      AppendU32(&py_rec_entries, cnt);
    }
  }
  py_rec_lookup[num_py] = static_cast<uint32_t>(py_rec_entries.size() / 12);
  for (uint32_t v : py_rec_lookup)
    AppendU32(&py_post_rec_blob_, v);
  py_post_rec_blob_.insert(py_post_rec_blob_.end(), py_rec_entries.begin(),
                           py_rec_entries.end());

  var_off_blob_.clear();
  for (uint32_t w : var_mask_)
    AppendU32(&var_off_blob_, w);
  for (uint32_t off : var_offsets_)
    AppendU32(&var_off_blob_, off);

  std::vector<uint8_t> kl;
  for (uint32_t v : key_lookup_)
    AppendU32(&kl, v);

  struct Section {
    uint32_t type;
    const std::vector<uint8_t>* data;
  };
  const std::vector<Section> sections = {
      {3, &chars_blob_},
      {1, &cp2id_},
      {12, &kl},
      {13, &key_rec_},
      {10, &tokens_blob_},
      {17, &tok_canon_},
      {18, &atomic_set_},
      {11, &py_blob_},
      {20, &py_char_blob_},
      {24, &py_post_rec_blob_},
      {25, &py_post_data_blob_},
      {6, &leaves_},
      {7, &atoms_},
      {19, &leaf_struct_},
      {21, &leaf_idx_},
      {22, &alt_off_blob_},
      {23, &alt_blob_},
      {14, &post_},
      {4, &cold_idx_},
      {9, &cold_},
      {15, &var_off_blob_},
      {16, &var_blob_},
      {2, &id2cp_},
  };

  const uint32_t header_size = 32;
  const uint32_t table_size = 24 * static_cast<uint32_t>(sections.size());
  uint64_t offset = header_size + table_size;
  std::vector<uint8_t> table;
  std::vector<std::pair<uint64_t, const std::vector<uint8_t>*>> blobs;
  for (const auto& sec : sections) {
    offset = (offset + 7) & ~static_cast<uint64_t>(7);
    AppendU32(&table, sec.type);
    AppendU32(&table, 0);
    AppendU64(&table, offset);
    AppendU64(&table, sec.data->size());
    blobs.emplace_back(offset, sec.data);
    offset += sec.data->size();
  }

  std::vector<uint8_t> header;
  header.push_back('I');
  header.push_back('D');
  header.push_back('S');
  header.push_back('5');
  AppendU16(&header, static_cast<uint16_t>(kIds5Version));
  // flags bit 0 (1): char id is pre-sorted by (-freq, cp)
  AppendU16(&header, 1);
  AppendU32(&header, kMaxCp);
  AppendU32(&header, n);
  AppendU32(&header, static_cast<uint32_t>(key_rec_.size() / 20));
  AppendU32(&header, static_cast<uint32_t>(sections.size()));
  AppendU32(&header, 0);
  AppendU32(&header, 0);

  std::ofstream out(options_.output, std::ios::binary | std::ios::trunc);
  if (!out)
    return false;
  out.write(reinterpret_cast<const char*>(header.data()), header.size());
  out.write(reinterpret_cast<const char*>(table.data()), table.size());
  uint64_t written = header.size() + table.size();
  for (const auto& blob : blobs) {
    while (written < blob.first) {
      out.put(0);
      ++written;
    }
    out.write(reinterpret_cast<const char*>(blob.second->data()),
              static_cast<std::streamsize>(blob.second->size()));
    written += blob.second->size();
  }
  out.flush();
  return out.good();
}

}  // namespace

std::string IdsDataSources::Describe() const {
  const fs::path* paths[] = {
      &babelstone,         &zitools_lv2,     &zitools_lv1,
      &equivalent_unified, &charset,         &variants,
      &excel_pinyin,       &pinyin_readings, &nfkd_compat};
  std::vector<std::string> parts;
  for (const auto* path : paths) {
    if (!path->empty())
      parts.push_back(path->string());
  }
  return Join(parts, ", ");
}

bool IsCurrentIdsDataFile(const fs::path& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in)
    return false;
  uint8_t buf[8] = {0};
  in.read(reinterpret_cast<char*>(buf), sizeof(buf));
  if (in.gcount() != static_cast<std::streamsize>(sizeof(buf)))
    return false;
  if (std::memcmp(buf, "IDS5", 4) != 0)
    return false;
  return buf[4] == 6 && buf[5] == 0;
}

IdsDataBuildResult BuildIdsData(const IdsDataBuildOptions& options) {
  IdsDataBuildResult result;
  std::map<std::string, PinyinEntry> pinyin;
  std::map<uint32_t, uint32_t> nfkd;
  if (!LoadPinyinTable(options.sources.pinyin_readings, &pinyin)) {
    result.error = "cannot load pinyin_readings.txt";
    return result;
  }
  if (!LoadNfkd(options.sources.nfkd_compat, &nfkd)) {
    result.error = "cannot load nfkd_compat.txt";
    return result;
  }
  // excel_sheet2_pinyin.json 的读音已合并进生成的 C++ 表。
  Builder builder(options, pinyin, nfkd);
  return builder.Run();
}

}  // namespace ids_reverse
