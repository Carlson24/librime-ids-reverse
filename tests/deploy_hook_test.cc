//
// deploy_hook_test.cc — 通过 RimeApi 验证 provider 真的把任务加入维护部署。
//
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <thread>

#include <rime_api.h>

namespace fs = std::filesystem;

namespace {

void WriteFile(const fs::path& path, const std::string& content) {
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out << content;
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 2) {
    std::cerr << "usage: " << argv[0] << " <shared-data-dir>" << std::endl;
    return 2;
  }
  fs::path root = fs::temp_directory_path() / "ids_reverse_hook_test";
  std::error_code ec;
  fs::remove_all(root, ec);
  fs::create_directories(root / "user" / "ids_reverse");

  const fs::path sources = root / "user" / "ids_reverse";
  WriteFile(sources / "IDS_raw.TXT",
            "U+4E00\t一\t一\n"
            "U+4E8C\t二\t二\n"
            "U+6728\t木\t木\n"
            "U+6797\t林\t⿰木木\n");
  WriteFile(sources / "ids_zitools.txt", "");
  WriteFile(sources / "ids_lv1.txt", "");
  WriteFile(sources / "pinyin_readings.txt",
            "一\tyī\tyi\n"
            "二\tèr\ter\n"
            "木\tmù\tmu\n"
            "林\tlín\tlin\n");
  WriteFile(sources / "nfkd_compat.txt", "F900\t8C48\n");

#if defined(_WIN32)
  _putenv_s("RIME_IDS_REVERSE_DATA_DIR", sources.string().c_str());
#else
  setenv("RIME_IDS_REVERSE_DATA_DIR", sources.string().c_str(), 1);
#endif

  RimeApi* api = rime_get_api();
  if (!api) {
    std::cerr << "rime_get_api() failed" << std::endl;
    return 1;
  }
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  const std::string user_dir = (root / "user").string();
  traits.user_data_dir = user_dir.c_str();
  traits.distribution_name = "Rime";
  traits.distribution_code_name = "ids-reverse-test";
  traits.distribution_version = "0.0";
  traits.app_name = "rime.ids_reverse_test";
  traits.log_dir = "";

  api->setup(&traits);
  api->initialize(&traits);
  api->start_maintenance(False);
  api->join_maintenance_thread();
  api->finalize();

  const fs::path output = root / "user" / "build" / "ids_data.bin";
  bool ok = fs::is_regular_file(output);
  if (!ok)
    std::cerr << "FAIL: " << output << " was not generated" << std::endl;
  fs::remove_all(root, ec);
  if (ok)
    std::cout << "deploy hook test passed" << std::endl;
  return ok ? 0 : 1;
}
