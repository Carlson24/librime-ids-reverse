-- ids_reverse/search.lua — 部件分解、倒排求交、结构匹配、多策略排序与 RPN 部件代数引擎。
--
-- 承担两套检字引擎的核心算法：
--   1. I 模式 (`search_components`)：纯字母拼写切分 -> 前缀/音节 token 展开 -> 顶层叶子结构与原子分布双重打分。
--   2. O 模式 (`search_hybrid`)：逆波兰表达式 (`+` `-` `!`) 求值 -> 部件交集 / 排他过滤 -> 部件频次与字形加权排序。
--   3. 增量选部 (`get_pinyin_candidates` / `get_component_candidates`)：从 PY_CHAR / PY 映射按字频提取候选部件。

local function create_search_module(text, store_mod)
  local M = {}

  local INVALID_ID = text.INVALID_ID
  local NO_TOKEN = text.NO_TOKEN
  local CANON_EQUIV = text.CANON_EQUIV
  local ascii_lower = text.ascii_lower
  local is_ascii_code_only = text.is_ascii_code_only
  local decode_next = text.decode_next
  local cp_to_utf8 = text.cp_to_utf8
  local utf8_chars = text.utf8_chars
  local utf8_length = text.utf8_length
  local has_han_char = text.has_han_char
  local canon = text.canon
  local is_component_char = text.is_component_char
  local operator_canonical = text.operator_canonical
  local DEFAULT_OPERATORS = text.DEFAULT_OPERATORS
  local boost_exact_structure = text.boost_exact_structure
  local boost_exact_order = text.boost_exact_order
  local EXACT_ALT_PENALTY = text.EXACT_ALT_PENALTY
  local boost_alt_exact_structure = text.boost_alt_exact_structure
  local boost_alt_exact_order = text.boost_alt_exact_order
  local ctz64 = store_mod.ctz64

  -- 不可再拆分的原子部件白名单（用于部件减法 `-` 与字符串回退分解时的深度截止）。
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
    ["⺾"] = true, ["⺬"] = true, ["衣"] = true, ["⻐"] = true, ["⻠"] = true,
    ["⺰"] = true, ["犬"] = true, ["⻌"] = true, ["⻖"] = true, ["⺩"] = true,
    ["⺙"] = true, ["⺹"] = true, ["网"] = true, ["⺉"] = true, ["⺶"] = true,
    ["㇒"] = true, ["㇐"] = true, ["㇑"] = true, ["㇔"] = true, ["㇏"] = true,
    ["㇀"] = true, ["乛"] = true, ["亅"] = true,
  }

  local MAX_TOKENS_PER_TERM = 16
  local MAX_RANK_EXACT_TOKENS = 256
  local MAX_RANK_PREFIX_TOKENS = 64
  local MAX_EXACT_COMBINATIONS = 4096
  local MAX_COMPONENT_FRONT = 256

  local function rd32_buf(buf, off)
    return (string.unpack("<I4", buf, off + 1))
  end

  local function strip_space(s)
    return (s:gsub("[ \t\r\n]", ""))
  end

  local function contains_contiguous_slice(hay, n_hay, needle, n_needle, canon_store)
    if n_needle <= 0 or n_needle > n_hay then return false end
    local first = needle[1]
    for pos = 1, n_hay - n_needle + 1 do
      local v = canon_store and canon_store:canon_token(hay[pos]) or hay[pos]
      if v == first then
        local ok = true
        for k = 2, n_needle do
          local vk = canon_store and canon_store:canon_token(hay[pos + k - 1])
                     or hay[pos + k - 1]
          if vk ~= needle[k] then ok = false; break end
        end
        if ok then return true, pos end
      end
    end
    return false
  end

  local function sequence_order_bonus(seq, n_seq, target, n_target, canon_store,
                                      exact_same, exact_rev,
                                      prefix_val, contig_val, subseq_val)
    if n_seq <= 0 or n_seq > n_target then return 0 end
    if n_seq == n_target then
      local same_order = true
      for i = 1, n_seq do
        local vt = canon_store and canon_store:canon_token(target[i]) or target[i]
        if vt ~= seq[i] then same_order = false; break end
      end
      if same_order then return exact_same end
      if exact_rev > 0 then
        local reverse_order = true
        for i = 1, n_seq do
          local vt = canon_store and canon_store:canon_token(target[n_target - i + 1])
                     or target[n_target - i + 1]
          if vt ~= seq[i] then reverse_order = false; break end
        end
        if reverse_order then return exact_rev end
      end
      return 0
    end
    if n_seq < 2 or (prefix_val <= 0 and contig_val <= 0 and subseq_val <= 0) then
      return 0
    end
    local ok, pos = contains_contiguous_slice(target, n_target, seq, n_seq,
                                              canon_store)
    if ok then
      return pos == 1 and prefix_val or contig_val
    end
    if subseq_val > 0 then
      local j = 1
      for i = 1, n_target do
        local vt = canon_store and canon_store:canon_token(target[i]) or target[i]
        if vt == seq[j] then
          j = j + 1
          if j > n_seq then return subseq_val end
        end
      end
    end
    return 0
  end

  local function add_count(map, key)
    map[key] = (map[key] or 0) + 1
  end

  -- -------------------------------------------------------------------------
  -- 有界查询缓存（分段缓存 / 部件前缀缓存 / 整句检索缓存）
  -- -------------------------------------------------------------------------

  local function cache_new(limit)
    return { prev = {}, cur = {}, n = 0, cap = limit or 64 }
  end

  local prefix_cache = cache_new(64)
  local hybrid_cache = cache_new(64)

  local function cache_get(cache, key)
    local v = cache.cur[key]
    if v ~= nil then return v end
    v = cache.prev[key]
    if v ~= nil then
      if cache.n >= cache.cap then
        cache.prev = cache.cur
        cache.cur = {}
        cache.n = 0
      end
      cache.n = cache.n + 1
      cache.cur[key] = v
      return v
    end
    return nil
  end

  local function cache_put(cache, key, value, limit)
    if limit and limit > cache.cap then cache.cap = limit end
    if cache.cur[key] == nil then
      if cache.n >= cache.cap then
        cache.prev = cache.cur
        cache.cur = {}
        cache.n = 0
      end
      cache.n = cache.n + 1
    end
    cache.cur[key] = value
  end

  --- 清空全局查询缓存与 Codec 分段缓存（切换方案或重载测试时调用）。
  function M.clear_query_caches(codec_mod)
    if codec_mod and codec_mod.clear_cache then codec_mod.clear_cache() end
    for _, cache in ipairs({ prefix_cache, hybrid_cache }) do
      cache.prev = {}
      cache.cur = {}
      cache.n = 0
    end
  end

  local function disabled_cache_key(disabled)
    if not disabled or next(disabled) == nil then return "" end
    local ks = {}
    for b in pairs(disabled) do ks[#ks + 1] = b end
    table.sort(ks)
    return ":blk=" .. table.concat(ks, ",")
  end

  local function filter_blocks(store, ids, disabled_blocks)
    if not disabled_blocks or #ids == 0 then return ids end
    local out = {}
    for _, id in ipairs(ids) do
      if not disabled_blocks[store:hot_block(id)] then
        out[#out + 1] = id
      end
    end
    return out
  end

  -- -------------------------------------------------------------------------
  -- 部件归一化、字形分解与位图求交
  -- -------------------------------------------------------------------------

  --- 将用户输入项（编码或单字/偏旁）归一为规范部件名。
  --- 传入 codec 时先做输入编码解码（I 模式）；O 模式直接按汉字部件归一。
  function M.normalize_component(store, raw, codec)
    local s = strip_space(raw)
    if s == "" then return s end
    if codec then
      local decoded = codec:decode_exact(s)
      if #decoded > 0 then return canon(decoded[1]) end
    end
    return canon(s)
  end

  --- I 模式拼音项归一化：无调编码可能映射多个带调拼音时保留原始编码，
  --- 让后续查询合并所有声调，而不是只取首个拼音。
  local function normalize_pinyin_term(raw, codec)
    local s = strip_space(raw)
    if s == "" then return s end
    local lower = ascii_lower(s)
    local decoded = codec:decode_exact(lower)
    if #decoded == 1 then return canon(decoded[1]) end
    if #decoded > 1 then return canon(lower) end
    return canon(s)
  end

  local function top_leaves_by_id(store, id, preserve_glyph)
    local leaves = {}
    if id == INVALID_ID then return leaves end
    for _, t in ipairs(store:leaves(id)) do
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

  -- 原始字形分解节点：保留 LEAVES 原始 token，用于“输入原生偏旁时优先匹配同形字”排序。
  local function get_literal_token_nodes(store, token, cache, depth)
    local depth_cache = cache[depth]
    if not depth_cache then
      depth_cache = {}
      cache[depth] = depth_cache
    end
    local hit = depth_cache[token]
    if hit then return hit end
    local nodes = { token }
    if depth <= 2 and not store:is_atomic_token(store:canon_token(token)) then
      local cp = store:token_cp_of(token)
      local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
      if id ~= INVALID_ID then
        local leaves = store:leaves(id)
        if #leaves > 1 then
          for i = 1, #leaves do
            local child = leaves[i]
            if child ~= token then
              local sub = get_literal_token_nodes(store, child, cache, depth + 1)
              for j = 1, #sub do
                nodes[#nodes + 1] = sub[j]
              end
            end
          end
        end
      end
    end
    depth_cache[token] = nodes
    return nodes
  end

  local function literal_hits(store, id, q_lit, cache, hit_buf)
    local q_idx = q_lit.idx
    local q_need = q_lit.need
    local nq = q_lit.n
    for i = 1, nq do hit_buf[i] = 0 end
    local leaves = store:leaves(id)
    for li = 1, #leaves do
      local nodes = get_literal_token_nodes(store, leaves[li], cache, 0)
      for ni = 1, #nodes do
        local qi = q_idx[nodes[ni]]
        if qi then
          hit_buf[qi] = hit_buf[qi] + 1
        end
      end
    end
    local hits = 0
    for i = 1, nq do
      local need = q_need[i]
      local got = hit_buf[i]
      hits = hits + (need < got and need or got)
    end
    return hits
  end

  local function bitmap_intersect_words(store, term_words, disabled_blocks,
                                        max_keep, allowed_words, ex_words)
    local words_count = (store.num_chars + 63) >> 6
    local num_chars = store.num_chars
    local n_terms = #term_words
    local all_single = true
    for i = 1, n_terms do
      if #term_words[i] ~= 1 then all_single = false; break end
    end
    local result = {}
    local use_block_chk = not allowed_words and disabled_blocks ~= nil
    local function emit_word(acc, w)
      local base_id = (w - 1) * 64
      while acc ~= 0 do
        local lsb = acc & -acc
        local id = base_id + ctz64(lsb)
        if id < num_chars then
          if not use_block_chk or not disabled_blocks[store:hot_block(id)] then
            result[#result + 1] = id
            if max_keep and #result >= max_keep then return true end
          end
        end
        acc = acc ~ lsb
      end
      return false
    end

    if all_single then
      if n_terms == 2 then
        local w1, w2 = term_words[1][1], term_words[2][1]
        for w = 1, words_count do
          local acc = w1[w] & w2[w]
          if allowed_words then acc = acc & allowed_words[w] end
          if ex_words then acc = acc & (~ex_words[w]) end
          if acc ~= 0 and emit_word(acc, w) then return result end
        end
      elseif n_terms == 3 then
        local w1, w2, w3 = term_words[1][1], term_words[2][1], term_words[3][1]
        for w = 1, words_count do
          local acc = w1[w] & w2[w] & w3[w]
          if allowed_words then acc = acc & allowed_words[w] end
          if ex_words then acc = acc & (~ex_words[w]) end
          if acc ~= 0 and emit_word(acc, w) then return result end
        end
      else
        local s1 = term_words[1][1]
        for w = 1, words_count do
          local acc = s1[w]
          if allowed_words then acc = acc & allowed_words[w] end
          if ex_words then acc = acc & (~ex_words[w]) end
          if acc ~= 0 then
            for i = 2, n_terms do
              acc = acc & term_words[i][1][w]
              if acc == 0 then break end
            end
            if acc ~= 0 and emit_word(acc, w) then return result end
          end
        end
      end
      return result
    end

    for w = 1, words_count do
      local tw1 = term_words[1]
      local acc = tw1[1][w]
      for j = 2, #tw1 do acc = acc | tw1[j][w] end
      if allowed_words then acc = acc & allowed_words[w] end
      if ex_words then acc = acc & (~ex_words[w]) end
      if acc ~= 0 then
        for i = 2, n_terms do
          local twi = term_words[i]
          local v = twi[1][w]
          for j = 2, #twi do v = v | twi[j][w] end
          acc = acc & v
          if acc == 0 then break end
        end
        if acc ~= 0 and emit_word(acc, w) then return result end
      end
    end
    return result
  end

  local function keys_for_term(store, term, count, codec, allow_prefix,
                               use_py_post)
    local keys = {}
    local function add_token(t)
      local e = store:find_key_by_token(t, count)
      if not e and count > 1 then e = store:find_key_by_token(t, 1) end
      if e then keys[#keys + 1] = e end
    end
    local function add_py_post(py)
      if not use_py_post or not store.has_py_post then return false end
      local m = count > 4 and 4 or count
      local e = store:find_py_post(py, m)
      if e then
        keys[#keys + 1] = e
        return true
      end
      if count > 1 and store:find_py_post(py, 1) ~= nil then
        return true
      end
      return false
    end
    local t = store:find_token(term)
    if t ~= nil then
      add_token(t)
      if #keys > 0 then return keys end
    end
    if use_py_post and store.has_py_post and is_ascii_code_only(term) then
      if add_py_post(ascii_lower(term)) then return keys end
    end
    local pit = store.py_map[term]
    if pit then
      for _, token in ipairs(pit) do add_token(token) end
      if #keys > 0 then return keys end
    end
    -- 无调编码映射到多个带调拼音时，合并所有声调的 postings。
    if codec and is_ascii_code_only(term) then
      local decoded = codec:decode_exact(ascii_lower(term))
      if #decoded > 1 then
        local handled = false
        for _, py in ipairs(decoded) do
          if add_py_post(py) then
            handled = true
          else
            local tokens = store.py_map[py]
            if tokens then
              handled = true
              for _, token in ipairs(tokens) do add_token(token) end
            end
          end
        end
        if handled then return keys end
      end
    end
    local rt = store:resolve_term(term)
    if rt ~= nil then add_token(rt) end
    if #keys > 0 or not allow_prefix or not codec
       or not is_ascii_code_only(term) then
      return keys
    end
    -- I 模式前缀码：优先使用 PY_POST 折叠前缀音节。
    local expanded = {}
    for _, pinyin in ipairs(codec:decode_prefix(ascii_lower(term))) do
      if not add_py_post(pinyin) then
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
    end
    return keys
  end

  local function get_exclude_words(store, entries)
    if not entries then return nil end
    if entries._all_words ~= nil then
      return entries._all_words or nil
    end
    if #entries.postings == 0 and #entries.self_ids == 0 then
      entries._all_words = false
      return nil
    end
    local w = store:fold_entries_words(entries.postings, nil)
    local wc = (store.num_chars + 63) >> 6
    local copy = {}
    for i = 1, wc do copy[i] = w[i] end
    for _, id in ipairs(entries.self_ids) do
      local wi = (id >> 6) + 1
      copy[wi] = copy[wi] | (1 << (id & 63))
    end
    entries._all_words = copy
    return copy
  end

  local function intersect_postings(store, terms, counts, codec, allow_prefix,
                                    keep_k, allowed_words, exclude_entries,
                                    use_py_post)
    if #terms == 0 then return {}, false end
    local term_keys = {}
    local seed_index, seed_size = 1, math.maxinteger
    local max_entries = 0
    local has_bitmap = false
    for i, term in ipairs(terms) do
      local tk = { entries = {}, total = 0 }
      local seen_keys = {}
      for _, e in ipairs(keys_for_term(store, term, counts[i], codec,
                                       allow_prefix, use_py_post)) do
        if not seen_keys[e] then
          seen_keys[e] = true
          if e and e.full_cnt > 0 then
            tk.entries[#tk.entries + 1] = e
            tk.total = tk.total + e.full_cnt
            if e.kind == 1 then has_bitmap = true end
          end
        end
      end
      if #tk.entries == 0 then return {}, false end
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

    if seed_size > 64 then
      local term_words = {}
      for i = 1, #term_keys do
        term_words[i] = { term_words_for(i) }
      end
      local early = (store.id_sorted_by_freq and keep_k and keep_k > 0) and keep_k or nil
      local ex_words = early and get_exclude_words(store, exclude_entries) or nil
      local res = bitmap_intersect_words(store, term_words, nil, early, allowed_words, ex_words)
      return res, early ~= nil
    end

    if has_bitmap or max_entries > 4 then
      local other_words = {}
      for i = 1, #term_keys do
        if i ~= seed_index then
          other_words[#other_words + 1] = term_words_for(i)
        end
      end
      local result, seed_seen = {}, {}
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
      return result, false
    end

    -- 小集合双指针合并求交，零位图展开。
    local result, seed_seen = {}, {}
    local need_dedup = #term_keys[seed_index].entries > 1
    local cursor, other_bufs = {}, {}
    for i = 1, #term_keys do
      cursor[i] = {}
      other_bufs[i] = {}
      for j = 1, #term_keys[i].entries do
        cursor[i][j] = 0
        if i ~= seed_index then
          local other = term_keys[i].entries[j]
          if other.kind == 0 then
            other_bufs[i][j] = store:read_slice(
                (other.base_off or store.post_off) + other.full_off,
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
        if need_dedup then
          if seed_seen[id] then return true end
          seed_seen[id] = true
        end
        for i = 1, #term_keys do
          if i ~= seed_index then
            local matched = false
            local entries = term_keys[i].entries
            for j = 1, #entries do
              local other = entries[j]
              local obuf = other_bufs[i][j]
              local p = cursor[i][j]
              while p < other.full_cnt and rd32_buf(obuf, p * 4) < id do
                p = p + 1
              end
              cursor[i][j] = p
              if p < other.full_cnt and rd32_buf(obuf, p * 4) == id then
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
    return result, false
  end

  -- -------------------------------------------------------------------------
  -- 逆波兰部件后缀代数 (+ / - / !)
  -- -------------------------------------------------------------------------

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

  local function expand_rpn_operand(store, raw)
    local s = clean_operand_text(strip_space(raw))
    if s == "" then return nil end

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
        if cp == 0 or pos == start or not is_component_char(cp) then
          return nil
        end
        tokens[#tokens + 1] = s:sub(start + 1, pos)
      end
    end
    if #tokens == 0 then return nil end
    if not has_operator then
      return { components = tokens, excludes = {}, has_sub = false,
               plus_after_sub = false }
    end

    local comps, ex, pure_sub, has_sub = M.evaluate_rpn_layers(store, tokens)
    if not comps then return nil end
    return {
      components = comps,
      excludes = ex,
      has_sub = has_sub,
      plus_after_sub = has_sub and not pure_sub,
    }
  end

  --- 求值逆波兰汉字部件表达式，返回 `(正选部件, 排除部件, 是否纯减法, 是否含减法)`。
  function M.evaluate_rpn_layers(store, components)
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
        for _, c in ipairs(value.components) do excludes[#excludes + 1] = c end
        for _, e in ipairs(value.excludes) do excludes[#excludes + 1] = e end
      else
        local value = expand_rpn_operand(store, token)
        if not value then return nil end
        stack[#stack + 1] = value
      end
    end

    local result_has_sub = false
    local result_plus_after_sub = false
    local result_components = {}
    for _, value in ipairs(stack) do
      for _, e in ipairs(value.excludes) do excludes[#excludes + 1] = e end
      result_has_sub = result_has_sub or value.has_sub
      result_plus_after_sub = result_plus_after_sub or value.plus_after_sub
    end

    -- 结尾是减法且栈内仍有多个操作数时，展示刚计算出的栈顶差值而非将各栈元素强行求交。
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
      pure_sub = #stack == 1 and result_has_sub and not result_plus_after_sub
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
          if id == INVALID_ID and key ~= c then
            id = store:id_of_cp(decode_next(key, 0))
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
      for _, e in ipairs(keys_for_term(store, term, 1, codec, false, true)) do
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

  local function contains_excluded(store, entries, id)
    if not entries or (#entries.postings == 0 and #entries.self_ids == 0) then
      return false
    end
    local self_set = entries._self_set
    if not self_set and #entries.self_ids > 0 then
      self_set = {}
      for _, sid in ipairs(entries.self_ids) do self_set[sid] = true end
      entries._self_set = self_set
    end
    if self_set and self_set[id] then return true end
    local ex_words = entries._all_words
    if ex_words then
      return (ex_words[(id >> 6) + 1] & (1 << (id & 63))) ~= 0
    end
    for _, e in ipairs(entries.postings) do
      if store:full_contains(e, id) then return true end
    end
    return false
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

  -- -------------------------------------------------------------------------
  -- 精确结构采集与多种打分排序策略
  -- -------------------------------------------------------------------------

  local function finalize_candidate_score(store, id, missing, extra, ordered_bonus)
    local block = store:hot_block(id)
    local score
    if missing == 0 then
      if extra == 0 then
        score = 100000000 + ordered_bonus
        if block == 0 then score = score + 300000
        elseif block == 1 then score = score + 150000 end
      else
        score = 30000000 - extra * 1000000 + ordered_bonus // 2
        if block == 0 then score = score + 100000
        elseif block == 1 then score = score + 50000 end
      end
    else
      score = -missing * 10000000 - extra * 1000000
      if block == 0 then score = score + 100000
      elseif block == 1 then score = score + 50000 end
    end
    return score
  end

  local function build_literal_query(store, raw, normalized)
    local idx_map, need_arr, needed, n = {}, {}, false, 0
    for _, r in ipairs(raw or normalized) do
      for _, ch in ipairs(utf8_chars(r)) do
        if not is_ascii_code_only(ch) then
          local t = store:find_token(ch)
          if t ~= nil then
            local qi = idx_map[t]
            if qi then
              need_arr[qi] = need_arr[qi] + 1
            else
              n = n + 1
              idx_map[t] = n
              need_arr[n] = 1
            end
          end
          if CANON_EQUIV[ch] then needed = true end
        end
      end
    end
    return { idx = idx_map, need = need_arr, n = n }, needed
  end

  local function sort_hybrid_limit(store, cands, scores, lits, blocks, limit,
                                   single_term, hb)
    local idx, freqs = {}, {}
    local sunpack = string.unpack
    local nchars = store.num_chars
    hb = hb or store:ensure_hot_blob()
    for i = 1, limit do
      local id = cands[i]
      idx[i] = i
      freqs[i] = id < nchars and (sunpack("<I4", hb, id * 16 + 1)) or 0
    end
    table.sort(idx, function(a, b)
      if single_term and blocks then
        local ba, bb = blocks[a], blocks[b]
        if ba ~= bb then return ba < bb end
      end
      if single_term and lits then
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

  --- 统一排序骨架：对前 limit 个候选打分、叠加精确结构/顺序奖励与原字形偏好后重排。
  local function rank_with_scorer(store, cands, raw, normalized, exact_ids,
                                  ordered_exact_ids, score_limit, score_fn,
                                  alt_exact_ids, alt_ordered_exact_ids)
    local limit = math.min(#cands, score_limit or 800)
    local q_lit, needs_literal = build_literal_query(store, raw, normalized)
    local lit_cache = store.literal_token_cache
    local single_term = #normalized == 1
    local scores = {}
    local lits = needs_literal and {} or nil
    local blocks = (single_term and needs_literal) and {} or nil
    local hit_buf = needs_literal and {} or nil
    local hb = store:ensure_hot_blob()
    local sbyte = string.byte
    local nchars = store.num_chars
    local exact_base = text.EXACT_BASE
    local block0_bonus = text.EXACT_BLOCK0_BONUS
    local block1_bonus = text.EXACT_BLOCK1_BONUS
    for i = 1, limit do
      local id = cands[i]
      local blk = id < nchars and (sbyte(hb, id * 16 + 8) or 0) or 0
      local sc = score_fn(id)
      local blk_bonus = blk == 0 and block0_bonus or (blk == 1 and block1_bonus or 0)
      local allow_alt_exact = (not single_term) or (#store:leaves(id) <= 1)
      if ordered_exact_ids and ordered_exact_ids[id] then
        sc = boost_exact_order(sc, blk)
      elseif exact_ids and exact_ids[id] then
        sc = boost_exact_structure(sc, blk)
      elseif allow_alt_exact and sc < exact_base + blk_bonus
             and alt_ordered_exact_ids and alt_ordered_exact_ids[id] then
        sc = boost_alt_exact_order(sc, blk)
      elseif allow_alt_exact and sc < exact_base + blk_bonus
             and alt_exact_ids and alt_exact_ids[id] then
        sc = boost_alt_exact_structure(sc, blk)
      end
      if lits then
        local h = literal_hits(store, id, q_lit, lit_cache, hit_buf)
        lits[i] = h
        if not single_term and h > 0 then
          local capped = h < 4 and h or 4
          sc = sc + capped * 1500000
        end
      end
      if blocks then
        blocks[i] = blk == 0 and 0 or (blk == 1 and 1 or 2)
      end
      scores[i] = sc
    end
    return sort_hybrid_limit(store, cands, scores, lits, blocks, limit,
                             single_term, hb)
  end

  -- Token 版与字符串版 O 模式排序 -----------------------------------------

  local function add_token_count(counts, token)
    for _, c in ipairs(counts) do
      if c.token == token then c.count = c.count + 1; return end
    end
    counts[#counts + 1] = { token = token, count = 1 }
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

  local function eval_hybrid_token_pair(store, id, leaves, atoms, q)
    local n_atoms = #atoms
    local missing_count, matched_sum = 0, 0
    for j = 1, #q.counts do
      local c = q.counts[j]
      local tok, req = c.token, c.count
      local avail = 0
      for i = 1, n_atoms do
        if atoms[i] == tok then avail = avail + 1 end
      end
      if avail < req then
        missing_count = missing_count + req - avail
        matched_sum = matched_sum + avail
      else
        matched_sum = matched_sum + req
      end
    end
    local extra_count = n_atoms - matched_sum

    local q_norm = q.norm
    local n_norm = #q_norm
    local sup = missing_count == 0 and n_norm >= 2
    local sup_leaf_pre = sup and 850000 or 0
    local sup_leaf_con = sup and 650000 or 0
    local sup_leaf_sub = sup and 450000 or 0
    local ordered_bonus = sequence_order_bonus(
      q_norm, n_norm, leaves, #leaves, store,
      2000000, 1000000, sup_leaf_pre, sup_leaf_con, sup_leaf_sub)
    if ordered_bonus == 0 then
      local sup_atom_pre = sup and 800000 or 0
      local sup_atom_con = sup and 600000 or 0
      local sup_atom_sub = sup and 400000 or 0
      ordered_bonus = sequence_order_bonus(
        q.seq, #q.seq, atoms, n_atoms, nil,
        1500000, 800000, sup_atom_pre, sup_atom_con, sup_atom_sub)
    end

    return finalize_candidate_score(store, id, missing_count, extra_count, ordered_bonus)
  end

  local function score_hybrid_tokens(store, id, q, is_alt_exact)
    local main_leaves = store:leaves(id)
    local best = eval_hybrid_token_pair(store, id, main_leaves, store:atomics(id), q)
    if best < 100000000 and (is_alt_exact or best < 20000000) then
      local alts = store:alt_trees(id)
      for i = 1, #alts do
        local alt = alts[i]
        -- 跳过因 IDS 含占位符（如 `⿰口？`）被截断为单叶的异常兼容拆法。
        if not (#q.norm == 1 and #alt.leaves == 1 and #main_leaves >= 2) then
          local sc = eval_hybrid_token_pair(store, id, alt.leaves, alt.atoms, q)
          if sc >= 100000000 then sc = sc - EXACT_ALT_PENALTY end
          if sc > best then best = sc end
        end
      end
    end
    return best
  end

  local function eval_hybrid_string_pair(store, id, cand_leaves, cand_atomic_list,
                                           norm_input, user_atomics, user_atomic_seq)
    local cand_atomics = {}
    for _, a in ipairs(cand_atomic_list) do add_count(cand_atomics, a) end
    local missing_count = 0
    for k, v in pairs(user_atomics) do
      local avail = cand_atomics[k] or 0
      if avail < v then missing_count = missing_count + v - avail end
    end
    local extra_count = 0
    for k, v in pairs(cand_atomics) do
      local req = user_atomics[k] or 0
      if v > req then extra_count = extra_count + v - req end
    end
    local sup_str = missing_count == 0 and #norm_input >= 2
    local ordered_bonus = sequence_order_bonus(
      norm_input, #norm_input, cand_leaves, #cand_leaves, nil,
      2000000, 1000000,
      sup_str and 850000 or 0,
      sup_str and 650000 or 0,
      sup_str and 450000 or 0)
    if ordered_bonus == 0 then
      ordered_bonus = sequence_order_bonus(
        user_atomic_seq, #user_atomic_seq, cand_atomic_list, #cand_atomic_list, nil,
        1500000, 800000,
        sup_str and 800000 or 0,
        sup_str and 600000 or 0,
        sup_str and 400000 or 0)
    end
    return finalize_candidate_score(store, id, missing_count, extra_count, ordered_bonus)
  end

  local function rank_hybrid_strings(store, cands, normalized, raw, exact_ids,
                                     ordered_exact_ids, score_limit,
                                     alt_exact_ids, alt_ordered_exact_ids)
    local user_atomics, user_atomic_seq, cache, norm_input = {}, {}, {}, {}
    for _, item in ipairs(normalized) do
      local c = canon(item)
      norm_input[#norm_input + 1] = c
      for _, a in ipairs(atomic_decomposition(store, c, cache, 0)) do
        add_count(user_atomics, a)
        user_atomic_seq[#user_atomic_seq + 1] = a
      end
    end

    return rank_with_scorer(store, cands, raw, normalized, exact_ids,
                            ordered_exact_ids, score_limit, function(id)
      local cp = store:cp_of_id(id)
      local ch = cp_to_utf8(cp)
      local best = eval_hybrid_string_pair(
        store, id, top_leaves_by_id(store, id),
        atomic_decomposition(store, ch, cache, 0),
        norm_input, user_atomics, user_atomic_seq)
      if best < 100000000
         and ((alt_exact_ids and alt_exact_ids[id]) or best < 20000000) then
        local alts = store:alt_trees(id)
        for i = 1, #alts do
          local alt = alts[i]
          local al, aa = {}, {}
          for j = 1, #alt.leaves do
            al[j] = canon(store:token(alt.leaves[j]))
          end
          for j = 1, #alt.atoms do
            aa[j] = canon(store:token(alt.atoms[j]))
          end
          local sc = eval_hybrid_string_pair(
            store, id, al, aa, norm_input, user_atomics, user_atomic_seq)
          if sc >= 100000000 then sc = sc - EXACT_ALT_PENALTY end
          if sc > best then best = sc end
        end
      end
      return best
    end, alt_exact_ids, alt_ordered_exact_ids)
  end

  local function rank_hybrid(store, cands, normalized, raw, exact_ids,
                             ordered_exact_ids, score_limit,
                             alt_exact_ids, alt_ordered_exact_ids)
    if #cands <= 1 or #normalized == 0 then return cands end
    local q = build_query_atoms(store, normalized)
    if not q then
      return rank_hybrid_strings(store, cands, normalized, raw, exact_ids,
                                 ordered_exact_ids, score_limit,
                                 alt_exact_ids, alt_ordered_exact_ids)
    end
    return rank_with_scorer(store, cands, raw, normalized, exact_ids,
                            ordered_exact_ids, score_limit, function(id)
      return score_hybrid_tokens(store, id, q,
                                 alt_exact_ids and alt_exact_ids[id])
    end, alt_exact_ids, alt_ordered_exact_ids)
  end

  -- 顶层叶子结构多音节全组合采集 ------------------------------------------

  local function expand_term_tokens(store, term, pinyin_terms, limit, codec)
    local out, seen = {}, {}
    local function push(t)
      t = store:canon_token(t)
      if not seen[t] and #out < limit then
        seen[t] = true
        out[#out + 1] = t
      end
    end
    if pinyin_terms and is_ascii_code_only(term) then
      local lower = ascii_lower(term)
      local tokens = store.py_map[lower]
      if tokens then
        for _, t in ipairs(tokens) do
          if store:has_post(t) then
            push(t)
            if #out >= limit then return out end
          end
        end
        return out
      end
      if codec then
        local decoded = codec:decode_exact(lower)
        if #decoded > 1 then
          local lists, max_len = {}, 0
          for _, py in ipairs(decoded) do
            local ts = store.py_map[py]
            if ts and #ts > 0 then
              lists[#lists + 1] = ts
              if #ts > max_len then max_len = #ts end
            end
          end
          for col = 1, max_len do
            for _, ts in ipairs(lists) do
              local t = ts[col]
              if t ~= nil and store:has_post(t) then
                push(t)
                if #out >= limit then return out end
              end
            end
          end
        end
      end
      return out
    end
    local t = store:resolve_term(term)
    if t ~= nil then push(t) end
    return out
  end

  local function sort_small_tokens(arr, n)
    if n == 2 then
      if arr[1] > arr[2] then arr[1], arr[2] = arr[2], arr[1] end
    elseif n == 3 then
      local a, b, c = arr[1], arr[2], arr[3]
      if a > b then a, b = b, a end
      if b > c then b, c = c, b end
      if a > b then a, b = b, a end
      arr[1], arr[2], arr[3] = a, b, c
    elseif n == 4 then
      local a, b, c, d = arr[1], arr[2], arr[3], arr[4]
      if a > b then a, b = b, a end
      if c > d then c, d = d, c end
      if a > c then a, c = c, a end
      if b > d then b, d = d, b end
      if b > c then b, c = c, b end
      arr[1], arr[2], arr[3], arr[4] = a, b, c, d
    elseif n > 4 then
      table.sort(arr)
    end
  end

  local function collect_exact_structures(store, normalized, pinyin_terms, codec)
    local n_terms = #normalized
    local per_term_limit = MAX_TOKENS_PER_TERM
    if n_terms == 1 then per_term_limit = 256
    elseif n_terms == 2 then per_term_limit = 64
    elseif n_terms == 3 then per_term_limit = 16
    elseif n_terms == 4 then per_term_limit = 8
    elseif n_terms >= 5 then per_term_limit = 5 end

    local choices, same_prev = {}, {}
    local by_term = {}
    for i, term in ipairs(normalized) do
      local tokens = by_term[term]
      if not tokens then
        tokens = expand_term_tokens(store, term, pinyin_terms, per_term_limit,
                                    codec)
        by_term[term] = tokens
      end
      if #tokens == 0 then return {}, {}, {}, {} end
      choices[i] = tokens
      same_prev[i] = (i > 1 and normalized[i] == normalized[i - 1])
    end
    local n_choices = #choices
    if n_choices == 0 then return {}, {}, {}, {} end

    -- 预热 LEAF_STRUCT 位图过滤与分桶索引，使后续至多 4096 次探测大部分走 O(1) 剪枝。
    store:ensure_leaf_struct_index()

    local exact, exact_seen, ordered = {}, {}, {}
    local alt_exact, alt_seen, alt_ordered = {}, {}, {}
    local seen_multisets = {}
    local idx = {}
    local want = {}
    local got_buf = {}
    for i = 1, n_choices do idx[i] = 1 end

    for _ = 1, MAX_EXACT_COMBINATIONS do
      if n_choices <= 4 then
        for i = 1, n_choices do want[i] = choices[i][idx[i]] end
        sort_small_tokens(want, n_choices)
      else
        want = {}
        for i = 1, n_choices do want[i] = choices[i][idx[i]] end
        table.sort(want)
      end

      -- 多重集去重：<= 4 个 token (各 16 位) 直接打包为 64 位整数，免去字符串拼接。
      local key
      if n_choices == 1 then
        key = want[1]
      elseif n_choices == 2 then
        key = want[1] | (want[2] << 16)
      elseif n_choices == 3 then
        key = want[1] | (want[2] << 16) | (want[3] << 32)
      elseif n_choices == 4 then
        key = want[1] | (want[2] << 16) | (want[3] << 32) | (want[4] << 48)
      else
        key = table.concat(want, ",")
      end

      if not seen_multisets[key] then
        seen_multisets[key] = true
        store:lookup_sorted_leaf_structure(want, n_choices, exact, exact_seen,
                                           got_buf, alt_exact, alt_seen)
      end

      local pos = n_choices
      local done = false
      while pos >= 1 do
        idx[pos] = idx[pos] + 1
        if idx[pos] <= #choices[pos] then
          for j = pos + 1, n_choices do
            idx[j] = same_prev[j] and idx[j - 1] or 1
          end
          break
        end
        if pos == 1 then done = true; break end
        pos = pos - 1
      end
      if done then break end
    end

    if #exact > 0 or #alt_exact > 0 then
      local choice_sets = {}
      local tok_canon = store.tok_canon
      for i = 1, n_choices do
        local set = {}
        for _, t in ipairs(choices[i]) do set[t] = true end
        choice_sets[i] = set
      end
      local function leaves_match_order(leaves)
        if #leaves ~= n_choices then return false end
        for j = 1, n_choices do
          local lt = leaves[j]
          if tok_canon and tok_canon[lt] ~= nil then lt = tok_canon[lt] end
          if not choice_sets[j][lt] then return false end
        end
        return true
      end
      for _, id in ipairs(exact) do
        if leaves_match_order(store:leaves(id)) then ordered[id] = true end
      end
      for _, id in ipairs(alt_exact) do
        if not exact_seen[id] then
          local alts = store:alt_trees(id)
          for ai = 1, #alts do
            if leaves_match_order(alts[ai].leaves) then
              alt_ordered[id] = true
              break
            end
          end
        end
      end
    end
    return exact, ordered, alt_exact, alt_ordered
  end

  local function lookup_exact_structure(store, normalized, disabled_blocks)
    local tokens = {}
    for _, n in ipairs(normalized) do
      local t = store:resolve_term(n)
      if t == nil then return {}, {} end
      tokens[#tokens + 1] = t
    end
    if #tokens == 0 then return {}, {} end
    local exact, alt_exact = store:lookup_leaf_structure_split(tokens)
    return filter_blocks(store, exact, disabled_blocks),
           filter_blocks(store, alt_exact, disabled_blocks)
  end

  -- I 模式拼音→部件双重表示排序 (LEAVES / ATOMS 取高分) ---------------------

  local function expand_pinyin_rank_tokens(store, term, codec, exact_limit,
                                           prefix_limit)
    local out, seen = {}, {}
    local function push(t, cap)
      if not store:has_post(t) then return end
      if not seen[t] and #out < cap then
        seen[t] = true
        out[#out + 1] = t
      end
    end
    if not is_ascii_code_only(term) then return out end
    local lower = ascii_lower(term)
    local tokens = store.py_map[lower]
    if tokens then
      for _, t in ipairs(tokens) do
        push(t, exact_limit)
        if #out >= exact_limit then break end
      end
      return out
    end
    -- 无调编码映射到多个带调拼音：在精确音节集合内按声调轮询抽样。
    local decoded = codec:decode_exact(lower)
    if #decoded > 1 then
      local lists, max_len = {}, 0
      for _, py in ipairs(decoded) do
        local ts = store.py_map[py]
        if ts and #ts > 0 then
          lists[#lists + 1] = ts
          if #ts > max_len then max_len = #ts end
        end
      end
      for col = 1, max_len do
        if #out >= exact_limit then break end
        for r = 1, #lists do
          local t = lists[r][col]
          if t ~= nil then
            push(t, exact_limit)
            if #out >= exact_limit then break end
          end
        end
      end
      return out
    end
    -- 前缀模式按匹配音节轮询抽样，防止首个字母序音节占满配额。
    local lists = {}
    local max_len = 0
    for _, py in ipairs(codec:decode_prefix(lower)) do
      local ts = store.py_map[py]
      if ts and #ts > 0 then
        lists[#lists + 1] = ts
        if #ts > max_len then max_len = #ts end
      end
    end
    for col = 1, max_len do
      if #out >= prefix_limit then break end
      for r = 1, #lists do
        local t = lists[r][col]
        if t ~= nil then
          push(t, prefix_limit)
          if #out >= prefix_limit then break end
        end
      end
    end
    return out
  end

  local function get_token_alt_entry(store, tok_cache, tok_canon, t)
    local cached = tok_cache[t]
    if cached then return cached end
    local token = (tok_canon and tok_canon[t] ~= nil) and tok_canon[t] or t
    local cp = store:token_cp_of(t)
    local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
    local atoms = {}
    if id ~= INVALID_ID then
      for _, a in ipairs(store:atomics(id)) do
        atoms[#atoms + 1] = (tok_canon and tok_canon[a] ~= nil) and tok_canon[a] or a
      end
    end
    if #atoms == 0 then atoms[1] = token end
    local atom_counts = {}
    local uniq_t, uniq_c, nu = {}, {}, 0
    for _, a in ipairs(atoms) do
      local idx = atom_counts[a]
      if idx then
        uniq_c[idx] = uniq_c[idx] + 1
      else
        nu = nu + 1
        atom_counts[a] = nu
        uniq_t[nu] = a
        uniq_c[nu] = 1
      end
    end
    cached = {
      token = token,
      atoms = atoms,
      n_atoms = #atoms,
      uniq_t = uniq_t,
      uniq_c = uniq_c,
      nu = nu,
      a1 = uniq_t[1],
      c1 = uniq_c[1],
      sig = table.concat(atoms, "\1"),
    }
    tok_cache[t] = cached
    return cached
  end

  local function build_pinyin_alternatives(store, normalized, codec)
    local out = {}
    local tok_cache = store.token_atomics_cache
    if not tok_cache then
      tok_cache = {}
      store.token_atomics_cache = tok_cache
    end
    local group_cache = store.pinyin_group_cache
    if not group_cache then
      group_cache = {}
      store.pinyin_group_cache = group_cache
    end
    local codec_tag = codec and tostring(codec.id) or ""
    local tok_canon = store.tok_canon
    local by_term = {}
    for _, term in ipairs(normalized) do
      local alts = by_term[term]
      if not alts then
        local ck = codec_tag .. "\1" .. term
        alts = group_cache[ck]
        if not alts then
          local tokens = expand_pinyin_rank_tokens(store, term, codec,
                                                   MAX_RANK_EXACT_TOKENS,
                                                   MAX_RANK_PREFIX_TOKENS)
          if #tokens == 0 then return nil end
          local by_tok, by_a1, by_any, seen_sig = {}, {}, {}, {}
          alts = { by_tok = by_tok, by_a1 = by_a1, by_any = by_any }
          local n_alts = 0
          for i = 1, #tokens do
            local entry = get_token_alt_entry(store, tok_cache, tok_canon,
                                              tokens[i])
            local seen_canon = by_tok[entry.token] ~= nil
            if not (seen_canon and seen_sig[entry.sig]) then
              seen_sig[entry.sig] = true
              n_alts = n_alts + 1
              alts[n_alts] = entry
              if not seen_canon then by_tok[entry.token] = n_alts end
              local a1 = entry.a1
              local list1 = by_a1[a1]
              if not list1 then
                by_a1[a1] = { entry }
              else
                list1[#list1 + 1] = entry
              end
              local uniq_t = entry.uniq_t
              for k = 1, entry.nu do
                local ut = uniq_t[k]
                local list_any = by_any[ut]
                if not list_any then
                  by_any[ut] = { entry }
                else
                  list_any[#list_any + 1] = entry
                end
              end
            end
          end
          if n_alts == 0 then return nil end
          group_cache[ck] = alts
        end
        by_term[term] = alts
      end
      out[#out + 1] = alts
    end
    return out
  end

  local function eval_pinyin_picks(scratch)
    local top = scratch.top
    local n_terms = scratch.n_terms
    local picks = scratch.picks
    local req = scratch.req
    local touched_r = scratch.touched_r
    local chosen = scratch.chosen
    local nr, chosen_n = 0, 0
    for aidx = 1, n_terms do
      local alt = picks[aidx]
      if top then
        local t = alt.token
        local prev = req[t]
        if prev then req[t] = prev + 1
        else req[t] = 1; nr = nr + 1; touched_r[nr] = t end
        chosen_n = chosen_n + 1
        chosen[chosen_n] = t
      else
        local atoms = alt.atoms
        for j = 1, #atoms do
          local t = atoms[j]
          local prev = req[t]
          if prev then req[t] = prev + 1
          else req[t] = 1; nr = nr + 1; touched_r[nr] = t end
          chosen_n = chosen_n + 1
          chosen[chosen_n] = t
        end
      end
    end
    local counts = scratch.counts
    local missing, extra = 0, 0
    for i = 1, nr do
      local t = touched_r[i]
      local need = req[t]
      local have = counts[t] or 0
      if have < need then missing = missing + need - have end
    end
    local touched_c = scratch.touched_c
    local nc = scratch.nc
    for i = 1, nc do
      local t = touched_c[i]
      local have = counts[t]
      local need = req[t] or 0
      if have > need then extra = extra + have - need end
    end
    for i = 1, nr do req[touched_r[i]] = nil end

    local bonus = 0
    if missing == 0 then
      local sup = extra > 0 and n_terms >= 2
      bonus = sequence_order_bonus(
        chosen, chosen_n, scratch.rep, scratch.rep_n, nil,
        top and 2000000 or 1500000,
        top and 1000000 or 800000,
        sup and (top and 850000 or 800000) or 0,
        sup and (top and 650000 or 600000) or 0,
        sup and (top and 450000 or 400000) or 0)
    end
    return finalize_candidate_score(scratch.store, scratch.id, missing, extra, bonus), missing
  end

  local function dfs_pinyin_picks(scratch, aidx, cur_missing)
    if scratch.evals >= 48 then return end
    if scratch.best_missing == 0 and cur_missing > 0 then return end
    local n_terms = scratch.n_terms
    if aidx > n_terms then
      scratch.evals = scratch.evals + 1
      local sc, mis = eval_pinyin_picks(scratch)
      if not scratch.best_score or mis < scratch.best_missing
         or (mis == scratch.best_missing and sc > scratch.best_score) then
        scratch.best_score = sc
        scratch.best_missing = mis
      end
      return
    end
    local opts = scratch.cand_opts[aidx]
    local n_opts = opts._n
    local top = scratch.top
    local avail = scratch.avail
    local picks = scratch.picks
    for i = 1, n_opts do
      local alt = opts[i]
      picks[aidx] = alt
      local add_missing = 0
      if top then
        local t = alt.token
        local av = avail[t] or 0
        if av > 0 then
          avail[t] = av - 1
        else
          add_missing = 1
          avail[t] = -1
        end
        dfs_pinyin_picks(scratch, aidx + 1, cur_missing + add_missing)
        avail[t] = av
      else
        local uniq_t, uniq_c, nu = alt.uniq_t, alt.uniq_c, alt.nu
        for k = 1, nu do
          local t = uniq_t[k]
          local av = avail[t] or 0
          local need = uniq_c[k]
          if av < need then
            add_missing = add_missing + (av > 0 and (need - av) or need)
          end
          avail[t] = av - need
        end
        dfs_pinyin_picks(scratch, aidx + 1, cur_missing + add_missing)
        for k = 1, nu do
          local t = uniq_t[k]
          avail[t] = (avail[t] or 0) + uniq_c[k]
        end
      end
      if scratch.evals >= 48 then break end
    end
  end

  -- 复用调用方传入的 scratch 缓冲表；使用 by_a1 倒排筛选 + 小规模回溯求最优多音节匹配。
  local function score_pinyin_candidate(store, id, alternatives, top, scratch, tok_canon,
                                        abort_if_missing, override_src)
    local src = override_src or (top and store:leaves(id) or store:atomics(id))
    local rep = scratch.rep
    local rep_n = #src
    if rep_n > 0 then
      if tok_canon then
        for i = 1, rep_n do
          local t = src[i]
          local ct = tok_canon[t]
          rep[i] = ct ~= nil and ct or t
        end
      else
        for i = 1, rep_n do rep[i] = src[i] end
      end
    elseif not override_src then
      local ct = store:hot_char_token(id)
      if ct ~= NO_TOKEN then
        rep_n = 1
        rep[1] = (tok_canon and tok_canon[ct] ~= nil) and tok_canon[ct] or ct
      end
    end

    local counts = scratch.counts
    local avail = scratch.avail
    local touched_c = scratch.touched_c
    local nc = 0
    for i = 1, rep_n do
      local t = rep[i]
      local prev = counts[t]
      if prev then
        counts[t] = prev + 1
        avail[t] = prev + 1
      else
        counts[t] = 1
        avail[t] = 1
        nc = nc + 1
        touched_c[nc] = t
      end
    end

    local n_terms = #alternatives
    local cand_opts = scratch.cand_opts
    local opts_pool = scratch.opts_pool
    local alts_cache = scratch.alts_cache
    for k in pairs(alts_cache) do alts_cache[k] = nil end
    local single_choice = true
    local aborted = false

    for aidx = 1, n_terms do
      local alts = alternatives[aidx]
      local cached_opts = alts_cache[alts]
      if cached_opts then
        cand_opts[aidx] = cached_opts
        if cached_opts._n > 1 then single_choice = false end
      else
        local opts = opts_pool[aidx]
        if not opts then
          opts = {}
          opts_pool[aidx] = opts
        end
        cand_opts[aidx] = opts
        local opt_n = 0
        if top then
          local by_tok = alts.by_tok
          local seen_tok = scratch.seen_sig
          for ri = 1, rep_n do
            local t = rep[ri]
            if not seen_tok[t] then
              local pos = by_tok[t]
              if pos then
                seen_tok[t] = true
                opt_n = opt_n + 1
                opts[opt_n] = alts[pos]
              end
            end
          end
          for k = 1, opt_n do seen_tok[opts[k].token] = nil end
          for k = opt_n + 1, #opts do opts[k] = nil end
          if opt_n == 0 then
            if abort_if_missing or not alts[1] then aborted = true; break end
            opt_n = 1
            opts[1] = alts[1]
          elseif opt_n > 1 then
            table.sort(opts, function(a, b)
              return by_tok[a.token] < by_tok[b.token]
            end)
          end
        else
          local by_a1 = alts.by_a1
          local seen_sig = scratch.seen_sig
          local sigs = scratch.sigs
          local n_sigs = 0
          for ci = 1, nc do
            local list = by_a1[touched_c[ci]]
            if list then
              for j = 1, #list do
                local alt = list[j]
                local sig = alt.sig
                if not seen_sig[sig] and (counts[alt.a1] or 0) >= alt.c1 then
                  local uniq_t, uniq_c, nu = alt.uniq_t, alt.uniq_c, alt.nu
                  local fit = true
                  for k = 2, nu do
                    if (counts[uniq_t[k]] or 0) < uniq_c[k] then
                      fit = false; break
                    end
                  end
                  -- 多原子部件必须在候选字前序原子序列中呈连续子树切片，防止跨结构硬凑（如 龻/孌 误凑 絲+娮）。
                  if fit and alt.n_atoms >= 2 then
                    fit = contains_contiguous_slice(rep, rep_n, alt.atoms, alt.n_atoms, nil)
                  end
                  if fit then
                    seen_sig[sig] = true
                    n_sigs = n_sigs + 1
                    sigs[n_sigs] = sig
                    opt_n = opt_n + 1
                    opts[opt_n] = alt
                  end
                end
              end
            end
          end
          for k = 1, n_sigs do seen_sig[sigs[k]] = nil end
          if opt_n == 0 then
            if abort_if_missing then
              for k = 1, #opts do opts[k] = nil end
              aborted = true
              break
            end
            local by_any = alts.by_any
            local checked = scratch.checked
            local chk_n = 0
            local fb, fb_ov, fb_sz = alts[1], 0, 0x7FFFFFFF
            for ci = 1, nc do
              local list = by_any[touched_c[ci]]
              if list then
                for j = 1, #list do
                  local alt = list[j]
                  if not checked[alt] then
                    checked[alt] = true
                    chk_n = chk_n + 1
                    scratch.chk_list[chk_n] = alt
                    local uniq_t, uniq_c, nu = alt.uniq_t, alt.uniq_c, alt.nu
                    local overlap = 0
                    for k = 1, nu do
                      local need = uniq_c[k]
                      local have = counts[uniq_t[k]] or 0
                      overlap = overlap + (need < have and need or have)
                    end
                    local sz = alt.n_atoms
                    if overlap > fb_ov or (overlap == fb_ov and sz < fb_sz) then
                      fb, fb_ov, fb_sz = alt, overlap, sz
                    end
                  end
                end
              end
            end
            for k = 1, chk_n do checked[scratch.chk_list[k]] = nil end
            for k = opt_n + 1, #opts do opts[k] = nil end
            if not fb then aborted = true; break end
            opt_n = 1
            opts[1] = fb
          else
            for k = opt_n + 1, #opts do opts[k] = nil end
            if opt_n > 1 then
              -- 优先尝试消耗原子更多的部件，让合法大图元先命中再剪枝。
              table.sort(opts, function(a, b)
                return a.n_atoms > b.n_atoms
              end)
            end
          end
        end
        opts._n = opt_n
        alts_cache[alts] = opts
        if opt_n > 1 then single_choice = false end
      end
    end

    if aborted then
      for i = 1, nc do local k = touched_c[i]; counts[k] = nil; avail[k] = nil end
      return nil
    end

    scratch.store = store
    scratch.id = id
    scratch.rep_n = rep_n
    scratch.nc = nc
    scratch.n_terms = n_terms
    scratch.top = top

    local best_score
    if single_choice then
      local picks = scratch.picks
      for i = 1, n_terms do picks[i] = cand_opts[i][1] end
      best_score = eval_pinyin_picks(scratch)
    elseif n_terms == 1 then
      local picks = scratch.picks
      local opts = cand_opts[1]
      local n_opts = opts._n < 48 and opts._n or 48
      local best_missing = 0x7FFFFFFF
      for i = 1, n_opts do
        picks[1] = opts[i]
        local sc, mis = eval_pinyin_picks(scratch)
        if not best_score or mis < best_missing
           or (mis == best_missing and sc > best_score) then
          best_score = sc
          best_missing = mis
        end
      end
    else
      scratch.best_score = nil
      scratch.best_missing = 0x7FFFFFFF
      scratch.evals = 0
      dfs_pinyin_picks(scratch, 1, 0)
      best_score = scratch.best_score
    end

    for i = 1, nc do local k = touched_c[i]; counts[k] = nil; avail[k] = nil end
    return best_score
  end

  local function rank_hybrid_pinyin(store, cands, normalized, raw, codec,
                                    exact_ids, ordered_exact_ids, score_limit,
                                    prune_cap, alt_exact_ids,
                                    alt_ordered_exact_ids)
    if #cands <= 1 or #normalized == 0 then return cands end
    local alternatives = build_pinyin_alternatives(store, normalized, codec)
    if not alternatives then
      return rank_hybrid(store, cands, normalized, raw, exact_ids,
                         ordered_exact_ids, score_limit,
                         alt_exact_ids, alt_ordered_exact_ids)
    end
    local scratch = {
      rep = {},
      counts = {},
      avail = {},
      req = {},
      chosen = {},
      touched_c = {},
      touched_r = {},
      cand_opts = {},
      opts_pool = {},
      alts_cache = {},
      picks = {},
      seen_sig = {},
      sigs = {},
      checked = {},
      chk_list = {},
    }
    local tok_canon = store.tok_canon
    local allow_miss_prune = #normalized >= 2
    local zero_miss_cap = (prune_cap and prune_cap > 0)
        and (prune_cap > 60 and prune_cap or 60) or 150
    local zero_miss_count = 0
    return rank_with_scorer(store, cands, raw, normalized, exact_ids,
                            ordered_exact_ids, score_limit, function(id)
      local prune_miss = allow_miss_prune and (zero_miss_count >= zero_miss_cap)
      local top_score = score_pinyin_candidate(store, id, alternatives, true,
                                               scratch, tok_canon, prune_miss)
      local atom_prune = prune_miss or (top_score ~= nil and top_score >= 20000000)
      local atom_score = score_pinyin_candidate(store, id, alternatives, false,
                                                scratch, tok_canon, atom_prune)
      local sc
      if top_score == nil then sc = atom_score
      elseif atom_score == nil then sc = top_score
      else sc = top_score > atom_score and top_score or atom_score end
      local blk_bonus = store:hot_block(id)
      blk_bonus = blk_bonus == 0 and text.EXACT_BLOCK0_BONUS
                  or (blk_bonus == 1 and text.EXACT_BLOCK1_BONUS or 0)
      local primary_exact = sc ~= nil
          and sc >= text.EXACT_BASE + blk_bonus
      if not primary_exact
         and ((alt_exact_ids and alt_exact_ids[id])
              or sc == nil or sc < 20000000) then
        local alts = store:alt_trees(id)
        for i = 1, #alts do
          local alt = alts[i]
          local at = score_pinyin_candidate(store, id, alternatives, true,
                                            scratch, tok_canon, prune_miss,
                                            alt.leaves)
          local alt_atom_prune = prune_miss or (at ~= nil and at >= 20000000)
          local aa = score_pinyin_candidate(store, id, alternatives, false,
                                            scratch, tok_canon, alt_atom_prune,
                                            alt.atoms)
          local asc
          if at == nil then asc = aa
          elseif aa == nil then asc = at
          else asc = at > aa and at or aa end
          if asc ~= nil then
            if asc >= text.EXACT_BASE + blk_bonus then
              asc = asc - EXACT_ALT_PENALTY
            end
            if sc == nil or asc > sc then sc = asc end
          end
        end
      end
      if sc and sc >= 20000000 then
        zero_miss_count = zero_miss_count + 1
      end
      return sc or -math.huge
    end, alt_exact_ids, alt_ordered_exact_ids)
  end

  local function collect_component_front(store, normalized, disabled_blocks,
                                         codec)
    if #normalized ~= 1 or not is_ascii_code_only(normalized[1]) then
      return {}
    end
    local lower = ascii_lower(normalized[1])
    local tokens = store.py_map[lower]
    if not tokens then
      local decoded = codec and codec:decode_exact(lower) or {}
      if #decoded == 0 then return {} end
      local lists, max_len = {}, 0
      for _, py in ipairs(decoded) do
        local ts = store.py_map[py]
        if ts and #ts > 0 then
          lists[#lists + 1] = ts
          if #ts > max_len then max_len = #ts end
        end
      end
      tokens = {}
      for col = 1, max_len do
        for _, ts in ipairs(lists) do
          if ts[col] ~= nil then
            tokens[#tokens + 1] = ts[col]
          end
        end
      end
    end
    if #tokens == 0 then return {} end
    local basic_ext_a, other_blk = {}, {}
    local seen = {}
    for _, t in ipairs(tokens) do
      local cp = store:token_cp_of(t)
      local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
      if id ~= INVALID_ID and not seen[id] then
        seen[id] = true
        local blk = store:hot_block(id)
        if not (disabled_blocks and disabled_blocks[blk]) then
          if blk <= 1 then
            basic_ext_a[#basic_ext_a + 1] = id
          else
            other_blk[#other_blk + 1] = id
          end
        end
      end
    end
    local out = basic_ext_a
    if #out < MAX_COMPONENT_FRONT then
      for i = 1, #other_blk do
        out[#out + 1] = other_blk[i]
        if #out >= MAX_COMPONENT_FRONT then break end
      end
    elseif #out > MAX_COMPONENT_FRONT then
      local trimmed = {}
      for i = 1, MAX_COMPONENT_FRONT do trimmed[i] = out[i] end
      out = trimmed
    end
    return out
  end

  -- 使用最小堆在 O(N log K) 内提取最高词频的 K 个候选，避免对超大候选全排序。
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

  local function search_by_leaves(store, leaves, codec, max_results,
                                  disabled_blocks, exclude_entries,
                                  allow_prefix, pinyin_terms)
    local normalized = {}
    for _, raw in ipairs(leaves) do
      local n
      if pinyin_terms and codec then
        n = normalize_pinyin_term(raw, codec)
      elseif codec then
        n = M.normalize_component(store, raw, codec)
      else
        n = canon(strip_space(raw))
      end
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

    local keep_k = max_results > 600 and max_results or 600
    local cands, pre_filtered
    if #order == 1 then
      local use_py_post = pinyin_terms or store.has_py_post
      local entries = keys_for_term(store, order[1], counts[1], codec,
                                    allow_prefix, use_py_post)
      local function is_blocked(id)
        if disabled_blocks and disabled_blocks[store:hot_block(id)] then
          return true
        end
        if exclude_entries and contains_excluded(store, exclude_entries, id) then
          return true
        end
        return false
      end
      if #entries == 1 then
        local e = entries[1]
        if store.id_sorted_by_freq or e.head_cnt == 0 then
          cands = {}
          store:for_each_full(e, function(id)
            if not is_blocked(id) then
              cands[#cands + 1] = id
              if #cands >= keep_k then return false end
            end
            return true
          end)
          pre_filtered = store.id_sorted_by_freq == true
        else
          cands = store:head_ids(e)
          pre_filtered = false
        end
      elseif #entries > 1 then
        cands = {}
        local seen = {}
        local cap = math.max(max_results * 16, 1200)
        if store.id_sorted_by_freq then
          local per_entry_cap = math.max(math.floor(cap / #entries), 64)
          for _, e in ipairs(entries) do
            local taken = 0
            store:for_each_full(e, function(id)
              if not is_blocked(id) and not seen[id] then
                seen[id] = true
                cands[#cands + 1] = id
                taken = taken + 1
                if taken >= per_entry_cap then return false end
              end
              return true
            end)
          end
          table.sort(cands)
          while #cands > keep_k do cands[#cands] = nil end
          pre_filtered = true
        else
          local step = 16
          local off, exhausted = 0, 0
          while exhausted < #entries and #cands < cap do
            exhausted = 0
            for i = 1, #entries do
              local e = entries[i]
              if off >= e.head_cnt then
                exhausted = exhausted + 1
              else
                local h = store:head_ids_slice(e, off, step)
                for j = 1, #h do
                  local id = h[j]
                  if not seen[id] then
                    seen[id] = true
                    cands[#cands + 1] = id
                    if #cands >= cap then break end
                  end
                end
                if #cands >= cap then break end
              end
            end
            off = off + step
          end
          pre_filtered = false
        end
      else
        cands = {}
        pre_filtered = false
      end
    else
      local dkey = disabled_cache_key(disabled_blocks)
      local allowed_words = dkey ~= "" and store:allowed_words(disabled_blocks, dkey) or nil
      cands, pre_filtered = intersect_postings(store, order, counts, codec,
                                               allow_prefix, keep_k,
                                               allowed_words, exclude_entries,
                                               pinyin_terms or store.has_py_post)
    end

    if not pre_filtered then
      cands = filter_blocks(store, cands, disabled_blocks)
      cands = remove_excluded(store, exclude_entries, cands)
      if #order >= 2 and #cands > keep_k then
        cands = top_k_by_freq(store, cands, keep_k)
      end
    end

    local exact, ordered_exact, alt_exact, alt_ordered_exact
    if pinyin_terms then
      exact, ordered_exact, alt_exact, alt_ordered_exact =
          collect_exact_structures(store, normalized, true, codec)
      exact = filter_blocks(store, exact, disabled_blocks)
      alt_exact = filter_blocks(store, alt_exact, disabled_blocks)
    else
      exact, alt_exact = lookup_exact_structure(store, normalized, disabled_blocks)
    end
    exact = remove_excluded(store, exclude_entries, exact)
    alt_exact = remove_excluded(store, exclude_entries, alt_exact)
    local all_exact = {}
    for i = 1, #exact do all_exact[i] = exact[i] end
    for i = 1, #alt_exact do all_exact[#all_exact + 1] = alt_exact[i] end
    local exact_set = {}
    for _, id in ipairs(exact) do exact_set[id] = true end
    local alt_exact_set = {}
    for _, id in ipairs(alt_exact) do
      if not exact_set[id] then alt_exact_set[id] = true end
    end
    cands = merge_exact_first(all_exact, cands)
    if ordered_exact then
      for id in pairs(ordered_exact) do
        if not exact_set[id] then ordered_exact[id] = nil end
      end
    end
    if alt_ordered_exact then
      for id in pairs(alt_ordered_exact) do
        if not alt_exact_set[id] then alt_ordered_exact[id] = nil end
      end
    end
    local exact_count = 0
    for _ in pairs(exact_set) do exact_count = exact_count + 1 end
    local alt_exact_count = 0
    for _ in pairs(alt_exact_set) do alt_exact_count = alt_exact_count + 1 end
    local total_exact = exact_count + alt_exact_count
    local score_limit = total_exact > 0 and math.min(#cands, 600 + total_exact) or 600
    local ordered_arg = (ordered_exact and next(ordered_exact) ~= nil) and ordered_exact or nil
    local alt_arg = alt_exact_count > 0 and alt_exact_set or nil
    local alt_ordered_arg = (alt_ordered_exact and next(alt_ordered_exact) ~= nil)
        and alt_ordered_exact or nil

    if pinyin_terms then
      cands = rank_hybrid_pinyin(store, cands, normalized, leaves, codec,
                                 exact_count > 0 and exact_set or nil,
                                 ordered_arg, score_limit, max_results,
                                 alt_arg, alt_ordered_arg)
    else
      cands = rank_hybrid(store, cands, normalized, leaves,
                          exact_count > 0 and exact_set or nil, ordered_arg,
                          score_limit, alt_arg, alt_ordered_arg)
    end

    if pinyin_terms then
      local front = collect_component_front(store, normalized, disabled_blocks,
                                            codec)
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

  -- -------------------------------------------------------------------------
  -- 公开检字与候选部件 API
  -- -------------------------------------------------------------------------

  --- I 模式（部首拼音检字）：仅接受 ASCII 编码串，返回匹配汉字 ID 列表。
  function M.search_components(store, query, max_results, codec, disabled_blocks)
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

  local function has_idc_str(ids)
    if not ids or ids == "" then return false end
    local i = 0
    while i < #ids do
      local cp
      cp, i = decode_next(ids, i)
      if cp >= 0x2FF0 and cp <= 0x2FFF then return true end
      if cp == 0 then break end
    end
    return false
  end

  local function collect_recursive_components(store, ch)
    local out, seen, visited = {}, {}, {}
    local queue = { { comp = ch, depth = 0 } }
    local head = 1
    while head <= #queue do
      local cur = queue[head]
      head = head + 1
      local comp, depth = cur.comp, cur.depth
      if depth <= 6 and utf8_length(comp) == 1 then
        local cp = decode_next(comp, 0)
        local id = cp ~= 0 and store:id_of_cp(cp) or INVALID_ID
        if id ~= INVALID_ID and not visited[id] then
          visited[id] = true
          local _, ids = store:cold(id)
          if has_idc_str(ids) then
            for _, t in ipairs(store:leaves(id)) do
              local s = store:token_str_of(t)
              if s ~= "" and s ~= comp then
                if not seen[s] then
                  seen[s] = true
                  out[#out + 1] = s
                end
                if not store:is_atomic_token(t)
                   and not store:is_atomic_token(store:canon_token(t)) then
                  queue[#queue + 1] = { comp = s, depth = depth + 1 }
                end
              end
            end
          end
        end
      end
    end
    if #out == 0 then out[1] = ch end
    return out
  end

  --- 把汉字部件表达式拆为部件字符与规范后缀运算符 token；非法字符返回空。
  function M.split_component_expression(expression, ops)
    ops = ops or DEFAULT_OPERATORS
    local tokens = {}
    local pos = 0
    while pos < #expression do
      local start = pos
      local cp
      cp, pos = decode_next(expression, pos)
      if cp == 0 or pos == start then return {} end
      local token = expression:sub(start + 1, pos)
      local canonical = operator_canonical(token, ops)
      if canonical then
        tokens[#tokens + 1] = canonical
      else
        if cp < 0x80 or not is_component_char(cp) then return {} end
        tokens[#tokens + 1] = token
      end
    end
    return tokens
  end

  -- 单向兼容扩展：常见字查询时额外合并对应的专有/难打部件，反向不合并。
  local ONEWAY_INCLUDE = {
    ["口"] = { "囗" },
    ["日"] = { "曰" },
    ["八"] = { "丷" },
  }

  -- 偏旁/难打部件严格过滤：显式输入这些部件时，要求候选的原始叶子（主拆或兼容拆法）
  -- 确实包含该部件组中的字形，不混入对应的常见整字（如 水/火/人/四/日 等）。
  -- 注意：⻗ 在 IDS 源中出现 0 次（均记为 雨），故不加入过滤。
  local STRICT_RADICAL_ALLOWED = {}
  local STRICT_RADICAL_GROUPS = {
    { "氵", "⺡", "氺" },
    { "灬", "⺣" },
    { "亻", "𠆢", "⺅" },
    { "扌", "龵" },
    { "忄", "⺖", "⺗" },
    { "艹", "⺾", "⻀" },
    { "礻", "⺬", "⺭" },
    { "衤", "𧘇" },
    { "钅", "釒", "⻐" },
    { "饣", "飠", "⻠", "𩙿" },
    { "纟", "糹", "⺰" },
    { "犭" },
    { "辶", "⻌", "⻍" },
    { "阝", "⻖", "⻏" },
    { "攵", "⺙" },
    { "耂", "⺹" },
    { "⻊", "𧾷" },
    { "罒", "网", "⺱", "⺲" },
    { "⺮", "𥫗" },
    { "刂", "⺈", "⺉" },
    { "⺶", "⺷", "𦍌" },
    { "讠", "訁" },
    { "牜", "⺧" },
    { "𰁜" },
    { "曰" },
  }
  for _, grp in ipairs(STRICT_RADICAL_GROUPS) do
    local allow = {}
    for _, ch in ipairs(grp) do allow[ch] = true end
    for _, ch in ipairs(grp) do STRICT_RADICAL_ALLOWED[ch] = allow end
  end

  local function collect_strict_token_sets(store, components)
    local sets = {}
    for _, comp in ipairs(components) do
      local allow = STRICT_RADICAL_ALLOWED[comp]
      if allow then
        local tset = {}
        local any = false
        for ch in pairs(allow) do
          local tid = store:find_token(ch)
          if tid and tid ~= NO_TOKEN then
            tset[tid] = true
            any = true
          end
        end
        if any then sets[#sets + 1] = tset end
      end
    end
    return sets
  end

  local function candidate_matches_strict_sets(store, id, strict_sets)
    for _, tset in ipairs(strict_sets) do
      local matched = false
      local leaves = store:leaves(id)
      for _, tid in ipairs(leaves) do
        if tset[tid] then matched = true; break end
      end
      if not matched then
        local alts = store:alt_trees(id)
        for _, alt in ipairs(alts) do
          local aleaves = alt.leaves or alt
          for _, tid in ipairs(aleaves) do
            if tset[tid] then matched = true; break end
          end
          if matched then break end
        end
      end
      if not matched then return false end
    end
    return true
  end

  local function expand_oneway_variants(components)
    local variants = {}
    for i, comp in ipairs(components) do
      local extras = ONEWAY_INCLUDE[comp]
      if extras then
        for _, alt in ipairs(extras) do
          local copy = {}
          for j, c in ipairs(components) do
            copy[j] = (j == i) and alt or c
          end
          variants[#variants + 1] = copy
        end
      end
    end
    return variants
  end

  --- O 模式（汉字部件检字）：求值 RPN 状态层并检索复合汉字 ID 列表。
  --- 只处理汉字部件与运算符，不读取拼写代数或输入编码。
  function M.search_hybrid(store, components, max_results, disabled_blocks)
    if #components == 0 then return {} end
    if #components == 2 and utf8_length(components[1]) == 1
       and has_han_char(components[1]) and components[2] == "-" then
      local leaves = collect_recursive_components(store, components[1])
      local results = pure_subtraction_results(store, leaves)
      if #results > max_results then
        local trimmed = {}
        for i = 1, max_results do trimmed[i] = results[i] end
        return trimmed
      end
      return results
    end
    local cache_key = table.concat(components, "\1") .. ":"
                      .. max_results .. ":" .. tostring(store)
                      .. disabled_cache_key(disabled_blocks)
    local hit = cache_get(hybrid_cache, cache_key)
    if hit then return hit end
    local current, excludes, pure_sub, has_sub =
        M.evaluate_rpn_layers(store, components)
    if not current then
      local empty = {}
      cache_put(hybrid_cache, cache_key, empty, 256)
      return empty
    end

    local exclude_entries = build_exclude_entries(store, excludes, nil)

    if pure_sub and has_sub and #current > 0 then
      local results = pure_subtraction_results(store, current)
      results = remove_excluded(store, exclude_entries, results)
      local expanded = search_by_leaves(store, current, nil, max_results,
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
    local single_self_cp = 0
    if #components == 1 and utf8_length(components[1]) == 1
       and has_han_char(components[1]) then
      single_self_cp = decode_next(components[1], 0)
    end
    local strict_sets = collect_strict_token_sets(store, current)
    local fetch_limit = single_self_cp ~= 0 and (max_results + 1) or max_results
    if #strict_sets > 0 then
      local boosted = fetch_limit * 6
      if boosted < 400 then boosted = 400 end
      fetch_limit = boosted
    end
    local results = search_by_leaves(store, current, nil, fetch_limit,
                                     disabled_blocks, exclude_entries)
    local oneway_variants = expand_oneway_variants(current)
    local function is_exact_leaf_count(id, n)
      if #store:leaves(id) == n then return true end
      for _, alt in ipairs(store:alt_trees(id)) do
        local aleaves = alt.leaves or alt
        if #aleaves == n then return true end
      end
      return false
    end
    local merged, seen = {}, {}
    local function accept_id(id)
      if #merged >= max_results then return true end
      if not seen[id]
         and (single_self_cp == 0 or store:cp_of_id(id) ~= single_self_cp)
         and (#strict_sets == 0
              or candidate_matches_strict_sets(store, id, strict_sets)) then
        seen[id] = true
        merged[#merged + 1] = id
      end
      return #merged >= max_results
    end
    if #oneway_variants == 0 then
      for _, id in ipairs(results) do
        if accept_id(id) then break end
      end
    else
      local target_len = #current
      local function is_exact_primary_or_atom(id, n)
        if #store:leaves(id) == n or #store:atomics(id) == n then return true end
        for _, alt in ipairs(store:alt_trees(id)) do
          local aleaves = alt.leaves or alt
          if #aleaves == n then return true end
        end
        return false
      end
      local extra_lists = {}
      local extra_limit = max_results < 60 and max_results or 60
      for _, variant in ipairs(oneway_variants) do
        extra_lists[#extra_lists + 1] =
            search_by_leaves(store, variant, nil, extra_limit,
                             disabled_blocks, exclude_entries)
      end
      -- 1) 原样输出主查询开头的精确匹配前缀（不限区块，保证主查询首选与排序 100% 不变）
      local last_exact = 0
      for idx, id in ipairs(results) do
        if is_exact_primary_or_atom(id, target_len) then
          last_exact = idx
        else
          break
        end
      end
      for idx = 1, last_exact do
        if accept_id(results[idx]) then break end
      end
      -- 2) 插入单向兼容的基本区精确命中（如 O 口玉 -> 国、O 口大 -> 因、O 口木 -> 困）
      if #merged < max_results then
        for _, extra in ipairs(extra_lists) do
          for _, id in ipairs(extra) do
            if store:hot_block(id) == 0 and is_exact_leaf_count(id, target_len) then
              if accept_id(id) then break end
            end
          end
          if #merged >= max_results then break end
        end
      end
      -- 3) 输出主查询剩余候选，再用单向其余候选补齐
      if #merged < max_results then
        for idx = last_exact + 1, #results do
          if accept_id(results[idx]) then break end
        end
      end
      if #merged < max_results then
        for _, extra in ipairs(extra_lists) do
          for _, id in ipairs(extra) do
            if accept_id(id) then break end
          end
          if #merged >= max_results then break end
        end
      end
    end
    cache_put(hybrid_cache, cache_key, merged, 256)
    return merged
  end

  --- 根据标准拼音精确获取按字频排序的单字部件候选。
  function M.get_pinyin_candidates(store, pinyin, limit)
    if store.has_py_char then
      local list = store:py_chars_top(pinyin, limit)
      if not list then return {} end
      local ids = {}
      local n = #list
      if limit and limit > 0 and n > limit then n = limit end
      for i = 1, n do ids[i] = list[i] end
      return ids
    end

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

  --- 根据输入码（或前缀）展开为部件选单候选（供 O 模式委托回退与独立测试使用）。
  function M.get_component_candidates(store, raw_code, codec, limit)
    local code = strip_space(raw_code):gsub("['/._]", "")
    while code ~= "" and (code:sub(1, 1) == "-" or code:sub(1, 1) == "+"
                          or code:sub(1, 1) == "!") do
      code = code:sub(2)
    end
    if code == "" then return {} end
    code = ascii_lower(code)
    if not is_ascii_code_only(code) then return {} end

    local pkey = codec.id .. ":" .. code .. ":" .. tostring(limit or 0)
    local phit = cache_get(prefix_cache, pkey)
    if phit then return phit end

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
      for _, lookup in ipairs(lookups) do
        local list = store:py_chars_top(lookup, top_n)
        if list then
          local n = #list
          if top_n > 0 and n > top_n then n = top_n end
          for i = 1, n do add_id(list[i]) end
        end
      end
    else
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

  return M
end

return create_search_module
