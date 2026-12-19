# 示例：租约锁防旧释放误解锁（`LeaseLock`）

这是一个最常见的并发/分布式 Bug 演示：

1. 客户端 A 拿到租约（`token = 1`），随后发生 GC 暂停或网络抖动；
2. 服务端租约过期，把锁分配给了客户端 B（`token = 2`）；
3. 客户端 A 苏醒，发来一条迟到的 `Release(A, 1)`：
   - 如果服务端直接清空锁而不校验持锁者与 `token`（模型里的 `Mutation = "BlindRelease"`），客户端 B 正在持有的有效锁会被误释放；
   - 如果服务端重新发锁时忘记递增 `token`（`Mutation = "NoTokenIncrement"`），即使校验了 `holder == client && holderTok == token`，也无法区分旧释放和新租约。

## 30 秒运行

在技能根目录下执行：

```bash
bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla
```

预期输出 `PASS`（退出码 `0`）：

- 主运行（`Mutation = "None"`）：在有限域 `Clients = {"A", "B"}`、`MaxTok = 3` 下穷举全部可达状态，两个安全不变量（`NoForeignUnlock`、`NoStaleTokenGrant`）均未发现反例；
- 变异见证（`witness=2/2 CAUGHT`）：`"BlindRelease"` 精确触发 `NoForeignUnlock` 违例，`"NoTokenIncrement"` 精确触发 `NoStaleTokenGrant` 违例，证明不变量并非空洞恒真；
- 可达性（`reach=2/2`）：`StaleReleaseDropped`（迟到释放到达并被安全丢弃）与 `ReacquiredAfterExpiry`（过期后再次拿锁）在正常执行中确实可达。

如果想先体验探索模式（不读取 `.gate`）：

```bash
bash scripts/check_tla.sh --explore examples/lease_lock/LeaseLock.tla
```

预期输出 `EXPLORED`（退出码 `4`）。
