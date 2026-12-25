# tla-formal-gate（中文说明）

[English README (README.md)](README.md) · [Agent 规范 (SKILL.md)](SKILL.md) · [贡献与验证清单 (CONTRIBUTING.md)](CONTRIBUTING.md) · [MIT 许可 (LICENSE)](LICENSE)

一套给日常开发与 AI Coding Agent 使用的 **TLA+ / TLC 形式化验证门禁**（免 root、跨平台、带防造假审计、支持硬离线安装与无头 CI 契约）。

## 它解决哪两个痛点？

让 AI 直接写 TLA+ 验证并发逻辑，最容易翻车在两件事上：

1. **假装通过（造假）**：模型写成空初始状态（0 个状态 TLC 依然返回 0）、不变量写成恒真重言式、Bug-Flag 弱规格、给崩溃动作加虚假公平性、用 `CONSTRAINT` 把反例裁剪掉，甚至用 `Print()` 打印假的通过信息。
2. **到处乱用**：明明跑个差分单测、性质测试（PBT）或性能基准就能搞定的小问题，硬写一份又慢又难对齐的 TLA+ 模型，浪费时间还制造虚假安全感。

本工具把「**Q1~Q4 选路**」和「**防造假校验器 `scripts/check_tla.sh`**」打包在一起：先确认值不值得建模型，再用受限子集审计 + 参数化变异见证 + 前件可达性 + 阶段化超时分级 + 原子 JSON + TLC 机器协议帧解析，确保每条 `PASS` 都有实锤。

## v1.3.0 核心更新

- **建模前 3 项硬检查**：
  1. **外部资源配额与容量契约**：涉及外部 SDK/驱动/内核注册表、句柄池、缓冲注册缓存、环形队列、fd 表或 SHM 槽位（尤其 `NULL` 默认属性）时，必查默认与配置容量上限 `C` 及常驻+并发峰值 `N`（查不明标 `UNKNOWN_QUOTA` 告警，严禁默认无限）。配额风险模型与删守卫见证保留 `MaxSlots < PeakObjects`；容量对齐修复主配置满足 `C >= PeakNeeded` 并保留小容量变异见证与正常成功 `REACH`（淘汰/降级修复须覆盖满载回退与持续失败观察）。
  2. **跨类回调双锁 ABBA 检查**：新增、扩大、合并或调整互斥锁且持锁内有虚函数、回调、观察者通知或外部调用时，严禁单类孤立建模。必双向枚举 `L_self -> L_callee` 与 `L_caller -> L_self`，建 2 线程 × 2 锁模型并开启 `CHECK_DEADLOCK TRUE`（区分等待环不变量见证 `tlc_rc=12` 与独立无该不变量配置的原始 `DEADLOCK` 见证 `tlc_rc=11`）。
  3. **跨对象所有权与延迟释放**：缓存/单例只存裸句柄并在异常或析构时延迟反注册时，建模 `ownerFreed[b]`、`registered[b]` 并检查 `NoOpAfterOwnerFree`，枚举宿主先析构 vs 缓存先析构全部交错。
- **7 张高频并发模式卡**：在 `references/concurrency-patterns.md` 新增模式卡 5（有界注册表/句柄池配额溢出）、模式卡 6（跨类回调链双锁 ABBA 死锁）、模式卡 7（跨对象所有权与延迟释放）。
- **4 个完整可运行示例**：新增 `examples/bounded_registry/` 与 `examples/callback_dual_lock/`（均附 `MAPPING.md` 与 `README.md`）。
- **无头 CI 复核拒采条款**：在 `references/ci-ai-review-contract.md` 明确——涉及资源配额、跨类回调加锁或延迟释放时，若 `MAPPING.md` 缺容量契约（含 `UNKNOWN_QUOTA`）、双向锁序表或 `ownerFreed` 生命周期说明，外层复核须拒采。

## 什么时候该用 / 不该用？

