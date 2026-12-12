//
// ids_reverse_deploy_task.cc — 维护部署时生成/更新 ids_data.bin。
//
#include "ids_reverse_deploy_task.h"

#include <cstdlib>
#include <fstream>
#include <string>
#include <system_error>
#include <vector>

#include <rime/common.h>
#include <rime/config.h>

#include "ids_reverse_data_builder.h"

namespace ids_reverse {

namespace {

constexpr uint32_t kBuilderVersion = 1;
constexpr char kStampSuffix[] = ".stamp";

constexpr const char* kEngineComponentLists[] = {
    "engine/processors",
    "engine/segmentors",
    "engine/translators",
    "engine/filters",
};

constexpr const char* kIdsReverseComponents[] = {
    "ids_reverse_processor",
    "ids_reverse_segmentor",
    "ids_reverse_translator",
    "ids_reverse_filter",
};

// 从 engine 组件项中取出 prescription；支持字符串和 {name: ...} 两种写法。
std::string ComponentPrescription(const rime::an<rime::ConfigItem>& item) {
  if (auto value = rime::As<rime::ConfigValue>(item))
    return value->str();
  if (auto map = rime::As<rime::ConfigMap>(item)) {
    if (auto name = map->GetValue("name"))
      return name->str();
  }
  return {};
}

bool IsIdsReverseComponent(const std::string& prescription) {
  const std::string klass = prescription.substr(0, prescription.find('@'));
  for (const char* name : kIdsReverseComponents) {
    if (klass == name)
      return true;
  }
  return false;
}

bool SchemaConfigUsesIdsReverse(rime::Config* config) {
  if (!config)
    return false;
  for (const char* list_key : kEngineComponentLists) {
    auto list = config->GetList(list_key);
    if (!list)
      continue;
    for (size_t i = 0; i < list->size(); ++i) {
      if (IsIdsReverseComponent(ComponentPrescription(list->GetAt(i))))
        return true;
    }
  }
  return false;
}

std::string HashToHex(uint64_t value) {
  static const char kHex[] = "0123456789abcdef";
  std::string out(16, '0');
  for (int i = 15; i >= 0; --i) {
    out[i] = kHex[value & 0xF];
    value >>= 4;
  }
  return out;
}

bool ParseHex64(const std::string& text, uint64_t* out) {
  if (text.empty() || text.size() > 16)
    return false;
  uint64_t value = 0;
  for (char c : text) {
    value <<= 4;
    if (c >= '0' && c <= '9')
      value |= static_cast<uint64_t>(c - '0');
    else if (c >= 'a' && c <= 'f')
      value |= static_cast<uint64_t>(c - 'a' + 10);
    else if (c >= 'A' && c <= 'F')
      value |= static_cast<uint64_t>(c - 'A' + 10);
    else
      return false;
  }
  *out = value;
  return true;
}

void Mix(uint64_t* hash, const void* data, size_t size) {
  const auto* p = static_cast<const unsigned char*>(data);
  for (size_t i = 0; i < size; ++i) {
    *hash ^= p[i];
    *hash *= 1099511628211ull;
  }
}

void MixString(uint64_t* hash, const std::string& s) {
  Mix(hash, s.data(), s.size());
  const unsigned char marker = 0;
  Mix(hash, &marker, 1);
}

void MixFile(uint64_t* hash, const fs::path& path) {
  MixString(hash, path.filename().string());
  std::ifstream in(path, std::ios::binary);
  if (!in) {
    MixString(hash, "<missing>");
    return;
  }
  char buffer[64 * 1024];
  while (in) {
    in.read(buffer, sizeof(buffer));
    std::streamsize n = in.gcount();
    if (n > 0)
      Mix(hash, buffer, static_cast<size_t>(n));
  }
}

uint64_t HashSources(const IdsDataSources& sources) {
  uint64_t hash = 1469598103934665603ull;
  MixString(&hash, std::to_string(kBuilderVersion));
  MixFile(&hash, sources.babelstone);
  MixFile(&hash, sources.zitools_lv2);
  MixFile(&hash, sources.zitools_lv1);
  MixFile(&hash, sources.equivalent_unified);
  MixFile(&hash, sources.charset);
  MixFile(&hash, sources.variants);
  MixFile(&hash, sources.excel_pinyin);
  MixFile(&hash, sources.pinyin_readings);
  MixFile(&hash, sources.nfkd_compat);
  return hash;
}

bool FindFile(const std::vector<fs::path>& roots,
              const char* name,
              fs::path* out) {
  for (const auto& root : roots) {
    if (root.empty())
      continue;
    fs::path candidate = root / name;
    std::error_code ec;
    if (fs::is_regular_file(candidate, ec)) {
      *out = candidate;
      return true;
    }
  }
  return false;
}

std::vector<fs::path> DataRoots(const rime::Deployer& deployer) {
  std::vector<fs::path> roots;
  if (const char* env = std::getenv("RIME_IDS_REVERSE_DATA_DIR"))
    roots.emplace_back(rime::path(env));
  if (!deployer.user_data_dir.empty())
    roots.push_back(deployer.user_data_dir / "ids_reverse");
  if (!deployer.shared_data_dir.empty())
    roots.push_back(deployer.shared_data_dir / "ids_reverse");
#ifdef IDS_REVERSE_INSTALL_DATA_DIR
  roots.emplace_back(IDS_REVERSE_INSTALL_DATA_DIR);
#endif
  return roots;
}

fs::path OutputPath(const rime::Deployer& deployer) {
  if (const char* env = std::getenv("RIME_IDS_REVERSE_DATA_FILE")) {
    rime::path p(env);
    if (p.is_relative())
      p = deployer.user_data_dir / p;
    return p;
  }
  fs::path p = deployer.staging_dir / "ids_data.bin";
  if (p.is_relative())
    p = deployer.user_data_dir / p;
  return p;
}

fs::path StampPath(const fs::path& output) {
  fs::path stamp = output;
  stamp += kStampSuffix;
  return stamp;
}

bool ReadStamp(const fs::path& output, uint64_t* hash) {
  std::ifstream in(StampPath(output));
  if (!in)
    return false;
  std::string header;
  std::string hash_text;
  if (!std::getline(in, header) || !std::getline(in, hash_text))
    return false;
  if (header != "v" + std::to_string(kBuilderVersion))
    return false;
  return ParseHex64(hash_text, hash);
}

bool WriteStamp(const fs::path& output, uint64_t hash) {
  fs::path stamp = StampPath(output);
  fs::path temp = stamp;
  temp += ".tmp";
  {
    std::ofstream out(temp, std::ios::binary | std::ios::trunc);
    if (!out)
      return false;
    out << "v" << kBuilderVersion << "\n" << HashToHex(hash) << "\n";
    out.flush();
    if (!out)
      return false;
  }
  std::error_code ec;
  fs::rename(temp, stamp, ec);
  if (ec) {
    fs::remove(stamp, ec);
    fs::rename(temp, stamp, ec);
  }
  return !ec;
}

bool ReplaceFile(const fs::path& temp, const fs::path& output) {
  std::error_code ec;
  fs::rename(temp, output, ec);
  if (!ec)
    return true;
  // Windows 不允许 rename 覆盖已有文件。
  ec.clear();
  fs::remove(output, ec);
  fs::rename(temp, output, ec);
  return !ec;
}

bool IsUpToDate(const IdsDataSources& sources, const fs::path& output) {
  std::error_code ec;
  if (!fs::is_regular_file(output, ec))
    return false;
  if (!IsCurrentIdsDataFile(output))
    return false;
  uint64_t expected = 0;
  if (!ReadStamp(output, &expected))
    return false;
  return expected == HashSources(sources);
}

}  // namespace

bool AnySchemaUsesIdsReverseComponents() {
  auto* config_component = rime::Config::Require("config");
  auto* schema_component = rime::Config::Require("schema");
  if (!config_component || !schema_component) {
    LOG(WARNING) << "ids_reverse: config components unavailable; skip data "
                    "generation.";
    return false;
  }

  rime::the<rime::Config> default_config(config_component->Create("default"));
  if (!default_config) {
    LOG(WARNING) << "ids_reverse: cannot load default config; skip data "
                    "generation.";
    return false;
  }
  auto schema_list = default_config->GetList("schema_list");
  if (!schema_list) {
    LOG(INFO) << "ids_reverse: schema list not defined; skip data generation.";
    return false;
  }

  for (size_t i = 0; i < schema_list->size(); ++i) {
    auto item = rime::As<rime::ConfigMap>(schema_list->GetAt(i));
    if (!item)
      continue;
    auto schema_property = item->GetValue("schema");
    if (!schema_property || schema_property->str().empty())
      continue;
    const std::string& schema_id = schema_property->str();
    rime::the<rime::Config> schema_config(schema_component->Create(schema_id));
    if (!schema_config) {
      LOG(WARNING) << "ids_reverse: cannot load schema config: " << schema_id;
      continue;
    }
    if (SchemaConfigUsesIdsReverse(schema_config.get())) {
      LOG(INFO) << "ids_reverse: schema '" << schema_id
                << "' uses ids_reverse components.";
      return true;
    }
  }
  return false;
}

bool FindIdsDataSources(const rime::Deployer& deployer, IdsDataSources* out) {
  const auto roots = DataRoots(deployer);
  IdsDataSources sources;
  bool required = true;
  required &= FindFile(roots, "IDS_raw.TXT", &sources.babelstone);
  required &= FindFile(roots, "ids_zitools.txt", &sources.zitools_lv2);
  required &= FindFile(roots, "ids_lv1.txt", &sources.zitools_lv1);
  required &= FindFile(roots, "pinyin_readings.txt", &sources.pinyin_readings);
  required &= FindFile(roots, "nfkd_compat.txt", &sources.nfkd_compat);
  if (!required)
    return false;
  FindFile(roots, "EquivalentUnifiedIdeograph.txt",
           &sources.equivalent_unified);
  FindFile(roots, "wanxiang_charset.dict.yaml", &sources.charset);
  FindFile(roots, "ids_variants.txt", &sources.variants);
  FindFile(roots, "excel_sheet2_pinyin.json", &sources.excel_pinyin);
  *out = std::move(sources);
  return true;
}

bool IdsReverseDataUpdateTask::Run(rime::Deployer* deployer) {
  if (!deployer)
    return false;
  IdsDataSources sources;
  if (!FindIdsDataSources(*deployer, &sources)) {
    LOG(INFO) << "ids_reverse: source data not found; skip data generation.";
    return true;
  }
  fs::path output = OutputPath(*deployer);
  if (IsUpToDate(sources, output)) {
    LOG(INFO) << "ids_reverse: data is up to date: " << output;
    return true;
  }

  std::error_code ec;
  if (!output.parent_path().empty())
    fs::create_directories(output.parent_path(), ec);
  if (ec) {
    LOG(ERROR) << "ids_reverse: cannot create data directory: "
               << output.parent_path() << " (" << ec.message() << ")";
    return false;
  }

  uint64_t hash = HashSources(sources);
  fs::path temp = output;
  temp += ".tmp";
  LOG(INFO) << "ids_reverse: building " << output << " from "
            << sources.Describe();

  IdsDataBuildOptions options;
  options.sources = sources;
  options.output = temp;
  options.verbose = true;
  auto result = BuildIdsData(options);
  if (!result.ok) {
    fs::remove(temp, ec);
    LOG(ERROR) << "ids_reverse: data generation failed: " << result.error;
    return false;
  }
  if (!IsCurrentIdsDataFile(temp)) {
    fs::remove(temp, ec);
    LOG(ERROR) << "ids_reverse: generated data has an unexpected format.";
    return false;
  }
  if (!ReplaceFile(temp, output)) {
    fs::remove(temp, ec);
    LOG(ERROR) << "ids_reverse: cannot replace data file: " << output;
    return false;
  }
  if (!WriteStamp(output, hash))
    LOG(WARNING) << "ids_reverse: cannot write stamp for " << output;

  LOG(INFO) << "ids_reverse: data ready: chars=" << result.stats.chars
            << " tokens=" << result.stats.tokens
            << " keys=" << result.stats.keys << " bytes=" << result.stats.bytes;
  return true;
}

}  // namespace ids_reverse
