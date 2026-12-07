project(rime-ids-reverse)
cmake_minimum_required(VERSION 3.10)

aux_source_directory(src ids_reverse_src)

add_library(rime-ids-reverse-objs OBJECT ${ids_reverse_src})
if(BUILD_SHARED_LIBS)
  set_target_properties(rime-ids-reverse-objs
    PROPERTIES
    POSITION_INDEPENDENT_CODE ON)
endif()

set(plugin_name rime-ids-reverse PARENT_SCOPE)
set(plugin_objs $<TARGET_OBJECTS:rime-ids-reverse-objs> PARENT_SCOPE)
set(plugin_deps ${rime_library} PARENT_SCOPE)
set(plugin_modules "ids_reverse" PARENT_SCOPE)

# 部署期数据生成器默认编译进插件；命令行工具仅用于本地/CI 对拍。
option(IDS_REVERSE_BUILD_DATA_TOOL
  "Build the ids_reverse command line data generator" OFF)
# 插件对象是否已经在 rime 库里：
# - merged + 不分离：在 rime 库里，不再重复链接；
# - merged + 分离：在 rime-plugins 里，工具需要显式链接对象；
# - 非 merged：在插件 .so 里，工具需要显式链接对象。
set(ids_reverse_link_objects FALSE)
if(NOT BUILD_MERGED_PLUGINS OR BUILD_SEPARATE_LIBS)
  set(ids_reverse_link_objects TRUE)
endif()

if(IDS_REVERSE_BUILD_DATA_TOOL)
  add_executable(ids_reverse_data_gen tools/ids_data_gen.cc)
  target_include_directories(ids_reverse_data_gen PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src)
  if(ids_reverse_link_objects)
    target_sources(ids_reverse_data_gen PRIVATE
      $<TARGET_OBJECTS:rime-ids-reverse-objs>)
  endif()
  target_link_libraries(ids_reverse_data_gen PRIVATE ${rime_library})
endif()

# 安装全部 IDS 源数据，部署任务可直接在共享数据目录中找到并生成 ids_data.bin。
# Lua 版本不随 CMake 安装，需要时手动复制到 <共享数据目录>/lua/ 或
# <用户数据目录>/lua/。
if(DEFINED RIME_DATA_DIR)
  set(ids_reverse_install_data_dir
    "${CMAKE_INSTALL_FULL_DATADIR}/${RIME_DATA_DIR}/ids_reverse")
  install(FILES
    ${CMAKE_CURRENT_SOURCE_DIR}/data/IDS_raw.TXT
    ${CMAKE_CURRENT_SOURCE_DIR}/data/ids_zitools.txt
    ${CMAKE_CURRENT_SOURCE_DIR}/data/ids_lv1.txt
    ${CMAKE_CURRENT_SOURCE_DIR}/data/EquivalentUnifiedIdeograph.txt
    ${CMAKE_CURRENT_SOURCE_DIR}/data/excel_sheet2_pinyin.json
    ${CMAKE_CURRENT_SOURCE_DIR}/data/ids_variants.txt
    ${CMAKE_CURRENT_SOURCE_DIR}/data/wanxiang_charset.dict.yaml
    ${CMAKE_CURRENT_SOURCE_DIR}/data/pinyin_readings.txt
    ${CMAKE_CURRENT_SOURCE_DIR}/data/nfkd_compat.txt
    DESTINATION ${ids_reverse_install_data_dir})
  target_compile_definitions(rime-ids-reverse-objs PRIVATE
    IDS_REVERSE_INSTALL_DATA_DIR="${ids_reverse_install_data_dir}")
endif()
