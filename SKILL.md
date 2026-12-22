---
name: tla-formal-gate
description: "Use when designing, debugging, or verifying high-risk concurrent/distributed logic, locks, condition variables, fencing tokens, state machines, protocols, retries/reordering/duplicates, cross-frame caches, arbitration/permission matrices, or lifecycle stop/restart races using TLA+/TLC with anti-forgery auditing (scripts/check_tla.sh). Do NOT use for pure floating-point math, CPU/GPU microbenchmarks, hardware timing, simple CRUD, or straightforward finite-domain pure functions better covered by differential/property-based tests."
---

# TLA+ / TLC 形式化验证门禁（`tla-formal-gate`）

本 Skill 提供**防造假、可移植、零依赖容器**的 TLA+/TLC 验证闭环，解决两个核心问题：
1. **防止滥用**：用 Q1~Q4 分界线先判断是否值得建模型；
2. **防止造假**：用 `scripts/check_tla.sh` 审计受限子集、`.cfg`、`.gate` 变异见证、前件可达性与 TLC `-tool` 原始协议帧，杜绝空初态、恒真不变量、虚假公平性或伪造输出。

## 1. Q1~Q4 评估与选路（反滥用）

| 问题 | 判断标准 |
|---|---|
| **Q1 可规约** | 能否写出输入域、前提、不变量 / 等价关系 / 时序命题与推翻结论的反例观察？ |
| **Q2 抽象忠实** | 缺陷是否在离散逻辑（交错、边界、重入、乱序、遗漏分支）？小域内风险路径是否仍可达？假设能否逐条登记？ |
| **Q3 漏错损失** | 是否高代价、难复现、跨规则耦合或人工走查不可靠？（两个参与方也会死锁，几千输入也可能一循环跑完。） |
| **Q4 工具净增益** | TLC 比差分单测、性质测试（PBT）或 TSan 多给出什么证据？ |

| 场景 | 首选工具 |
|---|---|
| 已有实现的简单有限域纯函数 / 两版等价 | 差分穷举单测 |
| 已有实现、输入域较大且判据清晰 | 性质测试（PBT）+ 缩例 |
| 规格先于代码 / 新协议、租约、锁机、握手 | **TLC** |
| 并发交错、条件变量、关闭竞态、故障（Crash/Timeout/Drop/Dup/Reorder）、重试 | **TLC** |
| 时序活性与公平性（`<>`、`~>`） | **TLC** |
| 多维权限门禁 / 仲裁矩阵需独立第二份规约 | **TLC** |
| 高风险离散协议 / 跨帧缓存 / 生命周期缺陷回归 | **TLC** + 代码级故障注入单测 |
| 浮点误差、性能微基准、硬件时序、UB / 析构序、视觉排布 | 微基准、TSan/ASan、性能剖析、走查 |
| 任意规模无界结论 / 简单 CRUD / 文案样式 | 归纳证明（TLAPS）/ 普通单测（**不用** TLA+） |

## 2. 预算与熔断红线

| 控制项 | 上限 / 规则 |
|---|---|
| 评估 / 首轮 / 累计 | Q1~Q4 ≤ 5 分钟；首轮建模 ≤ 10 分钟；单任务累计 ≤ 45 分钟 |
| 模型物理预算 | ≤ 2 个模型；单 `.tla` ≤ 250 行、≤ 16384 B、单行 ≤ 300 B；`.cfg` ≤ 60 行（≤ 16384 B）；`.gate` ≤ 40 行（≤ 16384 B） |
| 单次超时 | SANY 60 秒；TLC 默认 `--timeout 120`（最大 `600` 秒） |
| **熔断 1：真反例** | 按 §3 模式闭环处理并保留反例轨迹；**严禁**走超时降级抹除反例 |
| **熔断 2：状态爆炸与超时分级** | **仅当主 TLC 搜索（`stage=tlc_main`）在 `2185:0` 后、`2193`/`2186` 前确有真实搜索进展帧（`2269`/`2190`/`2200`，不含 `2199` 最终统计）、无任何闭合或未闭合违例/错误/警告/配对错/完成收尾帧信号时**，才判 `TIMEOUT_BUDGET`（CLI `rc=3`），先收缩常量域、核查 JSON `progress_hint` 后再评估降级。`SANY_TIMEOUT`、`TLC_STARTUP_TIMEOUT`（空输出/仅启动无进展）、`TLC_FINISH_TIMEOUT`（已见 `2193`/`2199`/`2186` 后收尾超时）、`tlc_witness`/`tlc_reach` 子运行超时（即使已见完整 `2110` 帧也不计数）及超时前已见错误帧/残帧（均判 `FAIL`/`rc=1`）严禁降级。 |
| **设计变更重跑** | 协议、状态机或规则改动后必须同步更新模型并重跑 `scripts/check_tla.sh` |

