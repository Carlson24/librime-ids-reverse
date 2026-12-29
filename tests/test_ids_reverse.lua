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
  "xform/iu([1-5])$/q$1/", "xform/(.)ei([1-5])$/$1w$2/", "xform/uan([1-5])$/r$1/",
  "xform/[uv]e([1-5])$/t$1/", "xform/un([1-5])$/y$1/", "xform/uo([1-5])$/o$1/", "xform/ie([1-5])$/p$1/",
  "xform/(.)iao([1-5])$/$1n$2/", "xform/(.)iang([1-5])$/$1l$2/", "xform/(.)iong([1-5])$/$1s$2/",
  "xform/(.)uai([1-5])$/$1k$2/", "xform/(.)ing([1-5])$/$1k$2/", "xform/(.)ian([1-5])$/$1m$2/",
  "xform/(.)uang([1-5])$/$1l$2/", "xform/(.)ai([1-5])$/$1d$2/", "xform/(.)en([1-5])$/$1f$2/",
  "xform/(.)eng([1-5])$/$1g$2/", "xform/(.)ang([1-5])$/$1h$2/", "xform/(.)an([1-5])$/$1j$2/",
  "xform/(.)ou([1-5])$/$1z$2/", "xform/(.)ao([1-5])$/$1c$2/", "xform/(.)in([1-5])$/$1b$2/",
  "xform/(.)ia([1-5])$/$1x$2/", "xform/(.)ua([1-5])$/$1x$2/", "xform/(.)ong([1-5])$/$1s$2/",
  "xform/(.)ui([1-5])$/$1v$2/",
}
local flypy = I.get_codec(store, { algebra = flypy_rules })

local passed = 0
local current_test = nil
local current_checks = 0
local function begin_test(name)
  assert(current_test == nil, "nested test: " .. tostring(current_test))
  current_test = name
  current_checks = 0
end
local function end_test()
  assert(current_test ~= nil, "end_test without begin_test")
  passed = passed + 1
  print(string.format("ok %d - %s (%d checks)", passed, current_test, current_checks))
  current_test = nil
end
local function ok(cond, msg)
  assert(current_test ~= nil, "ok outside test: " .. tostring(msg))
  if not cond then error("FAIL: [" .. current_test .. "] " .. msg, 2) end
  current_checks = current_checks + 1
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

do
begin_test("Store 基础统计与字符 id 双向映射")
ok(store.num_chars > 100000, "字符数量")
ok(store.num_tokens > 10000, "部件 token 数量")
ok(store.num_keys > 10000, "倒排 key 数量")

local wood = utf8.codepoint("木")
local wood_id = store:id_of_cp(wood)
ok(wood_id ~= 0xFFFFFFFF, "木 的稠密 id")
ok(store:cp_of_id(wood_id) == wood, "id/cp 双向一致")
end_test()

begin_test("文本规范化、IDS 格式与候选注释")
ok(I.canon("辶") == "⻌", "Canon 归一")
ok(I.format_ids("⿰木木", "bracket") == "[左右]木木", "IDS bracket 格式")
ok(I.format_ids("⿰木木", "plain") == "木木", "IDS plain 格式")
ok(I.build_comment(store, wood_id, true, true, true, true, "unicode")
   :find("6728", 1, true) ~= nil, "候选注释包含 Unicode")
ok(I.ids_of_text(store, "木") ~= "", "IDS 结构输出")
end_test()
end

