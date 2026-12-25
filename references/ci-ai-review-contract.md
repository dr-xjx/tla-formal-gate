# 无头 CI / AI Review 消费契约（`ci-ai-review-contract.md`）

本文档定义 `scripts/check_tla.sh` 在无头 CI、只读 AI Review 机器人或外部调度器中的消费契约。所有字段均为向后兼容增量，不改变既有退出码、`RESULT` 单行格式或原有 JSON 字段语义。

---

## 1. 三层职责分离

外部调度器必须严格区分以下三层，**严禁将下层声明直接升级为上层采纳决定**：

| 层级 | 来源 | 可信范围 |
|---|---|---|
| **1. 脚本可验证事实** | `check_tla.sh` 顶层与模型级 `audit_summary`、`results[*]`、`runs[*]`、`tla2tools_sha256`、`jre_status`、`sha256` | 仅覆盖本次传入的 `.tla`/`.cfg`/`.gate` 文本、工具链散列与 TLC `-tool` 协议帧；**不覆盖**业务源码、映射忠实性或未建模的物理行为 |
| **2. 调用方声明** | `--subject <current_code\|proposed_fix\|design_spec>`（缺省 `"unspecified"`） | 声明本轮模型描述的对象；一轮 CLI 仅承载一种对象，平台须按对象隔离任务与证据目录 |
| **3. 平台可信采纳决定** | 外层调度器 + 代码负责人 / 独立复核者 | 在启动前冻结任务 ID、预期对象、仓库/base/head SHA、成员清单、策略与固定工具镜像；收齐后核验实际 `process_rc`、`run_id`、逐文件摘要、`MAPPING.md`、删守卫探针与代码侧证据 |

> 重要规则：
> - 严禁仅凭退出码 `0` 放行（`--version`、`--help`、`--selftest` 均会返回 `0`）。
> - 「模型 `PASS`」≠「业务代码已验收」；`proposed_fix` 或 `design_spec` 模型通过**绝不得覆盖** `current_code` 结论。
> - `scripts/check_tla.sh` 无法预知第二步复制 `--json` 时的最终退出码，因此 JSON 中记录的是发布前计算的 **`evaluation_rc`**；外部消费端必须以父进程捕获的真实 **`process_rc`** 为准，并在两者不一致或副本写入失败时拒采。

---

## 2. 进程退出码与外层动作对照表

| 实际 `process_rc` | 典型语义 | 外层动作 |
|---|---|---|
| `0` | `mode=="formal"`、`subject=="current_code"`、`evaluation_rc==0`、`eligible_for_formal_gate==true` 且外部冻结清单与复核材料齐备 | 记录「在限定模型参数与假设下未发现反例」，进入独立复核；仍排除 `--help`/`--version`/`--selftest` |
| `1` | 存在 `FAIL`（主运行违例、`SANY_TIMEOUT`、`TLC_STARTUP_TIMEOUT`、`TLC_FINISH_TIMEOUT`、违例帧/残帧超时、子运行超时、规格错误或 `OUTPUT_TAMPER`） | 若 `audit_summary.has_violation_signal==true` 且主运行反例完整：进入源码逐步回读与独立复核；信号不完整则标记「待核」并保留原始日志；其余 `FAIL` 归为验证未完成或规格问题，不得直接报代码缺陷 |
| `2` | 用法错误（含 `--subject` 重复/非法）、输出路径冲突/不可写、发布失败、工具链缺失或散列不符 | 运行无效，保留诊断并**拒采通过结论**；禁止回退读取历史旧 JSON |
| `3` | 无 `FAIL` 且仅主 TLC 搜索（`stage=tlc_main`）在真实进展帧后预算耗尽（`TIMEOUT_BUDGET`） | 记录 `progress_hint` 与验证缺口，不得标记干净或放行 |
| `4` | `--explore` 探索模式全部 `EXPLORED` | 仅表示初探未见反例（无 `.gate` 见证/可达性闭环），**禁止放行** |

---

## 3. 版本化 `audit_summary` 字段（`schema_version: 1`）

### 3.1 顶层 `audit_summary`

