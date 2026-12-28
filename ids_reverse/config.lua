-- ids_reverse/config.lua — Rime Schema 配置读取、双模式开关与 O 模式状态编码辅助。
--
-- 本模块封装所有不直接发射候选的 Rime 状态操作：
--   1. Schema 配置读取 (`default_config` / `load_config` / `show_options`)
--   2. Context 属性编解码 (`read_hybrid_state` / `save_hybrid_state` / `build_hybrid_input`)
--   3. RPN 栈状态检验 (`rpn_can_apply` / `rpn_append`) 与异体字/候选段定位辅助。

local function create_config_module(text, store_mod, codec_mod)
  local M = {}

  local INVALID_ID = text.INVALID_ID
  local BLOCK_ALIAS_MAP = text.BLOCK_ALIAS_MAP
  local log_error = text.log_error
  local starts_with = text.starts_with
  local ends_with = text.ends_with
  local to_lower_ascii = text.to_lower_ascii
  local decode_next = text.decode_next
  local cp_to_utf8 = text.cp_to_utf8
  local last_utf8_char_bytes = text.last_utf8_char_bytes
  local utf8_length = text.utf8_length
  local has_han_char = text.has_han_char
  local is_component_char = text.is_component_char
  local is_component_code_point = text.is_component_code_point
  local is_idc = text.is_idc
  local operator_display = text.operator_display
  local normalize_component_expression = text.normalize_component_expression

  local function is_unicode_space(cp)
    return cp == 0xA0 or (cp >= 0x2000 and cp <= 0x200A)
        or cp == 0x2028 or cp == 0x2029 or cp == 0x202F or cp == 0x205F
        or cp == 0x3000
  end

  local function is_valid_operator_symbol(s)
    if type(s) ~= "string" or s == "" then return false end
    local cp, nextpos = decode_next(s, 0)
    if cp == 0 or nextpos ~= #s or cp_to_utf8(cp) ~= s then return false end
    if cp < 0x20 or cp == 0x20 or (cp >= 0x7F and cp <= 0x9F) or cp == 0x27
       or is_unicode_space(cp) then
      return false
    end
    if (cp >= 0x30 and cp <= 0x39) or (cp >= 0x41 and cp <= 0x5A)
       or (cp >= 0x61 and cp <= 0x7A) then
      return false
    end
    if is_idc(cp) or is_component_char(cp) then return false end
    return true
  end

  -- Context 属性名与状态标签常量，供 processor / segmentor / translator / filter 共享。
  M.HYBRID_STATE_PROPERTY = "ids_reverse_components"
  M.VARIANTS_PROPERTY = "ids_reverse_variants"
  M.VARIANTS_RESULT_PROPERTY = "ids_reverse_variants_result"
  M.RESULT_SEGMENT_TAG = "ids_reverse_result"
  M.SAVED_AUTO_COMMIT_PROPERTY = "ids_reverse_saved_auto_commit"

  -- -------------------------------------------------------------------------
  -- 配置默认值与 Schema 读取
  -- -------------------------------------------------------------------------

  --- 返回插件默认配置表。
  function M.default_config()
    return {
      search = { prefix = "I", tips = "〔部首拼音检字〕" },
      hybrid = { prefix = "O", tips = "〔汉字部件检字〕" },
      tag = "ids_reverse",
      data_path = "ids_data.bin",
      custom_path = "",
      algebra = {},
      ids_format = "unicode",
      operator = { plus = "+", minus = "-", exclude = "!", variant = "=" },
      variant_trigger = "/",
      variant_replace_key = "Shift+V",
      replace_key = "Tab",
      replace_digit_modifier = "Control",
      ids_commit_key = "Control+Shift+I",
      max_results = 150,
      show_pinyin = true,
      show_ids = true,
      show_unicode = true,
      show_block = true,
      unshifted_operators = true,
      has_sw_pinyin = false,
      has_sw_ids = false,
      has_sw_unicode = false,
      has_sw_block = false,
      disabled_blocks = {},
      disabled_blocks_enabled = false,
    }
  end

  local function config_name_space(env)
    local ns = env.name_space or ""
    if ns == "" or ns:sub(1, 1) == "*" or ns == "processor"
       or ns == "segmentor" or ns == "translator" or ns == "filter" then
      return "ids_reverse"
    end
    return ns
  end

  local function config_list_size(list)
    if not list then return 0 end
    if type(list.size) == "function" then return list:size() end
    return list.size or 0
  end

  local function get_algebra(conf, ns)
    local out = {}
    local list = conf:get_list(ns .. "/algebra")
    for i = 0, config_list_size(list) - 1 do
      local value = list:get_value_at(i)
      local rule = value and value:get_string()
      if rule and rule ~= "" then out[#out + 1] = rule end
    end
    return out
  end

  --- 从 Rime env 读取 `ids_reverse/*`（或自定义命名空间）及 `switches` 配置。
  function M.load_config(env)
    local cfg = M.default_config()
    local ns = config_name_space(env)
    cfg.ns = ns
    local conf = env.engine and env.engine.schema and env.engine.schema.config
    if not conf then return cfg end
    local function get_s(key, dst)
      local v = conf:get_string(ns .. "/" .. key)
      if v and v ~= "" then return v end
      return dst
    end

    cfg.search.prefix = get_s("search_prefix", cfg.search.prefix)
    cfg.search.tips = get_s("search_tips", cfg.search.tips)
    cfg.hybrid.prefix = get_s("hybrid_prefix", cfg.hybrid.prefix)
    cfg.hybrid.tips = get_s("hybrid_tips", cfg.hybrid.tips)
    cfg.tag = get_s("tag", cfg.tag)
    if cfg.search.prefix == cfg.hybrid.prefix then
      log_error("ids_reverse: search_prefix 与 hybrid_prefix 相同（'"
                .. cfg.search.prefix .. "'），search 模式优先")
    end
    cfg.data_path = get_s("data_file", cfg.data_path)
    cfg.custom_path = get_s("custom_file", cfg.custom_path)
    cfg.algebra = get_algebra(conf, ns)
    cfg.ids_format = get_s("ids_format", cfg.ids_format)
    cfg.variant_trigger = get_s("variant_trigger", cfg.variant_trigger)
    cfg.variant_replace_key = get_s("variant_replace_key", cfg.variant_replace_key)
    local replace_key = conf:get_string(ns .. "/replace_key")
    if replace_key ~= nil then cfg.replace_key = replace_key end
    local replace_digit_mod = conf:get_string(ns .. "/replace_digit_modifier")
    if replace_digit_mod ~= nil then cfg.replace_digit_modifier = replace_digit_mod end
    local ids_commit_key = conf:get_string(ns .. "/ids_commit_key")
    if ids_commit_key ~= nil then cfg.ids_commit_key = ids_commit_key end

    local max_results = conf:get_int(ns .. "/max_results")
    if max_results and max_results > 0 then cfg.max_results = max_results end
    local v
    v = conf:get_bool(ns .. "/show_pinyin")
    if v ~= nil then cfg.show_pinyin = v end
    v = conf:get_bool(ns .. "/show_ids")
    if v ~= nil then cfg.show_ids = v end
    v = conf:get_bool(ns .. "/show_unicode")
    if v ~= nil then cfg.show_unicode = v end
    v = conf:get_bool(ns .. "/show_block")
    if v ~= nil then cfg.show_block = v end
    v = conf:get_bool(ns .. "/unshifted_operators")
    if v ~= nil then cfg.unshifted_operators = v end

    if cfg.variant_trigger == "" then cfg.variant_trigger = "/" end
    if cfg.variant_replace_key == "" then cfg.variant_replace_key = "Shift+V" end
    if cfg.max_results <= 0 then cfg.max_results = 150 end

    local function read_operator(key, dst)
      local v = conf:get_string(ns .. "/operator/" .. key)
      if v ~= nil then return v end
      return dst
    end
    cfg.operator.plus = read_operator("plus", cfg.operator.plus)
    cfg.operator.minus = read_operator("minus", cfg.operator.minus)
    cfg.operator.exclude = read_operator("exclude", cfg.operator.exclude)
    cfg.operator.variant = read_operator("variant", cfg.operator.variant)
    local function fix_operator(key, value, fallback)
      if not is_valid_operator_symbol(value) then
        log_error("ids_reverse: operator/" .. key .. " 非法（需为单个可见非字母数字字符：'"
                  .. tostring(value) .. "'），回退默认 '" .. fallback .. "'")
        return fallback
      end
      return value
    end
    cfg.operator.plus = fix_operator("plus", cfg.operator.plus, "+")
    cfg.operator.minus = fix_operator("minus", cfg.operator.minus, "-")
    cfg.operator.exclude = fix_operator("exclude", cfg.operator.exclude, "!")
    if cfg.operator.variant ~= "" and not is_valid_operator_symbol(cfg.operator.variant) then
      log_error("ids_reverse: operator/variant 非法（需为单个可见非字母数字字符或空串：'"
                .. tostring(cfg.operator.variant) .. "'），回退默认 '='")
      cfg.operator.variant = "="
    end
    local function op_reserved(symbol)
      return symbol == "/" or symbol == cfg.search.prefix
          or symbol == cfg.hybrid.prefix
          or (cfg.variant_trigger ~= "" and symbol == cfg.variant_trigger)
    end
    if cfg.operator.plus == cfg.operator.minus
       or cfg.operator.plus == cfg.operator.exclude
       or cfg.operator.minus == cfg.operator.exclude
       or op_reserved(cfg.operator.plus)
       or op_reserved(cfg.operator.minus)
       or op_reserved(cfg.operator.exclude) then
      log_error("ids_reverse: operator 符号彼此重复或与保留配置冲突，回退默认 (+ - !)")
      cfg.operator.plus = "+"
      cfg.operator.minus = "-"
      cfg.operator.exclude = "!"
    end
    if cfg.operator.variant ~= ""
       and (cfg.operator.variant == cfg.operator.plus
            or cfg.operator.variant == cfg.operator.minus
            or cfg.operator.variant == cfg.operator.exclude
            or op_reserved(cfg.operator.variant)) then
      log_error("ids_reverse: operator/variant 与其他操作符或保留配置冲突，回退默认 '='")
      cfg.operator.variant = "="
    end

    local switches = conf:get_list("switches")
    for i = 0, config_list_size(switches) - 1 do
      local item = switches:get_at(i)
      local map = item and item:get_map()
      if map then
        local value = map:get_value("name")
        local name = value and value:get_string()
        if name == "show_pinyin" then cfg.has_sw_pinyin = true
        elseif name == "show_ids" then cfg.has_sw_ids = true
        elseif name == "show_unicode" then cfg.has_sw_unicode = true
        elseif name == "show_block" then cfg.has_sw_block = true end
      end
    end

    local function add_block(name)
      local b = BLOCK_ALIAS_MAP[to_lower_ascii(name)]
      if b ~= nil then
        cfg.disabled_blocks[b] = true
        cfg.disabled_blocks_enabled = true
      end
    end
    local list = conf:get_list(ns .. "/disabled_blocks")
    for i = 0, config_list_size(list) - 1 do
      local value = list:get_value_at(i)
      local name = value and value:get_string()
      if name then add_block(name) end
    end
    local str = conf:get_string(ns .. "/disabled_blocks")
    if str and str ~= "" then
      for name in str:gmatch("[^,%s]+") do add_block(name) end
    end
    return cfg
  end

  --- 读取结合当前 schema switch 覆盖后的注释展示选项。
  function M.show_options(config, ctx)
    local show_pinyin = config.show_pinyin
    local show_ids = config.show_ids
    local show_unicode = config.show_unicode
    local show_block = config.show_block
    if ctx then
      if config.has_sw_pinyin then show_pinyin = ctx:get_option("show_pinyin") end
      if config.has_sw_ids then show_ids = ctx:get_option("show_ids") end
      if config.has_sw_unicode then show_unicode = ctx:get_option("show_unicode") end
      if config.has_sw_block then show_block = ctx:get_option("show_block") end
    end
    return show_pinyin, show_ids, show_unicode, show_block
  end

  -- -------------------------------------------------------------------------
  -- Context 模式与 O 模式已选部件层状态管理
  -- -------------------------------------------------------------------------

  --- 判断上下文是否处于指定前缀的反查模式（非 ascii_mode 且输入以前缀开头）。
  function M.is_reverse_active(ctx, prefix)
    if not ctx or prefix == "" then return false end
    if ctx:get_option("ascii_mode") then return false end
    return starts_with(ctx.input, prefix)
  end

  --- 判断未确认输入是否处于纯字母部件编码输入阶段（非中文部件也非 `/` 异体字触发）。
  function M.is_component_code_pending(pending, config)
    if pending == "" then return false end
    if pending:find("[\128-\255]") then return false end
    if config.variant_trigger ~= ""
       and ends_with(pending, config.variant_trigger) then
      return false
    end
    return true
  end

  --- 解析 Context 中保存的部件状态层，并与当前 `ctx.input` 对齐提取末尾 `pending`。
  function M.read_hybrid_state(ctx, prefix)
    local st = { components = {}, codes = {}, pending = "" }
    local prop = ctx:get_property(M.HYBRID_STATE_PROPERTY) or ""
    local pos = 1
    while pos <= #prop do
      local nl = prop:find("\n", pos, true)
      if not nl then nl = #prop + 1 end
      local line = prop:sub(pos, nl - 1)
      if line:sub(-1) == "\r" then line = line:sub(1, -2) end
      local tab = line:find("\t", 1, true)
      if tab then
        st.components[#st.components + 1] = line:sub(1, tab - 1)
        st.codes[#st.codes + 1] = line:sub(tab + 1)
      end
      pos = nl + 1
    end
    local expected = prefix
    for _, code in ipairs(st.codes) do expected = expected .. code .. "'" end
    local input = ctx.input
    if not starts_with(input, expected) then
      st.components = {}
      st.codes = {}
      st.pending = #input > #prefix and input:sub(#prefix + 1) or ""
      return st
    end
    st.pending = input:sub(#expected + 1)
    return st
  end

  --- 序列化并保存 O 模式部件层到 Context 属性。
  function M.save_hybrid_state(ctx, components, codes)
    local out = {}
    for i = 1, math.min(#components, #codes) do
      out[#out + 1] = components[i] .. "\t" .. codes[i] .. "\n"
    end
    ctx:set_property(M.HYBRID_STATE_PROPERTY, table.concat(out))
  end

  --- 退格回退状态后重置末段为 kVoid，确保 Translator 重新触发结果刷新。
  function M.retag_last_segment(ctx, env)
    while not ctx.composition:empty()
          and ctx.composition:back().start == ctx.composition:back()._end do
      ctx.composition:pop_back()
    end
    if not ctx.composition:empty() then
      local sep = ctx.composition:back()
      sep.tags = Set({ env.config.tag, M.RESULT_SEGMENT_TAG })
      sep.status = "kVoid"
    end
    ctx.input = ctx.input
  end

  --- 对直接输入的连写多字部件层按字符退格缩短一字（供单元测试及 Backspace 调用）。
  function M.shorten_last_component_char(st, ops)
    if #st.components == 0 or #st.codes == 0 then return false end
    local component = st.components[#st.components]
    local code = st.codes[#st.codes]
    if component == code then
      local bytes = last_utf8_char_bytes(component)
      if bytes == 0 or bytes >= #component then return false end
      component = component:sub(1, #component - bytes)
      st.components[#st.components] = component
      st.codes[#st.codes] = component
      return true
    end
    -- 直接表达式层：components 保存规范运算符，codes 保存配置的显示符号。
    if normalize_component_expression(code, ops) ~= component then return false end
    local bytes = last_utf8_char_bytes(code)
    if bytes == 0 or bytes >= #code then return false end
    code = code:sub(1, #code - bytes)
    st.components[#st.components] = normalize_component_expression(code, ops)
    st.codes[#st.codes] = code
    return true
  end

  --- 由部件编码层重构完整 O 模式输入串（`<prefix><c1>'<c2>'...`）。
  function M.build_hybrid_input(config, codes)
    local input = config.hybrid.prefix
    for _, code in ipairs(codes) do input = input .. code .. "'" end
    return input
  end

  --- 检查单字候选在当前索引中是否存在异体字。
  function M.has_variants(cand_text)
    local store = store_mod.store()
    if not store then return true end
    local cp, pos = decode_next(cand_text, 0)
    if cp == 0 or pos ~= #cand_text then return false end
    local id = store:id_of_cp(cp)
    if id == INVALID_ID then return false end
    return #store:variants(id) > 0
  end

  --- 进入 O 模式时临时关闭 `_auto_commit`，避免单部上屏中断组合。
  function M.enter_o_mode(ctx)
    if ctx:get_option("_auto_commit") then
      ctx:set_property(M.SAVED_AUTO_COMMIT_PROPERTY, "1")
      ctx:set_option("_auto_commit", false)
    end
  end

  --- 退出 O 模式时恢复此前保存的 `_auto_commit` 状态。
  function M.leave_o_mode(ctx)
    if ctx:get_property(M.SAVED_AUTO_COMMIT_PROPERTY) == "1" then
      ctx:set_property(M.SAVED_AUTO_COMMIT_PROPERTY, "")
      ctx:set_option("_auto_commit", true)
    end
  end

  --- 定位刚发生选词确认的最后一个有效段落。
  function M.selected_segment(ctx)
    local comp = ctx.composition
    if comp:empty() then return nil end
    local segs = comp:toSegmentation()
    local n = segs.size
    if n <= 0 then return nil end
    for i = n - 1, 0, -1 do
      local s = segs:get_at(i)
      if s and s.status == "kSelected" then return s end
    end
    local last = segs:get_at(n - 1)
    if n >= 2 and last and last.start == last._end then
      return segs:get_at(n - 2)
    end
    return last
  end

  --- 确保选单至少准备好当前高亮下标对应的候选条目并返回它。
  function M.prepare_selected_candidate(seg)
    if not seg or not seg.menu then return nil end
    seg.menu:prepare(seg.selected_index + 1)
    return seg:get_candidate_at(seg.selected_index)
  end

  --- 按当前已确认部件层模拟计算 RPN 栈深，判断运算符 (`+` / `-` / `!`) 是否合法。
  function M.is_single_char_decomp_trigger(components)
    return #components == 1
      and utf8_length(components[1]) == 1
      and has_han_char(components[1])
  end

  function M.is_single_char_decomp_state(components)
    return #components == 2
      and utf8_length(components[1]) == 1
      and has_han_char(components[1])
      and components[2] == "-"
  end

  function M.is_single_char_variant_state(components)
    return #components == 2
      and utf8_length(components[1]) == 1
      and has_han_char(components[1])
      and components[2] == "="
  end

  function M.rpn_can_apply(components, op)
    if op == "-" and M.is_single_char_decomp_trigger(components) then
      return true
    end
    local depth = 0
    for _, component in ipairs(components) do
      if component == "+" or component == "-" then
        if depth < 2 then return false end
        depth = depth - 1
      elseif component == "!" then
        if depth < 1 then return false end
        depth = depth - 1
      else
        depth = depth + 1
      end
    end
    if op == "!" then return depth >= 1 end
    return depth >= 2
  end

  --- 将合法后缀运算符作为一个独立层追加到 O 模式输入与状态中。
  function M.rpn_append(ctx, env, st, op)
    if not ctx.composition:empty()
       and ctx.composition:back():has_tag(env.config.tag) then
      ctx:clear_non_confirmed_composition()
    end
    local display = operator_display(op, env.config.operator)
    st.components[#st.components + 1] = op
    st.codes[#st.codes + 1] = display
    M.save_hybrid_state(ctx, st.components, st.codes)
    if ctx.caret_pos ~= #ctx.input then ctx.caret_pos = #ctx.input end
    ctx.input = ctx.input .. display .. "'"
  end

  --- 解析混合待定字符串中的连续字母串与直出部件字符（供单元测试校验切分合法性）。
  function M.parse_pending_components(store, pending, codec)
    local out = { valid = false, tokens = {} }
    if pending == "" then return out end
    local i = 1
    local ascii = {}
    local function flush_ascii()
      if #ascii == 0 then return true end
      local s = table.concat(ascii)
      ascii = {}
      local segs = codec_mod.segment_alpha_string(store, s, codec)
      for _, seg in ipairs(segs) do
        if seg ~= "" then out.tokens[#out.tokens + 1] = seg end
      end
      return #segs > 0
    end
    while i <= #pending do
      local c = pending:sub(i, i)
      if c == "-" or c == "+" or c == "!" or c == "(" or c == ")" then
        return out
      elseif c == "'" or c == " " or c == "\t" or c == "\r" or c == "\n"
         or c == "." or c == "_" then
        if not flush_ascii() then return out end
        i = i + 1
      elseif c:byte() < 0x80 then
        if not c:match("^[A-Za-z1-5]$") then return out end
        ascii[#ascii + 1] = c
        i = i + 1
      else
        if not flush_ascii() then return out end
        local start = i
        local cp
        cp, i = decode_next(pending, i - 1)
        i = i + 1
        if i - 1 == start - 1 or cp == 0 or not is_component_code_point(cp) then
          return out
        end
        out.tokens[#out.tokens + 1] = pending:sub(start, i - 1)
      end
    end
    if not flush_ascii() then return out end
    if #out.tokens > 8 then return out end
    out.valid = #out.tokens > 0
    return out
  end

  return M
end

return create_config_module
