//
// ids_reverse_search.cc — I 模式部首拼音检索与 O 模式汉字部件检索实现。
//
#include "ids_reverse_search.h"

#include <algorithm>
#include <cctype>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string_view>
#include <utility>

#include "ids_reverse_config.h"
#include "ids_reverse_input.h"
#include "ids_store.h"
#include "ids_text.h"

namespace ids_reverse {

namespace {

using rime::hash_map;
using rime::hash_set;

bool IsAsciiCodeOnly(const std::string& s) {
  if (s.empty())
    return false;
  for (unsigned char c : s) {
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '1' && c <= '5')))
      return false;
  }
  return true;
}

std::string AsciiLower(std::string s) {
  for (char& c : s) {
    if (c >= 'A' && c <= 'Z')
      c = static_cast<char>(c - 'A' + 'a');
  }
  return s;
}

std::string StripSpace(const std::string& s) {
  std::string out;
  for (unsigned char c : s) {
    if (c != ' ' && c != '\t' && c != '\r' && c != '\n')
      out.push_back(static_cast<char>(c));
  }
  return out;
}

bool StartsWith(const std::string& s, const std::string& prefix) {
  return s.size() >= prefix.size() && s.compare(0, prefix.size(), prefix) == 0;
}

std::string NormalizeComponent(const std::string& raw,
                               const InputCodec& codec) {
  std::string s = StripSpace(raw);
  if (s.empty())
    return s;
  auto decoded = codec.DecodeExact(AsciiLower(s));
  if (!decoded.empty())
    return Canon(decoded.front());
  return Canon(s);
}

// O 模式汉字部件归一化：只使用部件规范表，不接触输入编码。
std::string NormalizeHanziComponent(const std::string& raw) {
  std::string s = StripSpace(raw);
  return s.empty() ? s : Canon(s);
}

// I 模式拼音项归一化：无调编码可能映射到多个带调拼音（例如 mu -> mu2/3/4），
// 此时保留原始编码，让后续查询在所有声调上取并集，而不是只取首个拼音。
std::string NormalizePinyinTerm(const std::string& raw,
                                const InputCodec& codec) {
  std::string s = StripSpace(raw);
  if (s.empty())
    return s;
  std::string lower = AsciiLower(s);
  auto decoded = codec.DecodeExact(lower);
  if (decoded.size() == 1)
    return Canon(decoded.front());
  if (decoded.size() > 1)
    return Canon(lower);
  return Canon(s);
}

// ---------------------------------------------------------------------------
// 查询代数
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// IDS / 部件分解
// ---------------------------------------------------------------------------

// preserve_glyph=false 时返回归一化部件（用于匹配/打分）；为 true 时保留
// 数据中的原始字形（用于减法结果展示），例如 达 的 辶 不会被改写成 ⻌。
std::vector<std::string> TopLeavesById(IdsStore& store,
                                       uint32_t id,
                                       bool preserve_glyph = false) {
  std::vector<std::string> leaves;
  if (id == kInvalidId)
    return leaves;
  const uint16_t* tokens = nullptr;
  uint16_t n = 0;
  store.Leaves(id, &tokens, &n);
  for (uint16_t i = 0; i < n; ++i) {
    uint16_t t = preserve_glyph ? tokens[i] : store.CanonToken(tokens[i]);
    std::string_view s = store.TokenStr(t);
    if (!s.empty())
      leaves.emplace_back(s);
  }
  if (leaves.empty()) {
    uint32_t cp = store.CpOfId(id);
    if (cp) {
      std::string c = CpToUtf8(cp);
      leaves.push_back(preserve_glyph ? c : Canon(c));
    }
  }
  return leaves;
}

std::vector<std::string> TopLeavesOfComponent(IdsStore& store,
                                              const std::string& comp,
                                              bool preserve_glyph = false) {
  std::vector<std::string> chars = Utf8Chars(comp);
  if (chars.size() != 1)
    return {preserve_glyph ? comp : Canon(comp)};
  size_t pos = 0;
  uint32_t cp = DecodeNext(comp, &pos);
  uint32_t id = store.IdOfCp(cp);
  if (id == kInvalidId)
    return {preserve_glyph ? comp : Canon(comp)};
  std::vector<std::string> leaves = TopLeavesById(store, id, preserve_glyph);
  if (leaves.empty())
    leaves.push_back(preserve_glyph ? comp : Canon(comp));
  return leaves;
}

const hash_set<std::string>& AtomicComponentsInternal() {
  static const hash_set<std::string> kAtomic = {
      "木", "氵", "水", "火", "灬", "土", "金", "钅", "日", "月", "目", "口",
      "人", "亻", "手", "扌", "心", "忄", "女", "子", "艹", "言", "讠", "石",
      "田", "山", "刀", "刂", "力", "又", "十", "大", "小", "工", "弓", "广",
      "门", "马", "鸟", "鱼", "虫", "犭", "犬", "辶", "宀", "冖", "竹", "⺮",
      "米", "糸", "纟", "车", "足", "⻊", "雨", "页", "酉", "贝", "走", "身",
      "辰", "阝", "阜", "方", "斤", "止", "歹", "毛", "氏", "气", "白", "皮",
      "皿", "矢", "示", "礻", "禾", "立", "舟", "艮", "见", "角", "豆", "豕",
      "豸", "赤", "革", "风", "飞", "饣", "首", "骨", "鬼", "鼎", "鼓", "鼠",
      "鼻", "齐", "齿", "龙", "龟", "几", "八", "巴", "电", "习",
      // Canon() 归一后的代表字形
      "⺡", "⺣", "⺅", "龵", "⺖", "⺾", "⺬", "衣", "⻐", "⻠", "⺰", "犬",
      "⻌", "⻖", "⺩", "⺙", "⺹", "⻊", "网", "⺮", "⺉", "⺶", "㇒", "㇐",
      "㇑", "㇔", "㇏", "㇀", "乛", "亅"};
  return kAtomic;
}

std::vector<std::string> AtomicDecomposition(
    IdsStore& store,
    const std::string& comp,
    hash_map<std::string, std::vector<std::string>>* cache,
    int depth) {
  std::string ch = Canon(comp);
  auto hit = cache->find(ch);
  if (hit != cache->end())
    return hit->second;
  if (depth > 2 || AtomicComponentsInternal().count(ch)) {
    std::vector<std::string> r = {ch};
    (*cache)[ch] = r;
    return r;
  }
  std::vector<std::string> leaves = TopLeavesOfComponent(store, ch);
  if (leaves.size() <= 1) {
    std::vector<std::string> r = {ch};
    (*cache)[ch] = r;
    return r;
  }
  std::vector<std::string> out;
  for (const auto& leaf : leaves) {
    if (leaf == ch) {
      out.push_back(leaf);
    } else {
      std::vector<std::string> sub =
          AtomicDecomposition(store, leaf, cache, depth + 1);
      out.insert(out.end(), sub.begin(), sub.end());
    }
  }
  (*cache)[ch] = out;
  return out;
}

// 查询部件是否参与字形归一（CanonMap 的键或值）。只有这类查询才需要原始
// 字形优先排序；普通部件查询保持原有结构分排序。
const hash_set<std::string>& CanonEquivSet() {
  static const hash_set<std::string> kSet = [] {
    hash_set<std::string> set;
    for (const auto& kv : CanonMap()) {
      set.insert(kv.first);
      set.insert(kv.second);
    }
    return set;
  }();
  return kSet;
}

using LiteralNodeCache = IdsStore::LiteralNodeCache;

// 原始字形分解节点：从 LEAVES 的原始 token 出发递归展开，保留每一层的
// 原始字形。缓存键为 token + 深度，数据只读，可在 IdsStore 上跨查询复用。
const std::vector<uint16_t>& CollectLiteralTokenNodes(IdsStore& store,
                                                      uint16_t token,
                                                      LiteralNodeCache* cache,
                                                      int depth) {
  uint32_t key =
      static_cast<uint32_t>(token) | (static_cast<uint32_t>(depth) << 16);
  auto hit = cache->find(key);
  if (hit != cache->end())
    return hit->second;

  std::vector<uint16_t> nodes;
  nodes.push_back(token);
  if (depth <= 2 && !store.IsAtomicToken(store.CanonToken(token))) {
    uint32_t cp = store.TokenCp(token);
    uint32_t id = cp ? store.IdOfCp(cp) : kInvalidId;
    if (id != kInvalidId) {
      const uint16_t* leaves = nullptr;
      uint16_t n = 0;
      store.Leaves(id, &leaves, &n);
      if (n > 1) {
        for (uint16_t i = 0; i < n; ++i) {
          uint16_t child = leaves[i];
          if (child == token)
            continue;
          const std::vector<uint16_t>& sub =
              CollectLiteralTokenNodes(store, child, cache, depth + 1);
          nodes.insert(nodes.end(), sub.begin(), sub.end());
        }
      }
    }
  }
  if (cache->size() > 8192)
    cache->clear();
  auto inserted = cache->emplace(key, std::move(nodes));
  return inserted.first->second;
}

struct LiteralQuery {
  std::vector<std::pair<uint16_t, int>> items;
  bool needed = false;
};

void BuildLiteralQuery(IdsStore& store,
                       const std::vector<std::string>& raw,
                       LiteralQuery* q) {
  for (const auto& item : raw) {
    for (const auto& ch : Utf8Chars(item)) {
      if (ch.empty())
        continue;
      if (ch.size() == 1 && static_cast<unsigned char>(ch[0]) < 0x80)
        continue;
      uint16_t t;
      if (store.FindToken(ch, &t)) {
        bool found = false;
        for (auto& kv : q->items) {
          if (kv.first == t) {
            kv.second += 1;
            found = true;
            break;
          }
        }
        if (!found)
          q->items.emplace_back(t, 1);
      }
      if (CanonEquivSet().count(ch))
        q->needed = true;
    }
  }
}

int LiteralHits(IdsStore& store,
                uint32_t id,
                const LiteralQuery& q,
                LiteralNodeCache* cache,
                std::vector<int>* hit_buf) {
  if (q.items.empty())
    return 0;
  hit_buf->assign(q.items.size(), 0);
  const uint16_t* leaves = nullptr;
  uint16_t n = 0;
  store.Leaves(id, &leaves, &n);
  for (uint16_t i = 0; i < n; ++i) {
    const std::vector<uint16_t>& nodes =
        CollectLiteralTokenNodes(store, leaves[i], cache, 0);
    for (uint16_t t : nodes) {
      for (size_t qi = 0; qi < q.items.size(); ++qi) {
        if (q.items[qi].first == t) {
          (*hit_buf)[qi] += 1;
          break;
        }
      }
    }
  }
  int hits = 0;
  for (size_t qi = 0; qi < q.items.size(); ++qi)
    hits += std::min(q.items[qi].second, (*hit_buf)[qi]);
  return hits;
}

// ---------------------------------------------------------------------------
// postings 读取 / 求交
// ---------------------------------------------------------------------------

struct PostingRef {
  const KeyEntry* entry = nullptr;
  const uint8_t* base = nullptr;
};

std::vector<PostingRef> KeysForTerm(IdsStore& store,
                                    const std::string& term,
                                    int count,
                                    const InputCodec* codec,
                                    bool allow_prefix,
                                    bool use_py_post = false) {
  std::vector<PostingRef> keys;
  const uint8_t* post_base = store.post_base();
  auto add_token = [&](uint16_t t) {
    const KeyEntry* e = store.FindKeyByToken(t, count);
    if (!e && count > 1)
      e = store.FindKeyByToken(t, 1);
    if (e)
      keys.push_back({e, post_base});
  };
  auto add_py_post = [&](const std::string& py) -> bool {
    if (!use_py_post || !store.has_py_post())
      return false;
    int m = std::min(count, 4);
    const KeyEntry* e = store.FindPyPost(py, m);
    if (e) {
      keys.push_back({e, store.py_post_base()});
      return true;
    }
    if (count > 1 && store.FindPyPost(py, 1) != nullptr)
      return true;
    return false;
  };
  uint16_t t;
  if (store.FindToken(term, &t)) {
    add_token(t);
    if (!keys.empty())
      return keys;
  }
  if (use_py_post && store.has_py_post() && IsAsciiCodeOnly(term)) {
    if (add_py_post(AsciiLower(term)))
      return keys;
  }
  auto pit = store.py_map().find(term);
  if (pit != store.py_map().end()) {
    for (uint16_t token : pit->second)
      add_token(token);
    if (!keys.empty())
      return keys;
  }
  // 无调编码映射到多个带调拼音时，合并所有声调的 postings。
  if (codec && IsAsciiCodeOnly(term)) {
    auto decoded = codec->DecodeExact(AsciiLower(term));
    if (decoded.size() > 1) {
      bool handled = false;
      for (const auto& py : decoded) {
        if (add_py_post(py)) {
          handled = true;
          continue;
        }
        auto mit = store.py_map().find(py);
        if (mit != store.py_map().end()) {
          handled = true;
          for (uint16_t token : mit->second)
            add_token(token);
        }
      }
      if (handled)
        return keys;
    }
  }
  uint16_t rt = store.ResolveTerm(term);
  if (rt != kNoToken)
    add_token(rt);
  if (!keys.empty() || !allow_prefix || !codec || !IsAsciiCodeOnly(term))
    return keys;
  // I 模式前缀码：term 是编码前缀时，优先用 PY_POST 折叠前缀音节。
  hash_set<uint16_t> expanded;
  for (const auto& pinyin : codec->DecodePrefix(AsciiLower(term))) {
    if (add_py_post(pinyin))
      continue;
    auto mit = store.py_map().find(pinyin);
    if (mit == store.py_map().end())
      continue;
    for (uint16_t token : mit->second) {
      if (expanded.insert(token).second)
        add_token(token);
    }
  }
  return keys;
}

