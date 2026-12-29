-- ids_reverse/store.lua — IDS5 v6 单文件二进制索引 (`ids_data.bin`) 读取与自定义规则引擎。
--
-- 设计要点：
--   1. 采用 4KB 分页环形缓存与热点节（HOT / LEAVES / ATOMS / LEAF_STRUCT）按需整块加载，
--      兼顾冷启动内存与毫秒级检索。
--   2. 缓存 `string.unpack` 格式串并用位运算解码 64 位倒排位图与 LEAVES 结构哈希。
--   3. 支持加载 `ids_custom.txt` 动态增删部件读音及禁用特定 Unicode 分区。

local function create_store_module(text)
  local M = {}

  -- -------------------------------------------------------------------------
  -- IDS5 v6 节区类型编号
  -- -------------------------------------------------------------------------

  local SEC_CP2ID = 1
  local SEC_ID2CP = 2
  local SEC_HOT = 3
  local SEC_COLD_IDX = 4
  local SEC_ALTS = 5       -- 保留节（IDS5 v6）
  local SEC_LEAVES = 6
  local SEC_ATOMS = 7
  local SEC_COMPSET = 8    -- 保留节（IDS5 v6）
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
  local SEC_LEAF_IDX = 21
  local SEC_ALT_OFF = 22
  local SEC_ALT_DATA = 23
  local SEC_PY_POST_REC = 24
  local SEC_PY_POST_DATA = 25

  local FLAG_ID_SORTED_BY_FREQ = 1

  local NO_TOKEN = text.NO_TOKEN
  local INVALID_ID = text.INVALID_ID
  local canon = text.canon
  local trim = text.trim
  local to_lower_ascii = text.to_lower_ascii
  local BLOCK_ALIAS_MAP = text.BLOCK_ALIAS_MAP
  local log_error = text.log_error

  local function tg_new(cap)
    return { prev = {}, cur = {}, n = 0, cap = cap }
  end

  local function tg_get(c, k)
    local v = c.cur[k]
    if v ~= nil then return v end
    v = c.prev[k]
    if v ~= nil then
      if c.n >= c.cap then
        c.prev = c.cur
        c.cur = {}
        c.n = 0
      end
      c.n = c.n + 1
      c.cur[k] = v
      return v
    end
    return nil
  end

  local function tg_put(c, k, v)
    if c.cur[k] == nil then
      if c.n >= c.cap then
        c.prev = c.cur
        c.cur = {}
        c.n = 0
      end
      c.n = c.n + 1
    end
    c.cur[k] = v
  end

  --- 小端解包、位运算与定长数组格式缓存
  -- -------------------------------------------------------------------------

  local function rd16(blob, off)
    return (string.unpack("<I2", blob, off + 1))
  end

  local function rd32(blob, off)
    return (string.unpack("<I4", blob, off + 1))
  end

  local TOKEN_ARRAY_FORMAT = {}
  local U32_ARRAY_FORMAT = {}
  local U64_ARRAY_FORMAT = {}

  local function array_format(cache, n, unit)
    local fmt = cache[n]
    if not fmt then
      fmt = "<" .. string.rep(unit, n)
      cache[n] = fmt
    end
    return fmt
  end

  -- 预生成单字节尾随零表，用于 O(1) 计算 64 位整数 ctz。
  local BYTE_CTZ = {}
  for i = 1, 255 do
    local b, tz = i, 0
    while (b & 1) == 0 do
      b = b >> 1
      tz = tz + 1
    end
    BYTE_CTZ[i] = tz
  end

  --- 计算非零 64 位无符号整数最低置位的索引（0..63）。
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

  --- 计算 32 位无符号整数置位个数（用于 VAR_OFF 位图 rank 查询）。
  local function popcount32(x)
    x = x - ((x >> 1) & 0x55555555)
    x = (x & 0x33333333) + ((x >> 2) & 0x33333333)
    x = (x + (x >> 4)) & 0x0F0F0F0F
    return ((x * 0x01010101) & 0xFFFFFFFF) >> 24
  end

  --- 与 C++ 对齐的 FNV-1a 32 位叶子序列结构哈希（支持指定前 n 个元素）。
  local function leaf_struct_hash(tokens, n)
    local h = 2166136261
    n = n or #tokens
    h = (h ~ (n & 0xFF)) * 16777619 & 0xFFFFFFFF
    h = (h ~ ((n >> 8) & 0xFF)) * 16777619 & 0xFFFFFFFF
    for i = 1, n do
      local t = tokens[i]
      h = (h ~ (t & 0xFF)) * 16777619 & 0xFFFFFFFF
      h = (h ~ ((t >> 8) & 0xFF)) * 16777619 & 0xFFFFFFFF
    end
    return h
  end

  --- 从内存 blob 中按批解包 `[len:u16][tok_0:u16]...` token 数组。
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

  --- 使用缓存格式串批量解包长度为 n 的 u32 数组。
  local function unpack_u32_slice(slice, n)
    local out = {}
    if n <= 0 then return out end
    if n <= 256 then
      local values = { string.unpack(array_format(U32_ARRAY_FORMAT, n, "I4"),
                                     slice, 1) }
      values[n + 1] = nil
      return values
    end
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

  -- -------------------------------------------------------------------------
  -- 路径解析辅助
  -- -------------------------------------------------------------------------

  local function is_absolute_path(path)
    return path:sub(1, 1) == "/" or path:sub(1, 1) == "\\"
        or path:match("^%a:[/\\]") ~= nil
  end

  local function path_join(a, b)
    local sep = package.config:sub(1, 1)
    if a:sub(-1) == "/" or a:sub(-1) == "\\" then return a .. b end
    return a .. sep .. b
  end

  --- 按用户目录 → 共享目录顺序定位数据文件或自定义词典路径。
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

  -- -------------------------------------------------------------------------
  -- Store 对象定义：分页读取与节区访问
  -- -------------------------------------------------------------------------

  local Store = {}
  Store.__index = Store

  local PAGE_SIZE = 4096
  local PAGE_SHIFT = 12
  local PAGE_MASK = 4095
  local MAX_PAGES = 512 -- 最多常驻 2MB 页缓冲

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

  function Store:decode_u32_array(off, n)
    if n <= 0 then return {} end
    return unpack_u32_slice(self:read_slice(off, n * 4), n)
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

  local function ensure_section_blob(store, field, sec_type)
    local blob = store[field]
    if blob then return blob end
    local sec = store.sections[sec_type]
    store.fh:seek("set", sec.off)
    blob = store.fh:read(sec.len) or ""
    store[field] = blob
    return blob
  end

  function Store:ensure_hot_blob()
    return ensure_section_blob(self, "hot_blob", SEC_HOT)
  end

  function Store:ensure_leaves_blob()
    return ensure_section_blob(self, "leaves_blob", SEC_LEAVES)
  end

  function Store:ensure_atoms_blob()
    return ensure_section_blob(self, "atoms_blob", SEC_ATOMS)
  end

  function Store:ensure_leaf_struct_blob()
    return ensure_section_blob(self, "leaf_struct_blob", SEC_LEAF_STRUCT)
  end

  --- 打开并解析 IDS5 v6 数据文件，可选应用 `ids_custom.txt`。
  function Store.load(path, custom_path)
    local fh, err = io.open(path, "rb")
    if not fh then return nil, err or ("cannot open " .. path) end
    local file_size = fh:seek("end") or 0
    fh:seek("set", 0)
    local hdr = fh:read(32)
    if not hdr or #hdr < 32 or hdr:sub(1, 4) ~= "IDS5" then
      fh:close()
      return nil, "invalid IDS data file"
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
    if magic ~= "IDS5" or version ~= 6 then
      self:close()
      return nil, "old IDS data (" .. tostring(magic) .. " v" .. tostring(version) ..
                  "), please regenerate ids_data.bin"
    end
    self.version = version
    self.flags = flags
    self.id_sorted_by_freq = (flags & FLAG_ID_SORTED_BY_FREQ) ~= 0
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
      local type, _, off, len = string.unpack("<I4I4I8I8", sec_buf, 1 + i * 24)
      if off + len > file_size or off > file_size then
        self:close()
        return nil, "bad section"
      end
      self.sections[type] = { off = off, len = len }
    end

    local required = {
      SEC_CP2ID, SEC_ID2CP, SEC_HOT, SEC_COLD_IDX, SEC_LEAVES, SEC_ATOMS,
      SEC_COLD, SEC_POST, SEC_KEY_LOOKUP, SEC_TOKENS, SEC_PY, SEC_PY_CHAR,
      SEC_KEY_REC, SEC_LEAF_STRUCT, SEC_TOK_CANON,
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
    if self.leaf_struct_count < self.num_chars then
      self:close()
      return nil, "bad LEAF_STRUCT section"
    end
    if self.sections[SEC_LEAF_IDX] then
      self.leaf_idx_off = self.sections[SEC_LEAF_IDX].off
      self.leaf_idx_len = self.sections[SEC_LEAF_IDX].len
    end
    if self.sections[SEC_ALT_OFF] and self.sections[SEC_ALT_DATA] then
      local mask_words = (self.num_chars + 31) >> 5
      if self.sections[SEC_ALT_OFF].len >= mask_words * 4 then
        self.alt_off_sec_off = self.sections[SEC_ALT_OFF].off
        self.alt_off_sec_len = self.sections[SEC_ALT_OFF].len
        self.alt_mask_words = mask_words
        self.alt_data_sec_off = self.sections[SEC_ALT_DATA].off
        self.alt_data_sec_len = self.sections[SEC_ALT_DATA].len
      end
    end

    self.hot_cache = tg_new(1024)
    self.literal_token_cache = {}
    self.cold_cache = tg_new(512)
    self.leaves_cache = tg_new(2048)
    self.atoms_cache = tg_new(2048)
    self.variants_cache = tg_new(2048)
    self.alt_trees_cache = tg_new(2048)
    self.term_words_cache = tg_new(128)
    self.allowed_words_cache = {}
    self.token_atomics_cache = {}
    self.pinyin_group_cache = {}

    self:parse_tokens()
    self:parse_py()
    self:parse_py_post()
    if not self:parse_py_char() then
      self:close()
      return nil, "bad PY_CHAR section"
    end
    self:parse_key_recs()
    if self.num_key_recs ~= self.num_keys then
      self:close()
      return nil, "bad KEY_REC section"
    end
    self:parse_atomic_set()
    self.custom_disabled_blocks = {}
    if custom_path and custom_path ~= "" then
      self:apply_custom_rules(custom_path)
    end
    return self
  end

  -- -------------------------------------------------------------------------
  -- 字符元数据与热/冷记录读取
  -- -------------------------------------------------------------------------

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

  function Store:hot_char_token(id)
    if id >= self.num_chars then return NO_TOKEN end
    local hb = self:ensure_hot_blob()
    return (string.unpack("<I2", hb, id * 16 + 5))
  end

  function Store:hot(id)
    if id >= self.num_chars then
      return { freq = 0, char_token = NO_TOKEN, depth = 0,
               block = 0, leaf_off = 0, atom_off = 0 }
    end
    local hit = tg_get(self.hot_cache, id)
    if hit then return hit end
    local hb = self:ensure_hot_blob()
    local freq, char_token, depth, block, leaf_off, atom_off =
        string.unpack("<I4I2I1I1I4I4", hb, id * 16 + 1)
    local rec = { freq = freq, char_token = char_token,
                  depth = depth, block = block,
                  leaf_off = leaf_off, atom_off = atom_off }
    tg_put(self.hot_cache, id, rec)
    return rec
  end

  function Store:cold_idx(id)
    return self:rd32(self.cold_idx_off + id * 4)
  end

  function Store:cold(id)
    if id >= self.num_chars then return "", "" end
    local hit = tg_get(self.cold_cache, id)
    if hit then return hit[1], hit[2] end
    local cold_off = self:cold_idx(id)
    local p = self.cold_off + cold_off
    local py_len = self:rd16(p)
    local py = py_len > 0 and self:read_slice(p + 2, py_len) or ""
    p = p + 2 + py_len
    local ids_len = self:rd16(p)
    local ids = ids_len > 0 and self:read_slice(p + 2, ids_len) or ""
    tg_put(self.cold_cache, id, { py, ids })
    return py, ids
  end

  function Store:leaves(id)
    if id >= self.num_chars then return {} end
    local hit = tg_get(self.leaves_cache, id)
    if hit then return hit end
    local hb = self:ensure_hot_blob()
    local leaf_off = string.unpack("<I4", hb, id * 16 + 9)
    local out = unpack_blob_tokens(self:ensure_leaves_blob(), leaf_off)
    tg_put(self.leaves_cache, id, out)
    return out
  end

  function Store:atomics(id)
    if id >= self.num_chars then return {} end
    local hit = tg_get(self.atoms_cache, id)
    if hit then return hit end
    local hb = self:ensure_hot_blob()
    local atom_off = string.unpack("<I4", hb, id * 16 + 13)
    local out = unpack_blob_tokens(self:ensure_atoms_blob(), atom_off)
    tg_put(self.atoms_cache, id, out)
    return out
  end

  --- 懒建 LEAF_STRUCT 存在位图 (64KB) 与 12-bit 哈希前缀桶，加速缺失剪枝与二分定位。
  function Store:ensure_leaf_struct_index()
    if self.leaf_struct_filter then
      return self.leaf_struct_blob, self.leaf_struct_filter,
             self.leaf_bucket_lo, self.leaf_bucket_hi
    end
    local lsb = self:ensure_leaf_struct_blob()
    if self.leaf_idx_off and self.leaf_idx_len == 8192 * 8 + 4096 * 8 then
      local buf = self:read_slice(self.leaf_idx_off, self.leaf_idx_len)
      local sunpack = string.unpack
      local filt, blo, bhi = {}, {}, {}
      local u64_fmt = array_format(U64_ARRAY_FORMAT, 256, "I8")
      local pos = 0
      for base = 0, 8191, 256 do
        local vals = { sunpack(u64_fmt, buf, pos + 1) }
        for i = 1, 256 do filt[base + i] = vals[i] end
        pos = pos + 2048
      end
      local u32_fmt = array_format(U32_ARRAY_FORMAT, 256, "I4")
      for base = 0, 4095, 256 do
        local vals = { sunpack(u32_fmt, buf, pos + 1) }
        for i = 1, 256 do blo[base + i] = vals[i] end
        pos = pos + 1024
      end
      for base = 0, 4095, 256 do
        local vals = { sunpack(u32_fmt, buf, pos + 1) }
        for i = 1, 256 do bhi[base + i] = vals[i] end
        pos = pos + 1024
      end
      self.leaf_struct_filter = filt
      self.leaf_bucket_lo = blo
      self.leaf_bucket_hi = bhi
      return lsb, filt, blo, bhi
    end
    local cnt = self.leaf_struct_count
    -- 524,288 bits (8192 * 64-bit) 位图过滤器，拒绝约 88% 无效哈希组合（O(1) 无解包）。
    local filt = {}
    for w = 1, 8192 do filt[w] = 0 end
    local blo, bhi = {}, {}
    local pos, rem, idx = 4, cnt, 0
    local sunpack = string.unpack
    local fmt_cache = U32_ARRAY_FORMAT
    while rem > 0 do
      local batch = rem < 128 and rem or 128
      local fmt = fmt_cache[batch * 2]
      if not fmt then
        fmt = "<" .. string.rep("I4", batch * 2)
        fmt_cache[batch * 2] = fmt
      end
      local vals = { sunpack(fmt, lsb, pos + 1) }
      for j = 1, batch * 2, 2 do
        local h = vals[j]
        local slot = ((h ~ (h >> 13)) & 0x7FFFF)
        local wi = (slot >> 6) + 1
        filt[wi] = filt[wi] | (1 << (slot & 63))
        local b = (h >> 20) + 1
        if not blo[b] then blo[b] = idx end
        bhi[b] = idx + 1
        idx = idx + 1
      end
      pos = pos + batch * 8
      rem = rem - batch
    end
    self.leaf_struct_filter = filt
    self.leaf_bucket_lo = blo
    self.leaf_bucket_hi = bhi
    return lsb, filt, blo, bhi
  end

  function Store:ensure_alt_trees()
    if self.alt_trees_ready then
      return self.alt_mask_blob ~= nil
    end
    self.alt_trees_ready = true
    if not self.alt_off_sec_off or not self.alt_data_sec_off then
      return false
    end
    local mb = self:read_slice(self.alt_off_sec_off, self.alt_off_sec_len)
    local db = self:read_slice(self.alt_data_sec_off, self.alt_data_sec_len)
    local mw = self.alt_mask_words
    local prefix = { [0] = 0 }
    local sum = 0
    for i = 0, mw - 1 do
      local w = rd32(mb, i * 4)
      if w ~= 0 then sum = sum + popcount32(w) end
      prefix[i + 1] = sum
    end
    self.alt_mask_blob = mb
    self.alt_data_blob = db
    self.alt_prefix = prefix
    return true
  end

  local ALT_EMPTY = {}

  --- 读取汉字 id 的兼容拆法树列表：{{ leaves = {...}, atoms = {...} }, ...}。
  function Store:alt_trees(id)
    if id >= self.num_chars or not self:ensure_alt_trees() then
      return ALT_EMPTY
    end
    local hit = tg_get(self.alt_trees_cache, id)
    if hit then return hit end
    local word = id >> 5
    local bit = id & 31
    local mb = self.alt_mask_blob
    local w = rd32(mb, word * 4)
    if (w & (1 << bit)) == 0 then
      tg_put(self.alt_trees_cache, id, ALT_EMPTY)
      return ALT_EMPTY
    end
    local rank = self.alt_prefix[word]
    if bit > 0 then
      rank = rank + popcount32(w & ((1 << bit) - 1))
    end
    local off = rd32(mb, (self.alt_mask_words + rank) * 4)
    local db = self.alt_data_blob
    local cnt = rd16(db, off)
    local pos = off + 2
    local out = {}
    local sunpack = string.unpack
    for i = 1, cnt do
      local ln = rd16(db, pos)
      pos = pos + 2
      local leaves
      if ln == 0 then
        leaves = {}
      elseif ln <= 256 then
        leaves = { sunpack(array_format(TOKEN_ARRAY_FORMAT, ln, "I2"), db, pos + 1) }
        leaves[ln + 1] = nil
      else
        leaves = unpack_blob_tokens(db, pos - 2)
      end
      pos = pos + ln * 2
      local an = rd16(db, pos)
      pos = pos + 2
      local atoms
      if an == 0 then
        atoms = {}
      elseif an <= 256 then
        atoms = { sunpack(array_format(TOKEN_ARRAY_FORMAT, an, "I2"), db, pos + 1) }
        atoms[an + 1] = nil
      else
        atoms = unpack_blob_tokens(db, pos - 2)
      end
      pos = pos + an * 2
      out[i] = { leaves = leaves, atoms = atoms }
    end
    tg_put(self.alt_trees_cache, id, out)
    return out
  end

  --- 按小规模升序数组比对 tokens[1..want_n] 是否等于已排序的 want[1..want_n]。
  local function sorted_tokens_match(src, want, want_n, tok_canon, got)
    if #src ~= want_n then return false end
    if tok_canon then
      for j = 1, want_n do
        local t = src[j]
        got[j] = tok_canon[t] or t
      end
    else
      for j = 1, want_n do got[j] = src[j] end
    end
    if want_n == 2 then
      if got[1] > got[2] then got[1], got[2] = got[2], got[1] end
    elseif want_n == 3 then
      local a, b, c = got[1], got[2], got[3]
      if a > b then a, b = b, a end
      if b > c then b, c = c, b end
      if a > b then a, b = b, a end
      got[1], got[2], got[3] = a, b, c
    elseif want_n == 4 then
      local a, b, c, d = got[1], got[2], got[3], got[4]
      if a > b then a, b = b, a end
      if c > d then c, d = d, c end
      if a > c then a, c = c, a end
      if b > d then b, d = d, b end
      if b > c then b, c = c, b end
      got[1], got[2], got[3], got[4] = a, b, c, d
    elseif want_n > 4 then
      table.sort(got)
    end
    for j = 1, want_n do
      if got[j] ~= want[j] then return false end
    end
    return true
  end

  --- 对已规范化且升序排列的 tokens[1..want_n] 检索同构汉字；主拆法写入 out，兼容拆法写入 alt_out。
  function Store:lookup_sorted_leaf_structure(want, want_n, out, seen, got_buf,
                                             alt_out, alt_seen)
    if want_n == 0 then return out end
    local hash = leaf_struct_hash(want, want_n)
    local lsb, filt, blo, bhi = self:ensure_leaf_struct_index()
    local slot = ((hash ~ (hash >> 13)) & 0x7FFFF)
    if (filt[(slot >> 6) + 1] & (1 << (slot & 63))) == 0 then
      return out
    end
    local bucket = (hash >> 20) + 1
    local lo = blo[bucket]
    if not lo or lo == 0xFFFFFFFF then return out end
    local hi = bhi[bucket]
    while lo < hi do
      local mid = lo + (hi - lo) // 2
      local h = rd32(lsb, 4 + mid * 8)
      if h < hash then lo = mid + 1 else hi = mid end
    end
    local got = want_n <= 4 and (got_buf or {}) or {}
    local tok_canon = self.tok_canon
    local limit_cnt = self.leaf_struct_count
    for i = lo, limit_cnt - 1 do
      local base = 4 + i * 8
      if rd32(lsb, base) ~= hash then break end
      local id = rd32(lsb, base + 4)
      if sorted_tokens_match(self:leaves(id), want, want_n, tok_canon, got) then
        if not out then out = {} end
        if not seen or not seen[id] then
          if seen then seen[id] = true end
          out[#out + 1] = id
        end
      else
        local alts = self:alt_trees(id)
        for ai = 1, #alts do
          if sorted_tokens_match(alts[ai].leaves, want, want_n, tok_canon, got) then
            local target = alt_out or out
            local tseen = alt_out and alt_seen or seen
            if not target then
              if alt_out then alt_out = {} else out = {} end
              target = alt_out or out
            end
            if not tseen or not tseen[id] then
              if tseen then tseen[id] = true end
              target[#target + 1] = id
            end
            break
          end
        end
      end
    end
    return out
  end

  --- 按规范化后的叶子多重集哈希二分检索同构汉字。
  function Store:lookup_leaf_structure(tokens)
    local out = {}
    if not tokens or #tokens == 0 then return out end
    local want = {}
    for i = 1, #tokens do want[i] = self:canon_token(tokens[i]) end
    table.sort(want)
    return self:lookup_sorted_leaf_structure(want, #want, out, nil, nil)
  end

  --- 按规范化后的叶子多重集哈希分别返回主拆法与兼容拆法同构汉字 ID 列表。
  function Store:lookup_leaf_structure_split(tokens)
    local out, alt_out = {}, {}
    if not tokens or #tokens == 0 then return out, alt_out end
    local want = {}
    for i = 1, #tokens do want[i] = self:canon_token(tokens[i]) end
    table.sort(want)
    self:lookup_sorted_leaf_structure(want, #want, out, {}, nil, alt_out, {})
    return out, alt_out
  end

  -- -------------------------------------------------------------------------
  -- 词表 / 拼音索引 / 倒排键值表解析
  -- -------------------------------------------------------------------------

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
    self.py_names = {}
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
      self.py_names[#self.py_names + 1] = py
      self.valid_pinyins[py] = true
    end
    return true
  end

  function Store:parse_py_post()
    local rsec = self.sections[SEC_PY_POST_REC]
    local dsec = self.sections[SEC_PY_POST_DATA]
    if not rsec or not dsec or rsec.len < 4 then
      self.has_py_post = false
      return
    end
    local buf = self:read_slice(rsec.off, rsec.len)
    local npy = rd16(buf, 0)
    local lookup_bytes = (npy + 1) * 4
    if npy ~= #self.py_names or rsec.len < 4 + lookup_bytes then
      self.has_py_post = false
      return
    end
    self.py_post_data_off = dsec.off
    local entries_off = 4 + lookup_bytes
    local total_entries = rd32(buf, 4 + npy * 4)
    if entries_off + total_entries * 12 > #buf then
      self.has_py_post = false
      return
    end
    self.py_post_entries = {}
    for i = 0, total_entries - 1 do
      local m, kind, _, full_off, full_cnt =
          string.unpack("<I1I1I2I4I4", buf, 1 + entries_off + i * 12)
      self.py_post_entries[i] = {
        mult = m, kind = kind, head_off = 0, head_cnt = 0,
        full_off = full_off, full_cnt = full_cnt,
        base_off = self.py_post_data_off,
      }
    end
    self.py_post_ranges = {}
    for i = 0, npy - 1 do
      local b = rd32(buf, 4 + i * 4)
      local e = rd32(buf, 4 + (i + 1) * 4)
      self.py_post_ranges[self.py_names[i + 1]] = { b, e }
    end
    self.has_py_post = true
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

  -- PY_CHAR 每个拼音列表已按 (-freq, id) 预排；仅需前 limit 项时避免解码尾部条目。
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

  -- -------------------------------------------------------------------------
  -- 倒排记录 (POST) 与异体字查询
  -- -------------------------------------------------------------------------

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
                full_cnt = full_cnt, base_off = self.post_off }
        self.key_recs[i] = rec
      end
      if rec.mult == mult then return rec end
    end
    return nil
  end

  function Store:has_post(token)
    if self:find_key_by_token(token, 1) ~= nil then return true end
    local ct = self:canon_token(token)
    return ct ~= token and self:find_key_by_token(ct, 1) ~= nil
  end

  function Store:find_py_post(py, mult)
    if not self.has_py_post or not self.py_post_ranges then return nil end
    local rng = self.py_post_ranges[py]
    if not rng then return nil end
    for i = rng[1], rng[2] - 1 do
      local rec = self.py_post_entries[i]
      if rec and rec.mult == mult then return rec end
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
    return unpack_u32_slice(self:read_slice(self.post_off + entry.head_off, n * 4), n)
  end

  function Store:head_ids_slice(entry, offset0, count)
    local rem = entry.head_cnt - (offset0 or 0)
    if rem <= 0 then return {} end
    local n = (count and count < rem) and count or rem
    if n <= 0 then return {} end
    return unpack_u32_slice(
        self:read_slice(self.post_off + entry.head_off + (offset0 or 0) * 4, n * 4), n)
  end

  --- 解码并缓存大集合 key 的 64 位倒排位图数组。
  function Store:get_words(entry)
    local w = entry._words
    if w then return w end
    w = {}
    local words_count = (self.num_chars + 63) >> 6
    local slice = self:read_slice((entry.base_off or self.post_off) + entry.full_off,
                                  words_count * 8)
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
    local base_off = entry.base_off or self.post_off
    if entry.kind == 0 then
      local lo, hi = 0, entry.full_cnt - 1
      local base = base_off + entry.full_off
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
    local base = base_off + entry.full_off
    local word = self:rd64(base + (id >> 6) * 8)
    return ((word >> (id & 63)) & 1) ~= 0
  end

  function Store:for_each_full(entry, f)
    if entry.kind == 0 then
      local base = (entry.base_off or self.post_off) + entry.full_off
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

  --- 将同义多个 key_rec（同一检索项下的各重数/变体记录）折叠为单张 OR 位图并缓存。
  function Store:fold_entries_words(entries, cache_key)
    if #entries == 1 and entries[1].kind == 1 then
      return self:get_words(entries[1])
    end
    local cache = self.term_words_cache
    if cache_key and cache then
      local hit = tg_get(cache, cache_key)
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
        local slice = self:read_slice((e.base_off or self.post_off) + e.full_off,
                                      e.full_cnt * 4)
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
      tg_put(cache, cache_key, w)
    end
    return w
  end

  --- 预构建并缓存 disabled_blocks 对应的允许字 ID 64 位位图。
  function Store:allowed_words(disabled_blocks, cache_key)
    if not disabled_blocks or next(disabled_blocks) == nil then return nil end
    local ck = cache_key or ""
    local hit = self.allowed_words_cache[ck]
    if hit then return hit end
    local words_count = (self.num_chars + 63) >> 6
    local n = self.num_chars
    local hb = self:ensure_hot_blob()
    local sbyte = string.byte
    local out = {}
    local id = 0
    for w = 1, words_count do
      local word = 0
      local lim = n - id
      if lim > 64 then lim = 64 end
      for b = 0, lim - 1 do
        local blk = sbyte(hb, (id + b) * 16 + 8) or 0
        if not disabled_blocks[blk] then
          word = word | (1 << b)
        end
      end
      out[w] = word
      id = id + 64
    end
    self.allowed_words_cache[ck] = out
    return out
  end

  --- 读取汉字 id 的异体字 ID 列表。
  function Store:variants(id)
    if id >= self.num_chars or not self.var_mask_off then return {} end
    local hit = tg_get(self.variants_cache, id)
    if hit then return hit end
    local word = id >> 5
    local bit = id & 31
    local w = self:rd32(self.var_mask_off + word * 4)
    if (w & (1 << bit)) == 0 then
      local empty = {}
      tg_put(self.variants_cache, id, empty)
      return empty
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
    tg_put(self.variants_cache, id, out)
    return out
  end

  -- -------------------------------------------------------------------------
  -- ids_custom.txt 用户自定义规则加载
  -- -------------------------------------------------------------------------

  local function remove_token_from_list(list, token)
    for i = #list, 1, -1 do
      if list[i] == token then table.remove(list, i) end
    end
  end

  function Store:apply_custom_rules(path)
    local f = io.open(path, "r")
    if not f then return end

    local function append_unique_token(list, t)
      if t == nil then return end
      for _, v in ipairs(list) do if v == t then return end end
      list[#list + 1] = t
    end

    local function add_token_pair(list, comp)
      append_unique_token(list, self:find_token(comp))
      local c = canon(comp)
      if c ~= comp then append_unique_token(list, self:find_token(c)) end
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

    local function is_toned_pinyin_key(py)
      return py ~= nil and py:match("^[a-z]+[1-5]$") ~= nil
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
          if not is_toned_pinyin_key(del_py) then
            log_error("ids_reverse: custom pinyin must use tone digit 1-5: "
                      .. tokens[1])
          else
            self.py_map[del_py] = nil
            self.valid_pinyins[del_py] = nil
            if self.py_post_ranges then self.py_post_ranges[del_py] = nil end
          end
        elseif #tokens >= 2 then
          local comp = tokens[1]
          local has_del, has_override = false, false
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
                if not is_toned_pinyin_key(del_py) then
                  log_error("ids_reverse: custom pinyin must use tone digit "
                            .. "1-5: " .. tok)
                else
                  if self.py_post_ranges then
                    self.py_post_ranges[del_py] = nil
                  end
                  local list = self.py_map[del_py]
                  if list then
                    remove_token_pair(list, comp)
                    if #list == 0 then self.py_map[del_py] = nil end
                  end
                end
              end
            end
          elseif has_override then
            local keys = {}
            for py in pairs(self.py_map) do keys[#keys + 1] = py end
            for _, py in ipairs(keys) do
              local list = self.py_map[py]
              local before = #list
              remove_token_pair(list, comp)
              if #list ~= before and self.py_post_ranges then
                self.py_post_ranges[py] = nil
              end
            end
            for k = 2, #tokens do
              local tok = tokens[k]
              local py = tok:sub(1, 1) == "=" and tok:sub(2) or tok
              py = to_lower_ascii(py)
              if not is_toned_pinyin_key(py) then
                if py ~= "" then
                  log_error("ids_reverse: custom pinyin must use tone digit "
                            .. "1-5: " .. py)
                end
              else
                if self.py_post_ranges then self.py_post_ranges[py] = nil end
                self.py_map[py] = self.py_map[py] or {}
                add_token_pair(self.py_map[py], comp)
                self.valid_pinyins[py] = true
              end
            end
          else
            for k = 2, #tokens do
              local py = to_lower_ascii(tokens[k])
              if not is_toned_pinyin_key(py) then
                log_error("ids_reverse: custom pinyin must use tone digit "
                          .. "1-5: " .. tokens[k])
              else
                if self.py_post_ranges then self.py_post_ranges[py] = nil end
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

  -- -------------------------------------------------------------------------
  -- 单例 Store 管理
  -- -------------------------------------------------------------------------

  local store_instance = nil

  --- 按当前配置打开并复用单例 Store，同时同步 `-block` 禁用配置。
  function M.ensure_store(config)
    local data = resolve_data_path(config.data_path)
    local custom = ""
    if config.custom_path and config.custom_path ~= "" then
      custom = resolve_data_path(config.custom_path)
    end
    -- 与 C++ IdsStore 单例保持一致：进程内首次成功加载后不再按路径重载。
    if store_instance then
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

  M.Store = Store
  M.store = function() return store_instance end
  M.ctz64 = ctz64
  M.popcount32 = popcount32
  M.leaf_struct_hash = leaf_struct_hash
  M.resolve_data_path = resolve_data_path

  return M
end

return create_store_module
