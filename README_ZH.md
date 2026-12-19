# tla-formal-gate（中文说明）

[English README (README.md)](README.md) · [Agent 规范 (SKILL.md)](SKILL.md) · [贡献指南 (CONTRIBUTING.md)](CONTRIBUTING.md) · [MIT 协议](LICENSE)

一套给日常研发工程师与 AI Coding Agent 使用的 **TLA+ / TLC 形式化验证门禁**（免 root、跨平台、带防造假审计）。

## 为什么 AI 写 TLA+ 容易翻车？

让 AI 直接写 TLA+ 跑裸 TLC，最常见两个坑：

1. **假装通过（造假）**：空初态（0 状态 TLC 仍返回 `0`）、恒真重言式不变量、用 `CONSTRAINT` 裁剪掉反例、给崩溃动作加虚假公平性，或用 `Print()` 打印伪造通过输出。
2. **过度滥用**：明明差分穷举单测、性质测试（PBT）或基准测试就能更快更真验证的小问题，硬写一份慢又难对齐的 TLA+ 模型。

`tla-formal-gate` 用两层机制同时解决：

- **Q1–Q4 选路评估**：5 分钟内判断是否真的值得建模型，避免浪费时间与虚假安全感。
- **防造假执行器（`scripts/check_tla.sh`）**：
  - **受限子集静态审计**：注释/字符串外仅 ASCII、模块白名单、禁用 `Print`/`TLCSet`/`RandomElement` 等副作用算子、禁用 `CONSTRAINT`/`SYMMETRY`/`VIEW` 裁剪、严格单动作公平性约束；
  - **TLC `-tool` 协议帧校验**：解析 v1.8.0 的 **74 个协议码**（含 35 个实测 `:cls` 类别），拦截 `0` 状态（`VACUOUS_STATES`）、受控重言警告（`2149`/`2253`/`2255`/`2258`）与篡改输出（`OUTPUT_TAMPER`）；
  - **强制变异见证（`WITNESS`）**：每个 `INVARIANT`/`PROPERTY` 必须被 `.gate` 中的参数化 `Mutation` 分支真实打穿（且静态禁止 `Mutation` 泄漏进 `Init`/`REACH`/`PROPERTY`/公平性/有状态不变量）；
  - **关键状态可达性（`REACH`）**：证明正常执行（`Mutation = "None"`）下关键前提真实可达；
  - **73 例回归与防篡改测试集**：随时通过 `bash scripts/check_tla.sh --selftest` 全量复核。

## 30 秒上手

```bash
# 1. 免 root 安装并校验工具链（默认 ~/.local/share/tla；已装则幂等秒过）
bash scripts/install_toolchain.sh

# 2. 示例 1：租约锁防旧释放误解锁（fencing token）
bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla

# 3. 示例 2：同步卸载执行器 Shutdown 丢任务挂死 vs cancel-on-drop 修复
bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# 4. 运行 73 例回归自检
bash scripts/check_tla.sh --selftest
```

### 双反例实跑结果

- **`LeaseLock`**（`rc=0`）：
  `RESULT LeaseLock PASS reason=OK distinct=134 generated=265 depth=10 witness=2/2 CAUGHT targets_witnessed=2/2 unwitnessed=none reach=2/2 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified`
  - 缺陷见证：`BlindRelease` 打穿 `NoForeignUnlock`；`NoTokenIncrement` 打穿 `NoStaleTokenGrant`。
- **`ExecutorShutdown`**（`rc=0`）：
  `RESULT ExecutorShutdown PASS reason=OK distinct=9 generated=18 depth=6 witness=2/2 CAUGHT targets_witnessed=2/2 unwitnessed=none reach=2/2 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified`
  - 缺陷见证：`DropQueuedOnShutdown` 打穿 `NoLostWaiter`；`ForgetNotifyOnCancel` 打穿 `CallerAlwaysCompletes`。

## 安装 `SKILL.md` 到 AI Coding Agent

可直接克隆或解压到各工具的 skills 目录（或软链至 `~/.agents/skills/tla-formal-gate/`）：

- Claude Code：`~/.claude/skills/tla-formal-gate/`
- Codex CLI：`~/.codex/skills/tla-formal-gate/`
- Cursor：`~/.cursor/skills/tla-formal-gate/`
- Antigravity / Gemini CLI：`~/.gemini/skills/tla-formal-gate/`

两个脚本均先解析自身 `realpath`，经软链调用仍能准确定位 `fixtures/` 与 `templates/`。

## 环境变量与运行保障

无需任何 API Key、Token 或登录凭证。可选环境变量：

| 变量名 | 必需 | 默认值 | 说明 |
|---|---|---|---|
| `TLA_HOME` | 否 | `~/.local/share/tla` | 免 root 工具链安装与读取根目录 |
| `TLA_JAR` | 否 | `$TLA_HOME/tla2tools.jar` | 离线/自定义 JAR 路径（仍强制校验锁定 SHA-256） |
| `TLA_ALLOW_SYSTEM_JAVA` | 否 | `0` | 设为 `1` 时允许复用系统 Java ≥ 17 |
| `TLA_MIRROR_BASE_URL` | 否 | 空 | 可选镜像前缀（失败回退官方 Release） |

- 每次运行自动分配私有 `-Djava.io.tmpdir`（多 Agent 并发零冲突）；
- `TIMEOUT_BUDGET`（`rc=3`）时自动将末条 `Progress(...)` 写入 JSON `progress_hint` 与 `stderr`；
- 临时 `.tla`/`.cfg`/`.gate`/`MAPPING.md` 请放在业务仓库外，保持生产 PR 洁净。

## 跨平台支持与验证

- 支持 Linux `x86_64`/`arm64` 与 macOS `arm64`/`x64`（SHA-256 锁定），自动兼容 `timeout`/`gtimeout`、`sha256sum`/`shasum -a 256`、`libjvm.so`/`libjvm.dylib`。
- 本地验证清单见 [`CONTRIBUTING.md`](CONTRIBUTING.md)（脚本语法检查、工具链安装、73/73 自检、双示例、双模板与 74 码零差集核对）。
