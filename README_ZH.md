# tla-formal-gate（中文说明）

[English README (README.md)](README.md) · [Agent 规范 (SKILL.md)](SKILL.md) · [贡献指南 (CONTRIBUTING.md)](CONTRIBUTING.md) · [MIT 协议](LICENSE)

一套给日常研发工程师与 AI Coding Agent 使用的 **TLA+ / TLC 形式化验证门禁**（免 root、跨平台、支持硬离线安装与无头 CI 契约、带防造假审计）。

## 为什么 AI 写 TLA+ 容易翻车？

让 AI 直接写 TLA+ 跑裸 TLC，最常见两个坑：

1. **假装通过（造假）**：空初态（0 状态 TLC 仍返回 `0`）、恒真重言式不变量、Bug-Flag 弱规格、用 `CONSTRAINT` 裁剪掉反例、给崩溃动作加虚假公平性，或用 `Print()` 打印伪造通过输出。
2. **过度滥用**：明明差分穷举单测、性质测试（PBT）或基准测试就能更快更真验证的小问题，硬写一份慢又难对齐的 TLA+ 模型。

`tla-formal-gate` 用两层机制同时解决：

- **Q1–Q4 选路评估**：5 分钟内判断是否真的值得建模型，避免浪费时间与虚假安全感。
- **防造假执行器（`scripts/check_tla.sh`）**：
  - **受限子集静态审计与 16 KB 读前硬限**：注释/字符串外仅 ASCII、模块白名单、禁用 `Print`/`TLCSet`/`RandomElement` 等副作用算子、禁用 `CONSTRAINT`/`SYMMETRY`/`VIEW` 裁剪、严格单动作公平性约束；读入 `.tla`/`.cfg`/`.gate` 前强制校验普通文件（拒符号链接/FIFO/特殊文件）与 `16384 B` 硬上限；
  - **TLC `-tool` 协议帧校验**：解析 v1.8.0 的 **74 个协议码**（含 35 个实测 `:cls` 类别），严格校验生命周期/统计帧顺序与 `:cls` 类别，拦截 `0` 状态（`VACUOUS_STATES`）、受控重言警告（`2149`/`2253`/`2255`/`2258`）与篡改输出（`OUTPUT_TAMPER`）；
  - **阶段化超时分级**：仅 `stage=tlc_main` 在 `2185:0` 后、`2193`/`2186` 前确有真实进展帧（`2269`/`2190`/`2200`，不含 `2199`）且无错误/违例/残帧/收尾帧时判 `TIMEOUT_BUDGET`（`rc=3`）；`SANY_TIMEOUT`、`TLC_STARTUP_TIMEOUT`、`TLC_FINISH_TIMEOUT`、子运行超时及任何错误/残帧均判 `FAIL`（`rc=1`）；
  - **强制变异见证（`WITNESS`）与反弱规格规则**：每个 `INVARIANT`/`PROPERTY` 必须被 `.gate` 中的参数化 `Mutation` 分支真实打穿（且静态禁止 `Mutation` 泄漏进 `Init`/`REACH`/`PROPERTY`/公平性/有状态不变量）；核心谓词须依赖独立逻辑参照（多持有者逐对象观测、禁无条件短路），并经隔离删守卫回归探针验证精确命中目标违例；
  - **关键状态可达性（`REACH`）**：证明正常执行（`Mutation = "None"`）下关键前提真实可达；
  - **无头 CI 契约与反例摘要（v1.2.0）**：支持 `--subject <current_code|proposed_fix|design_spec>` 输出版本化 `audit_summary`（`schema_version=1`、`evaluation_rc`、`eligible_for_formal_gate`）及只读 `counterexample_summary`（由纯标准库 `scripts/ce_summary.py` 生成，异常自动回退 `fallback_raw`）；
  - **104 + 10 项回归与防篡改自检**：84 例 `fixtures/`（`EXPECTED.tsv`）加内置 v1.1 检查（共 `104` 项）及 `10` 项 v1.2 自检（`SELFTEST_V12_SUMMARY v12_checks=10/10`）。

## v1.2.0 主要更新

- **硬离线安装（`--offline --dist-dir`）**：绝不联网、忽略 `TLA_MIRROR_BASE_URL`，执行依赖预检（含 `timeout`/`gtimeout --kill-after`、Python 3、`sha256sum`/`shasum`），暂存核验 SHA-256 后再写入缓存，显式空 `--dist-dir` 即使热缓存也报错；附 5 行 BuildKit 只读非特权镜像预装片段。
- **无头 CI / AI Review 契约**：新增 `--subject`、`audit_summary` 与 `references/ci-ai-review-contract.md`（含 PR 反例评论模板），严禁仅凭 `rc=0` 放行。
- **只读反例差分摘要（`scripts/ce_summary.py`）**：仅主运行 `tlc_main` 违例提升至顶层 `results[*].counterexample_summary`，异常/超预算安全回退 `fallback_raw`，绝不改变判定与退出码。
- **4 张并发模式卡与建模指南升级**：新增 `references/concurrency-patterns.md`（条件变量、关闭与 `join`、跨帧缓存与代次失效、配置并发读取 + 公共故障段 + 确定性屏障单测模板）；升级 `references/modeling-guide.md`（上界手算、局部步合并、子协议拆分、第 4 类「类契约弱点」分诊与 3 类调用方约束）。

## 30 秒上手