## 3. 闭环流程（含反弱规格与双执行模式）

> **隔离红线**：临时 `.tla`/`.cfg`/`.gate`/`MAPPING.md` 一律放仓外或被忽略目录，**严禁提交进业务仓库生产 PR/MR**。

**建模 3 步速查**（详见 `references/modeling-guide.md`）：① **性质采摘**（坏事 `INVARIANT` / 好事 `PROPERTY` / 仅正常推进加 `WF_`）；② **状态压缩**（2 线程/2 槽/2 轮、剥离业务 payload、有限界）；③ **反例分诊**（真代码 Bug / 漏建代码守卫假阳性 / 性质写太强，严禁删真实并发路径凑绿）。

1. **工具链检查**：缺失时执行 `bash scripts/install_toolchain.sh`（支持 `--offline --dist-dir` / `--use-system-java` / `TLA_JAR` / `TLA_HOME`）。
2. **忠实建模并先跑 `--explore` 抓真 Bug**：先描述**当前代码/设计**的真实离散逻辑，跑 `bash scripts/check_tla.sh --explore <Model>.tla`（期望 `EXPLORED`/`rc=4`，或抓出 `VIOLATION_*`/`DEADLOCK`）。
3. **抓到真实 Bug 时（按执行模式分流）**：
   - **纯只读审计 / 扫描模式**：不修改业务代码；交付最小反例轨迹、逐行源码映射 `file:line` 与最小修法建议。
   - **开发 / 修复模式**：按反例交错步骤先写目标语言（C++/Python/Go/Rust 等）的**最小失败回归单测（跑红复现）** → 修业务代码（跑绿）→ 在模型保留 `Mutation = "CurrentCodeBug"` vs `"None"` 重跑 `check_tla.sh` 双证 `PASS`（`rc=0`）。
4. **未发现反例时（防空洞与反弱规格）**：
   - **反 Bug-Flag 弱规格（同时适用于修复后验收与新设计）**：严禁编写仅由变异分支写标志位、在 `Mutation="None"` 下恒真的弱不变量；核心安全/活性谓词须依赖正常与错误路径**共享的独立逻辑参照/观察点**（独立于被测实现守卫，多持有者 pin/关闭路径须逐对象观测，抽象简化禁无条件短路致安全目标空洞；示例见 `examples/lease_lock/`）。
   - **删守卫回归探针**：交付与独立复核前，须在隔离副本、`Mutation="None"` 下仅删一处真实实现守卫（保持观察点、断言、初态与公平性不变），核实**精确命中目标性质违例**；语法错、超时、无关死锁或仅 `REACH` 失败均不算命中。
   - 为每条缺陷假设构造 `Mutation`，在 `.gate` 为每个 `INVARIANT`/`PROPERTY` 写 `WITNESS`（极少数辅助不变量确无变异写 `UNWITNESSED`）；高危验收模型必须提供至少 1 条关键风险前件 `REACH`（脚本兼容既有 0-REACH 用例输出 `reach=NA`）。
5. **写四节 `MAPPING.md`**：① 变量与动作 ↔ 代码 `file:line` 及原子性假设；② 公平性 `WF_`/`SF_` 推进者与实现依据（禁对故障加公平）；③ 常量与故障动作 ↔ 回归单测；④ 物理缺口清单（壁钟、内存序、ABI、TOCTOU、信号/并发度上限，逐条标覆盖或「未覆盖」）。
6. **固定结论措辞**：
   > 「在本次参数 `<常量取值>`、假设 `<清单>` 与检查目标 `<目标名>` 下，探索 `<D>` 个不同状态未发现反例」（时序目标附公平性列表）。
   > `check_tla.sh` `PASS`（`rc=0`）是门禁通过的**必要条件**而非充分证明，仍需对照 `MAPPING.md`、独立删守卫探针与代码故障注入单测复核。

