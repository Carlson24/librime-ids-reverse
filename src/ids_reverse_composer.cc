//
// ids_reverse_composer.cc — ids_reverse 原生 processor / segmentor / filter。
//
#include "ids_reverse_composer.h"

#include <algorithm>
#include <cctype>
#include <string>
#include <vector>

#include <rime/candidate.h>
#include <rime/engine.h>
#include <rime/key_event.h>
#include <rime/key_table.h>
#include <rime/menu.h>
#include <rime/schema.h>
#include <rime/segmentation.h>

#include "ids_reverse_config.h"
#include "ids_reverse_input.h"
#include "ids_store.h"
#include "ids_text.h"

namespace ids_reverse {

namespace {

using rime::an;
using rime::Candidate;
using rime::Context;
using rime::New;
using rime::Segment;
using rime::Segmentation;

// 判断单字是否有异体字；数据尚未加载时保持原有行为。
bool HasVariants(const std::string& text) {
  IdsStore& store = IdsStore::Instance();
  if (!store.loaded())
    return true;
  size_t pos = 0;
  uint32_t cp = DecodeNext(text, &pos);
  if (!cp || pos != text.size())
    return false;
  uint32_t id = store.IdOfCp(cp);
  if (id == kInvalidId)
    return false;
  const uint32_t* variants = nullptr;
  uint16_t n = 0;
  store.Variants(id, &variants, &n);
  return n > 0;
}

// 按当前已保存的部件层计算表达式栈深度。
// 返回 -1 表示表达式本身已非法。
int RpnStackDepth(const std::vector<std::string>& components) {
  int depth = 0;
  for (const auto& component : components) {
    if (component == "+" || component == "-") {
      if (depth < 2)
        return -1;
      --depth;
    } else if (component == "!") {
      if (depth < 1)
        return -1;
      --depth;
    } else {
      ++depth;
    }
  }
  return depth;
}

bool MatchesReplaceDigitMod(bool ctrl,
                            bool alt,
                            bool shift,
                            const std::string& mod) {
  if (mod.empty())
    return false;
  std::string m = mod;
  std::transform(m.begin(), m.end(), m.begin(), [](unsigned char c) {
    return static_cast<char>(std::tolower(c));
  });
  if (m == "control" || m == "ctrl")
    return ctrl && !alt && !shift;
  if (m == "alt")
    return alt && !ctrl && !shift;
  if (m == "shift")
    return shift && !ctrl && !alt;
  return false;
}

bool MatchesVariantOpKey(const rime::KeyEvent& key_event,
                         const ComponentOperators& ops) {
  if (ops.variant.empty())
    return false;
  const std::string repr = key_event.repr();
  if (repr == ops.variant)
    return true;
  if (ops.variant == "=" &&
      (key_event.keycode() == XK_equal || repr == "equal"))
    return true;
  return false;
}

bool IsSingleCharDecompTrigger(const std::vector<std::string>& components) {
  return components.size() == 1 && Utf8Length(components[0]) == 1 &&
         HasHanChar(components[0]);
}

bool IsSingleCharDecompState(const std::vector<std::string>& components) {
  return components.size() == 2 && Utf8Length(components[0]) == 1 &&
         HasHanChar(components[0]) && components[1] == "-";
}

bool IsSingleCharVariantState(const std::vector<std::string>& components) {
  return components.size() == 2 && Utf8Length(components[0]) == 1 &&
         HasHanChar(components[0]) && components[1] == "=";
}

bool CanApplyRpnOperator(const std::vector<std::string>& components, char op) {
  if (op == '-' && IsSingleCharDecompTrigger(components))
    return true;
  int depth = RpnStackDepth(components);
  if (depth < 0)
    return false;
  return op == '!' ? depth >= 1 : depth >= 2;
}

// 匹配配置中的操作符按键：支持配置字符本身、XKB keysym 编码，以及默认
// '+' 对应的 '=' 键和默认 '!' 对应的 Shift+1。
char MatchesOperatorKey(const rime::KeyEvent& key_event,
                        const ComponentOperators& ops) {
  if (key_event.ctrl() || key_event.alt())
    return '\0';
  const std::string repr = key_event.repr();
  const int code = key_event.keycode();
  auto exact = [&](const std::string& symbol) {
    if (symbol.empty())
      return false;
    if (repr == symbol)
      return true;
    size_t i = 0;
    uint32_t cp = DecodeNext(symbol, &i);
    return cp && i == symbol.size() && code == static_cast<int>(cp);
  };
  // 先按配置字符精确匹配，避免默认 '+' 的 '=' 别名抢占自定义的 '=' 操作符。
  if (exact(ops.plus))
    return '+';
  if (exact(ops.minus))
    return '-';
  if (exact(ops.exclude))
    return '!';
  if (ops.plus == "+" && (code == XK_equal || repr == "equal" || repr == "="))
    return '+';
  if (ops.exclude == "!" && code == XK_1 && key_event.shift())
    return '!';
  return '\0';
}

// 把后缀运算符作为一个独立状态层追加到输入末尾（内部规范记号 + 显示字符）。
void AppendRpnOperator(Context* ctx,
                       const ReverseConfig& config,
                       HybridState* st,
                       char op) {
  std::string token(1, op);
  const std::string& display = config.operators.Symbol(op);
  const std::string shown = display.empty() ? token : display;
  if (!ctx->composition().empty() &&
      ctx->composition().back().HasTag(config.tag)) {
    ctx->ClearNonConfirmedComposition();
  }
  st->components.push_back(token);
  st->codes.push_back(shown);
  SaveHybridState(ctx, st->components, st->codes);
  if (ctx->caret_pos() != ctx->input().size())
    ctx->set_caret_pos(ctx->input().size());
  ctx->set_input(ctx->input() + shown + "'");
  if (ctx->caret_pos() != ctx->input().size())
    ctx->set_caret_pos(ctx->input().size());
}

// 退格后让最后一段重新参与翻译。删除状态层时 composition 会保留上一层的
// 引号段；该段可能仍是 kConfirmed，TranslateSegments 会跳过它，导致状态已
// 更新但候选不再生成。
void RetagLastSegmentForTranslation(Context* ctx, const ReverseConfig& config) {
  while (!ctx->composition().empty() &&
         ctx->composition().back().start == ctx->composition().back().end) {
    ctx->composition().pop_back();
  }
  if (!ctx->composition().empty()) {
    Segment& sep = ctx->composition().back();
    sep.tags.clear();
    sep.tags.insert(config.tag);
    sep.tags.insert(kResultSegmentTag);
    sep.status = Segment::kVoid;
  }
  ctx->set_input(ctx->input());
}

// 多字候选作为一层组件保存；退格时先从层内删除最后一个 UTF-8 字符。
bool ShortenLastComponentChar(HybridState* st, const ComponentOperators& ops) {
  if (!st || st->components.empty() || st->codes.empty())
    return false;
  std::string& component = st->components.back();
  std::string& code = st->codes.back();
  if (component == code) {
    size_t bytes = LastUtf8CharBytes(component);
    if (bytes == 0 || bytes >= component.size())
      return false;
    component.resize(component.size() - bytes);
    code = component;
    return true;
  }
  // 直接表达式层：components 保存规范运算符，codes 保存配置的显示符号。
  if (NormalizeComponentExpression(code, ops) != component)
    return false;
  size_t bytes = LastUtf8CharBytes(code);
  if (bytes == 0 || bytes >= code.size())
    return false;
  code.resize(code.size() - bytes);
  component = NormalizeComponentExpression(code, ops);
  return true;
}

std::string BuildHybridInput(const ReverseConfig& config,
                             const std::vector<std::string>& codes) {
  std::string input = config.hybrid.prefix;
  for (const auto& code : codes)
    input += code + "'";
  return input;
}

// 进入 O 模式时临时关闭 _auto_commit；退出 O 模式时恢复。
// 与 Lua 组件的 enter_o_mode / leave_o_mode 保持相同生命周期。
void EnterOMode(Context* ctx) {
  if (!ctx)
    return;
  if (ctx->get_option("_auto_commit")) {
    ctx->set_property(kSavedAutoCommitProperty, "1");
    ctx->set_option("_auto_commit", false);
  }
}

void LeaveOMode(Context* ctx) {
  if (!ctx)
    return;
  if (ctx->get_property(kSavedAutoCommitProperty) == "1") {
    ctx->set_property(kSavedAutoCommitProperty, "");
    ctx->set_option("_auto_commit", true);
  }
}

}  // namespace

// ---------------------------------------------------------------------------
// Processor
// ---------------------------------------------------------------------------

IdsReverseProcessor::IdsReverseProcessor(const rime::Ticket& ticket)
    : Processor(ticket) {
  LoadReverseConfig(ticket, &name_space_, &config_);
  if (!config_.variant_replace_key.empty()) {
    has_variant_replace_key_ =
        variant_replace_key_.Parse(config_.variant_replace_key);
    if (!has_variant_replace_key_) {
      LOG(WARNING) << "ids_reverse: invalid variant_replace_key: '"
                   << config_.variant_replace_key << "'";
    }
  }
  if (!config_.replace_key.empty()) {
    has_replace_key_ = replace_key_.Parse(config_.replace_key);
    if (!has_replace_key_) {
      LOG(WARNING) << "ids_reverse: invalid replace_key: '"
                   << config_.replace_key << "'";
    }
  }
  if (!config_.ids_commit_key.empty()) {
    has_ids_commit_key_ = ids_commit_key_.Parse(config_.ids_commit_key);
    if (!has_ids_commit_key_) {
      LOG(WARNING) << "ids_reverse: invalid ids_commit_key: '"
                   << config_.ids_commit_key << "'";
    }
  }
  Context* ctx = engine_ ? engine_->context() : nullptr;
  if (ctx) {
    select_before_ = ctx->select_notifier().connect(
        [this](Context* c) { OnSelectBefore(c); }, boost::signals2::at_front);
    select_after_ = ctx->select_notifier().connect(
        [this](Context* c) { OnSelectAfter(c); }, boost::signals2::at_back);
    update_connection_ =
        ctx->update_notifier().connect([this](Context* c) { OnUpdate(c); });
  }
}

IdsReverseProcessor::~IdsReverseProcessor() {
  select_before_.disconnect();
  select_after_.disconnect();
  update_connection_.disconnect();
}

void IdsReverseProcessor::OnSelectBefore(Context* ctx) {
  if (!IsReverseActive(ctx, config_.hybrid.prefix))
    return;
  if (ctx->composition().empty())
    return;
  an<Candidate> cand = ctx->GetSelectedCandidate();
  if (!cand)
    return;
  an<Candidate> genuine = Candidate::GetGenuineCandidate(cand);
  const std::string& type = genuine ? genuine->type() : cand->type();
  has_selection_ = true;
  selected_is_result_ = (type == "ids_reverse" || type == "hanzi_result");

  selected_text_ = cand->text();
  selected_component_ = genuine ? genuine->text() : cand->text();
  selected_tail_.clear();
  if (!selected_is_result_) {
    const std::string& input = ctx->input();
    if (cand->end() > 0 && cand->end() < input.size())
      selected_tail_ = input.substr(cand->end());
  }
}

void IdsReverseProcessor::OnSelectAfter(Context* ctx) {
  if (!has_selection_)
    return;
  has_selection_ = false;
  std::string tail = std::move(selected_tail_);
  selected_tail_.clear();

  if (selected_is_result_) {
    engine_->CommitText(selected_text_);
    ctx->set_property(kVariantsProperty, "");
    ctx->set_property(kVariantsResultProperty, "");
    LeaveOMode(ctx);
    ctx->Clear();
  } else {
    ctx->set_property(kVariantsProperty, "");
    ctx->set_property(kVariantsResultProperty, "");
    HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
    std::string text = selected_component_;
    std::string base =
        ctx->input().substr(0, ctx->input().size() - st.pending.size());
    st.components.push_back(text);
    st.codes.push_back(text);
    SaveHybridState(ctx, st.components, st.codes);
    auto& comp = ctx->composition();
    while (!comp.empty() && comp.back().end > base.size()) {
      comp.pop_back();
    }
    ctx->set_input(base + text + "'" + tail);
  }
}

void IdsReverseProcessor::ResetContext(Context* ctx) {
  resetting_ = true;
  ctx->Clear();
  resetting_ = false;
}

void IdsReverseProcessor::OnUpdate(Context* ctx) {
  if (resetting_)
    return;
  if (!IsReverseActive(ctx, config_.hybrid.prefix)) {
    LeaveOMode(ctx);
    if (ctx->input().empty()) {
      if (!ctx->get_property(kHybridStateProperty).empty())
        ctx->set_property(kHybridStateProperty, "");
      if (!ctx->get_property(kVariantsProperty).empty())
        ctx->set_property(kVariantsProperty, "");
      if (!ctx->get_property(kVariantsResultProperty).empty())
        ctx->set_property(kVariantsResultProperty, "");
    }
    return;
  }
  if (!ctx->composition().empty())
    ctx->composition().back().prompt = config_.hybrid.tips;
}

bool IdsReverseProcessor::HandleIdsHotkey(const rime::KeyEvent& key_event,
                                          Context* ctx) {
  if (!has_ids_commit_key_ || !ctx || ctx->composition().empty())
    return false;
  if (!IsReverseActive(ctx, config_.hybrid.prefix))
    return false;
  if (!MatchesKeyEvent(key_event, ids_commit_key_))
    return false;

  Segment& seg = ctx->composition().back();
  if (!seg.menu)
    return false;
  const size_t index = seg.selected_index;
  seg.menu->Prepare(index + 1);
  an<Candidate> cand = seg.GetCandidateAt(index);
  if (!cand || cand->text().empty())
    return false;
  if (!EnsureIdsStoreLoaded(config_))
    return false;
  IdsStore& store = IdsStore::Instance();
  std::string ids = IdsOfText(store, cand->text());
  if (ids.empty())
    return false;
  engine_->CommitText(ids);
  LeaveOMode(ctx);
  ctx->Clear();
  return true;
}

bool IdsReverseProcessor::MatchesKeyEvent(const rime::KeyEvent& key_event,
                                          const rime::KeyEvent& target) const {
  if (!target.keycode())
    return false;
  const int modifier = key_event.modifier() & ~kLockMask;
  const int target_modifier = target.modifier() & ~kLockMask;
  if (modifier != target_modifier)
    return false;
  int keycode = key_event.keycode();
  int target_keycode = target.keycode();
  if (keycode == target_keycode)
    return true;
  // 容忍前端以大小写不同的 keysym 报告组合键。
  auto lower = [](int c) {
    return (c >= 'A' && c <= 'Z') ? c + ('a' - 'A') : c;
  };
  return lower(keycode) == lower(target_keycode);
}

bool IdsReverseProcessor::MatchesVariantReplaceKey(
    const rime::KeyEvent& key_event) const {
  return has_variant_replace_key_ &&
         MatchesKeyEvent(key_event, variant_replace_key_);
}

bool IdsReverseProcessor::MatchesReplaceKey(
    const rime::KeyEvent& key_event) const {
  return has_replace_key_ && MatchesKeyEvent(key_event, replace_key_);
}

bool IdsReverseProcessor::TryReplaceComposition(Context* ctx, size_t index) {
  if (!ctx || !IsReverseActive(ctx, config_.hybrid.prefix))
    return false;
  if (!ctx->HasMenu() || ctx->composition().empty())
    return false;
  Segment& seg = ctx->composition().back();
  if (!seg.menu)
    return false;
  seg.menu->Prepare(index + 1);
  an<Candidate> cand = seg.GetCandidateAt(index);
  if (!cand || cand->text().empty())
    return false;
  an<Candidate> genuine = Candidate::GetGenuineCandidate(cand);
  const std::string text = genuine ? genuine->text() : cand->text();
  if (text.empty() || !HasHanChar(text))
    return false;

  ctx->Clear();
  SaveHybridState(ctx, {text}, {text});
  std::string input = config_.hybrid.prefix + text + "'";
  ctx->set_input(input);
  if (ctx->caret_pos() != ctx->input().size())
    ctx->set_caret_pos(ctx->input().size());
  EnterOMode(ctx);
  return true;
}

bool IdsReverseProcessor::TryReplaceVariant(Context* ctx) {
  if (!ctx || !IsReverseActive(ctx, config_.hybrid.prefix))
    return false;
  if (ctx->get_property(kVariantsProperty).empty())
    return false;
  if (!ctx->HasMenu() || ctx->composition().empty())
    return false;

  HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
  const std::string& trigger = config_.variant_trigger;
  if (!EndsWith(st.pending, trigger))
    return false;

  Segment& seg = ctx->composition().back();
  if (!seg.menu)
    return false;
  size_t index = seg.selected_index;
  seg.menu->Prepare(index + 1);
  an<Candidate> cand = seg.GetCandidateAt(index);
  if (!cand || cand->text().empty() || cand->type() != "ids_reverse")
    return false;

  const std::string base = ctx->get_property(kVariantsProperty);
  const std::string variant = cand->text();
  if (variant == base)
    return true;  // 无异体字提示候选：消费按键，不改变状态。

  std::string pending_query =
      st.pending.substr(0, st.pending.size() - trigger.size());
  const bool result_replacement = pending_query.empty();
  std::string component = variant;

  ctx->set_property(kVariantsProperty, "");
  ctx->set_property(kVariantsResultProperty, variant);

  if (result_replacement) {
    // 替换的是结果候选（O艹癸 → 葵 → /）：保留前置部件文本用于显示，
    // 异体字由 translator 作为当前结果候选输出。
    std::string expression;
    for (const auto& existing : st.codes)
      expression += existing;
    expression += component;
    SaveHybridState(ctx, {}, {});
    ResetContext(ctx);
    ctx->set_input(config_.hybrid.prefix + expression);
  } else {
    // 替换的是待输入原字（O葵/）：把异体字直接作为已加入的部件，
    // 这样后续输入操作符时能正常作用于它。
    std::vector<std::string> components = st.components;
    components.push_back(component);
    std::vector<std::string> codes = st.codes;
    codes.push_back(component);
    std::string input = config_.hybrid.prefix;
    for (const auto& code : codes) {
      input += code;
      input += "'";
    }
    SaveHybridState(ctx, components, codes);
    ResetContext(ctx);
    ctx->set_input(input);
  }
  return true;
}

rime::ProcessResult IdsReverseProcessor::ProcessKeyEvent(
    const rime::KeyEvent& key_event) {
  if (key_event.release())
    return rime::kNoop;
  Context* ctx = engine_ ? engine_->context() : nullptr;
  if (!ctx)
    return rime::kNoop;

  if (HandleIdsHotkey(key_event, ctx))
    return rime::kAccepted;

  const std::string repr = key_event.repr();
  const int code = key_event.keycode();
  const bool ctrl = key_event.ctrl();
  const bool alt = key_event.alt();

  if (!IsReverseActive(ctx, config_.hybrid.prefix)) {
    LeaveOMode(ctx);
    if (!ctx->get_option("ascii_mode") && !ctrl && !alt &&
        !ctx->IsComposing()) {
      if (repr == config_.search.prefix) {
        ctx->PushInput(config_.search.prefix);
        return rime::kAccepted;
      }
      if (repr == config_.hybrid.prefix) {
        ctx->PushInput(config_.hybrid.prefix);
        EnterOMode(ctx);
        return rime::kAccepted;
      }
    }
    return rime::kNoop;
  }

  EnterOMode(ctx);

  if (code == XK_Escape || repr == "Escape") {
    ctx->set_property(kVariantsProperty, "");
    ctx->set_property(kVariantsResultProperty, "");
    LeaveOMode(ctx);
    ctx->Clear();
    return rime::kAccepted;
  }

  if (code == XK_Return || code == XK_KP_Enter || repr == "Return") {
    HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
    if (st.components.empty() && st.pending.empty()) {
      engine_->CommitText(config_.hybrid.prefix);
      LeaveOMode(ctx);
      ctx->Clear();
      return rime::kAccepted;
    }
    // 多字部件候选或结果候选：回车直接确认当前候选。
    // 委托 translator 的部件编码也确认当前候选；单字部件仍保留
    // “把编码作为一个部件”的旧行为。
    if (ctx->HasMenu()) {
      an<Candidate> cand = ctx->GetSelectedCandidate();
      if (cand) {
        an<Candidate> genuine = Candidate::GetGenuineCandidate(cand);
        const std::string& type = cand->type();
        const std::string& genuine_type = genuine ? genuine->type() : type;
        bool is_result = type == "ids_reverse" || type == "hanzi_result" ||
                         genuine_type == "ids_reverse" ||
                         genuine_type == "hanzi_result";
        bool is_multi_component =
            (type == "hanzi_component" || genuine_type == "hanzi_component") &&
            Utf8Length(cand->text()) > 1;
        bool is_delegated = IsComponentCodePending(st.pending, config_);
        if (is_result || is_multi_component || is_delegated) {
          ctx->ConfirmCurrentSelection();
          return rime::kAccepted;
        }
      }
    }
    if (!st.pending.empty()) {
      // 仅汉字部件表达式可作为未出候选时的待组部件继续运算；
      // ASCII 编码不属于 O 模式操作数，仍交由普通 translator 处理。
      if (!IsComponentCodePending(st.pending, config_) &&
          IsComponentExpression(st.pending, config_.operators)) {
        if (!ctx->composition().empty())
          ctx->composition().pop_back();
        st.components.push_back(
            NormalizeComponentExpression(st.pending, config_.operators));
        st.codes.push_back(st.pending);
        SaveHybridState(ctx, st.components, st.codes);
        ctx->PushInput("'");
        return rime::kAccepted;
      }
      return rime::kNoop;
    }
    if (ctx->HasMenu() && ctx->GetSelectedCandidate()) {
      ctx->ConfirmCurrentSelection();
      return rime::kAccepted;
    }
    return rime::kNoop;
  }

  if (code == XK_BackSpace || repr == "BackSpace") {
    ctx->set_property(kVariantsResultProperty, "");
    HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
    if (!st.pending.empty()) {
      const size_t pending_chars = Utf8Length(st.pending);
      size_t pending_bytes = LastUtf8CharBytes(st.pending);
      if (pending_bytes == 0)
        pending_bytes = 1;
      if (pending_chars == 1 && !st.components.empty()) {
        ctx->PopInput(pending_bytes);
        RetagLastSegmentForTranslation(ctx, config_);
        return rime::kAccepted;
      }
      ctx->PopInput(pending_bytes);
    } else if (!st.components.empty()) {
      if (ShortenLastComponentChar(&st, config_.operators)) {
        SaveHybridState(ctx, st.components, st.codes);
        if (!ctx->composition().empty())
          ctx->composition().pop_back();
        std::string input = BuildHybridInput(config_, st.codes);
        ctx->set_input(input);
        ctx->set_caret_pos(input.size());
        RetagLastSegmentForTranslation(ctx, config_);
      } else {
        const size_t code_len = st.codes.back().size();
        st.components.pop_back();
        st.codes.pop_back();
        SaveHybridState(ctx, st.components, st.codes);
        if (!ctx->composition().empty())
          ctx->composition().pop_back();
        ctx->PopInput(code_len + 1);
        RetagLastSegmentForTranslation(ctx, config_);
      }
    } else {
      LeaveOMode(ctx);
      ctx->Clear();
    }
    return rime::kAccepted;
  }

  if (code == XK_space || repr == "space") {
    if (!key_event.shift() && ctx->HasMenu() && ctx->GetSelectedCandidate()) {
      ctx->ConfirmCurrentSelection();
      return rime::kAccepted;
    }
    return rime::kNoop;
  }

  // <replace_digit_modifier>+1~9（默认 Ctrl+1~9）：把当前页第 N
  // 个候选直接拉入编码区，替换原内容。
  if (MatchesReplaceDigitMod(ctrl, alt, key_event.shift(),
                             config_.replace_digit_modifier) &&
      code >= XK_1 && code <= XK_9) {
    if (ctx->HasMenu() && !ctx->composition().empty()) {
      Segment& seg = ctx->composition().back();
      size_t page_size =
          engine_ && engine_->schema() ? engine_->schema()->page_size() : 5;
      if (page_size == 0)
        page_size = 5;
      size_t page_start = (seg.selected_index / page_size) * page_size;
      size_t digit = static_cast<size_t>(code - XK_0);
      size_t target = page_start + digit - 1;
      TryReplaceComposition(ctx, target);
      return rime::kAccepted;
    }
    return rime::kNoop;
  }

  // Tab（默认 replace_key）：把当前高亮候选拉入编码区，替换原内容。
  if (MatchesReplaceKey(key_event)) {
    if (ctx->HasMenu() && !ctx->composition().empty()) {
      size_t target = ctx->composition().back().selected_index;
      if (TryReplaceComposition(ctx, target))
        return rime::kAccepted;
    }
  }

  bool is_letter = !ctrl && !alt && repr.size() == 1 &&
                   std::isalpha(static_cast<unsigned char>(repr[0]));
  bool is_component_input = !ctrl && !alt && !repr.empty() &&
                            HasHanChar(repr) &&
                            IsComponentExpression(repr, config_.operators);
  bool is_variant =
      !ctrl && !alt && (code == XK_slash || repr == "/" || repr == "slash");
  bool is_equal =
      !ctrl && !alt && MatchesVariantOpKey(key_event, config_.operators);
  const char operator_key = MatchesOperatorKey(key_event, config_.operators);
  bool is_operator = operator_key != '\0';
  bool is_lparen = !ctrl && !alt &&
                   (code == XK_parenleft || repr == "(" || repr == "parenleft");
  bool is_rparen =
      !ctrl && !alt &&
      (code == XK_parenright || repr == ")" || repr == "parenright");

  // 括号分组已移除：忽略括号按键，避免落入标点处理器（配置为操作符时除外）。
  if (!is_operator && (is_lparen || is_rparen))
    return rime::kAccepted;

  if (is_variant) {
    ctx->set_property(kVariantsResultProperty, "");
    // 异体字触发：以菜单当前选中候选为基准，写入 property
    // 后推入触发符驱动重译。
    if (!ctx->HasMenu() || ctx->composition().empty())
      return rime::kNoop;
    Segment& seg = ctx->composition().back();
    if (!seg.menu)
      return rime::kNoop;
    size_t index = seg.selected_index;
    seg.menu->Prepare(index + 1);
    an<Candidate> cand = seg.GetCandidateAt(index);
    if (!cand || cand->text().empty())
      return rime::kNoop;
    an<Candidate> genuine = Candidate::GetGenuineCandidate(cand);
    const std::string& outer_type = cand->type();
    const std::string& genuine_type = genuine ? genuine->type() : outer_type;
    bool is_result =
        outer_type == "ids_reverse" || outer_type == "hanzi_result" ||
        genuine_type == "ids_reverse" || genuine_type == "hanzi_result";
    // 单字部件候选也允许直接查异体字，例如 O葵/。
    // O 模式部件候选来自普通 translator，因此不再限定 hanzi_component 类型。
    bool is_single_component =
        Utf8Length(cand->text()) == 1 && HasHanChar(cand->text());
    if (!is_result && !is_single_component) {
      ctx->set_property(kVariantsProperty, "");
      return rime::kNoop;
    }
    const std::string base =
        is_result && genuine ? genuine->text() : cand->text();

    // 单字部件加入状态后，结果菜单显示的是“包含该部件的字”。
    // 若高亮结果没有异体字，则回退为查询该部件本身：
    // O葵 → 空格 → / 应显示 葵 的异体字，而不是当前结果。
    if (is_result) {
      HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
      if (st.pending.empty() && st.components.size() == 1 &&
          Utf8Length(st.components[0]) == 1 && st.components[0] != base &&
          !HasVariants(base)) {
        const std::string component = st.components[0];
        ctx->set_property(kVariantsProperty, component);
        SaveHybridState(ctx, {}, {});
        ResetContext(ctx);
        ctx->set_input(config_.hybrid.prefix + component +
                       config_.variant_trigger);
        return rime::kAccepted;
      }
    }

    ctx->set_property(kVariantsProperty, base);
    ctx->PushInput(config_.variant_trigger);
    return rime::kAccepted;
  }

  if (MatchesVariantReplaceKey(key_event) && TryReplaceVariant(ctx))
    return rime::kAccepted;

  if (is_letter || is_component_input || is_operator || is_equal) {
    HybridState st_check = ReadHybridState(ctx, config_.hybrid.prefix);
    if (st_check.pending.empty() &&
        (IsSingleCharDecompState(st_check.components) ||
         IsSingleCharVariantState(st_check.components))) {
      return rime::kAccepted;
    }
    // 异体字替换后继续输入：确保异体字已作为独立部件存在，
    // 让后续运算作用于它，而不是把它留作 pending 原始输入。
    const std::string variant_result =
        ctx->get_property(kVariantsResultProperty);
    if (!variant_result.empty()) {
      HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
      bool already_component =
          !st.components.empty() && st.components.back() == variant_result;
      ctx->set_property(kVariantsResultProperty, "");
      ctx->set_property(kVariantsProperty, "");
      if (!already_component) {
        // 结果替换：保留原始表达式作为显示用 code，让 preedit 维持
        // O艹癸𦮙；实际参与检字运算的部件是异体字本身。
        std::string display = st.pending;
        if (display.empty())
          display = variant_result;
        SaveHybridState(ctx, {variant_result}, {display});
        ResetContext(ctx);
        ctx->set_input(config_.hybrid.prefix + display + "'");
      }
    }
    if (is_equal || is_operator) {
      const std::string& display = is_operator
                                       ? config_.operators.Symbol(operator_key)
                                       : std::string("=");
      HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
      if (st.pending.empty()) {
        if (is_equal && IsSingleCharDecompTrigger(st.components)) {
          AppendRpnOperator(ctx, config_, &st, '=');
        } else if (is_operator && !st.components.empty() &&
                   CanApplyRpnOperator(st.components, operator_key)) {
          AppendRpnOperator(ctx, config_, &st, operator_key);
        }
      } else if (HasHanChar(st.pending)) {
        // 直接汉字表达式尚未确认时，运算符属于该 pending 表达式。
        if (ctx->caret_pos() != ctx->input().size())
          ctx->set_caret_pos(ctx->input().size());
        if (!ctx->composition().empty() &&
            ctx->composition().back().HasTag(config_.tag)) {
          ctx->ClearNonConfirmedComposition();
        }
        ctx->PushInput(display);
      }
      return rime::kAccepted;
    }
    if (is_component_input) {
      if (ctx->caret_pos() != ctx->input().size())
        ctx->set_caret_pos(ctx->input().size());
      if (!ctx->composition().empty() &&
          ctx->composition().back().HasTag(config_.tag)) {
        ctx->ClearNonConfirmedComposition();
      }
      ctx->set_property(kVariantsProperty, "");
      ctx->PushInput(repr);
      return rime::kAccepted;
    }
    char ch = repr[0];
    // 保留大小写：大写可能是 wanxiang 等方案的辅助码，交给 translator。
    if (ctx->caret_pos() != ctx->input().size())
      ctx->set_caret_pos(ctx->input().size());
    if (!ctx->composition().empty() &&
        ctx->composition().back().HasTag(config_.tag)) {
      ctx->ClearNonConfirmedComposition();
    }
    ctx->set_property(kVariantsProperty, "");
    ctx->PushInput(std::string(1, ch));
    return rime::kAccepted;
  }

  return rime::kNoop;
}

// ---------------------------------------------------------------------------
// Segmentor
// ---------------------------------------------------------------------------

IdsReverseSegmentor::IdsReverseSegmentor(const rime::Ticket& ticket)
    : Segmentor(ticket) {
  LoadReverseConfig(ticket, &name_space_, &config_);
}

bool IdsReverseSegmentor::Proceed(Segmentation* segmentation) {
  if (!segmentation)
    return false;
  Context* ctx = engine_ ? engine_->context() : nullptr;

  const std::string& input = segmentation->input();
  size_t start = segmentation->GetCurrentStartPosition();

  // I 模式（部首拼音检字）：整段输入打标签，交给 translator 直接检索。
  if (start == 0 && (!ctx || !ctx->get_option("ascii_mode")) &&
      StartsWith(input, config_.search.prefix)) {
    Segment seg(0, static_cast<int>(input.size()));
    seg.tags.insert(config_.tag);
    seg.prompt = config_.search.tips;
    if (!segmentation->AddSegment(seg))
      return true;
    if (!segmentation->empty())
      segmentation->back().prompt = config_.search.tips;
    return false;
  }

  if (!IsReverseActive(ctx, config_.hybrid.prefix))
    return true;

  if (start >= input.size())
    return false;

  size_t prefix_end = (start == 0) ? config_.hybrid.prefix.size() : start + 1;
  bool is_prefix =
      (start == 0) || (start < input.size() && input[start] == '\'');

  Segment seg;
  if (is_prefix && prefix_end < input.size()) {
    seg = Segment(static_cast<int>(start), static_cast<int>(prefix_end));
    // 保留 O 模式前缀在组字区显示；引号分隔符仍隐藏。
    if (start != 0)
      seg.tags.insert("phony");
    seg.status = Segment::kConfirmed;
  } else if (is_prefix) {
    seg = Segment(static_cast<int>(start), static_cast<int>(input.size()));
    if (start == 0) {
      seg.tags.insert(config_.tag);
    } else {
      seg.tags.insert(config_.tag);
      seg.tags.insert(kResultSegmentTag);
    }
  } else {
    size_t op_len = 0;
    char op_token = MatchOperatorAt(input, start, config_.operators, &op_len);
    size_t next_quote = input.find('\'', start + 1);
    if (!op_token && start < input.size() && input[start] == '=') {
      op_token = '=';
      op_len = 1;
    }
    if (!op_token && !config_.operators.variant.empty() &&
        input.compare(start, config_.operators.variant.size(),
                      config_.operators.variant) == 0) {
      op_token = '=';
      op_len = config_.operators.variant.size();
    }
    if (op_token) {
      size_t op_end = start + op_len;
      bool has_code_after =
          (op_end < input.size()) &&
          (next_quote == std::string::npos || next_quote > op_end);
      if (has_code_after) {
        seg = Segment(static_cast<int>(start), static_cast<int>(op_end));
        seg.status = Segment::kConfirmed;
        seg.tags.insert("confirmed_component");
      } else if (op_end == input.size()) {
        seg = Segment(static_cast<int>(start), static_cast<int>(input.size()));
        seg.tags.insert(config_.tag);
        seg.tags.insert(kResultSegmentTag);
      } else {
        seg = Segment(static_cast<int>(start), static_cast<int>(op_end));
        seg.status = Segment::kConfirmed;
        seg.tags.insert("confirmed_component");
      }
    } else if (next_quote != std::string::npos) {
      seg = Segment(static_cast<int>(start), static_cast<int>(next_quote));
      seg.status = Segment::kConfirmed;
      seg.tags.insert("confirmed_component");
    } else {
      seg = Segment(static_cast<int>(start), static_cast<int>(input.size()));
      const std::string seg_text = input.substr(start);
      const bool is_variant_lookup =
          ctx && !config_.variant_trigger.empty() &&
          EndsWith(seg_text, config_.variant_trigger) &&
          !ctx->get_property(kVariantsProperty).empty();
      if (is_variant_lookup) {
        seg.tags.insert("hanzi_component");
      } else {
        seg.tags.insert("abc");
        seg.tags.insert("hanzi_component");
      }
    }
  }

  seg.prompt = config_.hybrid.tips;
  segmentation->AddSegment(seg);
  return false;
}

// ---------------------------------------------------------------------------
// Filter / Cleaner
// ---------------------------------------------------------------------------

namespace {

class HybridFilterTranslation : public rime::PrefetchTranslation {
 public:
  HybridFilterTranslation(an<rime::Translation> translation,
                          Context* ctx,
                          bool delegated_component,
                          const ComponentOperators& operators)
      : PrefetchTranslation(translation),
        ctx_(ctx),
        delegated_component_(delegated_component),
        operators_(operators) {}

