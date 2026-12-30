//
// ids_reverse_translator.cc — ids_reverse 统一检字翻译器（C++，IDS5 v6
// 数据格式，面向查询延迟）。
//
#include "ids_reverse_translator.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

#include <rime/candidate.h>
#include <rime/common.h>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/engine.h>
#include <rime/schema.h>
#include <rime/segmentation.h>
#include <rime/translation.h>

#include "ids_reverse_config.h"
#include "ids_reverse_input.h"
#include "ids_reverse_search.h"
#include "ids_store.h"

namespace ids_reverse {

namespace {

using rime::hash_set;

// ---------------------------------------------------------------------------
// UTF-8 帮助函数
// ---------------------------------------------------------------------------

uint32_t DecodeNext(const std::string& s, size_t* i) {
  size_t n = s.size();
  if (*i >= n)
    return 0;
  unsigned char b1 = static_cast<unsigned char>(s[*i]);
  if (b1 < 0x80) {
    *i += 1;
    return b1;
  }
  if (b1 < 0xE0) {
    if (*i + 1 >= n)
      return 0;
    uint32_t b2 = static_cast<unsigned char>(s[*i + 1]);
    *i += 2;
    return (b1 - 0xC0) * 0x40 + (b2 - 0x80);
  }
  if (b1 < 0xF0) {
    if (*i + 2 >= n)
      return 0;
    uint32_t b2 = static_cast<unsigned char>(s[*i + 1]);
    uint32_t b3 = static_cast<unsigned char>(s[*i + 2]);
    *i += 3;
    return (b1 - 0xE0) * 0x1000 + (b2 - 0x80) * 0x40 + (b3 - 0x80);
  }
  if (*i + 3 >= n)
    return 0;
  uint32_t b2 = static_cast<unsigned char>(s[*i + 1]);
  uint32_t b3 = static_cast<unsigned char>(s[*i + 2]);
  uint32_t b4 = static_cast<unsigned char>(s[*i + 3]);
  *i += 4;
  return (b1 - 0xF0) * 0x40000 + (b2 - 0x80) * 0x1000 + (b3 - 0x80) * 0x40 +
         (b4 - 0x80);
}

uint32_t CpOf(const std::string& ch) {
  size_t i = 0;
  return DecodeNext(ch, &i);
}

std::string CpToUtf8(uint32_t cp) {
  char buf[4];
  size_t n;
  if (cp < 0x80) {
    buf[0] = static_cast<char>(cp);
    n = 1;
  } else if (cp < 0x800) {
    buf[0] = static_cast<char>(0xC0 | (cp >> 6));
    buf[1] = static_cast<char>(0x80 | (cp & 0x3F));
    n = 2;
  } else if (cp < 0x10000) {
    buf[0] = static_cast<char>(0xE0 | (cp >> 12));
    buf[1] = static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
    buf[2] = static_cast<char>(0x80 | (cp & 0x3F));
    n = 3;
  } else {
    buf[0] = static_cast<char>(0xF0 | (cp >> 18));
    buf[1] = static_cast<char>(0x80 | ((cp >> 12) & 0x3F));
    buf[2] = static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
    buf[3] = static_cast<char>(0x80 | (cp & 0x3F));
    n = 4;
  }
  return std::string(buf, n);
}

std::vector<std::string> Utf8Chars(const std::string& s) {
  std::vector<std::string> out;
  size_t i = 0, n = s.size();
  while (i < n) {
    size_t old = i;
    DecodeNext(s, &i);
    if (i == old) {
      out.push_back(s.substr(old, 1));
      i = old + 1;
    } else {
      out.push_back(s.substr(old, i - old));
    }
  }
  return out;
}

std::string Join(const std::vector<std::string>& v, const std::string& sep) {
  std::string r;
  for (size_t i = 0; i < v.size(); ++i) {
    if (i)
      r += sep;
    r += v[i];
  }
  return r;
}

std::string FormatIds(const std::string& raw_ids, const std::string& format) {
  if (format == "unicode" || format.empty()) {
    return raw_ids;
  }
  std::string out;
  size_t i = 0;
  size_t n = raw_ids.size();
  while (i < n) {
    size_t old = i;
    uint32_t cp = DecodeNext(raw_ids, &i);
    if (cp >= 0x2FF0 && cp <= 0x2FFF) {
      if (format == "bracket") {
        static const char* kIdcLabels[] = {
            "[左右]",   "[上下]",   "[左中右]",   "[上中下]",
            "[全包]",   "[上包]",   "[下包]",     "[左包]",
            "[左上包]", "[右上包]", "[左下包]",   "[交叉]",
            "[右包]",   "[右下包]", "[水平翻转]", "[旋转]"};
        out += kIdcLabels[cp - 0x2FF0];
      } else if (format == "plain") {
        // 直接省略 IDC 结构字符
      } else {
        out += raw_ids.substr(old, i - old);
      }
    } else {
      out += raw_ids.substr(old, i - old);
    }
  }
  return out;
}

// 与 ids_text.cc 的 IsComponentChar 保持一致；此处避免包含 ids_text.h
// 造成与匿名命名空间内同名帮助函数的歧义。
bool IsComponentCodePoint(uint32_t cp) {
  if (cp >= 0x2FF0 && cp <= 0x2FFF)
    return false;
  return (cp >= 0x2E80 && cp <= 0x2FDF) || (cp >= 0x31C0 && cp <= 0x31EF) ||
         cp == 0x3007 || (cp >= 0x3400 && cp <= 0x4DBF) ||
         (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0xF900 && cp <= 0xFAFF) ||
         (cp >= 0x20000 && cp <= 0x2FA1F) || (cp >= 0x30000 && cp <= 0x323AF);
}

// 完整部件表达式，例如 木木口! / 森木-；按逆波兰后缀解释。
// 不再接受括号；ASCII 拼音和空白也不属于表达式。
bool IsComponentExpression(const std::string& text,
                           const ComponentOperators& ops) {
  if (text.empty())
    return false;
  size_t count = 0;
  bool has_component = false;
  size_t i = 0;
  while (i < text.size()) {
    size_t start = i;
    uint32_t cp = DecodeNext(text, &i);
    if (i == start || cp == 0)
      return false;
    std::string token = text.substr(start, i - start);
    if (ops.Canonical(token)) {
      ++count;
      if (count > 32)
        return false;
      continue;
    }
    if (cp < 0x80 || !IsComponentCodePoint(cp))
      return false;
    has_component = true;
    ++count;
    if (count > 32)
      return false;
  }
  return has_component;
}

const char* kBlockNames[17] = {
    "基本",     "扩A",      "扩B",      "扩C",  "扩D",     "扩E",
    "扩F",      "扩G",      "扩H",      "扩I",  "扩J",     "兼容区",
    "兼容补充", "部首补充", "康熙部首", "笔画", "符号标点"};

std::string BuildComment(IdsStore& store,
                         uint32_t id,
                         bool show_pinyin,
                         bool show_ids,
                         bool show_unicode,
                         bool show_block,
                         const std::string& ids_format) {
  const uint8_t* py = nullptr;
  const uint8_t* ids = nullptr;
  uint16_t py_len = 0;
  uint16_t ids_len = 0;
  store.Cold(id, &py, &py_len, &ids, &ids_len);
  const HotRec& hot = store.Hot(id);
  std::vector<std::string> parts;
  if (show_pinyin && py_len > 0) {
    parts.push_back(std::string(reinterpret_cast<const char*>(py), py_len));
  }
  if (show_ids && ids_len > 0) {
    parts.push_back(FormatIds(
        std::string(reinterpret_cast<const char*>(ids), ids_len), ids_format));
  }
  uint32_t cp = store.CpOfId(id);
  if (show_unicode) {
    char buf[8];
    std::snprintf(buf, sizeof(buf), "%04X", cp);
    parts.push_back(buf);
  }
  if (show_block) {
    const char* bname = hot.block < 17 ? kBlockNames[hot.block] : "基本";
    if (hot.block == 16) {
      if (cp >= 0x30A0 && cp <= 0x30FF)
        bname = "片假名";
      else if (cp >= 0x3040 && cp <= 0x309F)
        bname = "平假名";
      else if (cp >= 0x3000 && cp <= 0x303F)
        bname = "符号标点";
      else if (cp == 0x32FF || (cp >= 0x337B && cp <= 0x337F))
        bname = "合字";
      else if (cp >= 0x1D372 && cp <= 0x1D376)
        bname = "正字计数";
      else if (cp >= 0x25A0 && cp <= 0x25FF)
        bname = "几何图形";
      else if (cp >= 0x2B730 && cp <= 0x2B73F)
        bname = "扩C";
      else if (cp >= 0x2B810 && cp <= 0x2B81F)
        bname = "扩D";
    }
    parts.push_back(bname);
  }
  return Join(parts, " ");
}

// 惰性候选列表：仅在翻页 Peek() 命中时才解包 COLD 与拼接 comment，
// 避免一次为全量 60 个候选构建字符串。
class IdsReverseResultTranslation : public rime::Translation {
 public:
  IdsReverseResultTranslation(IdsStore* store,
                              std::vector<uint32_t> results,
                              size_t start_pos,
                              size_t end_pos,
                              bool show_pinyin,
                              bool show_ids,
                              bool show_unicode,
                              bool show_block,
                              std::string ids_format,
                              std::string preedit)
      : store_(store),
        results_(std::move(results)),
        start_pos_(start_pos),
        end_pos_(end_pos),
        show_pinyin_(show_pinyin),
        show_ids_(show_ids),
        show_unicode_(show_unicode),
        show_block_(show_block),
        ids_format_(std::move(ids_format)),
        preedit_(std::move(preedit)) {
    set_exhausted(results_.empty());
  }

