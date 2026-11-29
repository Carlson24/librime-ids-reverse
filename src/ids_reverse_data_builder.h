//
// ids_reverse_data_builder.h — 在部署阶段从原始 IDS 数据构建 ids_data.bin。
//
#ifndef RIME_IDS_REVERSE_IDS_REVERSE_DATA_BUILDER_H_
#define RIME_IDS_REVERSE_IDS_REVERSE_DATA_BUILDER_H_

#include <cstdint>
#include <string>
#include <vector>

#include "ids_store.h"

namespace ids_reverse {

struct IdsDataSources {
  fs::path babelstone;
  fs::path zitools_lv2;
  fs::path zitools_lv1;
  fs::path equivalent_unified;
  fs::path charset;
  fs::path variants;
  fs::path excel_pinyin;
  fs::path pinyin_readings;
  fs::path nfkd_compat;

  std::string Describe() const;
};

struct IdsDataBuildOptions {
  IdsDataSources sources;
  fs::path output;
  bool verbose = true;
};

struct IdsDataBuildStats {
  uint32_t chars = 0;
  uint32_t tokens = 0;
  uint32_t keys = 0;
  uint64_t bytes = 0;
};

struct IdsDataBuildResult {
  bool ok = false;
  std::string error;
  IdsDataBuildStats stats;
};

// 该函数不访问 Rime 单例，便于 CLI 与单元测试直接调用。
IdsDataBuildResult BuildIdsData(const IdsDataBuildOptions& options);

// 读取 ids_data.bin 头部，判断是否为当前 IDS4 v4 格式。
bool IsCurrentIdsDataFile(const fs::path& path);

}  // namespace ids_reverse

#endif  // RIME_IDS_REVERSE_IDS_REVERSE_DATA_BUILDER_H_
