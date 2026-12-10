#!/usr/bin/env bash
# dsh-recycle.sh —— DSH 实例内存回收（安全重启）脚本
# 背景：DSH 把「打开过的会话」全量常驻内存且无逐出（见
#       reports/R05-DSH3080响应慢-会话常驻内存.md），堆只增不减；
#       与其等 V8 撞上限 OOM 硬崩（12-03 19:33 已崩一次），
#       不如在空闲时段主动复位一次（约 20 秒）。
#
# 用法：
#   bash dsh-recycle.sh --check                 # 只体检，不做任何动作
#   bash dsh-recycle.sh --dry-run               # 打印将要做什么（零副作用）
#   bash dsh-recycle.sh                         # 满足条件才重启（默认 program=deepseek_harness）
#   bash dsh-recycle.sh --force                 # 跳过空闲检查直接重启（会中断在跑回合）
#   bash dsh-recycle.sh --program dsh001 --port 3081
#
# 判据（任一不满足即 SKIP，除非 --force）：
#   1) RSS ≥ MIN_RSS_MB（默认 3000）——内存不高就没必要重启
#   2) 最近 IDLE_WINDOW_S 秒内该实例没有正在追加的会话文件（/proc/PID/fd 采样）
#
# 退出码：0 已重启/无需重启且体检通过；1 失败；2 SKIP（条件不满足）
# 末行：DSH_RECYCLE: PASS | SKIP | FAIL
set -uo pipefail

PROGRAM="deepseek_harness"
PORT="3080"
MIN_RSS_MB=3000
IDLE_WINDOW_S=60          # 采样窗口（秒）
SAMPLES=6                 # 窗口内采样次数
MODE="run"                # run | check | dry-run
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE="check"; shift ;;
    --dry-run) MODE="dry-run"; shift ;;
    --force) FORCE=1; shift ;;
    --program) PROGRAM="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --min-rss) MIN_RSS_MB="$2"; shift 2 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { printf '%s  %s\n' "$(ts)" "$*"; }

# ---------- 定位进程 ----------
PID="$(ss -lntp 2>/dev/null | grep -E ":$PORT\b" | grep -oP 'pid=\K[0-9]+' | head -1)"
if [[ -z "${PID}" ]]; then
  log "端口 ${PORT} 无监听进程 —— 实例可能未运行"
  echo "DSH_RECYCLE: FAIL"
  exit 1
fi

RSS_KB="$(awk '/^VmRSS/{print $2}' /proc/"${PID}"/status 2>/dev/null)"
PEAK_KB="$(awk '/^VmHWM/{print $2}' /proc/"${PID}"/status 2>/dev/null)"
[[ -n "${RSS_KB}" ]] || { log "读不到 pid=${PID} 的 VmRSS"; echo "DSH_RECYCLE: FAIL"; exit 1; }
RSS_MB=$(( RSS_KB / 1024 ))
PEAK_MB=$(( ${PEAK_KB:-0} / 1024 ))
UP_S=$(ps -o etimes= -p "${PID}" 2>/dev/null | tr -d ' ')
TTFB_MS="$(curl -s -o /dev/null -m 20 -w '%{time_starttransfer}' "http://127.0.0.1:${PORT}/" 2>/dev/null | awk '{printf "%.0f", $1*1000}')"

log "实例 program=${PROGRAM} port=${PORT} pid=${PID} uptime=${UP_S}s RSS=${RSS_MB}MB peak=${PEAK_MB}MB TTFB=${TTFB_MS:-?}ms"

# ---------- 空闲检查（该实例是否正在追加会话） ----------
count_active_fd() {
  ls -l /proc/"${PID}"/fd 2>/dev/null | grep -c 'sessions/.*session\.jsonl'
}

