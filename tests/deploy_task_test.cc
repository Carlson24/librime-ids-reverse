//
// deploy_task_test.cc — 部署任务的最小端到端测试（不依赖 gtest）。
//
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <thread>

#include <rime/deployer.h>

#include "ids_reverse_data_builder.h"
#include "ids_reverse_deploy_task.h"

namespace fs = std::filesystem;

namespace {

void WriteFile(const fs::path& path, const std::string& content) {
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out << content;
}

bool Check(bool condition, const char* message) {
  if (!condition)
    std::cerr << "FAIL: " << message << std::endl;
  return condition;
}

}  // namespace

int main() {
  fs::path root = fs::temp_directory_path() / "ids_reverse_deploy_test";
  std::error_code ec;
  fs::remove_all(root, ec);
  fs::create_directories(root / "sources");
  fs::create_directories(root / "user");
  fs::create_directories(root / "shared");

  const fs::path sources = root / "sources";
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

  rime::Deployer deployer;
  deployer.user_data_dir = rime::path((root / "user").string());
  deployer.shared_data_dir = rime::path((root / "shared").string());
  deployer.staging_dir = rime::path((root / "user" / "build").string());

  ids_reverse::IdsReverseDataUpdateTask task;
  if (!Check(task.Run(&deployer), "first run succeeds"))
    return 1;

  const fs::path output = root / "user" / "build" / "ids_data.bin";
  if (!Check(fs::is_regular_file(output), "output exists"))
    return 1;
  if (!Check(ids_reverse::IsCurrentIdsDataFile(output), "output is IDS4 v4"))
    return 1;
  if (!Check(fs::is_regular_file(output.string() + ".stamp"), "stamp exists")) {
    return 1;
  }

  auto first_time = fs::last_write_time(output);
  std::this_thread::sleep_for(std::chrono::milliseconds(20));
  if (!Check(task.Run(&deployer), "second run succeeds"))
    return 1;
  if (!Check(fs::last_write_time(output) == first_time,
             "up-to-date output is not rebuilt")) {
    return 1;
  }

  WriteFile(sources / "IDS_raw.TXT",
            "U+4E00\t一\t一\n"
            "U+4E8C\t二\t二\n"
            "U+6728\t木\t木\n"
            "U+6797\t林\t⿰木木\n"
            "U+6DFB\t添\t⿰氵忝\n");
  std::this_thread::sleep_for(std::chrono::milliseconds(20));
  if (!Check(task.Run(&deployer), "changed sources rebuild"))
    return 1;
  if (!Check(fs::last_write_time(output) > first_time,
             "output is rebuilt after source change")) {
    return 1;
  }

  fs::remove_all(root, ec);
  std::cout << "deploy task test passed" << std::endl;
  return 0;
}
