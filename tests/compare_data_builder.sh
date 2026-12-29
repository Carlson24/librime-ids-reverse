#!/bin/sh
# 对比 C++ 生成器与 Python 生成器的输出，要求逐字节一致。
#
# 用法（在 librime 源码根目录）：
#   plugins/ids-reverse/tests/compare_data_builder.sh \
#     build/plugins/ids-reverse/ids_reverse_data_gen
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DATA="$ROOT/data"
TOOL=${1:-build/plugins/ids-reverse/ids_reverse_data_gen}

if [ ! -x "$TOOL" ]; then
  echo "generator not found or not executable: $TOOL" >&2
  echo "configure with -DIDS_REVERSE_BUILD_DATA_TOOL=ON" >&2
  exit 2
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

cp -a "$DATA"/. "$TMP"/
PYTHONHASHSEED=0 IDS_REVERSE_DATA_DIR="$TMP" \
  python3 "$ROOT/tools/generate_data_v6.py" >/dev/null
"$TOOL" --source "$TMP" --output "$TMP/cpp_ids_data.bin" >/dev/null

PY_SHA=$(sha256sum "$TMP/ids_data.bin" | cut -d' ' -f1)
CPP_SHA=$(sha256sum "$TMP/cpp_ids_data.bin" | cut -d' ' -f1)

if ! cmp "$TMP/ids_data.bin" "$TMP/cpp_ids_data.bin" || \
   [ "$PY_SHA" != "$CPP_SHA" ]; then
  echo "C++ and Python generators differ" >&2
  printf 'python %s\ncpp    %s\n' "$PY_SHA" "$CPP_SHA" >&2
  sha256sum "$TMP/ids_data.bin" "$TMP/cpp_ids_data.bin" >&2
  exit 1
fi

echo "generators match: $PY_SHA"
