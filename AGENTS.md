# AGENTS.md — rime-ids-reverse

Librime plugin providing **IDS component search** (部件检字). It answers
queries such as `Ikou3hao4`, `O木木`, and `O森木-氵+` from a single
memory-mapped `ids_data.bin` file.

I mode (部首拼音检字) accepts only ASCII tone-numbered code strings (`Ikou3hao4`).
O mode searches Hanzi component expressions directly (`O木木`, `O森木-氵+`) and
delegates pure-ASCII pinyin/input codes to the schema's normal translator.

There are two interchangeable implementations of the same behavior:

- **C++** in `src/` — the native plugin `librime-ids-reverse`.
- **Lua (5.4 / 5.5)** in `ids_reverse.lua` + `ids_reverse/` — modular `lua_*` components, no compilation.

Keep them behaviorally equivalent. The README and all user-facing text are in
Chinese; preserve that.

## Repository layout

| Path | Responsibility |
|---|---|
| `src/ids_reverse_module.cc` | `RIME_REGISTER_MODULE(ids_reverse)`; registers the four components, the deploy task, and (when available) the deploy hook provider. |
| `src/ids_reverse_deploy_hook.h` | SFINAE detection of `RimeApi::add_deploy_task_provider` / `schedule_task`; keeps the plugin compilable on librime without deploy hooks. |
| `src/ids_reverse_deploy_task.{h,cc}` | Maintenance deploy task: resolve sources, stamp/hash, atomic write, build `ids_data.bin`. |
| `src/ids_reverse_data_builder.{h,cc}` | C++ port of `tools/generate_data_v6.py`; builds IDS5 v6 from raw sources. Must stay byte-identical to Python. |
| `src/ids_reverse_data_tables.h` | Generated C++ tables (equivalence groups, radical pinyin, strokes, preferred order, NFKD tone map). Regenerate with `tools/gen_cpp_tables.py`. |
| `src/ids_reverse_config.{h,cc}` | Shared config loading/defaults, `ids_reverse` namespace, hybrid state property, lazy `IdsStore` loading. |
| `src/ids_store.{h,cc}` | IDS5 v6 data layer: mmap, dense ids, section parsing, tokens, postings, canon/block tables. |
| `src/ids_text.{h,cc}` | UTF-8/IDS helpers, `FormatIds`, block names, candidate comments. |
| `src/ids_reverse_composer.{h,cc}` | `IdsReverseProcessor`, `IdsReverseSegmentor`, `IdsReverseFilter`; all key handling. |
| `src/ids_reverse_input.{h,cc}` | I-mode `InputCodec`: apply `ids_reverse/algebra` to the tone-numbered pinyin syllabary, segment input codes, exact/prefix lookup. |
| `src/ids_reverse_translator.{h,cc}` | Translator, I-mode code search, O-mode direct Hanzi expression search and variant handling. |
| `src/ids_reverse_search.{h,cc}` | I-mode `SearchComponents`, O-mode `SearchHybrid` (Hanzi-only RPN add/subtract/exclude) and `SplitComponentExpression`. |
| `ids_reverse.lua` | Thin Lua entrypoint & submodule loader; exports `processor`/`segmentor`/`translator`/`filter` and `_internal` for tests. |
| `ids_reverse/text.lua` | UTF-8 codec, `CANON_MAP` normalization, block/IDS labels, `build_comment`, `ids_of_text`. |
| `ids_reverse/store.lua` | IDS5 v6 paged reader, section caches, postings/variants lookup, `ids_custom.txt` rules. |
| `ids_reverse/regex.lua` | Minimal Boost.Regex subset & spelling-algebra rule compiler with fast paths. |
| `ids_reverse/codec.lua` | `Codec` projection, prefix lookup, and DP syllable segmentation cache. |
| `ids_reverse/search.lua` | Component decomposition, postings intersection, RPN algebra, I/O-mode ranking. |
| `ids_reverse/config.lua` | Schema config parsing, mode flags, and O-mode context state helpers. |
| `ids_reverse/components.lua` | Rime `processor`, `segmentor`, `translator`, and `filter` implementations. |
| `data/` | Python/Lua generator, raw input tables, generated derived tables, ignored outputs. |
| `data/pinyin_readings.txt` | Shared tone display / tone-numbered / normal readings used by both the Python generator and the C++ builder. |
| `data/nfkd_compat.txt` | 1:1 NFKD compatibility mappings used by the C++ builder. |
| `tools/generate_data_v6.py` | Python IDS5 v6 generator; reads and writes `data/`. |
| `tools/validate_pinyin_readings.py` / `tools/export_nfkd.py` / `tools/gen_cpp_tables.py` | Validate/regenerate the committed tables; not used at deploy time. |
| `tools/dump_ids_v6.py` | Inspect and dump `ids_data.bin`. |
| `tools/ids_data_gen.cc` | Optional CLI for parity tests and manual generation (`IDS_REVERSE_BUILD_DATA_TOOL=ON`). |
| `.github/workflows/build-ids-data.yml` | Manual data generation, verification, source zip packaging, artifact upload, and Release publishing. |
| `examples/` | Standalone schema and patch templates, plus an `ids_custom.txt` example. |
| `tests/` | Pure-Lua functional tests, latency benchmark, and builder parity script. |
| `README.md` | User documentation (Chinese). |

