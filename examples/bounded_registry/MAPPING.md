# BoundedRegistry 模型映射表（`MAPPING.md`）

## 1. 变量与动作映射及容量契约

### 1.1 容量契约表（通用示意）

| 资源 / API | 默认容量 `C` | 上层峰值 `N` | 出处（示例） | 溢出后果 |
|---|---|---|---|---|
| 外部 2D / 句柄注册上下文 | `DefaultSlots = 2`（压缩压力值，`C < \|Objects\|`） | `Cardinality(Objects) = 3`（常驻 + 临时） | `sdk_context.h:DEFAULT_MAX_SLOTS`（示意） | 超过 `C` 的注册返回资源不足错误，热路径叠图/合成静默失败 |

> 说明：本官方示例采用最小域 `Objects = {"o1", "o2", "o3"}` 与 `DefaultSlots = 2`，严格保持压力方向 **`DefaultSlots < Cardinality(Objects)`**，防止状态压缩抹掉配额溢出。

### 1.2 变量与动作 ↔ 代码示意及原子性假设

| 模型符号 | 含义 | 代码位置（示意） | 原子性假设 |
|---|---|---|---|
| `ctxState` / `cap` | 上下文状态与实际配置槽位上限 | `Context::Init(attr)` | 初始化单次完成 |
| `registered` | 缓存中当前占槽的句柄集合 | `Cache::registered_map_` | 单锁保护，原子更新 |
| `deferred` | 异常等待未完成而暂缓反注册的集合 | `Cache::defer_on_timeout()` | 标记后延迟至析构清理 |
| `ownerFreed[o]` | 对象宿主是否已释放底层对象 `o` | `PoolClient::~PoolClient()` | 宿主释放单步原子化 |
| `uafUnreg[o]` | 独立观察点：析构时是否对已释放对象执行反注册 | `Cache::~Cache()` | 正常与变异分支共享同一观测表达式 |
| `InitContext` | 创建外部上下文；变异 `"IgnoreCapacityDefault"` 模拟传 `NULL` 使用小默认值 | `CreateContext(nullptr)` vs `CreateContext(&attr)` | 无回退中止 |
| `RegisterObj(o)` | 尝试注册对象 `o`；槽满置 `opAttempted = TRUE, opFailed = TRUE`（本示例 `NoSilentFullFailure` 精准检查注册槽满失败，不外推为后续业务持续失败） | `Cache::Register(o)` | 忽略返回值时业务继续运行 |
| `RunCompose` | 仅在全部必需对象均已注册时推进成功观察 `opSucceeded = TRUE`（职责收窄为正常成功路径可达性 `ReachedComposeOk`） | `Cache::Compose()` | 未覆盖缺注册后的多帧持续失败与降级策略 |
| `OwnerFree(o)` | 宿主释放 `o`；修复版先同步反注册，变异 `"OwnerFreesBeforeUnreg"` 直接释放 | `Module::DeInit()` / `~PoolClient()` | 枚举宿主先释放 vs 缓存先析构 |
| `CacheDestroy` | 缓存析构并反注册全部滞留条目，若 `ownerFreed[o]` 为真置 `uafUnreg[o]` | `Cache::~Cache()` | 共享独立观察逻辑 |

> 说明：`WithinConfiguredCap` 由 `RegisterObj` 构造性维护（正常与变异共享同一守卫），在 `.gate` 中作为辅助不变量标 `UNWITNESSED`。

## 2. 公平性假设清单

本模型仅检查安全性不变量（`NoSilentFullFailure`、`NoOpAfterOwnerFree`、`WithinConfiguredCap`），未引入 `WF_` / `SF_`。`Done` 仅在 `cacheDestroyed` 且全部对象已由宿主释放后允许自环，保持 `CHECK_DEADLOCK TRUE`。

## 3. 常量与环境故障动作 ↔ 单测

| 常量 / 故障动作 | 取值 / 行为 | 建议回归单测 |
|---|---|---|
| `Objects` / `DefaultSlots` | 3 个对象 vs 2 个默认槽位 | `test_init_rejects_insufficient_default_quota` |
| `DeferCleanup` + `OwnerFree` | 异常延迟清理后宿主提前释放 | `test_sync_unregister_before_owner_free` |

## 4. 物理缺口清单

- **真实 SDK 槽位上界与驱动内部引用计数**：本示例为通用最小模型；落地具体工程时须回查目标头文件确认真实 `C` 与合法范围（查不明标 `UNKNOWN_QUOTA`）（未覆盖）。
- **C++ 内存序与真实 UAF 崩溃**：TLC 仅检测离散生命周期顺序违例，真实内存损坏另交 ASan/TSan 验证（未覆盖）。
- **LRU 淘汰与并发度 > 3**：本示例示范按峰值配足容量与宿主同步反注册；采用 LRU 策略时须另行建模在途引用保护（未覆盖）。
