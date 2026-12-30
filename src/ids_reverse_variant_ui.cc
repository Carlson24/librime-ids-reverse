//
// ids_reverse_variant_ui.cc — 会话内的异体字替换操作（仅 O 模式）。
//
#include "ids_reverse_variant_ui.h"

#include <rime/candidate.h>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/menu.h>
#include <rime/schema.h>
#include <rime/service.h>

#include <algorithm>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "ids_reverse_config.h"
#include "ids_store.h"
#include "ids_text.h"

namespace ids_reverse {
namespace {

struct UiConfig {
  ReverseConfig reverse;
  bool has_plugin_config = false;
};

UiConfig LoadUiConfig(rime::Schema* schema) {
  UiConfig out;
  if (!schema || !schema->config())
    return out;
  auto* conf = schema->config();
  const std::string ns = "ids_reverse";
  std::string value;
  out.has_plugin_config = conf->GetString(ns + "/hybrid_prefix", &value);
  conf->GetString(ns + "/hybrid_prefix", &out.reverse.hybrid.prefix);
  conf->GetString(ns + "/tag", &out.reverse.tag);
  conf->GetString(ns + "/data_file", &out.reverse.data_path);
  conf->GetString(ns + "/custom_file", &out.reverse.custom_path);
  conf->GetString(ns + "/variant_trigger", &out.reverse.variant_trigger);
  if (out.reverse.hybrid.prefix.empty())
    out.reverse.hybrid.prefix = "O";
  if (out.reverse.tag.empty())
    out.reverse.tag = "ids_reverse";
  return out;
}

struct ActiveRequest {
  uint64_t request_id = 0;
  VariantTargetKind kind = VariantTargetKind::kNone;
  uint32_t base_cp = 0;
  size_t component_index = 0;
  std::string input;
  std::string selected_text;
  int selected_index = -1;
  std::vector<std::string> components;
  std::vector<std::string> codes;
  ReverseConfig config;
};

std::mutex g_mutex;
std::unordered_map<RimeSessionId, ActiveRequest> g_requests;
uint64_t g_next_request = 1;

uint32_t DecodeSingle(const std::string& text) {
  if (Utf8Length(text) != 1)
    return 0;
  size_t pos = 0;
  uint32_t cp = DecodeNext(text, &pos);
  return cp && pos == text.size() ? cp : 0;
}

bool IsUiContext(rime::Context* ctx, const UiConfig& ui) {
  return ctx && ui.has_plugin_config &&
         IsReverseActive(ctx, ui.reverse.hybrid.prefix);
}

bool ResolveSelectedTarget(rime::Context* ctx,
                           const ReverseConfig& config,
                           std::string* selected_text,
                           int* selected_index,
                           uint32_t* base_cp,
                           VariantTargetKind* kind) {
  if (!ctx || ctx->composition().empty() || !ctx->HasMenu())
    return false;
  rime::Segment& seg = ctx->composition().back();
  if (!seg.menu)
    return false;
  size_t index = seg.selected_index;
  seg.menu->Prepare(index + 1);
  rime::an<rime::Candidate> cand = seg.GetCandidateAt(index);
  if (!cand || cand->text().empty())
    return false;
  rime::an<rime::Candidate> genuine =
      rime::Candidate::GetGenuineCandidate(cand);
  const std::string type = cand->type();
  const std::string genuine_type = genuine ? genuine->type() : type;
  const bool is_result = type == "ids_reverse" || type == "hanzi_result" ||
                         genuine_type == "ids_reverse" ||
                         genuine_type == "hanzi_result";
  const std::string base =
      is_result && genuine ? genuine->text() : cand->text();
  uint32_t cp = DecodeSingle(base);
  if (!cp)
    return false;
  if (is_result) {
    *kind = VariantTargetKind::kResult;
  } else {
    if (!IsComponentChar(cp))
      return false;
    *kind = VariantTargetKind::kPending;
  }
  *base_cp = cp;
  *selected_text = cand->text();
  *selected_index = static_cast<int>(index);
  return true;
}

std::vector<VariantComponentTarget> CollectComponentTargets(
    const HybridState& st) {
  std::vector<VariantComponentTarget> out;
  for (size_t i = 0; i < st.components.size(); ++i) {
    uint32_t cp = DecodeSingle(st.components[i]);
    if (cp && IsComponentChar(cp))
      out.push_back({i, cp});
  }
  return out;
}

std::vector<uint32_t> LookupVariants(IdsStore& store, uint32_t cp) {
  std::vector<uint32_t> out;
  uint32_t id = store.IdOfCp(cp);
  if (id == kInvalidId)
    return out;
  for (uint32_t vid : store.RelatedVariants(id)) {
    uint32_t vcp = store.CpOfId(vid);
    if (vcp && vcp != cp && std::find(out.begin(), out.end(), vcp) == out.end())
      out.push_back(vcp);
  }
  return out;
}

std::string BuildInput(const ReverseConfig& config,
                       const std::vector<std::string>& codes) {
  std::string input = config.hybrid.prefix;
  for (const auto& code : codes)
    input += code + "'";
  return input;
}

std::string CpToText(uint32_t cp) {
  return CpToUtf8(cp);
}

}  // namespace

bool IsVariantUiAvailable(RimeSessionId session_id) {
  auto session = rime::Service::instance().GetSession(session_id);
  if (!session)
    return false;
  auto* ctx = session->context();
  if (!ctx)
    return false;
  UiConfig ui = LoadUiConfig(session->schema());
  if (!IsUiContext(ctx, ui))
    return false;
  VariantTargetKind kind = VariantTargetKind::kNone;
  uint32_t base = 0;
  std::string selected;
  int index = -1;
  return ResolveSelectedTarget(ctx, ui.reverse, &selected, &index, &base,
                               &kind);
}

VariantSnapshot BeginVariantUi(RimeSessionId session_id, int component_index) {
  VariantSnapshot snapshot;
  auto session = rime::Service::instance().GetSession(session_id);
  if (!session)
    return snapshot;
  auto* ctx = session->context();
  if (!ctx)
    return snapshot;
  UiConfig ui = LoadUiConfig(session->schema());
  if (!IsUiContext(ctx, ui))
    return snapshot;

  HybridState st = ReadHybridState(ctx, ui.reverse.hybrid.prefix);
  ActiveRequest req;
  req.config = ui.reverse;
  req.input = ctx->input();
  req.components = st.components;
  req.codes = st.codes;
  req.kind = VariantTargetKind::kNone;

  if (component_index >= 0) {
    auto targets = CollectComponentTargets(st);
    auto it = std::find_if(
        targets.begin(), targets.end(), [&](const VariantComponentTarget& t) {
          return t.index == static_cast<size_t>(component_index);
        });
    if (it == targets.end())
      return snapshot;
    req.kind = VariantTargetKind::kComponent;
    req.base_cp = it->cp;
    req.component_index = it->index;
    snapshot.target_index = static_cast<int>(it->index);
  } else {
    if (!ResolveSelectedTarget(ctx, ui.reverse, &req.selected_text,
                               &req.selected_index, &req.base_cp, &req.kind))
      return snapshot;
  }

  if (!EnsureIdsStoreLoaded(ui.reverse))
    return snapshot;
  IdsStore& store = IdsStore::Instance();
  snapshot.variants = LookupVariants(store, req.base_cp);
  snapshot.components = CollectComponentTargets(st);
  snapshot.base_cp = req.base_cp;
  snapshot.kind = req.kind;

  std::lock_guard<std::mutex> lock(g_mutex);
  req.request_id = g_next_request++;
  snapshot.request_id = req.request_id;
  g_requests[session_id] = std::move(req);
  return snapshot;
}

bool ApplyVariantUi(RimeSessionId session_id,
                    uint64_t request_id,
                    uint32_t variant_cp) {
  auto session = rime::Service::instance().GetSession(session_id);
  if (!session)
    return false;
  auto* ctx = session->context();
  if (!ctx)
    return false;

  ActiveRequest req;
  {
    std::lock_guard<std::mutex> lock(g_mutex);
    auto it = g_requests.find(session_id);
    if (it == g_requests.end() || it->second.request_id != request_id)
      return false;
    req = it->second;
  }

  if (!IsUiContext(ctx, {req.config, true}) || ctx->input() != req.input)
    return false;
  HybridState st = ReadHybridState(ctx, req.config.hybrid.prefix);
  if (st.components != req.components || st.codes != req.codes)
    return false;

  if (req.kind == VariantTargetKind::kComponent) {
    if (req.component_index >= st.components.size())
      return false;
    std::string glyph = CpToText(variant_cp);
    if (glyph.empty())
      return false;
    st.components[req.component_index] = glyph;
    st.codes[req.component_index] = glyph;
    std::string input = BuildInput(req.config, st.codes);
    ctx->Clear();
    ctx->set_property(kVariantsProperty, "");
    ctx->set_property(kVariantsResultProperty, "");
    SaveHybridState(ctx, st.components, st.codes);
    ctx->set_input(input);
  } else {
    VariantTargetKind kind = VariantTargetKind::kNone;
    uint32_t base = 0;
    std::string selected;
    int index = -1;
    if (!ResolveSelectedTarget(ctx, req.config, &selected, &index, &base,
                               &kind))
      return false;
    if (kind != req.kind || base != req.base_cp ||
        selected != req.selected_text || index != req.selected_index)
      return false;

    std::string glyph = CpToText(variant_cp);
    if (glyph.empty())
      return false;

    if (kind == VariantTargetKind::kResult) {
      std::string expression;
      for (const auto& code : st.codes)
        expression += code;
      const std::string& trigger = req.config.variant_trigger;
      if (!st.pending.empty() &&
          (trigger.empty() || !EndsWith(st.pending, trigger))) {
        expression += st.pending;
      }
      expression += glyph;
      ctx->Clear();
      ctx->set_property(kVariantsProperty, "");
      ctx->set_property(kVariantsResultProperty, glyph);
      SaveHybridState(ctx, {}, {});
      ctx->set_input(req.config.hybrid.prefix + expression);
    } else if (kind == VariantTargetKind::kPending) {
      st.components.push_back(glyph);
      st.codes.push_back(glyph);
      std::string input = BuildInput(req.config, st.codes);
      ctx->Clear();
      ctx->set_property(kVariantsProperty, "");
      ctx->set_property(kVariantsResultProperty, "");
      SaveHybridState(ctx, st.components, st.codes);
      ctx->set_input(input);
    } else {
      return false;
    }
  }

  std::lock_guard<std::mutex> lock(g_mutex);
  auto it = g_requests.find(session_id);
  if (it != g_requests.end() && it->second.request_id == request_id)
    g_requests.erase(it);
  return true;
}

void CancelVariantUi(RimeSessionId session_id, uint64_t request_id) {
  std::lock_guard<std::mutex> lock(g_mutex);
  auto it = g_requests.find(session_id);
  if (it != g_requests.end() && it->second.request_id == request_id)
    g_requests.erase(it);
}

}  // namespace ids_reverse
