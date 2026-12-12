-- 纯 Lua 测试：不依赖 Rime 引擎。
--
-- 用法：
--   lua5.5 plugins/ids-reverse/tests/test_ids_reverse.lua
--   lua5.5 plugins/ids-reverse/tests/test_ids_reverse.lua <ids_data.bin>

local script = arg and arg[0] or "tests/test_ids_reverse.lua"
local root = script:match("^(.*)[/\\]tests[/\\]") or "."
local bin = (arg and arg[1]) or (root .. "/data/ids_data.bin")
local module = root .. "/ids_reverse.lua"

local M = dofile(module)
local I = M._internal
local store, err = I.Store.load(bin, "")
assert(store, "failed to load " .. bin .. ": " .. tostring(err))

local full = I.get_codec(store, { algebra = {} })
local flypy_rules = {
  "xform/^zh/v/", "xform/^ch/i/", "xform/^sh/u/",
  "xform/iu$/q/", "xform/(.)ei$/$1w/", "xform/uan$/r/",
  "xform/[uv]e$/t/", "xform/un$/y/", "xform/uo$/o/", "xform/ie$/p/",
  "xform/(.)iao$/$1n/", "xform/(.)iang$/$1l/", "xform/(.)iong$/$1s/",
  "xform/(.)uai$/$1k/", "xform/(.)ing$/$1k/", "xform/(.)ian$/$1m/",
  "xform/(.)uang$/$1l/", "xform/(.)ai$/$1d/", "xform/(.)en$/$1f/",
  "xform/(.)eng$/$1g/", "xform/(.)ang$/$1h/", "xform/(.)an$/$1j/",
  "xform/(.)ou$/$1z/", "xform/(.)ao$/$1c/", "xform/(.)in$/$1b/",
  "xform/(.)ia$/$1x/", "xform/(.)ua$/$1x/", "xform/(.)ong$/$1s/",
  "xform/(.)ui$/$1v/",
}
local flypy = I.get_codec(store, { algebra = flypy_rules })

local passed = 0
local function ok(cond, msg)
  if not cond then error("FAIL: " .. msg, 2) end
  passed = passed + 1
  print("ok " .. passed .. " - " .. msg)
end

local function chars(ids)
  local out = {}
  for i, id in ipairs(ids) do out[i] = utf8.char(store:cp_of_id(id)) end
  return table.concat(out)
end

local function contains(text, ch)
  return text:find(ch, 1, true) ~= nil
end

local function index_of(ids, ch)
  local cp = utf8.codepoint(ch)
  for i, id in ipairs(ids) do
    if store:cp_of_id(id) == cp then return i end
  end
  return nil
end

ok(store.num_chars > 100000, "字符数量")
ok(store.num_tokens > 10000, "部件 token 数量")
ok(store.num_keys > 10000, "倒排 key 数量")

local wood = utf8.codepoint("木")
local wood_id = store:id_of_cp(wood)
ok(wood_id ~= 0xFFFFFFFF, "木 的稠密 id")
ok(store:cp_of_id(wood_id) == wood, "id/cp 双向一致")

ok(I.canon("辶") == "⻌", "Canon 归一")
ok(I.format_ids("⿰木木", "bracket") == "[左右]木木", "IDS bracket 格式")
ok(I.format_ids("⿰木木", "plain") == "木木", "IDS plain 格式")
ok(I.build_comment(store, wood_id, true, true, true, true, "unicode")
   :find("6728", 1, true) ~= nil, "候选注释包含 Unicode")
ok(I.ids_of_text(store, "木") ~= "", "IDS 结构输出")