This directory is its **own git repository**, nested inside librime and ignored
by the parent via `plugins/*/`. Commit plugin changes here, not in the librime
root.

## Build (C++)

Configure from the librime source root. To get a standalone plugin `.so`:

```sh
cmake -S . -B build -DENABLE_EXTERNAL_PLUGINS=ON -DBUILD_MERGED_PLUGINS=OFF
cmake --build build --target rime-ids-reverse -j
# build/lib/rime-plugins/librime-ids-reverse.so
```

- `BUILD_MERGED_PLUGINS` defaults to `ON`; in that mode plugin objects are
  compiled into librime and the target `rime-ids-reverse` **does not exist**.
- With merged plugins plus `BUILD_SEPARATE_LIBS=ON`, the output is
  `build/lib/librime-plugins.so` instead.
- New `.cc` files are collected with `aux_source_directory`; re-run CMake after
  adding or removing source files.
- `RIME_PLUGINS_DIR` (default `rime-plugins`) controls the plugin output
  directory; librime loads separate plugins from there at runtime.
- `IDS_REVERSE_BUILD_DATA_TOOL=ON` builds `ids_reverse_data_gen`, used by
  `tests/compare_data_builder.sh`.

### Deploy task

- Source files are read from the user data directory (`<user_data>/ids_reverse/`),
  the shared data directory (`<shared_data>/ids_reverse/`), or
  `RIME_IDS_REVERSE_DATA_DIR`.
- All nine IDS source files from `data/` are installed by CMake under
  `<shared_data>/ids_reverse/`.
- The output defaults to `<user_data>/build/ids_data.bin`; override with
  `RIME_IDS_REVERSE_DATA_FILE`.
- Data generation is scheduled only when a schema in `schema_list` explicitly
  lists a C++ `ids_reverse_*` component in an engine section. Lua-only schemas
  do not trigger it.
- If the running librime has no deploy hook (upstream `master`), provider
  registration is skipped at compile time and/or runtime; the plugin still
  loads and uses a manually supplied `ids_data.bin`.
- The builder is intentionally byte-for-byte compatible with
  `tools/generate_data_v6.py`; run `tests/compare_data_builder.sh` after
  changing either side.

## Lua deployment

No build step. Rime's `require` searches `lua/` under the user and shared data
directories, so install or copy the file to one of:

```text
<user-data-dir>/lua/ids_reverse.lua
<user-data-dir>/lua/ids_reverse/
```

or:

```text
<shared-data-dir>/lua/ids_reverse.lua
<shared-data-dir>/lua/ids_reverse/
```