  an<Candidate> Peek() override {
    if (exhausted())
      return nullptr;
    if (!cache_.empty())
      return cache_.front();
    if (!Replenish()) {
      // 不要把未过滤的底层候选回退出去。
      set_exhausted(true);
      return nullptr;
    }
    return cache_.front();
  }

 protected:
  bool Replenish() override {
    // 防止底层翻译器（预测、句子等）产生海量候选时长时间扫描。
    constexpr size_t kMaxScan = 2000;
    while (cache_.empty()) {
      if (scanned_++ >= kMaxScan)
        break;
      an<Candidate> next = translation_->Peek();
      if (!next) {
        translation_->Next();
        if (translation_->exhausted())
          break;
        continue;
      }
      translation_->Next();
      if (delegated_component_) {
        const std::string& text = next->text();
        if (!text.empty() && HasHanChar(text) && seen_.insert(text).second)
          cache_.push_back(next);
        continue;
      }
      an<Candidate> genuine = Candidate::GetGenuineCandidate(next);
      const std::string& outer_type = next->type();
      const std::string& type = genuine ? genuine->type() : outer_type;
      auto is_result_type = [](const std::string& t) {
        return t == "ids_reverse" || t == "hanzi_result";
      };
      if (is_result_type(type) || is_result_type(outer_type) ||
          type == "hanzi_component") {
        cache_.push_back(next);
        continue;
      }
      if (!ctx_ || ctx_->composition().empty()) {
        cache_.push_back(next);
        continue;
      }
      Segment& seg = ctx_->composition().back();
      const bool component_stage = seg.HasTag("hanzi_component");
      if (!component_stage)
        continue;
      if (next->start() >= seg.start && next->end() <= seg.end &&
          IsComponentExpression(next->text(), operators_) &&
          seen_.insert(next->text()).second) {
        cache_.push_back(New<rime::ShadowCandidate>(next, "hanzi_component"));
      }
    }
    return !cache_.empty();
  }