do
begin_test("拼音解码与 pending 解析")
local kz = flypy:decode_exact("kz3")
ok(#kz == 1 and kz[1] == "kou3", "flypy 双拼 kz3 -> kou3")
local mn_segs = I.segment_alpha_string(store, "mn4", flypy)
ok(#mn_segs == 1 and mn_segs[1] == "miao4", "flypy mn4 -> miao4")
local mn_pending = I.parse_pending_components(store, "mn4", flypy)
ok(mn_pending.valid and #mn_pending.tokens == 1
   and mn_pending.tokens[1] == "miao4", "pending mn4 -> miao4")
end_test()
begin_test("带调部件候选与全拼切分")
local miao3 = chars(I.get_component_candidates(store, "miao3", full, 0))
local miao4 = chars(I.get_component_candidates(store, "miao4", full, 0))
local miao2 = chars(I.get_component_candidates(store, "miao2", full, 0))
ok(contains(miao3, "渺") and contains(miao3, "妙")
   and contains(miao4, "妙") and contains(miao2, "苗"), "带调 miao 部件候选")
local segs = I.segment_alpha_string(store, "mu4kou3", full)
ok(#segs == 2 and segs[1] == "mu4" and segs[2] == "kou3", "全拼切分 mu4kou3")
end_test()

begin_test("拼写代数切分与严格全拼拒绝")
-- 拼写代数
local mukz = I.segment_alpha_string(store, "mu4kz3", flypy)
ok(#mukz == 2 and mukz[1] == "mu4" and mukz[2] == "kou3", "flypy 切分 mu4kz3")
local strict_kou = I.segment_alpha_string(store, "kou3", flypy)
ok(not (#strict_kou == 1 and strict_kou[1] == "kou3"),
   "严格 algebra 不接受未保留的全拼")
end_test()

begin_test("abbrev 简拼规则")
local abbrev = I.build_codec(store, { "abbrev/^([a-z]).+$/$1/" })
local abbrev_m = abbrev:decode_exact("m")
ok(#abbrev_m > 10, "abbrev 展开多个拼音")
local abbrev_seg = abbrev:segment("m")
ok(#abbrev_seg == 1 and abbrev_seg[1] == "m", "abbrev 歧义编码保留原文")
end_test()

begin_test("derive 规则")
local derive = I.build_codec(store, { "derive/^([jqxy])u([1-5])$/$1v$2/" })
local d1 = derive:decode_exact("jv4")
local d2 = derive:decode_exact("ju4")
ok(#d1 == 1 and d1[1] == "ju4", "derive 新编码")
ok(#d2 == 1 and d2[1] == "ju4", "derive 保留原编码")
end_test()

begin_test("fuzz 模糊规则")
local fuzzy = I.build_codec(store, { "fuzz/^zh/z/" })
local fz = fuzzy:decode_exact("za1")
local has_zha = false
for _, py in ipairs(fz) do if py == "zha1" then has_zha = true end end
ok(has_zha, "fuzz 生成模糊编码")
end_test()

begin_test("xlit/reorder/erase 与非法规则回退")
local fake = { valid_pinyins = { ["abc"] = true }, num_chars = 0 }
local xlit = I.build_codec(fake, { "xlit/abc/xyz/" })
local xl = xlit:decode_exact("xyz")
ok(#xl == 1 and xl[1] == "abc", "xlit 字符映射")
local reorder = I.build_codec(fake, { "reorder/cba/" })
local ro = reorder:decode_exact("cba")
ok(#ro == 1 and ro[1] == "abc", "reorder 重排")
local erase = I.build_codec(fake, { "erase/^abc$/" })
ok(#erase:decode_exact("abc") == 0, "erase 删除整条编码")
local bad_mixed = I.build_codec(fake, { "xlit/abc/xyz/", "bogus/rule" })
ok(#bad_mixed:decode_exact("xyz") == 0
   and #bad_mixed:decode_exact("abc") == 1,
   "任一代数规则非法时整组回退为空规则")
end_test()

begin_test("带调拼音精确/前缀查询")
local kou_chars = chars(I.get_pinyin_candidates(store, "kou3", 0))
ok(contains(kou_chars, "口"), "带调标准拼音候选 kou3 含 口")
local de_chars = chars(I.get_pinyin_candidates(store, "de5", 0))
ok(contains(de_chars, "的"), "轻声 de5 候选含 的")
ok(#full:decode_exact("mu") == 0, "默认 codec 不接受无调码 mu")
local mu4_exact = full:decode_exact("mu4")
ok(#mu4_exact == 1 and mu4_exact[1] == "mu4", "带调精确解码 mu4")
local mu_prefix = full:decode_prefix("mu")
local has_mu3, has_mu4 = false, false
for _, py in ipairs(mu_prefix) do
  if py == "mu3" then has_mu3 = true end
  if py == "mu4" then has_mu4 = true end
end
ok(has_mu3 and has_mu4, "前缀 mu 展开带调音节")
end_test()

begin_test("flypy 多音节解码与候选")
local mukz_tokens = flypy:segment("mu4kz3")
ok(#mukz_tokens == 2 and mukz_tokens[1] == "mu4" and mukz_tokens[2] == "kou3",
   "flypy 多音节解码")
local kz_chars = chars(I.get_component_candidates(store, "kz3", flypy, 0))
ok(contains(kz_chars, "口"), "flypy 输入码 kz3 候选包含 口")
local mn_chars = chars(I.get_component_candidates(store, "mn4'", flypy, 0))
ok(contains(mn_chars, "妙"), "flypy 输入码 mn4 候选包含 妙")

local pending = I.parse_pending_components(store, "mu4kou3", full)
ok(pending.valid and #pending.tokens == 2, "pending 多音节带调解析")
end_test()

begin_test("mu4/mu3 单音节部件候选")
local function first_component(code)
  local ids = I.get_component_candidates(store, code, full, 20)
  return chars(ids), ids
end
local mu4_chars = first_component("mu4")
local mu3_chars = first_component("mu3")
ok(contains(mu4_chars, "木") and contains(mu4_chars, "目")
   and not contains(mu4_chars, "母"), "mu4 部件候选")
ok(contains(mu3_chars, "母") and not contains(mu3_chars, "木"),
   "mu3 部件候选")
end_test()
end

do
begin_test("sha1/sha4 候选与前缀上限")
ok(store.version == 6, "数据版本为 IDS5 v6")
local sha_ids = I.get_component_candidates(store, "sha1", full, 0)
local sha_chars = chars(sha_ids)
ok(#sha_ids > 50, "sha1 候选数量 > 50")
ok(contains(sha_chars, "砂") and contains(sha_chars, "鲨")
   and contains(sha_chars, "纱"), "sha1 包含 砂/鲨/纱")
ok(contains(sha_chars, "挲"), "sha1 包含异读 挲")
local sha4_chars = chars(I.get_component_candidates(store, "sha4", full, 0))
ok(contains(sha4_chars, "啥"), "sha4 包含 啥")
local sh_prefix = I.get_component_candidates(store, "sh", full, 10)
ok(#sh_prefix == 10, "前缀候选保留上限")
end_test()
end

local function hybrid(components)
  return I.search_hybrid(store, components, 60, nil)
end

local function search(q, codec)
  return I.search_components(store, q, 60, codec or full, nil)
end

do
begin_test("I 模式基础检索与部件优先")
local kouhao = search("kou3hao4")
ok(#kouhao > 0, "I kou3hao4 非空")
ok(contains(chars(kouhao), "號"), "I kou3hao4 包含 號")
ok(utf8.char(store:cp_of_id(search("mu4mu4mu4")[1])) == "森", "I mu4mu4mu4 首选 森")
local mu_ids = search("mu4")
ok(index_of(mu_ids, "木") == 1 and index_of(mu_ids, "目") == 2,
   "I mu4 优先部件 木/目")
local mu_wood = index_of(mu_ids, "木")
local mu_compound = index_of(mu_ids, "沐")
ok(mu_wood ~= nil and mu_compound ~= nil and mu_wood < mu_compound,
   "I mu4 部件排在合体字前")
ok(utf8.char(store:cp_of_id(search("mu3")[1])) == "母", "I mu3 首选 母")
end_test()
begin_test("I 模式顺序与输入码优先")
local dingkou_ids = search("ding1kou3")
ok(utf8.char(store:cp_of_id(dingkou_ids[1])) == "可", "I ding1kou3 首选 可")
local dingkou_ke = index_of(dingkou_ids, "可")
local dingkou_ding = index_of(dingkou_ids, "叮")
ok(dingkou_ke ~= nil and dingkou_ding ~= nil and dingkou_ke < dingkou_ding,
   "I ding1kou3 顺序完全匹配优先")
ok(utf8.char(store:cp_of_id(search("kz3", flypy)[1])) == "口",
   "I flypy kz3 优先部件 口")
end_test()
begin_test("I 模式多音节组合与首选")
ok(contains(chars(search("shui3gong1")), "江"), "I shui3gong1 包含 江")
ok(contains(chars(search("bi3bi3")), "比"), "I bi3bi3 包含 比")
ok(utf8.char(store:cp_of_id(search("huo3huo3huo3huo3")[1])) == "燚",
   "I huo3huo3huo3huo3 首选 燚")
ok(utf8.char(store:cp_of_id(search("huo3huo3huo3")[1])) == "焱",
   "I huo3huo3huo3 首选 焱")
local shuis = search("shui3shui3shui3")
local miao_index = index_of(shuis, "淼")
ok(miao_index ~= nil and miao_index <= 3, "I shui3shui3shui3 淼 进入前三")
local binghuohuo = search("bing4huo3huo3")
ok(utf8.char(store:cp_of_id(binghuohuo[1])) == "痰",
   "I bing4huo3huo3 首选 痰")
local flypy_bkhoho = search("bk4ho3ho3", flypy)
ok(utf8.char(store:cp_of_id(flypy_bkhoho[1])) == "痰",
   "I flypy bk4ho3ho3 首选 痰")
ok(utf8.char(store:cp_of_id(search("bing4yan2")[1])) == "痰",
   "I bing4yan2 首选 痰")
ok(utf8.char(store:cp_of_id(search("bk4yj2", flypy)[1])) == "痰",
   "I flypy bk4yj2 首选 痰")
ok(utf8.char(store:cp_of_id(search("yj2ho3ho3", flypy)[1])) == "谈",
   "I flypy yj2ho3ho3 首选 谈")
local yanwu_pos = index_of(search("yan2wu2"), "误")
ok(yanwu_pos ~= nil and yanwu_pos <= 5, "I yan2wu2 误 进入前五")
ok(utf8.char(store:cp_of_id(search("yi1")[1])) == "一", "I yi1 首选 一")
ok(utf8.char(store:cp_of_id(search("bing4")[1])) == "疒", "I bing4 首选 疒")
ok(utf8.char(store:cp_of_id(search("huo3le4")[1])) == "烁", "I huo3le4 首选 烁")
end_test()
begin_test("I 模式前缀与输入边界")
ok(#search("m") > 0, "I 前缀 m 非空")
ok(#search("sh") > 0, "I 前缀 sh 非空")
ok(#search("木口") == 0, "I 模式不支持汉字部件输入")
ok(#search("kz3hc4", flypy) > 0, "I flypy kz3hc4 非空")
ok(#search("kou3hao4", flypy) == 0, "I flypy 严格拒绝全拼")
ok(#search("kz", flypy) > 0, "I flypy 前缀 kz 非空")
end_test()
end

do
begin_test("结构索引与旋转 IDC 格式")
local bi_tokens = { store:find_token("匕"), store:find_token("匕") }
local bi_exact = store:lookup_leaf_structure(bi_tokens)
ok(contains(chars(bi_exact), "𫧇"), "结构索引 匕匕 包含 𫧇")
ok(contains(chars(bi_exact), "比"), "结构索引 匕匕 包含 比")
ok(not contains(chars(bi_exact), "昆"), "结构索引 匕匕 排除 昆")

local le_exact = store:lookup_leaf_structure({ store:find_token("了") })
ok(contains(chars(le_exact), "𠄏"), "结构索引 了 包含 𠄏")

ok(I.format_ids("⿿了", "bracket") == "[旋转]了", "旋转操作符 bracket 格式")
ok(I.format_ids("⿿了", "plain") == "了", "旋转操作符 plain 格式")
end_test()
end

do
begin_test("O 模式基础检索")
local lin = hybrid({ "木木" })
ok(utf8.char(store:cp_of_id(lin[1])) == "林", "O 木木 首选 林")
ok(contains(chars(lin), "啉"), "O 木木 包含 啉")

local o_le = hybrid({ "了" })
local o_le_pos = index_of(o_le, "𠄏")
ok(o_le_pos ~= nil and o_le_pos <= 3, "O 了 优先展示 𠄏")

local o_bi = hybrid({ "匕匕" })
ok(contains(chars(o_bi), "𫧇"), "O 匕匕 包含 𫧇")
end_test()

begin_test("O 模式原始字形优先")
-- 原始字形优先：同结构下先显示原文精确匹配，字频仅作最后兜底。
local o_miao = hybrid({ "纟", "目", "少" })
local o_miao_sim = index_of(o_miao, "缈")
local o_miao_trad = index_of(o_miao, "緲")
ok(o_miao_sim ~= nil and utf8.char(store:cp_of_id(o_miao[1])) == "缈",
   "O 纟目少 首选 缈")
ok(o_miao_sim == 1 and o_miao_trad == nil,
   "O 纟目少 严格匹配 纟，不混入含 糸 的 緲")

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
end_test()
begin_test("O 模式精确顺序与超集候选")
local he_ids = hybrid({ "人", "一", "口" })
ok(utf8.char(store:cp_of_id(he_ids[1])) == "合", "O 人一口 首选 合")
local mmm_ids = hybrid({ "木", "木", "口" })
local mmm_lin = index_of(mmm_ids, "啉")
ok(utf8.char(store:cp_of_id(mmm_ids[1])) == "𠵂"
   and mmm_lin ~= nil and mmm_lin <= 3,
   "O 木木口 精确顺序 𠵂 首选，啉 进入前三")
local shao_ids = hybrid({ "水", "少" })
local shao_sha = index_of(shao_ids, "沙")
ok(utf8.char(store:cp_of_id(shao_ids[1])) == "𣲦"
   and shao_sha ~= nil and shao_sha <= 3,
   "O 水少 原始字形 𣲦 首选，沙 进入前三")
local shoufen_ids = hybrid({ "手", "分" })
local shoufen_ban = index_of(shoufen_ids, "扮")
ok(utf8.char(store:cp_of_id(shoufen_ids[1])) == "𭠓"
   and shoufen_ban ~= nil and shoufen_ban <= 3,
   "O 手分 原始字形 𭠓 首选，扮 进入前三")
local renmu_pos = index_of(hybrid({ "人", "木" }), "休")
ok(renmu_pos ~= nil and renmu_pos <= 3, "O 人木 休 进入前三")
end_test()
begin_test("O 模式丝/口组合与叶子清洗")
ok(utf8.char(store:cp_of_id(hybrid({ "丝", "少" })[1])) == "纱",
   "O 丝少 首选 纱")
ok(utf8.char(store:cp_of_id(hybrid({ "口", "丝" })[1])) == "咝",
   "O 口丝 首选 咝")
local you_leaves = store:leaves(store:id_of_cp(utf8.codepoint("由")))
ok(#you_leaves == 2, "由 叶子不含切片标记噪声")
end_test()
end

-- 逆波兰后缀表达式
do
begin_test("RPN 减法与排除基础")
local sen_minus = hybrid({ "森", "木", "-" })
ok(utf8.char(store:cp_of_id(sen_minus[1])) == "林", "O 森木- 首选 林")

local da_minus = hybrid({ "达", "大", "-" })
ok(utf8.char(store:cp_of_id(da_minus[1])) == "辶", "O 达大- 首选 辶")

local excluded = chars(hybrid({ "木木", "口", "!" }))
ok(not contains(excluded, "啉"), "O 木木口! 排除 啉")
ok(#hybrid({ "木木", "木", "!" }) == 0, "O 木木木! 结果为空")
end_test()

begin_test("RPN 连续减法与单字扣除")
local zhang = hybrid({ "章", "日", "-", "十", "-" })
ok(utf8.char(store:cp_of_id(zhang[1])) == "立", "O 章日-十- 首选 立")

local chun = hybrid({ "春", "日", "-" })
ok(utf8.char(store:cp_of_id(chun[1])) == "𡗗", "O 春日- 首选 𡗗")

local pei = hybrid({ "佩", "亻", "-" })
ok(utf8.char(store:cp_of_id(pei[1])) == "𫥞", "O 佩亻- 首选 𫥞")

local miao_minus_water = hybrid({ "渺", "氵", "-" })
ok(utf8.char(store:cp_of_id(miao_minus_water[1])) == "眇", "O 渺氵- 首选 眇")
end_test()

begin_test("RPN 操作数分组、加法与排除")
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
end_test()

begin_test("RPN 加法、链式运算与栈不足")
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
end_test()

begin_test("单字拆解部件结果")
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
ok(zhao_decomp == "昭灬日召刀口",
   "O 照- 按广度优先返回 昭 灬 日 召 刀 口")
local zhang_decomp = chars(hybrid({ "章", "-" }))
ok(zhang_decomp == "立早日十", "O 章- 递归返回 立 早 日 十")
local long_decomp = chars(hybrid({ "龍", "-" }))
ok(long_decomp == "𦚏𳑳立⺝𠃑一乚三冂二"
   and not contains(long_decomp, "弯")
   and not contains(long_decomp, "钩"),
   "O 龍- 按大拆优先递归返回且不含弯/钩等笔画名")
end_test()
begin_test("单字拆解触发与状态判定")
ok(#hybrid({ "森林", "-" }) == 0, "O 森林- 多字词不触发单字拆解")
ok(#hybrid({ "m", "-" }) == 0, "O m- 非汉字不触发单字拆解")
ok(I.rpn_can_apply({ "木" }, "-"), "单字后允许按 - 触发拆解")
ok(not I.rpn_can_apply({ "木" }, "+"), "单字后不允许按 +")
ok(not I.rpn_can_apply({ "森林" }, "-"), "多字词后不允许按 -")
ok(not I.rpn_can_apply({ "m" }, "-"), "非汉字后不允许按 -")
ok(I.is_single_char_decomp_state({ "森", "-" }), "识别单字拆解状态 O森-")
ok(not I.is_single_char_decomp_state({ "森林", "-" }), "多字词非单字拆解状态")
ok(not I.is_single_char_decomp_state({ "森", "木", "-" }), "二元 RPN 非单字拆解状态")
ok(I.is_single_char_variant_state({ "葵", "=" }), "识别单字异体字状态 O葵=")
ok(not I.is_single_char_variant_state({ "森林", "=" }), "多字词非单字异体字状态")
ok(not I.is_single_char_variant_state({ "森", "木", "=" }), "二元 RPN 非单字异体字状态")
ok(not I.is_single_char_variant_state({ "葵", "-" }), "O葵- 非异体字状态")
ok(not I.rpn_can_apply({ "森", "-" }, "-")
   and not I.rpn_can_apply({ "森", "-" }, "+")
   and not I.rpn_can_apply({ "森", "-" }, "!"),
   "O<单字>- 状态下禁止继续追加运算符")
ok(I.rpn_can_apply({ "渺", "沙", "少", "-" }, "-"),
   "二元 RPN 连续减法不受单字拆解规则影响")
end_test()

begin_test("单层原始表达式 RPN")
-- 单层原始表达式按 RPN 求值
local raw_expr = hybrid({ "森木-" })
ok(utf8.char(store:cp_of_id(raw_expr[1])) == "林", "RPN 单层 森木- 首选 林")
end_test()
end

-- O 模式直接汉字检索：拆分为部件与运算符后求值，不经过输入编码。
do
begin_test("直接汉字表达式拆分与检索")
local direct_tokens = I.split_component_expression("森木-")
ok(#direct_tokens == 3 and direct_tokens[1] == "森"
   and direct_tokens[2] == "木" and direct_tokens[3] == "-",
   "O 直接汉字表达式拆分 森木-")
local direct_search = I.search_hybrid(store, direct_tokens, 60, nil)
ok(utf8.char(store:cp_of_id(direct_search[1])) == "林",
   "O 直接汉字检索 森木- 首选 林")
local direct_pair = I.split_component_expression("木木口!")
ok(#direct_pair == 4 and direct_pair[4] == "!", "O 直接汉字表达式拆分 木木口!")
local direct_excluded = chars(I.search_hybrid(store, direct_pair, 60, nil))
ok(not contains(direct_excluded, "啉"), "O 直接汉字检索 木木口! 排除 啉")
ok(#I.split_component_expression("mu4") == 0,
   "O 直接汉字表达式拒绝 ASCII 编码")
local direct_combined = I.split_component_expression("木+")
ok(utf8.char(store:cp_of_id(I.search_hybrid(
     store, { "木", table.unpack(direct_combined) }, 60, nil)[1])) == "林",
   "O 已选部件与直接汉字表达式可连续求值")
end_test()

begin_test("RPN 求值与部件表达式合法性")
local comps, excludes = I.evaluate_rpn_expression(store, { "森", "木", "-" })
ok(#comps == 1 and comps[1] == "林" and #excludes == 0,
   "RPN 求值 森木- -> 林")
comps, excludes = I.evaluate_rpn_expression(store, { "木", "木", "口", "!" })
ok(#comps == 2 and #excludes == 1 and excludes[1] == "口",
   "RPN 求值 木木口! 排除 口")

ok(I.is_component_expression("木木口!"), "RPN 部件表达式合法")
ok(I.is_component_expression("木木"), "纯部件表达式合法")
ok(not I.is_component_expression("木木(口)"), "括号表达式非法")
ok(I.is_component_expression("木木口"), "无运算符部件串仍合法")
end_test()
end

-- 可配置操作符：同一个表达式层/解析接口接受配置的显示字符并归一化为规范记号。
do
begin_test("自定义与多字节操作符")
local custom_ops = { plus = ";", minus = "~", exclude = "?" }
ok(I.operator_canonical(";", custom_ops) == "+"
   and I.operator_canonical("~", custom_ops) == "-"
   and I.operator_canonical("?", custom_ops) == "!", "自定义操作符映射规范记号")
ok(I.operator_canonical("-", custom_ops) == nil,
   "自定义后旧默认符号不再作为操作符")
ok(I.normalize_component_expression("森木~氵;", custom_ops) == "森木-氵+",
   "自定义操作符表达式归一化")
local custom_tokens = I.split_component_expression("森木~", custom_ops)
ok(#custom_tokens == 3 and custom_tokens[3] == "-",
   "自定义操作符表达式拆分归一化为 -")
ok(I.is_component_expression("森木~", custom_ops)
   and not I.is_component_expression("森木~")
   and not I.is_component_expression("森木-", custom_ops),
   "自定义操作符表达式合法性按配置判断")
local custom_excluded = chars(I.search_hybrid(
  store, I.split_component_expression("木木口?", custom_ops), 60, nil))
ok(not contains(custom_excluded, "啉"), "自定义排除操作符检索排除 啉")
local custom_layer = { components = { "森木-" }, codes = { "森木~" } }
ok(I.shorten_last_component_char(custom_layer, custom_ops)
   and custom_layer.components[1] == "森木"
   and custom_layer.codes[1] == "森木",
   "自定义操作符表达式层退格逐字符回退")

-- 多字节可见字符作为操作符同样支持解析、拆分与归一化。
local wide_ops = { plus = "；", minus = "～", exclude = "？" }
ok(I.normalize_component_expression("森木～", wide_ops) == "森木-",
   "多字节自定义操作符归一化")
local wide_tokens = I.split_component_expression("木木口？", wide_ops)
ok(#wide_tokens == 4 and wide_tokens[4] == "!",
   "多字节自定义操作符表达式拆分")
local wide_match, wide_len = I.match_operator_at("～", 0, wide_ops)
ok(wide_match == "-" and wide_len == #"～",
   "多字节自定义操作符按完整 UTF-8 字符匹配")
end_test()
end

-- 配置读取：ids_reverse/operator/{plus,minus,exclude}。
do
begin_test("默认/自定义配置与旧 tag 移除")
local def_cfg = I.load_config({})
ok(def_cfg.operator.plus == "+" and def_cfg.operator.minus == "-"
   and def_cfg.operator.exclude == "!", "操作符默认配置为 + - !")
local function mock_config(values)
  return {
    get_string = function(_, key) return values[key] end,
    get_list = function() return nil end,
    get_int = function() return nil end,
    get_bool = function() return nil end,
  }
end
local op_values = {
  ["ids_reverse/operator/plus"] = ";",
  ["ids_reverse/operator/minus"] = "~",
  ["ids_reverse/operator/exclude"] = "?",
}
local op_cfg = I.load_config({
  engine = { schema = { config = mock_config(op_values) } },
})
ok(op_cfg.operator.plus == ";" and op_cfg.operator.minus == "~"
   and op_cfg.operator.exclude == "?", "嵌套 operator 配置读取")
ok(def_cfg.tag == "ids_reverse", "统一 tag 默认 ids_reverse")
ok(I.load_config({
  engine = { schema = { config = mock_config({
    ["ids_reverse/tag"] = "custom_tag",
  }) } },
}).tag == "custom_tag", "统一 tag 配置读取")
ok((function()
  local legacy = I.load_config({
    engine = { schema = { config = mock_config({
      ["ids_reverse/search_tag"] = "legacy_search",
      ["ids_reverse/hybrid_tag"] = "legacy_hybrid",
    }) } },
  })
  return legacy.tag == "ids_reverse"
     and legacy.search.tag == nil
     and legacy.hybrid.tag == nil
end)(), "旧 search_tag/hybrid_tag 已移除")
end_test()
begin_test("非法/冲突/保留操作符回退")
local invalid_cfg = I.load_config({
  engine = { schema = { config = mock_config({
    ["ids_reverse/operator/plus"] = "ab",
  }) } },
})
ok(invalid_cfg.operator.plus == "+" and invalid_cfg.operator.minus == "-"
   and invalid_cfg.operator.exclude == "!",
   "非法操作符配置（多字符）回退默认")
local conflict_cfg = I.load_config({
  engine = { schema = { config = mock_config({
    ["ids_reverse/operator/plus"] = ";",
    ["ids_reverse/operator/minus"] = ";",
  }) } },
})
ok(conflict_cfg.operator.plus == "+" and conflict_cfg.operator.minus == "-"
   and conflict_cfg.operator.exclude == "!",
   "重复操作符配置回退默认")
local reserved_cfg = I.load_config({
  engine = { schema = { config = mock_config({
    ["ids_reverse/operator/plus"] = "/",
  }) } },
})
ok(reserved_cfg.operator.plus == "+" and reserved_cfg.operator.minus == "-"
   and reserved_cfg.operator.exclude == "!",
   "与 variant_trigger 冲突的操作符配置回退默认")
end_test()
begin_test("operator/variant 校验与回退")
local invalid_variant_cfg = I.load_config({
  engine = { schema = { config = mock_config({
    ["ids_reverse/operator/variant"] = "ab",
  }) } },
})
ok(invalid_variant_cfg.operator.variant == "=",
   "非法 variant 操作符配置回退默认")
local empty_variant_cfg = I.load_config({
  engine = { schema = { config = mock_config({
    ["ids_reverse/operator/variant"] = "",
  }) } },
})
ok(empty_variant_cfg.operator.variant == "",
   "variant 操作符允许配置为空串")
local variant_conflict_cfg = I.load_config({
  engine = { schema = { config = mock_config({
    ["ids_reverse/operator/plus"] = ";",
    ["ids_reverse/operator/variant"] = ";",
  }) } },
})
ok(variant_conflict_cfg.operator.plus == ";"
   and variant_conflict_cfg.operator.variant == "=",
   "variant 与其他操作符冲突时回退默认")
end_test()
end

do
begin_test("O 少+氵与异体字数据")
local shao_shui = hybrid({ "少", "氵" })
ok(utf8.char(store:cp_of_id(shao_shui[1])) == "沙", "O 少+氵 首选 沙")

local qian_id = store:id_of_cp(utf8.codepoint("芌"))
local yu_id = store:id_of_cp(utf8.codepoint("芋"))
local qian_variants = store:variants(qian_id)
ok(#qian_variants >= 1 and qian_variants[1] == yu_id, "芌 的异体字包含 芋")
local yu_variants = store:variants(yu_id)
ok(#yu_variants >= 2, "芋 有多个异体字")
end_test()

begin_test("O 模式委托判定与汉字判断")
-- O 模式部件编码委托普通 translator
local pending_cfg = { variant_trigger = "/" }
ok(I.is_component_code_pending("mu4", pending_cfg), "O mu4 委托 translator")
ok(I.is_component_code_pending("mu4kou3", pending_cfg),
   "O mu4kou3 委托 translator")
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
end_test()

begin_test("组件逐字退格规则")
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
end_test()
end

-- 部件顺序与连续子树约束回归测试
do
begin_test("部件顺序与超集正序约束")
local siyan_ids = search("si1yan2")
local siyan_46d0 = index_of(siyan_ids, "䛐")
local siyan_5b4c = index_of(siyan_ids, "孌")
local siyan_9fbb = index_of(siyan_ids, "龻")
ok(siyan_46d0 ~= nil and (siyan_5b4c == nil or siyan_46d0 < siyan_5b4c)
   and (siyan_9fbb == nil or siyan_46d0 < siyan_9fbb),
   "I si1yan2 精确正序 䛐 排在跨结构拼合 孌/龻 之前")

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
end_test()

local kou_ren_mu = hybrid({ "口", "人", "木" })
begin_test("原子顺序完全匹配与 亦/yi 归一化")
ok(utf8.char(store:cp_of_id(kou_ren_mu[1])) == "咻",
   "O 口人木 原子顺序完全匹配首选 咻")
local ren_mu_kou = hybrid({ "人", "木", "口" })
ok(utf8.char(store:cp_of_id(ren_mu_kou[1])) == "𠉉"
   and index_of(ren_mu_kou, "保") == 2,
   "O 人木口 精确顺序 𠉉 首选，保 次之")

-- 𰁜 -> 亦 归一化（蛮/变/恋 等常用字可正常用“亦/yi”检出）
ok(utf8.char(store:cp_of_id(search("yi4chong2")[1])) == "蛮",
   "I yi4chong2 首选 蛮")
local yichong_ids = hybrid({ "亦", "虫" })
ok(utf8.char(store:cp_of_id(yichong_ids[1])) == "𧊤"
   and index_of(yichong_ids, "蛮") == 2,
   "O 亦虫 原始字形 𧊤 首选，蛮 次之")
local yiyou_pos = index_of(search("yi4you4"), "变")
ok(yiyou_pos ~= nil and yiyou_pos <= 5, "I yi4you4 前排包含 变")
ok(utf8.char(store:cp_of_id(search("yi4xin1")[1])) == "恋",
   "I yi4xin1 首选 恋")
end_test()

begin_test("ID 频序标志与单调性")
ok(store.id_sorted_by_freq == true, "IDS 头部标志启用按频降序 id")
local mono_ok = true
for check_id = 0, math.min(store.num_chars - 2, 2000) do
  if store:hot_freq(check_id) < store:hot_freq(check_id + 1) then
    mono_ok = false
    break
  end
end
ok(mono_ok, "前 2000 个 id 频次单调非增")
end_test()

begin_test("禁用分区与排除操作符一致性")
local no_ext_bc = { [2] = true, [3] = true }
local blk_filtered = I.search_hybrid(store, { "人", "木" }, 60, no_ext_bc)
ok(#blk_filtered > 0, "禁用扩B/扩C后 O 人木 仍有候选")
local blk_clean = true
for _, id in ipairs(blk_filtered) do
  if no_ext_bc[store:hot_block(id)] then
    blk_clean = false
    break
  end
end
ok(blk_clean, "提前截断路径不泄露已禁用分区汉字")

local excl_hit = I.search_hybrid(store, { "木", "木", "口!" }, 60, nil)
local excl_set = {}
for _, id in ipairs(excl_hit) do excl_set[utf8.char(store:cp_of_id(id))] = true end
ok(not excl_set["啉"], "提前截断路径与排除操作符(!)一致")
end_test()
end

do
-- 方案 A 兼容拆法（ALT_TREES）与 150 候选上限回归测试
begin_test("默认候选上限与 ALT_TREES 存在")
ok(I.load_config({}).max_results == 150, "Lua 默认 max_results 为 150")
ok(I.load_config({}).unshifted_operators == true, "Lua 默认开启免 Shift 加减号 (unshifted_operators)")
ok(#(store:alt_trees(store:id_of_cp(utf8.codepoint("束")))) >= 1,
   "束 存在 ALT_TREES 兼容拆法")
end_test()
begin_test("ALT_TREES 与 150 候选上限回归")

local mukz_150 = I.search_components(store, "mu4kz3", 150, flypy, nil)
local pos_xing = index_of(mukz_150, "杏")
local pos_dai = index_of(mukz_150, "呆")
local pos_shu = index_of(mukz_150, "束")
local pos_exta = index_of(mukz_150, "㕲")
ok(pos_shu ~= nil and pos_xing ~= nil and pos_dai ~= nil
   and pos_xing < pos_shu and pos_dai < pos_shu
   and pos_exta ~= nil and pos_exta < pos_shu,
   "I flypy mu4kz3 主拆法 杏/呆/㕲 排在兼容拆法 束 之前")

local ldp_pos = index_of(I.search_components(store, "ld2qr3yu2", 150, flypy, nil), "𩻜")
ok(ldp_pos ~= nil and ldp_pos <= 3, "K ld2qr3yu2 (Ild2qr3yu2) 𩻜排名前3")
local jmjmjm_chars = chars(I.search_components(store, "jm1jm4jm4", 150, flypy, nil))
ok(contains(jmjmjm_chars, "𧢞"), "K jm1jm4jm4 (Ijm1jm4jm4) 检出 U+2789E (𧢞)")

local omk = I.search_hybrid(store, { "木", "口" }, 150, nil)
local omk_shu = index_of(omk, "束")
local omk_xing = index_of(omk, "杏")
ok(omk_shu ~= nil and omk_xing ~= nil and omk_xing < omk_shu and omk_shu <= 20,
   "O 木口 兼容拆法 束 进入前排精确层且位于主拆法 杏 之后")

local kzhc_150 = I.search_components(store, "kz3hc4", 150, flypy, nil)
local pos_kzhc = index_of(kzhc_150, "𡀱")
local pos_hao = index_of(kzhc_150, "號")
ok(pos_kzhc ~= nil and pos_hao ~= nil and pos_kzhc < pos_hao,
   "I flypy kz3hc4 兼容拆法 𡀱 排在超集 號 之前")

local uiui = I.search_components(store, "ui3yi1", 150, flypy, nil)
ok(#uiui > 60 and #uiui <= 150, "高碰撞 2 音节 I ui3yi1 在 150 上限下可输出超过 60 个候选")
end_test()
end

do
begin_test("去声调与 I 模式合并声调")
-- 带调拼音：显式去声调可恢复无调输入。
local toneless = I.build_codec(store, { "xform/[1-5]$//" })
local toneless_mu = toneless:decode_exact("mu")
ok(#toneless_mu >= 3 and toneless_mu[1] == "mu2",
   "去声调规则把 mu 展开到多个带调音节")
local toneless_seg = toneless:segment("mu")
ok(#toneless_seg == 1 and toneless_seg[1] == "mu", "去声调规则切分 mu")
ok(contains(chars(I.get_component_candidates(store, "mu", toneless, 20)), "木"),
   "去声调规则下部件候选 mu 包含 木")
local toneless_mu_search = chars(I.search_components(store, "mu", 150, toneless, nil))
ok(contains(toneless_mu_search, "木") and contains(toneless_mu_search, "母")
   and contains(toneless_mu_search, "模"),
   "去声调 I 模式 mu 合并多个声调")
ok(contains(chars(I.search_components(store, "kouhao", 150, toneless, nil)), "號"),
   "去声调 I 模式 kouhao 包含 號")
ok(contains(chars(I.search_components(store, "mumu", 150, toneless, nil)), "林"),
   "去声调 I 模式 mumu 包含 林")

end_test()
begin_test("Lua 正则 \\d 支持")
-- Lua 轻量正则支持 \d（原子与字符类内）。
local backslash_d = I.build_codec(store, { "xform/(\\d)$//" })
local bd_mu = backslash_d:decode_exact("mu")
local bd_ok = #bd_mu == #toneless_mu
if bd_ok then
  for i = 1, #toneless_mu do
    if bd_mu[i] ~= toneless_mu[i] then bd_ok = false; break end
  end
end
ok(bd_ok, "Lua 正则 \\d 去声调与 [1-5] 结果一致")
local fake_digit = { valid_pinyins = { ["mu4"] = true }, num_chars = 0 }
local class_d = I.build_codec(fake_digit, { "xform/^([a-z]+)[\\d]$/$1/" })
local cd = class_d:decode_exact("mu")
ok(#cd == 1 and cd[1] == "mu4", "Lua 正则字符类内 \\d 支持")
end_test()
end

do
begin_test("flypy 无调 I 模式")
local flypy_toneless_rules = {
  "xform/[1-5]$//",
  "xform/([a-z]+)ou$/$1Z/",
  "xform/([a-z]+)ao$/$1C/",
  "xform/^zh/V/", "xform/^ch/I/", "xform/^sh/U/",
  "xform/ui$/V/",
  "xlit/QWERTYUIOPASDFGHJKLZXCVBNM/qwertyuiopasdfghjklzxcvbnm/",
}
local flypy_toneless = I.build_codec(store, flypy_toneless_rules)
ok(contains(chars(I.search_components(store, "kz", 150, flypy_toneless, nil)), "口"),
   "flypy 无调 I 模式 kz 包含 口")
ok(contains(chars(I.search_components(store, "kzhc", 150, flypy_toneless, nil)), "號"),
   "flypy 无调 I 模式 kzhc 包含 號")
end_test()

begin_test("custom 自定义带调读音规则")
-- 带调自定义读音：追加、删除均按带调键生效。
local custom_path = os.tmpname()
local cf = assert(io.open(custom_path, "w"))
cf:write("木 mu5\n灬 biao1\n木 -mu3\n")
cf:close()
local custom_store = assert(I.Store.load(bin, custom_path))
os.remove(custom_path)
local custom_full = I.get_codec(custom_store, { algebra = {} })
local custom_mu5 = chars(I.search_components(custom_store, "mu5", 60, custom_full, nil))
ok(contains(custom_mu5, "木"), "custom 追加带调读音 mu5 生效")
local custom_biao1 = chars(I.search_components(custom_store, "biao1", 60, custom_full, nil))
ok(contains(custom_biao1, "灬"), "custom 追加带调读音 biao1 生效")
local custom_mu3 = chars(I.search_components(custom_store, "mu3", 60, custom_full, nil))
ok(not contains(custom_mu3, "木"), "custom 删除带调读音 -mu3 生效")
ok(#custom_full:decode_exact("mu4") == 1, "custom 表仍保留带调 codec")
end_test()
end

-- 旧版本数据文件被明确拒绝。
do
begin_test("拒绝旧版 IDS5 v5 数据文件")
local old_path = os.tmpname()
local of = assert(io.open(old_path, "wb"))
of:write("IDS5")
of:write(string.pack("<H", 5))
of:write(string.rep("\0", 26))
of:close()
local old_store, old_err = I.Store.load(old_path, "")
os.remove(old_path)
ok(old_store == nil and tostring(old_err):find("old IDS data", 1, true) ~= nil,
   "拒绝旧版 IDS5 v5 数据文件")
end_test()
end

-- 多音字注释保留全部读音（按常用度空格分隔）。
begin_test("多音字注释保留完整读音")
do
  local ye_id = store:id_of_cp(utf8.codepoint("叶"))
  local ye_py = store:cold(ye_id)
  ok(ye_py == "yè xié", "叶 读音保留全部并按常用度排序 (yè xié)")
  local zhong_id = store:id_of_cp(utf8.codepoint("重"))
  local zhong_py = store:cold(zhong_id)
  ok(zhong_py == "zhòng chóng tóng",
     "重 读音保留全部并按常用度排序 (zhòng chóng tóng)")
end_test()
end

-- 鸟/鳥 与去横/去灬构形（BabelStone {53}/{47}）应能同时在 I/O 模式检出 岛/島。
begin_test("鸟/鳥 岛/島构形")
do
  local i_niaoshan = chars(I.search_components(store, "niao3shan1", 60, full, nil))
  ok(contains(i_niaoshan, "岛") and contains(i_niaoshan, "島"),
     "I niao3shan1 同时包含 岛 与 島")
  local o_niaoshan = chars(I.search_hybrid(store, { "鸟", "山" }, 60, nil))
  ok(contains(o_niaoshan, "岛") and contains(o_niaoshan, "島"),
     "O 鸟山 同时包含 岛 与 島")
  local o_niaoshan_trad = chars(I.search_hybrid(store, { "鳥", "山" }, 60, nil))
  ok(contains(o_niaoshan_trad, "岛") and contains(o_niaoshan_trad, "島"),
     "O 鳥山 同时包含 岛 与 島")
end_test()
end

-- 单向包含与难打偏旁严格过滤：常见字兼容专有部件，专有部件不混入常见整字。
begin_test("单向包含与严格偏旁过滤")
do
  local o_koukou = chars(I.search_hybrid(store, { "口", "口" }, 60, nil))
  local o_kouyu = chars(I.search_hybrid(store, { "口", "玉" }, 60, nil))
  local o_kouda = chars(I.search_hybrid(store, { "口", "大" }, 60, nil))
  local o_weikou = chars(I.search_hybrid(store, { "囗", "口" }, 60, nil))
  ok(contains(o_koukou, "吕"), "O 口口 包含 吕")
  ok(contains(o_kouyu, "国"), "O 口玉 兼容 囗，包含 国")
  ok(contains(o_kouda, "因"), "O 口大 兼容 囗，包含 因")
  ok(contains(o_weikou, "回") and not contains(o_weikou, "吕"),
     "O 囗口 严格要求 囗，包含 回 且不含 吕")
  local o_shui_s = chars(I.search_hybrid(store, { "氵", "日" }, 60, nil))
  ok(contains(o_shui_s, "泊") or not contains(o_shui_s, "沓"),
     "O 氵日 不混入仅含 水 的 沓")
end_test()
end

-- 年号合字、株式会社合字与正字计数 𝍲~𝍶（正的异体字前五）回归测试。
begin_test("合字/正字计数与异体顺序")
do
  local reiwa_id = store:id_of_cp(0x32FF)
  local corp_id = store:id_of_cp(0x337F)
  local tally5_id = store:id_of_cp(0x1D376)
  local zheng_id = store:id_of_cp(utf8.codepoint("正"))
  ok(reiwa_id ~= 0xFFFFFFFF and
     I.build_comment(store, reiwa_id, false, false, false, true, "unicode") == "合字",
     "㋿ 已收录且分区标注为 合字")
  ok(corp_id ~= 0xFFFFFFFF and
     I.build_comment(store, corp_id, false, false, false, true, "unicode") == "合字",
     "㍿ 已收录且分区标注为 合字")
  ok(tally5_id ~= 0xFFFFFFFF and
     I.build_comment(store, tally5_id, false, false, false, true, "unicode") == "正字计数",
     "𝍶 已收录且分区标注为 正字计数")
  local zheng_vars = store:variants(zheng_id)
  local expected_tally = { 0x1D372, 0x1D373, 0x1D374, 0x1D375, 0x1D376 }
  local tally_ok = #zheng_vars >= 5
  if tally_ok then
    for i = 1, 5 do
      if store:cp_of_id(zheng_vars[i]) ~= expected_tally[i] then
        tally_ok = false
        break
      end
    end
  end
  ok(tally_ok, "𝍲~𝍶 按 1~5 顺序位于 正 的异体字前五位")
end_test()
end

print(string.format("全部通过：%d 项", passed))