`CMakeLists.txt` does not install the Lua version; copy both paths manually
when using Lua. Use the component forms shown in
`examples/ids_reverse.lua.schema.yaml`; `@ids_reverse` makes the Lua components
read the same `ids_reverse` config node as the C++ components.

Never mount the C++ and Lua component sets in the same schema.

## Tests and verification

```sh
# From the librime source root.
lua5.5 plugins/ids-reverse/tests/test_ids_reverse.lua
lua5.5 plugins/ids-reverse/tests/test_ids_reverse.lua path/to/ids_data.bin
lua5.5 plugins/ids-reverse/tests/bench_ids_reverse.lua
```

- Tests are pure Lua and do not need a running Rime engine, but they do need
  `data/ids_data.bin`. If omitted, the path defaults relative to the script.
- They use `M._internal`; keep that table usable when refactoring.
- The full builder parity test is `tests/compare_data_builder.sh`; it runs the
  Python and C++ generators and compares the output byte for byte.
- For runtime behavior, load the plugin in a real frontend and run the checks
  listed in the README (I mode, O mode, subtraction/addition/exclusion,
  variants, hotkeys).

Inspect the binary data with:

```sh
cd plugins/ids-reverse
python3 tools/dump_ids_v6.py data/ids_data.bin
```

## Data generation (IDS5 v6)

```sh
cd plugins/ids-reverse
python3 tools/generate_data_v6.py
```

It reads its inputs from `data/` and writes `data/ids_index.txt`,
`data/ids_meta.txt`, and `data/ids_data.bin` (~21.7 MB). Set
`IDS_REVERSE_DATA_DIR` to use another directory. Inputs are `IDS_raw.TXT`,
`ids_zitools.txt`, `ids_lv1.txt`, `EquivalentUnifiedIdeograph.txt`,
`excel_sheet2_pinyin.json`, `ids_variants.txt`, and optionally
`wanxiang_charset.dict.yaml`. These outputs are git-ignored.

- The only supported format is **IDS5 v6** (`IDS5` magic, version 6).
  `PY_CHAR` (section 20) is required; IDS5 v5, IDS4 v4 and older files must be regenerated.
- All pinyin index keys are tone-numbered: lowercase ASCII pinyin with a trailing
  tone digit `1–5` (neutral tone = `5`, `ü` written as `v`), e.g. `mu4`, `lv4`,
  `de5`. `PY`, `PY_CHAR` and `PY_POST` share the same key format.
- `PY_CHAR` maps every tone-numbered pinyin (including heteronyms from `pinyin_readings.txt`) to
  all character ids, sorted by frequency. Exact single-syllable candidates are not
  capped; prefix matches keep the caller's limit.
- The generator emits text intermediates and the binary; do not hand-edit any
  of them.
- IDS description operators U+2FF0–U+2FFF (including `⿼⿽⾾⿿`) are stripped from
  LEAVES; the generator also strips its `idc` placeholder/variation markers.
  Keep at least the U+2FF0–U+2FFF range synchronized between the generator,
  `IsIdc` / `is_idc`, and the bracket-format label tables. In particular U+2FFF
  (`⿿`, rotation) is a unary operator, not a component.
- `ids_custom.txt` is optional runtime customization, not generator input. It
  supports `#` comments, `-block`/`-区` to disable blocks, `-pinyin` to delete
  a reading, `部件 拼音...` to add mappings, and `=` to replace mappings. Pinyin
  entries must use tone-numbered form (`^[a-z]+[1-5]$`, e.g. `木 mu4`).

## Architecture

### Components and configuration

All four components share one namespace (`ids_reverse` by default, overridable
by the ticket namespace), one shared segment tag (`tag`, default `ids_reverse`),
and shared settings at the top level; only `prefix` and `tips` are split into
`search_*` and `hybrid_*`.

- I mode (部首拼音检字) = **search**: `search_prefix` (default `I`),
  `search_tips` (`〔部首拼音检字〕`). Accepts only ASCII code strings; `I木口`
  is unsupported.