// 完整求交：选 union 最小的 term 作为种子，遍历其全部 posting，再用
// FullContains 过滤其他 term。避免按 id 截断 posting 导致高 id 字符漏检。
std::vector<uint32_t> IntersectPostings(
    IdsStore& store,
    const std::vector<std::string>& terms,
    const std::vector<int>& counts,
    const InputCodec* codec,
    bool allow_prefix,
    size_t keep_k = 0,
    const std::vector<uint64_t>* allowed_words = nullptr,
    const std::vector<uint64_t>* ex_words = nullptr,
    bool* out_pre_filtered = nullptr,
    bool use_py_post = false) {
  if (out_pre_filtered)
    *out_pre_filtered = false;
  if (terms.empty())
    return {};

  struct TermKeys {
    std::vector<PostingRef> entries;
    uint64_t total = 0;
  };

  std::vector<TermKeys> term_keys;
  term_keys.reserve(terms.size());
  size_t seed_index = 0;
  uint64_t seed_size = std::numeric_limits<uint64_t>::max();
  bool any_multi_large = false;

  for (size_t i = 0; i < terms.size(); ++i) {
    TermKeys tk;
    hash_set<const KeyEntry*> seen_keys;
    for (const PostingRef& pr : KeysForTerm(store, terms[i], counts[i], codec,
                                            allow_prefix, use_py_post)) {
      if (!seen_keys.insert(pr.entry).second)
        continue;
      if (!pr.entry || pr.entry->full_cnt == 0)
        continue;
      tk.entries.push_back(pr);
      tk.total += pr.entry->full_cnt;
    }
    if (tk.entries.empty())
      return {};
    if (tk.entries.size() > 8)
      any_multi_large = true;
    term_keys.push_back(std::move(tk));
    if (term_keys.back().total < seed_size) {
      seed_size = term_keys.back().total;
      seed_index = i;
    }
  }

  if (seed_size > 64 || any_multi_large) {
    // 大集合或前缀多 entry 项按 64-bit 位图按字与运算；当 id 按 (-freq, cp)
    // 预排序时直接叠加 disabled_blocks / exclude 位图并在凑满 keep_k
    // 后提前停止。
    const uint32_t words = store.word_count();
    const uint32_t nchars = store.num_chars();
    const bool early_stop = store.id_sorted_by_freq() && keep_k > 0;
    const size_t n_terms = term_keys.size();
    std::vector<const uint64_t*> direct(n_terms, nullptr);
    std::vector<std::vector<uint64_t>> folded(n_terms);
    for (size_t i = 0; i < n_terms; ++i) {
      const auto& tk = term_keys[i];
      if (tk.entries.size() == 1 && tk.entries[0].entry->kind == 1) {
        direct[i] = store.FullWords(*tk.entries[0].entry, tk.entries[0].base);
      } else {
        folded[i].assign(words, 0);
        for (const PostingRef& pr : tk.entries) {
          const KeyEntry* e = pr.entry;
          if (e->kind == 1) {
            const uint64_t* src = store.FullWords(*e, pr.base);
            for (uint32_t w = 0; w < words; ++w)
              folded[i][w] |= src[w];
          } else {
            const uint32_t* a = store.FullIds(*e, pr.base);
            for (uint32_t k = 0; k < e->full_cnt; ++k) {
              uint32_t id = a[k];
              if (id < nchars)
                folded[i][id >> 6] |= 1ULL << (id & 63);
            }
          }
        }
        direct[i] = folded[i].data();
      }
    }
    const uint64_t* allow_ptr = allowed_words ? allowed_words->data() : nullptr;
    const uint64_t* ex_ptr = ex_words ? ex_words->data() : nullptr;
    std::vector<uint32_t> result;
    if (early_stop)
      result.reserve(keep_k);
    for (uint32_t w = 0; w < words; ++w) {
      uint64_t acc = direct[0][w];
      if (allow_ptr)
        acc &= allow_ptr[w];
      if (ex_ptr)
        acc &= ~ex_ptr[w];
      if (!acc)
        continue;
      for (size_t i = 1; i < n_terms; ++i) {
        acc &= direct[i][w];
        if (!acc)
          break;
      }
      if (!acc)
        continue;
      const uint32_t base_id = w << 6;
      while (acc) {
        uint32_t id = base_id + Ctz64(acc);
        if (id < nchars) {
          result.push_back(id);
          if (early_stop && result.size() >= keep_k) {
            if (out_pre_filtered)
              *out_pre_filtered = true;
            return result;
          }
        }
        acc &= (acc - 1);
      }
    }
    if (out_pre_filtered)
      *out_pre_filtered = early_stop;
    return result;
  }

  std::vector<uint32_t> result;
  hash_set<uint32_t> seed_seen;
  bool need_dedup = term_keys[seed_index].entries.size() > 1;

  // 非种子 term 的 id 升序游标。种子遍历本身按 id 升序，因此每个条目只需
  // 单调推进一次，避免对每个候选重复二分。
  std::vector<std::vector<uint32_t>> cursor(term_keys.size());
  for (size_t i = 0; i < term_keys.size(); ++i)
    cursor[i].assign(term_keys[i].entries.size(), 0);

  for (const PostingRef& se : term_keys[seed_index].entries) {
    for (size_t i = 0; i < term_keys.size(); ++i)
      std::fill(cursor[i].begin(), cursor[i].end(), 0);

    store.ForEachFull(
        *se.entry,
        [&](uint32_t id) {
          if (need_dedup && !seed_seen.insert(id).second)
            return true;

          for (size_t i = 0; i < term_keys.size(); ++i) {
            if (i == seed_index)
              continue;
            bool matched = false;
            const auto& entries = term_keys[i].entries;
            for (size_t j = 0; j < entries.size(); ++j) {
              const PostingRef& other = entries[j];
              if (other.entry->kind == 0) {
                const uint32_t* a = store.FullIds(*other.entry, other.base);
                uint32_t& p = cursor[i][j];
                while (p < other.entry->full_cnt && a[p] < id)
                  ++p;
                if (p < other.entry->full_cnt && a[p] == id) {
                  matched = true;
                  break;
                }
              } else if (store.FullContains(*other.entry, id, other.base)) {
                matched = true;
                break;
              }
            }
            if (!matched)
              return true;
          }

          result.push_back(id);
          return true;
        },
        se.base);
  }

  return result;
}

// ---------------------------------------------------------------------------
// 黄金排序
// ---------------------------------------------------------------------------

void AddCount(std::map<std::string, int>* counts, const std::string& k) {
  (*counts)[k] += 1;
}

struct TokenCount {
  uint16_t token;
  int count;
};

void AddTokenCount(std::vector<TokenCount>* counts, uint16_t token) {
  for (auto& c : *counts) {
    if (c.token == token) {
      ++c.count;
      return;
    }
  }
  counts->push_back({token, 1});
}

int TokenCountOf(const std::vector<TokenCount>& counts, uint16_t token) {
  for (const auto& c : counts) {
    if (c.token == token)
      return c.count;
  }
  return 0;
}

struct QueryAtoms {
  std::vector<uint16_t> norm;      // 已 Canon 的输入 token
  std::vector<TokenCount> counts;  // 输入原子部件计数
  std::vector<uint16_t> seq;       // 输入原子部件顺序
};

int64_t FinalizeCandidateScore(IdsStore& store,
                               uint32_t id,
                               int missing,
                               int extra,
                               int64_t ordered_bonus) {
  int block = store.Hot(id).block;
  if (missing == 0) {
    if (extra == 0) {
      int64_t score = 100000000 + ordered_bonus;
      if (block == 0)
        score += 300000;
      else if (block == 1)
        score += 150000;
      return score;
    }
    int64_t score = 30000000 - extra * 1000000 + ordered_bonus / 2;
    if (block == 0)
      score += 100000;
    else if (block == 1)
      score += 50000;
    return score;
  }
  int64_t score = -missing * 10000000 - extra * 1000000;
  if (block == 0)
    score += 100000;
  else if (block == 1)
    score += 50000;
  return score;
}

template <typename ScoreFn>
std::vector<uint32_t> RankWithScorer(
    IdsStore& store,
    std::vector<uint32_t> cands,
    const std::vector<std::string>& normalized,
    const std::vector<std::string>& raw,
    const hash_set<uint32_t>* exact_ids,
    const hash_set<uint32_t>* ordered_exact_ids,
    size_t score_limit,
    ScoreFn&& score_fn,
    const hash_set<uint32_t>* alt_exact_ids = nullptr,
    const hash_set<uint32_t>* alt_ordered_exact_ids = nullptr) {
  LiteralQuery literal;
  BuildLiteralQuery(store, raw, &literal);
  std::unique_lock<std::mutex> literal_lock;
  LiteralNodeCache* literal_cache = nullptr;
  std::vector<int> literal_buf;
  if (literal.needed) {
    literal_lock = std::unique_lock<std::mutex>(store.literal_cache_mutex());
    literal_cache = &store.literal_cache();
  }

  const bool single_term = (normalized.size() == 1);
  size_t limit = std::min<size_t>(cands.size(), score_limit);
  struct Scored {
    uint32_t id;
    int64_t score;
    int block_tier;
    int literal;
    uint32_t freq;
    size_t index;
  };
  std::vector<Scored> scored;
  scored.reserve(limit);
  for (size_t i = 0; i < limit; ++i) {
    uint32_t id = cands[i];
    const HotRec& hot = store.Hot(id);
    int blk = hot.block;
    int64_t sc = score_fn(id);
    int64_t blk_bonus = ExactBlockBonus(blk);
    const uint16_t* main_leaves = nullptr;
    uint16_t main_leaf_n = 0;
    bool allow_alt_exact = true;
    if (single_term) {
      store.Leaves(id, &main_leaves, &main_leaf_n);
      allow_alt_exact = (main_leaf_n <= 1);
    }
    if (ordered_exact_ids && ordered_exact_ids->count(id))
      sc = BoostExactOrderScore(sc, blk);
    else if (exact_ids && exact_ids->count(id))
      sc = BoostExactStructureScore(sc, blk);
    else if (allow_alt_exact && sc < kExactBase + blk_bonus &&
             alt_ordered_exact_ids && alt_ordered_exact_ids->count(id))
      sc = BoostAltExactOrderScore(sc, blk);
    else if (allow_alt_exact && sc < kExactBase + blk_bonus && alt_exact_ids &&
             alt_exact_ids->count(id))
      sc = BoostAltExactStructureScore(sc, blk);
    int literal_hits = literal.needed ? LiteralHits(store, id, literal,
                                                    literal_cache, &literal_buf)
                                      : 0;
    if (!single_term && literal_hits > 0) {
      int capped = std::min(literal_hits, 4);
      sc += static_cast<int64_t>(capped) * 1500000;
    }
    int block_tier = (blk == 0) ? 0 : (blk == 1 ? 1 : 2);
    scored.push_back({id, sc, block_tier, literal_hits, hot.freq, i});
  }
  std::sort(scored.begin(), scored.end(),
            [single_term, need_lit = literal.needed](const Scored& a,
                                                     const Scored& b) {
              if (single_term && need_lit) {
                if (a.block_tier != b.block_tier)
                  return a.block_tier < b.block_tier;
                if (a.literal != b.literal)
                  return a.literal > b.literal;
              }
              if (a.score != b.score)
                return a.score > b.score;
              if (a.freq != b.freq)
                return a.freq > b.freq;
              return a.index < b.index;
            });
  std::vector<uint32_t> out;
  out.reserve(cands.size());
  for (const auto& it : scored)
    out.push_back(it.id);
  for (size_t i = limit; i < cands.size(); ++i)
    out.push_back(cands[i]);
  return out;
}

template <typename T, typename Transform>
bool ContainsContiguousSlice(const T* hay,
                             size_t n_hay,
                             const T* needle,
                             size_t n_needle,
                             Transform&& tf,
                             size_t* out_pos = nullptr) {
  if (n_needle == 0 || n_needle > n_hay)
    return false;
  const T& first = needle[0];
  for (size_t pos = 0; pos + n_needle <= n_hay; ++pos) {
    if (tf(hay[pos]) == first) {
      bool ok = true;
      for (size_t k = 1; k < n_needle; ++k) {
        if (tf(hay[pos + k]) != needle[k]) {
          ok = false;
          break;
        }
      }
      if (ok) {
        if (out_pos)
          *out_pos = pos;
        return true;
      }
    }
  }
  return false;
}

template <typename T, typename Transform>
int64_t SequenceOrderBonus(const T* seq,
                           size_t n_seq,
                           const T* target,
                           size_t n_target,
                           Transform&& tf,
                           int64_t exact_same,
                           int64_t exact_rev,
                           int64_t prefix_val,
                           int64_t contig_val,
                           int64_t subseq_val) {
  if (n_seq == 0 || n_seq > n_target)
    return 0;
  if (n_seq == n_target) {
    bool same_order = true;
    for (size_t i = 0; i < n_seq; ++i) {
      if (tf(target[i]) != seq[i]) {
        same_order = false;
        break;
      }
    }
    if (same_order)
      return exact_same;
    if (exact_rev > 0) {
      bool reverse_order = true;
      for (size_t i = 0; i < n_seq; ++i) {
        if (tf(target[n_target - i - 1]) != seq[i]) {
          reverse_order = false;
          break;
        }
      }
      if (reverse_order)
        return exact_rev;
    }
    return 0;
  }
  if (n_seq < 2 || (prefix_val <= 0 && contig_val <= 0 && subseq_val <= 0))
    return 0;
  size_t pos = 0;
  if (ContainsContiguousSlice(target, n_target, seq, n_seq, tf, &pos))
    return pos == 0 ? prefix_val : contig_val;
  if (subseq_val > 0) {
    size_t j = 0;
    for (size_t i = 0; i < n_target; ++i) {
      if (tf(target[i]) == seq[j]) {
        ++j;
        if (j >= n_seq)
          return subseq_val;
      }
    }
  }
  return 0;
}

