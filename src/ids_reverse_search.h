//
// ids_reverse_search.h — O 模式混合检字（部件/拼音/输入码 + 加减法）。
//
#ifndef RIME_IDS_REVERSE_IDS_REVERSE_SEARCH_H_
#define RIME_IDS_REVERSE_IDS_REVERSE_SEARCH_H_

#include <cstdint>
#include <string>
#include <vector>

#include <rime/common.h>

namespace ids_reverse {

class IdsStore;
class InputCodec;

// 不应继续拆分的原子部件集合，数据生成器与运行时共用。
const rime::hash_set<std::string>& AtomicComponents();

// I 模式（部首拼音检字）：把纯 ASCII 编码串切分为拼音音节后，按部首读音检索。
// 非 ASCII 输入（例如汉字部件）不在此模式支持范围内，直接返回空。
std::vector<uint32_t> SearchComponents(
    IdsStore& store,
    const std::string& query,
    const InputCodec& codec,
    size_t max_results,
    const rime::hash_set<int>* disabled_blocks);

// components 为已选部件文本与后缀运算符层（"+" / "-" / "!"），按输入顺序排列。
// 表达式始终按逆波兰后缀求值。
std::vector<uint32_t> SearchHybrid(IdsStore& store,
                                   const std::vector<std::string>& components,
                                   const InputCodec& codec,
                                   size_t max_results,
                                   const rime::hash_set<int>* disabled_blocks);

// pending 编码对应的部件单字候选（自包含，不依赖外部拼音翻译器）。
// 完整单音节返回全部字符（不按 limit 截断）；前缀匹配仍受 limit 限制。
std::vector<uint32_t> GetComponentCandidates(IdsStore& store,
                                             const std::string& code,
                                             const InputCodec& codec,
                                             size_t limit);

// 标准拼音对应的部件单字候选（用于已解码的音节，不再当作输入码处理）。
std::vector<uint32_t> GetPinyinCandidates(IdsStore& store,
                                          const std::string& pinyin,
                                          size_t limit);

}  // namespace ids_reverse

#endif  // RIME_IDS_REVERSE_IDS_REVERSE_SEARCH_H_