- **该用**：并发交错、锁与条件变量、跨类回调双锁 ABBA、有界注册表/句柄池配额溢出、延迟释放与宿主生命周期竞态、租约与 fencing token、状态机与启停/关闭竞态、重复/乱序/超时重试协议、跨帧缓存一致性、配置并发读取、多维权限/仲裁矩阵、新协议规格先于代码设计。
- **不该用**：纯浮点误差、CPU/GPU 性能与微基准、硬件时序、C++ UB 与析构顺序、简单 CRUD、已有实现的简单有限域纯函数（直接写差分穷举单测或 PBT 更快更真）。

## 30 秒上手

```bash
# 1. 免 root 安装与校验工具链（默认 ~/.local/share/tla；已装则幂等秒过）
#    支持 Linux x86_64/arm64、macOS arm64/x64
#    可选：--use-system-java（Java >= 17）、--dist-dir DIR、--dry-run
bash scripts/install_toolchain.sh

# 2. 示例 1：租约锁防旧释放误解锁（fencing token）
bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla

# 3. 示例 2：同步卸载执行器 Shutdown 丢任务挂死 vs cancel-on-drop 修复
bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# 4. 示例 3：有界注册表配额溢出与宿主释放序延迟清理
bash scripts/check_tla.sh examples/bounded_registry/BoundedRegistry.tla

# 5. 示例 4：跨类回调双锁 ABBA 死锁防护
bash scripts/check_tla.sh examples/callback_dual_lock/CallbackDualLock.tla

# 6. 运行全量回归自检（104 项基础回归 + 10 项 v1.2 自检）
bash scripts/check_tla.sh --selftest
```

实测结果（均 `rc=0` / `PASS`）：
- `LeaseLock`：`distinct=134 generated=265 depth=10 witness=3/3 CAUGHT targets_witnessed=2/2 reach=2/2`
- `ExecutorShutdown`：`distinct=15 generated=33 depth=7 witness=3/3 CAUGHT targets_witnessed=3/3 reach=3/3`
- `BoundedRegistry`：`distinct=108 generated=456 depth=10 witness=2/2 CAUGHT targets_witnessed=2/3 unwitnessed=WithinConfiguredCap reach=3/3`
- `CallbackDualLock`：`distinct=17 generated=22 depth=8 witness=1/1 CAUGHT targets_witnessed=1/1 reach=2/2`（等待环不变量 `tlc_rc=12`；原始 `DEADLOCK` `tlc_rc=11` 需不挂 `NoLockInversion` 的独立配置）

## 离线安装、镜像预装与无头 CI / 运行时能力

- **硬离线安装（`--offline`）**：`TLA_HOME=/opt/tla bash scripts/install_toolchain.sh --offline --dist-dir /dist` 绝不联网、忽略 `TLA_MIRROR_BASE_URL`，执行真依赖预检（含 `timeout`/`gtimeout --kill-after`、Python 3、`sha256sum`/`shasum` 等），先在暂存副本核验 SHA-256 再写入缓存；即使 `$TLA_HOME` 已有热缓存，显式传空 `--dist-dir` 也会失败。配合 `--offline --dry-run` 可无写入核查本地清单与依赖。
- **官方锁定离线制品清单（上游 SHA-256）**：
  | 文件名 | 版本 / 平台 | SHA-256 |
  |---|---|---|
  | `tla2tools.jar` | `v1.8.0`（rev `7c00e6c`，全平台；SHA-1 `1c51072ec63f25eeb1fc23c2b069f960c8f5b225`） | `b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7` |
  | `OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2`（`linux/x64`） | `18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0` |
  | `OpenJDK21U-jre_aarch64_linux_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2`（`linux/aarch64`） | `52bc58323d9266538a6361a3cf8365fc1186dd9510d7f33f623681c4aabb7e72` |
  | `OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2`（`mac/aarch64`） | `848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260` |
  | `OpenJDK21U-jre_x64_mac_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2`（`mac/x64`） | `10cee6ba4cd83fd4613a3f0bb3ef9dddd68c68d5f3ccfcc7e456707c9e1eafe0` |
