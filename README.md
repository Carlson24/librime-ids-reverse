# rime-ids-reverse

librime 插件：**部件检字（IDS 模糊搜字）翻译器**，C++ 原生实现。

另提供一份模块化 **Lua** 实现（入口 `ids_reverse.lua` + `ids_reverse/` 子模块，兼容 Lua 5.4 / 5.5），功能与 C++ 版对等，
直接复用同一份 `ids_data.bin` 和 `ids_reverse` 配置。两者二选一挂载。

> **弃用通知**：I 模式（部首拼音检字）及其配套的 `ids_reverse/algebra` 配置将在未来版本中移除。
> 新配置请直接使用 O 模式；现有 I 模式在移除前仍可继续使用。

- **I 模式（部首拼音检字，已弃用）**：`I` + 纯编码，例如 `Ikou3hao4`，按部首读音检索；
  只接受 ASCII 编码串，不支持汉字部件输入。**该模式将在未来版本中移除。**
- **带调拼音**：输入编码使用带调拼音，声调用末尾 `1–5` 表示（轻声为 `5`），
  例如 `mu4`、`kou3hao4`、`de5`；`ü` 写作 `v`。
- **O 模式**：`O` + 直接汉字部件或拼音/输入码。可以直接输入汉字表达式（如
  `O木口`、`O森木-`）检索；拼音/输入码候选则复用当前方案的普通 translator，
  选中汉字后加入部件状态。支持逆波兰后缀表达式 `-` 减法、`+` 加法、`!` 排除和
  IDS 结构上屏。
- **输入编码**：只有 I 模式使用 `ids_reverse/algebra` 中的 Rime 拼写代数
  （spelling algebra）规则；留空即带调全拼，填入规则即可支持双拼、简拼、模糊音等。
  O 模式只检索汉字部件，不读取该配置；其拼音输入由当前方案自身的 translator
  处理。

> 配置中 `tag` 为 I / O 模式共用的段落标签；I 模式读 `search_prefix` /
> `search_tips`，O 模式读 `hybrid_prefix` / `hybrid_tips`。旧版
> `search_tag` / `hybrid_tag` 已移除。
>
> O 模式的部件代数只支持逆波兰后缀表达式。旧的中缀写法、括号分组、
> `algebra_notation` 配置以及“可减部件”提示均已移除。

C++ 版不需要 Lua；I 模式与 O 模式的直接汉字检索只依赖 `ids_data.bin`，
O 模式的拼音/输入码部件候选则需要挂载到带普通 translator/词典的方案上。Lua 5.5 版见下文「Lua 5.5 版本」。

---

## 数据格式（IDS5 v6）

单文件 `ids_data.bin`（约 15.7MB），面向**查询延迟**设计：`mmap` 惰性映射、
稠密字 id、整数部件匹配、预计算叶子/原子部件、整数倒排键、每键连续 postings。

> IDS5 v6 必须包含 `PY_CHAR` section。旧 IDS5 v5、IDS4 v4 及更早数据文件会在加载时报错，
> 需要重新生成 `ids_data.bin`。

- **稠密 id**：103k+ 汉字映射到 `0..N-1`（`CP2ID`/`ID2CP`）。
- **CHAR**：每字 16 字节定长记录 `{freq, char_token, depth, block,
  leaf_off, atom_off}`，一次 cache line 读取评分所需全部热字段。
- **预计算派生数据**：
  - `LEAVES`：每字顶层部件 token 序列，替代运行时 UTF-8 IDS 拆字；
  - `ATOMS`：每字原子部件 token 序列，替代运行时 `std::map<string,int>` 分解；
  - `TOK_CANON`：token → 归一化 token 直查表；
  - `ATOMIC_SET`：原子部件 token 集合，生成器与运行时共用；
  - `LEAF_STRUCT`：顶层叶子多重集 hash → 字 id 的结构索引，用于“只包含这些
    部件”的精确结构候选，不受字频 head 和普通排序上限影响。
- **倒排**：
  - `KEY_LOOKUP`/`KEY_REC`：按 `token_id + 重数` 直接寻址，不再哈希字符串键；
  - `POST`：每个键的 `head` 与完整集合连续存放；完整集合大键用**位图**、
    其余用 id 升序 `u32`；位图阈值按 `4 * cnt` 与位图大小的平衡点取约 `N / 32`。
  - 单 term 查询直接使用字频序 `head`，不再遍历十万级完整倒排。
- **PY/TOKENS**：带调拼音→token、token 词表（含码点）。
- **PY_CHAR**：带调拼音→全部字符 id（含异读、按字频降序）。保留在数据格式中，
  但 O 模式运行时不再使用；部件候选由普通 translator 提供。
- **COLD_IDX**：每字 4 字节 `cold_off`，指向 `COLD` 中的拼音/IDS 文本。
- **VAR_OFF / VAR**：位图 + 稀疏偏移索引；只为有异体字的字保存偏移和变体记录。

区间（section）采用节表，全部定长、小端、8 字节对齐，并按冷热排序：
`CHAR → CP2ID → KEY_* → TOKENS → PY/PY_CHAR → LEAVES/ATOMS/LEAF_STRUCT →
POST → COLD → VAR → ID2CP`。Section 5（ALTS）和 8（COMPSET）保留为
历史编号，v6 文件不再包含。

---

## 组件注册

模块：`RIME_REGISTER_MODULE(ids_reverse)`（插件名 `librime-ids-reverse`）。

