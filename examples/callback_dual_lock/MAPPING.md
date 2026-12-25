# CallbackDualLock 模型映射表（`MAPPING.md`）

## 1. 变量与动作映射及双向锁序表

### 1.1 静态双向锁序枚举表

| 边方向 | 线程 / 入口 | 先持锁 | 调用目标 | 后取锁 | 是否成环 |
|---|---|---|---|---|---|
| `L_caller -> L_self` | `T1`：`Module::RegisterBuffer` | `modLock` | `Aggregator::RegisterBuffer` | `aggLock` | 缺陷版成环（ABBA） |
| `L_self -> L_callee`（缺陷版） | `T2`：`Aggregator::OnPacket` | `aggLock` | `ModuleCallback::ProcessFrame` | `modLock` | 缺陷版成环（ABBA） |
| `L_self -> L_callee`（修复版） | `T2`：`Aggregator::OnPacket` | （已释放 `aggLock`） | `ModuleCallback::ProcessFrame` | `modLock` | 无环 |

### 1.2 变量与动作 ↔ 代码示意及原子性假设

| 模型符号 | 含义 | 代码位置（示意） | 原子性假设 |
|---|---|---|---|
| `aggLock` | 聚合器/分发器内部互斥锁 | `Aggregator::mu_` | 非递归 `std::mutex` |
| `modLock` | 上游模块内部互斥锁 | `PipelineModule::mod_mu_` | 非递归 `std::mutex` |
| `T1_LockMod` / `T1_LockAgg` | 模块注册入口持 `modLock` 再调聚合器取 `aggLock` | `PipelineModule::Register()` → `Aggregator::Register()` | 逐步拆分，暴露交错窗 |
| `T2_LockAgg` / `T2_EnterCallback` | 聚合器事件入口持 `aggLock` 更新状态；修复版先解锁再回调 | `Aggregator::OnPacket()` → `callback_->ProcessFrame()` | 缺陷变异 `"HoldLockAcrossCallback"` 模拟持锁回调 |
| `T2_CbLockMod` | 回调函数获取模块锁 | `PipelineModule::ProcessFrame()` | 必须拿到 `modLock` 才算推进 |

## 2. 公平性假设清单

本模型检查 `NoLockInversion` 与默认开启的 `CHECK_DEADLOCK TRUE`，未引入 `WF_` / `SF_`。`Done` 仅在两线程均结束且双锁均空闲时自环。

## 3. 常量与环境故障动作 ↔ 单测

| 常量 / 动作 | 取值 / 行为 | 建议回归单测 |
|---|---|---|
| `T1` / `T2` 交错 | 注册线程与事件线程并发进入 | `test_register_and_callback_no_deadlock`（确定性屏障 + 超时断言） |

## 4. 物理缺口清单

- **解锁后并发读写共享容器**：若回调直接读聚合器内部容器而不做快照拷贝，解锁回调需配合锁内快照或独立数据面串行化保护（未覆盖）。
- **超过 2 个线程或额外下游锁**：若 `ProcessFrame` 再回调第三把锁，须扩展双向锁序枚举图（未覆盖）。
- **单类孤立建模陷阱**：仅建模 `Aggregator` 会漏检本 ABBA 环，须始终配合上游/下游双向锁序枚举。
