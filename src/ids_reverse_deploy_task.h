//
// ids_reverse_deploy_task.h — 维护部署时生成 ids_data.bin。
//
#ifndef RIME_IDS_REVERSE_IDS_REVERSE_DEPLOY_TASK_H_
#define RIME_IDS_REVERSE_IDS_REVERSE_DEPLOY_TASK_H_

#include <rime/deployer.h>

#include "ids_reverse_data_builder.h"

namespace ids_reverse {

constexpr char kIdsReverseDataTask[] = "ids_reverse_data_update";

class IdsReverseDataUpdateTask : public rime::DeploymentTask {
 public:
  explicit IdsReverseDataUpdateTask(rime::TaskInitializer = {}) {}
  bool Run(rime::Deployer* deployer) override;
};

// 按 RIME_IDS_REVERSE_DATA_DIR、用户目录、共享目录、安装目录的顺序查找
// 原始数据与派生表。缺少必需文件时返回 false。
bool FindIdsDataSources(const rime::Deployer& deployer, IdsDataSources* out);

// 判断 schema_list 中是否有方案在 engine 组件列表里明确使用了 C++ 版
// ids_reverse 组件（processor/segmentor/translator/filter）。Lua 组件不计入。
// 配置不可读时返回 false，避免在无法确认使用的情况下生成数据。
bool AnySchemaUsesIdsReverseComponents();

}  // namespace ids_reverse

#endif  // RIME_IDS_REVERSE_IDS_REVERSE_DEPLOY_TASK_H_