| 组件 | 类型 | 用途 |
|---|---|---|
| `ids_reverse_processor` | processor | I / O 模式首次触发与按键处理 |
| `ids_reverse_segmentor` | segmentor | I 模式整段打标签、O 模式动态分段 |
| `ids_reverse_translator` | translator | I 模式部首拼音检字、O 模式结果检索；部件候选交给普通 translator |
| `ids_reverse_filter` | filter | I 模式前缀抑制、O 模式单字过滤与去重 |

两种模式共用配置命名空间 `ids_reverse` 和统一的 `tag`，只有 `prefix` / `tips`
按 `search_` / `hybrid_` 前缀区分。

---

## Lua 版本

模块化实现位于插件根目录（按职责拆分为入口文件与 `ids_reverse/` 下 7 个子模块，兼容 Lua 5.4 / 5.5）：

```text
plugins/ids-reverse/ids_reverse.lua          # 入口与子模块装配、_internal 导出
plugins/ids-reverse/ids_reverse/
├── text.lua        # UTF-8 编解码、CANON_MAP 归一化、IDS/comment 格式化
├── store.lua       # IDS5 v6 分页二进制读取与 ids_custom.txt 自定义规则
├── regex.lua       # 极简 Boost.Regex 子集与拼写代数快路径编译
├── codec.lua       # 拼写代数编解码器 (Codec) 与音节 DP 切分
├── search.lua      # 部件分解、倒排求交、RPN 代数与排序
├── config.lua      # Schema 配置读取与 O 模式状态管理
└── components.lua  # Rime processor / segmentor / translator / filter
```

### 依赖

- `librime` 需要启用 `librime-lua` 插件（Lua 5.4 或 5.5 运行时）。
- 不需要编译 `librime-ids-reverse.so`。
- 继续使用现有的 `ids_data.bin`，无需生成新数据。

### 部署

Rime 的 Lua `require` 只搜索用户数据目录或共享数据目录下的 `lua/`。
运行时需要将入口脚本连同 `ids_reverse/` 目录一起复制到：

```text
<用户数据目录>/lua/ids_reverse.lua
<用户数据目录>/lua/ids_reverse/
```

或：

```text
<共享数据目录>/lua/ids_reverse.lua
<共享数据目录>/lua/ids_reverse/
```

CMake 不安装 Lua 版本，需要手动将上述文件和目录复制到其中一个 `lua/` 目录。

### 组件引用

入口 `ids_reverse.lua` 返回 `processor` / `segmentor` / `translator` / `filter` 四个子表：

```yaml
engine:
  processors:
    - lua_processor@*ids_reverse*processor@ids_reverse
    - ascii_composer
    - key_binder
    - speller
    - punctuator
    - selector
    - navigator
    - express_editor

  segmentors:
    - lua_segmentor@*ids_reverse*segmentor@ids_reverse
    - abc_segmentor
    - fallback_segmentor

  translators:
    - echo_translator
    - lua_translator@*ids_reverse*translator@ids_reverse

  filters:
    - lua_filter@*ids_reverse*filter@ids_reverse
    - uniquifier
```

`@ids_reverse` 用于让组件读取现有的 `ids_reverse` 配置节点。配置项与 C++ 版完全一致。

参考：

- `examples/ids_reverse.lua.schema.yaml`
- `examples/attach.lua.patch.yaml`

### 与 C++ 版的差异

- Lua 版会在首次检字时把约 15.7MB 的 `ids_data.bin` 读入内存；C++ 版使用
  `mmap` 惰性映射。桌面端正常使用无影响。
- 两种实现的 O 模式都会在进入时临时关闭 `_auto_commit`，退出 O 模式时恢复，
  并由组件自己处理结果上屏和部件状态。
- 两个版本共用 `ids_reverse` 配置与 property 名称，但不要同时挂载两套组件。
- 输入编码：C++ 版直接使用 librime 的 `Projection`；Lua 版内置了一小套
  Boost 正则子集，支持 `xlit` / `xform` / `erase` / `derive` / `fuzz` /
  `abbrev` / `reorder` 及常见语法（`^ $ . [] () | * + ? {n,m}`、`$1`）。
  任一规则非法或不受支持时整组回退为无规则（带调全拼），与 C++ 的
  `Projection::Load` 行为一致。

### 测试

```sh
lua5.5 plugins/ids-reverse/tests/test_ids_reverse.lua
```

测试会覆盖数据加载、全拼/拼写代数、I 模式部首拼音检字、O 模式加减排除、
异体字，以及 O 模式委托 translator 和逐字退格判定。
如果 `ids_data.bin` 不在默认位置，可作为参数传入：

```sh
lua5.5 plugins/ids-reverse/tests/test_ids_reverse.lua path/to/ids_data.bin
```

延迟基准：

```sh
lua5.5 plugins/ids-reverse/tests/bench_ids_reverse.lua
```

参考数据（Lua 5.5.1，桌面开发机）：

| 场景 | 冷查询 | 缓存命中 |
|---|---:|---:|
| I 单音节 `kou3` | ~11 ms | ~0.001 ms |
| I 双音节 `kou3hao4` | ~8 ms | ~0.001 ms |
| I 三音节 `mu4mu4mu4` | ~43 ms | ~0.001 ms |
| I 前缀 `m` | ~17 ms | ~0.001 ms |
| O 单部件 `木木` | ~1.6 ms | ~0.001 ms |
| O 双部件 `木口` | ~2.7 ms | ~0.001 ms |
| O 减法 `森木-` | ~1.3 ms | ~0.001 ms |
| O 排除 `木木口!` | ~1.9 ms | ~0.001 ms |

