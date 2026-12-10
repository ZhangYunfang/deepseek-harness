# DSH 多会话并发慢 · 运维手册（A/B/C + 哨兵 + 使用纪律）

> 交付对象：接手修复其他 DSH 部署的同事
> 来源：yiniquant-ai（192.168.1.101）实测，2026-12-10 落地并验证
> 适用版本：DSH 0.1.2-alpha.2 实测；**官方 0.2.2-alpha.2 已复核根因未修（见 §10），本手册跨版本通用**

---

## 0. 一句话背景

DSH 把「打开过的会话」整条事件日志**全量常驻**在实例 V8 堆里且**永不逐出**，多会话并发把堆推到上限后，V8 背靠背 mark-compact GC 吃满唯一一条 JS 事件循环 → 该实例所有会话一起变慢（TTFB 毫秒级 → 秒级）→ 最终 SIGABRT 崩溃。本手册用 A/B/C 三道防护 + 哨兵 + 使用纪律，把「慢→崩→连锁故障」降级为可控的运维问题（**不是**源码级根治，根治建议移交上游，见 §10）。

## 1. 判据速查

| 指标 | 正常 | 前兆 | 必须重启 |
|---|---|---|---|
| 实例 VmRSS | < 2 GB | > 6 GB（TTFB 开始抖到几百 ms） | **> 10 GB** |
| 行为 | TTFB 1~5 ms | 偶发卡顿 | 秒级响应、页面转圈 |

**重启**：`supervisorctl restart <program>`（副作用仅中断该实例在跑回合，会话日志不丢，重发「继续」可续跑）。**绝不要调小堆上限**来试图缓解——真实存活对象在那里，调小只会把「卡死」换成「OOM 崩进程」。

---

## 2. A · 禁 core（杜绝 apport 空转二次事故）

**为什么**：DSH 崩溃（VmRSS 17 GB 级）会触发 Ubuntu apport 核心转储，apport 对巨型 node 进程会**空转 12 小时以上**（100% CPU、RSS 涨到 ~30 GB、目标 core 文件永远 0 字节、占住 `/run/apport.lock`）。一次崩溃 = 磁盘/CPU/内存三重泄漏。

**做法（三选一，推荐①）**：

1. **启动脚本头部加**（rlimit 经 exec 链继承到 node）：
   ```bash
   # 禁止 core 转储：DSH 崩溃不触发 apport（2026-12-10）
   ulimit -c 0
   ```
   本机范本：`scripts/start-dsh.sh`（3080 实例）与 `scripts/start-DSH00X.sh`（并行实例，本包已附）。

2. supervisor conf 的 command 前包一层（不改脚本时）：
   ```
   command = bash -c "ulimit -c 0; exec bash <原启动命令>"
   ```

3. **对已在跑的进程即时生效**（零重启零中断）：
   ```bash
   prlimit --core=0:0 --pid <node 进程 pid>
   ```

**验证（权威）**：
```bash
grep 'Max core file size' /proc/<pid>/limits   # 必须 = 0
```

**空转处置**（发现时）：`ps` 里出现 `apport -p<pid> … node` 且 ELAPSED>1h、目标 core 0 字节 → 直接 `kill <apport pid>`；清 `/var/lib/apport/coredump/` 与 `/var/crash/_usr_bin_node*`。

**回滚**：删掉脚本里的两行（`ulimit -c 0` 与注释）。

## 3. B · 防抢占（禁止 kill -9 抢端口）

**为什么**：本机原 `start-dsh.sh` 有「lsof 到谁占 3080 就 kill -9 谁再启动」的抢占逻辑。实测一次非托管第二实例（有人手动 `pnpm dsh web`）崩溃后，该逻辑会**瞬间打死在服实例**；kill -9 打断会话追加写还有 seq-gap 永久损坏会话日志的风险（有真实事故）。

**做法**：`start-dsh.sh` 删除抢占段，改为「端口被占 → 打印占用者 → exit 1」（由 supervisor 记 FATAL，不会杀任何人）：
```bash
if ss -lntp | grep -q ":${PORT} "; then
  echo "FATAL: port ${PORT} already in use by:" >&2
  ss -lntp | grep ":${PORT} " >&2
  exit 1
fi
```
本机范本：`scripts/start-dsh.sh`（本包已附，B 部分已就位）。

**注意**：DSH00X 并行实例脚本里已有的 `guard_port`（按 DSH_HOME 精确判定「本实例自己的残留监听者」才清理）判定安全，**保留不动**。

## 4. C · 05:00 空闲兜底回收

**为什么**：把「堆满→崩溃」改成「空闲时段 20 秒复位」。选 05:00 是因为夜间几乎无人在跑回合。

**工具**：`scripts/dsh-recycle.sh`（本包已附）
```bash
# 只体检不动作
bash dsh-recycle.sh --check [--program deepseek_harness --port 3080]
# 预演
bash dsh-recycle.sh --dry-run --program dsh001 --port 3081
# 强制（跳过空闲判据，慎用）
bash dsh-recycle.sh --force --program dsh002 --port 3082
```

**判据（双重，缺一不重启）**：
1. 实例 VmRSS ≥ 3 GB；
2. 60 秒采样内该实例**没有 fd 正在写 session.jsonl**（空闲判据；比看文件 mtime 准——多实例共享 sessions 目录）。