- O mode (部件/汉字检字) = **hybrid**: `hybrid_prefix` (default `O`),
  `hybrid_tips`. Direct Hanzi expressions and postfix component algebra
  (`+`/`-`/`!`) are evaluated without any spelling codec. Pure-ASCII pending
  input is delegated to the normal translator.

If both prefixes are equal, search mode wins. Legacy `search_tag` /
`hybrid_tag` / top-level `prefix` / `tips` are not read.

- Input encoding (I mode only): `algebra` is a list of Rime spelling-algebra
  rules. Empty means identity/tone-numbered full pinyin (e.g. `mu4`,
  `kou3hao4`). Rules are applied to the tone-numbered syllable set to produce
  `code -> pinyin`, exactly like `DictCompiler::BuildPrism`. O mode never reads
  `ids_reverse/algebra`; its pinyin candidates depend on the schema translator
  and the schema's own configuration.

Config defaults and normalization live in `ReverseConfig` and
`LoadReverseConfig`; mirror them in the Lua `load_config` defaults.

Load the store lazily through `EnsureIdsStoreLoaded` / `EnsureLoaded`; never
load ~22 MB of data in a component constructor.

### Input encoding (`InputCodec`, I mode only)

`IdsStore::valid_pinyins()` (PY keys) is the syllabary. I mode builds a `rime::Script`
from it, then `rime::Projection` applies `ids_reverse/algebra`. The resulting
`Script` is inverted into `code -> [{pinyin, SpellingType, credibility}]`.
O mode never constructs or passes an `InputCodec` into `SearchHybrid`.

- `Segment` first checks that the whole input is a prefix of some code
  sequence (strict algebra); otherwise it returns empty. It then performs a DP
  over the code map: normal spellings beat fuzzy/abbrev, longer matches win
  ties, and a trailing partial code stays a raw fragment for prefix candidate
  lookup.
- `DecodeExact` returns all pinyin for a complete code; `DecodePrefix` returns
  pinyin for codes with a given prefix (incremental input).
- An ambiguous code (multiple distinct pinyin, e.g. an abbreviation) stays a
  raw token so downstream prefix matching can expand it.
- The Lua implementation mirrors this with a bundled Boost.Regex subset
  (`xlit`, `xform`, `erase`, `derive`, `fuzz`, `abbrev`, `reorder`).

### I mode (部首拼音检字)

1. `IdsReverseProcessor` accepts the leading `search_prefix` when idle and not
   in `ascii_mode`, pushing it into the context (without entering O mode).
2. `IdsReverseSegmentor` tags the whole input with the shared `tag` and
   `search_tips`.
3. `IdsReverseTranslator::QuerySearch` strips the prefix. Empty query yields a
   tips-only candidate; otherwise `SearchComponents` parses the remaining
   ASCII code with `InputCodec` and calls
   `SearchByLeaves(..., allow_prefix=true, pinyin_terms=true)`.
4. `IdsReverseFilter` suppresses other translators when the input is exactly the
   bare prefix.

`SearchComponents` rejects non-ASCII input, so raw component characters are not
supported in I mode. Leaves are standard pinyin syllables produced by
`InputCodec::Segment`; `KeysForTerm(..., allow_prefix=true)` expands an
incomplete ASCII code via `DecodePrefix` into all matching component tokens.

With `pinyin_terms=true`, a single complete syllable also gets its `PY` component
tokens (`木/目` for `mu4`, `母` for `mu3` etc.) moved ahead of the broad postings. Multi-syllable
queries expand each syllable through `PY`, build the cartesian product, and look
it up in `LEAF_STRUCT`; candidates whose top-level IDS order matches the query
order (`丁+口` → `可`) get `BoostExactOrderScore`, ahead of multiset-only matches
(`口+丁` → `叮`). Exact-structure enumeration caps at 4096 combinations and
deduplicates identical multisets before lookup. Repeated syllables keep the
count-based behavior (`Imu4mu4mu4` → `森`).

