#!/bin/bash
# DSH001 启动脚本（由 DSH-provision.sh 生成，可直接重跑覆盖）
#   Web 端口 : 3081
#   DSH_HOME : /home/ders/Developer/DeepseekHarness/DSH001/data          （数据隔离：会话/记忆/插件状态）
#   工作目录 : /home/ders/Developer/WorkSpace      （由 supervisor 的 directory 提供，四实例共享）
set -euo pipefail

# 禁用 core dump：防止 DSH 崩溃触发 apport 空转（2026-12-10 R06 根治 A；rlimit 经 exec 链继承到 node）
ulimit -c 0

DSH_HOME="/home/ders/Developer/DeepseekHarness/DSH001/data"
PORT="3081"
CO="/home/ders/Developer/DeepseekHarness/deepseek-harness-dsh-v0.1.2-alpha.2"
LOG_PREFIX="[start-DSH001]"

export DSH_HOME
mkdir -p "$DSH_HOME"

# 【关键】cwd 是共享工作空间而不是 checkout，源码态运行必须显式指路 tsconfig：
# tsx 默认只在 cwd 找 tsconfig.json，用它 extends 的 tsconfig.base.json「paths」把
# @deepseek-ai/* 解析到 vendor/ 与 packages/ 的 **源码**。缺了它，@deepseek-ai/cordis
# 会回落到 vendor/cordis/lib（编译产物），而 FiberState 是 const enum 不产出运行期
# 导出，启动即报 "does not provide an export named 'FiberState'"。
export TSX_TSCONFIG_PATH="/home/ders/Developer/DeepseekHarness/deepseek-harness-dsh-v0.1.2-alpha.2/tsconfig.json"

# 端口守卫：只清理「本实例」的残留监听者（比 DSH_HOME 判定），绝不动主实例或兄弟实例
guard_port() {
  command -v ss >/dev/null 2>&1 || return 0
  local pids own="" foreign=""
  pids=$(ss -H -ltnp "sport = :$PORT" 2>/dev/null | grep -oP 'pid=\K[0-9]+' | sort -u || true)
  [ -z "$pids" ] && { echo "$LOG_PREFIX 端口 $PORT 空闲"; return 0; }
  for pid in $pids; do
    if tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep -qxF "DSH_HOME=$DSH_HOME"; then
      own="$own $pid"
    else
      foreign="$foreign $pid"
    fi
  done
  if [ -n "$own" ]; then
    echo "$LOG_PREFIX 清理本实例残留监听者:$own"
    kill -9 $own 2>/dev/null || true
    sleep 2
  fi
  if [ -n "$foreign" ]; then
    echo "$LOG_PREFIX FATAL: 端口 $PORT 被其它进程占用:$foreign" >&2
    return 1
  fi
  return 0
}

guard_port

echo "$LOG_PREFIX 启动 dsh web（port=$PORT, DSH_HOME=$DSH_HOME）"
exec node --import "$CO/node_modules/tsx/dist/esm/index.mjs" \
     "$CO/apps/cli/src/bin.ts" web \
     --host 0.0.0.0 --port "$PORT" --no-open
