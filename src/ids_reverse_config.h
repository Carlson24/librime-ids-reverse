//
// ids_reverse_config.h — ids_reverse 统一配置与混合检字状态。
//
#ifndef RIME_IDS_REVERSE_IDS_REVERSE_CONFIG_H_
#define RIME_IDS_REVERSE_IDS_REVERSE_CONFIG_H_

#include <string>
#include <vector>

#include <rime/common.h>

namespace rime {
class Context;
struct Ticket;
}  // namespace rime

namespace ids_reverse {

// 单个检字模式的配置：prefix / tips 按模式区分。
struct ReverseModeConfig {
  std::string prefix;
  std::string tips;
};

// O 模式后缀运算符的显示/触发字符（均为单个 UTF-8 可见字符）。
struct ComponentOperators {
  std::string plus = "+";
  std::string minus = "-";
  std::string exclude = "!";
  std::string variant = "=";

  // 规范记号 '+' / '-' / '!' -> 配置的显示字符；未知记号返回空串。
  const std::string& Symbol(char canonical) const;
  // 配置的显示字符 -> 规范记号；不是操作符返回 '\0'。
  char Canonical(const std::string& symbol) const;
};

// ids_reverse 命名空间下的全部配置。
struct ReverseConfig {
  // I 模式（部首拼音检字）的触发配置。
  ReverseModeConfig search{"I", "〔部首拼音检字〕"};
  // O 模式（汉字部件检索，拼音/输入码委托普通 translator）的触发配置。
  ReverseModeConfig hybrid{"O", "〔汉字部件检字〕"};
  // I / O 模式共用的段落标签。
  std::string tag = "ids_reverse";

  std::string data_path = "ids_data.bin";
  std::string custom_path;
  // I 模式输入编码使用 Rime 拼写代数（spelling algebra）规则；O 模式不读取。
  // 留空表示无规则：输入码就是全拼本身。
  std::vector<std::string> algebra;
  std::string ids_format = "unicode";
  ComponentOperators operators;
  std::string variant_trigger = "/";
  std::string variant_replace_key = "Shift+V";
  // 把高亮候选拉入编码区替换原内容；默认 Tab。
  std::string replace_key = "Tab";
  // 数字直拉候选到编码区的修饰键（Control/Ctrl/Alt/Shift，留空禁用）。
  std::string replace_digit_modifier = "Control";
  // 上屏当前高亮候选的 IDS 结构；留空关闭。
  std::string ids_commit_key = "Control+Shift+I";
  int max_results = 150;
  bool show_pinyin = true;
  bool show_ids = true;
  bool show_unicode = true;
  bool show_block = true;
  bool unshifted_operators = true;
  bool has_sw_pinyin = false;
  bool has_sw_ids = false;
  bool has_sw_unicode = false;
  bool has_sw_block = false;
  rime::hash_set<int> disabled_blocks;
  bool disabled_blocks_enabled = false;
};

// 混合检字过程中保存在 Context property 中的状态。
constexpr char kHybridStateProperty[] = "ids_reverse_components";
// 异体字查询的基准字（/ 触发时由 processor 写入，translator 读取）。
constexpr char kVariantsProperty[] = "ids_reverse_variants";
// 结果替换后的异体字（Shift+V 替换结果时写入，作为当前结果候选）。
constexpr char kVariantsResultProperty[] = "ids_reverse_variants_result";
// 混合检字结果段使用的内部标签（与可配置 tag 区分）。
constexpr char kResultSegmentTag[] = "ids_reverse_result";
// 进入 O 模式时保存 _auto_commit 状态的 property。
constexpr char kSavedAutoCommitProperty[] = "ids_reverse_saved_auto_commit";

bool StartsWith(const std::string& s, const std::string& prefix);
bool EndsWith(const std::string& s, const std::string& suffix);

std::string DefaultReverseNamespace(const rime::Ticket& ticket);

// 从 <name_space>/ 读取 ids_reverse 统一配置。
void LoadReverseConfig(const rime::Ticket& ticket,
                       std::string* name_space,
                       ReverseConfig* config);

// 当前输入是否以指定前缀开头且未处于 ascii 模式。
bool IsReverseActive(rime::Context* ctx, const std::string& prefix);

// O 模式当前 pending 是否为纯 ASCII 部件编码（异体字触发阶段除外）。
// 这类输入交给普通 translator 生成部件/组词候选。
bool IsComponentCodePending(const std::string& pending,
                            const ReverseConfig& config);

struct HybridState {
  std::vector<std::string> components;
  std::vector<std::string> codes;
  std::string pending;
};

HybridState ReadHybridState(rime::Context* ctx, const std::string& prefix);
void SaveHybridState(rime::Context* ctx,
                     const std::vector<std::string>& components,
                     const std::vector<std::string>& codes);

// 按统一配置加载 IDS5 v6 数据，并把 custom 文件中的禁用分区合并到配置。
bool EnsureIdsStoreLoaded(const ReverseConfig& config);
void MergeCustomDisabledBlocks(rime::hash_set<int>* disabled, bool* enabled);

}  // namespace ids_reverse

#endif  // RIME_IDS_REVERSE_IDS_REVERSE_CONFIG_H_