首次加载数据约 25–50 ms。首次构建拼写代数映射时，Lua 版约 100–200 ms
（取决于规则数量），C++ 版通常低于 5 ms；之后走 codec 与查询缓存。

同机 C++ 版冷查询明显更快（单字/单音节目标 < 0.1 ms，多部件 < 1 ms）。
Lua 版冷查询约为 C++ 的 10–50 倍；I 模式前缀码需要展开所有匹配读音，
是当前 Lua 版最慢的路径。

---

## 配置

```yaml
engine:
  processors:
    - ids_reverse_processor
    - ascii_composer
    - key_binder
    - speller
    - punctuator
    - selector
    - navigator
    - express_editor
  segmentors:
    - ids_reverse_segmentor
    - abc_segmentor
    - fallback_segmentor
  translators:
    - echo_translator
    - ids_reverse_translator
  filters:
    - ids_reverse_filter
    - uniquifier

ids_reverse:
  data_file: build/ids_data.bin
  custom_file: ids_custom.txt
  max_results: 60
  # I 模式输入编码：Rime 拼写代数规则。留空或省略 = 带调全拼（如 mu4、kou3hao4）。
  # O 模式不读取此配置。
  # algebra:
  #   - xform/^zh/v/
  #   - xform/^ch/i/
  #   - xform/^sh/u/
  #   # ...
  show_pinyin: true
  show_ids: true
  show_unicode: true
  show_block: true
  ids_format: unicode            # unicode | bracket | plain
  operator:                      # O 模式后缀运算符，可自定义为单个可见字符
    plus: "+"                    # 加法（合并两个操作数）
    minus: "-"                   # 减法 / 单字递归拆解
    exclude: "!"                 # 排除
    variant: "="                 # 单字异体字查询（仅 depth == 1 时触发，留空禁用）
  variant_trigger: "/"           # O 模式异体字查询触发符（兼容旧版），可自定义
  variant_replace_key: "Shift+V" # 用选中异体字替换 preedit 原字（兼容旧版）
  replace_key: "Tab"             # 高亮候选拉入编码区替换原内容；留空禁用
  replace_digit_modifier: "Control" # 数字直拉修饰键：Control/Ctrl/Alt/Shift；留空禁用
  ids_commit_key: "Control+Shift+I" # 上屏高亮候选的 IDS 结构；留空关闭
  # disabled_blocks: [扩A, 扩展B]

  tag: ids_reverse

  search_prefix: "I"
  search_tips: "〔部首拼音检字〕"

  hybrid_prefix: "O"
  hybrid_tips: "〔汉字部件检字〕"
```

---

## I 模式输入编码与拼写代数

I 模式的输入编码由 `ids_reverse/algebra` 控制，语法与 Rime 的 `speller/algebra` 相同：

```yaml
ids_reverse:
  # 留空 = 带调全拼。
  algebra:
    - xform/^zh/v/
    - xform/^ch/i/
    - xform/^sh/u/
    - xform/iu([1-5])$/q$1/
    - xform/(.)ei([1-5])$/$1w$2/
    # ...
```

规则方向与 Rime 一致：**标准拼音 → 输入码**。插件会把规则应用到
`ids_data.bin` 的带调拼音音节表上，得到「输入码 → 标准带调拼音」映射，再进行
切分和查询。因此：

- 声调用末尾 `1–5` 表示（`5` 为轻声），如 `mu4`、`kou3hao4`、`de5`；`ü` 写作 `v`。
- 不配置 `algebra` 时，输入码就是带调全拼，`Imu4`、`Ikou3hao4` 等可直接使用。
- 配置双拼/全拼规则时须自行处理末尾声调数字；如希望接受无调输入，可显式添加
  `xform/[1-5]$//` 之类的规则。示例方案的 `speller/alphabet` 已包含 `12345`。
- 配置双拼规则后，严格按规则解码；规则没有保留的全拼不再自动接受。
  例如 flypy 规则下输入 `Ikz3hc4` 得到 `kou3` + `hao4`，但 `Ikou3hao4` 不会命中。
- I 模式的切分、完整编码归一和前缀码展开共用同一套 codec。
- 简拼、模糊音等通过 `abbrev` / `fuzz` / `derive` 规则启用。
- `ids_custom.txt` 中新增的拼音必须写成带调形式（如 `木 mu4`）。

> O 模式不读取 `ids_reverse/algebra`，也不把 ASCII 编码当作部件操作数。
> `Omu4`、`Okz3` 等拼音/输入码输入完全交给当前方案的普通 translator；
> 它能接受哪些编码由方案自身的词典与配置（例如 `speller/algebra`）决定。
> O 模式自身只处理汉字部件表达式，例如 `O木口`、`O森木-`。

---

## IDS 展示格式

| `ids_format` | 效果 |
|---|---|
| `unicode` | `⿰鼠吾` |
| `bracket` | `[左右]鼠吾` |
| `plain` | `鼠吾` |

---

## I 模式（部首拼音检字）

> **弃用说明**：I 模式将在未来版本中移除，请新用户直接使用 O 模式，现有用户可提前迁移。

- `I` + 纯编码，例如 `Ikou3hao4`、`Imu4mu4mu4`、`Ishui3gong1`。
- 只接受 ASCII 编码串（字母、声调数字 `1–5` 及 `'` / `.` / `_` / `/` / 空白分隔符）；
  **不支持** `I木口` 这类汉字部件输入，出现非 ASCII 字符时直接返回空结果。