## 4. 常用命令与运行时特性（相对本 Skill 目录）

```bash
bash scripts/check_tla.sh --version
bash scripts/install_toolchain.sh                          # 支持 --dry-run / --use-system-java / --dist-dir
bash scripts/check_tla.sh --explore <Model>.tla            # 无 .gate 时预探，返回 EXPLORED (rc=4)
bash scripts/check_tla.sh --json out.json --out-dir ./ev <Model>.tla
TLA_JAR=/path/to/tla2tools.jar bash scripts/check_tla.sh <Model>.tla  # 仍强制校验锁定 SHA-256
bash scripts/check_tla.sh --selftest                       # 回归自检（含 73 例基准 + v1.1 新增检查）
```

- **防覆盖留证与安全原子 JSON**：每次运行分配不可复用 `<out_dir>/<run_id>/<mod>-<idx>/` 子目录（模型子目录只放各轮证据；**仅正式或探索运行，或 `--selftest` 显式传 `--json` 时**将权威 JSON 原子写入运行根目录 `<run_out_dir>/check_tla.json`）。`--json` 路径先核验非空、非软链/目录、不与输入或 `--out-dir` 重合、非历史自指权威 `check_tla.json` 且非无关既存文件（否则 `rc=2` 拒删）；仅对可写且通过校验的路径同目录原子 `os.replace` 发布（早退或不可写时返回 `rc=2` 并向 stderr 告警旧文件不属于本轮，消费端须同时核退出码与运行 ID）。
- **并发隔离**：每次运行创建私有 `java_tmp` 并以 `-Djava.io.tmpdir` 隔离，多进程并发无 `/tmp` 缓存冲突。
- **超时预扫与进度透出**：TLC 超时前先逐行扫描 `-tool` 协议帧；闭合违例/未闭合错误帧头/配对错/完成收尾帧（`2193`/`2199`/`2186`）/空输出/无搜索进展超时均判 `FAIL`（`rc=1`）。仅主 TLC 搜索（`stage=tlc_main`）在 `2185:0` 后、`2193`/`2186` 前确有 `2269`/`2190`/`2200` 进展且无错误信号时判 `TIMEOUT_BUDGET`（`rc=3`），提取末条 `Progress(...)`/态数写入 `progress_hint` 及 `stderr`。
- **阶段明细与分段计时**：JSON 含 `resources`（`workers=1`/`max_heap="2g"`/`timeout_sec`）、`timing_ms`（`sany_total_ms`/`tlc_main_ms`/`tlc_subruns_ms`/`total_ms`）及 `runs[*].{stage,timed_out,completed,sany_ms,tlc_ms,wall_ms}`，并区分声明目标数与实际命中数（不改变 `RESULT` 单行格式）。
- **`TLA_JAR` 覆盖**：离线/内网可显式指定 JAR 路径，脚本仍强制校验锁定 SHA-256，篡改立即 `rc=2` 拒绝。

## 5. `.cfg` / `.gate` 语法与防造假规则

三文件同目录同名：`<Model>.tla`、`.cfg`、`.gate`（`^[A-Za-z_][A-Za-z0-9_]*$`，模块名与文件名一致）。

