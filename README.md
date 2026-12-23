<p align="center">
  <img src="https://img.shields.io/badge/license-GPLv3-green" alt="license">
  <img src="https://img.shields.io/badge/platform-Debian%2FUbuntu-orange" alt="platform">
  <img src="https://img.shields.io/badge/service-sing--box-blue" alt="sing-box">
  <img src="https://img.shields.io/github/actions/workflow/status/ccAzy/vpnmax/test.yml?branch=main&label=tests" alt="tests">
  <img src="https://img.shields.io/github/actions/workflow/status/ccAzy/vpnmax/build-bbrv3.yml?branch=main&label=BBRv3%20kernel" alt="BBRv3 kernel build">
</p>

<h1 align="center">vpnmax</h1>
<p align="center"><strong>新手友好的 sing-box VPS 一键部署脚本。</strong></p>

<p align="center">基于 <a href="https://github.com/yonggekkk/sing-box-yg">yonggekkk/sing-box-yg</a> 和 <a href="https://github.com/byJoey/Actions-bbr-v3">byJoey/Actions-bbr-v3</a> 的集成、改造与安全加固。</p>

<p align="center"><a href="CHANGELOG.md">更新日志</a> · <a href="SKILL.md">SKILL.md（AI agent 速查）</a> · <a href="AGENTS.md">AGENTS.md（仓库约定）</a></p>

---

## 先看这里

vpnmax 用来在 Debian/Ubuntu VPS 上快速部署代理节点，并自动完成：

- BBRv3 和基础网络优化（幂等，重跑自动跳过）
- sing-box 节点安装
- VLESS、VMess、Hysteria2、Tuic5、AnyTLS 协议配置
- Hysteria2/Tuic5 端口跳跃（重跑前自动清理过期跳跃段 NAT 残留）
- Argo 临时隧道 + **三级自愈保活**：进程挂掉重启、隧道僵死探测后自动重连换新域名、新域名自动同步进订阅
- WARP 域名分流
- **IPv4 锁定**：入口 IP 走 SB 15-1 切换（订阅 `server:` 用 IPv4）；出口 `route/outbounds/dns` 每次部署都幂等对齐为 `prefer_ipv4`（`jq` 原子写 + 备份，`sb-yg` 重建回退 `prefer_ipv6` 会被自动纠回）；`gai.conf` 单行幂等；`sing-box 1.12+ legacy` 兼容（`ENABLE_DEPRECATED...`）
- Clash/Mihomo、Sing-box 和通用订阅生成（**订阅端口重跑保持不变**，客户端地址长期有效）
- **内核默认跟随上游最新**（`VPNMAX_SINGBOX_PIN=x.y.z` 可冻结）；能否使用由真实
  `sing-box check` 解析判定，不看版本号
- 防主动探测和安全清理

建议 VPS 至少有 1GB 内存。512MB 也可以尝试，但同时运行 BBRv3、Argo、WARP 和 sing-box 时更容易内存不足。

目标系统需要：

- Debian/Ubuntu 或兼容 apt 的系统
- root 权限
- systemd
- `x86_64` 或 `aarch64` 架构
- `/boot` 至少约 200MB 可用空间

---

## 三步一键部署

公开仓库后，三步命令都可以直接执行，不需要克隆仓库：

### 锁定版本 / 可复现安装（可选）

上面的命令跟随 `main`（永远最新）。要复现某次验证过的版本，把 `main` 换成同一个
commit SHA 或 tag，并让 `VPNMAX_RAW` 指向同一个 ref（单文件模式会从这个源自举
`lib/boot.sh` 与各模块，哈希链逐文件校验；主源不可达时回落的 jsDelivr 镜像也跟随同一 ref，
不会悄悄跳回 `main`）：

```bash
REF=<commit-sha-或-tag>
VPNMAX_RAW="https://raw.githubusercontent.com/ccAzy/vpnmax/$REF" \
  bash <(curl -fsSL "https://raw.githubusercontent.com/ccAzy/vpnmax/$REF/deploy_optimize.sh")
# 重启后同样锁定版本部署 sing-box：
VPNMAX_RAW="https://raw.githubusercontent.com/ccAzy/vpnmax/$REF" \
  bash <(curl -fsSL "https://raw.githubusercontent.com/ccAzy/vpnmax/$REF/deploy_singbox.sh")
```