- 查询按**部首读音**匹配：`Ikou3hao4` 会被切分为 `kou3` + `hao4`，检索同时包含
  「读音为 `kou3` 的部件」和「读音为 `hao4` 的部件」的字。
- 单音节完整读音优先显示该读音的部件本身：`Imu4` 会先列出 `木`、`目`
  等 `mu4` 类部件，再列出包含这些部件的合体字；`Imu3` 对应 `母` 等。
- 多音节读音优先显示顶层 IDS 序列完全匹配的字：例如 `Iding1kou3` 按
  `ding1` + `kou3` 展开，`丁 + 口` 的 `可` 排在 `口 + 丁` 的 `叮` 前面。
- 候选同时按顶层 IDS 和原子分解打分，深层重复部件也能精确命中：例如
  `Ihuo3huo3huo3huo3` 首选 `燚`（`炎 + 炎`，原子为四个火），
  `Ihuo3huo3huo3` 首选 `焱`（三个火）。
- 支持重复读音计数：`Imu4mu4mu4` 检索包含三个 `mu4` 类部件的字（首选 `森`）；
  重复读音不触发单音节部件优先层。
- 支持前缀码：`Im` 展开所有读音以 `m` 开头的部件；`Ish` 同理。
- I 模式使用 `ids_reverse/algebra`：全拼下直接写 `Ikou3hao4`；flypy 下写
  `Ikz3hc4`，而 `Ikou3hao4` 会被严格拒绝。
- 单独的 `I` 只显示提示候选，由 filter 清空其他翻译器的候选。
- 使用 `search_prefix`、`search_tips`（共用 `tag`）。
- 检索结果按原始字形命中、精确结构（顺序匹配优先）、结构分（顶层与原子
  两种表示取较高分）、字频排序。

---

## O 模式

- **汉字直接检索**：`O` + 汉字部件表达式，例如 `O木口`、`O森木-`、`O佩亻-木+`。
  O 模式内部只处理汉字部件和 `+` / `-` / `!`，不读取 `ids_reverse/algebra`，
  也不把 ASCII 编码当作操作数。
- **拼音/输入码选字**：例如 `Omu4`、`Omu4kou3`。纯 ASCII 输入完全交给当前方案的
  普通 translator（能接受哪些编码由方案自身决定）；选中候选后，输入编码会被
  替换为所选汉字并保留在组字区，例如 `Oshao4` → 选 `少` → `O少`。
- **部件候选来自当前方案已有的普通 translator/词典**，不再使用
  `ids_data.bin` 的 `PY_CHAR`。单音节 `Omu4` 显示该方案对 `mu4` 的候选；
  多音节 `Omu4kou3` 直接显示 translator 组出的词/句候选。纯汉字表达式则不依赖
  该候选阶段，直接检索 `ids_data.bin`。
- 只保留包含汉字的候选；纯英文、纯符号候选会被过滤。
- O 模式不把大写字母转小写，也不把 ASCII 转成 ids 部件。`OniRX` 这类编码原样交给
  translator，`RX` 可由方案自身的辅助码规则处理，不会被 ids 拆成多部件。
- 直接输入的汉字表达式可带运算符，也可与已选部件连续求值；多字候选在状态中
  作为一层组件加入，例如 `Omu4kou3` → 选 `木口` → `O木口'`；
  结果检索仍按 `木`、`口` 两个部件求交。
- 退格按单个汉字回退：`O木口'` 第一次退格变为 `O木'`，再退格删除整个组件层。
- 拼音连写待选编码中不把 `+`/`-`/`!` 当作内部运算符；直接汉字表达式中则可以
  随时输入后缀运算符。
- 数字和分号的候选选择交给方案自身的 `selector`；插件不再拦截。
  T9 等把数字作为编码的方案中，数字会直接进入 speller。
- 回车：
  - 只有 `O`：上屏 `O`；
  - 有候选：确认当前高亮候选；
  - 无候选且是合法汉字部件表达式：把该表达式作为部件层保留，供继续运算；
  - 无候选且仍是 ASCII 编码：不作为部件保存，继续交给普通 translator 处理。
- **部件代数一律使用逆波兰后缀表达式**：操作数先入栈，默认以 `+` / `=`、`-`、`!`
  作为后缀运算符作用于栈顶。三个运算符可通过 `operator/{plus,minus,exclude}`
  分别自定义为单个可见字符（如 `;`、`~`、`?`）；配置后表达式解析、preedit 显示和
  按键触发都改用新符号，默认符号不再保留（`+` 仍为默认值时保留 `=` 键别名）。
  操作符不能是字母、数字、空白、引号、汉字部件，也不能彼此重复或与 `/`、
  `search_prefix` / `hybrid_prefix` / `variant_trigger` 冲突；非法或冲突配置会告警
  并回退默认值。
  - `+` / `=`：合并栈顶两个操作数；
  - `-`：次顶操作数减去栈顶操作数，沿用深层部件递归扣除；
  - `!`：把栈顶操作数整体转为排除项。
  - 运算符缺少操作数时忽略该按键，不改变当前表达式。
  - 表达式结束时栈内剩余多个操作数按“同时包含”合并；如果最后一个运算符是
    `-` 且栈内仍有多个操作数，则优先显示栈顶刚算出的差值。
  - `-` 立即作为后缀运算符生效，不再显示“可减部件”提示候选。
