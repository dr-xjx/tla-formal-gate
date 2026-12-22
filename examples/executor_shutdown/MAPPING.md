# ExecutorShutdown 模型映射表（`MAPPING.md`）

## 1. 变量与动作映射

| 模型符号 | 含义 | 典型代码位置（示意） | 原子性假设 |
|---|---|---|---|
| `taskState` | 任务生命周期状态（`idle`/`queued`/`detached`/`running`/`done`/`canceled`/`dropped`/`canceling`） | 队列元素与 `TaskSlot::state` | `queued -> detached` 持队列互斥锁 `mu_` 原子摘队；`detached -> canceled` 在锁外逐个取消通知 |
| `waiting` | 调用方是否正阻塞在 `RunSync` 的条件变量 / `future::get()` 上 | `cv.wait(lk, [&]{ return done; })` | 与 `callerResult` 配套在取消通知时清除 |
| `shuttingDown` | 执行器是否已进入关闭流程 | `stopping_` 标志 | 持 `mu_` 置位后不再接受新任务 |
| `s1` | 第 1 个关闭调用者状态（`idle` / `detached` / `done`） | 首个 `Shutdown()` 调用 | 持锁摘队后进入 `detached`，锁外完成取消通知后进入 `done` |
| `s2` | 第 2 个并发关闭调用者状态（`idle` / `done`） | 第二个并发 `Shutdown()` 调用 | 正常路径须等待在途取消通知结束（`cancel_done_` / `taskState # "detached"`）才返回 `done` |
| `everDetached` | 独立观测：`Shutdown1Detach` 是否已摘走过 `queued` 任务 | 协议级历史观察量 | 仅在摘队时置 `TRUE`，不入锁实现 |
| `cancelDelivered` | 独立观测：被摘队任务的取消结果是否已真正送达并唤醒等待方 | 协议级交付观察量 | 仅在正常 `Shutdown1Notify` 清除 `waiting` 后置 `TRUE`；`ShutdownReturnsAfterCancel` 据此断言，避免与 `Shutdown2Return` 守卫同义反复 |
| `callerResult` | 调用方最终收到的结果（`none`/`done`/`canceled`） | `std::promise` / 返回码槽位 | 单次写入，写完必触发通知 |
| `workerStopped` | 工作线程是否已退出主循环 | worker 循环结束标志 | 仅在空闲、已完成或取消后退出 |
| `SubmitSync` | 调用方在未关闭时投递任务并阻塞等待 | `RunSync(fn)` 入队段 | 假设检查 `~stopping_` 与入队持同一锁 |
| `WorkerTake` / `WorkerFinish` | 工作线程取走 `queued` 任务、执行完毕并唤醒调用方 | worker 主循环出队与回调完成 | 假设任务本身在有限时间内返回（见 §4） |
| `Shutdown1Detach` | 第 1 阶段（持 `mu_`）：置 `stopping_` 并摘走队列中任务 | `Shutdown()` 加锁摘队段 | 摘队后队列已空，但锁外通知尚未执行 |
| `Shutdown1Notify` | 第 2 阶段（锁外）：逐个执行取消并唤醒等待方 | `for (auto& t : dropped) t.CancelAndNotify()` | 正常路径写 `canceled`、清 `waiting` 并置 `s1 = "done"` |
| `Shutdown2Return` | 第 2 个并发关闭调用者在 `stopping_` 置位后试图返回 | 并发 `Shutdown()` 返回路径 | 正常路径等待 `taskState # "detached"`（即第 1 阶段摘队的任务已完成取消通知） |
| `Mutation = "DropQueuedOnShutdown"` | 缺陷分支：摘队时直接丢弃 queued 任务且不通知等待方 | `queue_.clear()` 无 cancel/notify | 对应 `INVARIANT:NoLostWaiter` 变异见证 |
| `Mutation = "SecondShutdownRaces"` | 缺陷分支：第 2 个并发关闭者仅持 `mu_` 见队列空即提前返回 | 缺少 `cancel_done_` 同步或 `shutdown_mu_` 串行化 | 对应 `INVARIANT:ShutdownReturnsAfterCancel` 变异见证 |
| `Mutation = "ForgetNotifyOnCancel"` | `FaultForgetNotifyOnCancel`：写 `callerResult="canceled"` 并置 `canceling` 停线程，但忘记 `notify`/清 `waiting` | 漏调 `cv.notify_all()` | 对应 `PROPERTY:CallerAlwaysCompletes` 变异见证；`WaitingStutter` 独立于 `Mutation`，覆盖任意「worker 已退出但等待方仍阻塞」的终态 |

## 2. 公平性假设清单

- `WF_vars(WorkerTake)`：只要队列中有 `queued` 任务且工作线程未停止，调度器最终会执行取任务动作。
- `WF_vars(WorkerFinish)`：只要有 `running` 任务且工作线程未停止，该任务最终会完成并唤醒调用方。
- `WF_vars(Shutdown1Notify)`：第 1 个关闭者完成锁内摘队后，最终会继续执行锁外取消通知循环（不假设 OS 永远挂起该线程）。
- `WF_vars(WorkerStopAfterDone)`：关闭期间正在执行的任务完成后，工作线程最终会退出。
- **未施加公平性的动作**：不对 `Shutdown1Detach`、`Shutdown2Return` 或任何故障分支施加公平性。`Done` 仅在 `~waiting`、`s1 \in {"idle", "done"}` 且任务处于终态（`done`/`canceled` 或关闭时空闲）时允许自环。

## 3. 常量与环境故障动作 ↔ 单测

| 常量 / 动作 | 取值 / 行为 | 建议代码级回归单测 |
|---|---|---|
| `Mutation = "None"` | 持锁摘队 + 锁外取消通知 + 并发关闭等待取消完成 | `test_shutdown_cancels_queued_sync_task` |
| `Shutdown1Detach` → `Shutdown2Return` → `Shutdown1Notify` | 精确停在摘队完成、锁外通知未完成窗口 | `test_concurrent_shutdown_waits_for_cancel_notify`（用 barrier 卡在 `CancelAndNotify` 之前，确认第二个 `Shutdown()` 未提前返回） |
| `Shutdown1Detach` 并发 `SubmitSync` | 在入队后、worker 取走前触发关闭 | `test_run_sync_vs_shutdown_no_hang` |
| `WorkerTake` + `Shutdown1Detach` | 在 `running` 期间触发关闭 | `test_shutdown_waits_running_task_then_returns` |

## 4. 物理缺口清单

- **多任务并发与多生产者**：当前模型仅建模 1 个同步任务槽位；多调用方竞争同一队列时，应补充队列容量、唤醒 `notify_all()` vs `notify_one()` 以及虚假唤醒的代码单测（未覆盖）。
- **用户回调永不返回 / 阻塞**：`WF_vars(WorkerFinish)` 假设任务本体会在有限时间内结束；若任务内部自身死锁或无限循环，本模型不覆盖（未覆盖）。
- **`running` 任务 `join()` 与对象析构顺序**：模型仅验证摘队取消通知窗口与第二关闭者的同步，未建模 `running` 态线程 `join()` 完成及执行器析构时的悬挂引用与 use-after-free，需配合 ASan/TSan 与析构单测覆盖（未覆盖）。
- **壁钟超时与取消竞态**：若 `RunSync` 支持带超时等待，需单独覆盖超时返回与迟到 `notify` 的竞态（未覆盖）。