`bootstrap.sh` / `cleanup.sh` / `verify.sh` 同理。不要只锁入口 URL 却让 `VPNMAX_RAW`
留在 `main`：入口内嵌的 `VPNMAX_BOOT_SHA256` 锚定的是它自己那个提交的 `lib/boot.sh`，
滚动升级后会因哈希不一致而拒绝加载（fail-closed，这是有意设计）。

### 1. 准备环境

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ccAzy/vpnmax/main/bootstrap.sh)
```

### 2. 优化系统

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ccAzy/vpnmax/main/deploy_optimize.sh)
```

这一步会：

- 检查系统、架构、内存和 `/boot` 空间
- 安装并校验 BBRv3 内核
- 优化 TCP/UDP 和 fq
- 智能带宽调优（自动测速 + 按区域算 buffer）
- 亚太线路大 buffer 优化
- 优化网卡和多队列
- 设置系统资源限制
- 检查 GRUB
- 默认自动重启 VPS

SSH 断开是正常现象。重启后重新连接即可。

不想自动重启时：

```bash
bash deploy_optimize.sh --no-reboot
```

自定义调优模式：

```bash
# 默认：自动测速 + 按区域算 buffer
bash deploy_optimize.sh

# 亚太固定档（wmem 12MB / rmem 32MB）
VPNMAX_BUFFER_MODE=apac bash deploy_optimize.sh

# 跳过智能调优，保持原有默认值
VPNMAX_BUFFER_MODE=default bash deploy_optimize.sh

# 手动指定带宽（跳过测速）
VPNMAX_BANDWIDTH=5000 bash deploy_optimize.sh
```

只想检查参数和环境：

```bash
bash bootstrap.sh --check-only
bash bootstrap.sh --dry-run
bash deploy_optimize.sh --dry-run
```

需要锁定 BBRv3 内核版本时：

```bash
bash deploy_optimize.sh VERSION_PIN=x.y.z
```

内核下载失败、Release 缺少 `SHA256SUMS`、清单中没有该 `.deb` 或摘要不匹配时，脚本会停止，
**不会** `dpkg -i` 未校验的内核。Release 工作流会为每个标签生成并上传 `SHA256SUMS`
（覆盖该标签全部 `.deb` 与 `.config`）。迁移期旧 Release 尚无清单时，只有显式设置
`VPNMAX_ALLOW_UNVERIFIED_KERNEL=1` 才允许继续，并会写审计告警。

### 3. 重启后部署 sing-box