ACTIVE=0
if [[ "${FORCE}" -eq 0 ]]; then
  log "空闲检查：${IDLE_WINDOW_S}s 内采样 ${SAMPLES} 次（看该实例是否正在写会话日志）"
  STEP=$(( IDLE_WINDOW_S / SAMPLES )); (( STEP < 1 )) && STEP=1
  for ((i=1; i<=SAMPLES; i++)); do
    n=$(count_active_fd)
    if [[ "${n}" -gt 0 ]]; then
      ACTIVE=1; log "  第 ${i} 次采样：发现 ${n} 个正在追加的会话 —— 有回合在跑"
    fi
    (( i < SAMPLES )) && sleep "${STEP}"
  done
  [[ "${ACTIVE}" -eq 0 ]] && log "  采样结论：空闲（无会话在追加）"
else
  log " --force：跳过空闲检查"
fi

# ---------- 判定 ----------
NEED=0
if [[ "${RSS_MB}" -ge "${MIN_RSS_MB}" ]]; then NEED=1; fi

if [[ "${MODE}" == "check" ]]; then
  [[ "${NEED}" -eq 1 ]] && log "判定：需要回收（RSS ${RSS_MB}MB ≥ ${MIN_RSS_MB}MB）" || log "判定：无需回收（RSS ${RSS_MB}MB < ${MIN_RSS_MB}MB）"
  [[ "${ACTIVE}" -eq 1 ]] && log "注意：该实例当前有回合在跑，重启会中断" || true
  echo "DSH_RECYCLE: PASS"
  exit 0
fi

if [[ "${NEED}" -eq 0 ]]; then
  log "SKIP：RSS ${RSS_MB}MB 未达 ${MIN_RSS_MB}MB，无需回收"
  echo "DSH_RECYCLE: SKIP"
  exit 2
fi

if [[ "${ACTIVE}" -eq 1 && "${FORCE}" -eq 0 ]]; then
  log "SKIP：该实例有回合正在跑（重启会中断用户工作）。如确认要打断，加 --force"
  echo "DSH_RECYCLE: SKIP"
  exit 2
fi

if [[ "${MODE}" == "dry-run" ]]; then
  log "DRY-RUN：将执行 supervisorctl restart ${PROGRAM}（预计 20s，会话日志不丢）"
  echo "DSH_RECYCLE: PASS"
  exit 0
fi

# ---------- 执行重启 ----------
log "执行：supervisorctl restart ${PROGRAM}"
timeout 120 supervisorctl restart "${PROGRAM}" >/tmp/dsh-recycle.out 2>&1
RC=$?
cat /tmp/dsh-recycle.out
if [[ "${RC}" -ne 0 ]]; then
  log "FAIL：supervisorctl restart 返回 ${RC}"
  echo "DSH_RECYCLE: FAIL"
  exit 1
fi

NEW_PID=""
for _ in $(seq 1 60); do
  sleep 1
  NEW_PID="$(ss -lntp 2>/dev/null | grep -E ":$PORT\b" | grep -oP 'pid=\K[0-9]+' | head -1)"
  [[ -n "${NEW_PID}" ]] && break
done
if [[ -z "${NEW_PID}" ]]; then
  log "FAIL：重启后 ${PORT} 仍无监听"
  echo "DSH_RECYCLE: FAIL"
  exit 1
fi

NEW_MB=$(( $(awk '/^VmRSS/{print $2}' /proc/"${NEW_PID}"/status) / 1024 ))
NEW_TTFB="$(curl -s -o /dev/null -m 30 -w '%{time_starttransfer}' "http://127.0.0.1:${PORT}/" 2>/dev/null | awk '{printf "%.0f", $1*1000}')"
log "重启完成：old_pid=${PID} RSS=${RSS_MB}MB → new_pid=${NEW_PID} RSS=${NEW_MB}MB  TTFB=${NEW_TTFB}ms"

# 重启后 TTFB 复查：超过 3 s 视为异常
if [[ -n "${NEW_TTFB}" && "${NEW_TTFB}" -gt 3000 ]]; then
  log "WARN：重启后首页 TTFB 仍 ${NEW_TTFB}ms（>3s），请查 ${PROGRAM} 日志"
  echo "DSH_RECYCLE: FAIL"
  exit 1
fi

echo "DSH_RECYCLE: PASS"
exit 0