| 字段 | 类型 | 语义 |
|---|---|---|
| `schema_version` | `int` | 固定为 `1`；未知版本一律拒采 |
| `mode` | `str` | `"formal"` / `"explore"` / `"selftest"` |
| `subject` | `str` | `"current_code"` / `"proposed_fix"` / `"design_spec"` / `"unspecified"` |
| `run_id` | `str` | 与本轮唯一运行根目录 `<out_dir>/<run_id>/check_tla.json` 绑定的运行 ID |
| `evaluation_rc` | `int` | JSON 发布前按退出优先级唯一计算一次的评估结果码（`0/1/2/3/4`）；真实退出码由父进程校验 |
| `models_total` | `int` | 模型总数（`selftest` 仅计 `kind=="model"` 夹具，不混入解析器断言） |
| `models_passed` | `int` | `verdict=="PASS"` 计数（与其余三项互斥） |
| `models_failed` | `int` | `verdict=="FAIL"` 计数（超时导致的 `FAIL` 计入此处） |
| `models_timeout` | `int` | `verdict=="TIMEOUT"` 计数 |
| `models_explored` | `int` | `verdict=="EXPLORED"` 计数 |
| `all_passed` | `bool` | 仅当 `mode=="formal"`、`models_total > 0` 且 `models_passed == models_total` 时为 `true` |
| `has_violation_signal` | `bool` | **仅聚合非自检 `tlc_main` 的结构化违例信号**（由主解析器与超时扫描直接累计 `2107/2108/2110/2112/2114/2116` 闭合或未闭合帧，不因 `REJECTED_WARNINGS` 先返 `TLC_WARNING_REJECTED` 而丢失）；`WITNESS`/`REACH` 子运行故意失败绝不计入 |
| `eligible_for_formal_gate` | `bool` | 仅当 `mode=="formal"`、`subject=="current_code"`、`evaluation_rc==0`、`all_passed==true`、`jre_status=="verified"`、`has_violation_signal==false` 且全部主模型 `main_mutation_clean==true` 时为 `true`；其余情况（含 `unspecified`、`proposed_fix`、`design_spec`、`explore`、`selftest`、非 `verified` JRE）一律为 `false` |

### 3.2 模型级 `results[*].audit_summary`

| 字段 | 类型 | 语义 |
|---|---|---|
| `schema_version` | `int` | `1` |
| `subject` | `str` | 同顶层 `subject` |
| `mode` | `str` | `"formal"` / `"explore"` / `"selftest"` |
| `model_index` | `int` | 1 起算位置序号（区分同名模型） |
| `sha256` | `str` | `.tla`/`.cfg`/`.gate` 联合摘要 |
| `main_stage` | `str \| null` | `"sany"` / `"tlc_main"` / `null`（静态早退无主运行） |
| `main_completed` | `bool \| null` | 主运行是否正常完整结束（早退为 `null`） |
| `declared_targets` | `list[str]` | 主 `.cfg` 声明的 `INVARIANT` + `PROPERTY` 名称列表 |
| `witnessed_targets` | `list[str]` | 实际被 `WITNESS` 精准命中的目标名称列表 |
| `unwitnessed_targets` | `list[str]` | `.gate` 中声明 `UNWITNESSED` 的目标列表 |
| `reach_declared` | `list[str]` | 声明的 `REACH` 谓词名称列表 |
| `reach_hit` | `list[str]` | 实际验证可达的 `REACH` 谓词名称列表 |
| `main_has_violation_signal` | `bool` | 仅主运行 `tlc_main` 违例信号（与子运行隔离） |
| `main_mutation_clean` | `bool \| null` | 主 `.cfg` 是否未启用非 `"None"` 实验 `Mutation`（静态早退未解析 cfg 时为 `null`） |

### 3.3 信号分层与拒采条件清单

外层必须严格区分三类证据：**违例信号**（`has_violation_signal==true`，含混合警告或闭合/未闭合 `2108`）、**完整反例轨迹**（`counterexample_summary.parse_status=="ok"` 且非超时/溢出）、**可采纳当前代码结论**（`subject=="current_code"` 且 `eligible_for_formal_gate==true`）。严禁将非 `current_code`（如 `proposed_fix`/`design_spec`）或启用非 `"None"` 实验 `Mutation` 的探索反例用于当前代码评论，消费端亦不得仅凭 `main_completed==true` 认定反例轨迹完整。

