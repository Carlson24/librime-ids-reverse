-- ids_reverse.lua — ids-reverse 插件的 Lua 5.5 实现。
--
-- 单文件提供四个 Rime 组件：
--   lua_processor@*ids_reverse*processor@ids_reverse
--   lua_segmentor@*ids_reverse*segmentor@ids_reverse
--   lua_translator@*ids_reverse*translator@ids_reverse
--   lua_filter@*ids_reverse*filter@ids_reverse
--
-- 直接读取 C++ 版使用的 IDS4 单文件数据 ids_data.bin。

local M = {}

-- ---------------------------------------------------------------------------
-- 常量与通用工具
-- ---------------------------------------------------------------------------

local SEC_CP2ID = 1
local SEC_ID2CP = 2
local SEC_HOT = 3
local SEC_COLD_IDX = 4
local SEC_ALTS = 5      -- reserved (IDS4 v4)
local SEC_LEAVES = 6
local SEC_ATOMS = 7
local SEC_COMPSET = 8   -- reserved (IDS4 v4)
local SEC_COLD = 9
local SEC_TOKENS = 10
local SEC_PY = 11
local SEC_KEY_LOOKUP = 12
local SEC_KEY_REC = 13
local SEC_POST = 14
local SEC_VAR_OFF = 15
local SEC_VAR = 16
local SEC_TOK_CANON = 17
local SEC_ATOMIC_SET = 18
local SEC_LEAF_STRUCT = 19
local SEC_PY_CHAR = 20

local NO_TOKEN = 0xFFFF
local INVALID_ID = 0xFFFFFFFF

local EXACT_STRUCTURE_BONUS = 20000000
local EXACT_STRUCTURE_FLOOR = 70000000
local EXACT_ORDER_BONUS = 40000000
local EXACT_ORDER_FLOOR = 90000000

local function boost_exact_structure(score)
  score = score + EXACT_STRUCTURE_BONUS
  if score < EXACT_STRUCTURE_FLOOR then score = EXACT_STRUCTURE_FLOOR end
  return score
end

local function boost_exact_order(score)
  score = score + EXACT_ORDER_BONUS
  if score < EXACT_ORDER_FLOOR then score = EXACT_ORDER_FLOOR end
  return score
end

local HYBRID_STATE_PROPERTY = "ids_reverse_components"
local VARIANTS_PROPERTY = "ids_reverse_variants"
local VARIANTS_RESULT_PROPERTY = "ids_reverse_variants_result"
local RESULT_SEGMENT_TAG = "ids_reverse_result"
local SAVED_AUTO_COMMIT_PROPERTY = "ids_reverse_saved_auto_commit"

local BLOCK_NAMES = {
  [0] = "基本", [1] = "扩A", [2] = "扩B", [3] = "扩C", [4] = "扩D",
  [5] = "扩E", [6] = "扩F", [7] = "扩G", [8] = "扩H", [9] = "扩I",
  [10] = "扩J", [11] = "兼容区", [12] = "兼容补充", [13] = "部首补充",
  [14] = "康熙部首", [15] = "笔画", [16] = "CJK",
}

local IDC_LABELS = {
  [0] = "[左右]", [1] = "[上下]", [2] = "[左中右]", [3] = "[上中下]",
  [4] = "[全包]", [5] = "[上包]", [6] = "[下包]", [7] = "[左包]",
  [8] = "[左上包]", [9] = "[右上包]", [10] = "[左下包]", [11] = "[交叉]",
  [12] = "[右包]", [13] = "[右下包]", [14] = "[水平翻转]", [15] = "[旋转]",
}

local function log_error(msg)
  if _G.log and _G.log.error then _G.log.error(msg) end
end

local function starts_with(s, prefix)
  return prefix ~= "" and #s >= #prefix and s:sub(1, #prefix) == prefix
end

local function ends_with(s, suffix)
  return suffix ~= "" and #s >= #suffix and s:sub(#s - #suffix + 1) == suffix
end

local function ascii_lower(s)
  return (s:gsub("[A-Z]", function(c) return string.char(c:byte() + 32) end))
end

local function to_lower_ascii(s)
  return (s:gsub("[A-Z]", function(c) return string.char(c:byte() + 32) end))
end

local function is_ascii_alpha_only(s)
  if s == "" then return false end
  return s:match("^[A-Za-z]+$") ~= nil
end

local function has_whitespace(s)
  return s:find("[ \t\r\n]") ~= nil
end

local function trim(s)
  return (s:gsub("^[ \t\r]+", ""):gsub("[ \t\r\n]+$", ""))
end

local function join(parts, sep)
  return table.concat(parts, sep)
end

-- ---------------------------------------------------------------------------
-- UTF-8 / Canon / IDS 文本
-- ---------------------------------------------------------------------------

-- 与 C++ DecodeNext 一致：返回码点和下一个 0-based 字节位置。
local function decode_next(s, i)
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

local function cp_to_utf8(cp)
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