- `-` 减法：`O佩亻-`、`O春日-`、`O森木-`、`O龍立-月-`。
  纯减法结果保留数据中的原始部件字形，例如 `O达大-` 得到 `辶`；匹配时仍会将
  `辶 / 辵 / ⺌ / ⻍` 视为同一部件。
- 纯减法会同时检索**包含剩余部件的字**：剩余部件本身排在最前，随后按字频与结构
  得分列出包含它的字。例如 `O达大-` 首选 `辶`，后面继续列出 `边 / 达 / 近 /
  连 / 道` 等；`O森木-` 首选 `林`，随后列出 `森 / 淋 / 琳 / 霖` 等。
  多个剩余部件按“同时包含”求交，与多项检索一致。
- `+` / `=` 加法：`O佩亻-木+`、`O泰氺-日+`、`O森木-氵+`。
- `!` 排除：`O木木口!` 排除包含 `口` 的字，例如结果中不再出现 `啉`。
  排除按深层部件判断；排除项本身也会被排除，例如 `O刀口召!` 的结果中不会出现
  `召`。
- 支持任意多步加减交替与深层复合部件递归扣除，例如 `O龍立-月-`、
  `O章日-十-`、`O森木-氵+氵-`。
- 括号分组已移除；O 模式下 `(`、`)` 按键会被忽略。
- 退格：编码阶段逐字符回退；多字组件逐汉字回退，删到单字后再删除整层；
  运算符按层回退，并立即按新状态刷新候选。
- `ids_commit_key`（默认 `Control+Shift+I`，可在 `ids_reverse/ids_commit_key`
  配置）：上屏当前高亮候选的 IDS 结构；留空关闭。
- `7/8/9/0`、方向键、PageUp/PageDown、逗号、句号放行给原有按键绑定。
- **单字异体字查询（`operator/variant`，默认 `=`）**：
  当编码区只有单个汉字（如 `O葵`、`O龙`）时，输入 `=` 直接查询该字的异体字（与 `O葵-` 单字拆解同构）；
  当编码区已有两个及以上操作数时，`=` 仍作为加法 `+`（开启免 Shift 时），两者完全不冲突。
  按 `BackSpace` 弹出 `=` 退回原单字；异体字按权威源共识度 + 关系纯度预排（`龍`、`竜` 等常见异体字优先）。
- **通用候选入编码区替换（`replace_key` / `replace_digit_modifier`）**：
  在 `O` 模式任意候选列表（结果、异体字、拆解、部件）中，按 `Tab`（`replace_key`，可自定义或留空禁用）
  将当前高亮候选拉入编码区替换原内容；按 `Ctrl+1~9`（`replace_digit_modifier`，支持 `Control`/`Ctrl`/`Alt`/`Shift` 或留空禁用）
  按当前页索引一步将对应候选拉入编码区，状态统一收敛为 `O<候选>'`，之后可继续按 `=` 查异体、`-` 拆解或做加减排除运算。
  严格限定在 `O` 模式且有候选菜单时拦截，不影响宿主方案的局部提交、`super_sequence` 或浏览器切标签。
- **单字递归拆解（`O<单字>-`）**：编码区为单个汉字时按 `-` 通过 BFS 递归收集组成部件（要求含 IDC 过滤笔画说明）。
- `/`（触发符，可通过 `variant_trigger` 自定义）：**异体字查询**。以菜单当前选中
  候选为基准，从 `ids_variants.txt` 编译进 `ids_data.bin` 的变体表中查询其异体字。
  例如 `Ocao3` 选 `艹`、`kui1` 选 `亏` 得到 `芌`，按 `/` 显示其异体字 `芋`；
  `Ocao3` 选 `艹`、`yu2` 选 `于` 得到 `芋`，按 `/` 显示 `芌 芋`。单字部件候选
  也支持直接查询，例如 `Okui2` 选 `葵` 后按 `/` 显示 `葵` 的异体字
  `𦮙 𦷡 𫶙`，不需要先把 `葵` 加入状态。若已用空格把单字部件加入状态，而当前
  高亮结果没有异体字，则回退查询该部件本身。无变体时显示 `〔无异体字〕` 提示候选
  （选中即上屏基准字）。
- 异体字替换：在异体字菜单中选中候选后按 `variant_replace_key`（默认 `Shift+V`），
  会用该异体字替换 preedit 中的原字，而不是直接上屏。例如 `Okui2` 选 `葵` 后按
  `/` 选 `𦷡` 再按 `Shift+V`，preedit 变为 `O𦷡`；`Ocao3` 选 `艹`、`gui3` 选 `癸`
  得到 `葵` 后按 `/`，再选 `𦷡` 并替换，preedit 变为 `O艹癸𦷡`。替换后异体字会
  作为当前结果/部件存在：按空格直接上屏；继续输入运算符时，会以该异体字为
  部件继续运算，例如 `O葵/` 替换后输入 `亻-`。
- 使用 `hybrid_prefix`、`hybrid_tips`（共用 `tag`）。
- **原始字形优先**：候选 `LEAVES` 中保留的原始字形与查询部件精确匹配时优先显示，
  例如 `O纟目少` 首选 `缈`，`O龙` 优先含 `龙` 的字而不是 `龍`。原始字形命中相同
  时再按结构分、字频兜底。
- **纯结构优先**：只包含查询部件的字由 `LEAF_STRUCT` 结构索引直接置顶，不受字频
  head 影响。例如 `O了` 的 `𠄏`（`⿿了`，旋转操作符不参与部件匹配）、`O匕匕`
  的 `𫧇`。

### 逆波兰后缀表达式

后缀表达式示例：

