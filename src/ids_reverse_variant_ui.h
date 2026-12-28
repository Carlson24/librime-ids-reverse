//
// ids_reverse_variant_ui.h — 会话内的异体字替换操作（仅 O 模式）。
//
#ifndef RIME_IDS_REVERSE_IDS_REVERSE_VARIANT_UI_H_
#define RIME_IDS_REVERSE_IDS_REVERSE_VARIANT_UI_H_

#include <rime_api.h>

#include <cstdint>
#include <vector>

namespace ids_reverse {

enum class VariantTargetKind {
  kNone = 0,
  kResult = 1,     // 当前检字结果候选
  kPending = 2,    // 当前高亮的单字部件编码候选
  kComponent = 3,  // 表达式里已经确认的单个汉字部件
};

struct VariantComponentTarget {
  size_t index = 0;
  uint32_t cp = 0;
};

struct VariantSnapshot {
  uint64_t request_id = 0;
  VariantTargetKind kind = VariantTargetKind::kNone;
  uint32_t base_cp = 0;
  int target_index = -1;
  std::vector<uint32_t> variants;
  std::vector<VariantComponentTarget> components;
};

// 当前会话是否处于启用 ids-reverse 的 O 模式，且当前候选可以查异体字。
bool IsVariantUiAvailable(RimeSessionId session_id);

// 打开一次替换请求。component_index < 0 时以当前选中候选为目标，
// 否则以表达式中的指定部件为目标。返回 request_id == 0 表示失败。
VariantSnapshot BeginVariantUi(RimeSessionId session_id, int component_index);

// 确认用 variant_cp 替换当前目标；成功后请求结束，O 模式继续。
bool ApplyVariantUi(RimeSessionId session_id,
                    uint64_t request_id,
                    uint32_t variant_cp);

// 取消请求，不改变 Rime 状态。
void CancelVariantUi(RimeSessionId session_id, uint64_t request_id);

}  // namespace ids_reverse

#endif  // RIME_IDS_REVERSE_IDS_REVERSE_VARIANT_UI_H_