bool BuildQueryAtoms(IdsStore& store,
                     const std::vector<std::string>& normalized,
                     QueryAtoms* q) {
  for (const auto& raw : normalized) {
    std::string c = Canon(raw);
    uint16_t t = store.ResolveTerm(c);
    if (t == kNoToken)
      return false;
    uint32_t cp = store.TokenCp(t);
    uint32_t id = cp ? store.IdOfCp(cp) : kInvalidId;
    if (id == kInvalidId)
      return false;
    q->norm.push_back(store.CanonToken(t));
    const uint16_t* atoms = nullptr;
    uint16_t n = 0;
    store.Atomics(id, &atoms, &n);
    if (n == 0)
      return false;
    for (uint16_t i = 0; i < n; ++i) {
      AddTokenCount(&q->counts, atoms[i]);
      q->seq.push_back(atoms[i]);
    }
  }
  return !q->seq.empty();
}

int64_t EvalHybridTokenPair(IdsStore& store,
                            uint32_t id,
                            const uint16_t* leaves,
                            uint16_t leaf_n,
                            const uint16_t* atoms,
                            uint16_t atom_n,
                            const QueryAtoms& q) {
  bool satisfied = true;
  int missing_count = 0;
  for (const auto& c : q.counts) {
    int avail = 0;
    for (uint16_t i = 0; i < atom_n; ++i) {
      if (atoms[i] == c.token) {
        ++avail;
      }
    }
    if (avail < c.count) {
      satisfied = false;
      missing_count += c.count - avail;
    }
  }

  int extra_count = 0;
  for (uint16_t i = 0; i < atom_n; ++i) {
    uint16_t t = atoms[i];
    // 只在每个 token 第一次出现时统计
    bool first = true;
    for (uint16_t j = 0; j < i; ++j) {
      if (atoms[j] == t) {
        first = false;
        break;
      }
    }
    if (!first)
      continue;
    int avail = 0;
    for (uint16_t j = 0; j < atom_n; ++j) {
      if (atoms[j] == t)
        ++avail;
    }
    int req = TokenCountOf(q.counts, t);
    if (avail > req)
      extra_count += avail - req;
  }

  auto canon_tok = [&store](uint16_t t) { return store.CanonToken(t); };
  auto ident_tok = [](uint16_t t) { return t; };
  const bool sup = satisfied && q.norm.size() >= 2;
  int64_t ordered_bonus = SequenceOrderBonus(
      q.norm.data(), q.norm.size(), leaves, leaf_n, canon_tok, 2000000, 1000000,
      sup ? 850000 : 0, sup ? 650000 : 0, sup ? 450000 : 0);
  if (ordered_bonus == 0) {
    ordered_bonus = SequenceOrderBonus(
        q.seq.data(), q.seq.size(), atoms, atom_n, ident_tok, 1500000, 800000,
        sup ? 800000 : 0, sup ? 600000 : 0, sup ? 400000 : 0);
  }

  return FinalizeCandidateScore(store, id, satisfied ? 0 : missing_count,
                                extra_count, ordered_bonus);
}

int64_t ScoreHybridTokens(IdsStore& store,
                          uint32_t id,
                          const QueryAtoms& q,
                          bool is_alt_exact = false) {
  const uint16_t* leaves = nullptr;
  uint16_t leaf_n = 0;
  store.Leaves(id, &leaves, &leaf_n);
  const uint16_t* atoms = nullptr;
  uint16_t atom_n = 0;
  store.Atomics(id, &atoms, &atom_n);

  int64_t best =
      EvalHybridTokenPair(store, id, leaves, leaf_n, atoms, atom_n, q);
  int64_t blk_bonus = ExactBlockBonus(store.Hot(id).block);
  if (best < kExactBase + blk_bonus && (is_alt_exact || best < 20000000)) {
    store.ForEachAltTree(id, [&](const uint16_t* alt_leaves, uint16_t alt_ln,
                                 const uint16_t* alt_atoms, uint16_t alt_an) {
      // 跳过因 IDS 含占位符（如 `⿰口？`）被截断为单叶的异常兼容拆法。
      if (q.norm.size() == 1 && alt_ln == 1 && leaf_n >= 2)
        return true;
      int64_t sc = EvalHybridTokenPair(store, id, alt_leaves, alt_ln, alt_atoms,
                                       alt_an, q);
      if (sc >= kExactBase + blk_bonus)
        sc -= kExactAltPenalty;
      if (sc > best)
        best = sc;
      return true;
    });
  }
  return best;
}

int64_t EvalHybridStringPair(IdsStore& store,
                             uint32_t id,
                             const std::vector<std::string>& cand_leaves,
                             const std::vector<std::string>& cand_atomic_list,
                             const std::vector<std::string>& normalized,
                             const std::map<std::string, int>& user_atomics,
                             const std::vector<std::string>& user_atomic_seq) {
  std::map<std::string, int> cand_atomics;
  for (const auto& a : cand_atomic_list)
    AddCount(&cand_atomics, a);

  bool satisfied = true;
  int missing_count = 0;
  for (const auto& kv : user_atomics) {
    auto it = cand_atomics.find(kv.first);
    int avail = it == cand_atomics.end() ? 0 : it->second;
    if (avail < kv.second) {
      satisfied = false;
      missing_count += kv.second - avail;
    }
  }

  int extra_count = 0;
  for (const auto& kv : cand_atomics) {
    auto it = user_atomics.find(kv.first);
    int req = it == user_atomics.end() ? 0 : it->second;
    if (kv.second > req)
      extra_count += kv.second - req;
  }

  auto ident_str = [](const std::string& s) -> const std::string& { return s; };
  const bool sup = satisfied && normalized.size() >= 2;
  int64_t ordered_bonus = SequenceOrderBonus(
      normalized.data(), normalized.size(), cand_leaves.data(),
      cand_leaves.size(), ident_str, 2000000, 1000000, sup ? 850000 : 0,
      sup ? 650000 : 0, sup ? 450000 : 0);
  if (ordered_bonus == 0) {
    ordered_bonus = SequenceOrderBonus(
        user_atomic_seq.data(), user_atomic_seq.size(), cand_atomic_list.data(),
        cand_atomic_list.size(), ident_str, 1500000, 800000, sup ? 800000 : 0,
        sup ? 600000 : 0, sup ? 400000 : 0);
  }

  return FinalizeCandidateScore(store, id, satisfied ? 0 : missing_count,
                                extra_count, ordered_bonus);
}

int64_t ScoreHybridStrings(
    IdsStore& store,
    uint32_t id,
    const std::vector<std::string>& normalized,
    const std::map<std::string, int>& user_atomics,
    const std::vector<std::string>& user_atomic_seq,
    hash_map<std::string, std::vector<std::string>>* cache,
    bool is_alt_exact = false) {
  uint32_t cp = store.CpOfId(id);
  std::string ch = CpToUtf8(cp);
  std::vector<std::string> cand_leaves = TopLeavesById(store, id);
  std::vector<std::string> cand_atomic_list =
      AtomicDecomposition(store, ch, cache, 0);

  int64_t best =
      EvalHybridStringPair(store, id, cand_leaves, cand_atomic_list, normalized,
                           user_atomics, user_atomic_seq);
  int64_t blk_bonus = ExactBlockBonus(store.Hot(id).block);
  if (best < kExactBase + blk_bonus && (is_alt_exact || best < 20000000)) {
    store.ForEachAltTree(id, [&](const uint16_t* alt_leaves, uint16_t alt_ln,
                                 const uint16_t* alt_atoms, uint16_t alt_an) {
      std::vector<std::string> al;
      al.reserve(alt_ln);
      for (uint16_t j = 0; j < alt_ln; ++j)
        al.push_back(Canon(std::string(store.TokenStr(alt_leaves[j]))));
      std::vector<std::string> aa;
      aa.reserve(alt_an);
      for (uint16_t j = 0; j < alt_an; ++j)
        aa.push_back(Canon(std::string(store.TokenStr(alt_atoms[j]))));
      int64_t sc = EvalHybridStringPair(store, id, al, aa, normalized,
                                        user_atomics, user_atomic_seq);
      if (sc >= kExactBase + blk_bonus)
        sc -= kExactAltPenalty;
      if (sc > best)
        best = sc;
      return true;
    });
  }
  return best;
}

std::vector<uint32_t> RankHybridStrings(
    IdsStore& store,
    std::vector<uint32_t> cands,
    const std::vector<std::string>& normalized,
    const std::vector<std::string>& raw,
    const hash_set<uint32_t>* exact_ids,
    const hash_set<uint32_t>* ordered_exact_ids,
    size_t score_limit,
    const hash_set<uint32_t>* alt_exact_ids = nullptr,
    const hash_set<uint32_t>* alt_ordered_exact_ids = nullptr) {
  std::map<std::string, int> user_atomics;
  std::vector<std::string> user_atomic_seq;
  hash_map<std::string, std::vector<std::string>> cache;
  std::vector<std::string> norm_input;
  for (const auto& item : normalized) {
    std::string c = Canon(item);
    norm_input.push_back(c);
    std::vector<std::string> atomics = AtomicDecomposition(store, c, &cache, 0);
    for (const auto& a : atomics) {
      AddCount(&user_atomics, a);
      user_atomic_seq.push_back(a);
    }
  }

  return RankWithScorer(
      store, std::move(cands), normalized, raw, exact_ids, ordered_exact_ids,
      score_limit,
      [&](uint32_t id) {
        return ScoreHybridStrings(store, id, norm_input, user_atomics,
                                  user_atomic_seq, &cache,
                                  alt_exact_ids && alt_exact_ids->count(id));
      },
      alt_exact_ids, alt_ordered_exact_ids);
}

std::vector<uint32_t> RankHybrid(
    IdsStore& store,
    std::vector<uint32_t> cands,
    const std::vector<std::string>& normalized,
    const std::vector<std::string>& raw,
    const hash_set<uint32_t>* exact_ids,
    const hash_set<uint32_t>* ordered_exact_ids,
    size_t score_limit,
    const hash_set<uint32_t>* alt_exact_ids = nullptr,
    const hash_set<uint32_t>* alt_ordered_exact_ids = nullptr) {
  if (cands.size() <= 1 || normalized.empty())
    return cands;

  QueryAtoms q;
  if (!BuildQueryAtoms(store, normalized, &q))
    return RankHybridStrings(store, std::move(cands), normalized, raw,
                             exact_ids, ordered_exact_ids, score_limit,
                             alt_exact_ids, alt_ordered_exact_ids);

  return RankWithScorer(
      store, std::move(cands), normalized, raw, exact_ids, ordered_exact_ids,
      score_limit,
      [&](uint32_t id) {
        return ScoreHybridTokens(store, id, q,
                                 alt_exact_ids && alt_exact_ids->count(id));
      },
      alt_exact_ids, alt_ordered_exact_ids);
}

// ---------------------------------------------------------------------------
// 加减代数与递归扣除
// ---------------------------------------------------------------------------

// 从 base 的深层部件中递归扣除 neg；成功返回剩余叶子，失败返回 nullopt。
std::optional<std::vector<std::string>> SubtractCharacter(
    IdsStore& store,
    const std::string& base,
    const std::string& neg,
    int depth,
    bool from_leaf = false) {
  std::string norm_base = Canon(base);
  std::string norm_neg = Canon(neg);
  if (norm_base == norm_neg)
    return std::vector<std::string>{};
  // 用户输入/当前项按原始字形判断原子性，保留 龍 等传统复合字的可拆分性；
  // 递归进入分解叶子时则按归一化字形判断，避免把 辵/⻍ 等变体继续拆成笔画。
  bool atomic = AtomicComponentsInternal().count(base) != 0;
  if (!atomic && from_leaf)
    atomic = AtomicComponentsInternal().count(norm_base) != 0;
  if (depth > 3 || atomic)
    return std::nullopt;

  std::vector<std::string> leaves =
      TopLeavesOfComponent(store, base, /*preserve_glyph=*/true);
  if (leaves.size() <= 1 && !leaves.empty() && Canon(leaves[0]) == norm_base)
    return std::nullopt;

  // 1. 直接叶子命中。保留原始字形，但比较使用归一化部件。
  for (size_t i = 0; i < leaves.size(); ++i) {
    if (Canon(leaves[i]) == norm_neg) {
      leaves.erase(leaves.begin() + static_cast<std::ptrdiff_t>(i));
      return leaves;
    }
  }

  // 2. 递归深入复合子部件展开。
  std::vector<std::string> new_leaves;
  bool sub_done = false;
  for (const auto& leaf : leaves) {
    if (!sub_done) {
      auto sub = SubtractCharacter(store, leaf, norm_neg, depth + 1, true);
      if (sub) {
        new_leaves.insert(new_leaves.end(), sub->begin(), sub->end());
        sub_done = true;
        continue;
      }
    }
    new_leaves.push_back(leaf);
  }
  if (sub_done)
    return new_leaves;
  return std::nullopt;
}

std::vector<std::string> ApplySingleSubtraction(
    IdsStore& store,
    const std::vector<std::string>& current,
    const std::string& neg) {
  // 优先从当前已有的复合字符中向下递归抠除。
  for (size_t i = 0; i < current.size(); ++i) {
    auto sub = SubtractCharacter(store, current[i], neg, 0);
    if (!sub)
      continue;
    std::vector<std::string> out;
    out.reserve(current.size() + sub->size());
    out.insert(out.end(), current.begin(),
               current.begin() + static_cast<std::ptrdiff_t>(i));
    out.insert(out.end(), sub->begin(), sub->end());
    out.insert(out.end(), current.begin() + static_cast<std::ptrdiff_t>(i + 1),
               current.end());
    return out;
  }

  // 若无法从字内抠除，尝试从当前部件列表中字面剔除。
  for (size_t i = 0; i < current.size(); ++i) {
    if (Canon(current[i]) == Canon(neg)) {
      std::vector<std::string> out = current;
      out.erase(out.begin() + static_cast<std::ptrdiff_t>(i));
      return out;
    }
  }
  return current;
}