local kz = flypy:decode_exact("kz")
ok(#kz == 1 and kz[1] == "kou", "flypy 双拼 kz -> kou")
local mn_segs = I.segment_alpha_string(store, "mn", flypy)
ok(#mn_segs == 1 and mn_segs[1] == "miao", "flypy mn -> miao")
local mn_pending = I.parse_pending_components(store, "mn", flypy)
ok(mn_pending.valid and #mn_pending.tokens == 1
   and mn_pending.tokens[1] == "miao", "pending mn -> miao")
local miao_ids = I.get_component_candidates(store, "miao", full, 0)
local miao_chars = chars(miao_ids)
ok(contains(miao_chars, "渺") and contains(miao_chars, "妙")
   and contains(miao_chars, "苗"), "miao 部件候选")
local segs = I.segment_alpha_string(store, "mukou", full)
ok(#segs == 2 and segs[1] == "mu" and segs[2] == "kou", "全拼切分 mukou")

-- 拼写代数
local mukz = I.segment_alpha_string(store, "mukz", flypy)
ok(#mukz == 2 and mukz[1] == "mu" and mukz[2] == "kou", "flypy 切分 mukz")
local strict_kou = I.segment_alpha_string(store, "kou", flypy)
ok(not (#strict_kou == 1 and strict_kou[1] == "kou"),
   "严格 algebra 不接受未保留的全拼")

local abbrev = I.build_codec(store, { "abbrev/^([a-z]).+$/$1/" })
local abbrev_m = abbrev:decode_exact("m")
ok(#abbrev_m > 10, "abbrev 展开多个拼音")
local abbrev_seg = abbrev:segment("m")
ok(#abbrev_seg == 1 and abbrev_seg[1] == "m", "abbrev 歧义编码保留原文")

local derive = I.build_codec(store, { "derive/^([jqxy])u$/$1v/" })
local d1 = derive:decode_exact("jv")
local d2 = derive:decode_exact("ju")
ok(#d1 == 1 and d1[1] == "ju", "derive 新编码")
ok(#d2 == 1 and d2[1] == "ju", "derive 保留原编码")

local fuzzy = I.build_codec(store, { "fuzz/^zh/z/" })
local fz = fuzzy:decode_exact("za")
local has_zha = false
for _, py in ipairs(fz) do if py == "zha" then has_zha = true end end
ok(has_zha, "fuzz 生成模糊编码")

local fake = { valid_pinyins = { ["abc"] = true }, num_chars = 0 }
local xlit = I.build_codec(fake, { "xlit/abc/xyz/" })
local xl = xlit:decode_exact("xyz")
ok(#xl == 1 and xl[1] == "abc", "xlit 字符映射")
local reorder = I.build_codec(fake, { "reorder/cba/" })
local ro = reorder:decode_exact("cba")
ok(#ro == 1 and ro[1] == "abc", "reorder 重排")
local erase = I.build_codec(fake, { "erase/^abc$/" })
ok(#erase:decode_exact("abc") == 0, "erase 删除整条编码")

local kou_chars = chars(I.get_pinyin_candidates(store, "kou", 0))
ok(contains(kou_chars, "口"), "标准拼音候选 口")

local mukz_tokens = flypy:segment("mukz")
ok(#mukz_tokens == 2 and mukz_tokens[1] == "mu" and mukz_tokens[2] == "kou",
   "flypy 多音节解码")
local kz_chars = chars(I.get_component_candidates(store, "kz", flypy, 0))
ok(contains(kz_chars, "口"), "flypy 输入码 kz 候选包含 口")
local mn_chars = chars(I.get_component_candidates(store, "mn'", flypy, 0))
ok(contains(mn_chars, "妙"), "flypy 输入码 mn 候选包含 妙")

local pending = I.parse_pending_components(store, "mukou", full)
ok(pending.valid and #pending.tokens == 2, "pending 多音节解析")

local function first_component(code)
  local ids = I.get_component_candidates(store, code, full, 20)
  return chars(ids), ids
end
local mu_chars = first_component("mu")
ok(contains(mu_chars, "木") and contains(mu_chars, "目") and contains(mu_chars, "母"),
   "mu 部件候选")

ok(store.version == 5 or store.version == 4, "数据版本为 IDS5 v5 / IDS4 v4")
local sha_ids = I.get_component_candidates(store, "sha", full, 0)
local sha_chars = chars(sha_ids)
ok(#sha_ids > 100, "sha 候选数量 > 100")
ok(contains(sha_chars, "啥") and contains(sha_chars, "砂")
   and contains(sha_chars, "鲨") and contains(sha_chars, "纱"),
   "sha 包含 啥/砂/鲨/纱")
ok(contains(sha_chars, "挲"), "sha 包含异读 挲")
local sh_prefix = I.get_component_candidates(store, "sh", full, 10)
ok(#sh_prefix == 10, "前缀候选保留上限")

local function hybrid(components, codec)
  return I.search_hybrid(store, components, codec or full, 60, nil)
end

local function search(q, codec)
  return I.search_components(store, q, 60, codec or full, nil)
end

local kouhao = search("kouhao")
ok(#kouhao > 0, "I kouhao 非空")
ok(contains(chars(kouhao), "號"), "I kouhao 包含 號")
ok(utf8.char(store:cp_of_id(search("mumumu")[1])) == "森", "I mumumu 首选 森")
local mu_ids = search("mu")
ok(index_of(mu_ids, "木") == 1 and index_of(mu_ids, "目") == 2
   and index_of(mu_ids, "母") == 3, "I mu 优先部件 木/目/母")
local mu_wood = index_of(mu_ids, "木")
local mu_he = index_of(mu_ids, "禾")
ok(mu_wood ~= nil and mu_he ~= nil and mu_wood < mu_he,
   "I mu 部件排在合体字前")
local dingkou_ids = search("dingkou")
ok(utf8.char(store:cp_of_id(dingkou_ids[1])) == "可", "I dingkou 首选 可")
local dingkou_ke = index_of(dingkou_ids, "可")
local dingkou_ding = index_of(dingkou_ids, "叮")
ok(dingkou_ke ~= nil and dingkou_ding ~= nil and dingkou_ke < dingkou_ding,
   "I dingkou 顺序完全匹配优先")
ok(utf8.char(store:cp_of_id(search("kz", flypy)[1])) == "口",
   "I flypy kz 优先部件 口")
ok(contains(chars(search("shuigong")), "江"), "I shuigong 包含 江")
ok(contains(chars(search("bibi")), "比"), "I bibi 包含 比")
ok(utf8.char(store:cp_of_id(search("huohuohuohuo")[1])) == "燚",
   "I huohuohuohuo 首选 燚")
ok(utf8.char(store:cp_of_id(search("huohuohuo")[1])) == "焱",
   "I huohuohuo 首选 焱")
local shuis = search("shuishuishui")
local miao_index = index_of(shuis, "淼")
ok(miao_index ~= nil and miao_index <= 2, "I shuishuishui 淼 进入前二")
local binghuohuo = search("binghuohuo")
ok(utf8.char(store:cp_of_id(binghuohuo[1])) == "痰",
   "I binghuohuo 首选 痰")
local flypy_bkhoho = search("bkhoho", flypy)
ok(utf8.char(store:cp_of_id(flypy_bkhoho[1])) == "痰",
   "I flypy bkhoho 首选 痰")
ok(utf8.char(store:cp_of_id(search("bingyan")[1])) == "痰",
   "I bingyan 首选 痰")
ok(utf8.char(store:cp_of_id(search("bkyj", flypy)[1])) == "痰",
   "I flypy bkyj 首选 痰")
ok(utf8.char(store:cp_of_id(search("yjhoho", flypy)[1])) == "谈",
   "I flypy yjhoho 首选 谈")
local yanwu_pos = index_of(search("yanwu"), "误")
ok(yanwu_pos ~= nil and yanwu_pos <= 5, "I yanwu 误 进入前五")
ok(utf8.char(store:cp_of_id(search("yi")[1])) == "一", "I yi 首选 一")
ok(utf8.char(store:cp_of_id(search("bing")[1])) == "疒", "I bing 首选 疒")
ok(utf8.char(store:cp_of_id(search("huoyue")[1])) == "烁", "I huoyue 首选 烁")
ok(#search("m") > 0, "I 前缀 m 非空")
ok(#search("sh") > 0, "I 前缀 sh 非空")
ok(#search("木口") == 0, "I 模式不支持汉字部件输入")
ok(#search("kzhc", flypy) > 0, "I flypy kzhc 非空")
ok(#search("kouhao", flypy) == 0, "I flypy 严格拒绝全拼")
ok(#search("kz", flypy) > 0, "I flypy 前缀 kz 非空")

local bi_tokens = { store:find_token("匕"), store:find_token("匕") }
local bi_exact = store:lookup_leaf_structure(bi_tokens)
ok(contains(chars(bi_exact), "𫧇"), "结构索引 匕匕 包含 𫧇")
ok(contains(chars(bi_exact), "比"), "结构索引 匕匕 包含 比")
ok(not contains(chars(bi_exact), "昆"), "结构索引 匕匕 排除 昆")

local le_exact = store:lookup_leaf_structure({ store:find_token("了") })
ok(contains(chars(le_exact), "𠄏"), "结构索引 了 包含 𠄏")

ok(I.format_ids("⿿了", "bracket") == "[旋转]了", "旋转操作符 bracket 格式")
ok(I.format_ids("⿿了", "plain") == "了", "旋转操作符 plain 格式")

local lin = hybrid({ "木木" })
ok(utf8.char(store:cp_of_id(lin[1])) == "林", "O 木木 首选 林")
ok(contains(chars(lin), "啉"), "O 木木 包含 啉")

local o_le = hybrid({ "了" })
local o_le_pos = index_of(o_le, "𠄏")
ok(o_le_pos ~= nil and o_le_pos <= 3, "O 了 优先展示 𠄏")

local o_bi = hybrid({ "匕匕" })
ok(contains(chars(o_bi), "𫧇"), "O 匕匕 包含 𫧇")

-- 原始字形优先：同结构下先显示原文精确匹配，字频仅作最后兜底。
local o_miao = hybrid({ "纟", "目", "少" })
local o_miao_sim = index_of(o_miao, "缈")
local o_miao_trad = index_of(o_miao, "緲")
ok(o_miao_sim ~= nil and utf8.char(store:cp_of_id(o_miao[1])) == "缈",
   "O 纟目少 首选 缈")
ok(o_miao_sim ~= nil and o_miao_trad ~= nil and o_miao_sim < o_miao_trad,
   "O 纟目少 缈 在 緲 前")

local o_xiang = hybrid({ "纟", "目" })
ok(utf8.char(store:cp_of_id(o_xiang[1])) == "缃", "O 纟目 首选 缃")

local o_sha = hybrid({ "纟", "少" })
ok(utf8.char(store:cp_of_id(o_sha[1])) == "纱", "O 纟少 首选 纱")

local o_long = hybrid({ "龙" })
local o_long_pos = index_of(o_long, "拢")
local o_long_trad = index_of(o_long, "龍")
ok(o_long_pos ~= nil and
   (o_long_trad == nil or o_long_pos < o_long_trad),
   "O 龙 优先原始字形 拢")

local o_yan = hybrid({ "讠" })
local o_yan_pos = index_of(o_yan, "计")
local o_yan_trad = index_of(o_yan, "訁")
ok(o_yan_pos ~= nil and
   (o_yan_trad == nil or o_yan_pos < o_yan_trad),
   "O 讠 优先原始字形 计")
local he_ids = hybrid({ "人", "一", "口" })
ok(utf8.char(store:cp_of_id(he_ids[1])) == "合", "O 人一口 首选 合")
ok(utf8.char(store:cp_of_id(hybrid({ "木", "木", "口" })[1])) == "啉",
   "O 木木口 首选基本区 啉")
ok(utf8.char(store:cp_of_id(hybrid({ "水", "少" })[1])) == "沙",
   "O 水少 首选 沙")
ok(utf8.char(store:cp_of_id(hybrid({ "手", "分" })[1])) == "扮",
   "O 手分 首选 扮")
local renmu_pos = index_of(hybrid({ "人", "木" }), "休")
ok(renmu_pos ~= nil and renmu_pos <= 2, "O 人木 休 进入前二")
ok(utf8.char(store:cp_of_id(hybrid({ "丝", "少" })[1])) == "纱",
   "O 丝少 首选 纱")
ok(utf8.char(store:cp_of_id(hybrid({ "口", "丝" })[1])) == "咝",
   "O 口丝 首选 咝")
local you_leaves = store:leaves(store:id_of_cp(utf8.codepoint("由")))
ok(#you_leaves == 2, "由 叶子不含切片标记噪声")

-- 逆波兰后缀表达式
local sen_minus = hybrid({ "森", "木", "-" })
ok(utf8.char(store:cp_of_id(sen_minus[1])) == "林", "O 森木- 首选 林")

local da_minus = hybrid({ "达", "大", "-" })
ok(utf8.char(store:cp_of_id(da_minus[1])) == "辶", "O 达大- 首选 辶")

local excluded = chars(hybrid({ "木木", "口", "!" }))
ok(not contains(excluded, "啉"), "O 木木口! 排除 啉")
ok(#hybrid({ "木木", "木", "!" }) == 0, "O 木木木! 结果为空")

local zhang = hybrid({ "章", "日", "-", "十", "-" })
ok(utf8.char(store:cp_of_id(zhang[1])) == "立", "O 章日-十- 首选 立")

local chun = hybrid({ "春", "日", "-" })
ok(utf8.char(store:cp_of_id(chun[1])) == "𡗗", "O 春日- 首选 𡗗")

local pei = hybrid({ "佩", "亻", "-" })
ok(utf8.char(store:cp_of_id(pei[1])) == "𫥞", "O 佩亻- 首选 𫥞")

local miao_minus_water = hybrid({ "渺", "氵", "-" })
ok(utf8.char(store:cp_of_id(miao_minus_water[1])) == "眇", "O 渺氵- 首选 眇")

-- 一个状态层是同一个操作数：汉字串展开后作为整体参与后续运算。
local multi_operand = hybrid({ "章", "日十", "-" })
ok(utf8.char(store:cp_of_id(multi_operand[1])) == "立",
   "O 章 日十 - 首选 立")

local miao_group = hybrid({ "渺", "水", "少", "+", "-" })
ok(utf8.char(store:cp_of_id(miao_group[1])) == "目", "O 渺水少+- 首选 目")
local miao_group_raw = hybrid({ "渺水少+-" })
ok(utf8.char(store:cp_of_id(miao_group_raw[1])) == "目",
   "O 渺水少+- 单层表达式首选 目")

local sen_group = hybrid({ "森", "木", "木", "+", "-" })
ok(utf8.char(store:cp_of_id(sen_group[1])) == "木", "O 森木木+- 首选 木")

local grouped_excluded = chars(hybrid({ "木木", "口", "日", "+", "!" }))
ok(not contains(grouped_excluded, "啉"), "O 木木口日+! 排除 啉")
ok(not contains(grouped_excluded, "晽"), "O 木木口日+! 排除 晽")

local rpn_add = hybrid({ "木", "木", "+" })
ok(utf8.char(store:cp_of_id(rpn_add[1])) == "林", "RPN 木木+ 首选 林")
local rpn_chain = hybrid({ "森", "木", "-", "氵", "+" })
ok(utf8.char(store:cp_of_id(rpn_chain[1])) == "淋", "RPN 森木-氵+ 首选 淋")
-- 结尾减法且栈内仍有多个操作数时，显示栈顶的中间结果。
local rpn_partial_sub = hybrid({ "渺", "沙", "少", "-" })
ok(#rpn_partial_sub > 0, "RPN 渺沙少- 不消失")
ok(utf8.char(store:cp_of_id(rpn_partial_sub[1])) == "氵",
   "RPN 渺沙少- 首选 氵")
local rpn_full_sub = hybrid({ "渺", "沙", "少", "-", "-" })
ok(utf8.char(store:cp_of_id(rpn_full_sub[1])) == "眇",
   "RPN 渺沙少-- 首选 眇")
local rpn_two_operands = hybrid({ "木", "木" })
ok(utf8.char(store:cp_of_id(rpn_two_operands[1])) == "林",
   "RPN 木木 仍按同时包含")
local rpn_excluded = chars(hybrid({ "木", "木", "口", "!" }))
ok(not contains(rpn_excluded, "啉"), "RPN 木木口! 排除 啉")
local rpn_miao = hybrid({ "渺", "水", "少", "+", "-" })
ok(utf8.char(store:cp_of_id(rpn_miao[1])) == "目", "RPN 渺水少+- 首选 目")
ok(#hybrid({ "-" }) == 0, "RPN 运算符不足返回空")
ok(#hybrid({ "木", "+" }) == 0, "RPN 加法运算符不足返回空")
ok(#hybrid({ "木-" }) == 0, "RPN 单层表达式运算符不足返回空")

-- 单字后按 - 拆解为组成部件
local lin_decomp = chars(hybrid({ "林", "-" }))
ok(lin_decomp == "木", "O 林- 返回组成部件 木")
local sen_decomp = chars(hybrid({ "森", "-" }))
ok(sen_decomp == "木林", "O 森- 返回组成部件 木 林")
local xiang_decomp = chars(hybrid({ "相", "-" }))
ok(xiang_decomp == "木目", "O 相- 返回组成部件 木 目")
local da_decomp = chars(hybrid({ "达", "-" }))
ok(da_decomp == "辶大", "O 达- 保留原始字形 辶 大")
local mu_decomp = chars(hybrid({ "木", "-" }))
ok(mu_decomp == "十人", "O 木- 返回组成部件 十 人")
local zhao_decomp = chars(hybrid({ "照", "-" }))
ok(contains(zhao_decomp, "昭") and contains(zhao_decomp, "日")
   and contains(zhao_decomp, "刀") and contains(zhao_decomp, "口")
   and contains(zhao_decomp, "灬"),
   "O 照- 递归返回所有拆解部件 昭 日 刀 口 灬")
local zhang_decomp = chars(hybrid({ "章", "-" }))
ok(zhang_decomp == "立早日十", "O 章- 递归返回 立 早 日 十")
local long_decomp = chars(hybrid({ "龍", "-" }))
ok(contains(long_decomp, "𦚏") and contains(long_decomp, "立")
   and contains(long_decomp, "𳑳"),
   "O 龍- 递归返回所有拆解部件")
ok(#hybrid({ "森林", "-" }) == 0, "O 森林- 多字词不触发单字拆解")
ok(#hybrid({ "m", "-" }) == 0, "O m- 非汉字不触发单字拆解")
ok(I.rpn_can_apply({ "木" }, "-"), "单字后允许按 - 触发拆解")
ok(not I.rpn_can_apply({ "木" }, "+"), "单字后不允许按 +")
ok(not I.rpn_can_apply({ "森林" }, "-"), "多字词后不允许按 -")
ok(not I.rpn_can_apply({ "m" }, "-"), "非汉字后不允许按 -")
ok(I.is_single_char_decomp_state({ "森", "-" }), "识别单字拆解状态 O森-")
ok(not I.is_single_char_decomp_state({ "森林", "-" }), "多字词非单字拆解状态")
ok(not I.is_single_char_decomp_state({ "森", "木", "-" }), "二元 RPN 非单字拆解状态")
ok(not I.rpn_can_apply({ "森", "-" }, "-")
   and not I.rpn_can_apply({ "森", "-" }, "+")
   and not I.rpn_can_apply({ "森", "-" }, "!"),
   "O<单字>- 状态下禁止继续追加运算符")
ok(I.rpn_can_apply({ "渺", "沙", "少", "-" }, "-"),
   "二元 RPN 连续减法不受单字拆解规则影响")

-- 单层原始表达式按 RPN 求值
local raw_expr = hybrid({ "森木-" })
ok(utf8.char(store:cp_of_id(raw_expr[1])) == "林", "RPN 单层 森木- 首选 林")

local comps, excludes = I.evaluate_rpn_expression(store, { "森", "木", "-" }, full)
ok(#comps == 1 and comps[1] == "林" and #excludes == 0,
   "RPN 求值 森木- -> 林")
comps, excludes = I.evaluate_rpn_expression(store, { "木", "木", "口", "!" }, full)
ok(#comps == 2 and #excludes == 1 and excludes[1] == "口",
   "RPN 求值 木木口! 排除 口")

ok(I.is_component_expression("木木口!"), "RPN 部件表达式合法")
ok(I.is_component_expression("木木"), "纯部件表达式合法")
ok(not I.is_component_expression("木木(口)"), "括号表达式非法")
ok(I.is_component_expression("木木口"), "无运算符部件串仍合法")

local shao_shui = hybrid({ "少", "氵" })
ok(utf8.char(store:cp_of_id(shao_shui[1])) == "沙", "O 少+氵 首选 沙")

local qian_id = store:id_of_cp(utf8.codepoint("芌"))
local yu_id = store:id_of_cp(utf8.codepoint("芋"))
local qian_variants = store:variants(qian_id)
ok(#qian_variants == 1 and qian_variants[1] == yu_id, "芌 的异体字包含 芋")
local yu_variants = store:variants(yu_id)
ok(#yu_variants >= 2, "芋 有多个异体字")

-- O 模式部件编码委托普通 translator
local pending_cfg = { variant_trigger = "/" }
ok(I.is_component_code_pending("mu", pending_cfg), "O mu 委托 translator")
ok(I.is_component_code_pending("mukou", pending_cfg),
   "O mukou 委托 translator")
ok(I.is_component_code_pending("niRX", pending_cfg),
   "O niRX 委托 translator")
ok(not I.is_component_code_pending("木木", pending_cfg),
   "O 汉字表达式不委托")
ok(not I.is_component_code_pending("mu/", pending_cfg),
   "O 异体字查询不委托")

ok(I.has_han_char("木") and I.has_han_char("木口"),
   "候选含汉字判断")
ok(not I.has_han_char("abc") and not I.has_han_char("123"),
   "纯 ASCII 候选被过滤")

local layer = { components = { "木口" }, codes = { "木口" } }
ok(I.shorten_last_component_char(layer)
   and layer.components[1] == "木" and layer.codes[1] == "木",
   "多字组件退格逐字回退")
layer = { components = { "木" }, codes = { "木" } }
ok(not I.shorten_last_component_char(layer),
   "单字组件走整层删除")
layer = { components = { "木口" }, codes = { "mukou" } }
ok(not I.shorten_last_component_char(layer),
   "component/code 不一致时不逐字回退")

-- 部件顺序与连续子树约束回归测试
local siyan_ids = search("siyan")
local siyan_46d0 = index_of(siyan_ids, "䛐")
local siyan_5b4c = index_of(siyan_ids, "孌")
local siyan_9fbb = index_of(siyan_ids, "龻")
ok(siyan_46d0 ~= nil and (siyan_5b4c == nil or siyan_46d0 < siyan_5b4c)
   and (siyan_9fbb == nil or siyan_46d0 < siyan_9fbb),
   "I siyan 精确正序 䛐 排在跨结构拼合 孌/龻 之前")

local mu_kou = hybrid({ "木", "口" })
local mk_zhi = index_of(mu_kou, "枳")
local mk_bao = index_of(mu_kou, "保")
ok(mk_zhi ~= nil and (mk_bao == nil or mk_zhi < mk_bao),
   "O 木口 超集正序前缀 枳 排在逆序 保 之前")

local kou_mu = hybrid({ "口", "木" })
local km_lin = index_of(kou_mu, "啉")
local km_zhi = index_of(kou_mu, "枳")
ok(km_lin ~= nil and (km_zhi == nil or km_lin < km_zhi),
   "O 口木 超集正序前缀 啉 排在逆序 枳 之前")

local kou_ren_mu = hybrid({ "口", "人", "木" })
ok(utf8.char(store:cp_of_id(kou_ren_mu[1])) == "咻",
   "O 口人木 原子顺序完全匹配首选 咻")
local ren_mu_kou = hybrid({ "人", "木", "口" })
ok(utf8.char(store:cp_of_id(ren_mu_kou[1])) == "保",
   "O 人木口 常见基本字首选 保")

-- 𰁜 -> 亦 归一化（蛮/变/恋 等常用字可正常用“亦/yi”检出）
ok(utf8.char(store:cp_of_id(search("yichong")[1])) == "蛮",
   "I yichong 首选 蛮")
ok(utf8.char(store:cp_of_id(hybrid({ "亦", "虫" })[1])) == "蛮",
   "O 亦虫 首选 蛮")
local yiyou_pos = index_of(search("yiyou"), "变")
ok(yiyou_pos ~= nil and yiyou_pos <= 5, "I yiyou 前排包含 变")
ok(utf8.char(store:cp_of_id(search("yixin")[1])) == "恋",
   "I yixin 首选 恋")

ok(store.id_sorted_by_freq == true, "IDS 头部标志启用按频降序 id")
local mono_ok = true
for check_id = 0, math.min(store.num_chars - 2, 2000) do
  if store:hot_freq(check_id) < store:hot_freq(check_id + 1) then
    mono_ok = false
    break
  end
end
ok(mono_ok, "前 2000 个 id 频次单调非增")

local no_ext_bc = { [2] = true, [3] = true }
local blk_filtered = I.search_hybrid(store, { "人", "木" }, full, 60, no_ext_bc)
ok(#blk_filtered > 0, "禁用扩B/扩C后 O 人木 仍有候选")
local blk_clean = true
for _, id in ipairs(blk_filtered) do
  if no_ext_bc[store:hot_block(id)] then
    blk_clean = false
    break
  end
end
ok(blk_clean, "提前截断路径不泄露已禁用分区汉字")

local excl_hit = I.search_hybrid(store, { "木", "木", "口!" }, full, 60, nil)
local excl_set = {}
for _, id in ipairs(excl_hit) do excl_set[utf8.char(store:cp_of_id(id))] = true end
ok(not excl_set["啉"], "提前截断路径与排除操作符(!)一致")

-- 方案 A 兼容拆法（ALT_TREES）与 150 候选上限回归测试
ok(I.load_config({}).max_results == 150, "Lua 默认 max_results 为 150")
ok(#(store:alt_trees(store:id_of_cp(utf8.codepoint("束")))) >= 1,
   "束 存在 ALT_TREES 兼容拆法")

local mukz_150 = I.search_components(store, "mukz", 150, flypy, nil)
local pos_xing = index_of(mukz_150, "杏")
local pos_dai = index_of(mukz_150, "呆")
local pos_shu = index_of(mukz_150, "束")
local pos_exta = index_of(mukz_150, "㕲")
ok(pos_shu ~= nil and pos_xing ~= nil and pos_dai ~= nil
   and pos_xing < pos_shu and pos_dai < pos_shu
   and (pos_exta == nil or pos_shu < pos_exta),
   "I flypy mukz 兼容拆法 束 排在基本区主拆法 杏/呆 后且先于扩A 㕲")

local ldp_pos = index_of(I.search_components(store, "ldqryu", 150, flypy, nil), "𩻜")
ok(ldp_pos ~= nil and ldp_pos <= 3, "K ldqryu (Ildqryu) 𩻜排名前3")
local jmjmjm_chars = chars(I.search_components(store, "jmjmjm", 150, flypy, nil))
ok(contains(jmjmjm_chars, "𧢞"), "K jmjmjm (Ijmjmjm) 检出 U+2789E (𧢞)")

local omk = I.search_hybrid(store, { "木", "口" }, full, 150, nil)
local omk_shu = index_of(omk, "束")
local omk_xing = index_of(omk, "杏")
ok(omk_shu ~= nil and omk_xing ~= nil and omk_xing < omk_shu and omk_shu <= 20,
   "O 木口 兼容拆法 束 进入前排精确层且位于主拆法 杏 之后")

local kzhc_150 = I.search_components(store, "kzhc", 150, flypy, nil)
local pos_kzhc = index_of(kzhc_150, "𡀱")
local pos_hao = index_of(kzhc_150, "號")
ok(pos_kzhc ~= nil and pos_hao ~= nil and pos_kzhc < pos_hao,
   "I flypy kzhc 兼容拆法 𡀱 排在超集 號 之前")

local uiui = I.search_components(store, "uiyi", 150, flypy, nil)
ok(#uiui > 60 and #uiui <= 150, "高碰撞 2 音节 I uiyi 在 150 上限下可输出超过 60 个候选")

print(string.format("全部通过：%d 项", passed))