Ranking for I mode uses `RankHybridPinyin`: each syllable is expanded to `PY`
component alternatives (with `DecodePrefix` fallback), and every candidate is
scored against both its canonical top-level `LEAVES` and atomic `ATOMS`
representations; the higher score wins. This handles deep repeated components
(`Ihuo3huo3huo3huo3` → `燚`, atoms four fires) as well as top-level pairs
(`Ibi3bi3` → `比`, `匕+匕`). Ranking then falls back to literal original-glyph hits,
structural score, frequency, then candidate index. O mode keeps `RankHybrid`
unchanged.

### O mode

Direct Hanzi component expressions are supported in O mode (`O木口`,
`O森木-`). Parse and validate them with `IsComponentExpression` /
`SplitComponentExpression`; the resulting Hanzi token layers plus existing state
components go straight to `SearchHybrid`, with no codec or spelling algebra.
Pure-ASCII pending codes are never ids operands: they are delegated to the
schema's normal translator, and only a selected candidate becomes a Hanzi
component in the state.

State lives in the context property `ids_reverse_components`, one
`<component>\t<code>\n` line per accepted component. `ReadHybridState` validates
the input against the prefix and codes and returns the uncommitted `pending`
text; `SaveHybridState` writes it back.

A selected component replaces its pinyin code in the input and is stored as both
`component` and `code` (so the preedit shows `Oshao4` → `O少`; `code` is display /
backspace bookkeeping, not a query operand). Components picked as a multi-character
candidate are stored as one layer; Backspace first shortens that layer by one UTF-8
character, then removes the whole layer (code plus its following quote) once it is
a single character.

- **Processor**: Return confirms the highlighted candidate when a menu exists;
  with no menu, a valid Hanzi expression pending becomes a component layer, while
  ASCII pending is not stored as a component. Backspace removes pending text,
  shortens a multi-character layer by one character, or removes the last state
  layer; space confirms; `/` starts a variant query; `Shift+V` replaces the preedit
  character with the selected variant; letters and direct Hanzi component input
  are pushed as input **without lowercasing**, so uppercase auxiliary codes reach
  the normal translator; operators become postfix operator layers when pending is
  empty and the stack has enough operands, or are pushed into a pending Hanzi
  expression. Candidate number/semicolon selection is left to the schema's own
  `selector`; `ids_commit_key` commits the highlighted candidate's IDS structure.
  Parentheses are ignored. After deleting/shortening state it re-tags the last
  retained segment as a hybrid result segment and forces a recompose.
  O mode temporarily disables `_auto_commit` while active and restores it on
  exit; `select_notifier` commits result candidates and updates component state
  itself.
- **Segmentor**: emits the prefix segment, confirmed component segments, and a
  pending `hanzi_component` segment; operators get confirmed segments.
- **Translator**: segments carrying the shared `tag` are dispatched to
  `QuerySearch` when the input starts with `search_prefix`, otherwise to
  `QueryHybrid`. `QueryHybrid`, in order: variant-result stage, variant query,
  results for selected components, direct Hanzi pending expressions. Pure-ASCII
  pending codes are delegated to the normal translator and produce no ids
  candidates.
- **Filter**: for pure-ASCII `hanzi_component` stages it passes through normal
  translator candidates that contain a Han/component character, deduplicates
  them, and scans at most 2000. Result stages still keep only ids candidates.
- **Search**: `SearchHybrid` always evaluates the state layers as RPN and takes
  no codec. Operands are pushed first, `+`/`-` combine the top two values, and
  postfix `!` moves the top value to the exclusion list. A non-operator layer is
  one operand: a Hanzi string is split into its characters, and a layer containing
  operators is evaluated recursively as a nested RPN expression. ASCII strings are
  not accepted as O-mode operands. If the final token is `-` and multiple stack
  values remain, results come from the top value (the just-computed difference)
  rather than intersecting all remaining values. Exact top-level leaf multiset
  hits from `LEAF_STRUCT` are merged first and scored with the common
  exact-structure floor. Ranking keys are literal original-glyph hits, structural
  score, frequency, then candidate index. Literal hits are computed from raw
  `LEAVES` tokens recursively and are only evaluated when the query contains a
  `CanonMap` glyph (key or value).