std::vector<uint32_t> PureSubtractionResults(
    IdsStore& store,
    const std::vector<std::string>& components) {
  std::vector<uint32_t> results;
  hash_set<std::string> seen_comp;
  hash_set<uint32_t> seen_id;
  for (const auto& c : components) {
    std::string key = Canon(c);
    if (!seen_comp.insert(key).second)
      continue;
    if (Utf8Chars(c).size() != 1)
      continue;
    size_t pos = 0;
    uint32_t cp = DecodeNext(c, &pos);
    uint32_t id = store.IdOfCp(cp);
    if (id == kInvalidId) {
      // 极少数原始字形可能不在字符表中；此时回退到归一化代表字形。
      const std::string canonical = Canon(c);
      if (canonical != c) {
        size_t cpos = 0;
        cp = DecodeNext(canonical, &cpos);
        id = store.IdOfCp(cp);
      }
    }
    if (id != kInvalidId && seen_id.insert(id).second)
      results.push_back(id);
  }
  return results;
}

struct ExcludeEntries {
  std::vector<PostingRef> postings;  // 部件分解中包含排除项的字
  std::vector<uint32_t> self_ids;    // 排除项本身对应的字

  bool empty() const { return postings.empty() && self_ids.empty(); }
};

ExcludeEntries BuildExcludeEntries(IdsStore& store,
                                   const std::vector<std::string>& excludes,
                                   const InputCodec* codec) {
  ExcludeEntries out;
  hash_set<const KeyEntry*> seen_keys;
  hash_set<uint32_t> seen_ids;
  auto add_id = [&](uint32_t id) {
    if (id != kInvalidId && seen_ids.insert(id).second)
      out.self_ids.push_back(id);
  };
  auto add_term_id = [&](const std::string& term) {
    if (Utf8Chars(term).size() != 1)
      return;
    size_t pos = 0;
    uint32_t cp = DecodeNext(term, &pos);
    if (cp)
      add_id(store.IdOfCp(cp));
  };

  for (const auto& term : excludes) {
    for (const PostingRef& pr :
         KeysForTerm(store, term, 1, codec, false, true)) {
      if (!seen_keys.insert(pr.entry).second)
        continue;
      out.postings.push_back(pr);
    }

    // 排除项本身也要被排除；倒排只覆盖“包含该部件的字”。
    add_term_id(term);
    std::string canon = Canon(term);
    if (canon != term)
      add_term_id(canon);

    // 拼音排除时，同时排除该拼音对应部件本身的字。
    auto pit = store.py_map().find(term);
    if (pit != store.py_map().end()) {
      for (uint16_t t : pit->second) {
        uint32_t cp = store.TokenCp(t);
        if (cp)
          add_id(store.IdOfCp(cp));
      }
    }
  }
  std::sort(out.self_ids.begin(), out.self_ids.end());
  out.self_ids.erase(std::unique(out.self_ids.begin(), out.self_ids.end()),
                     out.self_ids.end());
  return out;
}

bool ContainsExcluded(IdsStore& store,
                      const ExcludeEntries& entries,
                      uint32_t id) {
  if (std::binary_search(entries.self_ids.begin(), entries.self_ids.end(), id))
    return true;
  for (const PostingRef& pr : entries.postings) {
    if (store.FullContains(*pr.entry, id, pr.base))
      return true;
  }
  return false;
}

void RemoveExcluded(IdsStore& store,
                    const ExcludeEntries& entries,
                    std::vector<uint32_t>* ids) {
  if (!ids || entries.empty())
    return;
  ids->erase(std::remove_if(ids->begin(), ids->end(),
                            [&](uint32_t id) {
                              return ContainsExcluded(store, entries, id);
                            }),
             ids->end());
}

// I 模式：一个音节最多展开多少个部件 token、最多尝试多少个组合。
constexpr size_t kMaxTokensPerTerm = 16;
constexpr size_t kMaxRankExactTokens = 256;
constexpr size_t kMaxRankPrefixTokens = 64;
constexpr size_t kMaxExactCombinations = 4096;
constexpr size_t kMaxComponentFront = 256;

// 把一个查询项展开为用于结构匹配的 token。I 模式的 ASCII 音节查 PY 表，
// 按数据中的部件优先级排列；O 模式的汉字部件仍走 ResolveTerm。
std::vector<uint16_t> ExpandTermTokens(IdsStore& store,
                                       const std::string& term,
                                       bool pinyin_terms,
                                       size_t limit,
                                       const InputCodec& codec) {
  std::vector<uint16_t> out;
  hash_set<uint16_t> seen;
  auto push = [&](uint16_t t) {
    t = store.CanonToken(t);
    if (out.size() < limit && seen.insert(t).second)
      out.push_back(t);
  };

  if (pinyin_terms && IsAsciiCodeOnly(term)) {
    const std::string lower = AsciiLower(term);
    auto it = store.py_map().find(lower);
    if (it != store.py_map().end()) {
      for (uint16_t t : it->second) {
        if (!store.HasPost(t))
          continue;
        push(t);
        if (out.size() >= limit)
          break;
      }
      return out;
    }
    auto decoded = codec.DecodeExact(lower);
    if (decoded.size() > 1) {
      std::vector<const std::vector<uint16_t>*> lists;
      size_t max_len = 0;
      for (const auto& py : decoded) {
        auto mit = store.py_map().find(py);
        if (mit != store.py_map().end() && !mit->second.empty()) {
          lists.push_back(&mit->second);
          max_len = std::max(max_len, mit->second.size());
        }
      }
      for (size_t col = 0; col < max_len && out.size() < limit; ++col) {
        for (const auto* list : lists) {
          if (col < list->size() && store.HasPost((*list)[col])) {
            push((*list)[col]);
            if (out.size() >= limit)
              break;
          }
        }
      }
      return out;
    }
    return out;
  }

  uint16_t t = store.ResolveTerm(term);
  if (t != kNoToken)
    push(t);
  return out;
}

// 把各音节的部件 token 做笛卡尔积，查顶层 IDS 多重集；I 模式额外记录
// token 顺序与候选 LEAVES 顺序完全一致的 id（例如 可 = 丁+口）。
void CollectExactStructures(IdsStore& store,
                            const std::vector<std::string>& normalized,
                            bool pinyin_terms,
                            const InputCodec& codec,
                            std::vector<uint32_t>* exact,
                            hash_set<uint32_t>* ordered,
                            std::vector<uint32_t>* alt_exact,
                            hash_set<uint32_t>* alt_ordered) {
  if (normalized.empty())
    return;

  size_t n_terms = normalized.size();
  size_t per_term_limit = kMaxTokensPerTerm;
  if (n_terms == 1)
    per_term_limit = 256;
  else if (n_terms == 2)
    per_term_limit = 64;
  else if (n_terms == 3)
    per_term_limit = 16;
  else if (n_terms == 4)
    per_term_limit = 8;
  else
    per_term_limit = 5;

  std::vector<std::vector<uint16_t>> choices;
  std::vector<bool> same_prev;
  choices.reserve(n_terms);
  same_prev.reserve(n_terms);
  hash_map<std::string, std::vector<uint16_t>> term_tokens;
  for (size_t ti = 0; ti < normalized.size(); ++ti) {
    const auto& term = normalized[ti];
    auto it = term_tokens.find(term);
    if (it == term_tokens.end()) {
      std::vector<uint16_t> tokens =
          ExpandTermTokens(store, term, pinyin_terms, per_term_limit, codec);
      if (tokens.empty())
        return;
      it = term_tokens.emplace(term, std::move(tokens)).first;
    }
    choices.push_back(it->second);
    same_prev.push_back(ti > 0 && normalized[ti] == normalized[ti - 1]);
  }

  hash_set<uint32_t> exact_seen;
  hash_set<uint32_t> alt_seen;
  hash_set<uint64_t> seen_u64;
  hash_set<std::string> seen_long;
  std::vector<size_t> idx(choices.size(), 0);
  std::vector<uint16_t> want;
  std::vector<uint16_t> got_buf;
  std::vector<uint32_t> hit_ids;
  std::vector<uint32_t> alt_hits;
  want.reserve(choices.size());
  bool exhausted = false;

  for (size_t emitted = 0; emitted < kMaxExactCombinations && !exhausted;
       ++emitted) {
    want.clear();
    for (size_t i = 0; i < choices.size(); ++i)
      want.push_back(choices[i][idx[i]]);

    // LEAF_STRUCT 按已排序且规范化的多重集索引；n<=4 时直接打包 uint64 查重。
    std::sort(want.begin(), want.end());
    bool fresh = false;
    if (want.size() <= 4) {
      uint64_t key = 0;
      for (size_t i = 0; i < want.size(); ++i)
        key |= (static_cast<uint64_t>(want[i]) << (i * 16));
      fresh = seen_u64.insert(key).second;
    } else {
      std::string key(reinterpret_cast<const char*>(want.data()),
                      want.size() * sizeof(uint16_t));
      fresh = seen_long.insert(std::move(key)).second;
    }
    if (fresh) {
      hit_ids.clear();
      alt_hits.clear();
      store.LookupSortedLeafStructure(want.data(), want.size(), &hit_ids,
                                      &got_buf,
                                      alt_exact ? &alt_hits : nullptr);
      for (uint32_t id : hit_ids) {
        if (exact_seen.insert(id).second)
          exact->push_back(id);
      }
      if (alt_exact) {
        for (uint32_t id : alt_hits) {
          if (alt_seen.insert(id).second)
            alt_exact->push_back(id);
        }
      }
    }

    // 最后一位变化最快；相同 term 使用对称非递减枚举消除重复排列。
    size_t pos = choices.size();
    while (pos > 0) {
      --pos;
      if (++idx[pos] < choices[pos].size()) {
        for (size_t j = pos + 1; j < choices.size(); ++j)
          idx[j] = same_prev[j] ? idx[j - 1] : 0;
        break;
      }
      if (pos == 0)
        exhausted = true;
    }
  }

  if ((!ordered && !alt_ordered) ||
      (exact->empty() && (!alt_exact || alt_exact->empty())))
    return;
  std::vector<hash_set<uint16_t>> choice_sets(choices.size());
  for (size_t j = 0; j < choices.size(); ++j) {
    choice_sets[j].reserve(choices[j].size());
    for (uint16_t t : choices[j])
      choice_sets[j].insert(t);
  }
  auto leaves_match_order = [&](const uint16_t* leaves, uint16_t n) {
    if (n != choices.size())
      return false;
    for (uint16_t j = 0; j < n; ++j) {
      uint16_t leaf = store.CanonToken(leaves[j]);
      if (!choice_sets[j].count(leaf))
        return false;
    }
    return true;
  };
  if (ordered) {
    for (uint32_t id : *exact) {
      const uint16_t* leaves = nullptr;
      uint16_t n = 0;
      store.Leaves(id, &leaves, &n);
      if (leaves_match_order(leaves, n))
        ordered->insert(id);
    }
  }
  if (alt_ordered && alt_exact) {
    for (uint32_t id : *alt_exact) {
      if (exact_seen.count(id))
        continue;
      store.ForEachAltTree(id, [&](const uint16_t* alt_leaves, uint16_t n,
                                   const uint16_t*, uint16_t) {
        if (leaves_match_order(alt_leaves, n)) {
          alt_ordered->insert(id);
          return false;
        }
        return true;
      });
    }
  }
}

// ---------------------------------------------------------------------------
// I 模式拼音→部件排序
// ---------------------------------------------------------------------------

// 一个音节展开出的候选部件。top 表示顶层 IDS token，atoms 表示其原子
// 分解；排序时两种表示各算一次，取较高分，从而同时覆盖“顶层部件”和
// “深层重复部件”，例如 Ibibi -> 比（匕+匕）与 Ihuohuohuohuo -> 燚（火×4）。
struct PinyinAlt {
  uint16_t token = kNoToken;
  std::vector<uint16_t> atoms;
  std::vector<TokenCount> uniq_counts;
  uint16_t a1 = kNoToken;
  int c1 = 0;
  uint32_t sig_id = 0;
};

struct PinyinAltGroup {
  std::vector<PinyinAlt> alts;
  hash_map<uint16_t, size_t> by_tok;
  hash_map<uint16_t, std::vector<size_t>> by_a1;
  hash_map<uint16_t, std::vector<size_t>> by_any;
  uint32_t num_sigs = 0;
};

using PinyinTermAlts = std::vector<std::shared_ptr<const PinyinAltGroup>>;

std::vector<uint16_t> ExpandPinyinRankTokens(IdsStore& store,
                                             const std::string& term,
                                             const InputCodec& codec,
                                             size_t exact_limit,
                                             size_t prefix_limit) {
  std::vector<uint16_t> out;
  hash_set<uint16_t> seen;
  auto push = [&](uint16_t t, size_t cap) {
    if (!store.HasPost(t))
      return;
    if (out.size() < cap && seen.insert(t).second)
      out.push_back(t);
  };
  if (!IsAsciiCodeOnly(term))
    return out;
  const std::string lower = AsciiLower(term);
  auto it = store.py_map().find(lower);
  if (it != store.py_map().end()) {
    for (uint16_t t : it->second) {
      push(t, exact_limit);
      if (out.size() >= exact_limit)
        break;
    }
    return out;
  }
  // 无调编码映射到多个带调拼音：在精确音节集合内按声调轮询抽样。
  auto decoded = codec.DecodeExact(lower);
  if (decoded.size() > 1) {
    std::vector<const std::vector<uint16_t>*> lists;
    size_t max_len = 0;
    for (const auto& pinyin : decoded) {
      auto mit = store.py_map().find(pinyin);
      if (mit != store.py_map().end() && !mit->second.empty()) {
        lists.push_back(&mit->second);
        max_len = std::max(max_len, mit->second.size());
      }
    }
    for (size_t col = 0; col < max_len && out.size() < exact_limit; ++col) {
      for (const auto* list : lists) {
        if (col < list->size()) {
          push((*list)[col], exact_limit);
          if (out.size() >= exact_limit)
            break;
        }
      }
    }
    return out;
  }
  // 增量输入：按匹配音节轮询抽样，防止首个字母序音节占满配额。
  std::vector<const std::vector<uint16_t>*> lists;
  size_t max_len = 0;
  for (const auto& pinyin : codec.DecodePrefix(lower)) {
    auto mit = store.py_map().find(pinyin);
    if (mit != store.py_map().end() && !mit->second.empty()) {
      lists.push_back(&mit->second);
      max_len = std::max(max_len, mit->second.size());
    }
  }
  for (size_t col = 0; col < max_len && out.size() < prefix_limit; ++col) {
    for (const auto* list : lists) {
      if (col < list->size()) {
        push((*list)[col], prefix_limit);
        if (out.size() >= prefix_limit)
          break;
      }
    }
  }
  return out;
}

