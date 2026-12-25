#!/usr/bin/env bash
# moon 的统一入口：补上 glibc 2.31 需要的 -lpthread，其余原样透传。
#
#   scripts/moon.sh check
#   scripts/moon.sh test            # 全量（js + native）
#   scripts/moon.sh test core/loop  # 单包
#
# glibc >= 2.34 的机器可以不加包装直接用 moon；本机（WSL Ubuntu 20.04）需要。
DIR="$(cd "$(dirname "$0")" && pwd)"
export MOON_CC="$DIR/cc-glibc231/cc"
exec moon "$@"
