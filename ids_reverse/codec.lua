-- ids_reverse/codec.lua — Rime 拼写代数编解码器 (`Codec`) 与拼音音节 DP 切分。
--
-- `ids_reverse/algebra` 中的规则方向是「标准拼音 -> 输入码」。
-- 本模块在首次加载词表时一次性将全部合法拼音音节经规则投影为「输入码 -> 标准拼音[]」映射表，
-- 并在检索阶段提供：
--   - 精确查找 (`decode_exact`) / 前缀展开 (`decode_prefix`)
--   - 音节合法性校验与动态规划切分 (`segment`) + 有界切分缓存 (`segment_alpha_string`)

local function create_codec_module(text, regex)
  local M = {}

  local ascii_lower = text.ascii_lower
  local has_separator = text.has_separator
  local split_separator = text.split_separator

  local SPELL_NORMAL = regex.SPELL_NORMAL
  local SPELL_FUZZY = regex.SPELL_FUZZY
  local SPELL_ABBREV = regex.SPELL_ABBREV
  local SPELL_COMPLETION = regex.SPELL_COMPLETION
  local SPELL_AMBIGUOUS = regex.SPELL_AMBIGUOUS

  local ZERO_DELTA = { type = SPELL_NORMAL, cred = 0 }

  -- ---------------------------------------------------------------------------
  -- 投影计算与优先级排序
  -- ---------------------------------------------------------------------------

  local function merge_spelling_values(dest, key, delta, values)
    local list = dest[key]
    if not list then list = {}; dest[key] = list end
    for _, v in ipairs(values) do
      local y = { str = v.str, type = v.type, cred = v.cred }
      if delta.type > y.type then y.type = delta.type end
      y.cred = y.cred + delta.cred
      local found
      for _, e in ipairs(list) do
        if e.str == y.str then found = e; break end
      end
      if not found then
        list[#list + 1] = y
      else
        if y.type < found.type then found.type = y.type end
        if y.cred > found.cred then found.cred = y.cred end
      end
    end
  end

  local function apply_projection(script, rules)
    for _, rule in ipairs(rules) do
      local temp = {}
      local shared = {}
      local rule_delta = { type = rule.type or SPELL_NORMAL, cred = rule.cred or 0 }
      local zero_delta = (rule_delta.type == SPELL_NORMAL and rule_delta.cred == 0)

      -- 未修改键值时直接写时复制共享切片，减少内存分配。
      local function assign_fast(k, values)
        if not temp[k] then
          temp[k] = values
          shared[k] = true
          return true
        end
        return false
      end

      local function ensure_unshared(k)
        if shared[k] then
          local copy = {}
          for idx, v in ipairs(temp[k]) do
            copy[idx] = { str = v.str, type = v.type, cred = v.cred }
          end
          temp[k] = copy
          shared[k] = nil
        end
      end

      for key, values in pairs(script) do
        local newkey = regex.apply_rule_to_key(rule, key)
        if newkey ~= nil then
          if not rule.deletion then
            if not assign_fast(key, values) then
              ensure_unshared(key)
              merge_spelling_values(temp, key, ZERO_DELTA, values)
            end
          end
          if rule.addition and newkey ~= "" then
            if not (zero_delta and assign_fast(newkey, values)) then
              ensure_unshared(newkey)
              merge_spelling_values(temp, newkey, rule_delta, values)
            end
          end
        else
          if not assign_fast(key, values) then
            ensure_unshared(key)
            merge_spelling_values(temp, key, ZERO_DELTA, values)
          end
        end
      end
      script = temp
    end
    return script
  end

  local function spelling_better(a, b)
    if a.type ~= b.type then return a.type < b.type end
    if a.cred ~= b.cred then return a.cred > b.cred end
    return a.str < b.str
  end

  local function type_penalty(typ)
    if typ == SPELL_FUZZY then return 6.0 end
    if typ == SPELL_ABBREV then return 12.0 end
    if typ == SPELL_COMPLETION then return 18.0 end
    if typ == SPELL_AMBIGUOUS then return 24.0 end
    return 0.0
  end

  local function preferred_token(code, list)
    local normal, normal_count = nil, 0
    for _, e in ipairs(list) do
      if e.type == SPELL_NORMAL then
        normal_count = normal_count + 1
        normal = e
      end
    end
    if normal_count == 1 then return normal.str end
    if #list == 1 then return list[1].str end
    return code
  end

  -- ---------------------------------------------------------------------------
  -- Codec 类：查询、前缀检查与音节 DP 切分
  -- ---------------------------------------------------------------------------

  local Codec = {}
  Codec.__index = Codec

  --- 精确查找输入码对应的所有候选标准拼音。
  function Codec:decode_exact(code)
    local list = self.entries[ascii_lower(code)]
    if not list then return {} end
    local out = {}
    for i, e in ipairs(list) do out[i] = e.str end
    return out
  end

  --- 展开所有以 prefix 开头的编码并去重输出对应标准拼音（最多扫描 2048 个键）。
  function Codec:decode_prefix(prefix)
    prefix = ascii_lower(prefix)
    if prefix == "" then return {} end
    local lo, hi = 1, #self.codes
    while lo <= hi do
      local mid = (lo + hi) // 2
      if self.codes[mid] < prefix then lo = mid + 1 else hi = mid - 1 end
    end
    local out, seen = {}, {}
    local matched = 0
    for i = lo, #self.codes do
      local code = self.codes[i]
      if code:sub(1, #prefix) ~= prefix then break end
      for _, e in ipairs(self.entries[code]) do
        if not seen[e.str] then
          seen[e.str] = true
          out[#out + 1] = e.str
        end
      end
      matched = matched + 1
      if matched >= 2048 then break end
    end
    return out
  end

  --- 若输入码唯一映射到某标准拼音则返回首个译码，否则原样返回。
  function Codec:normalize_term(term)
    local decoded = self:decode_exact(term)
    if #decoded > 0 then return decoded[1] end
    return term
  end

  --- 判断编码表中是否存在以 prefix 开头的音节编码（用于允许输入中缀补全）。
  function Codec:has_code_prefix(prefix)
    if prefix == "" then return false end
    local lo, hi = 1, #self.codes
    while lo <= hi do
      local mid = (lo + hi) // 2
      if self.codes[mid] < prefix then lo = mid + 1 else hi = mid - 1 end
    end
    local code = self.codes[lo]
    return code ~= nil and #code >= #prefix and code:sub(1, #prefix) == prefix
  end

  --- 对连续小写字母串做带后缀前缀兼容的最小代价音节切分。
  function Codec:segment_chunk(chunk)
    local n = #chunk
    if n == 0 then return {} end

    -- 整段输入必须是「完整音节序列」或末尾紧跟合法音节前缀，否则按代数拒绝。
    local prefix_ok = {}
    prefix_ok[n + 1] = true
    for i = n, 1, -1 do
      local ok = false
      local max_len = math.min(self.max_len, n - i + 1)
      for len = 1, max_len do
        local code = chunk:sub(i, i + len - 1)
        if self.entries[code] and prefix_ok[i + len] then
          ok = true
          break
        end
      end
      if not ok and self:has_code_prefix(chunk:sub(i)) then ok = true end
      prefix_ok[i] = ok
    end
    if not prefix_ok[1] then return {} end

    local memo = {}
    memo[n + 1] = { cost = 0, next = n + 1, token = "" }
    for i = n, 1, -1 do
      local best
      if memo[i + 1] then
        best = { cost = 1000 + memo[i + 1].cost, next = i + 1,
                 token = chunk:sub(i, i) }
      end
      local max_len = math.min(self.max_len, n - i + 1)
      for len = max_len, 1, -1 do
        local code = chunk:sub(i, i + len - 1)
        local list = self.entries[code]
        if list and memo[i + len] then
          local e = list[1]
          local cost = (10 - len) + type_penalty(e.type) - e.cred
                       + memo[i + len].cost
          if not best or cost < best.cost then
            best = { cost = cost, next = i + len,
                     token = preferred_token(code, list) }
          end
        end
      end
      if memo[n + 1] and self:has_code_prefix(chunk:sub(i)) then
        local cost = 50 + memo[n + 1].cost
        if not best or cost < best.cost then
          best = { cost = cost, next = n + 1, token = chunk:sub(i) }
        end
      end
      memo[i] = best
    end
    local tokens = {}
    local pos = 1
    while pos <= n and memo[pos] and memo[pos].next > pos do
      if memo[pos].token ~= "" then tokens[#tokens + 1] = memo[pos].token end
      pos = memo[pos].next
    end
    if pos <= n then return { chunk } end
    return tokens
  end

  --- 按分隔符拆分并切分整段用户输入串。
  function Codec:segment(input)
    if input == "" then return {} end
    if has_separator(input) then
      local out = {}
      for _, part in ipairs(split_separator(input)) do
        local sub = self:segment(part)
        for _, t in ipairs(sub) do out[#out + 1] = t end
      end
      return out
    end
    return self:segment_chunk(ascii_lower(input))
  end

  -- ---------------------------------------------------------------------------
  -- 编解码器构建、Codec 缓存与音节切分结果缓存
  -- ---------------------------------------------------------------------------

  --- 根据 Store 合法拼音集合与 algebra 规则列表构建 Codec。
  function M.build_codec(store, rule_formulas)
    local rules = {}
    local algebra_valid = true
    for _, formula in ipairs(rule_formulas or {}) do
      local rule = regex.compile_rule(formula)
      if rule then
        rules[#rules + 1] = rule
      else
        text.log_error("ids_reverse: invalid spelling algebra rule: " .. formula)
        algebra_valid = false
        break
      end
    end
    -- 与 C++ rime::Projection::Load 一致：任一规则非法则整组回退为空规则。
    if not algebra_valid then
      rules = {}
    end

    local syllables = {}
    for py in pairs(store.valid_pinyins) do syllables[#syllables + 1] = py end
    table.sort(syllables)

    local script = {}
    for _, py in ipairs(syllables) do
      script[py] = { { str = py, type = SPELL_NORMAL, cred = 0 } }
    end
    script = apply_projection(script, rules)

    local entries, codes = {}, {}
    local max_len = 0
    for code, values in pairs(script) do
      if code ~= "" then
        local best = {}
        for _, v in ipairs(values) do
          local cur = best[v.str]
          if not cur or spelling_better(v, cur) then best[v.str] = v end
        end
        local list = {}
        for _, v in pairs(best) do list[#list + 1] = v end
        table.sort(list, spelling_better)
        entries[code] = list
        codes[#codes + 1] = code
        if #code > max_len then max_len = #code end
      end
    end
    table.sort(codes)

    return setmetatable({
      entries = entries,
      codes = codes,
      max_len = max_len,
      id = table.concat(rule_formulas or {}, "\30"),
    }, Codec)
  end

  local codec_cache = {}
  local seg_prev = {}
  local seg_cur = {}
  local seg_n = 0

  --- 获取或构建并缓存当前 schema 配置对应的 Codec 实例。
  function M.get_codec(store, config)
    local rules = config and config.algebra or {}
    local key = table.concat(rules, "\30") .. "\31"
                .. tostring(store and store.num_chars or 0) .. "\31"
                .. tostring(store)
    local codec = codec_cache[key]
    if not codec then
      codec = M.build_codec(store, rules)
      codec.id = key
      codec_cache[key] = codec
    end
    return codec
  end

  --- 带容量上限缓冲的连续字母音节切分入口。
  function M.segment_alpha_string(_store, chunk, codec)
    if chunk == "" then return {} end
    local key = codec.id .. ":" .. chunk
    local hit = seg_cur[key]
    if hit then return hit end
    hit = seg_prev[key]
    if hit then
      if seg_n >= 2048 then
        seg_prev = seg_cur
        seg_cur = {}
        seg_n = 0
      end
      seg_n = seg_n + 1
      seg_cur[key] = hit
      return hit
    end
    local result = codec:segment(chunk)
    if seg_n >= 2048 then
      seg_prev = seg_cur
      seg_cur = {}
      seg_n = 0
    end
    seg_n = seg_n + 1
    seg_cur[key] = result
    return result
  end

  --- 清空音节切分结果缓存。
  function M.clear_cache()
    seg_prev = {}
    seg_cur = {}
    seg_n = 0
  end

  return M
end

return create_codec_module