std::shared_ptr<const PinyinAltGroup> GetOrBuildPinyinGroup(
    IdsStore& store,
    const InputCodec& codec,
    const std::string& term) {
  static struct {
    const IdsStore* store_ptr = nullptr;
    std::map<std::pair<uint32_t, std::string>,
             std::shared_ptr<const PinyinAltGroup>>
        map;
    std::mutex mu;
  } kGroupCache;

  const auto cache_key = std::make_pair(codec.id(), term);
  {
    std::lock_guard<std::mutex> lock(kGroupCache.mu);
    if (kGroupCache.store_ptr != &store) {
      kGroupCache.map.clear();
      kGroupCache.store_ptr = &store;
    }
    auto it = kGroupCache.map.find(cache_key);
    if (it != kGroupCache.map.end())
      return it->second;
  }

  std::vector<uint16_t> tokens = ExpandPinyinRankTokens(
      store, term, codec, kMaxRankExactTokens, kMaxRankPrefixTokens);
  if (tokens.empty())
    return nullptr;

  auto group = std::make_shared<PinyinAltGroup>();
  group->alts.reserve(tokens.size());
  std::map<std::vector<uint16_t>, uint32_t> sig_ids;
  for (uint16_t t : tokens) {
    uint16_t canon_tok = store.CanonToken(t);
    bool seen_canon = group->by_tok.count(canon_tok) != 0;
    PinyinAlt alt;
    alt.token = canon_tok;
    uint32_t cp = store.TokenCp(t);
    uint32_t id = cp ? store.IdOfCp(cp) : kInvalidId;
    if (id != kInvalidId) {
      const uint16_t* atoms = nullptr;
      uint16_t n = 0;
      store.Atomics(id, &atoms, &n);
      for (uint16_t i = 0; i < n; ++i)
        alt.atoms.push_back(store.CanonToken(atoms[i]));
    }
    if (alt.atoms.empty())
      alt.atoms.push_back(alt.token);
    auto s_it = sig_ids.find(alt.atoms);
    if (seen_canon && s_it != sig_ids.end())
      continue;
    for (uint16_t a : alt.atoms)
      AddTokenCount(&alt.uniq_counts, a);
    alt.a1 = alt.uniq_counts[0].token;
    alt.c1 = alt.uniq_counts[0].count;
    if (s_it == sig_ids.end()) {
      alt.sig_id = group->num_sigs++;
      sig_ids.emplace(alt.atoms, alt.sig_id);
    } else {
      alt.sig_id = s_it->second;
    }
    size_t idx = group->alts.size();
    if (!seen_canon)
      group->by_tok[canon_tok] = idx;
    group->by_a1[alt.a1].push_back(idx);
    for (const auto& kv : alt.uniq_counts)
      group->by_any[kv.token].push_back(idx);
    group->alts.push_back(std::move(alt));
  }
  if (group->alts.empty())
    return nullptr;

  {
    std::lock_guard<std::mutex> lock(kGroupCache.mu);
    if (kGroupCache.store_ptr == &store) {
      if (kGroupCache.map.size() >= 2048)
        kGroupCache.map.clear();
      kGroupCache.map.emplace(cache_key, group);
    }
  }
  return group;
}

bool BuildPinyinAlternatives(IdsStore& store,
                             const InputCodec& codec,
                             const std::vector<std::string>& normalized,
                             PinyinTermAlts* unique_groups,
                             std::vector<size_t>* term_to_group) {
  unique_groups->clear();
  term_to_group->clear();
  term_to_group->reserve(normalized.size());
  hash_map<std::string, size_t> seen_terms;
  for (const auto& term : normalized) {
    auto sit = seen_terms.find(term);
    if (sit != seen_terms.end()) {
      term_to_group->push_back(sit->second);
      continue;
    }
    auto group = GetOrBuildPinyinGroup(store, codec, term);
    if (!group)
      return false;
    size_t gidx = unique_groups->size();
    seen_terms[term] = gidx;
    term_to_group->push_back(gidx);
    unique_groups->push_back(std::move(group));
  }
  return true;
}

struct PinyinScoreScratch {
  std::vector<int16_t> counts;
  std::vector<int16_t> avail;
  std::vector<int16_t> required;
  std::vector<uint16_t> rep;
  std::vector<uint16_t> touched_c;
  std::vector<uint16_t> touched_r;
  std::vector<uint16_t> chosen;
  std::vector<uint32_t> sig_stamp;
  std::vector<uint32_t> chk_stamp;
  uint32_t cur_stamp = 1;
  std::vector<std::vector<const PinyinAlt*>> cand_opts;
  std::vector<const PinyinAlt*> picks;
  int64_t best_score = std::numeric_limits<int64_t>::min();
  int best_missing = std::numeric_limits<int>::max();
  int evals = 0;

  explicit PinyinScoreScratch(size_t n_tokens, size_t n_terms)
      : counts(n_tokens, 0),
        avail(n_tokens, 0),
        required(n_tokens, 0),
        cand_opts(n_terms),
        picks(n_terms, nullptr) {}

  void ClearCounts() {
    for (uint16_t t : touched_c) {
      counts[t] = 0;
      avail[t] = 0;
    }
    touched_c.clear();
  }
};

inline void FillCandidateRepTokens(IdsStore& store,
                                   uint32_t id,
                                   bool top,
                                   std::vector<uint16_t>* out,
                                   const uint16_t* override_tokens = nullptr,
                                   uint16_t override_n = 0) {
  out->clear();
  const uint16_t* tokens = override_tokens;
  uint16_t n = override_n;
  if (!override_tokens) {
    if (top)
      store.Leaves(id, &tokens, &n);
    else
      store.Atomics(id, &tokens, &n);
  }
  out->reserve(n);
  for (uint16_t i = 0; i < n; ++i)
    out->push_back(store.CanonToken(tokens[i]));
  if (!override_tokens && out->empty()) {
    uint16_t ct = store.Hot(id).char_token;
    if (ct != kNoToken)
      out->push_back(store.CanonToken(ct));
  }
}

int64_t EvalPinyinPicks(IdsStore& store,
                        uint32_t id,
                        size_t n_terms,
                        bool top,
                        PinyinScoreScratch* sc,
                        int* out_missing) {
  sc->touched_r.clear();
  sc->chosen.clear();
  for (size_t aidx = 0; aidx < n_terms; ++aidx) {
    const PinyinAlt* alt = sc->picks[aidx];
    if (top) {
      uint16_t t = alt->token;
      if (t < sc->required.size()) {
        if (sc->required[t]++ == 0)
          sc->touched_r.push_back(t);
      }
      sc->chosen.push_back(t);
    } else {
      for (uint16_t t : alt->atoms) {
        if (t < sc->required.size()) {
          if (sc->required[t]++ == 0)
            sc->touched_r.push_back(t);
        }
        sc->chosen.push_back(t);
      }
    }
  }
  int missing = 0;
  int extra = 0;
  for (uint16_t t : sc->touched_r) {
    int need = sc->required[t];
    int have = sc->counts[t];
    if (have < need)
      missing += need - have;
  }
  for (uint16_t t : sc->touched_c) {
    int have = sc->counts[t];
    int need = sc->required[t];
    if (have > need)
      extra += have - need;
  }
  for (uint16_t t : sc->touched_r)
    sc->required[t] = 0;

  int64_t ordered_bonus = 0;
  if (missing == 0) {
    const bool sup = extra > 0 && n_terms >= 2;
    ordered_bonus = SequenceOrderBonus(
        sc->chosen.data(), sc->chosen.size(), sc->rep.data(), sc->rep.size(),
        [](uint16_t t) { return t; }, top ? 2000000 : 1500000,
        top ? 1000000 : 800000, sup ? (top ? 850000 : 800000) : 0,
        sup ? (top ? 650000 : 600000) : 0, sup ? (top ? 450000 : 400000) : 0);
  }
  *out_missing = missing;
  return FinalizeCandidateScore(store, id, missing, extra, ordered_bonus);
}

void DfsPinyinPicks(IdsStore& store,
                    uint32_t id,
                    size_t n_terms,
                    bool top,
                    const std::vector<size_t>& group_opt_idx,
                    PinyinScoreScratch* sc,
                    size_t aidx,
                    int cur_missing) {
  if (sc->evals >= 48)
    return;
  if (sc->best_missing == 0 && cur_missing > 0)
    return;
  if (aidx >= n_terms) {
    ++sc->evals;
    int mis = 0;
    int64_t val = EvalPinyinPicks(store, id, n_terms, top, sc, &mis);
    if (mis < sc->best_missing ||
        (mis == sc->best_missing && val > sc->best_score)) {
      sc->best_score = val;
      sc->best_missing = mis;
    }
    return;
  }
  const auto& opts = sc->cand_opts[group_opt_idx[aidx]];
  for (const PinyinAlt* alt : opts) {
    sc->picks[aidx] = alt;
    int add_missing = 0;
    if (top) {
      uint16_t t = alt->token;
      if (t < sc->avail.size()) {
        int16_t av = sc->avail[t];
        if (av <= 0)
          add_missing = 1;
        sc->avail[t] = av - 1;
        DfsPinyinPicks(store, id, n_terms, top, group_opt_idx, sc, aidx + 1,
                       cur_missing + add_missing);
        sc->avail[t] = av;
      } else {
        DfsPinyinPicks(store, id, n_terms, top, group_opt_idx, sc, aidx + 1,
                       cur_missing + 1);
      }
    } else {
      for (const auto& kv : alt->uniq_counts) {
        uint16_t t = kv.token;
        int16_t av = t < sc->avail.size() ? sc->avail[t] : 0;
        if (av < kv.count)
          add_missing += av > 0 ? (kv.count - av) : kv.count;
        if (t < sc->avail.size())
          sc->avail[t] = static_cast<int16_t>(av - kv.count);
      }
      DfsPinyinPicks(store, id, n_terms, top, group_opt_idx, sc, aidx + 1,
                     cur_missing + add_missing);
      for (const auto& kv : alt->uniq_counts) {
        uint16_t t = kv.token;
        if (t < sc->avail.size())
          sc->avail[t] = static_cast<int16_t>(sc->avail[t] + kv.count);
      }
    }
    if (sc->evals >= 48)
      break;
  }
}

