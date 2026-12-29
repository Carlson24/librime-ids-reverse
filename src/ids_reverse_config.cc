//
// ids_reverse_config.cc — ids_reverse 统一配置加载与混合检字状态。
//
#include "ids_reverse_config.h"

#include <filesystem>
#include <string>

#include <rime/config.h>
#include <rime/context.h>
#include <rime/engine.h>
#include <rime/schema.h>
#include <rime/service.h>
#include <rime/ticket.h>

#include "ids_store.h"
#include "ids_text.h"

namespace ids_reverse {

namespace {

using rime::Config;
using rime::Context;

std::string ToLowerAscii(const std::string& s) {
  std::string r = s;
  for (auto& ch : r) {
    if (ch >= 'A' && ch <= 'Z')
      ch = static_cast<char>(ch + 32);
  }
  return r;
}

bool IsUnicodeSpace(uint32_t cp) {
  return cp == 0x00A0 || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x2028 ||
         cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000;
}

// 操作符必须是单个可见字符，且不能与拼音/数字/分隔符/汉字部件混淆。
bool IsValidOperatorSymbol(const std::string& s) {
  if (s.empty())
    return false;
  size_t i = 0;
  uint32_t cp = DecodeNext(s, &i);
  if (cp == 0 || i != s.size() || CpToUtf8(cp) != s)
    return false;
  if (cp < 0x20 || cp == 0x20 || (cp >= 0x7F && cp <= 0x9F) || cp == '\'' ||
      IsUnicodeSpace(cp))
    return false;
  if ((cp >= '0' && cp <= '9') || (cp >= 'A' && cp <= 'Z') ||
      (cp >= 'a' && cp <= 'z'))
    return false;
  if (IsIdc(cp) || IsComponentChar(cp))
    return false;
  return true;
}

void LoadOperators(Config* config, const std::string& ns, ReverseConfig* cfg) {
  ComponentOperators ops;
  auto read = [&](const char* key, std::string* dst) {
    std::string value;
    if (config && config->GetString(ns + "/operator/" + key, &value))
      *dst = value;
  };
  read("plus", &ops.plus);
  read("minus", &ops.minus);
  read("exclude", &ops.exclude);
  read("variant", &ops.variant);

  auto fix = [&](const char* key, std::string* value, const char* fallback) {
    if (!IsValidOperatorSymbol(*value)) {
      LOG(WARNING) << "ids_reverse: invalid operator/" << key << " '" << *value
                   << "'; expecting one visible non-alphanumeric character; "
                      "using '"
                   << fallback << "'";
      *value = fallback;
    }
  };
  fix("plus", &ops.plus, "+");
  fix("minus", &ops.minus, "-");
  fix("exclude", &ops.exclude, "!");
  if (!ops.variant.empty() && !IsValidOperatorSymbol(ops.variant)) {
    LOG(WARNING) << "ids_reverse: invalid operator/variant '" << ops.variant
                 << "'; expecting one visible non-alphanumeric character or "
                    "empty; using '='";
    ops.variant = "=";
  }

  auto reserved = [&](const std::string& symbol) {
    return symbol == "/" || symbol == cfg->search.prefix ||
           symbol == cfg->hybrid.prefix ||
           (!cfg->variant_trigger.empty() && symbol == cfg->variant_trigger);
  };
  if (ops.plus == ops.minus || ops.plus == ops.exclude ||
      ops.minus == ops.exclude || reserved(ops.plus) || reserved(ops.minus) ||
      reserved(ops.exclude)) {
    LOG(WARNING) << "ids_reverse: operator symbols conflict with each other or "
                    "reserved configuration; falling back to defaults (+ - !)";
    ops.plus = "+";
    ops.minus = "-";
    ops.exclude = "!";
  }
  if (!ops.variant.empty() &&
      (ops.variant == ops.plus || ops.variant == ops.minus ||
       ops.variant == ops.exclude || reserved(ops.variant))) {
    LOG(WARNING) << "ids_reverse: operator/variant conflicts with other "
                    "operators or reserved configuration; falling back to '='";
    ops.variant = "=";
  }
  cfg->operators = ops;
}

void LoadDisabledBlocks(Config* config,
                        const std::string& ns,
                        ReverseConfig* cfg) {
  if (!config)
    return;
  if (auto list = config->GetList(ns + "/disabled_blocks")) {
    for (size_t i = 0; i < list->size(); ++i) {
      if (auto value = rime::As<rime::ConfigValue>(list->GetValueAt(i))) {
        std::string name;
        if (value->GetString(&name)) {
          auto it = BlockAliasMap().find(ToLowerAscii(name));
          if (it != BlockAliasMap().end())
            cfg->disabled_blocks.insert(it->second);
        }
      }
    }
  }
  std::string str;
  if (config->GetString(ns + "/disabled_blocks", &str) && !str.empty()) {
    size_t i = 0;
    while (i < str.size()) {
      while (i < str.size() &&
             (str[i] == ',' || str[i] == ' ' || str[i] == '\t' ||
              str[i] == '\r' || str[i] == '\n'))
        ++i;
      size_t j = i;
      while (j < str.size() && str[j] != ',' && str[j] != ' ' &&
             str[j] != '\t' && str[j] != '\r' && str[j] != '\n')
        ++j;
      if (j > i) {
        auto it = BlockAliasMap().find(ToLowerAscii(str.substr(i, j - i)));
        if (it != BlockAliasMap().end())
          cfg->disabled_blocks.insert(it->second);
      }
      i = j;
    }
  }
  cfg->disabled_blocks_enabled = !cfg->disabled_blocks.empty();
}

// 读取 Rime 拼写代数规则列表；非字符串项直接跳过。
void LoadAlgebra(Config* config,
                 const std::string& ns,
                 std::vector<std::string>* algebra) {
  algebra->clear();
  if (!config)
    return;
  auto list = config->GetList(ns + "/algebra");
  if (!list)
    return;
  for (size_t i = 0; i < list->size(); ++i) {
    auto value = rime::As<rime::ConfigValue>(list->GetValueAt(i));
    if (!value)
      continue;
    std::string rule;
    if (value->GetString(&rule) && !rule.empty())
      algebra->push_back(rule);
  }
}

}  // namespace

const std::string& ComponentOperators::Symbol(char canonical) const {
  switch (canonical) {
    case '+':
      return plus;
    case '-':
      return minus;
    case '!':
      return exclude;
    default: {
      static const std::string empty;
      return empty;
    }
  }
}

char ComponentOperators::Canonical(const std::string& symbol) const {
  if (symbol == plus)
    return '+';
  if (symbol == minus)
    return '-';
  if (symbol == exclude)
    return '!';
  return '\0';
}

bool StartsWith(const std::string& s, const std::string& prefix) {
  return !prefix.empty() && s.size() >= prefix.size() &&
         s.compare(0, prefix.size(), prefix) == 0;
}

bool EndsWith(const std::string& s, const std::string& suffix) {
  return !suffix.empty() && s.size() >= suffix.size() &&
         s.compare(s.size() - suffix.size(), suffix.size(), suffix) == 0;
}

std::string DefaultReverseNamespace(const rime::Ticket& ticket) {
  if (ticket.name_space.empty() || ticket.name_space == "processor" ||
      ticket.name_space == "segmentor" || ticket.name_space == "translator" ||
      ticket.name_space == "filter") {
    return "ids_reverse";
  }
  return ticket.name_space;
}

void LoadReverseConfig(const rime::Ticket& ticket,
                       std::string* name_space,
                       ReverseConfig* config) {
  *name_space = DefaultReverseNamespace(ticket);
  const std::string ns = *name_space;

  rime::Engine* engine = ticket.engine;
  if (!engine || !engine->schema())
    return;
  Config* conf = engine->schema()->config();
  if (!conf)
    return;

  conf->GetString(ns + "/search_prefix", &config->search.prefix);
  conf->GetString(ns + "/search_tips", &config->search.tips);
  conf->GetString(ns + "/hybrid_prefix", &config->hybrid.prefix);
  conf->GetString(ns + "/hybrid_tips", &config->hybrid.tips);
  conf->GetString(ns + "/tag", &config->tag);

  conf->GetString(ns + "/data_file", &config->data_path);
  conf->GetString(ns + "/custom_file", &config->custom_path);
  LoadAlgebra(conf, ns, &config->algebra);
  conf->GetString(ns + "/ids_format", &config->ids_format);
  conf->GetString(ns + "/variant_trigger", &config->variant_trigger);
  conf->GetString(ns + "/variant_replace_key", &config->variant_replace_key);
  conf->GetString(ns + "/replace_key", &config->replace_key);
  conf->GetString(ns + "/replace_digit_modifier",
                  &config->replace_digit_modifier);
  conf->GetString(ns + "/ids_commit_key", &config->ids_commit_key);
  conf->GetInt(ns + "/max_results", &config->max_results);

  if (config->search.prefix.empty())
    config->search.prefix = "I";
  if (config->search.tips.empty())
    config->search.tips = "〔部首拼音检字〕";
  if (config->hybrid.prefix.empty())
    config->hybrid.prefix = "O";
  if (config->hybrid.tips.empty())
    config->hybrid.tips = "〔汉字部件检字〕";
  if (config->tag.empty())
    config->tag = "ids_reverse";
  if (config->search.prefix == config->hybrid.prefix) {
    LOG(WARNING)
        << "ids_reverse: search_prefix and hybrid_prefix are identical ('"
        << config->search.prefix << "'); search mode takes precedence";
  }

  if (config->data_path.empty())
    config->data_path = "ids_data.bin";
  if (config->variant_trigger.empty())
    config->variant_trigger = "/";
  if (config->variant_replace_key.empty())
    config->variant_replace_key = "Shift+V";
  if (config->max_results <= 0)
    config->max_results = 150;

  LoadOperators(conf, ns, config);

  bool v;
  if (conf->GetBool(ns + "/show_pinyin", &v))
    config->show_pinyin = v;
  if (conf->GetBool(ns + "/show_ids", &v))
    config->show_ids = v;
  if (conf->GetBool(ns + "/show_unicode", &v))
    config->show_unicode = v;
  if (conf->GetBool(ns + "/show_block", &v))
    config->show_block = v;
  if (conf->GetBool(ns + "/unshifted_operators", &v))
    config->unshifted_operators = v;

  for (size_t i = 0; i < 64; ++i) {
    std::string s_name;
    if (conf->GetString("switches/@" + std::to_string(i) + "/name", &s_name)) {
      if (s_name == "show_pinyin")
        config->has_sw_pinyin = true;
      else if (s_name == "show_ids")
        config->has_sw_ids = true;
      else if (s_name == "show_unicode")
        config->has_sw_unicode = true;
      else if (s_name == "show_block")
        config->has_sw_block = true;
    } else if (conf->GetItem("switches/@" + std::to_string(i)) == nullptr) {
      break;
    }
  }

  LoadDisabledBlocks(conf, ns, config);
}

bool IsReverseActive(Context* ctx, const std::string& prefix) {
  if (!ctx || prefix.empty())
    return false;
  if (ctx->get_option("ascii_mode"))
    return false;
  return StartsWith(ctx->input(), prefix);
}

bool IsComponentCodePending(const std::string& pending,
                            const ReverseConfig& config) {
  if (pending.empty())
    return false;
  for (unsigned char c : pending) {
    if (c >= 0x80)
      return false;
  }
  if (!config.variant_trigger.empty() &&
      EndsWith(pending, config.variant_trigger)) {
    return false;
  }
  return true;
}

HybridState ReadHybridState(Context* ctx, const std::string& prefix) {
  HybridState st;
  if (!ctx)
    return st;
  std::string prop = ctx->get_property(kHybridStateProperty);
  size_t pos = 0;
  while (pos < prop.size()) {
    size_t nl = prop.find('\n', pos);
    if (nl == std::string::npos)
      nl = prop.size();
    std::string line = prop.substr(pos, nl - pos);
    if (!line.empty() && line.back() == '\r')
      line.pop_back();
    size_t tab = line.find('\t');
    if (tab != std::string::npos) {
      st.components.push_back(line.substr(0, tab));
      st.codes.push_back(line.substr(tab + 1));
    }
    pos = nl + 1;
  }

  std::string expected = prefix;
  for (const auto& code : st.codes)
    expected += code + "'";
  const std::string& input = ctx->input();
  if (!StartsWith(input, expected)) {
    st.components.clear();
    st.codes.clear();
    st.pending = input.size() > prefix.size() ? input.substr(prefix.size())
                                              : std::string();
    return st;
  }
  st.pending = input.substr(expected.size());
  return st;
}

void SaveHybridState(Context* ctx,
                     const std::vector<std::string>& components,
                     const std::vector<std::string>& codes) {
  std::string prop;
  for (size_t i = 0; i < components.size() && i < codes.size(); ++i) {
    prop += components[i];
    prop += '\t';
    prop += codes[i];
    prop += '\n';
  }
  ctx->set_property(kHybridStateProperty, prop);
}

bool EnsureIdsStoreLoaded(const ReverseConfig& config) {
  IdsStore& store = IdsStore::Instance();
  if (store.loaded())
    return true;
  rime::Deployer& deployer = rime::Service::instance().deployer();
  auto resolve = [&](const std::string& filename) -> fs::path {
    fs::path p(filename);
    if (p.is_absolute())
      return p;
    fs::path ud = deployer.user_data_dir / filename;
    if (fs::exists(ud))
      return ud;
    fs::path sd = deployer.shared_data_dir / filename;
    if (fs::exists(sd))
      return sd;
    return ud;
  };
  fs::path data =
      resolve(config.data_path.empty() ? "ids_data.bin" : config.data_path);
  fs::path custom;
  if (!config.custom_path.empty())
    custom = resolve(config.custom_path);
  bool ok = store.Load(data, custom);
  if (!ok) {
    LOG(ERROR) << "ids_reverse: cannot load data file: '" << data << "'";
    return false;
  }
  return true;
}

void MergeCustomDisabledBlocks(rime::hash_set<int>* disabled, bool* enabled) {
  IdsStore& store = IdsStore::Instance();
  for (int b : store.custom_disabled_blocks()) {
    if (disabled->insert(b).second)
      *enabled = true;
  }
}

}  // namespace ids_reverse