- `O木木+` → `林`
- `O森木-` → `林`
- `O森木-氵+` → `淋`
- `O章日-十-` → `立`
- `O达大-` → `辶`
- `O木木口!` → 结果包含 `木木`，但排除含 `口` 的字（不出现 `啉`）
- `O渺水少+-` → `目`
- `O森木-口!` → 纯减法结果排除含 `口` 的字
- `O渺沙少-` → 显示中间结果 `氵` 等；再输入一个 `-` 得到 `眇`

`!` 是后缀运算符，标准写法是 `O木木口!`，不是 `O木木!口`。不含运算符的多个
操作数（如 `O木木`）仍按“同时包含”检索。

O 模式的拼音/输入码部件候选依赖当前 schema 已有的普通 translator/词典，因此
这条路径需要把 ids_reverse 挂载到带 `script_translator`（或其他可用翻译器）的方案上。
候选的读音、词频、用户词、组词和注释都由该 translator 决定；ids 只负责放行含汉字的
候选、把选中文本作为组件加入状态，并继续用 `ids_data.bin` 做结果检索。
直接输入汉字部件表达式（如 `O木口`）时不需要经过该候选阶段，也不依赖拼写代数。

---

## 挂接到现有方案

参考 `examples/attach.patch.yaml`。核心是追加：

```yaml
patch:
  engine/processors/@before 0: ids_reverse_processor
  engine/segmentors/@before 0: ids_reverse_segmentor
  engine/translators/+:
    - ids_reverse_translator
  engine/filters/@before 0: ids_reverse_filter

  ids_reverse:
    data_file: build/ids_data.bin
    custom_file: ids_custom.txt
    max_results: 60
    # I 模式输入编码；留空 = 带调全拼。O 模式不读取此配置。
    # algebra:
    #   - xform/^zh/v/
    #   - xform/^ch/i/
    #   - xform/^sh/u/
    show_pinyin: true
    show_ids: true
    show_unicode: true
    show_block: true
    ids_format: unicode
    operator:
      plus: "+"
      minus: "-"
      exclude: "!"
      variant: "="
    variant_trigger: "/"
    variant_replace_key: "Shift+V"
    replace_key: "Tab"
    replace_digit_modifier: "Control"
    ids_commit_key: "Control+Shift+I"
    tag: ids_reverse
    search_prefix: "I"
    search_tips: "〔部首拼音检字〕"
    hybrid_prefix: "O"
    hybrid_tips: "〔汉字部件检字〕"
```

I 模式和 O 模式都不再依赖 `recognizer/patterns/ids_reverse` 和 `matcher`。
现有方案中的 `matcher`/`recognizer` 可以保留，用于其他规则。

或者直接使用 `examples/ids_reverse.schema.yaml` 作为独立检字方案。

---

## 数据生成

### C++ 插件：部署时自动生成

librime 提供部署任务 hook 时（本仓库的 `lyraime-librime` 分支），维护部署会
自动调用 `ids_reverse_data_update`：

> 只有 `default.yaml`（含 `default.custom.yaml` 合并结果）的 `schema_list`
> 中至少一个方案在 `engine/processors`、`engine/segmentors`、
> `engine/translators` 或 `engine/filters` 里明确列出 C++ 版
> `ids_reverse_*` 组件时，才会生成 `ids_data.bin`。未挂载或只使用 Lua
> 组件时跳过生成。

1. 从用户目录读取手动提供的原始 IDS 数据；
2. 使用插件自带的 `pinyin_readings.txt` / `nfkd_compat.txt`；
3. 生成 `<用户数据目录>/build/ids_data.bin`；
4. 写入 stamp；源文件未变化时，后续部署直接跳过。

原始数据由用户手动放置到以下任一目录：

```text
<用户数据目录>/ids_reverse/
<共享数据目录>/ids_reverse/
$RIME_IDS_REVERSE_DATA_DIR/
```

原始 IDS 数据至少需要：

```text
IDS_raw.TXT
ids_zitools.txt
ids_lv1.txt
```

可选：

```text
EquivalentUnifiedIdeograph.txt
ids_variants.txt
wanxiang_charset.dict.yaml
excel_sheet2_pinyin.json
```

`data/` 下的全部 IDS 源数据文件（包括 `pinyin_readings.txt`、`nfkd_compat.txt`
以及上述可选文件）默认随插件安装到 `<共享数据目录>/ids_reverse/`；如果发行版
没有安装，也可以从本仓库 `data/` 复制到上述原始数据目录。

可以用环境变量覆盖路径：

```sh
RIME_IDS_REVERSE_DATA_DIR=/path/to/ids-reverse-data
RIME_IDS_REVERSE_DATA_FILE=/path/to/ids_data.bin
```

> 官方 `master` 等没有部署 hook 的 librime 不会注册该任务，插件会正常加载但
> 跳过自动生成；此时继续使用手动生成的 `ids_data.bin`。

### Lua / 手动 / CI：Python 生成

Lua 版仍然使用 Python 生成器，或直接复用 C++ 部署任务产出的同一份
`ids_data.bin`。

```sh
cd plugins/ids-reverse
python3 tools/generate_data_v6.py
```

生成器会读取 `data/` 下的：

- `IDS_raw.TXT`
- `ids_zitools.txt`
- `ids_lv1.txt`
- `EquivalentUnifiedIdeograph.txt`
- `excel_sheet2_pinyin.json`（部件读音补充表，已合并进 C++ 生成的表）
- `ids_variants.txt`（异体字表，`原始汉字\t异体字（空格分隔）`）
- `pinyin_readings.txt`（汉字读音表，四列格式：`汉字\t带调显示\t数字声调\t无调`）
- `wanxiang_charset.dict.yaml`（可选的本地字符集来源，不存在则跳过）