int64_t ScorePinyinCandidate(IdsStore& store,
                             uint32_t id,
                             const PinyinTermAlts& unique_groups,
                             const std::vector<size_t>& term_to_group,
                             bool top,
                             PinyinScoreScratch* sc,
                             bool abort_if_missing,
                             const uint16_t* override_tokens = nullptr,
                             uint16_t override_n = 0) {
  FillCandidateRepTokens(store, id, top, &sc->rep, override_tokens, override_n);
  sc->touched_c.clear();
  for (uint16_t t : sc->rep) {
    if (t >= sc->counts.size())
      continue;
    if (sc->counts[t] == 0)
      sc->touched_c.push_back(t);
    sc->counts[t] += 1;
    sc->avail[t] += 1;
  }

  const size_t n_terms = term_to_group.size();
  const size_t n_groups = unique_groups.size();
  bool single_choice = true;

  for (size_t gidx = 0; gidx < n_groups; ++gidx) {
    const PinyinAltGroup& group = *unique_groups[gidx];
    auto& opts = sc->cand_opts[gidx];
    opts.clear();
    if (top) {
      if (sc->sig_stamp.size() < store.NTokens())
        sc->sig_stamp.assign(store.NTokens(), 0);
      uint32_t st = ++sc->cur_stamp;
      for (uint16_t t : sc->rep) {
        if (t >= sc->sig_stamp.size() || sc->sig_stamp[t] == st)
          continue;
        auto it = group.by_tok.find(t);
        if (it != group.by_tok.end()) {
          sc->sig_stamp[t] = st;
          opts.push_back(&group.alts[it->second]);
        }
      }
      if (opts.empty()) {
        if (abort_if_missing || group.alts.empty()) {
          sc->ClearCounts();
          return std::numeric_limits<int64_t>::min();
        }
        opts.push_back(&group.alts[0]);
      } else if (opts.size() > 1) {
        std::sort(opts.begin(), opts.end(),
                  [&](const PinyinAlt* a, const PinyinAlt* b) {
                    return group.by_tok.at(a->token) <
                           group.by_tok.at(b->token);
                  });
      }
    } else {
      if (sc->sig_stamp.size() < group.num_sigs)
        sc->sig_stamp.resize(group.num_sigs, 0);
      uint32_t st = ++sc->cur_stamp;
      for (uint16_t ct : sc->touched_c) {
        int16_t ccount = sc->counts[ct];
        auto bit = group.by_a1.find(ct);
        if (bit == group.by_a1.end())
          continue;
        for (size_t alt_idx : bit->second) {
          const PinyinAlt& alt = group.alts[alt_idx];
          if (sc->sig_stamp[alt.sig_id] == st || ccount < alt.c1)
            continue;
          bool fit = true;
          for (size_t k = 1; k < alt.uniq_counts.size(); ++k) {
            uint16_t ut = alt.uniq_counts[k].token;
            if (ut >= sc->counts.size() ||
                sc->counts[ut] < alt.uniq_counts[k].count) {
              fit = false;
              break;
            }
          }
          // 多原子部件必须在候选字前序原子序列中呈连续子树切片，防止跨结构硬凑（如
          // 龻/孌 误凑 絲+娮）。
          if (fit && alt.atoms.size() >= 2) {
            fit = ContainsContiguousSlice(sc->rep.data(), sc->rep.size(),
                                          alt.atoms.data(), alt.atoms.size(),
                                          [](uint16_t t) { return t; });
          }
          if (fit) {
            sc->sig_stamp[alt.sig_id] = st;
            opts.push_back(&alt);
          }
        }
      }
      if (opts.empty()) {
        if (abort_if_missing || group.alts.empty()) {
          sc->ClearCounts();
          return std::numeric_limits<int64_t>::min();
        }
        if (sc->chk_stamp.size() < group.alts.size())
          sc->chk_stamp.resize(group.alts.size(), 0);
        uint32_t c_st = ++sc->cur_stamp;
        const PinyinAlt* fb = &group.alts[0];
        int fb_ov = 0;
        size_t fb_sz = std::numeric_limits<size_t>::max();
        for (uint16_t ct : sc->touched_c) {
          auto bit = group.by_any.find(ct);
          if (bit == group.by_any.end())
            continue;
          for (size_t alt_idx : bit->second) {
            if (sc->chk_stamp[alt_idx] == c_st)
              continue;
            sc->chk_stamp[alt_idx] = c_st;
            const PinyinAlt& alt = group.alts[alt_idx];
            int overlap = 0;
            for (const auto& kv : alt.uniq_counts) {
              int have =
                  kv.token < sc->counts.size() ? sc->counts[kv.token] : 0;
              overlap += std::min(kv.count, have);
            }
            size_t sz = alt.atoms.size();
            if (overlap > fb_ov || (overlap == fb_ov && sz < fb_sz)) {
              fb = &alt;
              fb_ov = overlap;
              fb_sz = sz;
            }
          }
        }
        opts.push_back(fb);
      } else if (opts.size() > 1) {
        std::sort(opts.begin(), opts.end(),
                  [](const PinyinAlt* a, const PinyinAlt* b) {
                    return a->atoms.size() > b->atoms.size();
                  });
      }
    }
    if (opts.size() > 1)
      single_choice = false;
  }

  int64_t result_score;
  if (single_choice) {
    for (size_t i = 0; i < n_terms; ++i)
      sc->picks[i] = sc->cand_opts[term_to_group[i]][0];
    int dummy = 0;
    result_score = EvalPinyinPicks(store, id, n_terms, top, sc, &dummy);
  } else if (n_terms == 1) {
    const auto& opts = sc->cand_opts[term_to_group[0]];
    size_t lim = std::min<size_t>(opts.size(), 48);
    int64_t best_sc = std::numeric_limits<int64_t>::min();
    int best_mis = std::numeric_limits<int>::max();
    for (size_t i = 0; i < lim; ++i) {
      sc->picks[0] = opts[i];
      int mis = 0;
      int64_t val = EvalPinyinPicks(store, id, 1, top, sc, &mis);
      if (mis < best_mis || (mis == best_mis && val > best_sc)) {
        best_sc = val;
        best_mis = mis;
      }
    }
    result_score = best_sc;
  } else {
    sc->best_score = std::numeric_limits<int64_t>::min();
    sc->best_missing = std::numeric_limits<int>::max();
    sc->evals = 0;
    DfsPinyinPicks(store, id, n_terms, top, term_to_group, sc, 0, 0);
    result_score = sc->best_score;
  }

  sc->ClearCounts();
  return result_score;
}

std::vector<uint32_t> RankHybridPinyin(
    IdsStore& store,
    std::vector<uint32_t> cands,
    const std::vector<std::string>& normalized,
    const std::vector<std::string>& raw,
    const InputCodec& codec,
    const hash_set<uint32_t>* exact_ids,
    const hash_set<uint32_t>* ordered_exact_ids,
    size_t score_limit,
    size_t max_results,
    const hash_set<uint32_t>* alt_exact_ids = nullptr,
    const hash_set<uint32_t>* alt_ordered_exact_ids = nullptr) {
  if (cands.size() <= 1 || normalized.empty())
    return cands;

  PinyinTermAlts unique_groups;
  std::vector<size_t> term_to_group;
  if (!BuildPinyinAlternatives(store, codec, normalized, &unique_groups,
                               &term_to_group)) {
    return RankHybrid(store, std::move(cands), normalized, raw, exact_ids,
                      ordered_exact_ids, score_limit, alt_exact_ids,
                      alt_ordered_exact_ids);
  }

  PinyinScoreScratch scratch(store.NTokens(), term_to_group.size());
  const bool allow_miss_prune = normalized.size() >= 2;
  const size_t zero_miss_cap =
      max_results > 0 ? std::max<size_t>(max_results, 60) : 150;
  size_t zero_miss_count = 0;

  return RankWithScorer(
      store, std::move(cands), normalized, raw, exact_ids, ordered_exact_ids,
      score_limit,
      [&](uint32_t id) {
        bool prune_miss = allow_miss_prune && zero_miss_count >= zero_miss_cap;
        int64_t top_score =
            ScorePinyinCandidate(store, id, unique_groups, term_to_group, true,
                                 &scratch, prune_miss);
        bool atom_prune = prune_miss || (top_score >= 20000000);
        int64_t atom_score =
            ScorePinyinCandidate(store, id, unique_groups, term_to_group, false,
                                 &scratch, atom_prune);
        int64_t sc = std::max(top_score, atom_score);
        int64_t blk_bonus = ExactBlockBonus(store.Hot(id).block);
        bool primary_exact = sc >= kExactBase + blk_bonus;
        if (!primary_exact &&
            ((alt_exact_ids && alt_exact_ids->count(id)) || sc < 20000000)) {
          store.ForEachAltTree(
              id, [&](const uint16_t* alt_leaves, uint16_t alt_ln,
                      const uint16_t* alt_atoms, uint16_t alt_an) {
                int64_t at = ScorePinyinCandidate(
                    store, id, unique_groups, term_to_group, true, &scratch,
                    prune_miss, alt_leaves, alt_ln);
                bool alt_atom_prune = prune_miss || (at >= 20000000);
                int64_t aa = ScorePinyinCandidate(
                    store, id, unique_groups, term_to_group, false, &scratch,
                    alt_atom_prune, alt_atoms, alt_an);
                int64_t asc = std::max(at, aa);
                if (asc >= kExactBase + blk_bonus)
                  asc -= kExactAltPenalty;
                if (asc > sc)
                  sc = asc;
                return true;
              });
        }
        if (sc >= 20000000)
          ++zero_miss_count;
        return sc;
      },
      alt_exact_ids, alt_ordered_exact_ids);
}

// I 模式单音节完整读音：把该读音的部件本身排到候选最前面（基本/扩A 优先）。
std::vector<uint32_t> CollectComponentFront(
    IdsStore& store,
    const std::vector<std::string>& normalized,
    const rime::hash_set<int>* disabled_blocks,
    const InputCodec& codec) {
  std::vector<uint32_t> out;
  if (normalized.size() != 1 || !IsAsciiCodeOnly(normalized[0]))
    return out;

  const std::string lower = AsciiLower(normalized[0]);
  std::vector<uint16_t> tokens;
  auto it = store.py_map().find(lower);
  if (it != store.py_map().end()) {
    tokens = it->second;
  } else {
    auto decoded = codec.DecodeExact(lower);
    if (decoded.empty())
      return out;
    std::vector<const std::vector<uint16_t>*> lists;
    size_t max_len = 0;
    for (const auto& py : decoded) {
      auto mit = store.py_map().find(py);
      if (mit != store.py_map().end() && !mit->second.empty()) {
        lists.push_back(&mit->second);
        max_len = std::max(max_len, mit->second.size());
      }
    }
    for (size_t col = 0; col < max_len; ++col) {
      for (const auto* list : lists) {
        if (col < list->size())
          tokens.push_back((*list)[col]);
      }
    }
  }
  if (tokens.empty())
    return out;

  std::vector<uint32_t> other_blk;
  hash_set<uint32_t> seen;
  for (uint16_t t : tokens) {
    uint32_t cp = store.TokenCp(t);
    uint32_t id = cp ? store.IdOfCp(cp) : kInvalidId;
    if (id == kInvalidId || !seen.insert(id).second)
      continue;
    int blk = static_cast<int>(store.Hot(id).block);
    if (disabled_blocks && disabled_blocks->count(blk))
      continue;
    if (blk <= 1) {
      out.push_back(id);
      if (out.size() >= kMaxComponentFront)
        break;
    } else {
      other_blk.push_back(id);
    }
  }
  for (uint32_t id : other_blk) {
    if (out.size() >= kMaxComponentFront)
      break;
    out.push_back(id);
  }
  return out;
}

