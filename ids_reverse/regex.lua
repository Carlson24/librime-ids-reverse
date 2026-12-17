-- ids_reverse/regex.lua — Boost.Regex 轻量子集与 Rime 拼写代数规则编译器。
--
-- 为避免每次切分拼音时依赖外部正则库或触发慢速回溯：
--   1. 提供完整的 Boost.Regex 常用语法 AST 编译与匹配（支持 `^ $ . [...] [^...] (?:...) | * + ? {n,m}`、`\d\D\w\W\s\S` 及 `$1..$9/$&`）。
--   2. 对常见的双拼/全拼规则（前后缀、单字符+后缀、字符类、叠音等）编译为零分配字符串快路径 (`fast_kind`)。

local M = {}

-- 拼写代数规则权重等级常量，与 librime Prism 构建顺序对齐。
M.SPELL_NORMAL = 0
M.SPELL_FUZZY = 1
M.SPELL_ABBREV = 2
M.SPELL_COMPLETION = 3
M.SPELL_AMBIGUOUS = 4

M.SPELL_PENALTY = -0.6931471805599453             -- math.log(0.5)
M.SPELL_CORRECTION_PENALTY = -4.605170185988091   -- math.log(0.01)

local function utf8_codepoints(s)
  local out = {}
  for _, cp in utf8.codes(s) do out[#out + 1] = cp end
  return out
end

-- ---------------------------------------------------------------------------
-- 极简 Boost.Regex 子集（语法解析与 CPS 匹配器）
-- ---------------------------------------------------------------------------

local function complement_byte_ranges(ranges)
  local sorted = {}
  for _, r in ipairs(ranges) do sorted[#sorted + 1] = { r[1], r[2] } end
  table.sort(sorted, function(a, b) return a[1] < b[1] end)
  local out = {}
  local next_byte = 0
  for _, r in ipairs(sorted) do
    if r[1] > next_byte then out[#out + 1] = { next_byte, r[1] - 1 } end
    if r[2] + 1 > next_byte then next_byte = r[2] + 1 end
  end
  if next_byte <= 255 then out[#out + 1] = { next_byte, 255 } end
  return out
end

--- 解析 Boost.Regex 字符类转义（\d/\D/\w/\W/\s/\S），返回字节范围列表。
local function escape_byte_ranges(e)
  if not e or #e ~= 1 then return nil end
  local ranges
  if e == "d" or e == "D" then
    ranges = { { 48, 57 } }
  elseif e == "w" or e == "W" then
    ranges = { { 48, 57 }, { 65, 90 }, { 95, 95 }, { 97, 122 } }
  elseif e == "s" or e == "S" then
    ranges = { { 9, 13 }, { 32, 32 } }
  else
    return nil
  end
  if e == "D" or e == "W" or e == "S" then
    return complement_byte_ranges(ranges)
  end
  return ranges
end

--- 将正则模式串编译为轻量 AST。
function M.compile_pattern(pat)
  local pos = 1
  local group_count = 0

  local function at() return pat:sub(pos, pos) end
  local function advance() pos = pos + 1 end

  local parse_alt

  local function parse_class()
    local neg = false
    if at() == "^" then neg = true; advance() end
    local items = {}
    local first = true
    while pos <= #pat do
      local c = at()
      if c == "]" and not first then advance(); break end
      first = false
      if c == "\\" then
        advance()
        local e = at(); advance()
        local ranges = escape_byte_ranges(e)
        if ranges then
          for _, r in ipairs(ranges) do items[#items + 1] = r end
        else
          items[#items + 1] = { e:byte(), e:byte() }
        end
      else
        advance()
        if at() == "-" and pos + 1 <= #pat and pat:sub(pos + 1, pos + 1) ~= "]" then
          advance()
          local hi = at(); advance()
          if hi == "\\" then hi = at(); advance() end
          items[#items + 1] = { c:byte(), hi:byte() }
        else
          items[#items + 1] = { c:byte(), c:byte() }
        end
      end
    end
    return { t = "class", neg = neg, items = items }
  end

  local function parse_atom()
    local c = at()
    if c == "(" then
      advance()
      local cap = true
      if at() == "?" then
        advance()
        if at() == ":" then advance(); cap = false end
      end
      local idx = nil
      if cap then
        group_count = group_count + 1
        idx = group_count
      end
      local node = parse_alt()
      if at() == ")" then advance() end
      return { t = "group", idx = idx, node = node }
    elseif c == "[" then
      advance()
      return parse_class()
    elseif c == "." then
      advance()
      return { t = "any" }
    elseif c == "^" then
      advance()
      return { t = "bol" }
    elseif c == "$" then
      advance()
      return { t = "eol" }
    elseif c == "\\" then
      advance()
      local e = at(); advance()
      if not e or e == "" then
        return { t = "char", c = 92 }
      end
      local ranges = escape_byte_ranges(e)
      if ranges then
        return { t = "class", neg = false, items = ranges }
      end
      return { t = "char", c = e:byte() }
    else
      advance()
      return { t = "char", c = c:byte() }
    end
  end

  local function parse_repeat()
    local node = parse_atom()
    local c = at()
    local min, max
    if c == "*" then
      min, max = 0, math.huge; advance()
    elseif c == "+" then
      min, max = 1, math.huge; advance()
    elseif c == "?" then
      min, max = 0, 1; advance()
    elseif c == "{" then
      local close = pat:find("}", pos, true)
      if close then
        local spec = pat:sub(pos + 1, close - 1)
        local a, b = spec:match("^(%d+),(%d+)$")
        if a then
          min, max = tonumber(a), tonumber(b)
        else
          local n = spec:match("^(%d+)$")
          if n then min, max = tonumber(n), tonumber(n) end
        end
        if min then pos = close + 1 end
      end
    end
    if not min then return node end
    return { t = "rep", node = node, min = min, max = max }
  end

  local function parse_seq()
    local list = {}
    while pos <= #pat do
      local c = at()
      if c == "|" or c == ")" then break end
      list[#list + 1] = parse_repeat()
    end
    return { t = "seq", list = list }
  end

  parse_alt = function()
    local list = { parse_seq() }
    while at() == "|" do
      advance()
      list[#list + 1] = parse_seq()
    end
    if #list == 1 then return list[1] end
    return { t = "alt", list = list }
  end

  return parse_alt()
end

local function match_node(node, s, pos, caps, k)
  local t = node.t
  if t == "char" then
    if pos <= #s and s:byte(pos) == node.c then return k(pos + 1, caps) end
    return nil
  elseif t == "any" then
    if pos <= #s then return k(pos + 1, caps) end
    return nil
  elseif t == "class" then
    if pos > #s then return nil end
    local b = s:byte(pos)
    local hit = false
    for _, r in ipairs(node.items) do
      if b >= r[1] and b <= r[2] then hit = true; break end
    end
    if node.neg then hit = not hit end
    if hit then return k(pos + 1, caps) end
    return nil
  elseif t == "bol" then
    if pos == 1 then return k(pos, caps) end
    return nil
  elseif t == "eol" then
    if pos == #s + 1 then return k(pos, caps) end
    return nil
  elseif t == "seq" then
    local list = node.list
    local function step(i, p, c)
      if i > #list then return k(p, c) end
      return match_node(list[i], s, p, c, function(np, nc)
        return step(i + 1, np, nc)
      end)
    end
    return step(1, pos, caps)
  elseif t == "alt" then
    for _, sub in ipairs(node.list) do
      local r1, r2 = match_node(sub, s, pos, caps, k)
      if r1 then return r1, r2 end
    end
    return nil
  elseif t == "group" then
    return match_node(node.node, s, pos, caps, function(np, nc)
      if node.idx then
        local nc2 = {}
        for kk, vv in pairs(nc) do nc2[kk] = vv end
        nc2[node.idx] = { pos, np }
        nc = nc2
      end
      return k(np, nc)
    end)
  elseif t == "rep" then
    local function rep(count, p, c)
      if count < node.max then
        local r1, r2 = match_node(node.node, s, p, c, function(np, nc)
          if np == p then return nil end
          return rep(count + 1, np, nc)
        end)
        if r1 then return r1, r2 end
      end
      if count >= node.min then return k(p, c) end
      return nil
    end
    return rep(0, pos, caps)
  end
  return nil
end

local function match_at(ast, s, start, full)
  local k
  if full then
    k = function(p, c)
      if p == #s + 1 then return p, c end
      return nil
    end
  else
    k = function(p, c) return p, c end
  end
  return match_node(ast, s, start, {}, k)
end

local function expand_replacement(repl, s, start, stop, caps)
  return (repl:gsub("%$([%d&])", function(n)
    if n == "&" then return s:sub(start, stop - 1) end
    local c = caps[tonumber(n)]
    if c then return s:sub(c[1], c[2] - 1) end
    return ""
  end))
end

--- 在目标串 subject 中全局替换匹配 ast 的子串，返回 `(新串, 是否发生变化)`。
function M.regex_replace(ast, repl, subject)
  local out = {}
  local pos = 1
  local last = 1
  local changed = false
  while pos <= #subject + 1 do
    local e, caps = match_at(ast, subject, pos, false)
    if e then
      out[#out + 1] = subject:sub(last, pos - 1)
      out[#out + 1] = expand_replacement(repl, subject, pos, e, caps)
      last = e
      changed = true
      if e > pos then pos = e else pos = pos + 1 end
    else
      pos = pos + 1
    end
  end
  out[#out + 1] = subject:sub(last)
  return table.concat(out), changed
end

--- 判断正则 ast 是否全串匹配 subject。
function M.regex_full(ast, subject)
  return match_at(ast, subject, 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- 拼写代数规则编译与求值
-- ---------------------------------------------------------------------------

local function split_formula(s, sep)
  local out = {}
  local start = 1
  while true do
    local i = s:find(sep, start, true)
    if not i then
      out[#out + 1] = s:sub(start)
      break
    end
    out[#out + 1] = s:sub(start, i - 1)
    start = i + 1
  end
  return out
end

local function compile_byte_set(str)
  local set = {}
  for idx = 1, #str do set[str:byte(idx)] = true end
  return set
end

--- 识别常见简单正则并提取快路径字段，避免构建词典时反复回溯 AST。
local function detect_fast_rule(pat, repl)
  local has_backref = repl:find("[%$%%]") ~= nil
  local p_pref = pat:match("^%^([a-zA-Z]+)$")
  if p_pref and not has_backref then
    return "prefix", p_pref, repl, nil
  end
  local p_suf = pat:match("^([a-zA-Z]+)%$$")
  if p_suf and not has_backref then
    return "suffix", p_suf, repl, nil
  end
  local p_csuf = pat:match("^%(%.%)([a-zA-Z]+)%$$")
  local r_csuf = p_csuf and repl:match("^%$1(.*)$")
  if p_csuf and r_csuf and not r_csuf:find("[%$%%]") then
    return "c_suffix", p_csuf, r_csuf, nil
  end
  local p_cls, p_cls_suf = pat:match("^%[([a-zA-Z]+)%]([a-zA-Z]+)%$$")
  if p_cls and p_cls_suf and not has_backref then
    return "cls_suffix", p_cls_suf, repl, compile_byte_set(p_cls)
  end
  local pc_cls, pc_suf = pat:match("^%(%[([a-zA-Z]+)%]%)([a-zA-Z]+)%$$")
  local pc_repl = pc_cls and repl:match("^%$1(.*)$")
  if pc_cls and pc_suf and pc_repl and not pc_repl:find("[%$%%]") then
    return "p_cls_suffix", pc_suf, pc_repl, compile_byte_set(pc_cls)
  end
  if pat:find("|", 1, true) and not has_backref then
    local alts = split_formula(pat, "|")
    if #alts >= 2 then
      local suf_list = {}
      local ok_alt = true
      for _, alt in ipairs(alts) do
        local s = alt:match("^([a-zA-Z]+)%$$")
        if not s then ok_alt = false; break end
        suf_list[#suf_list + 1] = s
      end
      if ok_alt then
        return "alt_suffix", nil, repl, suf_list
      end
    end
  end
  local z1, z2 = pat:match("^%^%(([a-zA-Z]+)%)%(([a-zA-Z]+)%)%?%$$")
  if z1 and z2 and repl == "$1$1$2" then
    return "dup_opt_suf", z2, nil, compile_byte_set(z1)
  end
  local d1 = pat:match("^%^%(([a-zA-Z]+)%)%(%.%*%)%$$")
  if d1 and repl == "$1$1$2" then
    return "dup_rest", nil, nil, compile_byte_set(d1)
  end
  return nil, nil, nil, nil
end

--- 解析 Rime 拼写代数公式（如 `xform/pattern/repl/`、`xlit/a/b/`、`derive/.../` 等）。
function M.compile_rule(formula)
  local sep = formula:find("[^a-z]")
  if not sep then return nil end
  local parts = split_formula(formula, formula:sub(sep, sep))
  local op = parts[1]
  if op == "xlit" then
    if #parts < 3 then return nil end
    local map, str_map = {}, {}
    local left = utf8_codepoints(parts[2])
    local right = utf8_codepoints(parts[3])
    for i = 1, math.min(#left, #right) do
      map[left[i]] = right[i]
      str_map[utf8.char(left[i])] = utf8.char(right[i])
    end
    return { kind = "xlit", map = map, str_map = str_map,
             addition = true, deletion = true }
  elseif op == "reorder" then
    if #parts < 2 then return nil end
    local order = {}
    for i, cp in ipairs(utf8_codepoints(parts[2])) do order[cp] = i end
    return { kind = "reorder", order = order,
             dedup = parts[3] == "dedup",
             addition = true, deletion = true }
  elseif op == "erase" then
    if #parts < 2 or parts[2] == "" then return nil end
    return { kind = "regex", ast = M.compile_pattern(parts[2]), repl = "",
             addition = false, deletion = true, erase = true }
  elseif op == "xform" or op == "derive" or op == "fuzz" or op == "abbrev" then
    if #parts < 3 or parts[2] == "" then return nil end
    local typ = M.SPELL_NORMAL
    local cred = 0
    local addition, deletion = true, (op ~= "derive" and op ~= "fuzz" and op ~= "abbrev")
    if op == "fuzz" then
      typ, cred = M.SPELL_FUZZY, M.SPELL_PENALTY
    elseif op == "abbrev" then
      typ, cred = M.SPELL_ABBREV, M.SPELL_PENALTY
    elseif op == "derive" then
      if parts[4] == "fuzz" then typ, cred = M.SPELL_FUZZY, M.SPELL_PENALTY
      elseif parts[4] == "abbrev" then typ, cred = M.SPELL_ABBREV, M.SPELL_PENALTY
      elseif parts[4] == "correction" then cred = M.SPELL_CORRECTION_PENALTY end
    end
    local fast_kind, fast_pat, fast_repl, fast_set = detect_fast_rule(parts[2], parts[3])
    return {
      kind = "regex",
      ast = fast_kind and nil or M.compile_pattern(parts[2]),
      repl = parts[3],
      fast_kind = fast_kind,
      fast_pat = fast_pat,
      fast_repl = fast_repl,
      fast_set = fast_set,
      type = typ,
      cred = cred,
      addition = addition,
      deletion = deletion,
    }
  end
  return nil
end

local function apply_reorder(rule, key)
  local cps = utf8_codepoints(key)
  local counts, group, out = {}, {}, {}
  local changed = false

  local function flush()
    if #group == 0 then return end
    local keys = {}
    for cp in pairs(counts) do keys[#keys + 1] = cp end
    table.sort(keys, function(a, b) return rule.order[a] < rule.order[b] end)
    for _, cp in ipairs(keys) do
      local n = rule.dedup and 1 or counts[cp]
      for _ = 1, n do out[#out + 1] = utf8.char(cp) end
    end
    counts = {}
    group = {}
  end

  for _, cp in ipairs(cps) do
    if rule.order[cp] then
      counts[cp] = (counts[cp] or 0) + 1
      group[#group + 1] = cp
    else
      local before = #out
      flush()
      out[#out + 1] = utf8.char(cp)
      if #out ~= before + 1 then changed = true end
    end
  end
  local before = #out
  flush()
  if #out ~= before then changed = true end
  if not changed then return nil end
  return table.concat(out)
end

--- 对单个输入键执行一条已编译拼写规则；未命中或结果不变时返回 nil。
function M.apply_rule_to_key(rule, key)
  if rule.kind == "xlit" then
    local out, n = key:gsub("[%z\1-\127\194-\244][\128-\191]*", rule.str_map)
    if n == 0 or out == key then return nil end
    return out
  elseif rule.kind == "reorder" then
    return apply_reorder(rule, key)
  elseif rule.fast_kind == "prefix" then
    local p = rule.fast_pat
    if #key >= #p and key:sub(1, #p) == p then
      local out = rule.fast_repl .. key:sub(#p + 1)
      if out ~= key then return out end
    end
    return nil
  elseif rule.fast_kind == "suffix" then
    local p = rule.fast_pat
    if #key >= #p and key:sub(-#p) == p then
      local out = key:sub(1, #key - #p) .. rule.fast_repl
      if out ~= key then return out end
    end
    return nil
  elseif rule.fast_kind == "c_suffix" then
    local p = rule.fast_pat
    if #key > #p and key:sub(-#p) == p then
      local out = key:sub(1, #key - #p) .. rule.fast_repl
      if out ~= key then return out end
    end
    return nil
  elseif rule.fast_kind == "cls_suffix" then
    local p = rule.fast_pat
    if #key > #p and key:sub(-#p) == p and rule.fast_set[key:byte(#key - #p)] then
      local out = key:sub(1, #key - #p - 1) .. rule.fast_repl
      if out ~= key then return out end
    end
    return nil
  elseif rule.fast_kind == "p_cls_suffix" then
    local p = rule.fast_pat
    if #key > #p and key:sub(-#p) == p and rule.fast_set[key:byte(#key - #p)] then
      local out = key:sub(1, #key - #p) .. rule.fast_repl
      if out ~= key then return out end
    end
    return nil
  elseif rule.fast_kind == "alt_suffix" then
    for _, p in ipairs(rule.fast_set) do
      if #key >= #p and key:sub(-#p) == p then
        local out = key:sub(1, #key - #p) .. rule.fast_repl
        if out ~= key then return out end
        return nil
      end
    end
    return nil
  elseif rule.fast_kind == "dup_opt_suf" then
    local b = key:byte(1)
    if b and rule.fast_set[b] then
      local suf = rule.fast_pat
      if #key == 1 or (#key == 1 + #suf and key:sub(2) == suf) then
        return key:sub(1, 1) .. key
      end
    end
    return nil
  elseif rule.fast_kind == "dup_rest" then
    local b = key:byte(1)
    if b and rule.fast_set[b] and #key >= 1 then
      return key:sub(1, 1) .. key
    end
    return nil
  elseif rule.erase then
    if M.regex_full(rule.ast, key) then return "" end
    return nil
  else
    local out, changed = M.regex_replace(rule.ast, rule.repl, key)
    if not changed or out == key then return nil end
    return out
  end
end

return M