 private:
  Context* ctx_;
  bool delegated_component_ = false;
  ComponentOperators operators_;
  size_t scanned_ = 0;
  rime::hash_set<std::string> seen_;
};

}  // namespace

IdsReverseFilter::IdsReverseFilter(const rime::Ticket& ticket)
    : Filter(ticket) {
  LoadReverseConfig(ticket, &name_space_, &config_);
}

bool IdsReverseFilter::AppliesToSegment(Segment* segment) {
  suppress_ = false;
  Context* ctx = engine_ ? engine_->context() : nullptr;
  if (!ctx || !segment || ctx->get_option("ascii_mode"))
    return false;
  const std::string& inp = ctx->input();
  if (inp == config_.search.prefix) {
    suppress_ = true;
    return true;
  }
  return IsReverseActive(ctx, config_.hybrid.prefix);
}

an<rime::Translation> IdsReverseFilter::Apply(an<rime::Translation> translation,
                                              rime::CandidateList* candidates) {
  (void)candidates;
  Context* ctx = engine_ ? engine_->context() : nullptr;
  if (!ctx)
    return translation;

  if (suppress_) {
    suppress_ = false;
    return New<rime::FifoTranslation>();
  }

  if (!IsReverseActive(ctx, config_.hybrid.prefix))
    return translation;

  // 初始 O / 前缀段既不是部件选择段，也不是结果段。
  // 直接返回空翻译，避免遍历完整词典或预测翻译器的海量候选。
  if (ctx->composition().empty())
    return New<rime::FifoTranslation>();
  Segment& seg = ctx->composition().back();
  if (!seg.HasTag("hanzi_component") && !seg.HasTag(kResultSegmentTag))
    return New<rime::FifoTranslation>();

  HybridState st = ReadHybridState(ctx, config_.hybrid.prefix);
  bool delegated_component = seg.HasTag("hanzi_component") &&
                             IsComponentCodePending(st.pending, config_);
  return New<HybridFilterTranslation>(translation, ctx, delegated_component,
                                      config_.operators);
}

}  // namespace ids_reverse
