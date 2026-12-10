#!/usr/bin/env bash
# set-heap-limit.sh —— 修改某个 supervisor 托管的 DSH 实例的 V8 堆上限并安全重启
#
# 原理：上限来自 supervisor 注入的 NODE_OPTIONS=--max-old-space-size=<MB>，
#       改完必须 supervisorctl reread + update <program>（restart 会沿用旧配置）。
# 用法：
#   bash set-heap-limit.sh --check                      # 体检：各实例当前上限/RSS/TTFB（零副作用）
#   bash set-heap-limit.sh 16384 --program dsh002       # 改 dsh002 到 16384 并重启
#   bash set-heap-limit.sh 16384 --program dsh002 --program dsh003
#   bash set-heap-limit.sh 16384 --all                  # 改全部 DSH 实例
#   bash set-heap-limit.sh 16384 --program dsh002 --dry-run   # 只打印将做什么
#   bash set-heap-limit.sh 16384 --program dsh001 --no-restart # 只改配置，不重启（留给用户/延后 apply）
#
# 退出码 0 成功 / 1 失败 / 2 SKIP；末行 SET_HEAP: PASS | SKIP | FAIL
set -uo pipefail

CONF_DIR=/etc/supervisor/conf.d
MB=""
PROGRAMS=()
ALL=0
DRY=0
CHECK=0
NORESTART=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK=1; shift ;;
    --all) ALL=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --no-restart) NORESTART=1; shift ;;
    --program) PROGRAMS+=("$2"); shift 2 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    [0-9]*) MB="$1"; shift ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

log() { printf '%s  %s\n' "$(date '+%H:%M:%S')" "$*"; }

# 解析 program → 真正监听端口的 node 进程（supervisor 的 pid 可能是 bash 包装）
tree_pids() { echo "$1"; local c; for c in $(ps -o pid= --ppid "$1" 2>/dev/null); do tree_pids "$c"; done; }
resolve() {
  local prog="$1" sp p port
  sp=$(timeout 20 supervisorctl status "$prog" 2>/dev/null | grep -oP 'pid \K[0-9]+' | head -1)
  [[ -z "$sp" ]] && return 1
  for p in $(tree_pids "$sp"); do
    port=$(ss -lntp 2>/dev/null | grep "pid=${p}," | grep -oP ':3[0-9]{3}' | head -1 | tr -d ':')
    if [[ -n "$port" ]]; then echo "$port $p"; return 0; fi
  done
  for p in $(tree_pids "$sp"); do
    if grep -qa 'apps/cli/src/bin.ts' /proc/"$p"/cmdline 2>/dev/null; then echo "- $p"; return 0; fi
  done
  echo "- $sp"; return 0
}
prog_pid()   { resolve "$1" | awk '{print $2}'; }
prog_port()  { local r; r=$(resolve "$1"); local port=${r%% *}; [[ "$port" == "-" ]] && return 1; echo "$port"; }
prog_rss_mb() {
  local pid; pid=$(prog_pid "$1")
  [[ -z "$pid" ]] && { echo "-"; return; }
  echo $(( $(awk '/^VmRSS/{print $2}' /proc/"$pid"/status 2>/dev/null) / 1024 ))
}
prog_flag() {
  local pid; pid=$(prog_pid "$1")
  [[ -z "$pid" ]] && { echo "-"; return; }
  tr '\0' '\n' < /proc/"$pid"/environ 2>/dev/null | grep '^NODE_OPTIONS=' | cut -d= -f2- || echo "(未设)"
}
ttfb() { curl -s -o /dev/null -m 15 -w '%{time_starttransfer}' "http://127.0.0.1:$1/" 2>/dev/null | awk '{printf "%.0f", $1*1000}'; }

all_dsh_programs() { timeout 20 supervisorctl status 2>/dev/null | awk '{print $1}' | grep -Ei 'dsh|harness'; }

# ---------- --check ----------
if [[ "$CHECK" -eq 1 ]]; then
  echo "=== DSH 实例堆上限体检 $(date '+%F %T') ==="
  printf '%-20s %-8s %-6s %-8s %-7s %s\n' program pid port RSS TTFB NODE_OPTIONS
  for p in $(all_dsh_programs); do
    pid=$(prog_pid "$p"); port=$(prog_port "$p"); rss=$(prog_rss_mb "$p")
    t="-"; [[ -n "$port" ]] && t="$(ttfb "$port")ms"
    printf '%-20s %-8s %-6s %-8s %-7s %s\n' "$p" "${pid:-?}" "${port:--}" "${rss}MB" "$t" "$(prog_flag "$p")"
  done
  echo
  echo "提示：配置值 12288 → V8 limit 12336MB；16384 → 16432MB；RSS 峰值 ≈ limit + 2.2GB"
  echo "SET_HEAP: PASS"
  exit 0
fi

# ---------- 定位要改的 program ----------
if [[ "$ALL" -eq 1 ]]; then
  mapfile -t PROGRAMS < <(all_dsh_programs)
