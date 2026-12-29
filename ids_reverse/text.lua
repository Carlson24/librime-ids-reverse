-- ids_reverse/text.lua — 通用常量、UTF-8 编解码、部件规范化与文本格式化工具。
--
-- 本模块保持无状态且零外部依赖，供 store / search / config / components 复用。

local M = {}

-- ---------------------------------------------------------------------------
-- 日志与基础字符串工具
-- ---------------------------------------------------------------------------

--- 输出错误日志（优先使用 Rime 全局 log.error）。
function M.log_error(msg)
  if _G.log and _G.log.error then _G.log.error(msg) end
end

--- 判断字符串 s 是否以非空前缀 prefix 开头。
function M.starts_with(s, prefix)
  return prefix ~= "" and #s >= #prefix and s:sub(1, #prefix) == prefix
end

--- 判断字符串 s 是否以非空后缀 suffix 结尾。
function M.ends_with(s, suffix)
  return suffix ~= "" and #s >= #suffix and s:sub(#s - #suffix + 1) == suffix
end

--- 将字符串中的 ASCII 大写字母转为小写（比 string.lower 更轻量，不碰非 ASCII 字节）。
function M.ascii_lower(s)
  return (s:gsub("[A-Z]", function(c) return string.char(c:byte() + 32) end))
end

M.to_lower_ascii = M.ascii_lower

--- 判断字符串是否完全由非空 ASCII 字母组成。
function M.is_ascii_alpha_only(s)
  if s == "" then return false end
  return s:match("^[A-Za-z]+$") ~= nil
end

--- 判断字符串是否为带调拼音编码字符（ASCII 字母或声调数字 1-5）。
function M.is_ascii_code_only(s)
  if s == "" then return false end
  return s:match("^[A-Za-z1-5]+$") ~= nil
end

--- 判断字符串是否包含空白字符。
function M.has_whitespace(s)
  return s:find("[ \t\r\n]") ~= nil
end

--- 去除字符串首尾空白与末尾换行。
function M.trim(s)
  return (s:gsub("^[ \t\r]+", ""):gsub("[ \t\r\n]+$", ""))
end

--- 使用指定分隔符连接字符串数组。
function M.join(parts, sep)
  return table.concat(parts, sep)
end

--- 判断是否包含用于分隔拼音/部件音节的分隔符。
function M.has_separator(s)
  return s:find("['/._ \t\r\n]") ~= nil
end