产出 `data/ids_data.bin`（IDS5 v6，约 21.7MB）。该文件被 `.gitignore` 忽略，需要本地生成或从发布包获取。

> IDS5 v6 与 IDS5 v5、IDS4 v4 及更早数据文件不兼容。升级插件后必须重新生成 `ids_data.bin`；
> 读取到旧版本号时会直接加载失败。

C++ 生成器与 Python 生成器应逐字节一致，可用以下脚本对拍：

```sh
plugins/ids-reverse/tests/compare_data_builder.sh build/plugins/ids-reverse/ids_reverse_data_gen
```

数据检查：

```sh
python3 tools/dump_ids_v6.py data/ids_data.bin
```

### GitHub Actions 自动生成并发布

仓库提供一个手动触发的 workflow：

```text
.github/workflows/build-ids-data.yml
```

在 GitHub 的 **Actions → Build and publish IDS data → Run workflow** 中运行。默认会：

- 使用 Python 3.14 和仓库内的 `pinyin_readings.txt` 生成 `ids_data.bin`；
- 校验 IDS5 v6 结构并运行 Lua 功能测试；
- 打包 `ids_reverse_data_sources.zip`（解压后得到 `ids_reverse/`，放入用户数据目录即可）；
- 上传 `ids_data.bin` / `ids_reverse_data_sources.zip` 及对应 `.sha256` 作为 workflow artifact；
- 创建或更新 `ids-data-latest` Release 并覆盖其中的资产。

也可以在 `release_tag` 中输入日期版本（例如 `ids-data-2026.11.27`）以保留历史数据。
固定下载地址格式：

```text
https://github.com/Carlson24/librime-ids-reverse/releases/download/ids-data-latest/ids_data.bin
https://github.com/Carlson24/librime-ids-reverse/releases/download/ids-data-latest/ids_reverse_data_sources.zip
```

---

## 构建

```sh
# 在 librime 源码根目录（已启用外部插件模式：ENABLE_EXTERNAL_PLUGINS=ON）
cmake -S . -B build
cmake --build build --target rime-ids-reverse
# 产出：build/lib/rime-plugins/librime-ids-reverse.so
```

需要命令行生成器（对拍/手动生成）时：

```sh
cmake -S . -B build -DIDS_REVERSE_BUILD_DATA_TOOL=ON
cmake --build build --target ids_reverse_data_gen
build/plugins/ids-reverse/ids_reverse_data_gen --source plugins/ids-reverse/data --output ids_data.bin
```

---

## 部署

将新建的 `librime.so` 与 `librime-ids-reverse.so` 一起安装到运行方：

- 插件 `.so` 放到 `librime.so` 同级的 `rime-plugins/` 目录；
- 确保前端（fcitx5-rime / ibus-rime / Weasel / LyraIME）加载的是这次新构建的 librime；
- 把原始 IDS 数据放到 `<用户数据目录>/ids_reverse/`（见“数据生成”）；
- 维护部署时插件会生成 `<用户数据目录>/build/ids_data.bin`，无需手动放置；
- 如果运行方没有部署 hook，则继续手动放置 `ids_data.bin` 到 `build/` 下，或使用绝对路径；
- 也可以在部署后直接使用 `ids_data.bin` 的绝对路径。

> 首次生成完整数据约需数十秒。Windows 上如果 `ids_data.bin` 正被引擎 mmap，
> 替换可能失败；建议在前端启动时的维护部署阶段完成生成。

---

## 验证

I 模式示例默认 `ids_reverse/algebra` 留空（带调全拼）；若为 I 模式配置了双拼等
规则，请按规则对应的编码验证，例如 flypy 下 I 模式 `Ikz3hc4` 对应 `Ikou3hao4`。
O 模式不读取该配置，直接汉字表达式始终可用；O 下的拼音候选由当前方案 translator
决定。

I 模式（部首拼音检字）：

- `Imu4` → 优先列出 `木`、`目` 等读音为 `mu4` 的部件；`Imu3` → `母`
- `Iding1kou3` → 顶层 IDS 为 `丁 + 口` 的 `可` 优先，随后才是 `口 + 丁` 的 `叮`
- `Ikou3hao4` → 包含读音 `kou3` 与 `hao4` 的部件，结果含 `號`
- `Imu4mu4mu4` → 包含三个 `mu4` 类部件，首选 `森`
- `Ihuo3huo3huo3huo3` → 四个火，首选 `燚`；`Ihuo3huo3huo3` → 三个火，首选 `焱`
- `Ishui3gong1` → 包含 `shui3` 与 `gong1` 类部件，如 `江`
- `Ibi3bi3` → 包含两个 `bi3` 类部件，结果含 `比`
- `Im` → 前缀码，展开所有读音以 `m` 开头的部件
- `Ish` → 前缀码，展开所有读音以 `sh` 开头的部件
- `I木口` → 无结果（I 模式不支持汉字部件输入）
- flypy：`Ikz3hc4`（等价于全拼 `Ikou3hao4`）；`Ikou3hao4` 在 flypy 下无结果

O 模式：

