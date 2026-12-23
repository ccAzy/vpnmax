# 仓库级约定（给 AI agent 与协作者）

vpnmax 是 sing-box VPS 一键部署套件：`lib/` 是唯一源码，入口脚本只做引导与编排。

## oil-dev 开发约定

### 门禁与快测

一条命令跑完四道检查（与 CI 同口径）：

```bash
bash tools/run-tests.sh              # bats + shellcheck + lib 完整性
bash tools/run-tests.sh --tests-only # 只跑单元测试（秒级）
```

改过 `lib/` 或 `vendor/` 后先跑 `python3 tools/update-boot-hashes.py`（重算
`VPNMAX_MODULE_SHA256` / `BOOT_SHA256` / 5 个入口的 `VPNMAX_BOOT_SHA256`），并 bump
`VPNMAX_LIB_REV`；R7c/R7d 门禁会卡不一致。

分项命令（排查单点时用）：

| 检查 | 命令 |
| --- | --- |
| 单元/回归测试 | `bats tests/`（**Windows/MSYS 必须带 UTF-8 locale**，否则中文测试名被编坏、只跑 4/30；`tools/run-tests.sh` 已自动处理） |
| 静态检查 | `shellcheck -x --severity=warning -f gcc ./*.sh lib/*.sh lib/verify/*.sh tools/*.sh`（忽略 SC1090/SC1091/SC2015，见 `.github/workflows/test.yml`） |
| lib 完整性 | `python3 tools/check-lib-integrity.py`（R1-R7） |
| 工作流自检 | `python3 tools/check-workflows.py`（YAML 重复 key / `run:` 块 `bash -n` / `uses:` 必须 40 位 SHA pin；需 PyYAML） |
| 上游漂移 | `bash tools/check-upstream-drift.sh`（只报告，不自动升级） |

CI 还额外跑 smoke job：四个入口脚本的 `--dry-run` 必须成功。本地改入口脚本后建议自查：

```bash
for f in bootstrap.sh deploy_optimize.sh deploy_singbox.sh cleanup.sh; do sudo bash "$f" --dry-run || echo "FAIL $f"; done
```

### 高风险与禁改范围

| 路径 | 约束 |
| --- | --- |
| `vendor/sb.sh` | **禁止**用上游文件整体覆盖（上游版含 93 处 `sed 's://.*::g'`，会重新引入「订阅全空」P0）。要 re-vendor 必须整层移植本地补丁（见 `vendor/README.md`） |
| `lib/boot.sh` | 改 `lib/` 或 `vendor/` 后必须 **bump `VPNMAX_LIB_REV`** 并重算 `BOOT_SHA256`，否则服务器会继续用缓存旧版（R7 门禁会卡） |
| 入口脚本（`bootstrap.sh` 等） | 不得把 lib 实现内联回去（R1），不得重复定义 lib 的 `readonly` 常量（R3） |
| `.github/workflows/` | 改动提交后 **HTTPS/OAuth 推送会被拒（缺 workflow scope）**，必须用 SSH remote 推 |
| `patches/`、`kernel/` | 只由内核构建链路消费，改动走 `workflow_dispatch` 验证 |

### 提交与推送

- 提交信息用 Conventional Commits，P0 级修复写成 `fix(P0): …`；纯文档/CI 变更可加 `[skip ci]`。
- **不要自动 `git push`**：推到远端需人工确认。
- 改完 shell 后先跑门禁，再交给人工验收；本机没跑通不推。

### 运行时事实（排查时别先怀疑脚本）

- `run` 失败即失败（保留 stderr 便于观测）；`run_ok` 吞失败与 stderr（清理/探测用）。两者不可混用。
- `deploy_singbox.sh` 与 `cleanup.sh` 共用一把锁 `/var/lock/vpnmax-system.pid`，并发执行会互斥。
- `vendor/sb.sh` 是**冻结**的上游快照 + 本地补丁层，落后上游是策略而非缺陷；是否升级的判断条件见 `tools/check-upstream-drift.sh` 输出。
- 真实部署只能在 VPS 上验证，CI 的 smoke 只覆盖 `--dry-run` 与 `verify.sh`。
