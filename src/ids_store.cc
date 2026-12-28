//
// ids_store.cc — IDS5 v6 单文件数据加载与寻址（mmap 惰性映射）。
//
#include "ids_store.h"

#include <algorithm>
#include <cstring>
#include <fstream>
#include <string>

#if !defined(_WIN32)
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#else
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

namespace ids_reverse {

const rime::hash_map<std::string, std::string>& CanonMap() {
  static const rime::hash_map<std::string, std::string> kMap = {
      {"氵", "⺡"}, {"水", "⺡"}, {"⺡", "⺡"}, {"氺", "⺡"}, {"灬", "⺣"},
      {"火", "⺣"}, {"⺣", "⺣"}, {"亻", "⺅"}, {"人", "⺅"}, {"𠆢", "⺅"},
      {"⺅", "⺅"}, {"扌", "龵"}, {"手", "龵"}, {"龵", "龵"}, {"忄", "⺖"},
      {"心", "⺖"}, {"⺖", "⺖"}, {"⺗", "⺖"}, {"⺼", "肉"}, {"月", "肉"},
      {"肉", "肉"}, {"⺝", "肉"}, {"艹", "⺾"}, {"艸", "⺾"}, {"⺾", "⺾"},
      {"⻀", "⺾"}, {"草", "⺾"}, {"礻", "⺬"}, {"示", "⺬"}, {"⺬", "⺬"},
      {"衤", "⺭"}, {"衣", "⺭"}, {"⺭", "⺭"}, {"𧘇", "⺭"}, {"釒", "⻐"},
      {"金", "⻐"}, {"钅", "⻐"}, {"⻐", "⻐"}, {"飠", "⻠"}, {"食", "⻠"},
      {"饣", "⻠"}, {"⻠", "⻠"}, {"⻡", "⻠"}, {"𩙿", "⻠"}, {"糹", "⺰"},
      {"糸", "⺰"}, {"纟", "⺰"}, {"⺰", "⺰"}, {"⺱", "⺰"}, {"丝", "⺰"},
      {"犭", "⺲"}, {"犬", "⺲"}, {"⺲", "⺲"}, {"辶", "⻌"}, {"辵", "⻌"},
      {"⻌", "⻌"}, {"⻍", "⻌"}, {"阝", "⻖"}, {"阜", "⻖"}, {"邑", "⻖"},
      {"⻖", "⻖"}, {"⻏", "⻖"}, {"雨", "雨"}, {"⻗", "雨"}, {"王", "⺩"},
      {"⺩", "⺩"}, {"𤣩", "⺩"}, {"玉", "⺩"}, {"⺆", "冂"}, {"冂", "冂"},
      {"攵", "⺙"}, {"攴", "⺙"}, {"⺙", "⺙"}, {"耂", "⺹"}, {"老", "⺹"},
      {"⺹", "⺹"}, {"足", "⻊"}, {"⻊", "⻊"}, {"𧾷", "⻊"}, {"四", "⺫"},
      {"罒", "⺫"}, {"网", "⺫"}, {"⺫", "⺫"}, {"竹", "⺮"}, {"⺮", "⺮"},
      {"𥫗", "⺮"}, {"刀", "⺉"}, {"刂", "⺉"}, {"⺈", "⺉"}, {"⺉", "⺉"},
      {"羊", "⺶"}, {"⺶", "⺶"}, {"⺷", "⺶"}, {"𦍌", "⺶"}, {"言", "讠"},
      {"讠", "讠"}, {"訁", "讠"}, {"号", "号"}, {"號", "号"}, {"牛", "牜"},
      {"牜", "牜"}, {"⺧", "牜"}, {"龍", "龙"}, {"龙", "龙"}, {"馬", "马"},
      {"马", "马"}, {"鳥", "鸟"}, {"鸟", "鸟"}, {"魚", "鱼"}, {"鱼", "鱼"},
      {"車", "车"}, {"车", "车"}, {"門", "门"}, {"门", "门"}, {"見", "见"},
      {"见", "见"}, {"貝", "贝"}, {"贝", "贝"}, {"頁", "页"}, {"页", "页"},
      {"風", "风"}, {"风", "风"}, {"飛", "飞"}, {"飞", "飞"}, {"黽", "黾"},
      {"黾", "黾"}, {"齊", "齐"}, {"齊", "齐"}, {"齐", "齐"}, {"齒", "齿"},
      {"齿", "齿"}, {"長", "长"}, {"⻑", "长"}, {"长", "长"}, {"亦", "亦"},
      {"𰁜", "亦"}, {"撇", "㇒"}, {"丿", "㇒"}, {"㇒", "㇒"}, {"横", "㇐"},
      {"一", "㇐"}, {"㇐", "㇐"}, {"竖", "㇑"}, {"丨", "㇑"}, {"㇑", "㇑"},
      {"点", "㇔"}, {"丶", "㇔"}, {"㇔", "㇔"}, {"捺", "㇏"}, {"乀", "㇏"},
      {"乁", "㇏"}, {"㇏", "㇏"}, {"提", "㇀"}, {"㇀", "㇀"}, {"折", "乛"},
      {"乛", "乛"}, {"钩", "亅"}, {"鉤", "亅"}, {"亅", "亅"},
  };
  return kMap;
}

std::string Canon(const std::string& c) {
  if (c.empty())
    return c;
  if (c[0] == '{' && c[c.size() - 1] == '}') {
    std::string inner = c.substr(1, c.size() - 2);
    auto it = CanonMap().find(inner);
    return it != CanonMap().end() ? it->second : inner;
  }
  auto it = CanonMap().find(c);
  return it != CanonMap().end() ? it->second : c;
}

const rime::hash_map<std::string, int>& BlockAliasMap() {
  static const rime::hash_map<std::string, int> kMap = {
      {"基本", 0},      {"基本区", 0},      {"basic", 0},     {"base", 0},
      {"cjk", 0},       {"扩a", 1},         {"exta", 1},      {"ext-a", 1},
      {"a", 1},         {"扩b", 2},         {"extb", 2},      {"ext-b", 2},
      {"b", 2},         {"扩c", 3},         {"extc", 3},      {"ext-c", 3},
      {"c", 3},         {"扩d", 4},         {"extd", 4},      {"ext-d", 4},
      {"d", 4},         {"扩e", 5},         {"exte", 5},      {"ext-e", 5},
      {"e", 5},         {"扩f", 6},         {"extf", 6},      {"ext-f", 6},
      {"f", 6},         {"扩g", 7},         {"extg", 7},      {"ext-g", 7},
      {"g", 7},         {"扩h", 8},         {"exth", 8},      {"ext-h", 8},
      {"h", 8},         {"扩i", 9},         {"exti", 9},      {"ext-i", 9},
      {"i", 9},         {"扩j", 10},        {"extj", 10},     {"ext-j", 10},
      {"j", 10},        {"兼容区", 11},     {"兼容", 11},     {"compat", 11},
      {"兼容补充", 12}, {"compat-sup", 12}, {"部首补充", 13}, {"rad-sup", 13},
      {"康熙部首", 14}, {"kangxi", 14},     {"笔画", 15},     {"strokes", 15},
  };
  return kMap;
}

// ---------------------------------------------------------------------------
// MappedFile：POSIX mmap / Windows MapViewOfFile 零拷贝只读映射。
// ---------------------------------------------------------------------------

struct IdsStore::MappedFile {
  const uint8_t* data = nullptr;
  size_t size = 0;
#if !defined(_WIN32)
  int fd = -1;
  void* addr = nullptr;
  ~MappedFile() {
    if (addr)
      ::munmap(addr, size);
    if (fd >= 0)
      ::close(fd);
  }
#else
  HANDLE file = INVALID_HANDLE_VALUE;
  HANDLE mapping = nullptr;
  void* addr = nullptr;
  ~MappedFile() {
    if (addr)
      ::UnmapViewOfFile(addr);
    if (mapping)
      ::CloseHandle(mapping);
    if (file != INVALID_HANDLE_VALUE)
      ::CloseHandle(file);
  }
#endif
};

namespace {

inline uint64_t Rd64(const uint8_t* p) {
  return static_cast<uint64_t>(Rd32(p)) |
         (static_cast<uint64_t>(Rd32(p + 4)) << 32);
}

std::string ToLowerAscii(const std::string& s) {
  std::string r = s;
  for (auto& ch : r) {
    if (ch >= 'A' && ch <= 'Z')
      ch = static_cast<char>(ch + 32);
  }
  return r;
}

bool IsTonedPinyinKey(const std::string& s) {
  if (s.size() < 2)
    return false;
  for (size_t i = 0; i + 1 < s.size(); ++i) {
    if (s[i] < 'a' || s[i] > 'z')
      return false;
  }
  return s.back() >= '1' && s.back() <= '5';
}

void Trim(std::string* s) {
  size_t b = 0, e = s->size();
  while (b < e && (s->at(b) == ' ' || s->at(b) == '\t' || s->at(b) == '\r'))
    ++b;
  while (e > b && (s->at(e - 1) == ' ' || s->at(e - 1) == '\t' ||
                   s->at(e - 1) == '\r' || s->at(e - 1) == '\n'))
    --e;
  *s = s->substr(b, e - b);
}

}  // namespace

IdsStore& IdsStore::Instance() {
  static IdsStore kInstance;
  return kInstance;
}

IdsStore::~IdsStore() = default;

bool IdsStore::Parse() {
  if (size_ < 32)
    return false;
  uint16_t ver = Rd16(base_ + 4);
  if (std::memcmp(base_, "IDS5", 4) == 0 && ver == 6) {
    version_ = 6;
  } else {
    return false;
  }
  flags_ = Rd16(base_ + 6);
  max_cp_ = Rd32(base_ + 8);
  num_chars_ = Rd32(base_ + 12);
  uint32_t nkeys = Rd32(base_ + 16);
  uint32_t nsec = Rd32(base_ + 20);
  const uint8_t* st = base_ + 32;
  if (size_ < 32 + static_cast<size_t>(nsec) * 24)
    return false;

  const uint8_t* tokens_sec = nullptr;
  uint64_t tokens_len = 0;
  const uint8_t* py_sec = nullptr;
  uint64_t py_len = 0;
  const uint8_t* pychar_sec = nullptr;
  uint64_t pychar_len = 0;
  const uint8_t* keyrec_sec = nullptr;
  uint64_t keyrec_len = 0;
  const uint8_t* atomset_sec = nullptr;
  uint64_t atomset_len = 0;
  const uint8_t* leaf_struct_sec = nullptr;
  uint64_t leaf_struct_len = 0;
  const uint8_t* leaf_idx_sec = nullptr;
  uint64_t leaf_idx_len = 0;
  const uint8_t* alt_off_sec = nullptr;
  uint64_t alt_off_len = 0;
  const uint8_t* alt_data_sec = nullptr;
  uint64_t alt_data_len = 0;
  const uint8_t* py_post_rec_sec = nullptr;
  uint64_t py_post_rec_len = 0;
  const uint8_t* py_post_data_sec = nullptr;
  uint64_t py_post_data_len = 0;
  uint64_t var_off_len = 0;

  for (uint32_t i = 0; i < nsec; ++i) {
    const uint8_t* e = st + static_cast<size_t>(i) * 24;
    uint32_t type = Rd32(e);
    uint64_t off = Rd64(e + 8);
    uint64_t len = Rd64(e + 16);
    if (off + len > size_ || off > size_)
      return false;
    const uint8_t* p = base_ + off;
    switch (type) {
      case kSecCp2Id:
        cp2id_ = reinterpret_cast<const uint32_t*>(p);
        break;
      case kSecId2Cp:
        id2cp_ = reinterpret_cast<const uint32_t*>(p);
        break;
      case kSecHot:
        hot_ = reinterpret_cast<const HotRec*>(p);
        break;
      case kSecColdIdx:
        cold_idx_ = reinterpret_cast<const ColdIdxRec*>(p);
        break;
      case kSecLeaves:
        leaves_ = p;
        break;
      case kSecAtoms:
        atoms_ = p;
        break;
      case kSecCold:
        cold_ = p;
        break;
      case kSecTokens:
        tokens_sec = p;
        tokens_len = len;
        break;
      case kSecPy:
        py_sec = p;
        py_len = len;
        break;
      case kSecPyChar:
        pychar_sec = p;
        pychar_len = len;
        break;
      case kSecKeyLookup:
        key_lookup_ = reinterpret_cast<const uint32_t*>(p);
        break;
      case kSecKeyRec:
        keyrec_sec = p;
        keyrec_len = len;
        break;
      case kSecPost:
        post_ = p;
        break;
      case kSecVarOff:
        var_mask_ = reinterpret_cast<const uint32_t*>(p);
        var_off_len = len;
        break;
      case kSecVar:
        var_ = p;
        break;
      case kSecTokCanon:
        tok_canon_ = reinterpret_cast<const uint16_t*>(p);
        break;
      case kSecAtomicSet:
        atomset_sec = p;
        atomset_len = len;
        break;
      case kSecLeafStruct:
        leaf_struct_sec = p;
        leaf_struct_len = len;
        break;
      case kSecLeafIdx:
        leaf_idx_sec = p;
        leaf_idx_len = len;
        break;
      case kSecAltOff:
        alt_off_sec = p;
        alt_off_len = len;
        break;
      case kSecAltData:
        alt_data_sec = p;
        alt_data_len = len;
        break;
      case kSecPyPostRec:
        py_post_rec_sec = p;
        py_post_rec_len = len;
        break;
      case kSecPyPostData:
        py_post_data_sec = p;
        py_post_data_len = len;
        break;
      default:
        break;
    }
  }
  if (!cp2id_ || !id2cp_ || !hot_ || !cold_idx_ || !leaves_ || !atoms_ ||
      !cold_ || !post_ || !key_lookup_ || !tokens_sec || !py_sec ||
      !pychar_sec || !keyrec_sec || !leaf_struct_sec || !tok_canon_)
    return false;

  // VAR_OFF: u32 mask[N/32] + u32 offsets[present_count]
  if (var_mask_) {
    var_mask_words_ = (num_chars_ + 31) / 32;
    if (var_off_len < static_cast<uint64_t>(var_mask_words_) * 4)
      return false;
    var_off_ = var_mask_ + var_mask_words_;
  }

  // LEAF_STRUCT: u32 count + count * {u32 hash, u32 id}
  if (leaf_struct_len < 4)
    return false;
  leaf_struct_ = leaf_struct_sec;
  leaf_struct_count_ = Rd32(leaf_struct_sec);
  if (4 + static_cast<uint64_t>(leaf_struct_count_) * 8 > leaf_struct_len)
    return false;
  if (leaf_struct_count_ < num_chars_)
    return false;
  if (leaf_idx_sec && leaf_idx_len == 8192ULL * 8ULL + 4096ULL * 8ULL) {
    leaf_idx_filt_ = reinterpret_cast<const uint64_t*>(leaf_idx_sec);
    leaf_idx_blo_ = reinterpret_cast<const uint32_t*>(leaf_idx_sec + 8192 * 8);
    leaf_idx_bhi_ = leaf_idx_blo_ + 4096;
  }
  if (alt_off_sec && alt_data_sec && alt_data_len > 0) {
    alt_mask_words_ = (num_chars_ + 31) / 32;
    if (alt_off_len >= static_cast<uint64_t>(alt_mask_words_) * 4) {
      alt_mask_ = reinterpret_cast<const uint32_t*>(alt_off_sec);
      alt_off_ = alt_mask_ + alt_mask_words_;
      alt_data_ = alt_data_sec;
      alt_prefix_.assign(alt_mask_words_ + 1, 0);
      uint32_t sum = 0;
      for (uint32_t wi = 0; wi < alt_mask_words_; ++wi) {
        sum += Popcount32(alt_mask_[wi]);
        alt_prefix_[wi + 1] = sum;
      }
    }
  }

  // TOKENS：直接把 string_view 指向 mmap 区域，零堆字符串分配。
  {
    const uint8_t* p = tokens_sec;
    const uint8_t* end = tokens_sec + tokens_len;
    if (p + 2 > end)
      return false;
    num_tokens_ = Rd16(p);
    p += 2;
    token_sv_.reserve(num_tokens_);
    token_cp_.reserve(num_tokens_);
    token_index_.reserve(num_tokens_);
    for (uint16_t t = 0; t < num_tokens_; ++t) {
      if (p + 2 > end)
        return false;
      uint16_t len = Rd16(p);
      p += 2;
      if (p + len + 4 > end)
        return false;
      std::string_view sv(reinterpret_cast<const char*>(p), len);
      p += len;
      uint32_t cp = Rd32(p);
      p += 4;
      token_index_.emplace(sv, t);
      token_sv_.push_back(sv);
      token_cp_.push_back(cp);
    }
  }

  // PY
  std::vector<std::string> py_names;
  {
    const uint8_t* p = py_sec;
    const uint8_t* end = py_sec + py_len;
    if (p + 2 > end)
      return false;
    uint16_t np = Rd16(p);
    p += 2;
    py_names.reserve(np);
    for (uint16_t k = 0; k < np; ++k) {
      if (p + 2 > end)
        return false;
      uint16_t len = Rd16(p);
      p += 2;
      if (p + len + 2 > end)
        return false;
      std::string py(reinterpret_cast<const char*>(p), len);
      p += len;
      uint16_t m = Rd16(p);
      p += 2;
      if (p + static_cast<size_t>(m) * 2 > end)
        return false;
      std::vector<uint16_t> ids;
      ids.reserve(m);
      for (uint16_t j = 0; j < m; ++j) {
        ids.push_back(Rd16(p));
        p += 2;
      }
      valid_pinyins_.insert(py);
      py_names.push_back(py);
      py_map_[std::move(py)] = std::move(ids);
    }
  }

  // PY_POST（IDS5 v6 可选快速部件拼音倒排索引）
  if (py_post_rec_sec && py_post_data_sec && py_post_rec_len >= 4) {
    uint16_t npy = Rd16(py_post_rec_sec);
    uint64_t lookup_bytes = static_cast<uint64_t>(npy + 1) * 4;
    if (npy == py_names.size() && py_post_rec_len >= 4 + lookup_bytes) {
      const uint32_t* py_lookup =
          reinterpret_cast<const uint32_t*>(py_post_rec_sec + 4);
      const uint32_t total_entries = py_lookup[npy];
      const uint8_t* rec_base = py_post_rec_sec + 4 + lookup_bytes;
      if (4 + lookup_bytes + static_cast<uint64_t>(total_entries) * 12 <=
          py_post_rec_len) {
        py_post_data_ = py_post_data_sec;
        py_post_entries_.reserve(total_entries);
        for (uint32_t i = 0; i < total_entries; ++i) {
          const uint8_t* q = rec_base + static_cast<size_t>(i) * 12;
          KeyRec rec;
          rec.mult = q[0];
          rec.entry.kind = q[1];
          rec.entry.head_off = 0;
          rec.entry.head_cnt = 0;
          rec.entry.full_off = Rd32(q + 4);
          rec.entry.full_cnt = Rd32(q + 8);
          py_post_entries_.push_back(rec);
        }
        py_post_ranges_.reserve(npy);
        for (uint16_t p_i = 0; p_i < npy; ++p_i) {
          py_post_ranges_[py_names[p_i]] = {py_lookup[p_i], py_lookup[p_i + 1]};
        }
      }
    }
  }

  // PY_CHAR：记录段指针，在首次 O 模式拼音查字时按需解包。
  pychar_sec_ = pychar_sec;
  pychar_len_ = pychar_len;

  // KEY_REC
  key_entries_.reserve(nkeys);
  {
    const uint8_t* p = keyrec_sec;
    const uint8_t* end = keyrec_sec + keyrec_len;
    while (p + 20 <= end) {
      KeyRec rec;
      rec.mult = p[0];
      rec.entry.kind = p[1];
      rec.entry.head_off = Rd32(p + 4);
      rec.entry.head_cnt = Rd32(p + 8);
      rec.entry.full_off = Rd32(p + 12);
      rec.entry.full_cnt = Rd32(p + 16);
      key_entries_.push_back(rec);
      p += 20;
    }
    if (static_cast<uint32_t>(key_entries_.size()) != nkeys)
      return false;
  }

  // ATOMIC_SET
  if (atomset_sec) {
    const uint8_t* p = atomset_sec;
    const uint8_t* end = atomset_sec + atomset_len;
    if (p + 2 <= end) {
      uint16_t n = Rd16(p);
      p += 2;
      if (p + static_cast<size_t>(n) * 2 <= end) {
        for (uint16_t i = 0; i < n; ++i) {
          atomic_tokens_.insert(Rd16(p));
          p += 2;
        }
      }
    }
  }

  return true;
}

void IdsStore::EnsurePyCharParsed() const {
  std::call_once(py_char_once_, [this]() {
    if (!pychar_sec_ || pychar_len_ < 2)
      return;
    const uint8_t* p = pychar_sec_;
    const uint8_t* end = pychar_sec_ + pychar_len_;
    uint16_t np = Rd16(p);
    p += 2;
    for (uint16_t k = 0; k < np; ++k) {
      if (p + 2 > end)
        return;
      uint16_t len = Rd16(p);
      p += 2;
      if (p + len + 2 > end)
        return;
      std::string py(reinterpret_cast<const char*>(p), len);
      p += len;
      uint16_t m = Rd16(p);
      p += 2;
      if (p + static_cast<size_t>(m) * 4 > end)
        return;
      std::vector<uint32_t> ids;
      ids.reserve(m);
      for (uint16_t j = 0; j < m; ++j) {
        ids.push_back(Rd32(p));
        p += 4;
      }
      py_char_map_.emplace(std::move(py), std::move(ids));
    }
  });
}

const std::map<std::string, std::vector<uint32_t>>& IdsStore::py_char_map()
    const {
  EnsurePyCharParsed();
  return py_char_map_;
}

std::shared_ptr<const std::vector<uint64_t>> IdsStore::GetAllowedWords(
    const rime::hash_set<int>& disabled_blocks) const {
  uint32_t mask = 0;
  for (int b : disabled_blocks) {
    if (b >= 0 && b < 32)
      mask |= (1u << b);
  }
  std::lock_guard<std::mutex> lock(cache_mutex_);
  auto it = allowed_words_cache_.find(mask);
  if (it != allowed_words_cache_.end())
    return it->second;
  const uint32_t words = word_count();
  auto out = std::make_shared<std::vector<uint64_t>>(words, 0ULL);
  for (uint32_t id = 0; id < num_chars_; ++id) {
    uint8_t blk = hot_[id].block;
    if (blk < 32 && (mask & (1u << blk)))
      continue;
    (*out)[id >> 6] |= (1ULL << (id & 63));
  }
  allowed_words_cache_[mask] = out;
  return out;
}

void IdsStore::LookupSortedLeafStructure(const uint16_t* want,
                                         size_t want_n,
                                         std::vector<uint32_t>* out,
                                         std::vector<uint16_t>* got_buf,
                                         std::vector<uint32_t>* alt_out) const {
  if (want_n == 0 || !leaf_struct_ || leaf_struct_count_ == 0 || !out)
    return;
  uint32_t hash = LeafStructHash(want, want_n);
  uint32_t lo = 0;
  uint32_t hi = leaf_struct_count_;
  if (leaf_idx_filt_) {
    uint32_t slot = (hash ^ (hash >> 13)) & 0x7FFFFu;
    if (((leaf_idx_filt_[slot >> 6] >> (slot & 63)) & 1ULL) == 0)
      return;
    uint32_t bucket = hash >> 20;
    uint32_t blo = leaf_idx_blo_[bucket];
    if (blo == 0xFFFFFFFFu)
      return;
    lo = blo;
    hi = leaf_idx_bhi_[bucket];
  }
  while (lo < hi) {
    uint32_t mid = lo + (hi - lo) / 2;
    if (LeafStructHashAt(mid) < hash)
      lo = mid + 1;
    else
      hi = mid;
  }

  auto matches_sorted = [&](const uint16_t* tokens, uint16_t n) {
    if (n != want_n)
      return false;
    got_buf->clear();
    got_buf->reserve(n);
    for (uint16_t j = 0; j < n; ++j)
      got_buf->push_back(CanonToken(tokens[j]));
    std::sort(got_buf->begin(), got_buf->end());
    return got_buf->size() == want_n &&
           std::equal(got_buf->begin(), got_buf->end(), want);
  };

  for (uint32_t i = lo; i < leaf_struct_count_; ++i) {
    if (LeafStructHashAt(i) != hash)
      break;
    uint32_t id = LeafStructIdAt(i);
    const uint16_t* leaves = nullptr;
    uint16_t n = 0;
    Leaves(id, &leaves, &n);
    if (matches_sorted(leaves, n)) {
      out->push_back(id);
      continue;
    }
    if (HasAltTrees(id)) {
      bool alt_hit = false;
      ForEachAltTree(id, [&](const uint16_t* alt_leaves, uint16_t alt_n,
                             const uint16_t*, uint16_t) {
        if (matches_sorted(alt_leaves, alt_n)) {
          alt_hit = true;
          return false;
        }
        return true;
      });
      if (alt_hit)
        (alt_out ? alt_out : out)->push_back(id);
    }
  }
}

std::vector<uint32_t> IdsStore::LookupLeafStructure(
    const std::vector<uint16_t>& tokens) const {
  std::vector<uint32_t> out;
  if (tokens.empty() || !leaf_struct_ || leaf_struct_count_ == 0)
    return out;

  std::vector<uint16_t> want;
  want.reserve(tokens.size());
  for (uint16_t t : tokens)
    want.push_back(CanonToken(t));
  std::sort(want.begin(), want.end());
  std::vector<uint16_t> got_buf;
  LookupSortedLeafStructure(want.data(), want.size(), &out, &got_buf);
  return out;
}

void IdsStore::LookupLeafStructureSplit(const std::vector<uint16_t>& tokens,
                                        std::vector<uint32_t>* primary_out,
                                        std::vector<uint32_t>* alt_out) const {
  if (!primary_out || tokens.empty() || !leaf_struct_ ||
      leaf_struct_count_ == 0)
    return;
  std::vector<uint16_t> want;
  want.reserve(tokens.size());
  for (uint16_t t : tokens)
    want.push_back(CanonToken(t));
  std::sort(want.begin(), want.end());
  std::vector<uint16_t> got_buf;
  LookupSortedLeafStructure(want.data(), want.size(), primary_out, &got_buf,
                            alt_out);
}

bool IdsStore::SmallContains(const uint8_t* base,
                             const KeyEntry& e,
                             uint32_t id) const {
  const uint8_t* p = base ? base : post_;
  const uint32_t* a = reinterpret_cast<const uint32_t*>(p + e.full_off);
  return std::binary_search(a, a + e.full_cnt, id);
}

const KeyEntry* IdsStore::FindPyPost(const std::string& py, int mult) const {
  if (!py_post_data_)
    return nullptr;
  auto it = py_post_ranges_.find(py);
  if (it == py_post_ranges_.end())
    return nullptr;
  for (uint32_t i = it->second.first; i < it->second.second; ++i) {
    if (py_post_entries_[i].mult == mult)
      return &py_post_entries_[i].entry;
  }
  return nullptr;
}

std::vector<uint32_t> IdsStore::RelatedVariants(uint32_t id) const {
  std::vector<uint32_t> result;
  if (id >= num_chars_)
    return result;
  const uint32_t* variants = nullptr;
  uint16_t n = 0;
  Variants(id, &variants, &n);
  for (uint16_t i = 0; i < n; ++i) {
    if (variants[i] != id)
      result.push_back(variants[i]);
  }

  {
    std::lock_guard<std::mutex> lock(variant_reverse_mutex_);
    if (!variant_reverse_ready_ && var_mask_ && var_off_ && var_) {
      for (uint32_t word = 0; word < var_mask_words_; ++word) {
        uint32_t bits = var_mask_[word];
        while (bits) {
          uint32_t bit = 0;
          while (((bits >> bit) & 1u) == 0)
            ++bit;
          bits &= bits - 1;
          uint32_t source = word * 32 + bit;
          if (source >= num_chars_)
            continue;
          const uint32_t* outgoing = nullptr;
          uint16_t count = 0;
          Variants(source, &outgoing, &count);
          for (uint16_t i = 0; i < count; ++i) {
            if (outgoing[i] != source)
              variant_reverse_[outgoing[i]].push_back(source);
          }
        }
      }
      variant_reverse_ready_ = true;
    }
  }

  auto it = variant_reverse_.find(id);
  if (it != variant_reverse_.end()) {
    for (uint32_t source : it->second) {
      if (source != id &&
          std::find(result.begin(), result.end(), source) == result.end())
        result.push_back(source);
    }
  }
  return result;
}

bool IdsStore::Load(const fs::path& data_path, const fs::path& custom_path) {
  if (loaded_)
    return true;

  auto file = std::make_shared<MappedFile>();
#if !defined(_WIN32)
  file->fd = ::open(data_path.c_str(), O_RDONLY);
  if (file->fd < 0)
    return false;
  struct stat sb;
  if (::fstat(file->fd, &sb) != 0 || sb.st_size <= 0) {
    ::close(file->fd);
    return false;
  }
  file->size = static_cast<size_t>(sb.st_size);
  file->addr = ::mmap(nullptr, file->size, PROT_READ, MAP_PRIVATE, file->fd, 0);
  if (file->addr == MAP_FAILED) {
    file->addr = nullptr;
    ::close(file->fd);
    return false;
  }
  file->data = static_cast<const uint8_t*>(file->addr);
#else
  file->file =
      ::CreateFileW(data_path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file->file == INVALID_HANDLE_VALUE)
    return false;
  LARGE_INTEGER li{};
  if (!::GetFileSizeEx(file->file, &li) || li.QuadPart <= 0)
    return false;
  file->size = static_cast<size_t>(li.QuadPart);
  file->mapping =
      ::CreateFileMappingW(file->file, nullptr, PAGE_READONLY, 0, 0, nullptr);
  if (!file->mapping)
    return false;
  file->addr = ::MapViewOfFile(file->mapping, FILE_MAP_READ, 0, 0, 0);
  if (!file->addr)
    return false;
  file->data = static_cast<const uint8_t*>(file->addr);
#endif

  file_ = file;
  base_ = file->data;
  size_ = file->size;

  if (!Parse()) {
    file_.reset();
    base_ = nullptr;
    size_ = 0;
    return false;
  }
  if (!custom_path.empty())
    ApplyCustomRules(custom_path);
  loaded_ = true;
  return true;
}

void IdsStore::ApplyCustomRules(const fs::path& path) {
  std::ifstream in(path);
  if (!in)
    return;

  auto add_token_pair = [&](std::vector<uint16_t>* v, const std::string& comp) {
    uint16_t t;
    if (FindToken(comp, &t) && std::find(v->begin(), v->end(), t) == v->end())
      v->push_back(t);
    std::string c = Canon(comp);
    if (c != comp && FindToken(c, &t) &&
        std::find(v->begin(), v->end(), t) == v->end())
      v->push_back(t);
  };
  auto remove_token_pair = [&](std::vector<uint16_t>* v,
                               const std::string& comp) {
    uint16_t t;
    if (FindToken(comp, &t))
      v->erase(std::remove(v->begin(), v->end(), t), v->end());
    std::string c = Canon(comp);
    if (c != comp && FindToken(c, &t))
      v->erase(std::remove(v->begin(), v->end(), t), v->end());
  };

  std::string line;
  while (std::getline(in, line)) {
    size_t hash = line.find('#');
    if (hash != std::string::npos)
      line.erase(hash);
    Trim(&line);
    if (line.empty())
      continue;
    std::vector<std::string> tokens;
    size_t i = 0;
    while (i < line.size()) {
      while (i < line.size() && (line[i] == ' ' || line[i] == '\t'))
        ++i;
      size_t j = i;
      while (j < line.size() && line[j] != ' ' && line[j] != '\t')
        ++j;
      if (j > i)
        tokens.push_back(line.substr(i, j - i));
      i = j;
    }
    if (tokens.size() >= 2 &&
        (tokens[0] == "-block" || tokens[0] == "-区" || tokens[0] == "-分区")) {
      for (size_t k = 1; k < tokens.size(); ++k) {
        auto it = BlockAliasMap().find(ToLowerAscii(tokens[k]));
        if (it != BlockAliasMap().end())
          custom_disabled_blocks_.insert(it->second);
      }
    } else if (tokens.size() == 1 && !tokens[0].empty() &&
               tokens[0][0] == '-') {
      std::string del_py = ToLowerAscii(tokens[0].substr(1));
      if (!IsTonedPinyinKey(del_py)) {
        LOG(WARNING) << "ids_reverse: custom pinyin must use tone digit 1-5: "
                     << tokens[0];
        continue;
      }
      py_map_.erase(del_py);
      valid_pinyins_.erase(del_py);
      py_post_ranges_.erase(del_py);
    } else if (tokens.size() >= 2) {
      const std::string& comp = tokens[0];
      bool has_del = false;
      bool has_override = false;
      for (size_t k = 1; k < tokens.size(); ++k) {
        if (tokens[k].empty())
          continue;
        if (tokens[k][0] == '-')
          has_del = true;
        else if (tokens[k][0] == '=')
          has_override = true;
      }
      if (has_del) {
        for (size_t k = 1; k < tokens.size(); ++k) {
          if (!tokens[k].empty() && tokens[k][0] == '-') {
            std::string del_py = ToLowerAscii(tokens[k].substr(1));
            if (!IsTonedPinyinKey(del_py)) {
              LOG(WARNING) << "ids_reverse: custom pinyin must use tone digit "
                              "1-5: "
                           << tokens[k];
              continue;
            }
            py_post_ranges_.erase(del_py);
            auto it = py_map_.find(del_py);
            if (it != py_map_.end()) {
              remove_token_pair(&it->second, comp);
              if (it->second.empty())
                py_map_.erase(it);
            }
          }
        }
      } else if (has_override) {
        for (auto& kv : py_map_) {
          const size_t before = kv.second.size();
          remove_token_pair(&kv.second, comp);
          if (kv.second.size() != before)
            py_post_ranges_.erase(kv.first);
        }
        for (size_t k = 1; k < tokens.size(); ++k) {
          std::string py =
              (tokens[k][0] == '=') ? tokens[k].substr(1) : tokens[k];
          py = ToLowerAscii(py);
          if (!IsTonedPinyinKey(py)) {
            if (!py.empty())
              LOG(WARNING) << "ids_reverse: custom pinyin must use tone digit "
                              "1-5: "
                           << py;
            continue;
          }
          py_post_ranges_.erase(py);
          add_token_pair(&py_map_[py], comp);
          valid_pinyins_.insert(py);
        }
      } else {
        for (size_t k = 1; k < tokens.size(); ++k) {
          std::string py = ToLowerAscii(tokens[k]);
          if (!IsTonedPinyinKey(py)) {
            LOG(WARNING) << "ids_reverse: custom pinyin must use tone digit "
                            "1-5: "
                         << tokens[k];
            continue;
          }
          py_post_ranges_.erase(py);
          add_token_pair(&py_map_[py], comp);
          valid_pinyins_.insert(py);
        }
      }
    }
  }
  in.close();
}

}  // namespace ids_reverse