服务器重启后重新 SSH 登录，再执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ccAzy/vpnmax/main/deploy_singbox.sh)
```

脚本会自动安装 sing-box、生成订阅、配置端口跳跃、Argo、WARP 和防火墙规则。完成后会直接在终端打印订阅链接。

把打印出的订阅链接导入以下客户端即可：

- Clash Verge / Mihomo Party / Karing / V2rayN
- sing-box 客户端
- 其他支持对应订阅格式的客户端

---

## 默认不封锁 VMess 明文端口（限速 / 防探测链仍会启用）

默认情况下：

```text
VMESS_LOCK=off
```

此时**不会**对明文 VMess 端口做公网 DROP：该端口直连可达（配合密钥登录/关闭密码登录已足够安全）。适合使用 6688 等非默认 SSH、仅密钥登录、无其他暴露面、希望节点全通的场景。

注意 `VMESS_LOCK=off` 只关掉这一条 DROP，不代表「没有防火墙」：部署仍会启用独立命名链
`VPNMAX_ANTIPROBE`（TCP/UDP 代理端口 hashlimit 限速、单 IP 连接数上限、SSH 爆破防御）与
`VPNMAX_PORTHOP`（Hysteria2/Tuic5 端口跳跃 DNAT）。`verify.sh` 会分别检查这两条链。

如果你希望额外启用防主动探测（封锁明文 VMess 公网端口，仅 Argo 回环可达）：

```bash
VMESS_LOCK=on bash deploy_singbox.sh
```

---

## 部署后检查

本机检查：

```bash
bash verify.sh
```

从公网检查订阅：

```bash
SERVER_IP="你的服务器IP" bash verify.sh
```

检查内容包括：

- **时间同步**：`chrony Leap Normal` **且已选中参考源**（Reference ID 不以 `.` 开头）/ `System clock synchronized` / `ntpdate` 偏移（P0，Reality/VMess 对时；只看 Leap 会假绿灯）
- **IPv4 锁定**：`gai.conf 单行 / legacy env / 出口 route/outbounds/dns 为 prefer_ipv4` + **订阅入口 IP 已切 IPv4**（JP/HK 订阅回退根因）
- sing-box 是否安装和运行
- **内核与配置配对**：实跑 `sing-box check -c sb.json`（不看版本号——版本号会误杀可用组合，
  也会放过「版本够新但配置真坏」）
- BBRv3 是否存在
- fq 和网卡优化状态
- 持久化网络调优服务
- TCP/UDP 端口监听
- 端口跳跃链（含 `DNAT 指向` 是否对准当前 TUIC 端口）
- **PREROUTING 是否有残留过期端口跳跃段**（防止 hy2/tuic 端口跳跃握手无响应）
- **TUIC 单点污染**：`40254` 已知污染端口黄灯 + `127.0.0.1 TUIC 回环 204` 自检（区分本机坏 vs 外网墙）
- 防主动探测链
- VMess 明文端口锁定（默认 off，开启时才会检查）
- Argo 隧道（HTTP 4xx 视为可达，仅超时才报不可达，避免误报）
- 三种订阅链接（含订阅端口是否可访问）
- WARP 域名分流（`sb.json` 里域名规则条数 + 是否指向非 direct 出口）

---

## 管理节点

部署完成后可以使用：

```bash
sb
```

通过 `sb` 可以管理协议、端口、订阅、Argo、WARP 和 sing-box 服务。

网络调优服务：

```bash
systemctl status vpnmax-net-tuning.service
journalctl -u vpnmax-net-tuning.service --no-pager
```

部署日志：

```text
/var/log/vpnmax-optimize.log
/var/log/vpnmax-optimize-manifest.log
/var/log/vpnmax-singbox-manifest.log
/var/log/vpnmax-sbfeed.log        # sb 交互诊断日志：已脱敏(UUID/节点链接/token URL)、权限 0600
```

---

## 强制重跑部署

需要重新执行一遍 sing-box 部署（如更换配置、恢复现场状态）时：

```bash
bash deploy_singbox.sh --force
# 等价 rm -f /etc/.vpnmax-singbox && bash deploy_singbox.sh
# 裸装：bash <(curl -fsSL https://raw.githubusercontent.com/ccAzy/vpnmax/main/deploy_singbox.sh) --force
```

旧写法 `rm -f /etc/.vpnmax-singbox && bash deploy_singbox.sh` 仍可用，`--force` 是同一逻辑的显式开关，会强制对齐 `sb.json/iptables/订阅` 三处（专治 `vi sb.json` 后被 `@reboot 9-1` 刷回来的岔裂）。

脚本已处理重跑稳定性的几个坑：

- **不会卡死**：sb 菜单投喂有 timeout + 结束清理残留进程兜底
- **订阅端口保持不变**：重跑复用已有订阅端口，客户端订阅地址长期有效（`RESET_SUB=1` 强制轮转除外）
- **幂等清理跳跃段 NAT 残留**：重跑前自动清掉过期端口跳跃规则，不影响 hy2/tuic
- **时间自动对准**：首次部署即装 `chrony` 国内源（阿里云/cn.pool），`verify.sh` 会验 `Leap Normal` 且已选中参考源，杜绝 `bad timestamp` 全不通
- **重复跑安全**：BBRv3 等系统优化幂等，已生效自动跳过

### 订阅暴露后一键轮转

默认重跑会**复用**旧订阅（`http://IP:port/token` 不变）。若链接暴露想换新：

```bash
RESET_SUB=1 bash deploy_singbox.sh
# 或 bash deploy_singbox.sh --reset-sub
```

旧链接（旧端口）立即失效，新订阅用**新端口**重新生成；`token` 就是节点 UUID，**不会**随轮转改变
（要换 UUID 需在 `sb` 里重新生成节点，全部客户端需重配）。TUIC 默认端口 `54321`（`40254` 已知易被限速，
`verify.sh` 会黄灯提醒）。

## 重复执行与并发

**幂等**：重跑自动跳过已完成步骤；订阅端口保持不变，客户端地址长期有效。

**并发保护**：同一台机器同时只能跑一个 vpnmax 实例，第二个会在启动时被拒并说明原因：

```
[x]   另一个 vpnmax 实例正在运行（PID 12345，锁：/var/lock/vpnmax-system.pid）
```

deploy / optimize / cleanup 共用同一把锁 —— 「部署跑到一半被清理」是最危险的组合。
进程被强杀后残留的锁会在下次运行时自动接管，不需要手动删文件。

