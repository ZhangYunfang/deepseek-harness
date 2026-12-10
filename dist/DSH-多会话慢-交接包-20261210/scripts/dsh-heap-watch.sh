#!/bin/bash
# dsh-heap-watch v2 —— DSH 实例「静默死亡螺旋」+「跨实例双写」哨兵
#
# 背景（2026-11-29/30 实测）：
#  ① 3080 的 live heap 顶到 --max-old-space-size 上限后进入 GC 饥饿：空闲时仍烧
#     288% CPU、首页 TTFB 从 1~5 ms 恶化到 0.43~14.55 s，supervisor 与 GUI 都不报错。
#  ② 四个实例的 DSH00X/data/sessions 全部软链到 /root/.dsh/sessions，append
#     无跨进程锁 ⇒ 同一会话被两个实例同时续写会产生 seq gap，历史永久打不开。
#
# v2 相对 v1 新增两项巡检（都不会被用户主动发现，只能靠外部指标）：
#  ③ 跨实例同会话双写：读 /proc/<pid>/fd，同一 session 被 ≥2 个实例同时打开 → CRIT
#     ⚠ 这是**采样式**判据：JSONL 后端按批 open/append/close，空闲会话看不到 fd，
#       只有「正在追加」的瞬间才可见。命中即铁证（此刻两实例在写同一会话，正是产生
#       seq gap 的窗口）；未命中不代表零风险。
#       权威判定仍用 session-log-repair/scan-all.mjs（全量 seq 连续性体检，只读）。
#  ④ 单实例重型会话计数：同一实例同时打开 >1 个 ≥20MB(zstd) 会话 → WARN
#     （实测单个巨型会话常驻 1.2~2 GB，开两个就吃掉半个堆）
#
# 判据（任一 CRIT 即该实例已不可信）：
#   RSS > 10240 MB（堆上限已降为 12288，进入熔断区） 或 TTFB > 3.0 s
#   RSS >  6144 MB                                   或 TTFB > 1.0 s → WARN
#
# 用法：
#   bash dsh-heap-watch.sh            # 人读报告，末行 DSH_HEAP_WATCH: OK/WARN/CRIT
#   bash dsh-heap-watch.sh --json     # 机器读
#   bash dsh-heap-watch.sh --quiet    # cron 用：只在非 OK 时输出
#   bash dsh-heap-watch.sh --sessions # 全机重型会话清单（≥ HEAVY_MB）
#
# 退出码：0=OK 1=WARN 2=CRIT
set -uo pipefail

WARN_RSS_MB=${WARN_RSS_MB:-6144}
CRIT_RSS_MB=${CRIT_RSS_MB:-10240}
WARN_TTFB=${WARN_TTFB:-1.0}
CRIT_TTFB=${CRIT_TTFB:-3.0}
PORTS=${PORTS:-"3080 3081 3082 3083"}
SESS_ROOT=${SESS_ROOT:-/root/.dsh/sessions}
HEAVY_MB=${HEAVY_MB:-20}

MODE=human
case "${1:-}" in
  --json) MODE=json ;;
  --quiet) MODE=quiet ;;
  --sessions) MODE=sessions ;;
esac

port_pid() { ss -lntp 2>/dev/null | grep -E ":$1 " | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2; }
program_of() { case "$1" in 3080) echo deepseek_harness ;; 3081) echo dsh001 ;; 3082) echo dsh002 ;; 3083) echo dsh003 ;; *) echo "?" ;; esac; }
rss_mb() { awk '/VmRSS/{printf "%d", $2/1024}' "/proc/$1/status" 2>/dev/null || echo 0; }
hwm_mb() { awk '/VmHWM/{printf "%d", $2/1024}' "/proc/$1/status" 2>/dev/null || echo 0; }
swap_mb() { awk '/VmSwap/{printf "%d", $2/1024}' "/proc/$1/status" 2>/dev/null || echo 0; }
ttfb_s() { curl -s -o /dev/null -w '%{time_starttransfer}' --max-time 15 "http://127.0.0.1:$1/" 2>/dev/null || echo 99; }

