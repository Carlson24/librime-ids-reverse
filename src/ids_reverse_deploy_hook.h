//
// ids_reverse_deploy_hook.h — 编译期检测 librime 是否提供部署任务 hook。
//
#ifndef RIME_IDS_REVERSE_IDS_REVERSE_DEPLOY_HOOK_H_
#define RIME_IDS_REVERSE_IDS_REVERSE_DEPLOY_HOOK_H_

#include <type_traits>
#include <utility>

namespace ids_reverse {

// master 等旧版 librime 的 RimeApi 没有 add_deploy_task_provider /
// schedule_task 字段；通过 SFINAE 检测，避免直接引用这些成员。
template <typename Api, typename = void>
struct HasDeployHook : std::false_type {};

template <typename Api>
struct HasDeployHook<
    Api,
    std::void_t<decltype(std::declval<Api&>().add_deploy_task_provider),
                decltype(std::declval<Api&>().schedule_task)>>
    : std::true_type {};

}  // namespace ids_reverse

#endif  // RIME_IDS_REVERSE_IDS_REVERSE_DEPLOY_HOOK_H_
