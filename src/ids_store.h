//
// ids_store.h — ids_reverse 插件数据层。
// 加载 IDS5 v6 单文件（mmap 惰性映射），提供稠密 id / 热字段 / 整数部件匹配。
//
#ifndef RIME_IDS_REVERSE_IDS_STORE_H_
#define RIME_IDS_REVERSE_IDS_STORE_H_

#include <cstdint>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

#include <rime/common.h>

namespace ids_reverse {

namespace fs = std::filesystem;

// 偏旁等价归一表（与生成脚本的 C2 表完全一致）。
const rime::hash_map<std::string, std::string>& CanonMap();
std::string Canon(const std::string& c);

// 区块别名表。
const rime::hash_map<std::string, int>& BlockAliasMap();

constexpr uint16_t kNoToken = 0xFFFF;
constexpr uint32_t kInvalidId = 0xFFFFFFFF;

// IDS5 v6 section type ids（必须与 generate_data_v6.py 一致）。
enum SectionType {
  kSecCp2Id = 1,
  kSecId2Cp = 2,
  kSecHot = 3,
  kSecColdIdx = 4,
  kSecAlts = 5,  // reserved (IDS5 v6)
  kSecLeaves = 6,
  kSecAtoms = 7,
  kSecCompSet = 8,  // reserved (IDS5 v6)
  kSecCold = 9,
  kSecTokens = 10,
  kSecPy = 11,
  kSecKeyLookup = 12,
  kSecKeyRec = 13,
  kSecPost = 14,
  kSecVarOff = 15,
  kSecVar = 16,
  kSecTokCanon = 17,
  kSecAtomicSet = 18,
  kSecLeafStruct = 19,
  kSecPyChar = 20,
  kSecLeafIdx = 21,
  kSecAltOff = 22,
  kSecAltData = 23,
  kSecPyPostRec = 24,
  kSecPyPostData = 25,
};

constexpr uint16_t kFlagIdSortedByFreq = 1;

// 顶层部件多重集精确匹配的排序加分与分块保底分数。
// 严格词典序：主拆法精确顺序 > 主拆法精确结构 > 主拆法其他精确
//           > 兼容拆法精确顺序 > 兼容拆法精确结构 > 兼容拆法其他
//           > 超集命中（少多余 > 顺序贴合 > 分区常见度）> 缺失命中。
constexpr int64_t kExactBase = 100000000;
constexpr int64_t kExactBlock0Bonus = 300000;
constexpr int64_t kExactBlock1Bonus = 150000;
constexpr int64_t kExactStructureBonus = 10000000;
constexpr int64_t kExactStructureFloor = 110000000;

inline int64_t ExactBlockBonus(int block) {
  if (block == 0)
    return kExactBlock0Bonus;
  if (block == 1)
    return kExactBlock1Bonus;
  return 0;
}

inline int64_t BoostExactStructureScore(int64_t score, int block = 2) {
  int64_t floor = kExactBase + ExactBlockBonus(block) + kExactStructureBonus;
  score += kExactStructureBonus;
  return score < floor ? floor : score;
}

// 顶层 IDS 顺序也完全一致的候选再提一档，
// 例如 Idingkou -> 丁+口 -> 可 排在 口+丁 -> 叮 前面。
constexpr int64_t kExactOrderBonus = 20000000;
constexpr int64_t kExactOrderFloor = 120000000;

inline int64_t BoostExactOrderScore(int64_t score, int block = 2) {
  int64_t floor = kExactBase + ExactBlockBonus(block) + kExactOrderBonus;
  score += kExactOrderBonus;
  return score < floor ? floor : score;
}

// 兼容拆法（ALT_TREES）精确匹配分数档位：严格低于所有主拆法精确层。
constexpr int64_t kExactAltPenalty = 40000000;
constexpr int64_t kExactAltStructureBonus = 5000000;
constexpr int64_t kExactAltOrderBonus = 10000000;

inline int64_t BoostAltExactStructureScore(int64_t score, int block = 2) {
  int64_t floor = kExactBase + ExactBlockBonus(block) - kExactAltPenalty +
                  kExactAltStructureBonus;
  score += kExactAltStructureBonus;
  return score < floor ? floor : score;
}

inline int64_t BoostAltExactOrderScore(int64_t score, int block = 2) {
  int64_t floor = kExactBase + ExactBlockBonus(block) - kExactAltPenalty +
                  kExactAltOrderBonus;
  score += kExactAltOrderBonus;
  return score < floor ? floor : score;
}

inline uint32_t LeafStructHash(const uint16_t* tokens, size_t n) {
  uint32_t h = 2166136261u;
  auto mix = [&h](uint8_t v) {
    h ^= v;
    h *= 16777619u;
  };
  mix(static_cast<uint8_t>(n & 0xFF));
  mix(static_cast<uint8_t>((n >> 8) & 0xFF));
  for (size_t i = 0; i < n; ++i) {
    uint16_t t = tokens[i];
    mix(static_cast<uint8_t>(t & 0xFF));
    mix(static_cast<uint8_t>((t >> 8) & 0xFF));
  }
  return h;
}

// 每字热记录（16 字节）：按 id 直索引。
struct HotRec {
  uint32_t freq = 0;
  uint16_t char_token = kNoToken;
  uint8_t depth = 0;
  uint8_t block = 0;
  uint32_t leaf_off = 0;
  uint32_t atom_off = 0;
};
static_assert(sizeof(HotRec) == 16, "HotRec must match IDS5 v6 CharRec");

struct ColdIdxRec {
  uint32_t cold_off = 0;
};
static_assert(sizeof(ColdIdxRec) == 4, "ColdIdxRec must match IDS5 v6");

struct KeyEntry {
  uint32_t head_off = 0;  // POST 区字节偏移
  uint32_t head_cnt = 0;
  uint32_t full_off = 0;  // POST 区字节偏移
  uint32_t full_cnt = 0;
  uint8_t kind = 0;  // 0 = 升序 u32 数组; 1 = 位图
};

struct KeyRec {
  uint8_t mult = 1;
  KeyEntry entry;
};

// 小端读取（未对齐安全）。
inline uint16_t Rd16(const uint8_t* p) {
  return static_cast<uint16_t>(p[0] | (p[1] << 8));
}
inline uint32_t Rd32(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

inline uint32_t Popcount32(uint32_t x) {
  x = x - ((x >> 1) & 0x55555555u);
  x = (x & 0x33333333u) + ((x >> 2) & 0x33333333u);
  x = (x + (x >> 4)) & 0x0F0F0F0Fu;
  return (x * 0x01010101u) >> 24;
}

inline uint32_t Ctz64(uint64_t x) {
  uint32_t n = 0;
  if ((x & 0xFFFFFFFFULL) == 0) {
    n += 32;
    x >>= 32;
  }
  if ((x & 0xFFFFULL) == 0) {
    n += 16;
    x >>= 16;
  }
  if ((x & 0xFFULL) == 0) {
    n += 8;
    x >>= 8;
  }
  if ((x & 0xFULL) == 0) {
    n += 4;
    x >>= 4;
  }
  if ((x & 0x3ULL) == 0) {
    n += 2;
    x >>= 2;
  }
  if ((x & 0x1ULL) == 0) {
    n += 1;
  }
  return n;
}

// IDS5 v6 数据仓库：mmap 惰性映射 + 稠密 id 直索引。
class IdsStore {
 public:
  static IdsStore& Instance();

  bool Load(const fs::path& data_path, const fs::path& custom_path);
  bool loaded() const { return loaded_; }

  uint32_t num_chars() const { return num_chars_; }
  uint32_t max_cp() const { return max_cp_; }
  uint16_t flags() const { return flags_; }
  bool id_sorted_by_freq() const { return (flags_ & kFlagIdSortedByFreq) != 0; }

  uint32_t IdOfCp(uint32_t cp) const {
    if (cp == 0 || cp >= max_cp_)
      return kInvalidId;
    uint32_t v = cp2id_[cp];
    return v == 0 ? kInvalidId : v - 1;
  }
  uint32_t CpOfId(uint32_t id) const {
    return id < num_chars_ ? id2cp_[id] : 0;
  }

  const HotRec& Hot(uint32_t id) const {
    static const HotRec kEmpty;
    return id < num_chars_ ? hot_[id] : kEmpty;
  }

  // 预计算顶层叶子（原始字形 token）。
  void Leaves(uint32_t id, const uint16_t** out, uint16_t* n) const {
    if (id >= num_chars_) {
      *out = nullptr;
      *n = 0;
      return;
    }
    const uint8_t* p = leaves_ + hot_[id].leaf_off;
    *n = Rd16(p);
    *out = reinterpret_cast<const uint16_t*>(p + 2);
  }

  // 预计算原子部件（保持 AtomicDecomposition 顺序）。
  void Atomics(uint32_t id, const uint16_t** out, uint16_t* n) const {
    if (id >= num_chars_) {
      *out = nullptr;
      *n = 0;
      return;
    }
    const uint8_t* p = atoms_ + hot_[id].atom_off;
    *n = Rd16(p);
    *out = reinterpret_cast<const uint16_t*>(p + 2);
  }

  // 顶层部件多重集索引：hash -> id 区间，调用方负责校验 LEAVES。
  uint32_t leaf_struct_count() const { return leaf_struct_count_; }
  uint32_t LeafStructHashAt(uint32_t i) const {
    return i < leaf_struct_count_ ? Rd32(leaf_struct_ + 4 + i * 8) : 0;
  }
  uint32_t LeafStructIdAt(uint32_t i) const {
    return i < leaf_struct_count_ ? Rd32(leaf_struct_ + 8 + i * 8) : kInvalidId;
  }
  // 查询顶层叶子多重集：内部完成 canonical 化、排序、hash 查找和 LEAVES 校验。
  std::vector<uint32_t> LookupLeafStructure(
      const std::vector<uint16_t>& tokens) const;
  void LookupLeafStructureSplit(const std::vector<uint16_t>& tokens,
                                std::vector<uint32_t>* primary_out,
                                std::vector<uint32_t>* alt_out) const;
  // 已归一化且升序排列的 tokens[0..n-1] 直查接口，零分配。
  void LookupSortedLeafStructure(
      const uint16_t* want,
      size_t n,
      std::vector<uint32_t>* out,
      std::vector<uint16_t>* got_buf,
      std::vector<uint32_t>* alt_out = nullptr) const;

  bool HasAltTrees(uint32_t id) const {
    if (id >= num_chars_ || !alt_mask_ || !alt_data_)
      return false;
    return (alt_mask_[id >> 5] >> (id & 31)) & 1u;
  }

  // 遍历汉字 id 的所有兼容拆法树；callback 返回 false 时提前停止。
  template <class Fn>
  void ForEachAltTree(uint32_t id, Fn&& fn) const {
    if (!HasAltTrees(id))
      return;
    uint32_t word = id >> 5;
    uint32_t bit = id & 31;
    uint32_t rank = alt_prefix_[word];
    if (bit > 0)
      rank += Popcount32(alt_mask_[word] & ((1u << bit) - 1u));
    const uint8_t* p = alt_data_ + alt_off_[rank];
    uint16_t cnt = Rd16(p);
    p += 2;
    for (uint16_t i = 0; i < cnt; ++i) {
      uint16_t ln = Rd16(p);
      p += 2;
      const uint16_t* alt_leaves = reinterpret_cast<const uint16_t*>(p);
      p += static_cast<size_t>(ln) * 2;
      uint16_t an = Rd16(p);
      p += 2;
      const uint16_t* alt_atoms = reinterpret_cast<const uint16_t*>(p);
      p += static_cast<size_t>(an) * 2;
      if (!fn(alt_leaves, ln, alt_atoms, an))
        return;
    }
  }

  // 供 translator 直接解码 COLD：返回 py/ids 长度与指针。
  void Cold(uint32_t id,
            const uint8_t** py,
            uint16_t* py_len,
            const uint8_t** ids,
            uint16_t* ids_len) const {
    const uint8_t* p = cold_ + cold_idx_[id].cold_off;
    *py_len = Rd16(p);
    *py = p + 2;
    p = *py + *py_len;
    *ids_len = Rd16(p);
    *ids = p + 2;
  }

  // tokens
  uint16_t NTokens() const { return num_tokens_; }
  std::string_view TokenStr(uint16_t id) const {
    return id < num_tokens_ ? token_sv_[id] : std::string_view();
  }
  uint32_t TokenCp(uint16_t id) const {
    return id < num_tokens_ ? token_cp_[id] : 0;
  }
  uint16_t CanonToken(uint16_t id) const {
    return (tok_canon_ && id < num_tokens_) ? tok_canon_[id] : id;
  }
  bool FindToken(std::string_view s, uint16_t* out) const {
    auto it = token_index_.find(s);
    if (it == token_index_.end())
      return false;
    *out = it->second;
    return true;
  }
  bool IsAtomicToken(uint16_t t) const { return atomic_tokens_.count(t) != 0; }

  // 找一个 term 的 token id：先原文，再 Canon 归一。
  uint16_t ResolveTerm(const std::string& s) const {
    uint16_t t;
    if (FindToken(s, &t))
      return t;
    std::string c = Canon(s);
    if (c != s && FindToken(c, &t))
      return t;
    return kNoToken;
  }

  // 异体字查询：返回 id 对应的变体字 id 数组（无变体时 n=0）。
  void Variants(uint32_t id, const uint32_t** out, uint16_t* n) const {
    *n = 0;
    *out = nullptr;
    if (!var_ || !var_mask_ || !var_off_ || id >= num_chars_)
      return;
    uint32_t word = id >> 5;
    uint32_t bit = id & 31;
    if (word >= var_mask_words_ || !(var_mask_[word] & (1u << bit)))
      return;
    uint32_t rank = 0;
    for (uint32_t i = 0; i < word; ++i)
      rank += Popcount32(var_mask_[i]);
    rank += Popcount32(var_mask_[word] & ((1u << bit) - 1));
    const uint8_t* p = var_ + var_off_[rank];
    *n = Rd16(p);
    *out = reinterpret_cast<const uint32_t*>(p + 2);
  }

  // 异体字直接关联（正向 + 反向），不含自身；首次调用时建立反向索引。
  std::vector<uint32_t> RelatedVariants(uint32_t id) const;

  // keys / postings（按 token + 重数直接寻址）
  const KeyEntry* FindKeyByToken(uint16_t token, int mult) const {
    if (token >= num_tokens_)
      return nullptr;
    uint32_t b = key_lookup_[token];
    uint32_t e = key_lookup_[token + 1];
    for (uint32_t i = b; i < e; ++i) {
      if (key_entries_[i].mult == mult)
        return &key_entries_[i].entry;
    }
    return nullptr;
  }
  const KeyEntry* FindKey(const std::string& k) const {
    if (k.empty())
      return nullptr;
    int mult = 1;
    std::string base = k;
    size_t star = k.rfind('*');
    if (star != std::string::npos && star + 1 < k.size()) {
      int m = 0;
      bool ok = true;
      for (size_t i = star + 1; i < k.size(); ++i) {
        char c = k[i];
        if (c < '0' || c > '9') {
          ok = false;
          break;
        }
        m = m * 10 + (c - '0');
      }
      if (ok && m > 1) {
        mult = m;
        base = k.substr(0, star);
      }
    }
    uint16_t token;
    if (!FindToken(base, &token))
      return nullptr;
    return FindKeyByToken(token, mult);
  }
  const KeyEntry* FindPyPost(const std::string& py, int mult) const;
  bool HasPost(uint16_t token) const {
    if (FindKeyByToken(token, 1) != nullptr)
      return true;
    uint16_t ct = CanonToken(token);
    return ct != token && FindKeyByToken(ct, 1) != nullptr;
  }
  bool has_py_post() const { return py_post_data_ != nullptr; }
  const uint8_t* post_base() const { return post_; }
  const uint8_t* py_post_base() const { return py_post_data_; }
  uint16_t version() const { return version_; }

  const uint32_t* HeadIds(const KeyEntry& e) const {
    return reinterpret_cast<const uint32_t*>(post_ + e.head_off);
  }
  const uint32_t* FullIds(const KeyEntry& e,
                          const uint8_t* base = nullptr) const {
    const uint8_t* p = base ? base : post_;
    return reinterpret_cast<const uint32_t*>(p + e.full_off);
  }
  const uint64_t* FullWords(const KeyEntry& e,
                            const uint8_t* base = nullptr) const {
    const uint8_t* p = base ? base : post_;
    return reinterpret_cast<const uint64_t*>(p + e.full_off);
  }
  uint32_t word_count() const { return (num_chars_ + 63) >> 6; }
  bool FullContains(const KeyEntry& e,
                    uint32_t id,
                    const uint8_t* base = nullptr) const {
    const uint8_t* p = base ? base : post_;
    if (e.kind == 0)
      return SmallContains(p, e, id);
    const uint64_t* w = reinterpret_cast<const uint64_t*>(p + e.full_off) +
                        (static_cast<size_t>(id) >> 6);
    return (*w >> (id & 63)) & 1ULL;
  }
  template <class F>
  void ForEachFull(const KeyEntry& e,
                   F&& f,
                   const uint8_t* base = nullptr) const {
    const uint8_t* p = base ? base : post_;
    if (e.kind == 0) {
      const uint32_t* a = reinterpret_cast<const uint32_t*>(p + e.full_off);
      for (uint32_t i = 0; i < e.full_cnt; ++i)
        if (!f(a[i]))
          return;
    } else {
      const uint64_t* wbase = reinterpret_cast<const uint64_t*>(p + e.full_off);
      const uint32_t words = word_count();
      for (uint32_t w = 0; w < words; ++w) {
        uint64_t bits = wbase[w];
        if (!bits)
          continue;
        const uint32_t base_id = w << 6;
        while (bits) {
          uint32_t id = base_id + Ctz64(bits);
          if (id < num_chars_) {
            if (!f(id))
              return;
          }
          bits &= (bits - 1);
        }
      }
    }
  }

  // pinyin
  const std::map<std::string, std::vector<uint16_t>>& py_map() const {
    return py_map_;
  }
  // O 模式部件候选：带调拼音 -> 全字符 id（按字频降序，首次使用时惰性解析）。
  const std::map<std::string, std::vector<uint32_t>>& py_char_map() const;

  std::shared_ptr<const std::vector<uint64_t>> GetAllowedWords(
      const rime::hash_set<int>& disabled_blocks) const;

  using LiteralNodeCache = rime::hash_map<uint32_t, std::vector<uint16_t>>;
  std::mutex& literal_cache_mutex() const { return literal_cache_mutex_; }
  LiteralNodeCache& literal_cache() const { return literal_cache_; }
  const rime::hash_set<std::string>& valid_pinyins() const {
    return valid_pinyins_;
  }

  const rime::hash_set<int>& custom_disabled_blocks() const {
    return custom_disabled_blocks_;
  }

 private:
  IdsStore() = default;
  ~IdsStore();
  IdsStore(const IdsStore&) = delete;
  IdsStore& operator=(const IdsStore&) = delete;

  bool Parse();
  void EnsurePyCharParsed() const;
  void ApplyCustomRules(const fs::path& path);
  bool SmallContains(const uint8_t* base, const KeyEntry& e, uint32_t id) const;

  struct MappedFile;
  std::shared_ptr<MappedFile> file_;  // mmap / 文件缓冲的所有权
  const uint8_t* base_ = nullptr;
  size_t size_ = 0;

  const uint32_t* cp2id_ = nullptr;
  const uint32_t* id2cp_ = nullptr;
  const HotRec* hot_ = nullptr;
  const ColdIdxRec* cold_idx_ = nullptr;
  const uint8_t* leaves_ = nullptr;
  const uint8_t* atoms_ = nullptr;
  const uint8_t* cold_ = nullptr;
  const uint8_t* post_ = nullptr;
  const uint32_t* var_mask_ = nullptr;
  uint32_t var_mask_words_ = 0;
  const uint32_t* var_off_ = nullptr;
  const uint8_t* var_ = nullptr;
  mutable std::mutex variant_reverse_mutex_;
  mutable bool variant_reverse_ready_ = false;
  mutable std::unordered_map<uint32_t, std::vector<uint32_t>> variant_reverse_;
  const uint32_t* key_lookup_ = nullptr;
  const uint16_t* tok_canon_ = nullptr;
  const uint8_t* leaf_struct_ = nullptr;
  uint32_t leaf_struct_count_ = 0;
  const uint64_t* leaf_idx_filt_ = nullptr;
  const uint32_t* leaf_idx_blo_ = nullptr;
  const uint32_t* leaf_idx_bhi_ = nullptr;
  const uint32_t* alt_mask_ = nullptr;
  uint32_t alt_mask_words_ = 0;
  std::vector<uint32_t> alt_prefix_;
  const uint32_t* alt_off_ = nullptr;
  const uint8_t* alt_data_ = nullptr;
  const uint8_t* py_post_data_ = nullptr;
  std::vector<KeyRec> py_post_entries_;
  std::unordered_map<std::string, std::pair<uint32_t, uint32_t>>
      py_post_ranges_;

  const uint8_t* pychar_sec_ = nullptr;
  uint64_t pychar_len_ = 0;

  uint32_t num_chars_ = 0;
  uint32_t max_cp_ = 0;
  uint32_t num_tokens_ = 0;
  uint16_t flags_ = 0;
  uint16_t version_ = 0;

  std::vector<std::string_view> token_sv_;
  std::vector<uint32_t> token_cp_;
  std::unordered_map<std::string_view, uint16_t> token_index_;
  rime::hash_set<uint16_t> atomic_tokens_;
  std::vector<KeyRec> key_entries_;

  std::map<std::string, std::vector<uint16_t>> py_map_;
  mutable std::once_flag py_char_once_;
  mutable std::map<std::string, std::vector<uint32_t>> py_char_map_;
  mutable std::mutex cache_mutex_;
  mutable rime::hash_map<uint32_t, std::shared_ptr<const std::vector<uint64_t>>>
      allowed_words_cache_;
  mutable std::mutex literal_cache_mutex_;
  mutable LiteralNodeCache literal_cache_;
  rime::hash_set<std::string> valid_pinyins_;
  rime::hash_set<int> custom_disabled_blocks_;
  bool loaded_ = false;
};

}  // namespace ids_reverse

#endif  // RIME_IDS_REVERSE_IDS_STORE_H_
