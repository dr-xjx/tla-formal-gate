# ExecutorShutdown 模型映射表（`MAPPING.md`）

## 1. 变量与动作映射

| 模型符号 | 含义 | 典型代码位置（示意） | 原子性假设 |
|---|---|---|---|
| `taskState` | 任务生命周期状态（`idle`/`queued`/`running`/`done`/`canceled`/`dropped`/`canceling`） | 队列元素与 `TaskSlot::state` | 假设持互斥锁下读取与迁移原子完成 |
| `waiting` | 调用方是否正阻塞在 `RunSync` 的条件变量 / `future::get()` 上 | `cv.wait(lk, [&]{ return done; })` | 与 `callerResult` 在同一互斥锁下更新 |
| `shuttingDown` | 执行器是否已进入关闭流程 | `stopping_` 标志 | 假设置位后不再接受新任务 |
| `callerResult` | 调用方最终收到的结果（`none`/`done`/`canceled`） | `std::promise` / 返回码槽位 | 单次写入，写完必触发通知 |
| `workerStopped` | 工作线程是否已退出主循环 | worker 循环结束标志 | 仅在空闲、已完成或取消后退出 |
| `SubmitSync` | 调用方在未关闭时投递任务并阻塞等待 | `RunSync(fn)` 入队段 | 假设检查 `~stopping_` 与入队持同一锁 |
| `WorkerTake` / `WorkerFinish` | 工作线程取走 queued 任务、执行完毕并唤醒调用方 | worker 主循环出队与回调完成 | 假设任务本身会有限时间内返回（见 §4） |
| `Shutdown` | 关闭请求并发到来 | `Shutdown()` 停止与清理队列段 | 正常路径（`Mutation = "None"`）在丢弃 queued 任务时同步标记 `canceled` 并唤醒调用方 |
| `Mutation = "DropQueuedOnShutdown"` | 缺陷分支：关闭时清空 queued 队列却未通知等待方 | `queue_.clear()` 无 cancel/notify | 对应 `INVARIANT:NoLostWaiter` 变异见证 |
| `Mutation = "ForgetNotifyOnCancel"` | 缺陷分支：标记取消态并停线程，但忘记 `notify`/清 `waiting` | 漏调 `promise.set_value()` 或 `cv.notify_all()` | 对应 `PROPERTY:CallerAlwaysCompletes` 变异见证 |

## 2. 公平性假设清单

- `WF_vars(WorkerTake)`：只要队列中有 `queued` 任务且工作线程未停止，调度器最终会执行取任务动作。
- `WF_vars(WorkerFinish)`：只要有 `running` 任务且工作线程未停止，该任务最终会完成并唤醒调用方。
- `WF_vars(WorkerStopAfterDone)`：关闭期间正在执行的任务完成后，工作线程最终会退出。
- **未施加公平性的动作**：不对 `Shutdown` 或任何故障分支施加公平性。`Done` 仅在 `!waiting` 且任务已处于终态（`done`/`canceled` 或关闭时空闲）时允许自环。

## 3. 常量与环境故障动作 ↔ 单测

| 常量 / 动作 | 取值 / 行为 | 建议代码级回归单测 |
|---|---|---|
| `Mutation = "None"` | cancel-on-drop 修复版 | `test_shutdown_cancels_queued_sync_task`（关闭时同步等待方立刻收到取消错误并返回） |
| `Shutdown` 并发 `SubmitSync` | 在入队后、worker 取走前触发关闭 | `test_run_sync_vs_shutdown_no_hang`（用 barrier/latches 精确卡住 `queued` 窗口，先红后绿） |
| `WorkerTake` + `Shutdown` | 在 `running` 期间触发关闭 | `test_shutdown_waits_running_task_then_returns`（running 任务正常完成后返回 `done`） |

## 4. 物理缺口清单

- **多任务并发与多生产者**：当前模型仅建模 1 个同步任务槽位；多调用方竞争同一队列时，应补充队列容量、唤醒 `notify_all()` vs `notify_one()` 以及虚假唤醒的代码单测（未覆盖）。
- **用户回调永不返回 / 阻塞**：`WF_vars(WorkerFinish)` 假设任务本体会在有限时间内结束；若任务内部自身死锁或无限循环，本模型不覆盖（未覆盖）。
- **线程 `join()` 与对象析构顺序**：模型未建模调用方与执行器析构时的悬挂引用与 use-after-free，需配合 ASan/TSan 与析构单测覆盖（未覆盖）。
- **壁钟超时与取消竞态**：若 `RunSync` 支持带超时等待，需单独覆盖超时返回与迟到 `notify` 的竞态（未覆盖）。
