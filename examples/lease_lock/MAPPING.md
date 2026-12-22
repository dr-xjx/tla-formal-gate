# LeaseLock 模型映射表（`MAPPING.md`）

## 1. 变量与动作映射

| 模型符号 | 含义 | 典型代码位置（示意） | 原子性假设 |
|---|---|---|---|
| `holder` / `holderTok` | 锁服务端实现态当前记录的持锁者与 fencing token | `lock_server.release()` / `acquire()` 事务行 | 假设服务端单行 CAS / 事务原子更新 |
| `nextTok` | 服务端单调递增 token 发号器 | `lock_server.epoch++` | 假设重启不回退（见 §4 物理缺口） |
| `validOwner` / `ownerTok` | 独立逻辑租约参照（真值）：尚未过期且仍合法持锁的客户与代次 | 业务临界区逻辑租约契约 | 仅随 `Acquire` / `Expire` 演进；迟到 `DelayedRelease` 绝不改动它 |
| `inflight` | 租约过期后仍延迟在途的旧 `Release(client, tok)` 请求 | RPC / 网络重传队列 | 仅由 `Expire` 产生，每条旧释放请求最多投递一次 |
| `Acquire(c)` | 客户端在锁空闲时申请租约并拿到新 token | `acquire(client_id)` | 假设租约空闲判断与 token 写入原子完成 |
| `Expire` | 租约 TTL 到期，逻辑租约失效、服务端清锁，旧释放请求滞后在途 | TTL 定时器 + 客户端 GC 暂停 | 将壁钟过期抽象为非确定性事件 |
| `DelayedRelease(c, tok)` | 迟到的旧释放请求到达服务端 | `release(client_id, token)` | 正常路径校验 `holder == c && holderTok == tok`；**独立逻辑参照 `(validOwner, ownerTok)` 始终保持 `UNCHANGED`** |
| `Mutation = "BlindRelease"` | 模拟现网缺陷：释放时未校验持锁者与 token，直接清空锁 | 旧版 `release()` 无条件 `DELETE` | 对应 `NoForeignUnlock` 变异见证（异主旧释放） |
| `Mutation = "IgnoreTokenCheck"` | 模拟现网缺陷：仅校验 `holder == c`，漏校验代次 `holderTok == tok` | 缺 fencing token 校验的 `release()` | 对应 `NoForeignUnlock` 变异见证（同主重获后旧释放） |
| `Mutation = "NoTokenIncrement"` | 模拟现网缺陷：重新授锁时未递增 fencing token | `acquire()` 复用固定 epoch | 对应 `NoStaleTokenGrant` 变异见证 |

> **反弱规格说明**：本模型把独立逻辑租约参照 `(validOwner, ownerTok)` 与实现态锁状态 `(holder, holderTok)` 彻底分离，并让安全不变量 `NoForeignUnlock` 同时比对持有者与代次。即使在 `Mutation = "None"` 下直接删掉 `DelayedRelease` 中的任一实现守卫（异主删全部守卫，或同主仅删代次校验），逻辑参照仍保持当前有效租约不变，因而 `NoForeignUnlock` 会被精确打穿，不会发生“参照与实现一起变 `None` 导致前件变假”的假绿。

## 2. 公平性假设清单

本模型仅检查安全性不变量（`INVARIANT`），未引入 `WF_` / `SF_` 公平性假设，也不对 `Expire` 或网络延迟消息施加推进承诺。`Done` 仅在锁空闲、发号器达到 `MaxTok` 且 `inflight` 为空时允许自环，以保持 `CHECK_DEADLOCK TRUE` 有效。

## 3. 常量与环境故障动作 ↔ 单测

| 常量 / 故障动作 | 取值 / 行为 | 依据或建议回归单测 |
|---|---|---|
| `Clients` | `{"A", "B"}` | 两个竞争客户端足以覆盖「A 过期 → B 拿锁 → A 迟到释放」与「A 过期 → A 重获 → A 旧释放」交错 |
| `MaxTok` | `3` | 覆盖 `A(1) → B(2) → A(3)` 完整重获取链，同时保持状态空间极小 |
| `Expire` + `DelayedRelease` | 租约过期与旧请求乱序到达 | 建议代码单测：`test_stale_release_ignored_after_takeover`、`test_stale_release_same_owner_old_token` |

## 4. 物理缺口清单

- **服务端发号器持久化**：模型假设 `nextTok` 单调不回退；真实系统若发生进程重启且未持久化 epoch，需另行通过重启故障注入测试覆盖（未覆盖）。
- **重复释放消息 / 网络重放**：当前 `inflight` 为集合，每条 `<<client, tok>>` 投递一次后移除；若 RPC 存在无限重传，应结合服务端幂等性单测覆盖（未覆盖）。
- **壁钟 TTL 精度与客户端本地误写**：模型未建模客户端过期后绕过锁直接写下游存储的 fencing 校验，需由下游存储单测覆盖（未覆盖）。
- **并发度 > 2**：模型仅验证 2 个客户端；若释放路径存在依赖客户端 ID 的哈希冲突或分片路由，需补充代码级并发压测（未覆盖）。