--- 按分隔符拆分输入串并忽略空片段。
function M.split_separator(s)
  local parts = {}
  for part in s:gmatch("[^'/%._ \t\r\n]+") do parts[#parts + 1] = part end
  return parts
end

-- ---------------------------------------------------------------------------
-- 检索打分加权与 Unicode 分区常量
-- ---------------------------------------------------------------------------

M.NO_TOKEN = 0xFFFF
M.INVALID_ID = 0xFFFFFFFF

-- 精确结构 / 精确顺序的排序加分与分块保底分数（与 C++ 引擎保持一致）。
-- 严格词典序：主拆法精确顺序 > 主拆法精确结构 > 主拆法其他精确
--           > 兼容拆法精确顺序 > 兼容拆法精确结构 > 兼容拆法其他
--           > 超集命中（少多余 > 顺序贴合 > 分区常见度）> 缺失命中。
M.EXACT_BASE = 100000000
M.EXACT_BLOCK0_BONUS = 300000
M.EXACT_BLOCK1_BONUS = 150000
M.EXACT_STRUCTURE_BONUS = 10000000
M.EXACT_STRUCTURE_FLOOR = 110000000
M.EXACT_ORDER_BONUS = 20000000
M.EXACT_ORDER_FLOOR = 120000000

function M.exact_block_bonus(block)
  if block == 0 then return M.EXACT_BLOCK0_BONUS end
  if block == 1 then return M.EXACT_BLOCK1_BONUS end
  return 0
end

--- 为满足精确部件结构（不计顺序）的候选施加加权，并按分区保底。
function M.boost_exact_structure(score, block)
  local floor = M.EXACT_BASE + M.exact_block_bonus(block) + M.EXACT_STRUCTURE_BONUS
  score = score + M.EXACT_STRUCTURE_BONUS
  if score < floor then score = floor end
  return score
end

--- 为满足精确部件顺序的候选施加更高加权，并按分区保底。
function M.boost_exact_order(score, block)
  local floor = M.EXACT_BASE + M.exact_block_bonus(block) + M.EXACT_ORDER_BONUS
  score = score + M.EXACT_ORDER_BONUS
  if score < floor then score = floor end
  return score
end

M.EXACT_ALT_PENALTY = 40000000
M.EXACT_ALT_STRUCTURE_BONUS = 5000000
M.EXACT_ALT_ORDER_BONUS = 10000000

--- 为兼容拆法精确结构命中施加加权（严格低于同分区主拆法精确层）。
function M.boost_alt_exact_structure(score, block)
  local floor = M.EXACT_BASE + M.exact_block_bonus(block)
              - M.EXACT_ALT_PENALTY + M.EXACT_ALT_STRUCTURE_BONUS
  score = score + M.EXACT_ALT_STRUCTURE_BONUS
  if score < floor then score = floor end
  return score
end

--- 为兼容拆法精确顺序命中施加更高加权（严格低于同分区主拆法精确层）。
function M.boost_alt_exact_order(score, block)
  local floor = M.EXACT_BASE + M.exact_block_bonus(block)
              - M.EXACT_ALT_PENALTY + M.EXACT_ALT_ORDER_BONUS
  score = score + M.EXACT_ALT_ORDER_BONUS
  if score < floor then score = floor end
  return score
end

-- ids_data.bin hot.block 对应的 Unicode 汉字分区名称。
M.BLOCK_NAMES = {
  [0] = "基本", [1] = "扩A", [2] = "扩B", [3] = "扩C", [4] = "扩D",
  [5] = "扩E", [6] = "扩F", [7] = "扩G", [8] = "扩H", [9] = "扩I",
  [10] = "扩J", [11] = "兼容区", [12] = "兼容补充", [13] = "部首补充",
  [14] = "康熙部首", [15] = "笔画", [16] = "符号标点",
}

-- 供 ids_custom.txt `-block` 指令解析的分区名称/缩写映射表（键需为小写 ASCII）。
M.BLOCK_ALIAS_MAP = {
  ["基本"] = 0, ["基本区"] = 0, ["basic"] = 0, ["base"] = 0, ["cjk"] = 0,
  ["扩a"] = 1, ["exta"] = 1, ["ext-a"] = 1, ["a"] = 1,
  ["扩b"] = 2, ["extb"] = 2, ["ext-b"] = 2, ["b"] = 2,
  ["扩c"] = 3, ["extc"] = 3, ["ext-c"] = 3, ["c"] = 3,
  ["扩d"] = 4, ["extd"] = 4, ["ext-d"] = 4, ["d"] = 4,
  ["扩e"] = 5, ["exte"] = 5, ["ext-e"] = 5, ["e"] = 5,
  ["扩f"] = 6, ["extf"] = 6, ["ext-f"] = 6, ["f"] = 6,
  ["扩g"] = 7, ["extg"] = 7, ["ext-g"] = 7, ["g"] = 7,
  ["扩h"] = 8, ["exth"] = 8, ["ext-h"] = 8, ["h"] = 8,
  ["扩i"] = 9, ["exti"] = 9, ["ext-i"] = 9, ["i"] = 9,
  ["扩j"] = 10, ["extj"] = 10, ["ext-j"] = 10, ["j"] = 10,
  ["兼容区"] = 11, ["兼容"] = 11, ["compat"] = 11,
  ["兼容补充"] = 12, ["compat-sup"] = 12,
  ["部首补充"] = 13, ["rad-sup"] = 13,
  ["康熙部首"] = 14, ["kangxi"] = 14,
  ["笔画"] = 15, ["strokes"] = 15,
}

-- IDS 表意文字描述符 U+2FF0..U+2FFF 的括号提示标签。
M.IDC_LABELS = {
  [0] = "[左右]", [1] = "[上下]", [2] = "[左中右]", [3] = "[上中下]",
  [4] = "[全包]", [5] = "[上包]", [6] = "[下包]", [7] = "[左包]",
  [8] = "[左上包]", [9] = "[右上包]", [10] = "[左下包]", [11] = "[交叉]",
  [12] = "[右包]", [13] = "[右下包]", [14] = "[水平翻转]", [15] = "[旋转]",
}

-- ---------------------------------------------------------------------------
-- UTF-8 编解码与汉字部件判定
-- ---------------------------------------------------------------------------

--- 从字节串 s 的 0-based 偏移 i 解码下一个 UTF-8 字符。
-- 与 C++ DecodeNext 一致：返回 (码点, 下一个 0-based 字节位置)。
function M.decode_next(s, i)
  local n = #s
  if i >= n then return 0, i end
  local b1 = s:byte(i + 1)
  if b1 < 0x80 then return b1, i + 1 end
  if b1 < 0xE0 then
    if i + 1 >= n then return 0, i end
    local b2 = s:byte(i + 2)
    return (b1 - 0xC0) * 0x40 + (b2 - 0x80), i + 2
  end
  if b1 < 0xF0 then
    if i + 2 >= n then return 0, i end
    local b2, b3 = s:byte(i + 2, i + 3)
    return (b1 - 0xE0) * 0x1000 + (b2 - 0x80) * 0x40 + (b3 - 0x80), i + 3
  end
  if i + 3 >= n then return 0, i end
  local b2, b3, b4 = s:byte(i + 2, i + 4)
  return (b1 - 0xF0) * 0x40000 + (b2 - 0x80) * 0x1000
       + (b3 - 0x80) * 0x40 + (b4 - 0x80), i + 4
end

--- 将 Unicode 码点编码为 UTF-8 字符串。
function M.cp_to_utf8(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F))
  elseif cp < 0x10000 then
    return string.char(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F),
                       0x80 | (cp & 0x3F))
  end
  return string.char(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F),
                     0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