fi
if [[ ${#PROGRAMS[@]} -eq 0 ]]; then
  echo "未指定 --program 或 --all" >&2; exit 1
fi
if [[ -z "$MB" ]]; then
  echo "缺少目标大小（MiB），例如：set-heap-limit.sh 16384 --program dsh002" >&2; exit 1
fi
if ! [[ "$MB" =~ ^[0-9]+$ ]] || (( MB < 2048 )); then
  echo "堆上限必须 ≥ 2048 MiB（当前给了 '$MB'）" >&2; exit 1
fi

# ---------- Python 改配置（按 [program:xxx] 块精确定位，避免误伤同名行） ----------
python_edit() {
  local prog="$1" mb="$2" dry="$3"
  python3 - "$prog" "$mb" "$dry" "$CONF_DIR" <<'PY'
import re, sys, glob, os, shutil, time
prog, mb, dry, confdir = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
target = None
for path in sorted(glob.glob(os.path.join(confdir, '*.conf'))):
    text = open(path, encoding='utf-8').read()
    if re.search(r'^\[program:%s\]\s*$' % re.escape(prog), text, re.M):
        target = path; break
if target is None:
    print(f'CONF_NOT_FOUND {prog}'); sys.exit(3)
lines = open(target, encoding='utf-8').read().split('\n')
start = next(i for i, l in enumerate(lines) if re.match(r'^\[program:%s\]\s*$' % re.escape(prog), l))
end = next((i for i in range(start + 1, len(lines)) if re.match(r'^\[program:', lines[i])), len(lines))
pat = re.compile(r'^(\s*NODE_OPTIONS="--max-old-space-size=)(\d+)(",)')
changed = False; old = None
for i in range(start, end):
    m = pat.match(lines[i])
    if m:
        old = m.group(2); new_line = f'{m.group(1)}{mb}{m.group(3)}'
        if old != mb:
            lines[i] = new_line; changed = True
        break
if old is None:
    print(f'NO_FLAG {prog} {target}'); sys.exit(4)
if not changed:
    print(f'ALREADY {prog} {old} {target}'); sys.exit(0)
print(f'WILL_CHANGE {prog} {old} {mb} {target}')
if dry == '1':
    sys.exit(0)
bak = f'{target}.bak.heap-{time.strftime("%Y%m%d-%H%M%S")}'
shutil.copy2(target, bak)
open(target, 'w', encoding='utf-8').write('\n'.join(lines))
print(f'CHANGED {prog} {old} {mb} backup={bak}')
PY
}

rc_all=0
for prog in "${PROGRAMS[@]}"; do
  log "── ${prog} ──"
  out=$(python_edit "$prog" "$MB" "$DRY"); prc=$?
  echo "   $out"
  if [[ $prc -ne 0 ]]; then
    if echo "$out" | grep -q '^ALREADY'; then
      log "   已是目标值，无需重启"; continue
    fi
    log "   配置修改失败（rc=$prc）"; rc_all=1; continue
  fi
  if [[ "$DRY" -eq 1 ]]; then continue; fi
  if [[ "${NORESTART}" -eq 1 ]]; then
    log "   --no-restart：配置已改，未重启（需自行 supervisorctl update ${prog} 或延后 apply）"
    continue
  fi

  old_pid=$(prog_pid "$prog"); old_port=$(prog_port "$prog")
  log "   reread + update ${prog}（旧 pid=${old_pid} port=${old_port:-?}）"
  timeout 60 supervisorctl reread >/dev/null 2>&1
  timeout 120 supervisorctl update "$prog" 2>&1 | sed 's/^/   /'

  new_pid=""; for _ in $(seq 1 60); do sleep 1; new_pid=$(prog_pid "$prog"); [[ -n "$new_pid" && "$new_pid" != "$old_pid" ]] && break; done
  if [[ -z "$new_pid" || "$new_pid" = "$old_pid" ]]; then
    log "   重启后 pid 未变化（${new_pid:-无}），配置未生效"; rc_all=1; continue
  fi
  new_port=$(prog_port "$prog")
  flag=$(prog_flag "$prog"); rss=$(prog_rss_mb "$prog"); t=$(ttfb "$new_port")
  log "   新 pid=${new_pid} port=${new_port:-?} RSS=${rss}MB TTFB=${t}ms"
  log "   进程环境：${flag}"
  if [[ "$flag" == *"--max-old-space-size=${MB}"* ]]; then
    log "   ✅ 已生效（--max-old-space-size=${MB}，V8 limit≈$(( MB + 48 ))MB）"
  else
    log "   ❌ 环境变量未更新（${flag}）"; rc_all=1
  fi
done

if [[ "$DRY" -eq 1 ]]; then echo "SET_HEAP: SKIP"; exit 2; fi
[[ "$rc_all" -eq 0 ]] && { echo "SET_HEAP: PASS"; exit 0; } || { echo "SET_HEAP: FAIL"; exit 1; }
