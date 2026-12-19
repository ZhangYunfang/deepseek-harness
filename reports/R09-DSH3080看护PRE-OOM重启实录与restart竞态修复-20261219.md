# R09 · DSH 3080 看护 PRE-OOM 重启实录与 restart 竞态修复（2026-12-19）

> 一句话结论：2026-12-19 19:45 的「会话被杀死」是**看护 v3（dsh-guard.sh）按设计执行的 PRE-OOM 保护性重启**（RSS 15143MB ≥ 15000MB 阈值），不是崩溃、不是误杀；事件后实例 1.5s 内自愈。另修复了 restart 与「端口被占即退出」守卫之间的良性竞态（第一次 spawn exit 1 的日志噪音）。

## 1. 问题情况

- 时间：2026-12-19 19:45:02，`deepseek_harness`(3080) 被 SIGTERM 停掉并重启，用户正在 3080 上跑的会话回合被打断，报「The tool call was interrupted after it was recorded, but no result was durably recorded」。
- 影响面：仅 3080 实例；被打断的调用是 Backtesting_WorkSpace `session-9cb4420a`（turn 190 step 28）的**只读** `sed -n '266,372p' config/decisions.yaml`，其 `tool/result` 已完整落盘，进程死在 step 29 模型推理开始处。会话日志无丢失、无 seq gap。
- 重启过程小插曲：19:45:02.304 第一次 spawn（pid 2940319）112ms 后 exit 1，19:45:03.875 supervisor 自动重试 spawn 成功（pid 2944492）。

## 2. 证据链

| 时间 | 证据 | 来源 |
|---|---|---|
| 19:20~19:45 | 3080 RSS 13987→15143MB，TTFB 0.469→2.147s（GC 饥饿前兆） | `dsh-heap-watch/logs/guard.log` |
| 19:45:02 | `PRE-OOM：RSS 15143MB ≥ 15000MB` → `ACTION restart deepseek_harness` | `dsh-heap-watch/logs/guard.log` |
| 19:45:02.298 | `waiting for deepseek_harness to stop` → `stopped (terminated by SIGTERM)` → `spawned pid 2940319` | `/var/log/supervisord.log;` |
| 19:45:02.416 | `exited: deepseek_harness (exit status 1; not expected)` | `/var/log/supervisord.log;` |
| 19:45:03.875 | `spawned pid 2944492`（成功） | `/var/log/supervisord.log;` |
| 19:50~20:05 | RSS 回落到 9741→10021MB，TTFB 0.001s，四实例 RUNNING | `dsh-heap-watch/logs/guard.log` |

- 看护动作触发链：cron `*/5` → `dsh-guard.sh`（19:45:00）→ 判 PRE-OOM → `supervisorctl restart`。
- exit 1 归因：`scripts/start-dsh.sh` 端口守卫（2026-12-10 R06 根治 B「端口被占即 exit 1」）在 stop 后 6ms 就被 supervisor spawn，旧 node 尚在优雅退出（端口未释放）→ 误判被占 exit 1 → supervisor 自动重试 1.5s 后成功。属良性竞态，无实际危害。

## 3. 根本原因

1. **直接原因**：看护 v3 的设计内保护动作——3080 堆逼近上限（15143MB / 上限 16432MB，92%），主动重启换取「20 秒复位」而不是「OOM 崩溃 + apport 冻结 12 小时」（R07/R08 已定论的选择）。
2. **深层原因**：DSH 会话常驻无逐出（session-controller resident Map，R01/R05/R06 定论），3080 上 Backtesting 大会话（75MB zstd / turn 190+）在跑，19:20→19:45 间 25 分钟堆涨 1.2GB。
3. **次要缺陷**：restart 竞态导致第一次 spawn 失败（本次由 supervisor 自动重试兜底）。

## 4. 解决方案

**临时止损（已自愈，无需动作）**
- 四实例均 RUNNING，3080 TTFB 恢复 ms 级；被打断的调用为只读且结果已落盘，会话已在新进程中恢复续写，无需重试。

**根治（本次已执行）**
- 修复 `scripts/start-dsh.sh` 端口守卫竞态：检测到占用后先等待最长 6s（每 0.5s 复查），窗口内释放则直接启动；超时仍占用才 exit 1。防抢占语义不变，restart 场景不再产生第一次 spawn 失败。
- 改动文件：`/home/ders/Developer/DeepseekHarness/deepseek-harness-dsh-v0.1.2-alpha.2/scripts/start-dsh.sh`（harness 检出，下次 3080 重启自动生效，无需立即重启打断在跑回合）。
- 隔离验证三场景（临时端口 31999，`/tmp/test-start-dsh.sh`）：
  - A 无占用 → 立即放行 rc=0；
  - B 持续占用 → 6.7s 后 FATAL exit 1（防抢占保留）；
  - C 占用 1s 后释放 → 1.2s 内放行 rc=0（竞态修复生效）。
- 回滚：把守卫段恢复为旧「被占即 exit 1」三行即可。

**治理建议（未执行，待用户决定）**
- 3080 当前是唯一「重」实例（RSS 10G，涨速约 56MB/min ⇒ 约 7 小时后再触发 PRE-OOM 重启），3081/3082/3083 各仅 1.2G 空载。建议按纪律 R：重会话（如 Backtesting 大会话）迁到 3081/3082/3083，3080 保持轻量（≤1.5GB、零重会话）。
- 若接受「每约 7 小时被看护重启一次」的节奏，可不迁移；但每次重启都会打断 3080 上正在跑的回合。

## 5. 解决结果

- 事件已自愈：19:45:03 起 3080 恢复服务，无会话数据丢失。
- 竞态修复已验证并落地（三场景测试通过），下次 restart 生效。
- 看护 v3 防线正常工作（PRE-OOM 判定准确、动作及时），R08 落地效果得到实战验证。