Variants use the properties `ids_reverse_variants` (base character) and
`ids_reverse_variants_result` (replacement), plus the internal segment tag
`ids_reverse_result`.

### Data layer

`IdsStore` is a process-wide singleton with an mmap-backed IDS5 v6 image:

- Dense character ids `0..N-1`; `CP2ID` / `ID2CP` translation.
- 16-byte hot record per character: frequency, char token, depth, block, and
  offsets into LEAVES / ATOMS.
- LEAVES / ATOMS: precomputed top-level and atomic component tokens.
- Inverted index addressed by token id and multiplicity via `KEY_LOOKUP` /
  `KEY_REC`; `POST` holds a ranked `head` plus the full posting (sorted array,
  or bitmap above the `4 * cnt == bitmap size` break-even point).
- `PY` / `TOKENS`: tone-numbered pinyin-to-component and component token tables.
- `PY_CHAR` (section 20, required): tone-numbered pinyin -> all character ids,
  including heteronyms, sorted by frequency. Retained in the data format but no
  longer used by O-mode runtime component candidates; those come from the normal
  translator.
- `COLD_IDX` (4 bytes per character): offset into `COLD` for pinyin/IDS text.
- `VAR_OFF` / `VAR`: sparse variant index (bitmap + offsets for characters with
  variants); `TOK_CANON` / `ATOMIC_SET`: precomputed sets.
- `LEAF_STRUCT`: sorted `{hash, id}` records for the canonical top-level leaf
  multiset; query by binary search and verify against `LEAVES` to tolerate hash
  collisions.

Section ids 1–20 are declared in `ids_store.h` (`kSec*`), mirrored by `SEC_*`
in `ids_reverse/store.lua`, and written by `tools/generate_data_v6.py`. Section 5
(ALTS) and 8 (COMPSET) are reserved and absent from v6 files. Any storage
change must update all three and regenerate the binary.

`LEAF_STRUCT` (section 19) is the canonical top-level leaf multiset index. It
maps `(len + sorted canonical leaf tokens) -> character ids` and must stay in
sync across the generator, `IdsStore::LookupLeafStructure`, and
`Store:lookup_leaf_structure`. Exact structure hits are injected ahead of the
normal candidate pool and given a score floor in O mode.

## Keeping C++ and Lua in sync

When changing behavior, update both implementations or explicitly state why only
one changed. Applies to:

- Config keys, defaults, and fallback rules.
- Input code segmentation and `InputCodec` behavior (C++ `rime::Projection`,
  Lua spelling-algebra engine).
- O-mode component delegation to the normal translator, Han-only candidate
  filtering, and per-character Backspace shortening.
- Query parsing, matching, scoring, and result limits.
- Candidate types (`ids_reverse`, `hanzi_result`, `hanzi_component`), text,
  preedit, comments, and quality.
- Processor key handling, properties, and state transitions.
- Filtering/deduplication.

## Gotchas and invariants

- The section enum values are part of the on-disk format.
- Canonical component tables are duplicated in `src/ids_store.cc` (`CanonMap`),
  `tools/generate_data_v6.py` (`EQUIV_GROUPS`), and `ids_reverse/text.lua`
  (`CANON_MAP`). Update them together.
- Block names/aliases appear in `src/ids_store.cc` (`BlockAliasMap`),
  `src/ids_text.cc` and `src/ids_reverse_translator.cc` (`kBlockNames`),
  `ids_reverse/text.lua` (`BLOCK_NAMES`, `BLOCK_ALIAS_MAP`), and
  `tools/dump_ids_v6.py`.
- Property and tag strings are duplicated as `k*` constants in C++ and locals in
  Lua; keep them identical.
- `disabled_blocks` is the union of config values and rules merged from the
  custom file.
