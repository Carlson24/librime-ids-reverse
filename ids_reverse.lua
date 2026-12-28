-- ids_reverse.lua — ids-reverse Rime Lua 模块入口。
--
-- 本文件仅作为薄装配层，对外暴露四个 Rime 组件与测试内部接口 `_internal`；
-- 具体逻辑按职责拆分为 `ids_reverse/` 目录下的 7 个独立子模块：
--   ids_reverse/text.lua       — UTF-8 编解码、规范化映射 (canon) 与注释格式化
--   ids_reverse/store.lua      — IDS5 v6 单文件索引 (`ids_data.bin`) 分页读取与自定义规则
--   ids_reverse/regex.lua      — Boost.Regex 轻量子集与拼写代数快路径规则编译
--   ids_reverse/codec.lua      — 拼写代数编解码器 (`Codec`) 与拼音音节切分
--   ids_reverse/search.lua     — 部件分解、倒排求交、RPN 部件代数与多策略排序
--   ids_reverse/config.lua     — Schema 配置加载、双模式上下文与 O 模式状态管理
--   ids_reverse/components.lua — Rime processor / segmentor / translator / filter
--
-- Rime 方案挂载示例：
--   lua_processor@*ids_reverse*processor@ids_reverse
--   lua_segmentor@*ids_reverse*segmentor@ids_reverse
--   lua_translator@*ids_reverse*translator@ids_reverse
--   lua_filter@*ids_reverse*filter@ids_reverse

local function resolve_module_dir()
  if debug and debug.getinfo then
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    if src:sub(1, 1) == "@" then src = src:sub(2) end
    local dir = src:match("^(.*)[/\\][^/\\]+$")
    if dir and dir ~= "" then return dir end
  end
  return nil
end

local module_dir = resolve_module_dir()

--- 同时兼容 `dofile(".../ids_reverse.lua")` 与 Rime `require("*ids_reverse...")` 的子模块加载器。
local function load_submodule(name)
  if module_dir then
    local path = module_dir .. "/ids_reverse/" .. name .. ".lua"
    local f = io.open(path, "rb")
    if f then
      f:close()
      return dofile(path)
    end
  end
  if _G.rime_api then
    local sep = package.config:sub(1, 1)
    for _, base in ipairs({
      _G.rime_api.get_user_data_dir(),
      _G.rime_api.get_shared_data_dir(),
    }) do
      if base and base ~= "" then
        local path = base .. sep .. "lua" .. sep .. "ids_reverse" .. sep .. name .. ".lua"
        local f = io.open(path, "rb")
        if f then
          f:close()
          return dofile(path)
        end
      end
    end
  end
  return require("ids_reverse." .. name)
end

-- 按依赖顺序装配各个子模块，避免全局状态污染。
local text = load_submodule("text")
local store_mod = load_submodule("store")(text)
local regex = load_submodule("regex")
local codec_mod = load_submodule("codec")(text, regex)
local search_mod = load_submodule("search")(text, store_mod)
local config_mod = load_submodule("config")(text, store_mod, codec_mod)
local components = load_submodule("components")(
  text, store_mod, codec_mod, search_mod, config_mod
)

local M = {}

M.processor = components.processor
M.segmentor = components.segmentor
M.translator = components.translator
M.filter = components.filter

-- 供纯 Lua 单元测试与基准测试使用的内部接口；不影响 Rime 组件行为。
M._internal = {
  Store = store_mod.Store,
  store = store_mod.store,
  search_components = search_mod.search_components,
  search_hybrid = search_mod.search_hybrid,
  get_component_candidates = search_mod.get_component_candidates,
  get_pinyin_candidates = search_mod.get_pinyin_candidates,
  build_comment = text.build_comment,
  ids_of_text = text.ids_of_text,
  format_ids = text.format_ids,
  canon = text.canon,
  utf8_chars = text.utf8_chars,
  utf8_length = text.utf8_length,
  segment_alpha_string = codec_mod.segment_alpha_string,
  build_codec = codec_mod.build_codec,
  get_codec = codec_mod.get_codec,
  normalize_component = search_mod.normalize_component,
  parse_pending_components = config_mod.parse_pending_components,
  evaluate_rpn_expression = search_mod.evaluate_rpn_layers,
  rpn_can_apply = config_mod.rpn_can_apply,
  is_single_char_decomp_trigger = config_mod.is_single_char_decomp_trigger,
  is_single_char_decomp_state = config_mod.is_single_char_decomp_state,
  is_single_char_variant_state = config_mod.is_single_char_variant_state,
  split_component_expression = search_mod.split_component_expression,
  is_component_expression = text.is_component_expression,
  normalize_component_expression = text.normalize_component_expression,
  operator_canonical = text.operator_canonical,
  operator_display = text.operator_display,
  match_operator_at = text.match_operator_at,
  is_component_code_pending = config_mod.is_component_code_pending,
  has_han_char = text.has_han_char,
  shorten_last_component_char = config_mod.shorten_last_component_char,
  build_variant_candidates = components.build_variant_candidates,
  clear_query_caches = function() search_mod.clear_query_caches(codec_mod) end,
  load_config = config_mod.load_config,
  leaf_struct_hash = store_mod.leaf_struct_hash,
}

return M
