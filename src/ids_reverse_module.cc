//
// ids_reverse_module.cc — 插件模块注册入口。
//
#include <rime/component.h>
#include <rime/registry.h>
#include <rime/service.h>
#include <rime_api.h>

#include "ids_reverse_composer.h"
#include "ids_reverse_deploy_hook.h"
#include "ids_reverse_deploy_task.h"
#include "ids_reverse_translator.h"

using namespace rime;

namespace {

template <typename Api>
Bool IdsReverseDeployProvider(void* /*context*/) {
  if constexpr (!ids_reverse::HasDeployHook<Api>::value) {
    return True;
  } else {
    Api* api = rime_get_api();
    if (!api || !RIME_API_AVAILABLE(api, schedule_task))
      return True;
    if (!ids_reverse::AnySchemaUsesIdsReverseComponents()) {
      LOG(INFO) << "ids_reverse: no schema uses ids_reverse components; skip "
                   "data generation.";
      return True;
    }
    auto& deployer = Service::instance().deployer();
    ids_reverse::IdsDataSources sources;
    if (!ids_reverse::FindIdsDataSources(deployer, &sources)) {
      LOG(INFO) << "ids_reverse: source data not found; skipping data "
                   "generation.";
      return True;
    }
    return api->schedule_task(ids_reverse::kIdsReverseDataTask) ? True : False;
  }
}

template <typename Api>
void RegisterIdsReverseDeployProvider(Api* api) {
  if constexpr (!ids_reverse::HasDeployHook<Api>::value) {
    LOG(INFO) << "ids_reverse: deploy hooks unavailable; automatic data "
                 "generation disabled.";
    return;
  } else {
    if (!api || !RIME_API_AVAILABLE(api, add_deploy_task_provider) ||
        !RIME_API_AVAILABLE(api, schedule_task)) {
      LOG(INFO) << "ids_reverse: deploy hooks unavailable at runtime; "
                   "automatic data generation disabled.";
      return;
    }
    if (!api->add_deploy_task_provider(&IdsReverseDeployProvider<Api>,
                                       nullptr)) {
      LOG(WARNING) << "ids_reverse: cannot register deploy task provider.";
    }
  }
}

}  // namespace

static void rime_ids_reverse_initialize() {
  Registry& r = Registry::instance();
  r.Register("ids_reverse_processor",
             new Component<ids_reverse::IdsReverseProcessor>);
  r.Register("ids_reverse_segmentor",
             new Component<ids_reverse::IdsReverseSegmentor>);
  r.Register("ids_reverse_filter",
             new Component<ids_reverse::IdsReverseFilter>);
  r.Register("ids_reverse_translator",
             new Component<ids_reverse::IdsReverseTranslator>);
  r.Register(ids_reverse::kIdsReverseDataTask,
             new Component<ids_reverse::IdsReverseDataUpdateTask>);

  RegisterIdsReverseDeployProvider(rime_get_api());
}

static void rime_ids_reverse_finalize() {}

RIME_REGISTER_MODULE(ids_reverse)