- `O木口` → 直接汉字检索，列出包含 `木`、`口` 的字
- `O木木` → `林`
- `O匕匕` → 结果包含 `𫧇`
- `O了` → `𠄏` 优先展示（`⿿` 为旋转操作符，不作为部件）
- `O沐木` → 淋
- `Omu4kou3` → translator 组出的 `木口` 候选（需词典支持），选中后结果含 `呆`
  （如 `杏`、`呆`）；退格先回到 `木`
- `Omu4mu4` → translator 组出的 `木木` 候选，选中后得到 `林`
- `Oshao4` → 选 `少`；`shui3` → 选 `水`；`+` → 首选 `沙`
- `Omiao3` → 选 `渺`；`shui3` → 选 `水`；`-` → 按减法处理
- `Osha4` → 精确音节 `sha4` 的候选（含 `啥`）；`Osha1` 含 砂 / 鲨 / 纱 / 挲 等（不截断）
- `Osen1` → 选 `森`；`mu4mu4` → 选 `木木`；`-` → 首选 `木`
- `Omu4` → 选 `木`；`kouri4` → 选 `口日`；`!` → 排除含 `口` / `日` 的字
- `O佩亻-` → `𫥞`，随后列出包含 `𫥞` 的字
- `O春日-` → `𡗗`，随后列出 `春 / 蠢 / 惷` 等
- `O森木-` → `林`，随后列出 `森 / 淋 / 琳 / 霖` 等
- `O龍立-月-` → `𳑳`，随后列出包含 `𳑳` 的字
- `O章日-十-` → `立`，随后列出 `亲 / 位 / 咅 / 垃` 等
- `O达大-` → `辶`，随后列出 `边 / 达 / 近 / 连 / 道` 等
- `O佩亻-木+` → `𣑲`
- `O泰氺-日+` → `春`
- `O森木-氵+` → `淋`
- `O森木-氵+氵-` → 多步交替运算
- `O渺水少+-` → `目`
- `O森木木+-` → `木`
- `O木木口日+!` → 排除含 `口` / `日` 的字
- `O木木口!` → 结果包含 `木木`，但排除含 `口` 的字（不出现 `啉`）
- `O木木木!` → 正向结果都含 `木`，排除后为空
- `O刀口召!` → 结果不出现 `召` 本身，也不出现包含 `召` 的字
- `O艹亏` → `芌`，按 `/` → 显示异体字 `芋`
- `O艹于` → `芋`，按 `/` → 显示异体字 `芌 芋`
- `O葵` → 单字部件候选，直接按 `/` → 显示异体字 `𦮙 𦷡 𫶙`
- `O葵/` → 选 `𦷡` → `Shift+V` → preedit `O𦷡`
- `O艹癸` → 选 `艹癸` → 结果 `葵` → `/` → 选 `𦷡` → `Shift+V` → preedit `O艹癸𦷡`
- `Omu4` + 回车 → 确认 translator 当前高亮候选
- `O木木` + 无候选时回车 → 保留为待组部件表达式，可继续输入运算符
- `ids_commit_key`（默认 `Ctrl+Shift+I`）→ 上屏当前候选 IDS

I 模式拼写代数（仅 I 模式读取 `ids_reverse/algebra`）：

```yaml
ids_reverse:
  algebra:
    - xform/^zh/v/
    - xform/^ch/i/
    - xform/^sh/u/
    - xform/(.)ou([1-5])$/$1z$2/
    - xform/(.)iao([1-5])$/$1n$2/
```

- 配置 flypy 规则后 `Ikz3hc4` → `kou3hao4` 的检索结果；`Ikou3hao4` 在严格规则下无结果
- `Imn4` → `miao4` 的部首拼音检索结果
- 未配置 `algebra` 时 `Ikz3hc4` 不按双拼解码，`Ikou3hao4` 正常按带调全拼切分
- 如需无调输入，可在 algebra 中显式添加 `xform/[1-5]$//`
- O 模式不受该配置影响：`O木口`、`O森木-` 恒可按汉字表达式检索；`Omu4` 等拼音候选由方案自身 translator 处理

逆波兰后缀表达式：

- `O木木+` → `林`
- `O森木-` → `林`
- `O森木-氵+` → `淋`
- `O章日-十-` → `立`
- `O达大-` → `辶`
- `O木木口!` → 排除含 `口` 的字（不出现 `啉`）
- `O渺水少+-` → `目`
- `O渺沙少-` → 中间结果 `氵`；再输入 `-` 得到 `眇`
- `O森木木+-` → `木`
- 运算符和汉字部件按状态层逐层退格；删除运算符后立即按新表达式刷新候选

性能目标：单字查询 <0.1ms、多项查询 <1ms。

IDS5 v6 开发机基准（1,278 条单部件/双部件/加减查询混合，含冷热数据）：
历史实现约 0.50–0.57 ms/条，当前实现约 0.058 ms/条（约 9×）。

---

## 备注

- O 模式已完全由 C++ 实现，不再需要 `ids_dict.bin` / `ids_offset.bin` /
  `ids_info.bin` / `ids_info_idx.bin`，也不再需要 Lua 组件。
- `ids_search.lua` 与 `ids_page_processor.lua` 为历史文件，不再与当前 IDS5 v6 磁盘格式对应
  （`ids_page_processor.lua` 仍可用于翻页键处理）。
- `examples/ids_custom.txt` 是可选的自定义读音/禁用分区示例，默认不启用任何规则。

---

## 数据来源

- IDS 拆分与读音数据来自：[yi-bai/ids](https://github.com/yi-bai/ids)
- 异体字数据来自：[mkpoli/han-variants](https://github.com/mkpoli/han-variants)（MIT）