  bool Next() override {
    if (exhausted())
      return false;
    current_.reset();
    ++cursor_;
    if (cursor_ >= results_.size()) {
      set_exhausted(true);
      return false;
    }
    return true;
  }

  rime::an<rime::Candidate> Peek() override {
    if (exhausted())
      return nullptr;
    if (!current_) {
      uint32_t id = results_[cursor_];
      std::string ch = CpToUtf8(store_->CpOfId(id));
      std::string comment =
          BuildComment(*store_, id, show_pinyin_, show_ids_, show_unicode_,
                       show_block_, ids_format_);
      current_ = rime::New<rime::SimpleCandidate>(
          "ids_reverse", start_pos_, end_pos_, ch, comment, preedit_);
      current_->set_quality(100.0);
    }
    return current_;
  }

 private:
  IdsStore* store_;
  std::vector<uint32_t> results_;
  size_t cursor_ = 0;
  size_t start_pos_;
  size_t end_pos_;
  bool show_pinyin_;
  bool show_ids_;
  bool show_unicode_;
  bool show_block_;
  std::string ids_format_;
  std::string preedit_;
  rime::an<rime::Candidate> current_;
};

}  // namespace

// ---------------------------------------------------------------------------
// IdsReverseTranslator
// ---------------------------------------------------------------------------

IdsReverseTranslator::IdsReverseTranslator(const rime::Ticket& ticket)
    : rime::Translator(ticket) {
  LoadReverseConfig(ticket, &name_space_, &config_);
}

const InputCodec& IdsReverseTranslator::Codec() {
  if (!codec_)
    codec_ = InputCodec::Get(IdsStore::Instance(), config_);
  return *codec_;
}

bool IdsReverseTranslator::EnsureLoaded() {
  if (!EnsureIdsStoreLoaded(config_))
    return false;
  MergeCustomDisabledBlocks(&config_.disabled_blocks,
                            &config_.disabled_blocks_enabled);
  return true;
}

std::vector<uint32_t> IdsReverseTranslator::Search(const std::string& query_raw,
                                                   const InputCodec& codec) {
  IdsStore& store = IdsStore::Instance();
  const hash_set<int>* disabled =
      config_.disabled_blocks_enabled ? &config_.disabled_blocks : nullptr;
  return SearchComponents(store, query_raw, codec, config_.max_results,
                          disabled);
}

rime::an<rime::Translation> IdsReverseTranslator::BuildSearchCandidates(
    const std::vector<uint32_t>& results,
    const std::string& preedit,
    size_t start_pos,
    size_t end_pos) {
  IdsStore& store = IdsStore::Instance();
  bool show_pinyin = config_.show_pinyin;
  bool show_ids = config_.show_ids;
  bool show_unicode = config_.show_unicode;
  bool show_block = config_.show_block;
  if (engine_ && engine_->context()) {
    rime::Context* ctx = engine_->context();
    if (config_.has_sw_pinyin)
      show_pinyin = ctx->get_option("show_pinyin");
    if (config_.has_sw_ids)
      show_ids = ctx->get_option("show_ids");
    if (config_.has_sw_unicode)
      show_unicode = ctx->get_option("show_unicode");
    if (config_.has_sw_block)
      show_block = ctx->get_option("show_block");
  }
  return rime::New<IdsReverseResultTranslation>(
      &store, results, start_pos, end_pos, show_pinyin, show_ids, show_unicode,
      show_block, config_.ids_format, preedit);
}

rime::an<rime::Translation> IdsReverseTranslator::QuerySearch(
    const std::string& input,
    const rime::Segment& segment) {
  size_t start_pos = segment.start;
  size_t end_pos = segment.end;
  std::string query_raw = input;
  const std::string& prefix = config_.search.prefix;

  if (!prefix.empty()) {
    if (input.compare(0, prefix.size(), prefix) != 0)
      return nullptr;
    query_raw = input.substr(prefix.size());
  }

  if (query_raw.empty()) {
    auto cand = rime::New<rime::SimpleCandidate>(
        "ids_reverse", start_pos, end_pos, "", config_.search.tips,
        input + " " + config_.search.tips);
    auto translation = rime::New<rime::FifoTranslation>();
    translation->Append(cand);
    return translation;
  }

  if (!EnsureLoaded())
    return nullptr;

  std::vector<uint32_t> results = Search(query_raw, Codec());
  if (results.empty())
    return nullptr;
  return BuildSearchCandidates(std::move(results),
                               prefix.empty() ? std::string() : input,
                               start_pos, end_pos);
}

void IdsReverseTranslator::BuildVariantCandidates(
    IdsStore& store,
    uint32_t base_id,
    const std::string& base,
    const std::string& preedit,
    const rime::Segment& segment,
    rime::FifoTranslation* translation) {
  bool show_pinyin = config_.show_pinyin;
  bool show_ids = config_.show_ids;
  bool show_unicode = config_.show_unicode;
  bool show_block = config_.show_block;
  rime::Context* ctx = engine_ ? engine_->context() : nullptr;
  if (ctx) {
    if (config_.has_sw_pinyin)
      show_pinyin = ctx->get_option("show_pinyin");
    if (config_.has_sw_ids)
      show_ids = ctx->get_option("show_ids");
    if (config_.has_sw_unicode)
      show_unicode = ctx->get_option("show_unicode");
    if (config_.has_sw_block)
      show_block = ctx->get_option("show_block");
  }

  const uint32_t* variants = nullptr;
  uint16_t n = 0;
  if (base_id != kInvalidId)
    store.Variants(base_id, &variants, &n);

  if (n == 0) {
    // 无异体字：提示候选，text 为基准字，选中即上屏。
    auto cand = rime::New<rime::SimpleCandidate>("ids_reverse", segment.start,
                                                 segment.end, base,
                                                 "〔无异体字〕", preedit);
    cand->set_quality(100.0);
    translation->Append(cand);
    return;
  }

  // 按 ids_data.bin 中预排好的“权威源共识度 + 关系纯度”顺序输出。
  for (uint16_t i = 0; i < n; ++i) {
    uint32_t vid = variants[i];
    if (vid >= store.num_chars())
      continue;
    std::string text = CpToUtf8(store.CpOfId(vid));
    std::string comment =
        BuildComment(store, vid, show_pinyin, show_ids, show_unicode,
                     show_block, config_.ids_format);
    auto cand = rime::New<rime::SimpleCandidate>(
        "ids_reverse", segment.start, segment.end, text, comment, preedit);
    cand->set_quality(100.0);
    translation->Append(cand);
  }
}

rime::an<rime::Translation> IdsReverseTranslator::QueryHybrid(
    const rime::Segment& segment) {
  rime::Context* ctx = engine_ ? engine_->context() : nullptr;
  if (!ctx || !IsReverseActive(ctx, config_.hybrid.prefix))
    return nullptr;
  bool has_mode = segment.HasTag(config_.tag);
  bool has_component = segment.HasTag("hanzi_component");
  if (!has_mode && !has_component)
    return nullptr;

  HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
  const std::string& pending = st.pending;
  bool variant_pending = EndsWith(pending, config_.variant_trigger);
  const std::string variant_result = ctx->get_property(kVariantsResultProperty);
  if (pending.empty() && st.components.empty() && !variant_pending &&
      variant_result.empty()) {
    return nullptr;
  }

  if (!EnsureLoaded())
    return nullptr;

  IdsStore& store = IdsStore::Instance();
  auto translation = rime::New<rime::FifoTranslation>();
  bool variant_result_stage = false;
  if (!variant_pending && !variant_result.empty()) {
    if (EndsWith(pending, variant_result)) {
      // 结果替换：raw 表达式以异体字结尾。
      variant_result_stage = true;
    } else if (pending.empty() && !st.components.empty()) {
      // 待输入原字替换：异体字已作为最后一个部件加入状态。
      variant_result_stage = (st.components.back() == variant_result);
    }
  }
  if (variant_result_stage) {
    // 结果替换后的异体字作为当前结果候选，而不是把
    // “前置部件 + 异体字”重新解析成多部件查询。
    uint32_t cp = CpOf(variant_result);
    uint32_t id = cp ? store.IdOfCp(cp) : kInvalidId;
    std::string comment;
    if (id != kInvalidId) {
      bool show_pinyin = config_.show_pinyin;
      bool show_ids = config_.show_ids;
      bool show_unicode = config_.show_unicode;
      bool show_block = config_.show_block;
      if (config_.has_sw_pinyin)
        show_pinyin = ctx->get_option("show_pinyin");
      if (config_.has_sw_ids)
        show_ids = ctx->get_option("show_ids");
      if (config_.has_sw_unicode)
        show_unicode = ctx->get_option("show_unicode");
      if (config_.has_sw_block)
        show_block = ctx->get_option("show_block");
      comment = BuildComment(store, id, show_pinyin, show_ids, show_unicode,
                             show_block, config_.ids_format);
    }
    // 部件形式的状态末尾带有分隔引号，用空 preedit 隐藏它；
    // raw 表达式形式则保留原始输入作为 preedit。
    std::string preedit = pending.empty() ? "\t" : std::string();
    auto cand = rime::New<rime::SimpleCandidate>("ids_reverse", segment.start,
                                                 segment.end, variant_result,
                                                 comment, preedit);
    cand->set_quality(100.0);
    translation->Append(cand);
    return translation;
  }

  if (variant_pending) {
    // 异体字查询：基准字由 processor 写入 property。
    // 允许 O葵/ 这种尚未加入正向部件的单字候选查询。
    std::string base = ctx->get_property(kVariantsProperty);
    if (!base.empty()) {
      uint32_t cp = CpOf(base);
      uint32_t base_id = cp ? store.IdOfCp(cp) : kInvalidId;
      // 触发符前仍有输入时，基准字会被候选 preedit 替换，需要一并显示；
      // 若基准字已由前一段显示（O艹癸 → /），则只显示触发符。
      const std::string query =
          pending.substr(0, pending.size() - config_.variant_trigger.size());
      std::string preedit = config_.variant_trigger + "\t";
      if (!query.empty())
        preedit = base + config_.variant_trigger + "\t";
      BuildVariantCandidates(store, base_id, base, preedit, segment,
                             translation.get());
    }
  } else if (pending.empty() && !st.components.empty()) {
    if (st.components.size() == 2 && st.components[1] == "=" &&
        Utf8Chars(st.components[0]).size() == 1) {
      const std::string& base = st.components[0];
      size_t pos = 0;
      uint32_t cp = DecodeNext(base, &pos);
      if (cp && pos == base.size() && IsComponentCodePoint(cp)) {
        uint32_t base_id = store.IdOfCp(cp);
        BuildVariantCandidates(store, base_id, base, "\t", segment,
                               translation.get());
        return translation;
      }
    }
    std::vector<uint32_t> results = SearchHybrid(
        store, st.components, config_.max_results,
        config_.disabled_blocks_enabled ? &config_.disabled_blocks : nullptr);
    if (results.empty())
      return nullptr;
    return BuildSearchCandidates(std::move(results), "\t", segment.start,
                                 segment.end);
  } else if (!pending.empty() && !IsComponentCodePending(pending, config_)) {
    // O 模式直接汉字检索：不依赖拼音编码或拼写代数。
    if (!IsComponentExpression(pending, config_.operators))
      return nullptr;
    std::vector<std::string> tokens =
        SplitComponentExpression(pending, config_.operators);
    if (tokens.empty())
      return nullptr;
    std::vector<std::string> components = st.components;
    components.insert(components.end(), tokens.begin(), tokens.end());
    std::vector<uint32_t> results = SearchHybrid(
        store, components, config_.max_results,
        config_.disabled_blocks_enabled ? &config_.disabled_blocks : nullptr);
    if (results.empty())
      return nullptr;
    return BuildSearchCandidates(std::move(results), pending, segment.start,
                                 segment.end);
  }

  if (translation->size() == 0)
    return nullptr;
  return translation;
}

rime::an<rime::Translation> IdsReverseTranslator::Query(
    const std::string& input,
    const rime::Segment& segment) {
  if (segment.HasTag(config_.tag) && StartsWith(input, config_.search.prefix))
    return QuerySearch(input, segment);
  return QueryHybrid(segment);
}

}  // namespace ids_reverse