end

--- 将 UTF-8 字符串拆分为逐字符数组。
function M.utf8_chars(s)
  local out = {}
  local i, n = 0, #s
  while i < n do
    local old = i
    local cp
    cp, i = M.decode_next(s, i)
    if i == old or cp == 0 then break end
    out[#out + 1] = s:sub(old + 1, i)
  end
  return out
end

--- 统计 UTF-8 字符串的字符个数。
function M.utf8_length(s)
  return #M.utf8_chars(s)
end

--- 返回字符串 s 最后一个完整 UTF-8 字符占用的字节数。
function M.last_utf8_char_bytes(s)
  if s == "" then return 0 end
  local start = #s
  local steps = 0
  while start > 1 and steps < 4 and (s:byte(start) & 0xC0) == 0x80 do
    start = start - 1
    steps = steps + 1
  end
  return #s - start + 1
end

--- 判断码点是否为表意文字描述符 (IDC: U+2FF0..U+2FFF)。
function M.is_idc(cp)
  return cp >= 0x2FF0 and cp <= 0x2FFF
end

--- 判断码点是否属于汉字或可用汉字部件（部首/笔画/CJK 各区）。
function M.is_component_char(cp)
  if M.is_idc(cp) then return false end
  return (cp >= 0x2E80 and cp <= 0x2FDF)
      or (cp >= 0x31C0 and cp <= 0x31EF)
      or cp == 0x3007
      or (cp >= 0x3400 and cp <= 0x4DBF)
      or (cp >= 0x4E00 and cp <= 0x9FFF)
      or (cp >= 0xF900 and cp <= 0xFAFF)
      or (cp >= 0x20000 and cp <= 0x2FA1F)
      or (cp >= 0x30000 and cp <= 0x323AF)
end

M.is_component_code_point = M.is_component_char

--- 判断文本中是否包含至少一个汉字或部件字符。
function M.has_han_char(text)
  local i, n = 0, #text
  while i < n do
    local old = i
    local cp
    cp, i = M.decode_next(text, i)
    if i == old then i = old + 1 end
    if cp ~= 0 and M.is_component_char(cp) then return true end
  end
  return false
end

-- ---------------------------------------------------------------------------
-- O 模式可配置后缀运算符
-- ---------------------------------------------------------------------------

M.DEFAULT_OPERATORS = { plus = "+", minus = "-", exclude = "!" }

--- 把配置的运算符显示字符映射为内部规范记号（`+` / `-` / `!`）。
function M.operator_canonical(token, ops)
  ops = ops or M.DEFAULT_OPERATORS
  if token == ops.plus then return "+" end
  if token == ops.minus then return "-" end
  if token == ops.exclude then return "!" end
  return nil
end

--- 把内部规范记号映射为配置的显示字符。
function M.operator_display(canonical, ops)
  ops = ops or M.DEFAULT_OPERATORS
  if canonical == "+" then return ops.plus end
  if canonical == "-" then return ops.minus end
  if canonical == "!" then return ops.exclude end
  return canonical
end

--- 若 text 在 0 基字节位置 pos 处是配置的运算符，返回规范记号与字节长度。
function M.match_operator_at(text, pos, ops)
  if not text or pos < 0 or pos >= #text then return nil end
  local cp, nextpos = M.decode_next(text, pos)
  if cp == 0 or nextpos <= pos then return nil end
  local token = text:sub(pos + 1, nextpos)
  local canonical = M.operator_canonical(token, ops)
  if not canonical then return nil end
  return canonical, nextpos - pos
end

--- 把部件表达式中的配置运算符替换为内部规范记号。
function M.normalize_component_expression(text, ops)
  local out = {}
  local i, n = 0, #text
  while i < n do
    local old = i
    local cp
    cp, i = M.decode_next(text, i)
    if cp == 0 or i <= old then
      out[#out + 1] = text:sub(old + 1)
      break
    end
    local token = text:sub(old + 1, i)
    local canonical = M.operator_canonical(token, ops)
    out[#out + 1] = canonical or token
  end
  return table.concat(out)
end

--- 判定是否为完整部件 RPN 表达式（支持配置的运算符，禁止空白、括号和字母）。
function M.is_component_expression(text, ops, max_chars)
  if type(ops) == "number" then
    max_chars = ops
    ops = nil
  end
  max_chars = max_chars or 32
  ops = ops or M.DEFAULT_OPERATORS
  if text == "" or max_chars == 0 or M.has_whitespace(text) then return false end
  local count = 0
  local has_component = false
  local i, n = 0, #text
  while i < n do
    local old = i
    local cp
    cp, i = M.decode_next(text, i)
    if cp == 0 or i <= old then return false end
    local token = text:sub(old + 1, i)
    if M.operator_canonical(token, ops) then
      count = count + 1
    else
      if not M.is_component_char(cp) then return false end
      has_component = true
      count = count + 1
    end
    if count > max_chars then return false end
  end
  return has_component
end

-- ---------------------------------------------------------------------------
-- 部件形态归一化 (Canon) 与注释格式化
-- ---------------------------------------------------------------------------

-- 将常见偏旁/独体字/笔画名映射为 IDS 索引使用的规范部首 token。
M.CANON_MAP = {
  ["氵"] = "⺡", ["水"] = "⺡", ["⺡"] = "⺡", ["氺"] = "⺡", ["灬"] = "⺣",
  ["火"] = "⺣", ["⺣"] = "⺣", ["亻"] = "⺅", ["人"] = "⺅", ["𠆢"] = "⺅",
  ["⺅"] = "⺅", ["扌"] = "龵", ["手"] = "龵", ["龵"] = "龵", ["忄"] = "⺖",
  ["心"] = "⺖", ["⺖"] = "⺖", ["⺗"] = "⺖", ["⺼"] = "肉", ["月"] = "肉",
  ["肉"] = "肉", ["⺝"] = "肉", ["艹"] = "⺾", ["艸"] = "⺾", ["⺾"] = "⺾",
  ["⻀"] = "⺾", ["草"] = "⺾", ["礻"] = "⺬", ["示"] = "⺬", ["⺬"] = "⺬",
  ["⺭"] = "⺬", ["衤"] = "衣", ["衣"] = "衣", ["𧘇"] = "衣", ["釒"] = "⻐",
  ["金"] = "⻐", ["钅"] = "⻐", ["⻐"] = "⻐", ["飠"] = "⻠",
  ["食"] = "⻠", ["饣"] = "⻠", ["⻠"] = "⻠", ["𩙿"] = "⻠",
  ["糹"] = "⺰", ["糸"] = "⺰", ["纟"] = "⺰", ["⺰"] = "⺰", ["丝"] = "⺰",
  ["犭"] = "犬", ["犬"] = "犬", ["辶"] = "⻌", ["辵"] = "⻌",
  ["⻌"] = "⻌", ["⻍"] = "⻌", ["阝"] = "⻖", ["阜"] = "⻖", ["邑"] = "⻖",
  ["⻖"] = "⻖", ["⻏"] = "⻖", ["雨"] = "雨", ["⻗"] = "雨", ["王"] = "⺩", ["⺩"] = "⺩", ["𤣩"] = "⺩",
  ["玉"] = "⺩", ["⺆"] = "冂", ["冂"] = "冂", ["攵"] = "⺙", ["攴"] = "⺙",
  ["⺙"] = "⺙", ["耂"] = "⺹", ["老"] = "⺹", ["⺹"] = "⺹", ["足"] = "⻊",
  ["⻊"] = "⻊", ["𧾷"] = "⻊", ["四"] = "网", ["罒"] = "网", ["网"] = "网",
  ["⺱"] = "网", ["⺲"] = "网", ["目"] = "目", ["⺫"] = "目",
  ["竹"] = "⺮", ["⺮"] = "⺮", ["𥫗"] = "⺮", ["刀"] = "⺉",
  ["刂"] = "⺉", ["⺈"] = "⺉", ["⺉"] = "⺉", ["羊"] = "⺶", ["⺶"] = "⺶",
  ["⺷"] = "⺶", ["𦍌"] = "⺶", ["言"] = "讠", ["讠"] = "讠", ["訁"] = "讠",
  ["牛"] = "牜", ["牜"] = "牜", ["⺧"] = "牜",
  ["龍"] = "龙", ["龙"] = "龙", ["馬"] = "马", ["马"] = "马", ["鳥"] = "鸟",
  ["鸟"] = "鸟", ["魚"] = "鱼", ["鱼"] = "鱼", ["車"] = "车", ["车"] = "车",
  ["門"] = "门", ["门"] = "门", ["見"] = "见", ["见"] = "见", ["貝"] = "贝",
  ["贝"] = "贝", ["頁"] = "页", ["页"] = "页", ["風"] = "风", ["风"] = "风",
  ["飛"] = "飞", ["飞"] = "飞", ["黽"] = "黾", ["黾"] = "黾", ["齊"] = "齐",
  ["齊"] = "齐", ["齐"] = "齐", ["齒"] = "齿", ["齿"] = "齿", ["長"] = "长", ["⻑"] = "长", ["长"] = "长",
  ["亦"] = "亦", ["𰁜"] = "亦",
  ["撇"] = "㇒", ["丿"] = "㇒", ["㇒"] = "㇒", ["横"] = "㇐", ["一"] = "㇐",
  ["㇐"] = "㇐", ["竖"] = "㇑", ["丨"] = "㇑", ["㇑"] = "㇑", ["点"] = "㇔",
  ["丶"] = "㇔", ["㇔"] = "㇔", ["捺"] = "㇏", ["乀"] = "㇏", ["乁"] = "㇏",
  ["㇏"] = "㇏", ["提"] = "㇀", ["㇀"] = "㇀", ["折"] = "乛", ["乛"] = "乛",
  ["钩"] = "亅", ["鉤"] = "亅", ["亅"] = "亅",
}

-- 用于判断查询中是否出现归一化字形；只有这类查询才需要“原始字形优先”加权。
M.CANON_EQUIV = {}
for k, v in pairs(M.CANON_MAP) do
  M.CANON_EQUIV[k] = true
  M.CANON_EQUIV[v] = true
end

--- 将输入部件或 `{部件}` 占位符映射为规范化部件名。
function M.canon(c)
  if c == "" then return c end
  if c:sub(1, 1) == "{" and c:sub(-1) == "}" then
    local inner = c:sub(2, -2)
    return M.CANON_MAP[inner] or inner
  end
  return M.CANON_MAP[c] or c
end

--- 根据 block 编号（以及 block==16 兜底时的码点）返回准确的中文分区标签。
function M.block_name(block, cp)
  if block == 16 and cp then
    if cp >= 0x30A0 and cp <= 0x30FF then return "片假名" end
    if cp >= 0x3040 and cp <= 0x309F then return "平假名" end
    if cp >= 0x3000 and cp <= 0x303F then return "符号标点" end
    if cp == 0x32FF or (cp >= 0x337B and cp <= 0x337F) then return "合字" end
    if cp >= 0x1D372 and cp <= 0x1D376 then return "正字计数" end
    if cp >= 0x25A0 and cp <= 0x25FF then return "几何图形" end
    if cp >= 0x2B730 and cp <= 0x2B73F then return "扩C" end
    if cp >= 0x2B810 and cp <= 0x2B81F then return "扩D" end
  end
  return M.BLOCK_NAMES[block] or "基本"
end

--- 按配置格式（"unicode" / "bracket" / "plain"）格式化原始 IDS 序列。
function M.format_ids(raw_ids, format)
  if format == "unicode" or format == nil or format == "" then
    return raw_ids
  end
  local out = {}
  local i, n = 0, #raw_ids
  while i < n do
    local old = i
    local cp
    cp, i = M.decode_next(raw_ids, i)
    if i == old then break end
    if M.is_idc(cp) then
      if format == "bracket" then
        out[#out + 1] = M.IDC_LABELS[cp - 0x2FF0] or raw_ids:sub(old + 1, i)
      elseif format ~= "plain" then
        out[#out + 1] = raw_ids:sub(old + 1, i)
      end
    else
      out[#out + 1] = raw_ids:sub(old + 1, i)
    end
  end
  return table.concat(out)
end

--- 为候选汉字构建 Rime comment 字符串（拼音、IDS、Unicode 码点、分区）。
function M.build_comment(store, id, show_pinyin, show_ids, show_unicode,
                         show_block, ids_format)
  local py, ids = store:cold(id)
  local block = show_block and store:hot_block(id) or 0
  local parts = {}
  if show_pinyin and py ~= "" then parts[#parts + 1] = py end
  if show_ids and ids ~= "" then
    parts[#parts + 1] = M.format_ids(ids, ids_format)
  end
  local cp = store:cp_of_id(id)
  if show_unicode then parts[#parts + 1] = string.format("%04X", cp) end
  if show_block then parts[#parts + 1] = M.block_name(block, cp) end
  return M.join(parts, " ")
end

--- 返回文本中各汉字对应的 IDS 结构串（用于 Filter 反查/提示）。
function M.ids_of_text(store, text)
  local parts = {}
  for _, ch in ipairs(M.utf8_chars(text)) do
    local cp = M.decode_next(ch, 0)
    local id = store:id_of_cp(cp)
    if id == M.INVALID_ID then
      parts[#parts + 1] = ch
    else
      local _, ids = store:cold(id)
      parts[#parts + 1] = ids ~= "" and ids or ch
    end
  end
  return M.join(parts, " ")
end

return M