**网络兜底**：单文件运行时，入口脚本用**内嵌的 `VPNMAX_BOOT_SHA256`** 校验下载的 `boot.sh`
（只接受 `raw.githubusercontent.com/ccAzy/vpnmax/<ref>` 与 `cdn.jsdelivr.net/gh/ccAzy/vpnmax@<ref>`
两种 https 形态，禁止 http/`..`/前缀拼接），通过后才 `source`；`lib/` 与第三方二进制的
后续下载同样走严格白名单并在 `raw.githubusercontent.com` 与 `cdn.jsdelivr.net` 之间回落。
下载带 `--connect-timeout`，网络不通时 20 秒内给出明确结论，不会让终端长时间无输出地干等。

---

## 项目结构（lib 唯一源码；单文件运行时自举）

`lib/` 是**唯一源码**：入口脚本只做「引导 + 编排」，不再各自抄一份内联实现。
`curl | bash` 单文件模式由 `lib/boot.sh` 在运行时把 `lib/`（与 `vendor/`）取回到
`/usr/local/lib/vpnmax/` 再加载 —— 单文件与仓库模式跑的是同一份代码。

```
lib/boot.sh        # 引导层：定位 lib 来源，缺失则自举取回（全项目唯一的引导代码）
lib/common.sh      # 日志/颜色/run 与 run_ok/BASE_PACKAGES+chrony/gai.conf/并发锁 vpnmax_lock
lib/time.sh        # ensure_time_sync
lib/hardening.sh   # 安全 sysctl（网络感知 RA）+ systemd LimitNOFILE
lib/optimize.sh    # BBRv3 + sysctl/ethtool/qdisc（按内存分级）+ 智能带宽/亚太调优
lib/firewall.sh    # VPNMAX_* 链 + 跳跃 DNAT + 清理
lib/singbox.sh     # sb_feed / sb 安装
lib/subscription.sh# KEEP_PORT + RESET_SUB
lib/argo.sh        # Argo + keepalive v3
lib/warp.sh        # WARP + 分流
lib/verify/        # verify 侧 time/tuic 回环 204
```

两档执行包装，语义分开、不要混用：`run` 失败即失败（部署动作，保留 stderr 可观测），
`run_ok` 吞失败与 stderr（清理/探测）。

改 1 个端口/1 个协议只动 1 个 `lib/*.sh`。门禁：`python tools/check-lib-integrity.py`
—— 禁止内联兜底回归、禁止重复定义 lib 的 `readonly` 常量、全量 `bash -n`。

### 本地门禁（开发者 / AI agent）

改完代码先跑一条命令，口径与 CI 一致（bats + shellcheck + lib 完整性 + 工作流自检）：

```bash
bash tools/run-tests.sh              # 全跑
bash tools/run-tests.sh --tests-only # 只跑单元测试（秒级）
```

> 改过 `lib/` 或 `vendor/` 之后，先运行 `python3 tools/update-boot-hashes.py`：
> 它会重算 `lib/boot.sh` 的 `VPNMAX_MODULE_SHA256`（全部模块+vendor 文件哈希）与
> `BOOT_SHA256`，并把信任锚同步进 5 个入口脚本；同时记得 bump `VPNMAX_LIB_REV`。
> 门禁 R7d 会拒绝「模块内容与固定表不一致」的提交。单文件模式信任链为：
> 入口 `VPNMAX_BOOT_SHA256` → `boot.sh` → `VPNMAX_MODULE_SHA256` → 实际文件。

> **Windows/MSYS 注意**：默认 locale 不是 UTF-8，直接 `bats tests/` 会把中文测试名编坏，报 `bats: unknown test name` 并且只执行个位数（实测 4/49；CI 是 Ubuntu，所以从 CI 看不出来）。`tools/run-tests.sh` 会自动挑一个可用 UTF-8 locale；手动跑时用 `LC_ALL=C.UTF-8 bats tests/`。
>
> 工作流自检 `python3 tools/check-workflows.py` 需要 PyYAML（`apt-get install -y python3-yaml` / `pip install pyyaml`），
> 会解析 `.github/workflows/*.yml`（含重复 key 检测）、把每个 `run:` 块单独过 `bash -n`、并拒绝未 pin 到 40 位 commit SHA 的 `uses:`。
> CI 的 `test` job 与本地 `tools/run-tests.sh` 都会跑它；另有每周一次的 `上游漂移巡检` 工作流只报告 `tools/check-upstream-drift.sh` 的结果，不自动升级。

仓库级约定（高风险/禁改目录、提交与推送规则）见 [AGENTS.md](AGENTS.md)。

---

## Argo 临时隧道自动恢复