// 按部件叶子列表检索“包含这些部件”的字。
// 普通多项检索与纯减法后的扩展检索共用，保证两者排序/过滤一致。
std::vector<uint32_t> SearchByLeaves(IdsStore& store,
                                     const std::vector<std::string>& leaves,
                                     const InputCodec* codec,
                                     size_t max_results,
                                     const rime::hash_set<int>* disabled_blocks,
                                     const ExcludeEntries& exclude_entries,
                                     bool allow_prefix = false,
                                     bool pinyin_terms = false) {
  std::vector<std::string> normalized;
  for (const auto& raw : leaves) {
    std::string n;
    if (pinyin_terms && codec)
      n = NormalizePinyinTerm(raw, *codec);
    else if (codec)
      n = NormalizeComponent(raw, *codec);
    else
      n = NormalizeHanziComponent(raw);
    if (!n.empty())
      normalized.push_back(n);
  }
  if (normalized.empty())
    return {};

  std::vector<std::string> order;
  std::vector<int> counts;
  order.reserve(normalized.size());
  counts.reserve(normalized.size());
  for (const auto& n : normalized) {
    bool found = false;
    for (size_t i = 0; i < order.size(); ++i) {
      if (order[i] == n) {
        counts[i] += 1;
        found = true;
        break;
      }
    }
    if (!found) {
      order.push_back(n);
      counts.push_back(1);
    }
  }

  const size_t keep_k = std::max<size_t>(max_results, 600);
  bool pre_filtered = false;
  std::vector<uint32_t> cands;
  if (order.size() == 1) {
    std::vector<PostingRef> entries =
        KeysForTerm(store, order[0], counts[0], codec, allow_prefix,
                    pinyin_terms || store.has_py_post());
    const bool use_freq_full = store.id_sorted_by_freq();
    auto is_blocked = [&](uint32_t id) {
      if (disabled_blocks &&
          disabled_blocks->count(static_cast<int>(store.Hot(id).block))) {
        return true;
      }
      if (!exclude_entries.empty() &&
          ContainsExcluded(store, exclude_entries, id)) {
        return true;
      }
      return false;
    };
    if (entries.size() == 1) {
      const PostingRef& pr = entries[0];
      if (use_freq_full || pr.entry->head_cnt == 0) {
        cands.reserve(keep_k);
        store.ForEachFull(
            *pr.entry,
            [&](uint32_t id) {
              if (!is_blocked(id)) {
                cands.push_back(id);
                if (cands.size() >= keep_k)
                  return false;
              }
              return true;
            },
            pr.base);
        pre_filtered = use_freq_full;
      } else {
        const uint32_t* head = store.HeadIds(*pr.entry);
        cands.assign(head, head + pr.entry->head_cnt);
      }
    } else if (!entries.empty()) {
      hash_set<uint32_t> seen;
      const size_t cap = std::max<size_t>(max_results * 16, 1200);
      if (use_freq_full) {
        const size_t per_entry_cap = std::max<size_t>(cap / entries.size(), 64);
        for (const PostingRef& pr : entries) {
          size_t taken = 0;
          store.ForEachFull(
              *pr.entry,
              [&](uint32_t id) {
                if (!is_blocked(id) && seen.insert(id).second) {
                  cands.push_back(id);
                  if (++taken >= per_entry_cap)
                    return false;
                }
                return true;
              },
              pr.base);
        }
        std::sort(cands.begin(), cands.end());
        if (cands.size() > keep_k)
          cands.resize(keep_k);
        pre_filtered = true;
      } else {
        uint32_t max_h = 0;
        for (const PostingRef& pr : entries)
          max_h = std::max(max_h, pr.entry->head_cnt);
        const uint32_t step = 16;
        for (uint32_t off = 0; off < max_h && cands.size() < cap; off += step) {
          for (const PostingRef& pr : entries) {
            if (pr.entry->head_cnt == 0)
              continue;
            const uint32_t* head = store.HeadIds(*pr.entry);
            uint32_t hi = std::min(pr.entry->head_cnt, off + step);
            for (uint32_t i = off; i < hi; ++i) {
              if (seen.insert(head[i]).second) {
                cands.push_back(head[i]);
                if (cands.size() >= cap)
                  break;
              }
            }
            if (cands.size() >= cap)
              break;
          }
        }
      }
    }
  } else {
    std::shared_ptr<const std::vector<uint64_t>> allowed_words;
    if (disabled_blocks && !disabled_blocks->empty() &&
        store.id_sorted_by_freq()) {
      allowed_words = store.GetAllowedWords(*disabled_blocks);
    }
    std::vector<uint64_t> ex_words;
    const std::vector<uint64_t>* ex_ptr = nullptr;
    if (!exclude_entries.empty() && store.id_sorted_by_freq()) {
      const uint32_t words = store.word_count();
      const uint32_t nchars = store.num_chars();
      ex_words.assign(words, 0);
      for (const PostingRef& pr : exclude_entries.postings) {
        const KeyEntry* e = pr.entry;
        if (e->kind == 1) {
          const uint64_t* src = store.FullWords(*e, pr.base);
          for (uint32_t w = 0; w < words; ++w)
            ex_words[w] |= src[w];
        } else {
          const uint32_t* a = store.FullIds(*e, pr.base);
          for (uint32_t k = 0; k < e->full_cnt; ++k) {
            uint32_t id = a[k];
            if (id < nchars)
              ex_words[id >> 6] |= 1ULL << (id & 63);
          }
        }
      }
      for (uint32_t id : exclude_entries.self_ids) {
        if (id < nchars)
          ex_words[id >> 6] |= 1ULL << (id & 63);
      }
      ex_ptr = &ex_words;
    }
    cands = IntersectPostings(store, order, counts, codec, allow_prefix, keep_k,
                              allowed_words.get(), ex_ptr, &pre_filtered,
                              pinyin_terms || store.has_py_post());
  }
  if (!pre_filtered) {
    if (disabled_blocks) {
      cands.erase(
          std::remove_if(cands.begin(), cands.end(),
                         [&](uint32_t id) {
                           return disabled_blocks->count(static_cast<int>(
                                      store.Hot(id).block)) > 0;
                         }),
          cands.end());
    }
    RemoveExcluded(store, exclude_entries, &cands);
    if (order.size() >= 2 && cands.size() > keep_k) {
      std::partial_sort(cands.begin(), cands.begin() + keep_k, cands.end(),
                        [&](uint32_t a, uint32_t b) {
                          uint32_t fa = store.Hot(a).freq;
                          uint32_t fb = store.Hot(b).freq;
                          if (fa != fb)
                            return fa > fb;
                          return a < b;
                        });
      cands.resize(keep_k);
    }
  }

  // 顶层叶子多重集精确匹配：不依赖字频 head，也不受普通候选打分上限影响。
  // I 模式先把拼音音节展开为部件 token，再查结构；O 模式继续按汉字部件查。
  std::vector<uint32_t> exact;
  std::vector<uint32_t> alt_exact;
  hash_set<uint32_t> ordered_exact;
  hash_set<uint32_t> alt_ordered_exact;
  if (pinyin_terms && codec) {
    CollectExactStructures(store, normalized, true, *codec, &exact,
                           &ordered_exact, &alt_exact, &alt_ordered_exact);
  } else {
    std::vector<uint16_t> struct_tokens;
    bool struct_ok = true;
    for (const auto& n : normalized) {
      uint16_t t = store.ResolveTerm(n);
      if (t == kNoToken) {
        struct_ok = false;
        break;
      }
      struct_tokens.push_back(t);
    }
    if (struct_ok)
      store.LookupLeafStructureSplit(struct_tokens, &exact, &alt_exact);
  }
  auto filter_and_exclude = [&](std::vector<uint32_t>* vec) {
    if (disabled_blocks) {
      vec->erase(
          std::remove_if(vec->begin(), vec->end(),
                         [&](uint32_t id) {
                           return disabled_blocks->count(static_cast<int>(
                                      store.Hot(id).block)) > 0;
                         }),
          vec->end());
    }
    RemoveExcluded(store, exclude_entries, vec);
  };
  filter_and_exclude(&exact);
  filter_and_exclude(&alt_exact);

  hash_set<uint32_t> exact_set;
  exact_set.reserve(exact.size());
  hash_set<uint32_t> alt_exact_set;
  alt_exact_set.reserve(alt_exact.size());
  std::vector<uint32_t> merged;
  merged.reserve(exact.size() + alt_exact.size() + cands.size());
  for (uint32_t id : exact) {
    if (exact_set.insert(id).second)
      merged.push_back(id);
  }
  for (uint32_t id : alt_exact) {
    if (!exact_set.count(id) && alt_exact_set.insert(id).second)
      merged.push_back(id);
  }
  if (!ordered_exact.empty()) {
    for (auto it = ordered_exact.begin(); it != ordered_exact.end();) {
      if (exact_set.count(*it))
        ++it;
      else
        it = ordered_exact.erase(it);
    }
  }
  if (!alt_ordered_exact.empty()) {
    for (auto it = alt_ordered_exact.begin(); it != alt_ordered_exact.end();) {
      if (alt_exact_set.count(*it))
        ++it;
      else
        it = alt_ordered_exact.erase(it);
    }
  }
  hash_set<uint32_t> seen = exact_set;
  seen.insert(alt_exact_set.begin(), alt_exact_set.end());
  for (uint32_t id : cands) {
    if (seen.insert(id).second)
      merged.push_back(id);
  }
  cands.swap(merged);

  size_t score_limit = 600;
  size_t total_exact = exact_set.size() + alt_exact_set.size();
  if (total_exact > 0)
    score_limit = std::min<size_t>(cands.size(), 600 + total_exact);
  if (pinyin_terms && codec) {
    cands = RankHybridPinyin(
        store, std::move(cands), normalized, leaves, *codec,
        exact_set.empty() ? nullptr : &exact_set,
        ordered_exact.empty() ? nullptr : &ordered_exact, score_limit,
        max_results, alt_exact_set.empty() ? nullptr : &alt_exact_set,
        alt_ordered_exact.empty() ? nullptr : &alt_ordered_exact);
  } else {
    cands = RankHybrid(
        store, std::move(cands), normalized, leaves,
        exact_set.empty() ? nullptr : &exact_set,
        ordered_exact.empty() ? nullptr : &ordered_exact, score_limit,
        alt_exact_set.empty() ? nullptr : &alt_exact_set,
        alt_ordered_exact.empty() ? nullptr : &alt_ordered_exact);
  }

  // I 模式单音节完整读音：该读音的部件本身排在最前。
  if (pinyin_terms && codec) {
    std::vector<uint32_t> front =
        CollectComponentFront(store, normalized, disabled_blocks, *codec);
    if (!front.empty()) {
      RemoveExcluded(store, exclude_entries, &front);
      hash_set<uint32_t> seen_front;
      std::vector<uint32_t> with_front;
      with_front.reserve(front.size() + cands.size());
      for (uint32_t id : front) {
        if (seen_front.insert(id).second)
          with_front.push_back(id);
      }
      for (uint32_t id : cands) {
        if (seen_front.insert(id).second)
          with_front.push_back(id);
      }
      cands.swap(with_front);
    }
  }

  if (cands.size() > max_results)
    cands.resize(max_results);
  return cands;
}

}  // namespace

const hash_set<std::string>& AtomicComponents() {
  return AtomicComponentsInternal();
}

std::vector<uint32_t> SearchComponents(
    IdsStore& store,
    const std::string& query,
    const InputCodec& codec,
    size_t max_results,
    const rime::hash_set<int>* disabled_blocks) {
  std::string lower = AsciiLower(query);
  // I 模式只接受编码串；汉字等非 ASCII 输入不在该模式支持范围内。
  for (unsigned char c : lower) {
    if (c >= 0x80)
      return {};
  }
  std::vector<std::string> leaves = codec.Segment(lower);
  if (leaves.empty())
    return {};
  return SearchByLeaves(store, leaves, &codec, max_results, disabled_blocks, {},
                        /*allow_prefix=*/true, /*pinyin_terms=*/true);
}

namespace {

struct RpnValue {
  std::vector<std::string> components;
  std::vector<std::string> excludes;
  bool has_sub = false;
  bool plus_after_sub = false;
};

struct RpnEvaluation {
  std::vector<std::string> components;
  std::vector<std::string> excludes;
};

bool EvaluateRpnLayers(IdsStore& store,
                       const std::vector<std::string>& layers,
                       RpnEvaluation* out,
                       bool* pure_sub,
                       bool* has_sub);

bool IsOperandSeparator(char c) {
  return c == '\'' || c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
         c == '.' || c == '_';
}

// 把一个状态层展开成一个操作数：汉字串按字符拆分为同一操作数的多个部件；
// 若层内自带后缀运算符，则递归按 RPN 求值。O 模式不接受 ASCII 编码操作数。
bool ExpandRpnOperand(IdsStore& store, const std::string& raw, RpnValue* out) {
  if (!out)
    return false;
  std::string s;
  for (char c : StripSpace(raw)) {
    if (!IsOperandSeparator(c))
      s.push_back(c);
  }
  if (s.empty())
    return false;

  std::vector<std::string> tokens;
  bool has_operator = false;
  size_t i = 0;
  while (i < s.size()) {
    char c = s[i];
    if (c == '+' || c == '-' || c == '!') {
      tokens.emplace_back(1, c);
      has_operator = true;
      ++i;
      continue;
    }
    if (static_cast<unsigned char>(c) < 0x80)
      return false;  // ASCII 编码或其他非汉字字符不属于 O 模式操作数。
    size_t start = i;
    uint32_t cp = DecodeNext(s, &i);
    if (i == start || cp == 0 || !IsComponentChar(cp))
      return false;
    tokens.push_back(s.substr(start, i - start));
  }
  if (tokens.empty())
    return false;

  if (!has_operator) {
    out->components = std::move(tokens);
    return true;
  }

  RpnEvaluation inner;
  bool inner_pure_sub = false;
  bool inner_has_sub = false;
  if (!EvaluateRpnLayers(store, tokens, &inner, &inner_pure_sub,
                         &inner_has_sub))
    return false;
  out->components = std::move(inner.components);
  out->excludes = std::move(inner.excludes);
  out->has_sub = inner_has_sub;
  out->plus_after_sub = inner_has_sub && !inner_pure_sub;
  return true;
}

// 逆波兰后缀求值。运算符栈不足时返回 false。
bool EvaluateRpnLayers(IdsStore& store,
                       const std::vector<std::string>& tokens,
                       RpnEvaluation* out,
                       bool* pure_sub,
                       bool* has_sub) {
  if (!out || !pure_sub || !has_sub)
    return false;

  std::vector<RpnValue> stack;
  std::vector<std::string> global_excludes;

  for (const auto& token : tokens) {
    if (token == "+" || token == "-") {
      if (stack.size() < 2)
        return false;
      RpnValue b = std::move(stack.back());
      stack.pop_back();
      RpnValue a = std::move(stack.back());
      stack.pop_back();
      if (token == "+") {
        if (a.has_sub || b.has_sub)
          a.plus_after_sub = true;
        a.has_sub = a.has_sub || b.has_sub;
        a.plus_after_sub = a.plus_after_sub || b.plus_after_sub;
        a.components.insert(a.components.end(), b.components.begin(),
                            b.components.end());
        a.excludes.insert(a.excludes.end(), b.excludes.begin(),
                          b.excludes.end());
      } else {
        for (const auto& item : b.components)
          a.components = ApplySingleSubtraction(store, a.components, item);
        a.has_sub = true;
        a.plus_after_sub = a.plus_after_sub || b.plus_after_sub;
        a.excludes.insert(a.excludes.end(), b.excludes.begin(),
                          b.excludes.end());
      }
      stack.push_back(std::move(a));
    } else if (token == "!") {
      if (stack.empty())
        return false;
      RpnValue value = std::move(stack.back());
      stack.pop_back();
      global_excludes.insert(global_excludes.end(), value.components.begin(),
                             value.components.end());
      global_excludes.insert(global_excludes.end(), value.excludes.begin(),
                             value.excludes.end());
    } else {
      RpnValue item;
      if (!ExpandRpnOperand(store, token, &item))
        return false;
      stack.push_back(std::move(item));
    }
  }

  bool result_has_sub = false;
  bool result_plus_after_sub = false;
  out->components.clear();
  for (const auto& value : stack) {
    global_excludes.insert(global_excludes.end(), value.excludes.begin(),
                           value.excludes.end());
    result_has_sub = result_has_sub || value.has_sub;
    result_plus_after_sub = result_plus_after_sub || value.plus_after_sub;
  }

  // 结尾是减法且栈内仍有多个操作数时，候选显示栈顶（刚算出的差值），
  // 而不是把互不相容的栈值按“同时包含”求交导致候选为空。
  const bool last_is_sub = !tokens.empty() && tokens.back() == "-";
  if (last_is_sub && stack.size() > 1) {
    const RpnValue& top = stack.back();
    out->components = top.components;
    *has_sub = top.has_sub;
    *pure_sub = top.has_sub && !top.plus_after_sub;
  } else {
    for (const auto& value : stack) {
      out->components.insert(out->components.end(), value.components.begin(),
                             value.components.end());
    }
    *has_sub = result_has_sub;
    *pure_sub = (stack.size() == 1 && result_has_sub && !result_plus_after_sub);
  }
  out->excludes = std::move(global_excludes);
  return true;
}

}  // namespace

bool HasIdcInStr(const std::string& s) {
  size_t i = 0;
  while (i < s.size()) {
    uint32_t cp = DecodeNext(s, &i);
    if (IsIdc(cp))
      return true;
  }
  return false;
}

std::vector<std::string> CollectRecursiveComponents(IdsStore& store,
                                                    const std::string& ch) {
  std::vector<std::string> out;
  hash_set<std::string> seen;
  hash_set<uint32_t> visited;
  std::vector<std::pair<std::string, int>> queue;
  queue.emplace_back(ch, 0);
  size_t head = 0;
  while (head < queue.size()) {
    std::string comp = std::move(queue[head].first);
    int depth = queue[head].second;
    ++head;
    if (depth > 6 || Utf8Length(comp) != 1)
      continue;
    size_t pos = 0;
    uint32_t cp = DecodeNext(comp, &pos);
    if (!cp)
      continue;
    uint32_t id = store.IdOfCp(cp);
    if (id == kInvalidId || !visited.insert(id).second)
      continue;
    const uint8_t* py_ptr = nullptr;
    uint16_t py_len = 0;
    const uint8_t* ids_ptr = nullptr;
    uint16_t ids_len = 0;
    store.Cold(id, &py_ptr, &py_len, &ids_ptr, &ids_len);
    std::string ids_str(reinterpret_cast<const char*>(ids_ptr), ids_len);
    if (ids_str.empty() || !HasIdcInStr(ids_str))
      continue;
    const uint16_t* tokens = nullptr;
    uint16_t n = 0;
    store.Leaves(id, &tokens, &n);
    for (uint16_t i = 0; i < n; ++i) {
      uint16_t t = tokens[i];
      std::string_view sv = store.TokenStr(t);
      if (sv.empty() || sv == comp)
        continue;
      std::string s(sv);
      if (seen.insert(s).second)
        out.push_back(s);
      if (!store.IsAtomicToken(t) &&
          !store.IsAtomicToken(store.CanonToken(t))) {
        queue.emplace_back(std::move(s), depth + 1);
      }
    }
  }
  if (out.empty())
    out.push_back(ch);
  return out;
}