出现以下任一情况，外层平台必须拒采通过结论：
- 进程非正常退出（信号终止/OOM）或 `process_rc != audit_summary.evaluation_rc`；
- 缺少权威 JSON、运行 ID 不匹配、`schema_version` 未知、必填字段缺失或计数不互斥；
- `models_total == 0`、`declared_targets` 为空，或关键目标未逐名出现在 `witnessed_targets`；
- 高风险验收模型的 `reach_declared` 为空，或关键 `REACH` 未逐名出现在 `reach_hit`；
- 涉及外部资源配额、跨类回调加锁或延迟释放/宿主析构的变更，若 `MAPPING.md` 缺容量契约（含 `UNKNOWN_QUOTA` 告警）、双向锁序表或 `ownerFreed` 生命周期说明，外层复核须拒采通过结论；
- `jre_status != "verified"`（严格策略默认不放行 `system-verified`/`system-unverified`/`unverified`；且 `VERSIONS.txt` 缺 `java`/`libjvm` 摘要时脚本直接拒运行）；
- 快照 `repo@SHA`、模型文件摘要或配置与启动前冻结清单不一致（含成员更新后迟到回传的旧报告）。

---

## 4. 只读反例摘要（`counterexample_summary`）

- 由同包纯标准库助手 `scripts/ce_summary.py` 只读投影自**主解析器已确认的协议帧**（无第二套协议扫描器）。
- 仅在正常结束、非超时、非溢出、生命周期帧与预期 TLC 退出码一致且轨迹结构完整时输出 `parse_status: "ok"`，包含 `violation_kind`、`target`、`step_count`（含 Init，不含 `Stuttering`）、`truncated`/`omitted_range`、`loop_to`/`loop_action`/`stuttering`、`violation_frame_line`/`termination_frame_line`、`out_path` 与最多 20 态（超长保留前 10 后 10，跨缺口首态按真实前态算 diff）的 `steps`。
- 任何解析异常、超字节预算（单值 512 B、按各出现位置**最大嵌套缩进深度**计单条 16 KB、整份 `indent=2` 总量 128 KB）或助手缺失均回退 `{"parse_status": "fallback_raw", "reason": "...", "out_path": "..."}`；若连轻量回退对象本身合计仍超出总量预算，按「保留主运行 > 省略子运行 `counterexample_summary` 字段（保留原 `runs[*].out_path`）」顺序收敛，绝不改变 `verdict`、`reason`、`RESULT` 或退出码。
- **仅主运行（`tlc_main`）违例会提升至模型顶层 `results[*].counterexample_summary`**；子运行（`WITNESS`/`REACH`）摘要仅留在对应 `runs[*]` 作诊断，严禁自动渲染进公开 PR/MR 评论。

---

## 5. PR/MR 评论精简反例模板

仅在主反例完整、同版本源码逐步回读可达且经独立复核确认后使用；评论前转义用户文本并移除敏感路径与凭据。

```markdown
**[并发逻辑待核 / 潜在缺陷]** `<目标性质名>`

- **基线归属**：`本变更引入` / `存量已有（base 同款）` / `跨仓构建顺序`；
- **影响域与定级**：`核心实时/控制/进程崩溃（阻塞）` / `内存或性能收益回退` / `录制或诊断可观测性` / `类契约弱点（当前生产不可达，非阻塞）`；
- **可恢复性**：`可自愈（注明触发条件，如空闲清扫/下次退出）` / `不可逆丢数据或永久泄漏`；
- **触发前提**：在 `<前置条件 / 真实配置 / 线程角色>` 下；
- **关键交错**：`<步骤 1> -> <步骤 2> -> ... -> <步骤 N>`（保留原始动作标签与变动变量，回边/停顿单独标注）；
- **对象影响**：使 `<具体对象/状态>` 出现 `<违反业务承诺的可观测结果>`；
- **快照与源码行号**：`<repo@SHA>` `<path/to/file>:<line>`（核对持锁范围、外层串行化、对象身份与守卫）；
- **最小修法与回归断言**：建议 `<最小修复点>`，并补充 `<确定性屏障单测断言>`；
- **证据索引**：`run_id=<run_id>`、`tlc.out` 帧行号 `<line>`（仅附受限内部链接）。
```

> **两条禁写红线**：① **禁止用 TLC 反例步数/深度（如 `depth=4/6`）推断线上触发概率**；② **禁止在未核实下游消费方或看门狗行为时，把「模型常驻 / 等待超时」直接写成「OOM / 功能退出 / crash」**。证据缺口、超时、疑似存量问题或探索无反例一律不发绿灯或缺陷评论，仅记录内部待核状态。
