-- ids_reverse/components.lua — Rime 四大组件实现：processor / segmentor / translator / filter。
--
-- 分工遵循 Rime 原生流水线约定：
--   - processor ：管理 O 模式按键拦截、部件上层与 RPN 追加、异体字 `/`/`Shift+V` 与 `ids_commit_key`，
--                 数字选词与 `;` 选词直接放行交由 Rime 原生 `selector` 处理。
--   - segmentor ：识别 I 模式前缀整段打标，并在 O 模式下分段隔离已选部件与待翻译部件编码。
--   - translator：生成 I 模式拼音检字候选，以及 O 模式结果/异体字/直出部件表达式候选；
--                 纯 ASCII 部件输入直接委托当前方案自身词典翻译器产出单部件或多部件词组。
--   - filter    ：在 O 模式部件编码输入期间去重并保留含汉字候选；其余阶段保留结果候选与合法部件表达式。

local function create_components_module(text, store_mod, codec_mod, search_mod, config_mod)
  local M = {}

  local INVALID_ID = text.INVALID_ID
  local starts_with = text.starts_with
  local ends_with = text.ends_with
  local decode_next = text.decode_next
  local cp_to_utf8 = text.cp_to_utf8
  local utf8_length = text.utf8_length
  local last_utf8_char_bytes = text.last_utf8_char_bytes
  local has_han_char = text.has_han_char
  local is_component_expression = text.is_component_expression
  local normalize_component_expression = text.normalize_component_expression
  local operator_display = text.operator_display
  local match_operator_at = text.match_operator_at
  local build_comment = text.build_comment
  local ids_of_text = text.ids_of_text

  local ensure_store = store_mod.ensure_store
  local get_codec = codec_mod.get_codec
  local search_components = search_mod.search_components
  local search_hybrid = search_mod.search_hybrid
  local split_component_expression = search_mod.split_component_expression

  local HYBRID_STATE_PROPERTY = config_mod.HYBRID_STATE_PROPERTY
  local VARIANTS_PROPERTY = config_mod.VARIANTS_PROPERTY
  local VARIANTS_RESULT_PROPERTY = config_mod.VARIANTS_RESULT_PROPERTY
  local RESULT_SEGMENT_TAG = config_mod.RESULT_SEGMENT_TAG
  local load_config = config_mod.load_config
  local show_options = config_mod.show_options
  local is_reverse_active = config_mod.is_reverse_active
  local is_component_code_pending = config_mod.is_component_code_pending
  local read_hybrid_state = config_mod.read_hybrid_state
  local save_hybrid_state = config_mod.save_hybrid_state
  local retag_last_segment = config_mod.retag_last_segment
  local shorten_last_component_char = config_mod.shorten_last_component_char
  local build_hybrid_input = config_mod.build_hybrid_input
  local has_variants = config_mod.has_variants
  local is_single_char_decomp_trigger = config_mod.is_single_char_decomp_trigger
  local is_single_char_decomp_state = config_mod.is_single_char_decomp_state
  local is_single_char_variant_state = config_mod.is_single_char_variant_state
  local enter_o_mode = config_mod.enter_o_mode
  local leave_o_mode = config_mod.leave_o_mode
  local selected_segment = config_mod.selected_segment
  local prepare_selected_candidate = config_mod.prepare_selected_candidate
  local rpn_can_apply = config_mod.rpn_can_apply
  local rpn_append = config_mod.rpn_append

  local function is_result_type(ctype, gtype)
    return ctype == "ids_reverse" or ctype == "hanzi_result"
        or gtype == "ids_reverse" or gtype == "hanzi_result"
  end

  -- -------------------------------------------------------------------------
  -- Processor：快捷键、O 模式选部回调与 RPN 按键处理
  -- -------------------------------------------------------------------------

  local function matches_key(key_event, target)
    if not target or target.keycode == 0 then return false end
    -- 忽略 CapsLock (bit 1) 修饰位，对齐 Rime KeyEvent 匹配逻辑。
    local modifier = key_event.modifier & ~2
    local target_modifier = target.modifier & ~2
    if modifier ~= target_modifier then return false end
    local code = key_event.keycode
    local target_code = target.keycode
    if code == target_code then return true end
    local function lower(c)
      if c >= 0x41 and c <= 0x5A then return c + 0x20 end
      return c
    end
    return lower(code) == lower(target_code)
  end

  -- 匹配配置中的操作符按键；保留默认 '+' 的 '=' 键及默认 '!' 的 Shift+1 别名。
  local function matches_operator_key(key_event, ops)
    if key_event:ctrl() or key_event:alt() then return nil end
    local repr = key_event:repr()
    local code = key_event.keycode
    local shift = key_event:shift()
    local function exact(symbol)
      if not symbol or symbol == "" then return false end
      if repr == symbol then return true end
      local cp = decode_next(symbol, 0)
      return cp ~= 0 and cp ~= nil and code == cp
    end
    -- 先按配置字符精确匹配，避免默认 '+' 的 '=' 别名抢占自定义的 '=' 操作符。
    if exact(ops.plus) then return "+" end
    if exact(ops.minus) then return "-" end
    if exact(ops.exclude) then return "!" end
    if ops.plus == "+"
       and (code == 0x3D or repr == "equal" or repr == "=") then
      return "+"
    end
    if ops.exclude == "!" and code == 0x31 and shift then return "!" end
    return nil
  end

  local function handle_ids_hotkey(key_event, ctx, env)
    if ctx.composition:empty() then return false end
    if not is_reverse_active(ctx, env.config.hybrid.prefix) then return false end
    if not matches_key(key_event, env.ids_commit_key) then return false end

    local seg = ctx.composition:back()
    local cand = prepare_selected_candidate(seg)
    if not cand or cand.text == "" then return false end
    local store = ensure_store(env.config)
    if not store then return false end
    local ids = ids_of_text(store, cand.text)
    if ids == "" then return false end
    env.engine:commit_text(ids)
    leave_o_mode(ctx)
    ctx:clear()
    return true
  end

  -- 内部重建输入时屏蔽 on_update 的外部清空清理，避免误删刚写入的状态/属性。
  local function reset_context(ctx, env)
    env.resetting = true
    ctx:clear()
    env.resetting = false
  end

  local function matches_replace_digit_mod(ctrl, alt, shift, mod)
    if not mod or mod == "" then return false end
    local m = mod:lower()
    if m == "control" or m == "ctrl" then
      return ctrl and not alt and not shift
    elseif m == "alt" then
      return alt and not ctrl and not shift
    elseif m == "shift" then
      return shift and not ctrl and not alt
    end
    return false
  end

  local function matches_variant_op_key(key_event, ops)
    local sym = ops and ops.variant or "="
    if sym == "" then return false end
    local repr = key_event:repr()
    if repr == sym then return true end
    local code = key_event.keycode
    if sym == "=" and (code == 0x3D or repr == "equal") then return true end
    return false
  end

  local function try_replace_composition(ctx, env, index)
    if not ctx or not is_reverse_active(ctx, env.config.hybrid.prefix) then
      return false
    end
    if not ctx:has_menu() or ctx.composition:empty() then return false end
    local seg = ctx.composition:back()
    if not seg or not seg.menu then return false end
    seg.menu:prepare(index + 1)
    local cand = seg:get_candidate_at(index)
    if not cand or cand.text == "" then return false end
    local genuine = cand:get_genuine()
    local text = genuine and genuine.text or cand.text
    if text == "" or not has_han_char(text) then return false end

    reset_context(ctx, env)
    save_hybrid_state(ctx, { text }, { text })
    local input = env.config.hybrid.prefix .. text .. "'"
    ctx.input = input
    ctx.caret_pos = #input
    enter_o_mode(ctx)
    return true
  end

  local function try_replace_variant(ctx, env)
    if not ctx or not is_reverse_active(ctx, env.config.hybrid.prefix) then
      return false
    end
    if ctx:get_property(VARIANTS_PROPERTY) == "" then return false end
    if not ctx:has_menu() or ctx.composition:empty() then return false end

    local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
    local trigger = env.config.variant_trigger
    if not ends_with(st.pending, trigger) then return false end

    local seg = ctx.composition:back()
    local cand = prepare_selected_candidate(seg)
    if not cand or cand.text == "" or cand.type ~= "ids_reverse" then return false end

    local base = ctx:get_property(VARIANTS_PROPERTY)
    local variant = cand.text
    if variant == base then return true end

    local pending_query = st.pending:sub(1, #st.pending - #trigger)
    local result_replacement = (pending_query == "")
    ctx:set_property(VARIANTS_PROPERTY, "")
    ctx:set_property(VARIANTS_RESULT_PROPERTY, variant)

    if result_replacement then
      local expression = table.concat(st.codes) .. variant
      save_hybrid_state(ctx, {}, {})
      reset_context(ctx, env)
      ctx.input = env.config.hybrid.prefix .. expression
    else
      local components, codes = {}, {}
      for i = 1, #st.components do
        components[#components + 1] = st.components[i]
        codes[#codes + 1] = st.codes[i] or st.components[i]
      end
      components[#components + 1] = variant
      codes[#codes + 1] = variant
      save_hybrid_state(ctx, components, codes)
      reset_context(ctx, env)
      ctx.input = build_hybrid_input(env.config, codes)
    end
    return true
  end

  local function on_select(ctx, env)
    if not is_reverse_active(ctx, env.config.hybrid.prefix) then return end
    local seg = selected_segment(ctx)
    local cand = prepare_selected_candidate(seg)
    if not cand then return end

    local genuine = cand:get_genuine()
    local ctype = cand.type
    local gtype = genuine and genuine.type or ctype
    local cand_text = cand.text
    local component = genuine and genuine.text or cand_text

    ctx:set_property(VARIANTS_PROPERTY, "")
    ctx:set_property(VARIANTS_RESULT_PROPERTY, "")

    if is_result_type(ctype, gtype) then
      env.engine:commit_text(cand_text)
      leave_o_mode(ctx)
      ctx:clear()
      return
    end

    local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
    local tail = ""
    if cand._end > 0 and cand._end < #ctx.input then
      tail = ctx.input:sub(cand._end + 1)
    end
    local base = ctx.input:sub(1, #ctx.input - #st.pending)
    st.components[#st.components + 1] = component
    st.codes[#st.codes + 1] = component
    save_hybrid_state(ctx, st.components, st.codes)
    while not ctx.composition:empty() and ctx.composition:back()._end > #base do
      ctx.composition:pop_back()
    end
    ctx.input = base .. component .. "'" .. tail
  end

  local function clear_o_mode_properties(ctx)
    if ctx:get_property(HYBRID_STATE_PROPERTY) ~= "" then
      ctx:set_property(HYBRID_STATE_PROPERTY, "")
    end
    if ctx:get_property(VARIANTS_PROPERTY) ~= "" then
      ctx:set_property(VARIANTS_PROPERTY, "")
    end
    if ctx:get_property(VARIANTS_RESULT_PROPERTY) ~= "" then
      ctx:set_property(VARIANTS_RESULT_PROPERTY, "")
    end
  end

  local function on_update(ctx, env)
    if env.resetting then return end
    if not is_reverse_active(ctx, env.config.hybrid.prefix) then
      leave_o_mode(ctx)
      if ctx.input == "" then
        clear_o_mode_properties(ctx)
      end
      return
    end
    if not ctx.composition:empty() then
      ctx.composition:back().prompt = env.config.hybrid.tips
    end
  end

  local function processor_init(env)
    env.config = load_config(env)
    env.conns = {}
    local ctx = env.engine.context
    env.conns[#env.conns + 1] = ctx.select_notifier:connect(
      function(c) on_select(c, env) end)
    env.conns[#env.conns + 1] = ctx.update_notifier:connect(
      function(c) on_update(c, env) end)
    if _G.KeyEvent and env.config.variant_replace_key ~= "" then
      env.variant_key = _G.KeyEvent(env.config.variant_replace_key)
    end
    if _G.KeyEvent and env.config.replace_key and env.config.replace_key ~= "" then
      env.replace_key = _G.KeyEvent(env.config.replace_key)
    end
    if _G.KeyEvent and env.config.ids_commit_key ~= "" then
      env.ids_commit_key = _G.KeyEvent(env.config.ids_commit_key)
    end
  end

  local function processor_fini(env)
    if env.conns then
      for _, c in ipairs(env.conns) do c:disconnect() end
      env.conns = nil
    end
  end

  local function processor_func(key_event, env)
    if key_event:release() then return 2 end
    local ctx = env.engine.context
    if not ctx then return 2 end

    if not is_reverse_active(ctx, env.config.hybrid.prefix) then
      leave_o_mode(ctx)
      if not ctx:get_option("ascii_mode") and not ctx:is_composing() then
        local ctrl, alt = key_event:ctrl(), key_event:alt()
        if not ctrl and not alt then
          local repr = key_event:repr()
          if repr == env.config.search.prefix then
            ctx:push_input(env.config.search.prefix)
            return 1
          end
          if repr == env.config.hybrid.prefix then
            ctx:push_input(env.config.hybrid.prefix)
            enter_o_mode(ctx)
            return 1
          end
        end
      end
      return 2
    end

    if handle_ids_hotkey(key_event, ctx, env) then return 1 end

    local repr = key_event:repr()
    local code = key_event.keycode
    local ctrl, alt, shift = key_event:ctrl(), key_event:alt(), key_event:shift()

    enter_o_mode(ctx)

    if code == 0xFF1B or repr == "Escape" then
      ctx:set_property(VARIANTS_PROPERTY, "")
      ctx:set_property(VARIANTS_RESULT_PROPERTY, "")
      leave_o_mode(ctx)
      ctx:clear()
      return 1
    end

    if code == 0xFF0D or code == 0xFF8D or repr == "Return" then
      local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
      if #st.components == 0 and st.pending == "" then
        env.engine:commit_text(env.config.hybrid.prefix)
        leave_o_mode(ctx)
        ctx:clear()
        return 1
      end
      if ctx:has_menu() then
        local cand = ctx:get_selected_candidate()
        if cand then
          local genuine = cand:get_genuine()
          local ctype = cand.type
          local gtype = genuine and genuine.type or ctype
          local is_multi_component =
              (ctype == "hanzi_component" or gtype == "hanzi_component")
              and utf8_length(cand.text) > 1
          local is_delegated = is_component_code_pending(st.pending, env.config)
          if is_result_type(ctype, gtype) or is_multi_component or is_delegated then
            ctx:confirm_current_selection()
            return 1
          end
        end
      end
      if st.pending ~= "" then
        -- 仅汉字部件表达式可作为未出候选时的待组部件继续运算；
        -- ASCII 编码不属于 O 模式操作数，仍交由普通 translator 处理。
        if not is_component_code_pending(st.pending, env.config)
           and is_component_expression(st.pending, env.config.operator) then
          if not ctx.composition:empty() then ctx.composition:pop_back() end
          st.components[#st.components + 1] = normalize_component_expression(
            st.pending, env.config.operator)
          st.codes[#st.codes + 1] = st.pending
          save_hybrid_state(ctx, st.components, st.codes)
          ctx:push_input("'")
          return 1
        end
        return 2
      end
      if ctx:has_menu() and ctx:get_selected_candidate() then
        ctx:confirm_current_selection()
        return 1
      end
      return 2
    end

    if code == 0xFF08 or repr == "BackSpace" then
      ctx:set_property(VARIANTS_RESULT_PROPERTY, "")
      local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
      if st.pending ~= "" then
        local pending_chars = utf8_length(st.pending)
        local pending_bytes = last_utf8_char_bytes(st.pending)
        if pending_bytes == 0 then pending_bytes = 1 end
        ctx:pop_input(pending_bytes)
        if pending_chars == 1 and #st.components > 0 then
          retag_last_segment(ctx, env)
        end
        return 1
      elseif #st.components > 0 then
        if shorten_last_component_char(st, env.config.operator) then
          save_hybrid_state(ctx, st.components, st.codes)
          if not ctx.composition:empty() then ctx.composition:pop_back() end
          local input = build_hybrid_input(env.config, st.codes)
          ctx.input = input
          ctx.caret_pos = #input
          retag_last_segment(ctx, env)
        else
          local code_len = #st.codes[#st.codes]
          st.components[#st.components] = nil
          st.codes[#st.codes] = nil
          save_hybrid_state(ctx, st.components, st.codes)
          if not ctx.composition:empty() then ctx.composition:pop_back() end
          ctx:pop_input(code_len + 1)
          retag_last_segment(ctx, env)
        end
        return 1
      end
      leave_o_mode(ctx)
      ctx:clear()
      return 1
    end

    if code == 0x20 or repr == "space" then
      if not shift and ctx:has_menu() and ctx:get_selected_candidate() then
        ctx:confirm_current_selection()
        return 1
      end
      return 2
    end

    -- <replace_digit_modifier>+1~9（默认 Ctrl+1~9）：把当前页第 N 个候选直接拉入编码区，替换原内容。
    if matches_replace_digit_mod(ctrl, alt, shift, env.config.replace_digit_modifier)
       and code >= 0x31 and code <= 0x39 then
      if ctx:has_menu() and not ctx.composition:empty() then
        local seg = ctx.composition:back()
        local schema = env.engine and env.engine.schema
        local page_size = schema and schema.page_size or 5
        if not page_size or page_size <= 0 then page_size = 5 end
        local page_start = math.floor(seg.selected_index / page_size) * page_size
        local digit = code - 0x30
        local target = page_start + digit - 1
        try_replace_composition(ctx, env, target)
        return 1
      end
      return 2
    end

    -- Tab（默认 replace_key）：把当前高亮候选拉入编码区，替换原内容。
    if matches_key(key_event, env.replace_key) then
      if ctx:has_menu() and not ctx.composition:empty() then
        local target = ctx.composition:back().selected_index
        if try_replace_composition(ctx, env, target) then return 1 end
      end
    end

    local is_letter = not ctrl and not alt and #repr == 1
                      and repr:match("^[A-Za-z]$") ~= nil
    local is_component_input = not ctrl and not alt and repr ~= ""
                               and has_han_char(repr)
                               and is_component_expression(
                                     repr, env.config.operator)
    local is_variant = not ctrl and not alt
                       and (code == 0x2F or repr == "/" or repr == "slash")
    local is_equal = not ctrl and not alt
                     and matches_variant_op_key(key_event, env.config.operator)
    local operator_key = (not ctrl and not alt)
                         and matches_operator_key(key_event, env.config.operator)
                         or nil
    local is_operator = operator_key ~= nil
    local is_lparen = not ctrl and not alt
                      and (code == 0x28 or repr == "(" or repr == "parenleft")
    local is_rparen = not ctrl and not alt
                      and (code == 0x29 or repr == ")" or repr == "parenright")

    -- 括号分组已移除：吞掉括号键避免透传给标点处理器（配置为操作符时除外）。
    if not is_operator and (is_lparen or is_rparen) then return 1 end

    if is_variant then
      ctx:set_property(VARIANTS_RESULT_PROPERTY, "")
      if not ctx:has_menu() or ctx.composition:empty() then return 2 end
      local seg = ctx.composition:back()
      local cand = prepare_selected_candidate(seg)
      if not cand or cand.text == "" then return 2 end
      local genuine = cand:get_genuine()
      local otype = cand.type
      local gtype = genuine and genuine.type or otype
      local is_result = is_result_type(otype, gtype)
      local is_single_component = utf8_length(cand.text) == 1
                                  and has_han_char(cand.text)
      if not is_result and not is_single_component then
        ctx:set_property(VARIANTS_PROPERTY, "")
        return 2
      end
      local base = is_result and genuine and genuine.text or cand.text
      if is_result then
        local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
        if st.pending == "" and #st.components == 1
           and utf8_length(st.components[1]) == 1
           and st.components[1] ~= base and not has_variants(base) then
          local component = st.components[1]
          ctx:set_property(VARIANTS_PROPERTY, component)
          save_hybrid_state(ctx, {}, {})
          reset_context(ctx, env)
          ctx.input = env.config.hybrid.prefix .. component
                      .. env.config.variant_trigger
          return 1
        end
      end
      ctx:set_property(VARIANTS_PROPERTY, base)
      ctx:push_input(env.config.variant_trigger)
      return 1
    end

    if matches_key(key_event, env.variant_key) and try_replace_variant(ctx, env) then
      return 1
    end

    if is_letter or is_component_input or is_operator or is_equal then
      local st_check = read_hybrid_state(ctx, env.config.hybrid.prefix)
      if st_check.pending == ""
         and (is_single_char_decomp_state(st_check.components)
              or is_single_char_variant_state(st_check.components)) then
        return 1
      end
      local variant_result = ctx:get_property(VARIANTS_RESULT_PROPERTY)
      if variant_result ~= "" then
        local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
        local already_component = #st.components > 0
                                  and st.components[#st.components] == variant_result
        ctx:set_property(VARIANTS_RESULT_PROPERTY, "")
        ctx:set_property(VARIANTS_PROPERTY, "")
        if not already_component then
          local display = st.pending ~= "" and st.pending or variant_result
          save_hybrid_state(ctx, { variant_result }, { display })
          reset_context(ctx, env)
          ctx.input = env.config.hybrid.prefix .. display .. "'"
        end
      end

      if is_equal or is_operator then
        local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
        local display = is_operator
                        and operator_display(operator_key, env.config.operator)
                        or "="
        if st.pending == "" then
          if is_equal and is_single_char_decomp_trigger(st.components) then
            rpn_append(ctx, env, st, "=")
          elseif is_operator and #st.components > 0
                 and rpn_can_apply(st.components, operator_key) then
            rpn_append(ctx, env, st, operator_key)
          end
        elseif has_han_char(st.pending) then
          -- 直接汉字表达式尚未确认时，运算符属于该 pending 表达式。
          if ctx.caret_pos ~= #ctx.input then ctx.caret_pos = #ctx.input end
          if not ctx.composition:empty()
             and ctx.composition:back():has_tag(env.config.tag) then
            ctx:clear_non_confirmed_composition()
          end
          ctx:push_input(display)
        end
        return 1
      end

      if is_component_input then
        if ctx.caret_pos ~= #ctx.input then ctx.caret_pos = #ctx.input end
        if not ctx.composition:empty()
           and ctx.composition:back():has_tag(env.config.tag) then
          ctx:clear_non_confirmed_composition()
        end
        ctx:set_property(VARIANTS_PROPERTY, "")
        ctx:push_input(repr)
        return 1
      end

      -- 保留原始大小写（如万象辅助码等大写按键需求），交给后续 segmentor/translator 处理。
      if ctx.caret_pos ~= #ctx.input then ctx.caret_pos = #ctx.input end
      if not ctx.composition:empty()
         and ctx.composition:back():has_tag(env.config.tag) then
        ctx:clear_non_confirmed_composition()
      end
      ctx:set_property(VARIANTS_PROPERTY, "")
      ctx:push_input(repr:sub(1, 1))
      return 1
    end

    return 2
  end

  -- -------------------------------------------------------------------------
  -- Segmentor：I 模式整段打标 / O 模式部件编码分段
  -- -------------------------------------------------------------------------

  local function segmentor_init(env)
    env.config = load_config(env)
  end

  local function segmentor_func(segmentation, env)
    if not segmentation then return false end
    local ctx = env.engine.context
    local input = segmentation.input
    local start = segmentation:get_current_start_position()

    if start == 0 and (not ctx or not ctx:get_option("ascii_mode"))
       and starts_with(input, env.config.search.prefix) then
      local seg = Segment(0, #input)
      seg.tags = Set({ env.config.tag })
      seg.prompt = env.config.search.tips
      if not segmentation:add_segment(seg) then return true end
      if not segmentation:empty() then
        segmentation:back().prompt = env.config.search.tips
      end
      return false
    end

    if not is_reverse_active(ctx, env.config.hybrid.prefix) then return true end
    if start >= #input then return false end

    local prefix_end = (start == 0) and #env.config.hybrid.prefix or start + 1
    local is_prefix = (start == 0)
                      or (start < #input and input:sub(start + 1, start + 1) == "'")

    local seg
    if is_prefix and prefix_end < #input then
      seg = Segment(start, prefix_end)
      if start ~= 0 then seg.tags = Set({ "phony" }) end
      seg.status = "kConfirmed"
    elseif is_prefix then
      seg = Segment(start, #input)
      if start == 0 then
        seg.tags = Set({ env.config.tag })
      else
        seg.tags = Set({ env.config.tag, RESULT_SEGMENT_TAG })
      end
    else
      local next_quote = input:find("'", start + 2, true)
      local first_char = start < #input and input:sub(start + 1, start + 1) or ""
      local op_token, op_len =
          match_operator_at(input, start, env.config.operator)
      if not op_token and first_char == "=" then
        op_token = "="
        op_len = 1
      end
      if not op_token and env.config.operator.variant ~= ""
         and input:sub(start + 1, start + #env.config.operator.variant) == env.config.operator.variant then
        op_token = "="
        op_len = #env.config.operator.variant
      end
      if op_token then
        local op_end = start + op_len
        local has_code_after = (op_end < #input)
                               and (next_quote == nil or next_quote > op_end + 1)
        if has_code_after then
          seg = Segment(start, op_end)
          seg.status = "kConfirmed"
          seg.tags = Set({ "confirmed_component" })
        elseif op_end == #input then
          seg = Segment(start, #input)
          seg.tags = Set({ env.config.tag, RESULT_SEGMENT_TAG })
        else
          seg = Segment(start, op_end)
          seg.status = "kConfirmed"
          seg.tags = Set({ "confirmed_component" })
        end
      elseif next_quote then
        seg = Segment(start, next_quote - 1)
        seg.status = "kConfirmed"
        seg.tags = Set({ "confirmed_component" })
      else
        seg = Segment(start, #input)
        local seg_text = input:sub(start + 1)
        local vtrig = env.config.variant_trigger
        local is_variant_lookup = vtrig ~= "" and ends_with(seg_text, vtrig)
                                  and ctx:get_property(VARIANTS_PROPERTY) ~= ""
        if is_variant_lookup then
          seg.tags = Set({ "hanzi_component" })
        else
          seg.tags = Set({ "abc", "hanzi_component" })
        end
      end
    end
    seg.prompt = env.config.hybrid.tips
    segmentation:add_segment(seg)
    return false
  end

  -- -------------------------------------------------------------------------
  -- Translator：I/O 检字与异体字候选生成
  -- -------------------------------------------------------------------------

  local function emit_candidates_from_ids(store, ids, start_pos, end_pos, preedit,
                                          config, ctx)
    local show_pinyin, show_ids, show_unicode, show_block = show_options(config, ctx)
    for _, id in ipairs(ids) do
      if id < store.num_chars then
        local ch = cp_to_utf8(store:cp_of_id(id))
        local comment = build_comment(store, id, show_pinyin, show_ids,
                                      show_unicode, show_block, config.ids_format)
        local cand = Candidate("ids_reverse", start_pos, end_pos, ch, comment)
        cand.preedit = preedit
        cand.quality = 100.0
        yield(cand)
      end
    end
  end

  local function query_search(input, segment, env)
    local start_pos, end_pos = segment.start, segment._end
    local query_raw = input
    local prefix = env.config.search.prefix
    if prefix ~= "" then
      if not starts_with(input, prefix) then return end
      query_raw = input:sub(#prefix + 1)
    end
    if query_raw == "" then
      local cand = Candidate("ids_reverse", start_pos, end_pos, "",
                             env.config.search.tips)
      cand.preedit = input .. " " .. env.config.search.tips
      cand.quality = 100.0
      yield(cand)
      return
    end
    local store = ensure_store(env.config)
    if not store then return end
    local codec = get_codec(store, env.config)
    local disabled = env.config.disabled_blocks_enabled
                     and env.config.disabled_blocks or nil
    local results = search_components(store, query_raw, env.config.max_results,
                                      codec, disabled)
    if #results == 0 then return end
    emit_candidates_from_ids(store, results, start_pos, end_pos,
                             prefix == "" and "" or input,
                             env.config, env.engine.context)
  end

  --- 构建某单字的所有异体字候选列表（导出供单元测试直调）。
  function M.build_variant_candidates(store, base_id, base, preedit, segment,
                                      config, ctx)
    local variants = base_id ~= INVALID_ID and store:variants(base_id) or {}
    if #variants == 0 then
      local cand = Candidate("ids_reverse", segment.start, segment._end, base,
                             "〔无异体字〕")
      cand.preedit = preedit
      cand.quality = 100.0
      yield(cand)
      return
    end
    -- 按 ids_data.bin 中预排好的“权威源共识度 + 关系纯度”顺序输出。
    emit_candidates_from_ids(store, variants, segment.start, segment._end,
                             preedit, config, ctx)
  end

  local function query_hybrid(segment, env)
    local ctx = env.engine.context
    if not ctx or not is_reverse_active(ctx, env.config.hybrid.prefix) then return end
    local has_hybrid = segment:has_tag(env.config.tag)
    local has_component = segment:has_tag("hanzi_component")
    if not has_hybrid and not has_component then return end

    local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
    local pending = st.pending
    local variant_pending = ends_with(pending, env.config.variant_trigger)
    local variant_result = ctx:get_property(VARIANTS_RESULT_PROPERTY)
    if pending == "" and #st.components == 0 and not variant_pending
       and variant_result == "" then
      return
    end

    local store = ensure_store(env.config)
    if not store then return end
    local variant_result_stage = false
    if not variant_pending and variant_result ~= "" then
      if ends_with(pending, variant_result) then
        variant_result_stage = true
      elseif pending == "" and #st.components > 0 then
        local last = st.components[#st.components]
        local base = (last:sub(1, 1) == "-" or last:sub(1, 1) == "+"
                      or last:sub(1, 1) == "!") and last:sub(2) or last
        variant_result_stage = base == variant_result
      end
    end

    if variant_result_stage then
      local cp = decode_next(variant_result, 0)
      local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
      local comment = ""
      if id ~= INVALID_ID then
        local show_pinyin, show_ids, show_unicode, show_block =
            show_options(env.config, ctx)
        comment = build_comment(store, id, show_pinyin, show_ids, show_unicode,
                                show_block, env.config.ids_format)
      end
      local cand = Candidate("ids_reverse", segment.start, segment._end,
                             variant_result, comment)
      cand.preedit = "\226\128\139"
      cand.quality = 100.0
      yield(cand)
      return
    end

    if variant_pending then
      local base = ctx:get_property(VARIANTS_PROPERTY)
      if base ~= "" then
        local cp = decode_next(base, 0)
        local base_id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
        local query = pending:sub(1, #pending - #env.config.variant_trigger)
        local preedit = query ~= "" and (base .. env.config.variant_trigger)
                        or env.config.variant_trigger
        M.build_variant_candidates(store, base_id, base, preedit, segment,
                                   env.config, ctx)
      end
      return
    end

    if pending == "" and #st.components > 0 then
      if is_single_char_variant_state(st.components) then
        local base = st.components[1]
        local cp = decode_next(base, 0)
        local base_id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
        M.build_variant_candidates(store, base_id, base, "\226\128\139",
                                   segment, env.config, ctx)
        return
      end
      local results = search_hybrid(store, st.components,
                                    env.config.max_results,
                                    env.config.disabled_blocks_enabled
                                      and env.config.disabled_blocks or nil)
      local preedit = "\226\128\139"
      if ctx and segment._end > segment.start and segment._end <= #ctx.input then
        local seg_text = ctx.input:sub(segment.start + 1, segment._end)
        if seg_text ~= "" and seg_text ~= "'" then preedit = seg_text end
      elseif pending ~= "" then
        preedit = pending
      end
      emit_candidates_from_ids(store, results, segment.start, segment._end,
                               preedit, env.config, ctx)
    elseif pending ~= "" and has_han_char(pending) then
      -- O 模式直接汉字检索：不依赖拼音编码或拼写代数。
      if not is_component_expression(pending, env.config.operator) then return end
      local tokens = split_component_expression(pending, env.config.operator)
      if #tokens == 0 then return end
      local components = {}
      for _, c in ipairs(st.components) do components[#components + 1] = c end
      for _, t in ipairs(tokens) do components[#components + 1] = t end
      local results = search_hybrid(store, components, env.config.max_results,
                                    env.config.disabled_blocks_enabled
                                      and env.config.disabled_blocks or nil)
      emit_candidates_from_ids(store, results, segment.start, segment._end,
                               "\t", env.config, ctx)
    end
  end

  local function translator_init(env)
    env.config = load_config(env)
  end

  local function translator_func(input, segment, env)
    if segment:has_tag(env.config.tag)
       and starts_with(input, env.config.search.prefix) then
      query_search(input, segment, env)
    else
      query_hybrid(segment, env)
    end
  end

  -- -------------------------------------------------------------------------
  -- Filter：去重外部词典部件候选并过滤非法结果
  -- -------------------------------------------------------------------------

  local function filter_init(env)
    env.config = load_config(env)
  end

  local function filter_func(input, env)
    local ctx = env.engine.context
    if not ctx or ctx:get_option("ascii_mode") then
      for cand in input:iter() do yield(cand) end
      return
    end

    if ctx.input == env.config.search.prefix then return end

    if not is_reverse_active(ctx, env.config.hybrid.prefix) then
      for cand in input:iter() do yield(cand) end
      return
    end

    if ctx.composition:empty() then return end
    local seg = ctx.composition:back()
    local is_comp_seg = seg:has_tag("hanzi_component")
    if not is_comp_seg and not seg:has_tag(RESULT_SEGMENT_TAG) then
      return
    end

    local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
    if is_comp_seg and is_component_code_pending(st.pending, env.config) then
      local seen, scanned = {}, 0
      for cand in input:iter() do
        scanned = scanned + 1
        if scanned > 2000 then break end
        local cand_text = cand.text
        if cand_text ~= "" and has_han_char(cand_text) and not seen[cand_text] then
          seen[cand_text] = true
          yield(cand)
        end
      end
      return
    end

    local seg_start, seg_end = seg.start, seg._end
    local seen, scanned = {}, 0
    for cand in input:iter() do
      scanned = scanned + 1
      if scanned > 2000 then break end
      local genuine = cand:get_genuine()
      local ctype = genuine and genuine.type or cand.type
      if is_result_type(ctype, cand.type) or ctype == "hanzi_component" then
        yield(cand)
      elseif ctx.composition:empty() then
        yield(cand)
      elseif is_comp_seg and cand._start >= seg_start and cand._end <= seg_end
         and is_component_expression(cand.text, env.config.operator)
         and not seen[cand.text] then
        seen[cand.text] = true
        yield(ShadowCandidate(cand, "hanzi_component"))
      end
    end
  end

  local function filter_applies_to_segment(_seg, env)
    local ctx = env.engine.context
    if not ctx or ctx:get_option("ascii_mode") then return false end
    local inp = ctx.input or ""
    return inp == env.config.search.prefix
        or is_reverse_active(ctx, env.config.hybrid.prefix)
  end

  M.processor = { init = processor_init, func = processor_func, fini = processor_fini }
  M.segmentor = { init = segmentor_init, func = segmentor_func }
  M.translator = { init = translator_init, func = translator_func }
  M.filter = {
    init = filter_init,
    func = filter_func,
    applies_to_segment = filter_applies_to_segment,
  }

  return M
end

return create_components_module
