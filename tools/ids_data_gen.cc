//
// ids_data_gen.cc — 命令行数据生成器，用于本地/CI 与 Python 版本对拍。
//
#include <cstdio>
#include <filesystem>
#include <string>

#include "ids_reverse_data_builder.h"

namespace fs = std::filesystem;
using ids_reverse::BuildIdsData;
using ids_reverse::IdsDataBuildOptions;
using ids_reverse::IdsDataSources;

int main(int argc, char** argv) {
  fs::path source;
  fs::path output = "ids_data.bin";
  for (int i = 1; i < argc; ++i) {
    std::string arg = argv[i];
    if (arg == "--source" && i + 1 < argc) {
      source = argv[++i];
    } else if (arg == "--output" && i + 1 < argc) {
      output = argv[++i];
    } else if (arg == "-h" || arg == "--help") {
      std::printf("usage: %s --source <data-dir> [--output <ids_data.bin>]\n",
                  argv[0]);
      return 0;
    } else {
      std::fprintf(stderr, "unknown argument: %s\n", arg.c_str());
      return 2;
    }
  }
  if (source.empty()) {
    std::fprintf(stderr, "--source is required\n");
    return 2;
  }

  IdsDataSources sources;
  sources.babelstone = source / "IDS_raw.TXT";
  sources.zitools_lv2 = source / "ids_zitools.txt";
  sources.zitools_lv1 = source / "ids_lv1.txt";
  sources.equivalent_unified = source / "EquivalentUnifiedIdeograph.txt";
  sources.charset = source / "wanxiang_charset.dict.yaml";
  sources.variants = source / "ids_variants.txt";
  sources.excel_pinyin = source / "excel_sheet2_pinyin.json";
  sources.pinyin_readings = source / "pinyin_readings.txt";
  sources.nfkd_compat = source / "nfkd_compat.txt";

  IdsDataBuildOptions options;
  options.sources = sources;
  options.output = output;

  auto result = BuildIdsData(options);
  if (!result.ok) {
    std::fprintf(stderr, "failed: %s\n", result.error.c_str());
    return 1;
  }
  std::printf("ok: chars=%u tokens=%u keys=%u bytes=%llu\n", result.stats.chars,
              result.stats.tokens, result.stats.keys,
              static_cast<unsigned long long>(result.stats.bytes));
  return 0;
}