std::vector<std::string> SplitComponentExpression(
    const std::string& expression,
    const ComponentOperators& ops) {
  std::vector<std::string> tokens;
  size_t i = 0;
  while (i < expression.size()) {
    size_t start = i;
    uint32_t cp = DecodeNext(expression, &i);
    if (i == start || cp == 0)
      return {};
    std::string token = expression.substr(start, i - start);
    char canonical = ops.Canonical(token);
    if (canonical) {
      tokens.emplace_back(1, canonical);
      continue;
    }
    if (cp < 0x80 || !IsComponentChar(cp))
      return {};
    tokens.push_back(std::move(token));
  }
  return tokens;
}

namespace {

std::vector<std::vector<std::string>> ExpandOnewayVariants(
    const std::vector<std::string>& components) {
  static const std::pair<const char*, const char*> kOneway[] = {
      {"口", "囗"},
      {"日", "曰"},
      {"八", "丷"},
  };
  std::vector<std::vector<std::string>> variants;
  for (size_t i = 0; i < components.size(); ++i) {
    for (const auto& kv : kOneway) {
      if (components[i] == kv.first) {
        std::vector<std::string> copy = components;
        copy[i] = kv.second;
        variants.push_back(std::move(copy));
      }
    }
  }
  return variants;
}

std::vector<hash_set<uint16_t>> CollectStrictTokenSets(
    const IdsStore& store,
    const std::vector<std::string>& components) {
  // 偏旁/难打部件严格过滤（⻗ 在 IDS 源中出现 0 次，故不包含）。
  static const std::vector<std::vector<const char*>> kStrictGroups = {
      {"氵", "⺡", "氺"},
      {"灬", "⺣"},
      {"亻", "𠆢", "⺅"},
      {"扌", "龵"},
      {"忄", "⺖", "⺗"},
      {"艹", "⺾", "⻀"},
      {"礻", "⺬", "⺭"},
      {"衤", "𧘇"},
      {"钅", "釒", "⻐"},
      {"饣", "飠", "⻠", "𩙿"},
      {"纟", "糹", "⺰"},
      {"犭"},
      {"辶", "⻌", "⻍"},
      {"阝", "⻖", "⻏"},
      {"攵", "⺙"},
      {"耂", "⺹"},
      {"⻊", "𧾷"},
      {"罒", "网", "⺱", "⺲"},
      {"⺮", "𥫗"},
      {"刂", "⺈", "⺉"},
      {"⺶", "⺷", "𦍌"},
      {"讠", "訁"},
      {"牜", "⺧"},
      {"𰁜"},
      {"曰"},
  };
  std::vector<hash_set<uint16_t>> sets;
  for (const auto& comp : components) {
    for (const auto& grp : kStrictGroups) {
      bool found = false;
      for (const char* member : grp) {
        if (comp == member) {
          found = true;
          break;
        }
      }
      if (!found)
        continue;
      hash_set<uint16_t> tset;
      for (const char* member : grp) {
        uint16_t tid = 0;
        if (store.FindToken(member, &tid))
          tset.insert(tid);
      }
      if (!tset.empty())
        sets.push_back(std::move(tset));
      break;
    }
  }
  return sets;
}

bool CandidateMatchesStrictSets(const IdsStore& store,
                                uint32_t id,
                                const std::vector<hash_set<uint16_t>>& sets) {
  for (const auto& tset : sets) {
    bool matched = false;
    const uint16_t* leaves = nullptr;
    uint16_t leaf_n = 0;
    store.Leaves(id, &leaves, &leaf_n);
    for (uint16_t i = 0; i < leaf_n; ++i) {
      if (tset.count(leaves[i])) {
        matched = true;
        break;
      }
    }
    if (!matched) {
      store.ForEachAltTree(id, [&](const uint16_t* alt_leaves, uint16_t ln,
                                   const uint16_t*, uint16_t) {
        for (uint16_t i = 0; i < ln; ++i) {
          if (tset.count(alt_leaves[i])) {
            matched = true;
            return false;
          }
        }
        return true;
      });
    }
    if (!matched)
      return false;
  }
  return true;
}

}  // namespace

std::vector<uint32_t> SearchHybrid(IdsStore& store,
                                   const std::vector<std::string>& components,
                                   size_t max_results,
                                   const rime::hash_set<int>* disabled_blocks) {
  if (components.empty())
    return {};
  if (components.size() == 2 && Utf8Length(components[0]) == 1 &&
      HasHanChar(components[0]) && components[1] == "-") {
    std::vector<std::string> leaves =
        CollectRecursiveComponents(store, components[0]);
    std::vector<uint32_t> results = PureSubtractionResults(store, leaves);
    if (results.size() > max_results)
      results.resize(max_results);
    return results;
  }

  RpnEvaluation eval;
  bool pure_sub = false;
  bool has_sub = false;
  if (!EvaluateRpnLayers(store, components, &eval, &pure_sub, &has_sub))
    return {};
  std::vector<std::string> current = std::move(eval.components);
  std::vector<std::string> excludes = std::move(eval.excludes);

  ExcludeEntries exclude_entries =
      BuildExcludeEntries(store, excludes, nullptr);

  // 纯减法：先给出剩余部件本身，再同步检索包含这些部件的字。
  // 例如 O达大-：首选 辶，随后列出 边/达/近/连/道 等。
  if (pure_sub && has_sub && !current.empty()) {
    std::vector<uint32_t> results = PureSubtractionResults(store, current);
    RemoveExcluded(store, exclude_entries, &results);
    std::vector<uint32_t> expanded = SearchByLeaves(
        store, current, nullptr, max_results, disabled_blocks, exclude_entries);

    hash_set<uint32_t> seen;
    seen.reserve(results.size() + expanded.size());
    std::vector<uint32_t> merged;
    merged.reserve(
        std::min<size_t>(max_results, results.size() + expanded.size()));
    for (uint32_t id : results) {
      if (merged.size() >= max_results)
        break;
      if (seen.insert(id).second)
        merged.push_back(id);
    }
    for (uint32_t id : expanded) {
      if (merged.size() >= max_results)
        break;
      if (seen.insert(id).second)
        merged.push_back(id);
    }
    return merged;
  }
  if (current.empty())
    return {};

  uint32_t single_self_cp = 0;
  if (components.size() == 1 && Utf8Length(components[0]) == 1 &&
      HasHanChar(components[0])) {
    size_t pos = 0;
    single_self_cp = DecodeNext(components[0], &pos);
  }
  auto strict_sets = CollectStrictTokenSets(store, current);
  size_t fetch_limit = single_self_cp ? (max_results + 1) : max_results;
  if (!strict_sets.empty())
    fetch_limit = std::max<size_t>(fetch_limit * 6, 400);

  auto is_exact_leaf_count = [&](uint32_t id, size_t n) {
    const uint16_t* leaves = nullptr;
    uint16_t leaf_n = 0;
    store.Leaves(id, &leaves, &leaf_n);
    if (leaf_n == n)
      return true;
    bool exact = false;
    store.ForEachAltTree(
        id, [&](const uint16_t*, uint16_t ln, const uint16_t*, uint16_t) {
          if (ln == n) {
            exact = true;
            return false;
          }
          return true;
        });
    return exact;
  };
  std::vector<uint32_t> merged;
  hash_set<uint32_t> seen;
  merged.reserve(max_results);
  auto accept_id = [&](uint32_t id) {
    if (merged.size() >= max_results)
      return true;
    if (seen.count(id))
      return false;
    if (single_self_cp && store.CpOfId(id) == single_self_cp)
      return false;
    if (!strict_sets.empty() &&
        !CandidateMatchesStrictSets(store, id, strict_sets)) {
      return false;
    }
    seen.insert(id);
    merged.push_back(id);
    return merged.size() >= max_results;
  };

  std::vector<uint32_t> results = SearchByLeaves(
      store, current, nullptr, fetch_limit, disabled_blocks, exclude_entries);
  auto oneway_variants = ExpandOnewayVariants(current);
  if (oneway_variants.empty()) {
    for (uint32_t id : results) {
      if (accept_id(id))
        break;
    }
  } else {
    const size_t target_len = current.size();
    auto is_exact_primary_or_atom = [&](uint32_t id, size_t n) {
      const uint16_t* leaves = nullptr;
      uint16_t leaf_n = 0;
      store.Leaves(id, &leaves, &leaf_n);
      if (leaf_n == n)
        return true;
      const uint16_t* atoms = nullptr;
      uint16_t atom_n = 0;
      store.Atomics(id, &atoms, &atom_n);
      if (atom_n == n)
        return true;
      bool exact = false;
      store.ForEachAltTree(
          id, [&](const uint16_t*, uint16_t ln, const uint16_t*, uint16_t) {
            if (ln == n) {
              exact = true;
              return false;
            }
            return true;
          });
      return exact;
    };
    const size_t extra_limit = std::min<size_t>(max_results, 60);
    std::vector<std::vector<uint32_t>> extra_lists;
    extra_lists.reserve(oneway_variants.size());
    for (const auto& variant : oneway_variants) {
      extra_lists.push_back(SearchByLeaves(store, variant, nullptr, extra_limit,
                                           disabled_blocks, exclude_entries));
    }
    size_t last_exact = 0;
    for (size_t i = 0; i < results.size(); ++i) {
      if (is_exact_primary_or_atom(results[i], target_len)) {
        last_exact = i + 1;
      } else {
        break;
      }
    }
    for (size_t i = 0; i < last_exact; ++i) {
      if (accept_id(results[i]))
        break;
    }
    if (merged.size() < max_results) {
      for (const auto& extra : extra_lists) {
        for (uint32_t id : extra) {
          if (store.Hot(id).block == 0 && is_exact_leaf_count(id, target_len) &&
              accept_id(id)) {
            break;
          }
        }
        if (merged.size() >= max_results)
          break;
      }
    }
    if (merged.size() < max_results) {
      for (size_t i = last_exact; i < results.size(); ++i) {
        if (accept_id(results[i]))
          break;
      }
    }
    if (merged.size() < max_results) {
      for (const auto& extra : extra_lists) {
        for (uint32_t id : extra) {
          if (accept_id(id))
            break;
        }
        if (merged.size() >= max_results)
          break;
      }
    }
  }
  return merged;
}

std::vector<uint32_t> GetPinyinCandidates(IdsStore& store,
                                          const std::string& pinyin,
                                          size_t limit) {
  const auto& py_char_map = store.py_char_map();
  if (!py_char_map.empty()) {
    auto it = py_char_map.find(pinyin);
    if (it == py_char_map.end())
      return {};
    if (limit > 0 && it->second.size() > limit) {
      std::vector<uint32_t> ids(it->second.begin(), it->second.begin() + limit);
      return ids;
    }
    return it->second;
  }

  // 兼容旧数据（理论上 v6 不允许缺少 PY_CHAR）。
  auto it = store.py_map().find(pinyin);
  if (it == store.py_map().end())
    return {};
  std::vector<uint32_t> ids;
  hash_set<uint32_t> seen;
  for (uint16_t t : it->second) {
    uint32_t cp = store.TokenCp(t);
    uint32_t id = cp ? store.IdOfCp(cp) : kInvalidId;
    if (id != kInvalidId && seen.insert(id).second)
      ids.push_back(id);
  }
  std::sort(ids.begin(), ids.end(), [&](uint32_t a, uint32_t b) {
    uint32_t fa = store.Hot(a).freq;
    uint32_t fb = store.Hot(b).freq;
    if (fa != fb)
      return fa > fb;
    return a < b;
  });
  if (limit > 0 && ids.size() > limit)
    ids.resize(limit);
  return ids;
}

std::vector<uint32_t> GetComponentCandidates(IdsStore& store,
                                             const std::string& raw_code,
                                             const InputCodec& codec,
                                             size_t limit) {
  std::string code = StripSpace(raw_code);
  code.erase(
      std::remove_if(
          code.begin(), code.end(),
          [](char c) { return c == '\'' || c == '/' || c == '.' || c == '_'; }),
      code.end());
  while (!code.empty() &&
         (code.front() == '-' || code.front() == '+' || code.front() == '!'))
    code.erase(code.begin());
  if (code.empty())
    return {};
  code = AsciiLower(code);
  if (!IsAsciiCodeOnly(code))
    return {};

  // 完整编码优先；否则按编码前缀展开（增量输入）。
  std::vector<std::string> lookups = codec.DecodeExact(code);
  bool exact = !lookups.empty();
  if (!exact)
    lookups = codec.DecodePrefix(code);
  if (lookups.empty())
    return {};
  bool unbounded = exact && lookups.size() == 1;

  const auto& py_char_map = store.py_char_map();
  std::vector<uint32_t> ids;
  hash_set<uint32_t> seen;

  auto add_id = [&](uint32_t id) {
    if (id != kInvalidId && seen.insert(id).second)
      ids.push_back(id);
  };

  if (!py_char_map.empty()) {
    for (const auto& lookup : lookups) {
      auto it = py_char_map.find(lookup);
      if (it == py_char_map.end())
        continue;
      for (uint32_t id : it->second)
        add_id(id);
    }
  } else {
    // 兼容旧数据（理论上 v6 不允许缺少 PY_CHAR）。
    for (const auto& lookup : lookups) {
      auto it = store.py_map().find(lookup);
      if (it == store.py_map().end())
        continue;
      for (uint16_t t : it->second) {
        uint32_t cp = store.TokenCp(t);
        if (cp)
          add_id(store.IdOfCp(cp));
      }
    }
  }

  if (ids.empty())
    return {};

  std::sort(ids.begin(), ids.end(), [&](uint32_t a, uint32_t b) {
    uint32_t fa = store.Hot(a).freq;
    uint32_t fb = store.Hot(b).freq;
    if (fa != fb)
      return fa > fb;
    return a < b;
  });
  if (!unbounded && limit > 0 && ids.size() > limit)
    ids.resize(limit);
  return ids;
}
}  // namespace ids_reverse