```bash
# 1. 免 root 安装并校验工具链（默认 ~/.local/share/tla；已装则幂等秒过）
bash scripts/install_toolchain.sh

# 2. 示例 1：租约锁防旧释放误解锁（独立参照 + fencing token + 同主重获检查）
bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla

# 3. 示例 2：同步卸载执行器 Shutdown 拆段关闭与并发第二关闭者
bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# 4. 运行 104 项基础回归 + 10 项 v1.2 自检
bash scripts/check_tla.sh --selftest
```

### 双反例实跑结果

- **`LeaseLock`**（`rc=0`）：
  `RESULT LeaseLock PASS reason=OK distinct=134 generated=265 depth=10 witness=3/3 CAUGHT targets_witnessed=2/2 unwitnessed=none reach=2/2 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified`
  - 缺陷见证：`BlindRelease` 与 `IgnoreTokenCheck` 打穿 `NoForeignUnlock`；`NoTokenIncrement` 打穿 `NoStaleTokenGrant`。
- **`ExecutorShutdown`**（`rc=0`）：
  `RESULT ExecutorShutdown PASS reason=OK distinct=15 generated=33 depth=7 witness=3/3 CAUGHT targets_witnessed=3/3 unwitnessed=none reach=3/3 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified`
  - 缺陷见证：`DropQueuedOnShutdown` 打穿 `NoLostWaiter`；`SecondShutdownRaces` 打穿 `ShutdownReturnsAfterCancel`；`ForgetNotifyOnCancel` 打穿 `CallerAlwaysCompletes`。

## 硬离线安装与 BuildKit 镜像预装

```bash
# 硬离线安装（绝不联网、忽略 TLA_MIRROR_BASE_URL）
TLA_HOME=/opt/tla bash scripts/install_toolchain.sh --offline --dist-dir /dist

# 无写入预检本地离线包与依赖
bash scripts/install_toolchain.sh --offline --dry-run --dist-dir /dist
```

```dockerfile
ENV TLA_HOME=/opt/tla
COPY skill/scripts/install_toolchain.sh /opt/skill/scripts/install_toolchain.sh
RUN --network=none --mount=type=bind,source=dist,target=/dist,ro umask 022 && bash /opt/skill/scripts/install_toolchain.sh --offline --dist-dir /dist && rm -rf /opt/tla/dist && chmod -R a+rX,go-w /opt/tla
COPY skill/ /opt/skill/
USER 65532:65532
```

完整锁定 SHA-256 列表见 [`README.md`](README.md)。

## 安装 `SKILL.md` 到 AI Coding Agent

可直接克隆或解压到各工具的 skills 目录（或软链至 `~/.agents/skills/tla-formal-gate/`）：

- Claude Code：`~/.claude/skills/tla-formal-gate/`
- Codex CLI：`~/.codex/skills/tla-formal-gate/`
- Cursor：`~/.cursor/skills/tla-formal-gate/`
- Antigravity / Gemini CLI：`~/.gemini/skills/tla-formal-gate/`

两个脚本均先解析自身 `realpath`，经软链调用仍能准确定位 `fixtures/`、`templates/` 与 `ce_summary.py`。

## 环境变量与运行保障

无需任何 API Key、Token 或登录凭证。可选环境变量：

| 变量名 | 必需 | 默认值 | 说明 |
|---|---|---|---|
| `TLA_HOME` | 否 | `~/.local/share/tla` | 免 root 工具链安装与读取根目录 |
| `TLA_JAR` | 否 | `$TLA_HOME/tla2tools.jar` | 离线/自定义 JAR 路径（仍强制校验锁定 SHA-256） |
| `TLA_ALLOW_SYSTEM_JAVA` | 否 | `0` | 设为 `1` 时允许复用系统 Java ≥ 17 |
| `TLA_MIRROR_BASE_URL` | 否 | 空 | 可选镜像前缀（`--offline` 时强制忽略） |

- **唯一 `<run_id>` 防覆盖与原子 JSON**：证据写入 `<out_dir>/<run_id>/<mod>-<idx>/`，权威 JSON 经同目录原子 `os.replace` 写入 `<run_out_dir>/check_tla.json`（`--json` 前置路径冲突/软链校验，失败 `rc=2` 且不删旧文件），含 `resources`、`timing_ms`、`runs[*]` 与 `audit_summary`；
- **严禁单看 `rc=0` 放行**：无头 CI 须核 `process_rc == audit_summary.evaluation_rc`、`run_id`、`subject=="current_code"` 与 `jre_status=="verified"`，详见 [`references/ci-ai-review-contract.md`](references/ci-ai-review-contract.md)；
- 每次运行自动分配私有 `-Djava.io.tmpdir`（多 Agent 并发零冲突）；
- `TIMEOUT_BUDGET`（`rc=3`）时自动将末条 `Progress(...)` 写入 JSON `progress_hint` 与 `stderr`；
- 临时 `.tla`/`.cfg`/`.gate`/`MAPPING.md` 请放在业务仓库外，保持生产 PR 洁净。

## 跨平台支持与验证

- 支持 Linux `x86_64`/`arm64` 与 macOS `arm64`/`x64`（SHA-256 锁定），自动兼容 `timeout`/`gtimeout`、`sha256sum`/`shasum -a 256`、`libjvm.so`/`libjvm.dylib`。
- 本地验证清单见 [`CONTRIBUTING.md`](CONTRIBUTING.md)（脚本语法检查、`py_compile`、工具链安装、`104 + 10` 自检、双示例、双模板与 74 码零差集核对）。