**crontab（本机实际配置，四实例）**：
```cron
0 5 * * * for spec in "deepseek_harness 3080" "dsh001 3081" "dsh002 3082" "dsh003 3083"; do set -- $spec; bash /<你的路径>/dsh-heap-watch/dsh-recycle.sh --program "$1" --port "$2" >> /<你的路径>/dsh-heap-watch/logs/recycle.log 2>&1; done
```
**注意：不要加 --force**，保留空闲判据避免误杀在跑回合。

**回滚**：`crontab -e` 删除该行。

## 5. 哨兵（每 5 分钟监控）

**工具**：`scripts/dsh-heap-watch.sh`（本包已附）
```bash
bash dsh-heap-watch.sh            # 人读输出，末行 DSH_HEAP_WATCH: OK/WARN/CRIT
bash dsh-heap-watch.sh --quiet    # 只打末行（适合 cron）
bash dsh-heap-watch.sh --json     # JSON 明细
```
退出码：0=OK（RSS<2GB）/ 1=WARN（>6GB）/ 2=CRIT（>10GB）。

**crontab**：
```cron
*/5 * * * * bash /<你的路径>/dsh-heap-watch/dsh-heap-watch.sh --quiet >> /<你的路径>/dsh-heap-watch/logs/heap-watch.log 2>&1
```

## 6. 堆上限（16384 MiB，配套项）

- supervisor conf 里 `NODE_OPTIONS="--max-old-space-size=16384"`（V8 真值 16432 MB；不设则 Node 22 默认仅 ~4144 MB 更容易 OOM；12288 余量太小、饥饿来得早）。
- **改配置必须走 `supervisorctl reread && supervisorctl update <program>`**——`restart` 沿用旧 env、`reload` 不生效。
- 现成工具：`scripts/set-heap-limit.sh`（本包已附）：`--check` 体检四实例；`16384 --program dsh002`；`16384 --all`；自动备份、自动校验 /proc environ。
- 参考 conf：`conf-samples/`（deepseek_harness.conf、dsh_parallel.conf，按目标机器改路径与环境变量）。

## 7. 使用纪律（贴在团队看板）

1. 一个实例只开 1 个「重会话」；会话日志 **>200 MB(zstd) 或 >30 万事件**就该开新会话。
2. 重活分到并行实例（3081/3082/3083），别全压主实例。
3. **禁止**手动 `pnpm dsh web` / nohup / setsid 起第二实例（B 已防抢占，但源头是纪律）。
4. 同一会话不要同时在两个实例里续写（共享 sessions 目录、append 无跨进程锁 → seq-gap 永久损坏）。
5. 看见哨兵 WARN（>6GB）就留意；CRIT（>10GB）立刻 `supervisorctl restart`。

## 8. 落地验收清单（逐项打勾）

- [ ] 四个启动脚本（或 conf command）均带 `ulimit -c 0`；`/proc/<pid>/limits` 的 Max core file size = 0
- [ ] start-dsh.sh 端口被占时 exit 1 而非 kill -9（`ss` 检测 + 打印占用者）
- [ ] crontab 含 05:00 回收行（无 --force）与 */5 哨兵行
- [ ] 哨兵跑通：`dsh-heap-watch.sh --quiet` 末行 OK
- [ ] 回收预演跑通：`dsh-recycle.sh --dry-run` 输出「将重启/不重启」且判据正确
- [ ] 堆上限 `NODE_OPTIONS=--max-old-space-size=16384` 经 reread+update 生效（/proc/<pid>/environ 核对）
- [ ] 四实例 TTFB 均毫秒级

## 9. 回滚总表

| 项 | 回滚 |
|---|---|
| A | 脚本删除 `ulimit -c 0` 两行 |
| B | 还原 start-dsh.sh 备份 |
| C | crontab 删回收行 |
| 哨兵 | crontab 删哨兵行 |
| 堆上限 | 还原 conf 备份后 `reread && update` |

## 10. 上游建议（源码级根治，转交 DSH 项目方）

1. session-controller：会话加载改「尾部窗口 + 历史分页」；非当前会话加 **LRU / 空闲 dropScope 逐出**；常驻会话数可配置上限。
2. core/session：事件追加从「每事件全量快照 + deepFreeze」改**增量/持久化数据结构**（分段 chunk + 不可变前缀共享），append O(n)→O(Δ)。
3. session-projection：`drive()` 按 seq 增量驱动，cell 缺失回填避免 `slice(0, seq)` 全数组拷贝。
4. `preparedSessionCacheSize` 默认值从 5 调低或文档明示内存含义。

**复核结论（2026-12-10）**：官方 0.2.2-alpha.2 上述机制均未修改，故本手册对 0.2.x 同样必要。

---

## 附件清单

| 文件 | 用途 |
|---|---|
| `scripts/start-dsh.sh` | A+B 范本（3080） |
| `scripts/start-DSH00X.sh` | A 范本（并行实例） |
| `scripts/dsh-heap-watch.sh` | 哨兵 |
| `scripts/dsh-recycle.sh` | 空闲回收 |
| `scripts/set-heap-limit.sh` | 堆上限工具 |
| `conf-samples/*.conf` | supervisor 参考（改路径/环境） |
| `02-根因排查文档.md` | 完整排查方法与证据链 |
| `03-事故复盘-R06.md` | 事故复盘报告 |
