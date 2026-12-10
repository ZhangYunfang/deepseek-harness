#!/bin/bash
set -euo pipefail

PORT="${DSH_PORT:-3080}"
LOG_PREFIX="[start-dsh]"

# 禁用 core dump：防止 DSH 崩溃触发 apport 空转（2026-12-10 R06 根治 A；rlimit 经 exec 链继承到 node）
ulimit -c 0

# 端口守卫（2026-12-10 R06 根治 B）：端口被占用时绝不 kill 抢占。
# 旧版会 kill -9 任何占用者（误杀在服实例 + kill -9 打断会话追加写有 seq-gap 损坏风险，11-05 事故同型）；
# 现改为失败退出，由 supervisor 记录 FATAL，人工确认占用者后再处理。
if ss -tlnp 2>/dev/null | grep -q ":${PORT} "; then
    echo "$LOG_PREFIX FATAL: 端口 ${PORT} 已被占用，放弃启动（占用者如下，请人工确认）" >&2
    ss -tlnp 2>/dev/null | grep ":${PORT} " >&2 || true
    exit 1
fi

echo "$LOG_PREFIX 端口 ${PORT} 空闲，启动 dsh web"
exec pnpm dsh web --host 0.0.0.0