- **`.gate` 指令**：`WITNESS "<MutName>" INVARIANT:<名>` | `PROPERTY:<名>` | `DEADLOCK`（不计非空见证数，轨迹需 `>= 2` 步）；`UNWITNESSED <名>`；`REACH <零元谓词>`。
- **硬规则**：`<MutName>` 匹配 `^"[A-Za-z][A-Za-z0-9_]{0,31}"$` 且非 `"None"`；main `.cfg` 每个目标必有 `WITNESS` 或 `UNWITNESSED`，至少 1 条非 `DEADLOCK` 见证；`CHECK_DEADLOCK FALSE` 需至少 1 个已见证 `PROPERTY`（且仅终态自环）；模板、示例与高危验收模型须至少 1 条 `REACH`（脚本对既有 0-REACH 用例保持兼容，输出 `reach=NA`）。
- **受限审计**：注释与字符串外**仅 ASCII**（禁 `≜`/`∈`）；字符串禁 `\`；单 `MODULE` 头与单 `====` 尾；顶层 `==` 在第 0 列（禁自定义中/前/后缀算子与 `f[x \in S] ==`）；禁用 `Print`/`PrintT`/`TLCSet`/`TLCGet`/`JavaTime`/`RandomElement`；模块白名单仅 `Naturals`/`Integers`/`Sequences`/`FiniteSets`/`Bags`/`TLC`；`.cfg` 中 `SPECIFICATION` 与 `INIT`+`NEXT` 互斥，`CONSTANT` 仅非布尔字面量（禁 `<-`、`[M]`、重复/未声明/未消费），禁 `VIEW`/`SYMMETRY`/`CONSTRAINT`/`ACTION_CONSTRAINT`/`ALIAS`/`POSTCONDITION`；main `.cfg` 的 `Mutation` 必须为 `"None"`；`Spec` 仅限 `Init /\ [][Next]_vars` 合取单动作 `WF_`/`SF_`（禁 `WF_vars(Next)` 或析取等价别名）；`Mutation` 禁入 `Init`/`REACH`/`PROPERTY`/公平性动作及有状态 `INVARIANT`（含 `LET`/形参/`LAMBDA` 闭包），无状态模型受控算子禁调参考算子；读入前校验普通文件（拒符号链接/特殊文件）与硬字节上限（16384 B），在 `env -i`、`-Xmx2g`、50 MB 上限下隔离运行；单态全称规约需显式传 `--min-distinct 1`。
- **退出码（区分 CLI 与 `runs[*].rc`）**：CLI `0` 全部 `PASS` / 自检成功；`1` 存在 `FAIL`（含 `SANY_TIMEOUT`、`TLC_STARTUP_TIMEOUT`、`TLC_FINISH_TIMEOUT`、违例帧/残帧超时、子运行超时——此类在 `runs[*].rc` 中仍可见子进程 `124`/`137`）；`2` 用法错误、输出路径冲突/不可写或工具链缺失 / JAR 散列不符；`3` 无 `FAIL` 且**仅**主 TLC 搜索因规模超时（`TIMEOUT_BUDGET`）；`4` `--explore` 全部 `EXPLORED`。
- **常见原因码**：`OK`、`LINE_BUDGET`、`ILLEGAL_LEX`、`UNCLOSED_COMMENT_OR_STRING`、`FORBIDDEN_OPERATOR`、`ILLEGAL_MODULE`、`ILLEGAL_CFG`、`ILLEGAL_FAIRNESS`、`ILLEGAL_WITNESS`、`NO_CHECK_TARGET`、`TRIVIAL_TARGET`、`SANY_ERROR`、`SANY_TIMEOUT`、`TLC_STARTUP_TIMEOUT`、`TLC_FINISH_TIMEOUT`、`TLC_ERROR`、`TLC_WARNING_REJECTED`、`OUTPUT_TAMPER`、`VACUOUS_STATES`、`VIOLATION_INVARIANT`、`VIOLATION_TEMPORAL`、`DEADLOCK`、`NO_WITNESS`、`WITNESS_NOT_CAUGHT`、`UNREACHED_ANTECEDENT`、`TIMEOUT_BUDGET`。
- **74 个 TLC `-tool` 协议码**（含 35 个实测 `:cls` 码）：见 `references/tlc-protocol-codes.md`。

## 6. 参考、模板与示例

- 建模与上界手算：`references/modeling-guide.md`；4 张高频模式卡：`references/concurrency-patterns.md`
- 无头 CI / AI Review 契约（`--subject`、`audit_summary`、`counterexample_summary`、严禁只看 `rc=0`）：`references/ci-ai-review-contract.md`
- 74 个 TLC 协议码对照：`references/tlc-protocol-codes.md`
- 模板：`templates/stateful_protocol.{tla,cfg,gate}`、`templates/stateless_equiv.{tla,cfg,gate}`
- 例 1（租约锁防旧释放误解锁，含独立参照与同主重获检查）：`examples/lease_lock/`
- 例 2（执行器关闭拆段与并发第二关闭者）：`examples/executor_shutdown/`