Argo 临时隧道（trycloudflare.com 域名）掉线或僵死时，服务器上的保活脚本（每 3 分钟）会自动处理：

1. cloudflared 进程挂掉 → 自动重启
2. 进程在但隧道探测无响应（连续两次 HTTP 失败，防误判）→ 判定僵死 → 自动重连
3. 重连后换新域名 → 自动刷新本地订阅（jhsub/clmi/sbox 全部指向新域名）

> 注意：临时隧道换域名后，客户端需要**重新拉一次订阅**才能拿到新域名。期望域名永久不变的话，可使用 Cloudflare 固定隧道（sb 菜单 3 → 3 → 2）。

---

## 旧服务器清理（彻底卸载）

想换自己部署的节点面板、不再用本脚本时，先预览再执行：

```bash
bash cleanup.sh --force --dry-run
```

确认无误后执行：

```bash
bash cleanup.sh --force
```

交互式清理：

```bash
bash cleanup.sh
```

清理脚本会先把防火墙规则备份到：

```text
/var/backups/vpnmax/
```

它只清理 vpnmax 自己的配置、服务、订阅进程、网络调优服务和 `VPNMAX_*` 独立防火墙链，不会按关键词全局删除 Docker、fail2ban 或其他程序的规则。

卸载后即回到干净状态，可直接部署你自己的面板（3x-ui、marzban 等）。卸载清单：

- 服务：sing-box / sb / xr / cloudflared / 网络调优 / iptables 恢复 unit（含 drop-in 注入的环境变量，不会污染你自建的同名服务）
- 文件：`/etc/s-box`（含 sing-box 二进制、证书私钥、sb.json）、`/usr/bin/sb`、`/root/websbox`、保活/调优脚本、`/var/log/vpnmax-*.log` 全部日志（sbfeed 日志已脱敏且 0600，其余仅留版本/哈希/来源，不记 token）
- 防火墙：`VPNMAX_*` 独立链 + 端口跳跃 DNAT + sysctl 加固文件；不碰 fail2ban/Docker 等第三方规则
- 定时任务：仅删 vpnmax/sb 自己的 crontab 条目

有意保留（对新面板有益，无需卸）：BBRv3 内核与网络优化、`gai.conf` IPv4 优先、`/var/backups/vpnmax` 防火墙备份（确认新面板正常后可手动删）。

---

## 常见问题

### BBRv3 安装失败

先检查 `/boot`：

```bash
df -h /boot
dpkg --list | grep linux-image
```

然后可以删除标记重试：

```bash
rm -f /etc/.vpnmax-optimized
bash deploy_optimize.sh
```

不要绕过 SHA256 校验。

### 协议连接不上

```bash
pgrep -af sing-box
ss -tlnp | grep sing-box
ss -ulnp | grep sing-box
journalctl -u sb -n 100 --no-pager
bash verify.sh
```

如果只是公网连接失败，还要检查云厂商安全组、VPS 防火墙、运营商线路和端口限制。

### 订阅更新失败

```bash
cat /etc/s-box/subport.log
cat /etc/s-box/subtoken.log
ss -tlnp | grep busybox
curl -v http://127.0.0.1:订阅端口/token/clmi.yaml
```

如果本机能访问、手机不能访问，通常是运营商拦截高端口 HTTP 订阅或公网防火墙限制。

---

## 重要限制

- 服务器优化不能保证所有运营商线路都变快；绕路、丢包、拥塞和商家限速需要实际测速。
- Argo 临时隧道没有固定 SLA，不等于永久稳定线路（已有自动保活，换域名后客户端需重新拉订阅）。
- WARP 和域名分流属于可选增强功能，失败不一定代表核心节点部署失败。
- **订阅链接是明文 HTTP**（`http://IP:端口/token/...`）：token 在路径里、内容不加密，
  链路上的旁观者/中间人可读取或篡改。仅适合自己可控的网络；链接暴露后请 `RESET_SUB=1`
  轮转（见上文），需要 TLS 时改用 Argo/HTTPS 入口（TLS 由 Cloudflare 边缘终结）。
