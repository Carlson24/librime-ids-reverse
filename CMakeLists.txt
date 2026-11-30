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

if(BUILD_TEST)
  # MSVC 合并动态库默认不导出插件内部 C++ 符号，无法跨 rime.dll 边界链接内部单测；
  # Linux / 静态 / 分离插件构建仍构建 ids_reverse_deploy_test，Windows 合并 DLL 通过 ids_reverse_hook_test 覆盖部署钩子。
  if(ids_reverse_link_objects OR NOT (WIN32 AND BUILD_SHARED_LIBS))
    add_executable(ids_reverse_deploy_test tests/deploy_task_test.cc)
    target_include_directories(ids_reverse_deploy_test PRIVATE
      ${CMAKE_CURRENT_SOURCE_DIR}/src)
    if(ids_reverse_link_objects)
      target_sources(ids_reverse_deploy_test PRIVATE
        $<TARGET_OBJECTS:rime-ids-reverse-objs>)
    endif()
    target_link_libraries(ids_reverse_deploy_test PRIVATE ${rime_library})
    add_test(NAME ids_reverse_deploy_test
      COMMAND ids_reverse_deploy_test)
  endif()

  add_executable(ids_reverse_hook_test tests/deploy_hook_test.cc)
  target_include_directories(ids_reverse_hook_test PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src)
  if(ids_reverse_link_objects)
    target_sources(ids_reverse_hook_test PRIVATE
      $<TARGET_OBJECTS:rime-ids-reverse-objs>)
  endif()
  if(BUILD_SHARED_LIBS)
    target_compile_definitions(ids_reverse_hook_test PRIVATE RIME_IMPORTS)
  endif()
  target_link_libraries(ids_reverse_hook_test PRIVATE ${rime_library})
  add_test(NAME ids_reverse_hook_test
    COMMAND ids_reverse_hook_test ${RIME_SOURCE_DIR}/data/minimal)
endif()

# Lua 5.5 版本随插件发布。安装到 Rime 的共享数据目录下，供
# lua_processor@*ids_reverse*processor 等组件通过 require 加载。
if(DEFINED RIME_DATA_DIR)
  set(ids_reverse_install_data_dir
    "${CMAKE_INSTALL_FULL_DATADIR}/${RIME_DATA_DIR}/ids_reverse")
  install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/ids_reverse.lua
    DESTINATION ${CMAKE_INSTALL_FULL_DATADIR}/${RIME_DATA_DIR}/lua)
  # 原始 IDS 数据由用户手动提供；这里只安装体积较小的派生表。
  install(FILES
    ${CMAKE_CURRENT_SOURCE_DIR}/data/pinyin_readings.txt
    ${CMAKE_CURRENT_SOURCE_DIR}/data/nfkd_compat.txt
    DESTINATION ${ids_reverse_install_data_dir})
  target_compile_definitions(rime-ids-reverse-objs PRIVATE
    IDS_REVERSE_INSTALL_DATA_DIR="${ids_reverse_install_data_dir}")
endif()