local function utf8_chars(s)
  local out = {}
  local i, n = 0, #s
  while i < n do
    local old = i
    local cp
    cp, i = decode_next(s, i)
    if i == old or cp == 0 then break end
    out[#out + 1] = s:sub(old + 1, i)
  end
  return out
end

local function utf8_length(s)
  return #utf8_chars(s)
end

local function last_utf8_char_bytes(s)
  if s == "" then return 0 end
  local start = #s
  local steps = 0
  while start > 1 and steps < 4 and (s:byte(start) & 0xC0) == 0x80 do
    start = start - 1
    steps = steps + 1
  end
  return #s - start + 1
end

local function is_idc(cp)
  return cp >= 0x2FF0 and cp <= 0x2FFF
end

local function is_component_char(cp)
  if is_idc(cp) then return false end
  return (cp >= 0x2E80 and cp <= 0x2FDF)
      or (cp >= 0x31C0 and cp <= 0x31EF)
      or cp == 0x3007
      or (cp >= 0x3400 and cp <= 0x4DBF)
      or (cp >= 0x4E00 and cp <= 0x9FFF)
      or (cp >= 0xF900 and cp <= 0xFAFF)
      or (cp >= 0x20000 and cp <= 0x2FA1F)
      or (cp >= 0x30000 and cp <= 0x323AF)
end

local function has_han_char(text)
  local i, n = 0, #text
  while i < n do
    local old = i
    local cp
    cp, i = decode_next(text, i)
    if i == old then i = old + 1 end
    if cp ~= 0 and is_component_char(cp) then return true end
  end
  return false
end

local CANON_MAP = {
  ["氵"] = "⺡", ["水"] = "⺡", ["⺡"] = "⺡", ["氺"] = "⺡", ["灬"] = "⺣",
  ["火"] = "⺣", ["⺣"] = "⺣", ["亻"] = "⺅", ["人"] = "⺅", ["𠆢"] = "⺅",
  ["⺅"] = "⺅", ["扌"] = "龵", ["手"] = "龵", ["龵"] = "龵", ["忄"] = "⺖",
  ["心"] = "⺖", ["⺖"] = "⺖", ["⺗"] = "⺖", ["⺼"] = "肉", ["月"] = "肉",
  ["肉"] = "肉", ["⺝"] = "肉", ["艹"] = "⺾", ["艸"] = "⺾", ["⺾"] = "⺾",
  ["⻀"] = "⺾", ["草"] = "⺾", ["礻"] = "⺬", ["示"] = "⺬", ["⺬"] = "⺬",
  ["衤"] = "⺭", ["衣"] = "⺭", ["⺭"] = "⺭", ["𧘇"] = "⺭", ["釒"] = "⻐",
  ["金"] = "⻐", ["钅"] = "⻐", ["⻐"] = "⻐", ["⻑"] = "⻐", ["飠"] = "⻠",
  ["食"] = "⻠", ["饣"] = "⻠", ["⻠"] = "⻠", ["⻡"] = "⻠", ["𩙿"] = "⻠",
  ["糹"] = "⺰", ["糸"] = "⺰", ["纟"] = "⺰", ["⺰"] = "⺰", ["⺱"] = "⺰",
  ["犭"] = "⺲", ["犬"] = "⺲", ["⺲"] = "⺲", ["辶"] = "⻌", ["辵"] = "⻌",
  ["⻌"] = "⻌", ["⻍"] = "⻌", ["阝"] = "⻖", ["阜"] = "⻖", ["邑"] = "⻖",
  ["⻖"] = "⻖", ["⻗"] = "⻖", ["王"] = "⺩", ["⺩"] = "⺩", ["𤣩"] = "⺩",
  ["玉"] = "⺩", ["⺆"] = "冂", ["冂"] = "冂", ["攵"] = "⺙", ["攴"] = "⺙",
  ["⺙"] = "⺙", ["耂"] = "⺹", ["老"] = "⺹", ["⺹"] = "⺹", ["足"] = "⻊",
  ["⻊"] = "⻊", ["𧾷"] = "⻊", ["四"] = "⺫", ["罒"] = "⺫", ["网"] = "⺫",
  ["⺫"] = "⺫", ["竹"] = "⺮", ["⺮"] = "⺮", ["𥫗"] = "⺮", ["刀"] = "⺉",
  ["刂"] = "⺉", ["⺈"] = "⺉", ["⺉"] = "⺉", ["羊"] = "⺶", ["⺶"] = "⺶",
  ["⺷"] = "⺶", ["𦍌"] = "⺶", ["言"] = "讠", ["讠"] = "讠", ["訁"] = "讠",
  ["号"] = "号", ["號"] = "号", ["牛"] = "牜", ["牜"] = "牜", ["⺧"] = "牜",
  ["龍"] = "龙", ["龙"] = "龙", ["馬"] = "马", ["马"] = "马", ["鳥"] = "鸟",
  ["鸟"] = "鸟", ["魚"] = "鱼", ["鱼"] = "鱼", ["車"] = "车", ["车"] = "车",
  ["門"] = "门", ["门"] = "门", ["見"] = "见", ["见"] = "见", ["貝"] = "贝",
  ["贝"] = "贝", ["頁"] = "页", ["页"] = "页", ["風"] = "风", ["风"] = "风",
  ["飛"] = "飞", ["飞"] = "飞", ["黽"] = "黾", ["黾"] = "黾", ["齊"] = "齐",
  ["齐"] = "齐", ["齒"] = "齿", ["齿"] = "齿", ["長"] = "长", ["长"] = "长",
  ["撇"] = "㇒", ["丿"] = "㇒", ["㇒"] = "㇒", ["横"] = "㇐", ["一"] = "㇐",
  ["㇐"] = "㇐", ["竖"] = "㇑", ["丨"] = "㇑", ["㇑"] = "㇑", ["点"] = "㇔",
  ["丶"] = "㇔", ["㇔"] = "㇔", ["捺"] = "㇏", ["乀"] = "㇏", ["乁"] = "㇏",
  ["㇏"] = "㇏", ["提"] = "㇀", ["㇀"] = "㇀", ["折"] = "乛", ["乛"] = "乛",
  ["钩"] = "亅", ["鉤"] = "亅", ["亅"] = "亅",
}

-- 用于判断查询中是否出现归一化字形；只有这类查询才需要原始字形优先排序。
local CANON_EQUIV = {}
for k, v in pairs(CANON_MAP) do
  CANON_EQUIV[k] = true
  CANON_EQUIV[v] = true
end

local BLOCK_ALIAS_MAP = {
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

local function canon(c)
  if c == "" then return c end
  if c:sub(1, 1) == "{" and c:sub(-1) == "}" then
    local inner = c:sub(2, -2)
    return CANON_MAP[inner] or inner
  end
  return CANON_MAP[c] or c
end

local function block_name(block)
  return BLOCK_NAMES[block] or "基本"
end

local function format_ids(raw_ids, format)
  if format == "unicode" or format == nil or format == "" then
    return raw_ids
  end
  local out = {}
  local i, n = 0, #raw_ids
  while i < n do
    local old = i
    local cp
    cp, i = decode_next(raw_ids, i)
    if i == old then break end
    if is_idc(cp) then
      if format == "bracket" then
        out[#out + 1] = IDC_LABELS[cp - 0x2FF0] or raw_ids:sub(old + 1, i)
      elseif format ~= "plain" then
        out[#out + 1] = raw_ids:sub(old + 1, i)
      end
    else
      out[#out + 1] = raw_ids:sub(old + 1, i)
    end
  end
  return table.concat(out)
end

-- 完整部件表达式（逆波兰后缀），例如 木木口! / 森木-；不接受括号和 ASCII。
local function is_component_expression(text, max_chars)
  max_chars = max_chars or 32
  if text == "" or max_chars == 0 or has_whitespace(text) then return false end
  local count = 0
  local has_component = false
  local i, n = 0, #text
  while i < n do
    local cp
    cp, i = decode_next(text, i)
    if cp == 0 then return false end
    if cp == 0x2B or cp == 0x2D or cp == 0x21 then
      count = count + 1
    else
      if not is_component_char(cp) then return false end
      has_component = true
      count = count + 1
    end
    if count > max_chars then return false end
  end
  return has_component
end

local function is_component_code_point(cp)
  return is_component_char(cp)
end

-- ---------------------------------------------------------------------------
-- IDS4 数据读取
-- ---------------------------------------------------------------------------

local function rd16(blob, off)
  return (string.unpack("<I2", blob, off + 1))
end

local function rd32(blob, off)
  return (string.unpack("<I4", blob, off + 1))
end

local function rd64(blob, off)
  return (string.unpack("<I8", blob, off + 1))
end

local function rd8(blob, off)
  return string.byte(blob, off + 1)
end

local function leaf_struct_hash(tokens)
  local h = 2166136261
  local n = #tokens
  h = (h ~ (n & 0xFF)) * 16777619 & 0xFFFFFFFF
  h = (h ~ ((n >> 8) & 0xFF)) * 16777619 & 0xFFFFFFFF
  for i = 1, n do
    local t = tokens[i]
    h = (h ~ (t & 0xFF)) * 16777619 & 0xFFFFFFFF
    h = (h ~ ((t >> 8) & 0xFF)) * 16777619 & 0xFFFFFFFF
  end
  return h
end

local TOKEN_ARRAY_FORMAT = {}
local U32_ARRAY_FORMAT = {}
local U64_ARRAY_FORMAT = {}

local BYTE_CTZ = {}
for i = 1, 255 do
  local b, tz = i, 0
  while (b & 1) == 0 do
    b = b >> 1
    tz = tz + 1
  end
  BYTE_CTZ[i] = tz
end

local function ctz64(lsb)
  local lo = lsb & 0xFFFFFFFF
  if lo ~= 0 then
    local b = lo & 0xFF
    if b ~= 0 then return BYTE_CTZ[b] end
    b = (lo >> 8) & 0xFF
    if b ~= 0 then return 8 + BYTE_CTZ[b] end
    b = (lo >> 16) & 0xFF
    if b ~= 0 then return 16 + BYTE_CTZ[b] end
    return 24 + BYTE_CTZ[(lo >> 24) & 0xFF]
  end
  local hi = (lsb >> 32) & 0xFFFFFFFF
  local b = hi & 0xFF
  if b ~= 0 then return 32 + BYTE_CTZ[b] end
  b = (hi >> 8) & 0xFF
  if b ~= 0 then return 40 + BYTE_CTZ[b] end
  b = (hi >> 16) & 0xFF
  if b ~= 0 then return 48 + BYTE_CTZ[b] end
  return 56 + BYTE_CTZ[(hi >> 24) & 0xFF]
end

local function popcount32(x)
  x = x - ((x >> 1) & 0x55555555)
  x = (x & 0x33333333) + ((x >> 2) & 0x33333333)
  x = (x + (x >> 4)) & 0x0F0F0F0F
  return ((x * 0x01010101) & 0xFFFFFFFF) >> 24
end

local function array_format(cache, n, unit)
  local fmt = cache[n]
  if not fmt then
    fmt = "<" .. string.rep(unit, n)
    cache[n] = fmt
  end
  return fmt
end

local Store = {}
Store.__index = Store

local PAGE_SIZE = 4096
local PAGE_SHIFT = 12
local PAGE_MASK = 4095
local MAX_PAGES = 512

function Store:get_page(pidx)
  local page = self.pages[pidx]
  if page then return page end
  local ring = self.page_ring
  if #ring >= MAX_PAGES then
    local pos = self.page_ring_pos
    local evict = ring[pos]
    if evict ~= nil then self.pages[evict] = nil end
    ring[pos] = pidx
    self.page_ring_pos = (pos % MAX_PAGES) + 1
  else
    ring[#ring + 1] = pidx
  end
  self.fh:seek("set", pidx * PAGE_SIZE)
  page = self.fh:read(PAGE_SIZE) or ""
  self.pages[pidx] = page
  return page
end

function Store:read_slice(off, len)
  if len <= 0 then return "" end
  if len <= PAGE_SIZE then
    local p1 = off >> PAGE_SHIFT
    local p2 = (off + len - 1) >> PAGE_SHIFT
    local poff = off & PAGE_MASK
    if p1 == p2 then
      return self:get_page(p1):sub(poff + 1, poff + len)
    elseif p2 == p1 + 1 then
      local first_part = self:get_page(p1):sub(poff + 1)
      local rem = len - #first_part
      if rem <= 0 then return first_part:sub(1, len) end
      return first_part .. self:get_page(p2):sub(1, rem)
    end
  end
  self.fh:seek("set", off)
  return self.fh:read(len) or ""
end

function Store:rd8(off)
  local page = self:get_page(off >> PAGE_SHIFT)
  return page:byte((off & PAGE_MASK) + 1) or 0
end

function Store:rd16(off)
  local p1 = off >> PAGE_SHIFT
  local p2 = (off + 1) >> PAGE_SHIFT
  if p1 == p2 then
    return (string.unpack("<I2", self:get_page(p1), (off & PAGE_MASK) + 1))
  end
  return (string.unpack("<I2", self:read_slice(off, 2), 1))
end

function Store:rd32(off)
  local p1 = off >> PAGE_SHIFT
  local p2 = (off + 3) >> PAGE_SHIFT
  if p1 == p2 then
    return (string.unpack("<I4", self:get_page(p1), (off & PAGE_MASK) + 1))
  end
  return (string.unpack("<I4", self:read_slice(off, 4), 1))
end

function Store:rd64(off)
  local p1 = off >> PAGE_SHIFT
  local p2 = (off + 7) >> PAGE_SHIFT
  if p1 == p2 then
    return (string.unpack("<I8", self:get_page(p1), (off & PAGE_MASK) + 1))
  end
  return (string.unpack("<I8", self:read_slice(off, 8), 1))
end

function Store:unpack_at(fmt, off, byte_len)
  local p1 = off >> PAGE_SHIFT
  local p2 = (off + byte_len - 1) >> PAGE_SHIFT
  if p1 == p2 then
    return string.unpack(fmt, self:get_page(p1), (off & PAGE_MASK) + 1)
  end
  return string.unpack(fmt, self:read_slice(off, byte_len), 1)
end

function Store:read_token_array(off)
  local n = self:rd16(off)
  if n == 0 then return {} end
  local slice = self:read_slice(off + 2, n * 2)
  if n <= 256 then
    local values = { string.unpack(array_format(TOKEN_ARRAY_FORMAT, n, "I2"),
                                   slice, 1) }
    values[n + 1] = nil
    return values
  end
  local out = {}
  local pos, rem, k = 0, n, 0
  while rem > 0 do
    local batch = rem < 256 and rem or 256
    local vals = { string.unpack(array_format(TOKEN_ARRAY_FORMAT, batch, "I2"),
                                 slice, pos + 1) }
    for i = 1, batch do
      k = k + 1
      out[k] = vals[i]
    end
    pos = pos + batch * 2
    rem = rem - batch
  end
  return out
end

function Store:decode_u32_array(off, n)
  local ids = {}
  if n <= 0 then return ids end
  local slice = self:read_slice(off, n * 4)
  local pos, rem, k = 0, n, 0
  while rem > 0 do
    local batch = rem < 256 and rem or 256
    local vals = { string.unpack(array_format(U32_ARRAY_FORMAT, batch, "I4"),
                                 slice, pos + 1) }
    for i = 1, batch do
      k = k + 1
      ids[k] = vals[i]
    end
    pos = pos + batch * 4
    rem = rem - batch
  end
  return ids
end

function Store:close()
  if self.fh then
    self.fh:close()
    self.fh = nil
  end
  self.pages = {}
  self.page_ring = {}
  self.hot_blob = nil
  self.leaves_blob = nil
  self.atoms_blob = nil
  self.leaf_struct_blob = nil
end

function Store:ensure_hot_blob()
  local hb = self.hot_blob
  if hb then return hb end
  local sec = self.sections[SEC_HOT]
  self.fh:seek("set", sec.off)
  hb = self.fh:read(sec.len) or ""
  self.hot_blob = hb
  return hb
end

function Store:ensure_leaves_blob()
  local lb = self.leaves_blob
  if lb then return lb end
  local sec = self.sections[SEC_LEAVES]
  self.fh:seek("set", sec.off)
  lb = self.fh:read(sec.len) or ""
  self.leaves_blob = lb
  return lb
end

function Store:ensure_atoms_blob()
  local ab = self.atoms_blob
  if ab then return ab end
  local sec = self.sections[SEC_ATOMS]
  self.fh:seek("set", sec.off)
  ab = self.fh:read(sec.len) or ""
  self.atoms_blob = ab
  return ab
end

function Store:ensure_leaf_struct_blob()
  local lsb = self.leaf_struct_blob
  if lsb then return lsb end
  local sec = self.sections[SEC_LEAF_STRUCT]
  self.fh:seek("set", sec.off)
  lsb = self.fh:read(sec.len) or ""
  self.leaf_struct_blob = lsb
  return lsb
end

local function unpack_blob_tokens(blob, off)
  local n = rd16(blob, off)
  if n == 0 then return {} end
  if n <= 256 then
    local values = { string.unpack(array_format(TOKEN_ARRAY_FORMAT, n, "I2"),
                                   blob, off + 3) }
    values[n + 1] = nil
    return values
  end
  local out = {}
  local pos, rem, k = off + 2, n, 0
  while rem > 0 do
    local batch = rem < 256 and rem or 256
    local vals = { string.unpack(array_format(TOKEN_ARRAY_FORMAT, batch, "I2"),
                                 blob, pos + 1) }
    for i = 1, batch do
      k = k + 1
      out[k] = vals[i]
    end
    pos = pos + batch * 2
    rem = rem - batch
  end
  return out
end

local function is_absolute_path(path)
  return path:sub(1, 1) == "/" or path:sub(1, 1) == "\\"
      or path:match("^%a:[/\\]") ~= nil
end

local function path_join(a, b)
  local sep = package.config:sub(1, 1)
  if a:sub(-1) == "/" or a:sub(-1) == "\\" then return a .. b end
  return a .. sep .. b
end

local function resolve_data_path(filename)
  if is_absolute_path(filename) then return filename end
  local ud = _G.rime_api and _G.rime_api.get_user_data_dir()
  local sd = _G.rime_api and _G.rime_api.get_shared_data_dir()
  local dirs = {}
  if ud then dirs[#dirs + 1] = ud end
  if sd then dirs[#dirs + 1] = sd end
  for _, dir in ipairs(dirs) do
    local p = path_join(dir, filename)
    local f = io.open(p, "rb")
    if f then f:close(); return p end
  end
  if ud then return path_join(ud, filename) end
  return filename
end

function Store.load(path, custom_path)
  local fh, err = io.open(path, "rb")
  if not fh then return nil, err or ("cannot open " .. path) end
  local file_size = fh:seek("end") or 0
  fh:seek("set", 0)
  local hdr = fh:read(32)
  if not hdr or #hdr < 32 or hdr:sub(1, 4) ~= "IDS4" then
    fh:close()
    return nil, "invalid IDS4 file"
  end

  local self = setmetatable({}, Store)
  self.path = path
  self.custom_path = custom_path
  self.fh = fh
  self.size = file_size
  self.pages = {}
  self.page_ring = {}
  self.page_ring_pos = 1

  local magic, version, flags, max_cp, num_chars, nkeys, nsec =
      string.unpack("<c4HHIIII", hdr, 1)
  if version ~= 4 then
    self:close()
    return nil, "old IDS4 data (version " .. tostring(version) ..
                "), please regenerate ids_data.bin"
  end
  self.version = version
  self.flags = flags
  self.max_cp = max_cp
  self.num_chars = num_chars
  self.num_keys = nkeys
  self.num_tokens = 0
  self.sections = {}

  if file_size < 32 + nsec * 24 then
    self:close()
    return nil, "truncated section table"
  end
  local sec_buf = fh:read(nsec * 24)
  if not sec_buf or #sec_buf < nsec * 24 then
    self:close()
    return nil, "truncated section table"
  end
  for i = 0, nsec - 1 do
    local type, pad, off, len = string.unpack("<I4I4I8I8", sec_buf, 1 + i * 24)
    if off + len > file_size or off > file_size then
      self:close()
      return nil, "bad section"
    end
    self.sections[type] = { off = off, len = len }
  end

  local required = {
    SEC_CP2ID, SEC_ID2CP, SEC_HOT, SEC_COLD_IDX, SEC_LEAVES, SEC_ATOMS,
    SEC_COLD, SEC_POST, SEC_KEY_LOOKUP, SEC_TOKENS, SEC_PY, SEC_PY_CHAR,
    SEC_KEY_REC, SEC_LEAF_STRUCT,
  }
  for _, t in ipairs(required) do
    if not self.sections[t] then
      self:close()
      return nil, "missing section " .. t
    end
  end

  self.cp2id_off = self.sections[SEC_CP2ID].off
  self.id2cp_off = self.sections[SEC_ID2CP].off
  self.hot_off = self.sections[SEC_HOT].off
  self.cold_idx_off = self.sections[SEC_COLD_IDX].off
  self.leaves_off = self.sections[SEC_LEAVES].off
  self.atoms_off = self.sections[SEC_ATOMS].off
  self.cold_off = self.sections[SEC_COLD].off
  self.post_off = self.sections[SEC_POST].off
  self.key_lookup_off = self.sections[SEC_KEY_LOOKUP].off
  self.key_rec_off = self.sections[SEC_KEY_REC].off
  if self.sections[SEC_VAR_OFF] then
    self.var_mask_off = self.sections[SEC_VAR_OFF].off
    self.var_mask_words = (self.num_chars + 31) >> 5
    if self.sections[SEC_VAR_OFF].len < self.var_mask_words * 4 then
      self:close()
      return nil, "bad VAR_OFF section"
    end
    self.var_off_off = self.var_mask_off + self.var_mask_words * 4
  end
  if self.sections[SEC_VAR] then
    self.var_off_data = self.sections[SEC_VAR].off
  end
  if self.sections[SEC_TOK_CANON] then
    self.tok_canon_off = self.sections[SEC_TOK_CANON].off
  end
  if self.sections[SEC_ATOMIC_SET] then
    self.atomic_set_off = self.sections[SEC_ATOMIC_SET].off
  end
  self.leaf_struct_off = self.sections[SEC_LEAF_STRUCT].off
  self.leaf_struct_count = self:rd32(self.leaf_struct_off)
  if 4 + self.leaf_struct_count * 8 > self.sections[SEC_LEAF_STRUCT].len then
    self:close()
    return nil, "bad LEAF_STRUCT section"
  end

  self.hot_cache = {}
  self.hot_cache_n = 0
  self.literal_token_cache = {}
  self.cold_cache = {}
  self.cold_cache_n = 0
  self.leaves_cache = {}
  self.leaves_cache_n = 0
  self.atoms_cache = {}
  self.atoms_cache_n = 0
  self.variants_cache = {}
  self.term_words_cache = {}
  self.term_words_cache_n = 0

  self:parse_tokens()
  self:parse_py()
  if not self:parse_py_char() then
    self:close()
    return nil, "bad PY_CHAR section"
  end
  self:parse_key_recs()
  self:parse_atomic_set()
  self.custom_disabled_blocks = {}
  if custom_path and custom_path ~= "" then
    self:apply_custom_rules(custom_path)
  end
  return self
end

function Store:id_of_cp(cp)
  if cp == 0 or cp >= self.max_cp then return INVALID_ID end
  local v = self:rd32(self.cp2id_off + cp * 4)
  if v == 0 then return INVALID_ID end
  return v - 1
end

function Store:cp_of_id(id)
  if id >= self.num_chars then return 0 end
  return self:rd32(self.id2cp_off + id * 4)
end

function Store:hot_freq(id)
  if id >= self.num_chars then return 0 end
  local hb = self:ensure_hot_blob()
  return (string.unpack("<I4", hb, id * 16 + 1))
end

function Store:hot_block(id)
  if id >= self.num_chars then return 0 end
  local hb = self:ensure_hot_blob()
  return hb:byte(id * 16 + 8) or 0
end

function Store:hot(id)
  if id >= self.num_chars then
    return { freq = 0, char_token = NO_TOKEN, depth = 0,
             block = 0, leaf_off = 0, atom_off = 0 }
  end
  local hit = self.hot_cache[id]
  if hit then return hit end
  local hb = self:ensure_hot_blob()
  local freq, char_token, depth, block, leaf_off, atom_off =
      string.unpack("<I4I2I1I1I4I4", hb, id * 16 + 1)
  local rec = { freq = freq, char_token = char_token,
                depth = depth, block = block,
                leaf_off = leaf_off, atom_off = atom_off }
  if self.hot_cache_n >= 1024 then
    self.hot_cache = {}
    self.hot_cache_n = 0
  end
  self.hot_cache_n = self.hot_cache_n + 1
  self.hot_cache[id] = rec
  return rec
end

function Store:cold_idx(id)
  return self:rd32(self.cold_idx_off + id * 4)
end

function Store:cold(id)
  if id >= self.num_chars then return "", "" end
  local hit = self.cold_cache[id]
  if hit then return hit[1], hit[2] end
  local cold_off = self:cold_idx(id)
  local p = self.cold_off + cold_off
  local py_len = self:rd16(p)
  local py = py_len > 0 and self:read_slice(p + 2, py_len) or ""
  p = p + 2 + py_len
  local ids_len = self:rd16(p)
  local ids = ids_len > 0 and self:read_slice(p + 2, ids_len) or ""
  if self.cold_cache_n >= 512 then
    self.cold_cache = {}
    self.cold_cache_n = 0
  end
  self.cold_cache_n = self.cold_cache_n + 1
  self.cold_cache[id] = { py, ids }
  return py, ids
end

function Store:leaves(id)
  if id >= self.num_chars then return {} end
  local hit = self.leaves_cache[id]
  if hit then return hit end
  local hb = self:ensure_hot_blob()
  local leaf_off = string.unpack("<I4", hb, id * 16 + 9)
  local out = unpack_blob_tokens(self:ensure_leaves_blob(), leaf_off)
  if self.leaves_cache_n >= 2048 then
    self.leaves_cache = {}
    self.leaves_cache_n = 0
  end
  self.leaves_cache_n = self.leaves_cache_n + 1
  self.leaves_cache[id] = out
  return out
end

function Store:lookup_leaf_structure(tokens)
  local out = {}
  if not tokens or #tokens == 0 then return out end
  local want = {}
  for i = 1, #tokens do want[i] = self:canon_token(tokens[i]) end
  table.sort(want)
  local hash = leaf_struct_hash(want)
  local lsb = self:ensure_leaf_struct_blob()
  local lo, hi = 0, self.leaf_struct_count
  while lo < hi do
    local mid = lo + (hi - lo) // 2
    local h = rd32(lsb, 4 + mid * 8)
    if h < hash then lo = mid + 1 else hi = mid end
  end
  local got = {}
  local want_n = #want
  for i = lo, self.leaf_struct_count - 1 do
    local base = 4 + i * 8
    if rd32(lsb, base) ~= hash then break end
    local id = rd32(lsb, base + 4)
    local lv = self:leaves(id)
    if #lv == want_n then
      for j = 1, want_n do got[j] = self:canon_token(lv[j]) end
      table.sort(got)
      local same = true
      for j = 1, want_n do
        if got[j] ~= want[j] then same = false; break end
      end
      if same then out[#out + 1] = id end
    end
  end
  return out
end

function Store:atomics(id)
  if id >= self.num_chars then return {} end
  local hit = self.atoms_cache[id]
  if hit then return hit end
  local hb = self:ensure_hot_blob()
  local atom_off = string.unpack("<I4", hb, id * 16 + 13)
  local out = unpack_blob_tokens(self:ensure_atoms_blob(), atom_off)
  if self.atoms_cache_n >= 2048 then
    self.atoms_cache = {}
    self.atoms_cache_n = 0
  end
  self.atoms_cache_n = self.atoms_cache_n + 1
  self.atoms_cache[id] = out
  return out
end

function Store:parse_tokens()
  local sec = self.sections[SEC_TOKENS]
  local buf = self:read_slice(sec.off, sec.len)
  local p = 0
  local endp = #buf
  if p + 2 > endp then return false end
  local n = rd16(buf, p)
  p = p + 2
  self.num_tokens = n
  self.token_str = {}
  self.token_cp = {}
  self.token_index = {}
  for t = 0, n - 1 do
    if p + 2 > endp then return false end
    local len = rd16(buf, p)
    p = p + 2
    if p + len + 4 > endp then return false end
    local s = buf:sub(p + 1, p + len)
    p = p + len
    local cp = rd32(buf, p)
    p = p + 4
    self.token_str[t] = s
    self.token_cp[t] = cp
    self.token_index[s] = t
  end
  if self.sections[SEC_TOK_CANON] then
    local csec = self.sections[SEC_TOK_CANON]
    local cbuf = self:read_slice(csec.off, csec.len)
    self.tok_canon = {}
    for t = 0, n - 1 do
      local c = rd16(cbuf, t * 2)
      if c ~= t then self.tok_canon[t] = c end
    end
  end
  return true
end

function Store:parse_py()
  local sec = self.sections[SEC_PY]
  local buf = self:read_slice(sec.off, sec.len)
  local p = 0
  local endp = #buf
  if p + 2 > endp then return false end
  local np = rd16(buf, p)
  p = p + 2
  self.py_map = {}
  self.valid_pinyins = {}
  for _ = 1, np do
    if p + 2 > endp then return false end
    local len = rd16(buf, p)
    p = p + 2
    if p + len + 2 > endp then return false end
    local py = buf:sub(p + 1, p + len)
    p = p + len
    local m = rd16(buf, p)
    p = p + 2
    local ids = {}
    for j = 1, m do
      ids[j] = rd16(buf, p)
      p = p + 2
    end
    self.py_map[py] = ids
    self.valid_pinyins[py] = true
  end
  return true
end

function Store:parse_py_char()
  local sec = self.sections[SEC_PY_CHAR]
  local buf = self:read_slice(sec.off, sec.len)
  local p = 0
  local endp = #buf
  if p + 2 > endp then return false end
  local np = rd16(buf, p)
  p = p + 2
  self.py_char_index = {}
  self.py_char_cache = {}
  self.has_py_char = np > 0
  for _ = 1, np do
    if p + 2 > endp then return false end
    local len = rd16(buf, p)
    p = p + 2
    if p + len + 2 > endp then return false end
    local py = buf:sub(p + 1, p + len)
    p = p + len
    local m = rd16(buf, p)
    p = p + 2
    if p + m * 4 > endp then return false end
    self.py_char_index[py] = { off = sec.off + p, cnt = m }
    p = p + m * 4
  end
  return true
end

function Store:py_chars(py)
  local hit = self.py_char_cache[py]
  if hit then return hit end
  local idx = self.py_char_index and self.py_char_index[py]
  if not idx then return nil end
  local ids = self:decode_u32_array(idx.off, idx.cnt)
  self.py_char_cache[py] = ids
  return ids
end

-- PY_CHAR 每个拼音列表已按 (-freq, id) 预排；只需要前 limit 项时避免解码尾部条目。
function Store:py_chars_top(py, limit)
  if not limit or limit <= 0 then return self:py_chars(py) end
  local hit = self.py_char_cache[py]
  if hit then return hit end
  local idx = self.py_char_index and self.py_char_index[py]
  if not idx then return nil end
  if idx.cnt <= limit then return self:py_chars(py) end
  return self:decode_u32_array(idx.off, limit)
end

function Store:parse_key_recs()
  self.key_recs = {}
  self.num_key_recs = self.sections[SEC_KEY_REC].len // 20
end

function Store:parse_atomic_set()
  self.atomic_tokens = {}
  if not self.atomic_set_off then return end
  local sec = self.sections[SEC_ATOMIC_SET]
  local buf = self:read_slice(sec.off, sec.len)
  local p = 0
  local endp = #buf
  if p + 2 > endp then return end
  local n = rd16(buf, p)
  p = p + 2
  if p + n * 2 > endp then return end
  for _ = 1, n do
    self.atomic_tokens[rd16(buf, p)] = true
    p = p + 2
  end
end

function Store:token_str_of(t)
  return self.token_str[t] or ""
end

function Store:token_cp_of(t)
  return self.token_cp[t] or 0
end

function Store:canon_token(t)
  if self.tok_canon and self.tok_canon[t] ~= nil then return self.tok_canon[t] end
  return t
end

function Store:find_token(s)
  return self.token_index[s]
end

function Store:resolve_term(s)
  local t = self:find_token(s)
  if t ~= nil then return t end
  local c = canon(s)
  if c ~= s then return self:find_token(c) end
  return nil
end

function Store:is_atomic_token(t)
  return self.atomic_tokens[t] == true
end

function Store:find_key_by_token(token, mult)
  if token >= self.num_tokens then return nil end
  local b, e = self:unpack_at("<I4I4", self.key_lookup_off + token * 4, 8)
  if e > self.num_key_recs then e = self.num_key_recs end
  for i = b, e - 1 do
    local rec = self.key_recs[i]
    if not rec then
      local m, kind, _, head_off, head_cnt, full_off, full_cnt =
          self:unpack_at("<I1I1I2I4I4I4I4", self.key_rec_off + i * 20, 20)
      rec = { mult = m, kind = kind, head_off = head_off,
              head_cnt = head_cnt, full_off = full_off,
              full_cnt = full_cnt }
      self.key_recs[i] = rec
    end
    if rec.mult == mult then return rec end
  end
  return nil
end

function Store:find_key(k)
  if k == "" then return nil end
  local mult = 1
  local base = k
  local star = k:find("*", 1, true)
  if star and star < #k then
    local suffix = k:sub(star + 1)
    if suffix:match("^%d+$") then
      local m = tonumber(suffix)
      if m and m > 1 then
        mult = m
        base = k:sub(1, star - 1)
      end
    end
  end
  local token = self:find_token(base)
  if token == nil then return nil end
  return self:find_key_by_token(token, mult)
end

function Store:has_key(k)
  return self:find_key(k) ~= nil
end

function Store:head_ids(entry, count)
  local n = count or entry.head_cnt
  if n == 0 then return {} end
  local slice = self:read_slice(self.post_off + entry.head_off, n * 4)
  if n <= 256 then
    local values = { string.unpack(array_format(U32_ARRAY_FORMAT, n, "I4"),
                                   slice, 1) }
    values[n + 1] = nil
    return values
  end
  local out = {}
  local pos, rem, k = 0, n, 0
  while rem > 0 do
    local batch = rem < 256 and rem or 256
    local vals = { string.unpack(array_format(U32_ARRAY_FORMAT, batch, "I4"),
                                 slice, pos + 1) }
    for i = 1, batch do
      k = k + 1
      out[k] = vals[i]
    end
    pos = pos + batch * 4
    rem = rem - batch
  end
  return out
end

function Store:get_words(entry)
  local w = entry._words
  if w then return w end
  w = {}
  local words_count = (self.num_chars + 63) >> 6
  local slice = self:read_slice(self.post_off + entry.full_off, words_count * 8)
  local pos = 0
  local remaining = words_count
  local idx = 0
  local chunk = 256
  while remaining > 0 do
    local n = remaining < chunk and remaining or chunk
    local values = { string.unpack(array_format(U64_ARRAY_FORMAT, n, "I8"),
                                   slice, pos + 1) }
    for i = 1, n do
      idx = idx + 1
      w[idx] = values[i]
    end
    pos = pos + n * 8
    remaining = remaining - n
  end
  entry._words = w
  return w
end

function Store:full_contains(entry, id)
  if entry.kind == 0 then
    local lo, hi = 0, entry.full_cnt - 1
    local base = self.post_off + entry.full_off
    while lo <= hi do
      local mid = (lo + hi) // 2
      local v = self:rd32(base + mid * 4)
      if v == id then return true end
      if v < id then lo = mid + 1 else hi = mid - 1 end
    end
    return false
  end
  local w = entry._words
  if w then
    local word = w[(id >> 6) + 1]
    return word ~= nil and ((word >> (id & 63)) & 1) ~= 0
  end
  local base = self.post_off + entry.full_off
  local word = self:rd64(base + (id >> 6) * 8)
  return ((word >> (id & 63)) & 1) ~= 0
end

function Store:for_each_full(entry, f)
  if entry.kind == 0 then
    local base = self.post_off + entry.full_off
    local slice = self:read_slice(base, entry.full_cnt * 4)
    local remaining = entry.full_cnt
    local pos = 0
    local chunk = 256
    while remaining > 0 do
      local n = remaining < chunk and remaining or chunk
      local values = { string.unpack(array_format(U32_ARRAY_FORMAT, n, "I4"),
                                     slice, pos + 1) }
      for i = 1, n do
        if f(values[i]) == false then return end
      end
      pos = pos + n * 4
      remaining = remaining - n
    end
  else
    local words_arr = self:get_words(entry)
    local words = #words_arr
    local num_chars = self.num_chars
    for w = 0, words - 1 do
      local word = words_arr[w + 1]
      if word ~= 0 then
        local base_id = w * 64
        while word ~= 0 do
          local lsb = word & -word
          local id = base_id + ctz64(lsb)
          if id >= num_chars then break end
          if f(id) == false then return end
          word = word ~ lsb
        end
      end
    end
  end
end

function Store:fold_entries_words(entries, cache_key)
  if #entries == 1 and entries[1].kind == 1 then
    return self:get_words(entries[1])
  end
  local cache = self.term_words_cache
  if cache_key and cache then
    local hit = cache[cache_key]
    if hit then return hit end
  end
  local words_count = (self.num_chars + 63) >> 6
  local w = {}
  local first_bmp = true
  for i = 1, #entries do
    local e = entries[i]
    if e.kind == 1 then
      local ew = self:get_words(e)
      if first_bmp then
        for idx = 1, words_count do w[idx] = ew[idx] end
        first_bmp = false
      else
        for idx = 1, words_count do w[idx] = w[idx] | ew[idx] end
      end
    end
  end
  if first_bmp then
    for idx = 1, words_count do w[idx] = 0 end
  end
  for i = 1, #entries do
    local e = entries[i]
    if e.kind == 0 and e.full_cnt > 0 then
      local slice = self:read_slice(self.post_off + e.full_off, e.full_cnt * 4)
      local remaining = e.full_cnt
      local pos = 0
      while remaining > 0 do
        local n = remaining < 256 and remaining or 256
        local values = { string.unpack(array_format(U32_ARRAY_FORMAT, n, "I4"),
                                       slice, pos + 1) }
        for k = 1, n do
          local id = values[k]
          local wi = (id >> 6) + 1
          w[wi] = w[wi] | (1 << (id & 63))
        end
        pos = pos + n * 4
        remaining = remaining - n
      end
    end
  end
  if cache_key and cache then
    if self.term_words_cache_n >= 128 then
      self.term_words_cache = {}
      cache = self.term_words_cache
      self.term_words_cache_n = 0
    end
    self.term_words_cache_n = self.term_words_cache_n + 1
    cache[cache_key] = w
  end
  return w
end

function Store:variants(id)
  if id >= self.num_chars or not self.var_mask_off then return {} end
  local hit = self.variants_cache[id]
  if hit then return hit end
  local word = id >> 5
  local bit = id & 31
  local w = self:rd32(self.var_mask_off + word * 4)
  if (w & (1 << bit)) == 0 then
    self.variants_cache[id] = {}
    return self.variants_cache[id]
  end
  local rank = 0
  if word > 0 then
    local mbuf = self:read_slice(self.var_mask_off, word * 4)
    for i = 0, word - 1 do
      rank = rank + popcount32(rd32(mbuf, i * 4))
    end
  end
  if bit > 0 then
    rank = rank + popcount32(w & ((1 << bit) - 1))
  end
  local off = self:rd32(self.var_off_off + rank * 4)
  local p = self.var_off_data + off
  local n = self:rd16(p)
  local out = {}
  if n > 0 then
    local slice = self:read_slice(p + 2, n * 4)
    for i = 1, n do
      out[i] = rd32(slice, (i - 1) * 4)
    end
  end
  self.variants_cache[id] = out
  return out
end

local function remove_token_from_list(list, token)
  for i = #list, 1, -1 do
    if list[i] == token then table.remove(list, i) end
  end
end

function Store:apply_custom_rules(path)
  local f = io.open(path, "r")
  if not f then return end

  local function add_token_pair(list, comp)
    local t = self:find_token(comp)
    if t ~= nil then
      local found = false
      for _, v in ipairs(list) do if v == t then found = true; break end end
      if not found then list[#list + 1] = t end
    end
    local c = canon(comp)
    if c ~= comp then
      t = self:find_token(c)
      if t ~= nil then
        local found = false
        for _, v in ipairs(list) do if v == t then found = true; break end end
        if not found then list[#list + 1] = t end
      end
    end
  end

  local function remove_token_pair(list, comp)
    local t = self:find_token(comp)
    if t ~= nil then remove_token_from_list(list, t) end
    local c = canon(comp)
    if c ~= comp then
      t = self:find_token(c)
      if t ~= nil then remove_token_from_list(list, t) end
    end
  end

  for raw_line in f:lines() do
    local line = raw_line
    local hash = line:find("#", 1, true)
    if hash then line = line:sub(1, hash - 1) end
    line = trim(line)
    if line ~= "" then
      local tokens = {}
      for tok in line:gmatch("%S+") do tokens[#tokens + 1] = tok end
      if #tokens >= 2 and
         (tokens[1] == "-block" or tokens[1] == "-区" or tokens[1] == "-分区") then
        for k = 2, #tokens do
          local b = BLOCK_ALIAS_MAP[to_lower_ascii(tokens[k])]
          if b ~= nil then self.custom_disabled_blocks[b] = true end
        end
      elseif #tokens == 1 and tokens[1]:sub(1, 1) == "-" then
        local del_py = to_lower_ascii(tokens[1]:sub(2))
        self.py_map[del_py] = nil
        self.valid_pinyins[del_py] = nil
      elseif #tokens >= 2 then
        local comp = tokens[1]
        local has_del = false
        local has_override = false
        for k = 2, #tokens do
          local tok = tokens[k]
          if tok:sub(1, 1) == "-" then has_del = true
          elseif tok:sub(1, 1) == "=" then has_override = true end
        end
        if has_del then
          for k = 2, #tokens do
            local tok = tokens[k]
            if tok:sub(1, 1) == "-" then
              local del_py = to_lower_ascii(tok:sub(2))
              local list = self.py_map[del_py]
              if list then
                remove_token_pair(list, comp)
                if #list == 0 then self.py_map[del_py] = nil end
              end
            end
          end
        elseif has_override then
          local keys = {}
          for py in pairs(self.py_map) do keys[#keys + 1] = py end
          for _, py in ipairs(keys) do
            remove_token_pair(self.py_map[py], comp)
          end
          for k = 2, #tokens do
            local tok = tokens[k]
            local py = tok:sub(1, 1) == "=" and tok:sub(2) or tok
            py = to_lower_ascii(py)
            if py ~= "" then
              self.py_map[py] = self.py_map[py] or {}
              add_token_pair(self.py_map[py], comp)
              self.valid_pinyins[py] = true
            end
          end
        else
          for k = 2, #tokens do
            local py = to_lower_ascii(tokens[k])
            if py ~= "" then
              self.py_map[py] = self.py_map[py] or {}
              add_token_pair(self.py_map[py], comp)
              self.valid_pinyins[py] = true
            end
          end
        end
      end
    end
  end
  f:close()
end

local store_instance = nil

local function ensure_store(config)
  local data = resolve_data_path(config.data_path)
  local custom = ""
  if config.custom_path and config.custom_path ~= "" then
    custom = resolve_data_path(config.custom_path)
  end
  if store_instance and store_instance.path == data
     and (store_instance.custom_path or "") == custom then
    local s = store_instance
    for b in pairs(s.custom_disabled_blocks) do
      config.disabled_blocks[b] = true
      config.disabled_blocks_enabled = true
    end
    return s
  end
  local s, err = Store.load(data, custom)
  if not s then
    log_error("ids_reverse: cannot load data file: '" .. data .. "': " ..
              tostring(err))
    return nil
  end
  if store_instance and store_instance.close then
    store_instance:close()
  end
  store_instance = s
  for b in pairs(s.custom_disabled_blocks) do
    config.disabled_blocks[b] = true
    config.disabled_blocks_enabled = true
  end
  return s
end

local function has_separator(s)
  return s:find("['/._ \t\r\n]") ~= nil
end

local function split_separator(s)
  local parts = {}
  for part in s:gmatch("[^'/%._ \t\r\n]+") do parts[#parts + 1] = part end
  return parts
end

local build_codec
local get_codec
do
  -- ---------------------------------------------------------------------------
  -- 输入编码：Rime 拼写代数（spelling algebra）
  --
  -- `ids_reverse/algebra` 中的规则方向是「标准拼音 → 输入码」。这里与 Rime
  -- 构建 prism 的方式一致：先把规则应用到无调全拼音节表，得到「输入码 →
  -- 标准拼音」映射，再在映射上做切分与查询。
  -- ---------------------------------------------------------------------------

  local SPELL_NORMAL = 0
  local SPELL_FUZZY = 1
  local SPELL_ABBREV = 2
  local SPELL_COMPLETION = 3
  local SPELL_AMBIGUOUS = 4
  local SPELL_PENALTY = -0.6931471805599453   -- log(0.5)
  local SPELL_CORRECTION_PENALTY = -4.605170185988091  -- log(0.01)

  local function utf8_codepoints(s)
    local out = {}
    for _, cp in utf8.codes(s) do out[#out + 1] = cp end
    return out
  end

  -- --- 极简 Boost.Regex 子集 -------------------------------------------------
  -- 支持：^ $ . [...] [^...] 转义 捕获组 (?:...) | * + ? {n,m} 以及 $1..$9/$&。

  local function compile_pattern(pat)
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
          items[#items + 1] = { e:byte(), e:byte() }
        else
          advance()
          if at() == "-" and pos + 1 <= #pat
             and pat:sub(pos + 1, pos + 1) ~= "]" then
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

  local function regex_replace(ast, repl, subject)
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

  local function regex_full(ast, subject)
    return match_at(ast, subject, 1, true) ~= nil
  end

  -- --- 拼写代数规则 ----------------------------------------------------------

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

  local function compile_rule(formula)
    local sep = formula:find("[^a-z]")
    if not sep then return nil end
    local parts = split_formula(formula, formula:sub(sep, sep))
    local op = parts[1]
    if op == "xlit" then
      if #parts < 3 then return nil end
      local map = {}
      local str_map = {}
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
      local cps = utf8_codepoints(parts[2])
      for i, cp in ipairs(cps) do order[cp] = i end
      return { kind = "reorder", order = order,
               dedup = parts[3] == "dedup",
               addition = true, deletion = true }
    elseif op == "erase" then
      if #parts < 2 or parts[2] == "" then return nil end
      return { kind = "regex", ast = compile_pattern(parts[2]), repl = "",
               addition = false, deletion = true, erase = true }
    elseif op == "xform" or op == "derive" or op == "fuzz" or op == "abbrev" then
      if #parts < 3 or parts[2] == "" then return nil end
      local kind = "regex"
      local typ = SPELL_NORMAL
      local cred = 0
      local addition, deletion = true, true
      if op == "derive" or op == "fuzz" or op == "abbrev" then
        deletion = false
      end
      if op == "fuzz" then
        typ, cred = SPELL_FUZZY, SPELL_PENALTY
      elseif op == "abbrev" then
        typ, cred = SPELL_ABBREV, SPELL_PENALTY
      elseif op == "derive" and parts[4] == "fuzz" then
        typ, cred = SPELL_FUZZY, SPELL_PENALTY
      elseif op == "derive" and parts[4] == "abbrev" then
        typ, cred = SPELL_ABBREV, SPELL_PENALTY
      elseif op == "derive" and parts[4] == "correction" then
        cred = SPELL_CORRECTION_PENALTY
      end
      local fast_kind, fast_pat, fast_repl, fast_set
      local pat, repl = parts[2], parts[3]
      local p_pref = pat:match("^%^([a-zA-Z]+)$")
      if p_pref and not repl:find("[%$%%]") then
        fast_kind, fast_pat, fast_repl = "prefix", p_pref, repl
      else
        local p_suf = pat:match("^([a-zA-Z]+)%$$")
        if p_suf and not repl:find("[%$%%]") then
          fast_kind, fast_pat, fast_repl = "suffix", p_suf, repl
        else
          local p_csuf = pat:match("^%(%.%)([a-zA-Z]+)%$$")
          local r_csuf = p_csuf and repl:match("^%$1(.*)$")
          if p_csuf and r_csuf and not r_csuf:find("[%$%%]") then
            fast_kind, fast_pat, fast_repl = "c_suffix", p_csuf, r_csuf
          else
            local p_cls, p_cls_suf = pat:match("^%[([a-zA-Z]+)%]([a-zA-Z]+)%$$")
            if p_cls and p_cls_suf and not repl:find("[%$%%]") then
              fast_set = {}
              for idx = 1, #p_cls do fast_set[p_cls:byte(idx)] = true end
              fast_kind, fast_pat, fast_repl = "cls_suffix", p_cls_suf, repl
            else
              local pc_cls, pc_suf = pat:match("^%(%[([a-zA-Z]+)%]%)([a-zA-Z]+)%$$")
              local pc_repl = pc_cls and repl:match("^%$1(.*)$")
              if pc_cls and pc_suf and pc_repl and not pc_repl:find("[%$%%]") then
                fast_set = {}
                for idx = 1, #pc_cls do fast_set[pc_cls:byte(idx)] = true end
                fast_kind, fast_pat, fast_repl = "p_cls_suffix", pc_suf, pc_repl
              elseif pat:find("|", 1, true) and not repl:find("[%$%%]") then
                local alts = split_formula(pat, "|")
                local ok_alt = #alts >= 2
                local suf_list = {}
                for _, alt in ipairs(alts) do
                  local s = alt:match("^([a-zA-Z]+)%$$")
                  if not s then ok_alt = false; break end
                  suf_list[#suf_list + 1] = s
                end
                if ok_alt then
                  fast_kind, fast_set, fast_repl = "alt_suffix", suf_list, repl
                end
              else
                local z1, z2 = pat:match("^%^%(([a-zA-Z]+)%)%(([a-zA-Z]+)%)%?%$$")
                if z1 and z2 and repl == "$1$1$2" then
                  fast_set = {}
                  for idx = 1, #z1 do fast_set[z1:byte(idx)] = true end
                  fast_kind, fast_pat = "dup_opt_suf", z2
                else
                  local d1 = pat:match("^%^%(([a-zA-Z]+)%)%(%.%*%)%$$")
                  if d1 and repl == "$1$1$2" then
                    fast_set = {}
                    for idx = 1, #d1 do fast_set[d1:byte(idx)] = true end
                    fast_kind = "dup_rest"
                  end
                end
              end
            end
          end
        end
      end
      return { kind = kind, ast = fast_kind and nil or compile_pattern(parts[2]),
               repl = parts[3], fast_kind = fast_kind, fast_pat = fast_pat,
               fast_repl = fast_repl, fast_set = fast_set,
               type = typ, cred = cred, addition = addition,
               deletion = deletion }
    end
    return nil
  end

  local function apply_reorder(rule, key)
    local cps = utf8_codepoints(key)
    local counts = {}
    local group = {}
    local out = {}
    local changed = false

    local function flush()
      if #group == 0 then return end
      local keys = {}
      for cp in pairs(counts) do keys[#keys + 1] = cp end
      table.sort(keys, function(a, b) return rule.order[a] < rule.order[b] end)
      for _, cp in ipairs(keys) do
        local n = counts[cp]
        if rule.dedup then n = 1 end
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

  local function apply_rule_to_key(rule, key)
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
      if regex_full(rule.ast, key) then return "" end
      return nil
    else
      local out, changed = regex_replace(rule.ast, rule.repl, key)
      if not changed or out == key then return nil end
      return out
    end
  end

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
        if found.type == y.type then
          -- is_correction 合并不影响输入编码排序。
        elseif y.type < found.type then
          found.type = y.type
        end
        if y.cred > found.cred then found.cred = y.cred end
      end
    end
  end

  local ZERO_DELTA = { type = SPELL_NORMAL, cred = 0 }

  local function apply_projection(script, rules)
    for _, rule in ipairs(rules) do
      local temp = {}
      local shared = {}
      local rule_delta = { type = rule.type or SPELL_NORMAL, cred = rule.cred or 0 }
      local zero_delta = (rule_delta.type == SPELL_NORMAL and rule_delta.cred == 0)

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
        local newkey = apply_rule_to_key(rule, key)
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

  local Codec = {}
  Codec.__index = Codec

  function Codec:decode_exact(code)
    local list = self.entries[ascii_lower(code)]
    if not list then return {} end
    local out = {}
    for i, e in ipairs(list) do out[i] = e.str end
    return out
  end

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

  function Codec:normalize_term(term)
    local decoded = self:decode_exact(term)
    if #decoded > 0 then return decoded[1] end
    return term
  end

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

  function Codec:segment_chunk(chunk)
    local n = #chunk
    if n == 0 then return {} end

    -- 整段输入必须是「某个编码序列的前缀」，否则严格按代数拒绝。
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

  build_codec = function(store, rule_formulas)
    local rules = {}
    for _, formula in ipairs(rule_formulas or {}) do
      local rule = compile_rule(formula)
      if rule then
        rules[#rules + 1] = rule
      else
        print("ids_reverse: unsupported spelling algebra rule: " .. formula)
      end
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

    local codec = setmetatable({
      entries = entries,
      codes = codes,
      max_len = max_len,
      id = table.concat(rule_formulas or {}, "\30"),
    }, Codec)
    return codec
  end

  local codec_cache = {}
  get_codec = function(store, config)
    local rules = config and config.algebra or {}
    local key = table.concat(rules, "\30") .. "\31"
                .. tostring(store and store.num_chars or 0)
    local codec = codec_cache[key]
    if not codec then
      codec = build_codec(store, rules)
      codec.id = key
      codec_cache[key] = codec
    end
    return codec
  end

end

local seg_cache = {}
local prefix_cache = {}
local hybrid_cache = {}

local function cache_get(cache, key)
  return cache[key]
end

local function cache_put(cache, key, value, limit)
  local n = cache["\0n"] or 0
  if cache[key] == nil then n = n + 1 end
  if limit and n > limit then
    for k in pairs(cache) do
      if k ~= "\0n" then cache[k] = nil end
    end
    n = 1
  end
  cache["\0n"] = n
  cache[key] = value
end

local function clear_query_caches()
  for _, cache in ipairs({ seg_cache, prefix_cache, hybrid_cache }) do
    for k in pairs(cache) do cache[k] = nil end
  end
end

local function segment_alpha_string(store, chunk, codec)
  if chunk == "" then return {} end
  local key = codec.id .. ":" .. chunk
  local hit = cache_get(seg_cache, key)
  if hit then return hit end
  local result = codec:segment(chunk)
  cache_put(seg_cache, key, result, 2048)
  return result
end



local function disabled_cache_key(disabled)
  if not disabled or next(disabled) == nil then return "" end
  local ks = {}
  for b in pairs(disabled) do ks[#ks + 1] = b end
  table.sort(ks)
  return ":blk=" .. table.concat(ks, ",")
end


local function merge_exact_first(exact, broad)
  local exact_set, seen, merged = {}, {}, {}
  for _, id in ipairs(exact) do
    if not exact_set[id] then
      exact_set[id] = true
      seen[id] = true
      merged[#merged + 1] = id
    end
  end
  for _, id in ipairs(broad) do
    if not seen[id] then
      seen[id] = true
      merged[#merged + 1] = id
    end
  end
  return merged, exact_set
end

local function bitmap_intersect_words(store, term_words, disabled_blocks)
  local words_count = (store.num_chars + 63) >> 6
  local num_chars = store.num_chars
  local n_terms = #term_words
  local all_single = true
  for i = 1, n_terms do
    if #term_words[i] ~= 1 then all_single = false; break end
  end
  local result = {}
  local function emit_word(acc, w)
    local base_id = (w - 1) * 64
    while acc ~= 0 do
      local lsb = acc & -acc
      local id = base_id + ctz64(lsb)
      if id < num_chars then
        if not disabled_blocks or not disabled_blocks[store:hot_block(id)] then
          result[#result + 1] = id
        end
      end
      acc = acc ~ lsb
    end
  end

  if all_single then
    if n_terms == 2 then
      local w1, w2 = term_words[1][1], term_words[2][1]
      for w = 1, words_count do
        local acc = w1[w] & w2[w]
        if acc ~= 0 then emit_word(acc, w) end
      end
    elseif n_terms == 3 then
      local w1, w2, w3 = term_words[1][1], term_words[2][1], term_words[3][1]
      for w = 1, words_count do
        local acc = w1[w] & w2[w] & w3[w]
        if acc ~= 0 then emit_word(acc, w) end
      end
    else
      local s1 = term_words[1][1]
      for w = 1, words_count do
        local acc = s1[w]
        if acc ~= 0 then
          for i = 2, n_terms do
            acc = acc & term_words[i][1][w]
            if acc == 0 then break end
          end
          if acc ~= 0 then emit_word(acc, w) end
        end
      end
    end
    return result
  end

  for w = 1, words_count do
    local tw1 = term_words[1]
    local acc = tw1[1][w]
    for j = 2, #tw1 do acc = acc | tw1[j][w] end
    if acc ~= 0 then
      for i = 2, n_terms do
        local twi = term_words[i]
        local v = twi[1][w]
        for j = 2, #twi do v = v | twi[j][w] end
        acc = acc & v
        if acc == 0 then break end
      end
      if acc ~= 0 then emit_word(acc, w) end
    end
  end
  return result
end


-- ---------------------------------------------------------------------------
-- 混合检字：O 模式查询代数、分解、排序
-- ---------------------------------------------------------------------------

local function strip_space(s)
  return (s:gsub("[ \t\r\n]", ""))
end

local function normalize_component(store, raw, codec)
  local s = strip_space(raw)
  if s == "" then return s end
  local decoded = codec:decode_exact(s)
  if #decoded > 0 then return canon(decoded[1]) end
  return canon(s)
end

local ATOMIC_COMPONENTS = {
  ["木"] = true, ["氵"] = true, ["水"] = true, ["火"] = true, ["灬"] = true,
  ["土"] = true, ["金"] = true, ["钅"] = true, ["日"] = true, ["月"] = true,
  ["目"] = true, ["口"] = true, ["人"] = true, ["亻"] = true, ["手"] = true,
  ["扌"] = true, ["心"] = true, ["忄"] = true, ["女"] = true, ["子"] = true,
  ["艹"] = true, ["言"] = true, ["讠"] = true, ["石"] = true, ["田"] = true,
  ["山"] = true, ["刀"] = true, ["刂"] = true, ["力"] = true, ["又"] = true,
  ["十"] = true, ["大"] = true, ["小"] = true, ["工"] = true, ["弓"] = true,
  ["广"] = true, ["门"] = true, ["马"] = true, ["鸟"] = true, ["鱼"] = true,
  ["虫"] = true, ["犭"] = true, ["犬"] = true, ["辶"] = true, ["宀"] = true,
  ["冖"] = true, ["竹"] = true, ["⺮"] = true, ["米"] = true,
  ["糸"] = true, ["纟"] = true, ["车"] = true, ["足"] = true, ["⻊"] = true,
  ["雨"] = true, ["页"] = true, ["酉"] = true, ["贝"] = true, ["走"] = true,
  ["身"] = true, ["辰"] = true, ["阝"] = true,
  ["阜"] = true, ["方"] = true, ["斤"] = true, ["止"] = true, ["歹"] = true,
  ["毛"] = true, ["氏"] = true, ["气"] = true, ["白"] = true,
  ["皮"] = true, ["皿"] = true, ["矢"] = true, ["示"] = true, ["礻"] = true,
  ["禾"] = true, ["立"] = true, ["舟"] = true, ["艮"] = true,
  ["见"] = true, ["角"] = true, ["豆"] = true, ["豕"] = true,
  ["豸"] = true, ["赤"] = true, ["革"] = true, ["风"] = true,
  ["飞"] = true, ["饣"] = true, ["首"] = true,
  ["骨"] = true, ["鬼"] = true, ["鼎"] = true, ["鼓"] = true,
  ["鼠"] = true, ["鼻"] = true, ["齐"] = true, ["齿"] = true, ["龙"] = true,
  ["龟"] = true, ["几"] = true, ["八"] = true, ["巴"] = true, ["电"] = true,
  ["习"] = true,
  ["⺡"] = true, ["⺣"] = true, ["⺅"] = true, ["龵"] = true, ["⺖"] = true,
  ["⺾"] = true, ["⺬"] = true, ["⺭"] = true, ["⻐"] = true, ["⻠"] = true,
  ["⺰"] = true, ["⺲"] = true, ["⻌"] = true, ["⻖"] = true, ["⺩"] = true,
  ["⺙"] = true, ["⺹"] = true, ["⺫"] = true, ["⺉"] = true, ["⺶"] = true,
  ["㇒"] = true, ["㇐"] = true, ["㇑"] = true, ["㇔"] = true, ["㇏"] = true,
  ["㇀"] = true, ["乛"] = true, ["亅"] = true,
}

local function top_leaves_by_id(store, id, preserve_glyph)
  local leaves = {}
  if id == INVALID_ID then return leaves end
  local tokens = store:leaves(id)
  for _, t in ipairs(tokens) do
    local tt = preserve_glyph and t or store:canon_token(t)
    local s = store:token_str_of(tt)
    if s ~= "" then leaves[#leaves + 1] = s end
  end
  if #leaves == 0 then
    local cp = store:cp_of_id(id)
    if cp ~= 0 then
      local c = cp_to_utf8(cp)
      leaves[1] = preserve_glyph and c or canon(c)
    end
  end
  return leaves
end

local function top_leaves_of_component(store, comp, preserve_glyph)
  local chars = utf8_chars(comp)
  if #chars ~= 1 then
    return { preserve_glyph and comp or canon(comp) }
  end
  local cp = decode_next(comp, 0)
  local id = store:id_of_cp(cp)
  if id == INVALID_ID then
    return { preserve_glyph and comp or canon(comp) }
  end
  local leaves = top_leaves_by_id(store, id, preserve_glyph)
  if #leaves == 0 then
    leaves[1] = preserve_glyph and comp or canon(comp)
  end
  return leaves
end

local function atomic_decomposition(store, comp, cache, depth)
  local ch = canon(comp)
  local hit = cache[ch]
  if hit then return hit end
  if depth > 2 or ATOMIC_COMPONENTS[ch] then
    local r = { ch }
    cache[ch] = r
    return r
  end
  local leaves = top_leaves_of_component(store, ch)
  if #leaves <= 1 then
    local r = { ch }
    cache[ch] = r
    return r
  end
  local out = {}
  for _, leaf in ipairs(leaves) do
    if leaf == ch then
      out[#out + 1] = leaf
    else
      local sub = atomic_decomposition(store, leaf, cache, depth + 1)
      for _, x in ipairs(sub) do out[#out + 1] = x end
    end
  end
  cache[ch] = out
  return out
end

-- 原始字形分解节点：从 LEAVES 的原始 token 出发递归展开，保留每一层的
-- 原始字形，用于“原文精确匹配优先”的同分排序。缓存按 token + 深度保存。
local function collect_literal_token_nodes(store, token, cache, depth, out)
  local depth_cache = cache[depth]
  if not depth_cache then
    depth_cache = {}
    cache[depth] = depth_cache
  end
  local hit = depth_cache[token]
  if hit then
    for _, x in ipairs(hit) do out[#out + 1] = x end
    return
  end
  local nodes = { token }
  if depth <= 2 and not store:is_atomic_token(store:canon_token(token)) then
    local cp = store:token_cp_of(token)
    local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
    if id ~= INVALID_ID then
      local leaves = store:leaves(id)
      if #leaves > 1 then
        for _, child in ipairs(leaves) do
          if child ~= token then
            collect_literal_token_nodes(store, child, cache, depth + 1, nodes)
          end
        end
      end
    end
  end
  depth_cache[token] = nodes
  for _, x in ipairs(nodes) do out[#out + 1] = x end
end

local function literal_hits(store, id, q_counts, cache)
  local nodes = {}
  for _, token in ipairs(store:leaves(id)) do
    collect_literal_token_nodes(store, token, cache, 0, nodes)
  end
  local counts = {}
  for _, n in ipairs(nodes) do counts[n] = (counts[n] or 0) + 1 end
  local hits = 0
  for q, need in pairs(q_counts) do
    local have = counts[q] or 0
    hits = hits + math.min(need, have)
  end
  return hits
end

local function keys_for_term(store, term, count, codec, allow_prefix)
  local keys = {}
  local function add_token(t)
    local e = store:find_key_by_token(t, count)
    if not e and count > 1 then e = store:find_key_by_token(t, 1) end
    if e then keys[#keys + 1] = e end
  end
  local t = store:find_token(term)
  if t ~= nil then
    add_token(t)
    if #keys > 0 then return keys end
  end
  local pit = store.py_map[term]
  if pit then
    for _, token in ipairs(pit) do add_token(token) end
    if #keys > 0 then return keys end
  end
  local rt = store:resolve_term(term)
  if rt ~= nil then add_token(rt) end
  if #keys > 0 or not allow_prefix or not codec
     or not is_ascii_alpha_only(term) then
    return keys
  end
  -- I 模式前缀码：term 是编码前缀时，展开为所有读音以它开头的部件 token。
  local expanded = {}
  local pinyins = codec:decode_prefix(ascii_lower(term))
  for _, pinyin in ipairs(pinyins) do
    local tokens = store.py_map[pinyin]
    if tokens then
      for _, token in ipairs(tokens) do
        if not expanded[token] then
          expanded[token] = true
          add_token(token)
        end
      end
    end
  end
  return keys
end

local function intersect_postings(store, terms, counts, codec, allow_prefix)
  if #terms == 0 then return {} end
  local term_keys = {}
  local seed_index, seed_size = 1, math.maxinteger
  local max_entries = 0
  local has_bitmap = false
  for i, term in ipairs(terms) do
    local tk = { entries = {}, total = 0 }
    local seen_keys = {}
    for _, e in ipairs(keys_for_term(store, term, counts[i], codec,
                                     allow_prefix)) do
      if not seen_keys[e] then
        seen_keys[e] = true
        if e and e.full_cnt > 0 then
          tk.entries[#tk.entries + 1] = e
          tk.total = tk.total + e.full_cnt
          if e.kind == 1 then has_bitmap = true end
        end
      end
    end
    if #tk.entries == 0 then return {} end
    if #tk.entries > max_entries then max_entries = #tk.entries end
    term_keys[i] = tk
    if tk.total < seed_size then
      seed_size = tk.total
      seed_index = i
    end
  end

  local prefix_tag = (allow_prefix and codec)
      and ("P\1" .. codec.id .. "\1") or "E\1"
  local function term_words_for(i)
    local ck = prefix_tag .. terms[i] .. "\1" .. tostring(counts[i])
    return store:fold_entries_words(term_keys[i].entries, ck)
  end

  -- Seed 很大、含 bitmap 或多键扇出大时统一折叠为单字数组位图并按字求交。
  if seed_size > 64 then
    local term_words = {}
    for i = 1, #term_keys do
      term_words[i] = { term_words_for(i) }
    end
    return bitmap_intersect_words(store, term_words, nil)
  end

  -- Seed 极小但其它项扇出大/含位图时，折叠其它项后做 O(1) 位探测。
  if has_bitmap or max_entries > 4 then
    local other_words = {}
    for i = 1, #term_keys do
      if i ~= seed_index then
        other_words[#other_words + 1] = term_words_for(i)
      end
    end
    local result = {}
    local seed_seen = {}
    local need_dedup = #term_keys[seed_index].entries > 1
    local n_other = #other_words
    for _, se in ipairs(term_keys[seed_index].entries) do
      store:for_each_full(se, function(id)
        if need_dedup then
          if seed_seen[id] then return true end
          seed_seen[id] = true
        end
        local wi = (id >> 6) + 1
        local mask = 1 << (id & 63)
        for j = 1, n_other do
          if (other_words[j][wi] & mask) == 0 then return true end
        end
        result[#result + 1] = id
        return true
      end)
    end
    return result
  end

  local result = {}
  local seed_seen = {}
  local need_dedup = #term_keys[seed_index].entries > 1
  local cursor = {}
  local other_bufs = {}
  for i = 1, #term_keys do
    cursor[i] = {}
    other_bufs[i] = {}
    for j = 1, #term_keys[i].entries do
      cursor[i][j] = 0
      if i ~= seed_index then
        local other = term_keys[i].entries[j]
        if other.kind == 0 then
          other_bufs[i][j] = store:read_slice(store.post_off + other.full_off,
                                              other.full_cnt * 4)
        end
      end
    end
  end

  for _, se in ipairs(term_keys[seed_index].entries) do
    for i = 1, #term_keys do
      for j = 1, #cursor[i] do cursor[i][j] = 0 end
    end
    store:for_each_full(se, function(id)
      if need_dedup and seed_seen[id] then return true end
      if need_dedup then seed_seen[id] = true end
      for i = 1, #term_keys do
        if i ~= seed_index then
          local matched = false
          local entries = term_keys[i].entries
          for j = 1, #entries do
            local other = entries[j]
            local obuf = other_bufs[i][j]
            local p = cursor[i][j]
            while p < other.full_cnt
                  and rd32(obuf, p * 4) < id do
              p = p + 1
            end
            cursor[i][j] = p
            if p < other.full_cnt
               and rd32(obuf, p * 4) == id then
              matched = true
              break
            end
          end
          if not matched then return true end
        end
      end
      result[#result + 1] = id
      return true
    end)
  end
  return result
end

local function add_count(map, key)
  map[key] = (map[key] or 0) + 1
end

local function add_token_count(counts, token)
  for _, c in ipairs(counts) do
    if c.token == token then c.count = c.count + 1; return end
  end
  counts[#counts + 1] = { token = token, count = 1 }
end

local function token_count_of(counts, token)
  for _, c in ipairs(counts) do
    if c.token == token then return c.count end
  end
  return 0
end

local function build_query_atoms(store, normalized)
  local q = { norm = {}, counts = {}, seq = {} }
  for _, raw in ipairs(normalized) do
    local c = canon(raw)
    local t = store:resolve_term(c)
    if t == nil then return nil end
    local cp = store:token_cp_of(t)
    local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
    if id == INVALID_ID then return nil end
    q.norm[#q.norm + 1] = store:canon_token(t)
    local atoms = store:atomics(id)
    if #atoms == 0 then return nil end
    for _, atom in ipairs(atoms) do
      add_token_count(q.counts, atom)
      q.seq[#q.seq + 1] = atom
    end
  end
  if #q.seq == 0 then return nil end
  return q
end

local function score_hybrid_tokens(store, id, q)
  local leaves = store:leaves(id)
  local atoms = store:atomics(id)
  local n_atoms = #atoms
  local satisfied = true
  local missing_count = 0
  local matched_sum = 0
  local q_counts = q.counts
  for j = 1, #q_counts do
    local c = q_counts[j]
    local tok, req = c.token, c.count
    local avail = 0
    for i = 1, n_atoms do
      if atoms[i] == tok then avail = avail + 1 end
    end
    if avail < req then
      satisfied = false
      missing_count = missing_count + req - avail
      matched_sum = matched_sum + avail
    else
      matched_sum = matched_sum + req
    end
  end

  local extra_count = n_atoms - matched_sum

  local ordered_bonus = 0
  local q_norm = q.norm
  local n_norm = #q_norm
  local match_macro = #leaves == n_norm
  if match_macro then
    for i = 1, n_norm do
      if store:canon_token(leaves[i]) ~= q_norm[i] then
        match_macro = false
        break
      end
    end
  end
  local match_macro_rev = false
  if not match_macro and #leaves == n_norm then
    match_macro_rev = true
    for i = 1, n_norm do
      if store:canon_token(leaves[i]) ~= q_norm[n_norm - i + 1] then
        match_macro_rev = false
        break
      end
    end
  end
  if match_macro then
    ordered_bonus = 20000000
  elseif match_macro_rev then
    ordered_bonus = 10000000
  elseif #q.seq == n_atoms then
    local q_seq = q.seq
    local seq_match = true
    for i = 1, n_atoms do
      if q_seq[i] ~= atoms[i] then seq_match = false; break end
    end
    if seq_match then ordered_bonus = 15000000 end
  end

  local score
  if satisfied then
    if extra_count == 0 then
      score = 50000000 + ordered_bonus
    else
      score = 20000000 - extra_count * 500000 + ordered_bonus // 2
    end
  else
    score = -missing_count * 5000000 - extra_count * 500000
  end
  local block = store:hot_block(id)
  if block == 0 then score = score + 2000000
  elseif block == 1 then score = score + 1000000 end
  return score
end

local function score_hybrid_strings(store, id, normalized, user_atomics,
                                    user_atomic_seq, cache)
  local cp = store:cp_of_id(id)
  local ch = cp_to_utf8(cp)
  local cand_leaves = top_leaves_by_id(store, id)
  local cand_atomic_list = atomic_decomposition(store, ch, cache, 0)
  local cand_atomics = {}
  for _, a in ipairs(cand_atomic_list) do add_count(cand_atomics, a) end

  local satisfied = true
  local missing_count = 0
  for k, v in pairs(user_atomics) do
    local avail = cand_atomics[k] or 0
    if avail < v then
      satisfied = false
      missing_count = missing_count + v - avail
    end
  end
  local extra_count = 0
  for k, v in pairs(cand_atomics) do
    local req = user_atomics[k] or 0
    if v > req then extra_count = extra_count + v - req end
  end

  local ordered_bonus = 0
  local match_macro = #cand_leaves == #normalized
  if match_macro then
    for i = 1, #normalized do
      if cand_leaves[i] ~= normalized[i] then
        match_macro = false
        break
      end
    end
  end
  local match_macro_rev = false
  if not match_macro and #cand_leaves == #normalized then
    match_macro_rev = true
    local n = #normalized
    for i = 1, n do
      if cand_leaves[i] ~= normalized[n - i + 1] then
        match_macro_rev = false
        break
      end
    end
  end
  if match_macro then
    ordered_bonus = 20000000
  elseif match_macro_rev then
    ordered_bonus = 10000000
  elseif #user_atomic_seq == #cand_atomic_list then
    local seq_match = true
    for i = 1, #user_atomic_seq do
      if user_atomic_seq[i] ~= cand_atomic_list[i] then
        seq_match = false
        break
      end
    end
    if seq_match then ordered_bonus = 15000000 end
  end

  local score
  if satisfied then
    if extra_count == 0 then
      score = 50000000 + ordered_bonus
    else
      score = 20000000 - extra_count * 500000 + ordered_bonus // 2
    end
  else
    score = -missing_count * 5000000 - extra_count * 500000
  end
  local block = store:hot_block(id)
  if block == 0 then score = score + 2000000
  elseif block == 1 then score = score + 1000000 end
  return score
end

local function build_literal_query(store, raw, normalized)
  local counts, needed = {}, false
  for _, r in ipairs(raw or normalized) do
    for _, ch in ipairs(utf8_chars(r)) do
      if not is_ascii_alpha_only(ch) then
        local t = store:find_token(ch)
        if t ~= nil then counts[t] = (counts[t] or 0) + 1 end
        if CANON_EQUIV[ch] then needed = true end
      end
    end
  end
  return counts, needed
end

local function sort_hybrid_limit(store, cands, scores, lits, limit)
  local idx = {}
  local freqs = {}
  for i = 1, limit do
    idx[i] = i
    freqs[i] = store:hot_freq(cands[i])
  end
  table.sort(idx, function(a, b)
    if lits then
      local la, lb = lits[a], lits[b]
      if la ~= lb then return la > lb end
    end
    local sa, sb = scores[a], scores[b]
    if sa ~= sb then return sa > sb end
    local fa, fb = freqs[a], freqs[b]
    if fa ~= fb then return fa > fb end
    return a < b
  end)
  local out = {}
  for i = 1, limit do out[i] = cands[idx[i]] end
  for i = limit + 1, #cands do out[i] = cands[i] end
  return out
end

local function rank_hybrid_strings(store, cands, normalized, raw, exact_ids,
                                   ordered_exact_ids, score_limit)
  local user_atomics = {}
  local user_atomic_seq = {}
  local cache = {}
  local norm_input = {}
  for _, item in ipairs(normalized) do
    local c = canon(item)
    norm_input[#norm_input + 1] = c
    local atomics = atomic_decomposition(store, c, cache, 0)
    for _, a in ipairs(atomics) do
      add_count(user_atomics, a)
      user_atomic_seq[#user_atomic_seq + 1] = a
    end
  end

  local limit = math.min(#cands, score_limit or 500)
  local q_counts, needs_literal = build_literal_query(store, raw, normalized)
  local lit_cache = store.literal_token_cache
  local scores = {}
  local lits = needs_literal and {} or nil
  for i = 1, limit do
    local id = cands[i]
    local sc = score_hybrid_strings(store, id, norm_input, user_atomics,
                                    user_atomic_seq, cache)
    if ordered_exact_ids and ordered_exact_ids[id] then
      sc = boost_exact_order(sc)
    elseif exact_ids and exact_ids[id] then
      sc = boost_exact_structure(sc)
    end
    scores[i] = sc
    if lits then lits[i] = literal_hits(store, id, q_counts, lit_cache) end
  end
  return sort_hybrid_limit(store, cands, scores, lits, limit)
end

local function rank_hybrid(store, cands, normalized, raw, exact_ids,
                           ordered_exact_ids, score_limit)
  if #cands <= 1 or #normalized == 0 then return cands end
  local q = build_query_atoms(store, normalized)
  if not q then
    return rank_hybrid_strings(store, cands, normalized, raw, exact_ids,
                               ordered_exact_ids, score_limit)
  end
  local limit = math.min(#cands, score_limit or 500)
  local q_counts, needs_literal = build_literal_query(store, raw, normalized)
  local lit_cache = store.literal_token_cache
  local scores = {}
  local lits = needs_literal and {} or nil
  for i = 1, limit do
    local id = cands[i]
    local sc = score_hybrid_tokens(store, id, q)
    if ordered_exact_ids and ordered_exact_ids[id] then
      sc = boost_exact_order(sc)
    elseif exact_ids and exact_ids[id] then
      sc = boost_exact_structure(sc)
    end
    scores[i] = sc
    if lits then lits[i] = literal_hits(store, id, q_counts, lit_cache) end
  end
  return sort_hybrid_limit(store, cands, scores, lits, limit)
end

local function normalize_algebra_item(store, raw, codec)
  local s = strip_space(raw)
  if #utf8_chars(s) == 1 then return s end
  return normalize_component(store, s, codec)
end

local function subtract_character(store, base, neg, depth, from_leaf)
  local norm_base = canon(base)
  local norm_neg = canon(neg)
  if norm_base == norm_neg then return {} end
  local atomic = ATOMIC_COMPONENTS[base] == true
  if not atomic and from_leaf then atomic = ATOMIC_COMPONENTS[norm_base] == true end
  if depth > 3 or atomic then return nil end

  local leaves = top_leaves_of_component(store, base, true)
  if #leaves <= 1 and #leaves > 0 and canon(leaves[1]) == norm_base then
    return nil
  end

  for i = 1, #leaves do
    if canon(leaves[i]) == norm_neg then
      table.remove(leaves, i)
      return leaves
    end
  end

  local new_leaves = {}
  local sub_done = false
  for _, leaf in ipairs(leaves) do
    if not sub_done then
      local sub = subtract_character(store, leaf, norm_neg, depth + 1, true)
      if sub then
        for _, x in ipairs(sub) do new_leaves[#new_leaves + 1] = x end
        sub_done = true
      else
        new_leaves[#new_leaves + 1] = leaf
      end
    else
      new_leaves[#new_leaves + 1] = leaf
    end
  end
  if sub_done then return new_leaves end
  return nil
end

local function apply_single_subtraction(store, current, neg)
  for i = 1, #current do
    local sub = subtract_character(store, current[i], neg, 0, false)
    if sub then
      local out = {}
      for j = 1, i - 1 do out[#out + 1] = current[j] end
      for _, x in ipairs(sub) do out[#out + 1] = x end
      for j = i + 1, #current do out[#out + 1] = current[j] end
      return out
    end
  end
  for i = 1, #current do
    if canon(current[i]) == canon(neg) then
      local out = {}
      for j = 1, #current do
        if j ~= i then out[#out + 1] = current[j] end
      end
      return out
    end
  end
  return current
end

-- ---------------------------------------------------------------------------
-- 逆波兰后缀表达式求值
-- ---------------------------------------------------------------------------

local function is_operand_separator(c)
  return c == "'" or c == " " or c == "\t" or c == "\r" or c == "\n"
         or c == "." or c == "_"
end

local function clean_operand_text(s)
  local out = {}
  for i = 1, #s do
    local c = s:sub(i, i)
    if not is_operand_separator(c) then out[#out + 1] = c end
  end
  return table.concat(out)
end

local evaluate_rpn_layers

-- 把一个状态层展开成一个操作数：ASCII 编码归一化为单个部件；汉字串按字符
-- 拆分为同一操作数的多个部件；若层内自带后缀运算符，则递归按 RPN 求值。
local function expand_rpn_operand(store, raw, codec)
  local s = clean_operand_text(strip_space(raw))
  if s == "" then return nil end

  if is_ascii_alpha_only(s) then
    local item = normalize_algebra_item(store, s, codec)
    if item == "" then return nil end
    return { components = { item }, excludes = {}, has_sub = false,
             plus_after_sub = false }
  end

  local tokens, has_operator = {}, false
  local pos = 0
  while pos < #s do
    local c = s:sub(pos + 1, pos + 1)
    if c == "+" or c == "-" or c == "!" then
      tokens[#tokens + 1] = c
      has_operator = true
      pos = pos + 1
    else
      local b = s:byte(pos + 1)
      if not b or b < 0x80 then return nil end
      local start = pos
      local cp
      cp, pos = decode_next(s, pos)
      if cp == 0 or pos == start then return nil end
      tokens[#tokens + 1] = s:sub(start + 1, pos)
    end
  end
  if #tokens == 0 then return nil end
  if not has_operator then
    return { components = tokens, excludes = {}, has_sub = false,
             plus_after_sub = false }
  end

  local comps, ex, pure_sub, has_sub = evaluate_rpn_layers(store, tokens, codec)
  if not comps then return nil end
  return {
    components = comps,
    excludes = ex,
    has_sub = has_sub,
    plus_after_sub = has_sub and not pure_sub,
  }
end

-- 逆波兰后缀求值。返回 components, excludes, pure_sub, has_sub；
-- 运算符栈不足或操作数非法时返回 nil。
function evaluate_rpn_layers(store, components, codec)
  local stack = {}
  local excludes = {}

  for _, token in ipairs(components) do
    if token == "+" or token == "-" then
      if #stack < 2 then return nil end
      local b = table.remove(stack)
      local a = table.remove(stack)
      if token == "+" then
        if a.has_sub or b.has_sub then a.plus_after_sub = true end
        a.has_sub = a.has_sub or b.has_sub
        a.plus_after_sub = a.plus_after_sub or b.plus_after_sub
        for _, c in ipairs(b.components) do
          a.components[#a.components + 1] = c
        end
        for _, e in ipairs(b.excludes) do
          a.excludes[#a.excludes + 1] = e
        end
      else
        for _, item in ipairs(b.components) do
          a.components = apply_single_subtraction(store, a.components, item)
        end
        a.has_sub = true
        a.plus_after_sub = a.plus_after_sub or b.plus_after_sub
        for _, e in ipairs(b.excludes) do
          a.excludes[#a.excludes + 1] = e
        end
      end
      stack[#stack + 1] = a
    elseif token == "!" then
      if #stack == 0 then return nil end
      local value = table.remove(stack)
      for _, c in ipairs(value.components) do
        excludes[#excludes + 1] = c
      end
      for _, e in ipairs(value.excludes) do
        excludes[#excludes + 1] = e
      end
    else
      local value = expand_rpn_operand(store, token, codec)
      if not value then return nil end
      stack[#stack + 1] = value
    end
  end

  local result_has_sub = false
  local result_plus_after_sub = false
  local result_components = {}
  for _, value in ipairs(stack) do
    for _, e in ipairs(value.excludes) do
      excludes[#excludes + 1] = e
    end
    result_has_sub = result_has_sub or value.has_sub
    result_plus_after_sub = result_plus_after_sub or value.plus_after_sub
  end

  -- 结尾是减法且栈内仍有多个操作数时，候选显示栈顶（刚算出的差值），
  -- 而不是把互不相容的栈值按“同时包含”求交导致候选为空。
  local pure_sub
  local last_is_sub = #components > 0 and components[#components] == "-"
  if last_is_sub and #stack > 1 then
    local top = stack[#stack]
    result_components = top.components
    result_has_sub = top.has_sub
    pure_sub = top.has_sub and not top.plus_after_sub
  else
    for _, value in ipairs(stack) do
      for _, c in ipairs(value.components) do
        result_components[#result_components + 1] = c
      end
    end
    pure_sub = #stack == 1 and result_has_sub
               and not result_plus_after_sub
  end
  return result_components, excludes, pure_sub, result_has_sub
end

local function pure_subtraction_results(store, components)
  local results = {}
  local seen_comp, seen_id = {}, {}
  for _, c in ipairs(components) do
    local key = canon(c)
    if not seen_comp[key] then
      seen_comp[key] = true
      if #utf8_chars(c) == 1 then
        local cp = decode_next(c, 0)
        local id = store:id_of_cp(cp)
        if id == INVALID_ID then
          local canonical = canon(c)
          if canonical ~= c then
            cp = decode_next(canonical, 0)
            id = store:id_of_cp(cp)
          end
        end
        if id ~= INVALID_ID and not seen_id[id] then
          seen_id[id] = true
          results[#results + 1] = id
        end
      end
    end
  end
  return results
end

local function build_exclude_entries(store, excludes, codec)
  local out = { postings = {}, self_ids = {} }
  local seen_keys, seen_ids = {}, {}
  local function add_id(id)
    if id ~= INVALID_ID and not seen_ids[id] then
      seen_ids[id] = true
      out.self_ids[#out.self_ids + 1] = id
    end
  end
  local function add_term_id(term)
    if #utf8_chars(term) ~= 1 then return end
    local cp = decode_next(term, 0)
    if cp ~= 0 then add_id(store:id_of_cp(cp)) end
  end
  for _, term in ipairs(excludes) do
    for _, e in ipairs(keys_for_term(store, term, 1, codec, false)) do
      if not seen_keys[e] then
        seen_keys[e] = true
        out.postings[#out.postings + 1] = e
      end
    end
    add_term_id(term)
    local cn = canon(term)
    if cn ~= term then add_term_id(cn) end
    local pit = store.py_map[term]
    if pit then
      for _, t in ipairs(pit) do
        local cp = store:token_cp_of(t)
        if cp ~= 0 then add_id(store:id_of_cp(cp)) end
      end
    end
  end
  table.sort(out.self_ids)
  local uniq = {}
  local last
  for _, id in ipairs(out.self_ids) do
    if id ~= last then uniq[#uniq + 1] = id; last = id end
  end
  out.self_ids = uniq
  return out
end

local function remove_excluded(store, entries, ids)
  if not entries or (#entries.postings == 0 and #entries.self_ids == 0)
     or #ids == 0 then
    return ids
  end
  local self_set = entries._self_set
  if not self_set and #entries.self_ids > 0 then
    self_set = {}
    for _, sid in ipairs(entries.self_ids) do self_set[sid] = true end
    entries._self_set = self_set
  end
  local ex_words = entries._words
  if not ex_words and #entries.postings > 4 and #ids > 16 then
    ex_words = store:fold_entries_words(entries.postings, nil)
    entries._words = ex_words
  end
  local out = {}
  if ex_words then
    for _, id in ipairs(ids) do
      if not (self_set and self_set[id]) then
        local wi = (id >> 6) + 1
        if (ex_words[wi] & (1 << (id & 63))) == 0 then
          out[#out + 1] = id
        end
      end
    end
  else
    for _, id in ipairs(ids) do
      if not (self_set and self_set[id]) then
        local hit = false
        for _, e in ipairs(entries.postings) do
          if store:full_contains(e, id) then hit = true; break end
        end
        if not hit then out[#out + 1] = id end
      end
    end
  end
  return out
end

local function lookup_exact_structure(store, normalized, disabled_blocks)
  local tokens = {}
  for _, n in ipairs(normalized) do
    local t = store:resolve_term(n)
    if t == nil then return {} end
    tokens[#tokens + 1] = t
  end
  if #tokens == 0 then return {} end
  local ids = store:lookup_leaf_structure(tokens)
  if disabled_blocks then
    local filtered = {}
    for _, id in ipairs(ids) do
      if not disabled_blocks[store:hot_block(id)] then
        filtered[#filtered + 1] = id
      end
    end
    ids = filtered
  end
  return ids
end

-- I 模式：一个音节最多展开多少个部件 token、最多尝试多少个组合。
local MAX_TOKENS_PER_TERM = 16
local MAX_EXACT_COMBINATIONS = 4096
local MAX_COMPONENT_FRONT = 256

local function expand_term_tokens(store, term, pinyin_terms, limit)
  local out, seen = {}, {}
  local function push(t)
    t = store:canon_token(t)
    if not seen[t] and #out < limit then
      seen[t] = true
      out[#out + 1] = t
    end
  end

  if pinyin_terms and is_ascii_alpha_only(term) then
    local tokens = store.py_map[ascii_lower(term)]
    if not tokens then return out end
    for _, t in ipairs(tokens) do push(t) end
    return out
  end

  local t = store:resolve_term(term)
  if t ~= nil then push(t) end
  return out
end

-- 把各音节的部件 token 做笛卡尔积，查顶层 IDS 多重集；I 模式额外记录
-- token 顺序与候选 LEAVES 顺序完全一致的 id（例如 可 = 丁+口）。
local function collect_exact_structures(store, normalized, pinyin_terms)
  local choices = {}
  for _, term in ipairs(normalized) do
    local tokens = expand_term_tokens(store, term, pinyin_terms,
                                      MAX_TOKENS_PER_TERM)
    if #tokens == 0 then return {}, {} end
    choices[#choices + 1] = tokens
  end
  if #choices == 0 then return {}, {} end

  local exact, exact_seen, ordered = {}, {}, {}
  local seen_multisets = {}
  local idx = {}
  for i = 1, #choices do idx[i] = 1 end

  for _ = 1, MAX_EXACT_COMBINATIONS do
    local combo = {}
    for i = 1, #choices do combo[i] = choices[i][idx[i]] end

    -- LEAF_STRUCT 按多重集索引；相同多重集的不同顺序只查一次。
    local multiset = {}
    for i = 1, #combo do multiset[i] = combo[i] end
    table.sort(multiset)
    local key = table.concat(multiset, ",")
    if not seen_multisets[key] then
      seen_multisets[key] = true
      for _, id in ipairs(store:lookup_leaf_structure(combo)) do
        if not exact_seen[id] then
          exact_seen[id] = true
          exact[#exact + 1] = id
        end
      end
    end

    local pos = #choices
    local done = false
    while pos >= 1 do
      idx[pos] = idx[pos] + 1
      if idx[pos] <= #choices[pos] then break end
      idx[pos] = 1
      if pos == 1 then
        done = true
        break
      end
      pos = pos - 1
    end
    if done then break end
  end

  -- 对已经命中的候选检查“每个位置的叶子是否都在该位置的候选集里”。
  local choice_sets = {}
  for i = 1, #choices do
    local set = {}
    for _, t in ipairs(choices[i]) do set[t] = true end
    choice_sets[i] = set
  end
  for _, id in ipairs(exact) do
    local leaves = store:leaves(id)
    if #leaves == #choices then
      local same_order = true
      for j = 1, #choices do
        if not choice_sets[j][store:canon_token(leaves[j])] then
          same_order = false
          break
        end
      end
      if same_order then ordered[id] = true end
    end
  end
  return exact, ordered
end

-- I 模式拼音→部件排序：每个音节展开为候选部件；候选同时按顶层 LEAVES
-- 和原子 ATOMS 两种表示打分，取较高者。这样 Ibibi -> 比（匕+匕）与
-- Ihuohuohuohuo -> 燚（火×4）都能匹配。
local function expand_pinyin_rank_tokens(store, term, codec, limit)
  local out, seen = {}, {}
  local function push(t)
    t = store:canon_token(t)
    if not seen[t] and #out < limit then
      seen[t] = true
      out[#out + 1] = t
    end
  end

  if not is_ascii_alpha_only(term) then return out end
  local lower = ascii_lower(term)
  local tokens = store.py_map[lower]
  if tokens then
    for _, t in ipairs(tokens) do push(t) end
    return out
  end
  -- 增量输入：音节只是编码前缀时展开所有可能的完整读音。
  for _, py in ipairs(codec:decode_prefix(lower)) do
    local ts = store.py_map[py]
    if ts then
      for _, t in ipairs(ts) do push(t) end
    end
  end
  return out
end

local function build_pinyin_alternatives(store, normalized, codec)
  local out = {}
  for _, term in ipairs(normalized) do
    local tokens = expand_pinyin_rank_tokens(store, term, codec,
                                             MAX_TOKENS_PER_TERM)
    if #tokens == 0 then return nil end
    local alts = {}
    for _, t in ipairs(tokens) do
      local token = store:canon_token(t)
      local cp = store:token_cp_of(token)
      local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
      local atoms = {}
      if id ~= INVALID_ID then
        for _, a in ipairs(store:atomics(id)) do
          atoms[#atoms + 1] = store:canon_token(a)
        end
      end
      if #atoms == 0 then atoms[1] = token end
      local atom_counts = {}
      for _, a in ipairs(atoms) do
        atom_counts[a] = (atom_counts[a] or 0) + 1
      end
      alts[#alts + 1] = {
        token = token,
        atoms = atoms,
        atom_counts = atom_counts,
      }
    end
    out[#out + 1] = alts
  end
  return out
end

local function candidate_rep_tokens(store, id, top)
  local src = top and store:leaves(id) or store:atomics(id)
  local out = {}
  for _, t in ipairs(src) do
    out[#out + 1] = store:canon_token(t)
  end
  if #out == 0 then
    local ct = store:hot(id).char_token
    if ct ~= NO_TOKEN then out[1] = store:canon_token(ct) end
  end
  return out
end

local function score_pinyin_candidate(store, id, alternatives, top)
  local rep = candidate_rep_tokens(store, id, top)
  local counts, available = {}, {}
  for _, t in ipairs(rep) do
    counts[t] = (counts[t] or 0) + 1
    available[t] = (available[t] or 0) + 1
  end

  local required = {}
  local chosen = {}
  for _, alts in ipairs(alternatives) do
    local chosen_alt
    local fallback_alt, fallback_overlap = nil, -1
    for _, alt in ipairs(alts) do
      local overlap, fit = 0, true
      if top then
        local have = available[alt.token] or 0
        overlap = have > 0 and 1 or 0
        fit = have > 0
      else
        for t, need in pairs(alt.atom_counts) do
          local have = available[t] or 0
          overlap = overlap + math.min(need, have)
          if have < need then fit = false end
        end
      end
      if fit then chosen_alt = alt; break end
      if overlap > fallback_overlap then
        fallback_alt, fallback_overlap = alt, overlap
      end
    end
    chosen_alt = chosen_alt or fallback_alt
    if not chosen_alt then return nil end

    if top then
      local t = chosen_alt.token
      required[t] = (required[t] or 0) + 1
      chosen[#chosen + 1] = t
      if (available[t] or 0) > 0 then available[t] = available[t] - 1 end
    else
      for _, t in ipairs(chosen_alt.atoms) do
        required[t] = (required[t] or 0) + 1
        chosen[#chosen + 1] = t
        if (available[t] or 0) > 0 then available[t] = available[t] - 1 end
      end
    end
  end

  local missing, extra = 0, 0
  for t, need in pairs(required) do
    local have = counts[t] or 0
    if have < need then missing = missing + need - have end
  end
  for t, have in pairs(counts) do
    local need = required[t] or 0
    if have > need then extra = extra + have - need end
  end

  local bonus = 0
  if #chosen == #rep then
    local same_order = true
    for i = 1, #rep do
      if chosen[i] ~= rep[i] then same_order = false; break end
    end
    if same_order then
      bonus = top and 20000000 or 15000000
    elseif top then
      local reverse_order = true
      local n = #rep
      for i = 1, n do
        if chosen[i] ~= rep[n - i + 1] then reverse_order = false; break end
      end
      if reverse_order then bonus = 10000000 end
    end
  end

  local score
  if missing == 0 then
    if extra == 0 then
      score = 50000000 + bonus
    else
      score = 20000000 - extra * 500000 + bonus // 2
    end
  else
    score = -missing * 5000000 - extra * 500000
  end
  local block = store:hot_block(id)
  if block == 0 then
    score = score + 2000000
  elseif block == 1 then
    score = score + 1000000
  end
  return score
end

local function rank_hybrid_pinyin(store, cands, normalized, raw, codec,
                                  exact_ids, ordered_exact_ids, score_limit)
  if #cands <= 1 or #normalized == 0 then return cands end
  local alternatives = build_pinyin_alternatives(store, normalized, codec)
  if not alternatives then
    return rank_hybrid(store, cands, normalized, raw, exact_ids,
                       ordered_exact_ids, score_limit)
  end

  local limit = math.min(#cands, score_limit or 500)
  local q_counts, needs_literal = build_literal_query(store, raw, normalized)
  local lit_cache = store.literal_token_cache
  local scores = {}
  local lits = needs_literal and {} or nil
  for i = 1, limit do
    local id = cands[i]
    local top_score = score_pinyin_candidate(store, id, alternatives, true)
    local atom_score = score_pinyin_candidate(store, id, alternatives, false)
    local sc
    if top_score == nil then sc = atom_score
    elseif atom_score == nil then sc = top_score
    else sc = math.max(top_score, atom_score) end
    if sc == nil then sc = -math.huge end
    if ordered_exact_ids and ordered_exact_ids[id] then
      sc = boost_exact_order(sc)
    elseif exact_ids and exact_ids[id] then
      sc = boost_exact_structure(sc)
    end
    scores[i] = sc
    if lits then lits[i] = literal_hits(store, id, q_counts, lit_cache) end
  end
  return sort_hybrid_limit(store, cands, scores, lits, limit)
end

-- I 模式单音节完整读音：把该读音的部件本身排到候选最前面。
local function collect_component_front(store, normalized, disabled_blocks)
  local out = {}
  if #normalized ~= 1 or not is_ascii_alpha_only(normalized[1]) then
    return out
  end
  local tokens = store.py_map[ascii_lower(normalized[1])]
  if not tokens then return out end

  local seen = {}
  for _, t in ipairs(tokens) do
    local cp = store:token_cp_of(t)
    local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
    if id ~= INVALID_ID and not seen[id] then
      seen[id] = true
      if not (disabled_blocks and disabled_blocks[store:hot_block(id)]) then
        out[#out + 1] = id
        if #out >= MAX_COMPONENT_FRONT then break end
      end
    end
  end
  return out
end

local function top_k_by_freq(store, cands, k)
  local n = #cands
  if n <= k then return cands end
  local hb = store:ensure_hot_blob()
  local sunpack = string.unpack
  local num_chars = store.num_chars
  local hid, hf = {}, {}
  for i = 1, k do
    local id = cands[i]
    hid[i] = id
    hf[i] = id < num_chars and (sunpack("<I4", hb, id * 16 + 1)) or 0
  end
  local function sift_down(idx)
    local id, f = hid[idx], hf[idx]
    while true do
      local c = idx * 2
      if c > k then break end
      if c < k then
        local fc, fr = hf[c], hf[c + 1]
        if fr < fc or (fr == fc and hid[c + 1] > hid[c]) then c = c + 1 end
      end
      local fc, cid = hf[c], hid[c]
      if f < fc or (f == fc and id > cid) then break end
      hid[idx], hf[idx] = cid, fc
      idx = c
    end
    hid[idx], hf[idx] = id, f
  end
  for i = k // 2, 1, -1 do sift_down(i) end
  for i = k + 1, n do
    local id = cands[i]
    local f = id < num_chars and (sunpack("<I4", hb, id * 16 + 1)) or 0
    local rf = hf[1]
    if f > rf or (f == rf and id < hid[1]) then
      hid[1], hf[1] = id, f
      sift_down(1)
    end
  end
  local idx = {}
  for i = 1, k do idx[i] = i end
  table.sort(idx, function(a, b)
    local fa, fb = hf[a], hf[b]
    if fa ~= fb then return fa > fb end
    return hid[a] < hid[b]
  end)
  local out = {}
  for i = 1, k do out[i] = hid[idx[i]] end
  return out
end

local function search_by_leaves(store, leaves, codec, max_results,
                                disabled_blocks, exclude_entries,
                                allow_prefix, pinyin_terms)
  local normalized = {}
  for _, raw in ipairs(leaves) do
    local n = normalize_component(store, raw, codec)
    if n ~= "" then normalized[#normalized + 1] = n end
  end
  if #normalized == 0 then return {} end

  local order, counts = {}, {}
  for _, n in ipairs(normalized) do
    local found = false
    for i = 1, #order do
      if order[i] == n then
        counts[i] = counts[i] + 1
        found = true
        break
      end
    end
    if not found then
      order[#order + 1] = n
      counts[#counts + 1] = 1
    end
  end

  local cands
  if #order == 1 then
    local entries = keys_for_term(store, order[1], counts[1], codec,
                                  allow_prefix)
    if #entries == 1 then
      cands = store:head_ids(entries[1])
    else
      cands = {}
      local seen = {}
      for _, e in ipairs(entries) do
        for _, id in ipairs(store:head_ids(e)) do
          if not seen[id] then seen[id] = true; cands[#cands + 1] = id end
        end
      end
    end
  else
    cands = intersect_postings(store, order, counts, codec, allow_prefix)
  end

  if disabled_blocks then
    local filtered = {}
    for _, id in ipairs(cands) do
      if not disabled_blocks[store:hot_block(id)] then
        filtered[#filtered + 1] = id
      end
    end
    cands = filtered
  end
  cands = remove_excluded(store, exclude_entries, cands)
  local keep_k = max_results > 500 and max_results or 500
  if #order >= 2 and #cands > keep_k then
    cands = top_k_by_freq(store, cands, keep_k)
  end

  local exact, ordered_exact
  if pinyin_terms then
    exact, ordered_exact = collect_exact_structures(store, normalized, true)
    if disabled_blocks then
      local filtered = {}
      for _, id in ipairs(exact) do
        if not disabled_blocks[store:hot_block(id)] then
          filtered[#filtered + 1] = id
        end
      end
      exact = filtered
    end
  else
    exact = lookup_exact_structure(store, normalized, disabled_blocks)
  end
  exact = remove_excluded(store, exclude_entries, exact)
  local exact_set
  cands, exact_set = merge_exact_first(exact, cands)
  if ordered_exact then
    for id in pairs(ordered_exact) do
      if not exact_set[id] then ordered_exact[id] = nil end
    end
  end
  local exact_count = 0
  for _ in pairs(exact_set) do exact_count = exact_count + 1 end
  local score_limit = 500
  if exact_count > 0 then
    score_limit = math.min(#cands, 500 + exact_count)
  end
  local ordered_arg
  if ordered_exact and next(ordered_exact) ~= nil then
    ordered_arg = ordered_exact
  end
  if pinyin_terms then
    cands = rank_hybrid_pinyin(store, cands, normalized, leaves, codec,
                               exact_count > 0 and exact_set or nil,
                               ordered_arg, score_limit)
  else
    cands = rank_hybrid(store, cands, normalized, leaves,
                        exact_count > 0 and exact_set or nil, ordered_arg,
                        score_limit)
  end

  -- I 模式单音节完整读音：该读音的部件本身排在最前。
  if pinyin_terms then
    local front = collect_component_front(store, normalized, disabled_blocks)
    if #front > 0 then
      front = remove_excluded(store, exclude_entries, front)
      local seen_front, with_front = {}, {}
      for _, id in ipairs(front) do
        if not seen_front[id] then
          seen_front[id] = true
          with_front[#with_front + 1] = id
        end
      end
      for _, id in ipairs(cands) do
        if not seen_front[id] then
          seen_front[id] = true
          with_front[#with_front + 1] = id
        end
      end
      cands = with_front
    end
  end

  if #cands > max_results then
    local r = {}
    for i = 1, max_results do r[i] = cands[i] end
    cands = r
  end
  return cands
end

-- I 模式（部首拼音检字）：只接受 ASCII 编码串；汉字部件输入返回空。
local function search_components(store, query, max_results, codec,
                                 disabled_blocks)
  if query == "" then return {} end
  local lower = ascii_lower(query)
  for i = 1, #lower do
    if lower:byte(i) >= 0x80 then return {} end
  end
  local suffix = ":" .. codec.id .. ":" .. max_results
                 .. disabled_cache_key(disabled_blocks)
  local cache_key = "S\1" .. lower .. suffix
  local hit = cache_get(hybrid_cache, cache_key)
  if hit then return hit end
  local leaves = codec:segment(lower)
  if #leaves == 0 then
    cache_put(hybrid_cache, cache_key, {}, 256)
    return {}
  end
  local leaves_key = "SL\1" .. table.concat(leaves, "\1") .. suffix
  local lhit = cache_get(hybrid_cache, leaves_key)
  if lhit then
    cache_put(hybrid_cache, cache_key, lhit, 256)
    return lhit
  end
  local results = search_by_leaves(store, leaves, codec, max_results,
                                   disabled_blocks, nil, true, true)
  cache_put(hybrid_cache, leaves_key, results, 256)
  cache_put(hybrid_cache, cache_key, results, 256)
  return results
end

local function search_hybrid(store, components, codec, max_results,
                             disabled_blocks)
  if #components == 0 then return {} end
  local cache_key = table.concat(components, "\1") .. ":" .. codec.id .. ":"
                    .. max_results .. disabled_cache_key(disabled_blocks)
  local hit = cache_get(hybrid_cache, cache_key)
  if hit then return hit end
  local current, excludes, pure_sub, has_sub =
      evaluate_rpn_layers(store, components, codec)
  if not current then
    local empty = {}
    cache_put(hybrid_cache, cache_key, empty, 256)
    return empty
  end

  local exclude_entries = build_exclude_entries(store, excludes, codec)

  if pure_sub and has_sub and #current > 0 then
    local results = pure_subtraction_results(store, current)
    results = remove_excluded(store, exclude_entries, results)
    local expanded = search_by_leaves(store, current, codec, max_results,
                                      disabled_blocks, exclude_entries)
    local seen, merged = {}, {}
    for _, id in ipairs(results) do
      if #merged >= max_results then break end
      if not seen[id] then seen[id] = true; merged[#merged + 1] = id end
    end
    for _, id in ipairs(expanded) do
      if #merged >= max_results then break end
      if not seen[id] then seen[id] = true; merged[#merged + 1] = id end
    end
    cache_put(hybrid_cache, cache_key, merged, 256)
    return merged
  end
  if #current == 0 then
    local empty = {}
    cache_put(hybrid_cache, cache_key, empty, 256)
    return empty
  end
  local results = search_by_leaves(store, current, codec, max_results,
                                   disabled_blocks, exclude_entries)
  cache_put(hybrid_cache, cache_key, results, 256)
  return results
end

local function get_pinyin_candidates(store, pinyin, limit)
  if store.has_py_char then
    local list = store:py_chars_top(pinyin, limit)
    if not list then return {} end
    local ids = {}
    local n = #list
    if limit and limit > 0 and n > limit then n = limit end
    for i = 1, n do ids[i] = list[i] end
    return ids
  end

  -- 兼容旧数据（理论上 v4 不允许缺少 PY_CHAR）。
  local list = store.py_map[pinyin]
  if not list then return {} end
  local ids, seen = {}, {}
  for _, t in ipairs(list) do
    local cp = store:token_cp_of(t)
    if cp ~= 0 then
      local id = store:id_of_cp(cp)
      if id ~= INVALID_ID and not seen[id] then
        seen[id] = true
        ids[#ids + 1] = id
      end
    end
  end
  table.sort(ids, function(a, b)
    local fa, fb = store:hot_freq(a), store:hot_freq(b)
    if fa ~= fb then return fa > fb end
    return a < b
  end)
  if limit and limit > 0 and #ids > limit then
    local r = {}
    for i = 1, limit do r[i] = ids[i] end
    ids = r
  end
  return ids
end

local function get_component_candidates(store, raw_code, codec, limit)
  local code = strip_space(raw_code):gsub("['/._]", "")
  while code ~= "" and (code:sub(1, 1) == "-" or code:sub(1, 1) == "+"
                        or code:sub(1, 1) == "!") do
    code = code:sub(2)
  end
  if code == "" then return {} end
  code = ascii_lower(code)
  if not is_ascii_alpha_only(code) then return {} end

  local pkey = codec.id .. ":" .. code .. ":" .. tostring(limit or 0)
  local phit = cache_get(prefix_cache, pkey)
  if phit then return phit end

  -- 完整编码优先；否则按编码前缀展开（增量输入）。
  local lookups = codec:decode_exact(code)
  local exact = #lookups > 0
  if not exact then lookups = codec:decode_prefix(code) end
  if #lookups == 0 then return {} end
  local unbounded = exact and #lookups == 1

  local ids, seen = {}, {}
  local function add_id(id)
    if id ~= INVALID_ID and not seen[id] then
      seen[id] = true
      ids[#ids + 1] = id
    end
  end

  if store.has_py_char then
    local top_n = (not unbounded and limit and limit > 0) and limit or 0
    if #lookups == 1 then
      local list = store:py_chars_top(lookups[1], top_n)
      if list then
        local n = #list
        if top_n > 0 and n > top_n then n = top_n end
        for i = 1, n do ids[i] = list[i] end
      end
      cache_put(prefix_cache, pkey, ids, 128)
      return ids
    end
    -- 每个 PY_CHAR 列表已按 (-freq, id) 预排，全集 top-K 必定落在各表前 K 项之内。
    for _, lookup in ipairs(lookups) do
      local list = store:py_chars_top(lookup, top_n)
      if list then
        local n = #list
        if top_n > 0 and n > top_n then n = top_n end
        for i = 1, n do add_id(list[i]) end
      end
    end
  else
    -- 兼容旧数据（理论上 v4 不允许缺少 PY_CHAR）。
    for _, lookup in ipairs(lookups) do
      local list = store.py_map[lookup]
      if list then
        for _, t in ipairs(list) do
          local cp = store:token_cp_of(t)
          if cp ~= 0 then add_id(store:id_of_cp(cp)) end
        end
      end
    end
  end

  if #ids == 0 then
    cache_put(prefix_cache, pkey, {}, 128)
    return {}
  end
  if not (store.has_py_char and #lookups == 1) then
    local freqs = {}
    for i = 1, #ids do
      local id = ids[i]
      freqs[id] = store:hot_freq(id)
    end
    table.sort(ids, function(a, b)
      local fa, fb = freqs[a], freqs[b]
      if fa ~= fb then return fa > fb end
      return a < b
    end)
  end
  if not unbounded and limit and limit > 0 and #ids > limit then
    local r = {}
    for i = 1, limit do r[i] = ids[i] end
    ids = r
  end
  cache_put(prefix_cache, pkey, ids, 128)
  return ids
end

-- ---------------------------------------------------------------------------
-- 候选注释与 IDS 文本
-- ---------------------------------------------------------------------------

local function build_comment(store, id, show_pinyin, show_ids, show_unicode,
                             show_block, ids_format)
  local py, ids = store:cold(id)
  local block = show_block and store:hot_block(id) or 0
  local parts = {}
  if show_pinyin and py ~= "" then parts[#parts + 1] = py end
  if show_ids and ids ~= "" then
    parts[#parts + 1] = format_ids(ids, ids_format)
  end
  local cp = store:cp_of_id(id)
  if show_unicode then parts[#parts + 1] = string.format("%04X", cp) end
  if show_block then parts[#parts + 1] = block_name(block) end
  return join(parts, " ")
end

local function ids_of_text(store, text)
  local parts = {}
  for _, ch in ipairs(utf8_chars(text)) do
    local cp = decode_next(ch, 0)
    local id = store:id_of_cp(cp)
    if id == INVALID_ID then
      parts[#parts + 1] = ch
    else
      local _, ids = store:cold(id)
      parts[#parts + 1] = ids ~= "" and ids or ch
    end
  end
  return join(parts, " ")
end

-- ---------------------------------------------------------------------------
-- 配置与状态
-- ---------------------------------------------------------------------------

local function default_config()
  return {
    search = { prefix = "I", tag = "ids_reverse_search",
               tips = "〔部首拼音检字〕" },
    hybrid = { prefix = "O", tag = "ids_reverse_hybrid",
               tips = "〔汉字部件检字〕" },
    data_path = "ids_data.bin",
    custom_path = "",
    algebra = {},
    ids_format = "unicode",
    variant_trigger = "/",
    variant_replace_key = "Shift+V",
    max_results = 60,
    show_pinyin = true,
    show_ids = true,
    show_unicode = true,
    show_block = true,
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
  if type(list.size) == "function" then return list:size() end
  return list.size or 0
end

local function get_algebra(conf, ns)
  local out = {}
  local list = conf:get_list(ns .. "/algebra")
  if not list then return out end
  for i = 0, config_list_size(list) - 1 do
    local value = list:get_value_at(i)
    local rule = value and value:get_string()
    if rule and rule ~= "" then out[#out + 1] = rule end
  end
  return out
end

local function load_config(env)
  local cfg = default_config()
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
  cfg.search.tag = get_s("search_tag", cfg.search.tag)
  cfg.search.tips = get_s("search_tips", cfg.search.tips)
  cfg.hybrid.prefix = get_s("hybrid_prefix", cfg.hybrid.prefix)
  cfg.hybrid.tag = get_s("hybrid_tag", cfg.hybrid.tag)
  cfg.hybrid.tips = get_s("hybrid_tips", cfg.hybrid.tips)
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

  if cfg.variant_trigger == "" then cfg.variant_trigger = "/" end
  if cfg.variant_replace_key == "" then cfg.variant_replace_key = "Shift+V" end
  if cfg.max_results <= 0 then cfg.max_results = 60 end

  local switches = conf:get_list("switches")
  if switches then
    for i = 0, switches.size - 1 do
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
  end

  local function add_block(name)
    local b = BLOCK_ALIAS_MAP[to_lower_ascii(name)]
    if b ~= nil then
      cfg.disabled_blocks[b] = true
      cfg.disabled_blocks_enabled = true
    end
  end
  local list = conf:get_list(ns .. "/disabled_blocks")
  if list then
    for i = 0, list.size - 1 do
      local value = list:get_value_at(i)
      local name = value and value:get_string()
      if name then add_block(name) end
    end
  end
  local str = conf:get_string(ns .. "/disabled_blocks")
  if str and str ~= "" then
    for name in str:gmatch("[^,%s]+") do add_block(name) end
  end
  return cfg
end

local function is_reverse_active(ctx, prefix)
  if not ctx or prefix == "" then return false end
  if ctx:get_option("ascii_mode") then return false end
  return starts_with(ctx.input, prefix)
end

local function is_component_code_pending(pending, config)
  if pending == "" then return false end
  if pending:find("[\128-\255]") then return false end
  if config.variant_trigger ~= ""
     and ends_with(pending, config.variant_trigger) then
    return false
  end
  return true
end

local function read_hybrid_state(ctx, prefix)
  local st = { components = {}, codes = {}, pending = "" }
  local prop = ctx:get_property(HYBRID_STATE_PROPERTY) or ""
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

local function save_hybrid_state(ctx, components, codes)
  local out = {}
  for i = 1, math.min(#components, #codes) do
    out[#out + 1] = components[i] .. "\t" .. codes[i] .. "\n"
  end
  ctx:set_property(HYBRID_STATE_PROPERTY, table.concat(out))
end

-- 退格后让最后一段重新参与翻译。删除状态层时 composition 会保留上一层的
-- 引号段；该段可能仍是 kConfirmed，TranslateSegments 会跳过它，导致状态已
-- 更新但候选不再生成。
local function retag_last_segment(ctx, env)
  while not ctx.composition:empty()
        and ctx.composition:back().start == ctx.composition:back()._end do
    ctx.composition:pop_back()
  end
  if not ctx.composition:empty() then
    local sep = ctx.composition:back()
    sep.tags = Set({ env.config.hybrid.tag, RESULT_SEGMENT_TAG })
    sep.status = "kVoid"
  end
  ctx.input = ctx.input
end

local function shorten_last_component_char(st)
  if #st.components == 0 or #st.codes == 0 then return false end
  local component = st.components[#st.components]
  local code = st.codes[#st.codes]
  if component ~= code then return false end
  local bytes = last_utf8_char_bytes(component)
  if bytes == 0 or bytes >= #component then return false end
  component = component:sub(1, #component - bytes)
  st.components[#st.components] = component
  st.codes[#st.codes] = component
  return true
end

local function build_hybrid_input(config, codes)
  local input = config.hybrid.prefix
  for _, code in ipairs(codes) do input = input .. code .. "'" end
  return input
end

local function has_variants(text)
  if not store_instance then return true end
  local pos = 0
  local cp
  cp, pos = decode_next(text, 0)
  if cp == 0 or pos ~= #text then return false end
  local id = store_instance:id_of_cp(cp)
  if id == INVALID_ID then return false end
  return #store_instance:variants(id) > 0
end

local function enter_o_mode(ctx)
  if ctx:get_option("_auto_commit") then
    ctx:set_property(SAVED_AUTO_COMMIT_PROPERTY, "1")
    ctx:set_option("_auto_commit", false)
  end
end

local function leave_o_mode(ctx)
  if ctx:get_property(SAVED_AUTO_COMMIT_PROPERTY) == "1" then
    ctx:set_property(SAVED_AUTO_COMMIT_PROPERTY, "")
    ctx:set_option("_auto_commit", true)
  end
end

local function selected_segment(ctx)
  local comp = ctx.composition
  if comp:empty() then return nil end
  local segs = comp:toSegmentation()
  local n = segs.size
  if n <= 0 then return nil end
  for i = n - 1, 0, -1 do
    local s = segs:get_at(i)
    if s and s.status == "kSelected" then
      return s
    end
  end
  local last = segs:get_at(n - 1)
  if n >= 2 and last and last.start == last._end then
    return segs:get_at(n - 2)
  end
  return last
end

local function prepare_selected_candidate(seg)
  if not seg or not seg.menu then return nil end
  seg.menu:prepare(seg.selected_index + 1)
  return seg:get_candidate_at(seg.selected_index)
end

-- 按当前已保存的部件层计算表达式栈深度并判断运算符是否可用。
local function rpn_can_apply(components, op)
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

-- 把后缀运算符作为一个独立状态层追加到输入末尾。
local function rpn_append(ctx, env, st, op)
  if not ctx.composition:empty()
     and ctx.composition:back():has_tag(env.config.hybrid.tag) then
    ctx:clear_non_confirmed_composition()
  end
  st.components[#st.components + 1] = op
  st.codes[#st.codes + 1] = op
  save_hybrid_state(ctx, st.components, st.codes)
  if ctx.caret_pos ~= #ctx.input then ctx.caret_pos = #ctx.input end
  ctx.input = ctx.input .. op .. "'"
end

-- ---------------------------------------------------------------------------
-- Processor
-- ---------------------------------------------------------------------------

local function handle_selection_key(digit, ctx, env)
  if ctx.composition:empty() then return false end
  local seg = ctx.composition:back()
  if not seg.menu then return false end
  local page_size = env.engine.schema and env.engine.schema.page_size or 5
  if not page_size or page_size <= 0 then page_size = 5 end
  local page_start = (seg.selected_index // page_size) * page_size
  local target = page_start + digit - 1
  local count = seg.menu:prepare(target + 1)
  if target >= count then return true end
  ctx:select(target)
  return true
end

local function handle_ids_hotkey(key_event, ctx, env)
  if ctx.composition:empty() then return false end
  if not is_reverse_active(ctx, env.config.hybrid.prefix) then return false end
  local code = key_event.keycode
  local ctrl, alt, shift = key_event:ctrl(), key_event:alt(), key_event:shift()
  local is_return = code == 0xFF0D or code == 0xFF8D
  local digit = 0
  if code >= 0x31 and code <= 0x36 then digit = code - 0x30 end

  local action = false
  local ids_digit = 0
  if ctrl and not shift and not alt and is_return then action = true
  elseif alt and not shift and not ctrl and is_return then action = true
  elseif alt and not ctrl and (code == 0x69 or code == 0x49) then action = true
  elseif ctrl and shift and (code == 0x69 or code == 0x49) then action = true
  elseif ctrl and not shift and not alt and digit ~= 0 then
    action = true; ids_digit = digit
  elseif alt and not shift and not ctrl and digit ~= 0 then
    action = true; ids_digit = digit
  end
  if not action then return false end

  local seg = ctx.composition:back()
  if not seg.menu then return false end
  local index = seg.selected_index
  if ids_digit ~= 0 then
    local page_size = env.engine.schema and env.engine.schema.page_size or 5
    if not page_size or page_size <= 0 then page_size = 5 end
    local page_start = (seg.selected_index // page_size) * page_size
    index = page_start + ids_digit - 1
  end
  seg.menu:prepare(index + 1)
  local cand = seg:get_candidate_at(index)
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

local function matches_variant_replace_key(key_event, env)
  local target = env.variant_key
  if not target or target.keycode == 0 then return false end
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
  if not seg.menu then return false end
  seg.menu:prepare(seg.selected_index + 1)
  local cand = seg:get_candidate_at(seg.selected_index)
  if not cand or cand.text == "" or cand.type ~= "ids_reverse" then return false end

  local base = ctx:get_property(VARIANTS_PROPERTY)
  local variant = cand.text
  if variant == base then return true end

  local pending_query = st.pending:sub(1, #st.pending - #trigger)
  local result_replacement = pending_query == ""
  local component = variant

  ctx:set_property(VARIANTS_PROPERTY, "")
  ctx:set_property(VARIANTS_RESULT_PROPERTY, variant)

  if result_replacement then
    local expression = table.concat(st.components)
    expression = expression .. component
    save_hybrid_state(ctx, {}, {})
    ctx:clear()
    ctx.input = env.config.hybrid.prefix .. expression
  else
    local components = {}
    for _, c in ipairs(st.components) do components[#components + 1] = c end
    components[#components + 1] = component
    local codes = {}
    for _, c in ipairs(components) do codes[#codes + 1] = c end
    local input = env.config.hybrid.prefix
    for _, code in ipairs(codes) do input = input .. code .. "'" end
    save_hybrid_state(ctx, components, codes)
    ctx:clear()
    ctx.input = input
  end
  return true
end

local function on_select(ctx, env)
  if not is_reverse_active(ctx, env.config.hybrid.prefix) then return end
  local seg = selected_segment(ctx)
  if not seg then return end
  local cand = prepare_selected_candidate(seg)
  if not cand then return end

  local genuine = cand:get_genuine()
  local ctype = cand.type
  local gtype = genuine and genuine.type or ctype
  local is_result = ctype == "ids_reverse" or ctype == "hanzi_result"
                    or gtype == "ids_reverse" or gtype == "hanzi_result"
  local text = cand.text
  local component = genuine and genuine.text or text

  ctx:set_property(VARIANTS_PROPERTY, "")
  ctx:set_property(VARIANTS_RESULT_PROPERTY, "")

  if is_result then
    env.engine:commit_text(text)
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
  while not ctx.composition:empty()
        and ctx.composition:back()._end > #base do
    ctx.composition:pop_back()
  end
  ctx.input = base .. component .. "'" .. tail
end

local function on_update(ctx, env)
  if not is_reverse_active(ctx, env.config.hybrid.prefix) then return end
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
        local is_result = ctype == "ids_reverse" or ctype == "hanzi_result"
                          or gtype == "ids_reverse" or gtype == "hanzi_result"
        local is_multi_component =
            (ctype == "hanzi_component" or gtype == "hanzi_component")
            and utf8_length(cand.text) > 1
        local is_delegated =
            is_component_code_pending(st.pending, env.config)
        if is_result or is_multi_component or is_delegated then
          ctx:confirm_current_selection()
          return 1
        end
      end
    end
    if st.pending ~= "" then
      if not ctx.composition:empty() then ctx.composition:pop_back() end
      st.components[#st.components + 1] = st.pending
      st.codes[#st.codes + 1] = st.pending
      save_hybrid_state(ctx, st.components, st.codes)
      ctx:push_input("'")
      return 1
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
      if pending_chars == 1 and #st.components > 0 then
        ctx:pop_input(pending_bytes)
        retag_last_segment(ctx, env)
        return 1
      end
      ctx:pop_input(pending_bytes)
    elseif #st.components > 0 then
      if shorten_last_component_char(st) then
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
    else
      leave_o_mode(ctx)
      ctx:clear()
    end
    return 1
  end

  if not ctrl and not alt and code >= 0x31 and code <= 0x36
     and not (shift and code == 0x31) then
    if ctx:has_menu() then
      handle_selection_key(code - 0x30, ctx, env)
      return 1
    end
    return 2
  end
  if not ctrl and not alt and (code == 0x3B or repr == "semicolon") then
    if ctx:has_menu() then
      handle_selection_key(2, ctx, env)
      return 1
    end
    return 2
  end
  if code == 0x20 or repr == "space" then
    if not shift and ctx:has_menu() and ctx:get_selected_candidate() then
      ctx:confirm_current_selection()
      return 1
    end
    return 2
  end

  local is_letter = not ctrl and not alt and #repr == 1
                    and repr:match("^[A-Za-z]$") ~= nil
  local is_variant = not ctrl and not alt
                     and (code == 0x2F or repr == "/" or repr == "slash")
  local is_minus = not ctrl and not alt
                    and (code == 0x2D or repr == "minus" or repr == "-")
  local is_plus = not ctrl and not alt
                  and (code == 0x2B or code == 0x3D or repr == "plus"
                       or repr == "equal" or repr == "+" or repr == "=")
  local is_exclude = not ctrl and not alt
                     and (code == 0x21 or repr == "!" or repr == "exclam"
                          or (code == 0x31 and shift))
  local is_lparen = not ctrl and not alt
                    and (code == 0x28 or repr == "(" or repr == "parenleft")
  local is_rparen = not ctrl and not alt
                    and (code == 0x29 or repr == ")" or repr == "parenright")

  -- 括号分组已移除：忽略括号按键，避免落入标点处理器。
  if is_lparen or is_rparen then return 1 end

  if is_variant then
    ctx:set_property(VARIANTS_RESULT_PROPERTY, "")
    if not ctx:has_menu() or ctx.composition:empty() then return 2 end
    local seg = ctx.composition:back()
    if not seg.menu then return 2 end
    seg.menu:prepare(seg.selected_index + 1)
    local cand = seg:get_candidate_at(seg.selected_index)
    if not cand or cand.text == "" then return 2 end
    local genuine = cand:get_genuine()
    local otype = cand.type
    local gtype = genuine and genuine.type or otype
    local is_result = otype == "ids_reverse" or otype == "hanzi_result"
                      or gtype == "ids_reverse" or gtype == "hanzi_result"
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
        ctx:clear()
        ctx.input = env.config.hybrid.prefix .. component
                    .. env.config.variant_trigger
        return 1
      end
    end
    ctx:set_property(VARIANTS_PROPERTY, base)
    ctx:push_input(env.config.variant_trigger)
    return 1
  end

  if matches_variant_replace_key(key_event, env) and try_replace_variant(ctx, env) then
    return 1
  end

  if is_letter or is_minus or is_plus or is_exclude then
    local variant_result = ctx:get_property(VARIANTS_RESULT_PROPERTY)
    if variant_result ~= "" then
      local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
      local already_component = #st.components > 0
                                and st.components[#st.components] == variant_result
      ctx:set_property(VARIANTS_RESULT_PROPERTY, "")
      ctx:set_property(VARIANTS_PROPERTY, "")
      if not already_component then
        local display = st.pending
        if display == "" then display = variant_result end
        save_hybrid_state(ctx, { variant_result }, { display })
        ctx:clear()
        ctx.input = env.config.hybrid.prefix .. display .. "'"
      end
    end

    if is_minus or is_plus or is_exclude then
      local st = read_hybrid_state(ctx, env.config.hybrid.prefix)
      if st.pending == "" then
        local op = is_minus and "-" or (is_plus and "+" or "!")
        if #st.components > 0 and rpn_can_apply(st.components, op) then
          rpn_append(ctx, env, st, op)
        end
      end
      return 1
    end

    local ch
    if is_minus then ch = "-"
    elseif is_plus then ch = "+"
    elseif is_exclude then ch = "!"
    else ch = repr:sub(1, 1) end
    -- 保留大小写：大写可能是 wanxiang 等方案的辅助码，交给 translator。
    if ctx.caret_pos ~= #ctx.input then ctx.caret_pos = #ctx.input end
    if not ctx.composition:empty()
       and ctx.composition:back():has_tag(env.config.hybrid.tag) then
      ctx:clear_non_confirmed_composition()
    end
    ctx:set_property(VARIANTS_PROPERTY, "")
    ctx:push_input(ch)
    return 1
  end

  return 2
end

-- ---------------------------------------------------------------------------
-- Segmentor
-- ---------------------------------------------------------------------------

local function segmentor_init(env)
  env.config = load_config(env)
end

local function segmentor_func(segmentation, env)
  if not segmentation then return false end
  local ctx = env.engine.context
  local input = segmentation.input
  local start = segmentation:get_current_start_position()

  -- I 模式：整段输入打标签，交给 translator 直接检索。
  if start == 0 and (not ctx or not ctx:get_option("ascii_mode"))
     and starts_with(input, env.config.search.prefix) then
    local seg = Segment(0, #input)
    seg.tags = Set({ env.config.search.tag })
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
      seg.tags = Set({ env.config.hybrid.tag })
    else
      seg.tags = Set({ env.config.hybrid.tag, RESULT_SEGMENT_TAG })
    end
  else
    local next_quote = input:find("'", start + 2, true)
    local first_char = start < #input and input:sub(start + 1, start + 1) or ""
    if first_char == "-" or first_char == "+" or first_char == "!" then
      local has_code_after = (start + 1 < #input)
                             and (next_quote == nil or next_quote > start + 2)
      if has_code_after then
        seg = Segment(start, start + 1)
        seg.status = "kConfirmed"
        seg.tags = Set({ "confirmed_component" })
      elseif start + 1 == #input then
        seg = Segment(start, #input)
        seg.tags = Set({ env.config.hybrid.tag, RESULT_SEGMENT_TAG })
      else
        seg = Segment(start, start + 1)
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

-- ---------------------------------------------------------------------------
-- Translator
-- ---------------------------------------------------------------------------

local function show_options(config, ctx)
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

local function build_search_candidates(store, results, preedit, start_pos,
                                       end_pos, config, ctx)
  local show_pinyin, show_ids, show_unicode, show_block =
      show_options(config, ctx)
  for _, id in ipairs(results) do
    local comment = build_comment(store, id, show_pinyin, show_ids,
                                  show_unicode, show_block, config.ids_format)
    local ch = cp_to_utf8(store:cp_of_id(id))
    local cand = Candidate("ids_reverse", start_pos, end_pos, ch, comment)
    cand.preedit = preedit
    cand.quality = 100.0
    yield(cand)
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
  build_search_candidates(store, results, prefix == "" and "" or input,
                          start_pos, end_pos, env.config, env.engine.context)
end

local function build_result_candidates(store, results, segment, pending,
                                       config, ctx)
  local show_pinyin, show_ids, show_unicode, show_block = show_options(config, ctx)
  local preedit = "\226\128\139"
  if ctx and segment._end > segment.start and segment._end <= #ctx.input then
    local seg_text = ctx.input:sub(segment.start + 1, segment._end)
    if seg_text ~= "" and seg_text ~= "'" then
      preedit = seg_text
    end
  elseif pending ~= "" then
    preedit = pending
  end
  for _, id in ipairs(results) do
    local text = cp_to_utf8(store:cp_of_id(id))
    local comment = build_comment(store, id, show_pinyin, show_ids,
                                  show_unicode, show_block, config.ids_format)
    local cand = Candidate("ids_reverse", segment.start, segment._end, text,
                           comment)
    cand.preedit = preedit
    cand.quality = 100.0
    yield(cand)
  end
end

local function build_variant_candidates(store, base_id, base, preedit, segment,
                                        config, ctx)
  local show_pinyin, show_ids, show_unicode, show_block = show_options(config, ctx)
  local variants = base_id ~= INVALID_ID and store:variants(base_id) or {}
  if #variants == 0 then
    local cand = Candidate("ids_reverse", segment.start, segment._end, base,
                           "〔无异体字〕")
    cand.preedit = preedit
    cand.quality = 100.0
    yield(cand)
    return
  end
  for _, vid in ipairs(variants) do
    if vid < store.num_chars then
      local text = cp_to_utf8(store:cp_of_id(vid))
      local comment = build_comment(store, vid, show_pinyin, show_ids,
                                    show_unicode, show_block, config.ids_format)
      local cand = Candidate("ids_reverse", segment.start, segment._end, text,
                             comment)
      cand.preedit = preedit
      cand.quality = 100.0
      yield(cand)
    end
  end
end

local function parse_pending_components(store, pending, codec)
  local out = { valid = false, tokens = {} }
  if pending == "" then return out end
  local i = 1
  local ascii = {}
  local function flush_ascii()
    if #ascii == 0 then return true end
    local s = table.concat(ascii)
    ascii = {}
    local segs = segment_alpha_string(store, s, codec)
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
      if not c:match("^[A-Za-z]$") then return out end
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

local function query_hybrid(segment, env)
  local ctx = env.engine.context
  if not ctx or not is_reverse_active(ctx, env.config.hybrid.prefix) then return end
  local has_hybrid = segment:has_tag(env.config.hybrid.tag)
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
    local preedit = "\226\128\139"
    local cand = Candidate("ids_reverse", segment.start, segment._end,
                           variant_result, comment)
    cand.preedit = preedit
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
      local preedit = env.config.variant_trigger
      if query ~= "" then
        preedit = base .. env.config.variant_trigger
      end
      build_variant_candidates(store, base_id, base, preedit, segment,
                               env.config, ctx)
    end
    return
  end

  if pending == "" and #st.components > 0 then
    local results = search_hybrid(store, st.components,
                                  get_codec(store, env.config),
                                  env.config.max_results,
                                  env.config.disabled_blocks_enabled
                                    and env.config.disabled_blocks or nil)
    build_result_candidates(store, results, segment, pending, env.config, ctx)
  elseif pending ~= "" and has_component then
    -- 纯 ASCII 部件编码交给普通 translator：单部件与多部件组词都由
    -- 当前 schema 的词典/翻译器提供，不再使用 ids 内置候选。
    if is_component_code_pending(pending, env.config) then return end
    if utf8_length(pending) == 1 then
      local cand = Candidate("hanzi_component", segment.start, segment._end,
                             pending, "")
      cand.quality = 100.0
      yield(cand)
    elseif is_component_expression(pending) then
      local cand = Candidate("hanzi_component", segment.start, segment._end,
                             pending, "部件表达式")
      cand.quality = 100.0
      yield(cand)
    end
  end
end

local function translator_init(env)
  env.config = load_config(env)
end

local function translator_func(input, segment, env)
  if segment:has_tag(env.config.search.tag) then
    query_search(input, segment, env)
  else
    query_hybrid(segment, env)
  end
end

-- ---------------------------------------------------------------------------
-- Filter
-- ---------------------------------------------------------------------------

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
    local seen = {}
    local scanned = 0
    for cand in input:iter() do
      scanned = scanned + 1
      if scanned > 2000 then break end
      local text = cand.text
      if text ~= "" and has_han_char(text) and not seen[text] then
        seen[text] = true
        yield(cand)
      end
    end
    return
  end

  local seg_start = seg.start
  local seg_end = seg._end
  local seen = {}
  local scanned = 0
  for cand in input:iter() do
    scanned = scanned + 1
    if scanned > 2000 then break end
    local genuine = cand:get_genuine()
    local ctype = genuine and genuine.type or cand.type
    if ctype == "ids_reverse" or ctype == "hanzi_result"
       or ctype == "hanzi_component" then
      yield(cand)
    elseif ctx.composition:empty() then
      yield(cand)
    elseif is_comp_seg and cand._start >= seg_start and cand._end <= seg_end
       and is_component_expression(cand.text) and not seen[cand.text] then
      seen[cand.text] = true
      yield(ShadowCandidate(cand, "hanzi_component"))
    end
  end
end

-- ---------------------------------------------------------------------------
-- 导出
-- ---------------------------------------------------------------------------

local function filter_applies_to_segment(seg, env)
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

-- 供纯 Lua 测试使用的内部接口；不影响 Rime 组件。
M._internal = {
  Store = Store,
  store = function() return store_instance end,
  search_components = search_components,
  search_hybrid = search_hybrid,
  get_component_candidates = get_component_candidates,
  get_pinyin_candidates = get_pinyin_candidates,
  build_comment = build_comment,
  ids_of_text = ids_of_text,
  format_ids = format_ids,
  canon = canon,
  utf8_chars = utf8_chars,
  utf8_length = utf8_length,
  segment_alpha_string = segment_alpha_string,
  build_codec = build_codec,
  get_codec = get_codec,
  normalize_component = normalize_component,
  parse_pending_components = parse_pending_components,
  evaluate_rpn_expression = evaluate_rpn_layers,
  is_component_expression = is_component_expression,
  is_component_code_pending = is_component_code_pending,
  has_han_char = has_han_char,
  shorten_last_component_char = shorten_last_component_char,
  build_variant_candidates = build_variant_candidates,
  clear_query_caches = clear_query_caches,
  load_config = load_config,
  leaf_struct_hash = leaf_struct_hash,
}

return M