# 该实例当前打开的会话 id（去掉 session- 前缀便于比对）
open_sessions() {
  ls -l "/proc/$1/fd" 2>/dev/null \
    | grep -oE "sessions/[^ ]*session\.jsonl(\.zstd)?" \
    | sed -E 's|.*/session-([0-9a-f-]+)/.*|\1|' | sort -u
}
session_bytes() {
  local d="$1" f
  for f in "$SESS_ROOT"/*/"session-$d"/session.jsonl.zstd; do
    [ -f "$f" ] && { stat -c%s "$f"; return; }
  done
  echo 0
}

if [ "$MODE" = sessions ]; then
  echo "全机重型会话（zstd ≥ ${HEAVY_MB} MB）· $(date '+%F %T')"
  python3 - "$SESS_ROOT" "$HEAVY_MB" <<'PY'
import sys, glob, os, datetime
root, thr = sys.argv[1], int(sys.argv[2]) * 1048576
rows = []
for f in glob.glob(os.path.join(root, '*', '*', 'session.jsonl.zstd')):
    try: sz = os.path.getsize(f)
    except OSError: continue
    if sz >= thr: rows.append((sz, f, os.path.getmtime(f)))
rows.sort(reverse=True)
if not rows: print("  （没有超过阈值的会话）")
for sz, f, m in rows:
    sid = os.path.basename(os.path.dirname(f)).replace('session-', '')
    print(f"  {sz/1048576:7.1f} MB zstd  最后活跃 {datetime.datetime.fromtimestamp(m):%F %H:%M}  {sid}")
print(f"\n  合计 {len(rows)} 个。建议：同一时间只在一个实例里打开其中一个；长任务新开会话。")
PY
  exit 0
fi

ROWS=(); OVERALL=0; declare -A SEEN

for p in $PORTS; do
  pid=$(port_pid "$p")
  if [ -z "$pid" ]; then ROWS+=("$p|-|$(program_of "$p")|0|0|0|99|DOWN|0"); continue; fi
  r=$(rss_mb "$pid"); h=$(hwm_mb "$pid"); s=$(swap_mb "$pid"); t=$(printf '%.3f' "$(ttfb_s "$p")")
  st="OK"
  if   [ "$r" -ge "$CRIT_RSS_MB" ] || awk -v a="$t" -v b="$CRIT_TTFB" 'BEGIN{exit !(a>b)}'; then st="CRIT"
  elif [ "$r" -ge "$WARN_RSS_MB" ] || awk -v a="$t" -v b="$WARN_TTFB" 'BEGIN{exit !(a>b)}'; then st="WARN"
  fi
  heavy=0
  for sid in $(open_sessions "$pid"); do
    [ -z "$sid" ] && continue
    if [ -n "${SEEN[$sid]:-}" ]; then SEEN[$sid]="${SEEN[$sid]},$p"; else SEEN[$sid]="$p"; fi
    [ "$(session_bytes "$sid")" -ge "$((HEAVY_MB * 1048576))" ] && heavy=$((heavy + 1))
  done
  if [ "$heavy" -gt 1 ] && [ "$st" = OK ]; then st="WARN"; fi
  case "$st" in CRIT) [ $OVERALL -lt 2 ] && OVERALL=2 ;; WARN) [ $OVERALL -lt 1 ] && OVERALL=1 ;; esac
  ROWS+=("$p|$pid|$(program_of "$p")|$r|$h|$s|$t|$st|$heavy")
done

DUPS=()
for sid in "${!SEEN[@]}"; do
  case "${SEEN[$sid]}" in *,*) DUPS+=("session-${sid} 同时被端口 ${SEEN[$sid]} 打开"); [ $OVERALL -lt 2 ] && OVERALL=2 ;; esac
done

if [ "$MODE" = json ]; then
  printf '{"checked_at":"%s","overall":"%s","instances":[' "$(date -Is)" \
    "$(case $OVERALL in 0) echo OK;; 1) echo WARN;; 2) echo CRIT;; esac)"
  first=1
  for row in "${ROWS[@]}"; do
    IFS='|' read -r p pid prog r h s t st heavy <<< "$row"
    [ $first -eq 0 ] && printf ','; first=0
    printf '{"port":%s,"pid":"%s","program":"%s","rss_mb":%s,"hwm_mb":%s,"swap_mb":%s,"ttfb_s":%s,"status":"%s","heavy_sessions":%s}' \
      "$p" "$pid" "$prog" "${r:-0}" "${h:-0}" "${s:-0}" "${t:-99}" "$st" "${heavy:-0}"
  done
  printf '],"dual_write":['
  first=1; for l in "${DUPS[@]:-}"; do [ -z "${l:-}" ] && continue; [ $first -eq 0 ] && printf ','; first=0; printf '"%s"' "$l"; done
  printf ']}\n'
  exit "$OVERALL"
fi

if [ "$MODE" = quiet ] && [ "$OVERALL" -eq 0 ]; then exit 0; fi

echo "DSH 实例体检 v2 · $(date '+%F %T')"
printf "%-6s %-9s %-17s %8s %8s %8s %7s %4s  %s\n" 端口 PID program RSS 峰值 swap TTFB 重会话 判定
printf -- "------ --------- ----------------- -------- -------- -------- ------- ----  ----\n"
for row in "${ROWS[@]}"; do
  IFS='|' read -r p pid prog r h s t st heavy <<< "$row"
  printf "%-6s %-9s %-17s %7sM %7sM %7sM %6ss %4s  %s\n" \
    "$p" "${pid:--}" "$prog" "${r:--}" "${h:--}" "${s:--}" "${t:--}" "${heavy:-0}" "$st"
done
if [ ${#DUPS[@]} -gt 0 ]; then
  echo; echo "✘ 跨实例同会话双写（会写坏 session 日志，必须立刻停掉其中一个实例的该会话）："
  printf '    %s\n' "${DUPS[@]}"
fi
if [ "$OVERALL" -ne 0 ]; then
  echo
  echo "⚠ 有实例异常（GC 饥饿单向恶化、不会自愈）。止损："
  for row in "${ROWS[@]}"; do
    IFS='|' read -r p pid prog r h s t st heavy <<< "$row"
    [ "$st" = OK ] || echo "    supervisorctl restart $prog    # 端口 $p ($st, 重会话 $heavy)"
  done
  echo "    重型会话清单：bash $0 --sessions"
fi
echo
echo "DSH_HEAP_WATCH: $(case $OVERALL in 0) echo OK;; 1) echo WARN;; 2) echo CRIT;; esac)"
exit "$OVERALL"
