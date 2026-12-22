# 示例：租约锁防旧释放误解锁（`LeaseLock`）

这是一个最常见的并发/分布式 Bug 演示：

1. 客户端 A 拿到租约（`token = 1`），随后发生 GC 暂停或网络抖动；
2. 服务端租约过期，把锁重新分配给客户端 B（`token = 2`）或客户端 A 自己（重获 `token = 2`）；
3. 客户端 A 苏醒，发来一条迟到的 `Release(A, 1)`：
   - 如果服务端直接清空锁而不校验持锁者与 `token`（`Mutation = "BlindRelease"`），客户端 B 正在持有的有效锁会被误释放；
   - 如果服务端只校验 `holder == client` 而漏校验 `token`（`Mutation = "IgnoreTokenCheck"`），同主 A 重获的新租约会被旧释放误解锁；
   - 如果服务端重新发锁时忘记递增 `token`（`Mutation = "NoTokenIncrement"`），即使双字段都校验也无法区分旧释放和新租约。

## 反弱规格设计要点

- **独立逻辑参照**：`validOwner` / `ownerTok` 仅由 `Acquire` 和 `Expire` 更新，在迟到释放 `DelayedRelease` 中始终保持不变；
- **双字段断言**：`NoForeignUnlock == validOwner # "None" => (holder = validOwner /\ holderTok = ownerTok)`；
- 因此，在 `Mutation = "None"` 下执行删守卫回归探针（删全部释放守卫，或仅删代次校验）时，`NoForeignUnlock` 均会被精确违反。

## 30 秒运行

在技能根目录下执行：

```bash
bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla
```

预期输出 `PASS`（退出码 `0`）：

- 主运行（`Mutation = "None"`）：在有限域 `Clients = {"A", "B"}`、`MaxTok = 3` 下穷举全部可达状态，两个安全不变量（`NoForeignUnlock`、`NoStaleTokenGrant`）均未发现反例；
- 变异见证（`witness=3/3 CAUGHT`）：`"BlindRelease"` 与 `"IgnoreTokenCheck"` 精确触发 `NoForeignUnlock` 违例，`"NoTokenIncrement"` 精确触发 `NoStaleTokenGrant` 违例；
- 可达性（`reach=2/2`）：`StaleReleaseDropped`（迟到释放到达并被安全丢弃）与 `ReacquiredAfterExpiry`（过期后再次拿锁）在正常执行中确实可达。

如果想先体验探索模式（如目录存在 `.gate` 仍会校验其语法，但跳过变异见证与可达性运行）：

```bash
bash scripts/check_tla.sh --explore examples/lease_lock/LeaseLock.tla
```

预期输出 `EXPLORED`（退出码 `4`）。