- **BuildKit 5 行只读非特权镜像预装片段**：
  ```dockerfile
  ENV TLA_HOME=/opt/tla
  COPY skill/scripts/install_toolchain.sh /opt/skill/scripts/install_toolchain.sh
  RUN --network=none --mount=type=bind,source=dist,target=/dist,ro umask 022 && bash /opt/skill/scripts/install_toolchain.sh --offline --dist-dir /dist && rm -rf /opt/tla/dist && chmod -R a+rX,go-w /opt/tla
  COPY skill/ /opt/skill/
  USER 65532:65532
  ```
- **无头 CI / AI Review 契约（`--subject` 与 `audit_summary`）**：向 `check_tla.sh` 传入 `--subject current_code|proposed_fix|design_spec` 可输出版本化 `audit_summary`（`schema_version=1`、`evaluation_rc`、`eligible_for_formal_gate`）及只读 `counterexample_summary`（由 `scripts/ce_summary.py` 生成，异常回退 `fallback_raw`）。严禁仅看 `rc=0` 放行，详见 `references/ci-ai-review-contract.md`。
- **`TLA_JAR` 环境变量覆盖**：离线环境可指定 `TLA_JAR=/path/to/tla2tools.jar`，脚本**仍强制校验锁定 SHA-256**。
- **并发隔离、超时进度透出、软链安全与 PR 洁净**：私有 `-Djava.io.tmpdir` 防并发撞缓存；超时退出码 `3` 时写入 `progress_hint`；两个脚本自动解析自身 `realpath`；临时 `.tla`/`.cfg`/`.gate`/`MAPPING.md` 请放在仓外目录。

## 安装到 AI Coding Agent

```bash
git clone https://github.com/dr-xjx/tla-formal-gate.git ~/.agents/skills/tla-formal-gate
ln -s ~/.agents/skills/tla-formal-gate ~/.claude/skills/tla-formal-gate
```

## 目录结构

```text
tla-formal-gate/
├── SKILL.md                         # 给 Agent 阅读的精简规范（13,870 B）
├── README.md                        # 英文说明（GitHub 开源入口）
├── README_ZH.md                     # 中文说明
├── CONTRIBUTING.md                  # 自检与回归测试贡献指南
├── LICENSE                          # MIT 许可
├── scripts/
│   ├── install_toolchain.sh         # 跨平台免 root/硬离线安装与 SHA-256 校验
│   ├── check_tla.sh                 # 防造假审计、TLC 协议解析、audit_summary 与校验器
│   └── ce_summary.py                # 标准库只读反例状态差分摘要助手
├── references/
│   ├── modeling-guide.md            # 性质采摘 + 配额/锁序检查 + 上界手算 + 合并/拆分 + 反例分诊
│   ├── concurrency-patterns.md      # 7 张高频模式卡 + 公共故障段 + 屏障单测模板
│   ├── ci-ai-review-contract.md     # 无头 CI / AI Review 消费契约与 PR 反例模板
│   └── tlc-protocol-codes.md        # tla2tools.jar v1.8.0 74 个协议码（含 35 个实测类别）
├── templates/
│   ├── stateful_protocol.{tla,cfg,gate}
│   └── stateless_equiv.{tla,cfg,gate}
├── examples/
│   ├── lease_lock/                  # 例 1：分布式租约锁旧请求误解锁
│   ├── executor_shutdown/           # 例 2：同步卸载执行器 Shutdown 丢任务挂死
│   ├── bounded_registry/            # 例 3：有界注册表配额溢出与宿主释放序延迟清理
│   └── callback_dual_lock/          # 例 4：跨类回调双锁 ABBA 死锁防护
└── fixtures/                        # 84 例回归测试集（104 基础 + 10 项 v1.2 自检）
```

## 跨平台支持与验证

- 支持 Linux `x86_64`/`arm64` 与 macOS `arm64`/`x64`（SHA-256 锁定），自动兼容 `timeout`/`gtimeout`、`sha256sum`/`shasum -a 256`、`libjvm.so`/`libjvm.dylib`。
- 本地验证清单见 [`CONTRIBUTING.md`](CONTRIBUTING.md)（脚本语法检查、`py_compile`、工具链安装、`104 + 10` 自检、4 示例、2 模板与 74 码零差集核对）。
