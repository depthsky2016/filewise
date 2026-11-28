#!/bin/bash
# 不联网单测：install.sh 里 is_build_up_to_date() 的 build 号比较逻辑。
# 不 source 整个 install.sh（会真的跑联网安装流程），只抠出该函数定义本身再 eval 进当前 shell。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_SH="$SCRIPT_DIR/../../install.sh"

if [ ! -f "$INSTALL_SH" ]; then
  echo "✗ 找不到 install.sh：$INSTALL_SH"
  exit 1
fi

FUNC_SRC="$(sed -n '/^is_build_up_to_date()/,/^}/p' "$INSTALL_SH")"
if [ -z "$FUNC_SRC" ]; then
  echo "✗ 未在 install.sh 里找到 is_build_up_to_date 函数定义"
  exit 1
fi
eval "$FUNC_SRC"

pass=0
fail=0

check() {
  local desc="$1" local_build="$2" remote_build="$3" expect="$4" actual
  if is_build_up_to_date "$local_build" "$remote_build"; then actual="uptodate"; else actual="stale"; fi
  if [ "$actual" = "$expect" ]; then
    echo "✓ $desc"
    pass=$((pass + 1))
  else
    echo "✗ $desc（期望 $expect，实际 $actual）"
    fail=$((fail + 1))
  fi
}

check "27 vs 28 → 本机落后，需要更新" 27 28 stale
check "28 vs 28 → 已是最新" 28 28 uptodate
check "29 vs 28 → 本机更新（灰度/回滚场景），仍算最新" 29 28 uptodate

echo "—— ${pass} passed, ${fail} failed ——"
[ "$fail" -eq 0 ]