- 验证状态（**2026-11-15 更新**，2026-12-23 补充）：
  - **2026-12-23**：7.4.0 内核的 4 个 Release（x86_64 / arm64 × standard / max）构建成功并回填
    `SHA256SUMS`；四道本地门禁（bats 49 条 / shellcheck / R1–R7d / 工作流自检）与 CI
    （`test` + `smoke`）全绿。CI 仍只覆盖 `--dry-run` 与 `verify.sh`，**不包含真实部署**。
  - **Debian 12：虚拟机全流程实测** —— bootstrap → deploy_optimize → deploy_singbox → verify → cleanup
    全部跑通（`verify.sh` 39 项 0 失败、cleanup 后进程/端口/防火墙链/文件全 0），
    内核按最新（1.14.4）安装、`sing-box check` 通过、五协议端口齐全、订阅返回 200。
    期间修掉的缺陷见 `CHANGELOG.md`（订阅全空、时间假绿灯、cleanup 中途退出、verify 漏进程、并发无互斥等）。
  - **Ubuntu 22.04：真机实测** —— 第 1 步（内核安装 / 网络调优 / GRUB 默认项 / 自动重启）
    在 QQ、QQ2 两台真机多次跑通（含慢速链路断点续传）。
  - **Ubuntu（CI smoke job，ubuntu-latest）** —— 四个入口 `--dry-run` 全部 exit 0、
    dry-run 契约（前后快照一致）成立、`verify.sh` 在未部署机器上结构化报错且不崩。
    这是 CI 每次提交都跑的部分，**不包含真实部署**。
  - **仍未实机验证**：arm64、BBRv3 内核**启动**（虚拟机虚拟 APIC 下会 panic，只有真机能验），
    以及需要外网的 Argo / WARP 完整链路。

---

## vpnmax 相对上游的增量（融合说明）

- **sb 零上游**：`vendor/sb.sh` 入仓，部署优先本地拷贝，缺失才回退自家 raw，全程 SHA256 校验；`SB_URL` 已指向自家仓库。
  - 注意：`vendor/` 目前只有 `sb.sh`。`acme.sh` / `CFwarp.sh` / `bbr.sh` / `sbwpph` **尚未入仓**，用到这些功能时仍会实时拉取上游，详见 `vendor/README.md` 的“未入仓清单”。
- **BBR 内核自供**：流水线在 `.github/workflows/build-bbrv3.yml`（每日定时构建发 release）；`kernel/` 只是构建工作目录（clone 的内核源码与 deb 不入仓）。部署默认从本仓 release 拉 deb，首个构建落地前桥接回退老仓（warn 标明）。
- **智能带宽调优**：移植自 byJoey，自动测速 + 按区域（亚太/美欧）+ 内存上限动态算 TCP buffer，`VPNMAX_BUFFER_MODE` 可控。
- **出口 prefer_ipv4 常态化**：不再仅 `--force` 才修，幂等对齐。
- **verify 1c 回归**：SSH/旧残留/内核/cloudflared pin 版/订阅-隧道一致性。

## 架构原则：鱼缸论（ frozen vs 活水）

- **冻结层（鱼缸造景， ours，可回滚）**：`vendor/sb.sh`（pin 死）、BBRv3 补丁（pin 在**仓库根** `patches/`）、内核配置基线（**仓库根** `x86-64.config` / `arm64.config`）、本仓全部脚本逻辑。只在我们主动决定时才 re-pin，任何时候能回滚。
- **活水层（大厂维护，拿现成的）**：sing-box / cloudflared / WARP 客户端——官方有专业团队编译维护，比我们自己编更稳；部署时从官方取并做 **SHA256 硬校验**（cloudflared = 版本 pin + 内置双架构摘要；sing-box 内核 = GitHub Release API 官方 digest 或 `VPNMAX_SINGBOX_SHA256_*` 覆盖；geoip/geosite = MetaCubeX Release 官方 digest），校验失败拒绝安装，绝不自建编译。
- **内核是例外中的例外**：BBRv3 补丁不在主线内核里，官方不出货——流水线每天拉 kernel.org 最新版 + 打我们冻结在根目录 `patches/` 的补丁，正好是“活水底料 + 冻结配方”。哪天主线自带 BBRv3，流水线即可退役。

## 感谢

vpnmax 在以下项目的基础上进行集成、改造和安全加固：

- [yonggekkk/sing-box-yg](https://github.com/yonggekkk/sing-box-yg) — sing-box 管理脚本和部署思路
- [byJoey/Actions-bbr-v3](https://github.com/byJoey/Actions-bbr-v3) — BBRv3 内核构建与调优

vpnmax 主要增加了固定提交校验、强制 SHA256、独立防火墙链、精确清理、默认安全策略、智能带宽调优和部署后验证。

Argo 隧道和 WARP 服务由 [Cloudflare](https://www.cloudflare.com/) 提供。

---

## 许可证

GPLv3