- `valid_pinyins` is the tone-numbered syllable set fed to `InputCodec` (keys
  match `^[a-z]+[1-5]$`). Do **not** insert `PY_CHAR` keys into it blindly:
  PY_CHAR includes heteronym/interjection readings such as `m2`/`ng2`, which
  must not pollute the code map.
- `ids_reverse/algebra` is authoritative **for I mode**. Without rules the code
  is the full tone-numbered pinyin; with double-pinyin rules, full pinyin is
  **not** accepted unless the rules preserve it. Never make O-mode search or
  processor behavior depend on `InputCodec` or `ids_reverse/algebra`; O searches
  Hanzi directly and delegates ASCII pending input to the normal translator.
- Custom pinyin in `ids_custom.txt` must be tone-numbered (`木 mu4`, not `木 mu`
  or `木 mù`); invalid entries are rejected with a warning.
- Discriminating ASCII pinyin codes must allow tone digits `1–5`
  (`IsAsciiCodeOnly` / `is_ascii_code_only`); do not use letter-only checks for
  code maps or pending-component parsing.
- Codec/query caches must stay valid per store/custom file; the Lua codec key
  includes the store identity, and C++ fingerprints the syllable list + algebra.
- Display pinyin in `COLD`/candidate comments remains diacritic-style; only
  index/code keys use trailing digits.
- `InputCodec` caches are keyed by the algebra fingerprint; include that in
  query/segment cache keys when adding new caches.
- Relative data/custom paths resolve first in the user data directory, then the
  shared data directory.
- Preserve Chinese prompts and candidate comments.
- Performance target for C++: single-character query < 0.1 ms, multi-component
  query < 1 ms. The Lua version is expected to be slower; avoid adding
  per-keystroke full scans.
- Cached query results must remain valid for the loaded data, config, and
  disabled-block set.

## Where to make changes

| Change | Files |
|---|---|
| Add a config option | `src/ids_reverse_config.{h,cc}`, Lua `load_config`/`default_cfg`, `README.md`, `examples/*.yaml` |
| Add a data section | `tools/generate_data_v6.py`, `src/ids_store.h` enum, `ids_store.cc` parse, Lua `SEC_*`/`Store.load`, `tools/dump_ids_v6.py` |
| Add or remap a key binding | `src/ids_reverse_composer.cc` (`ProcessKeyEvent`, hotkeys), Lua `processor_func`, README |
| Change candidate output | `src/ids_reverse_translator.cc` (`Build*`, `BuildComment`), `src/ids_text.cc`, Lua `build_*`/`build_comment` |
| Add component alias | C++ `CanonMap`, generator `EQUIV_GROUPS`, Lua `CANON_MAP` |
| Add block name/alias | `ids_store.cc`, both `kBlockNames`, Lua tables, dump script |
| Change I-mode input encoding (spelling algebra) | `src/ids_reverse_input.{h,cc}`, `src/ids_reverse_config.{h,cc}`, Lua `build_codec`/`get_codec`, `README.md` |
| Change search/ranking | `src/ids_reverse_search.cc` (`SearchComponents`, `SearchByLeaves`, `RankHybrid`), plus Lua `search_components`/`search_by_leaves`/`rank_hybrid` |
| Change O-mode RPN evaluation | `src/ids_reverse_search.{h,cc}` (`EvaluateRpnLayers`/`ExpandRpnOperand`/`SplitComponentExpression`), composer processor, Lua `evaluate_rpn_layers`/`expand_rpn_operand`/`split_component_expression`/`search_hybrid` |

## Before committing

- Run the Lua functional test.
- If the binary format or data inputs changed, regenerate `ids_data.bin` and
  verify with `dump_ids_v6.py`. IDS5 v6 requires `LEAF_STRUCT` with one record
  per character and a non-empty `PY_CHAR` section, using tone-numbered pinyin keys.
- If C++ changed, build the target and smoke-test the README scenarios in a
  frontend.
- Do not commit `*.bin`, `ids_index.txt`, `ids_meta.txt`, or generated dump
  files.
