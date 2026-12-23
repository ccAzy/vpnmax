#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# ===================================================================
# vpnmax — 部署后验证脚本
# 检查 sing-box 进程、端口、独立防火墙链、Argo 隧道、订阅链接、域名分流
#
# 与旧版差异：验证独立命名链（VPNMAX_PORTHOP / VPNMAX_ANTIPROBE）是否存在，
#   不再 grep 全局 INPUT/PREROUTING 规则（旧法易误判/误删第三方规则）。
# 用法: bash verify.sh [SERVER_IP]
# ===================================================================
set -euo pipefail

# ── lib 加载：唯一源码在仓库 lib/；curl|bash 单文件模式自动自举取回，不再有内联副本 ──
VPNMAX_SCRIPT_DIR="${VPNMAX_SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd)}"
# shellcheck disable=SC2034 # lib/*.sh 经 SCRIPT_DIR 定位仓库内 vendor/
SCRIPT_DIR="$VPNMAX_SCRIPT_DIR"
# 仓库模式：直接用本地 lib/（开发 / 已 clone）
# 单文件模式：**每次都取最新 boot.sh**（只有几 KB）——再由它按版本戳决定要不要重拉模块。
#   旧写法只在 boot.sh 缺失时才下载 → 缓存一旦落地就冻结，lib 修复永远到不了线上（09-23 连踩两次）。
VPNMAX_LIB_HOME="${VPNMAX_LIB_HOME:-/usr/local/lib/vpnmax}"
# 自举信任锚：内嵌期望的 boot.sh 归一化哈希（与 lib/boot.sh 的 BOOT_SHA256 同值）。
# 必须用本文件里的常量校验，而不是下载文件自带的 BOOT_SHA256（那等于让下载物自证清白）。
# tools/check-lib-integrity.py R7c 强制 5 个入口与本锚一致。
VPNMAX_BOOT_SHA256="ec90778df54b1f1687ce1bb9ba75632825f07be1cc870c78a6f239b3cfb68d52"
# 严格 https 白名单 + 精确路径：禁止 http 明文、.. 穿越、前缀拼接。
vpnmax_boot_base_allowed() {
    local b="${1:-}"
    b="${b%/}"
    case "$b" in *..* | *[[:space:]]*) return 1 ;; esac
    [[ "$b" =~ ^https://raw\.githubusercontent\.com/ccAzy/vpnmax/[A-Za-z0-9._-]+$ ]] && return 0
    [[ "$b" =~ ^https://cdn\.jsdelivr\.net/gh/ccAzy/vpnmax@[A-Za-z0-9._-]+$ ]] && return 0
    return 1
}
# 下载 boot.sh → 用入口内嵌的期望哈希校验 → 通过后才落盘。失败返回非 0。
vpnmax_fetch_boot() {
    local base primary mirror tmp got
    primary="${VPNMAX_RAW:-https://raw.githubusercontent.com/ccAzy/vpnmax/main}"
    primary="${primary%/}"
    # 镜像跟随主源的 ref（main / tag / commit），锁版本时不悄悄回落到 @main。
    case "$primary" in
    https://raw.githubusercontent.com/ccAzy/vpnmax/*) mirror="https://cdn.jsdelivr.net/gh/ccAzy/vpnmax@${primary##*/}" ;;
    *) mirror="" ;;
    esac
    for base in "$primary" ${mirror:+"$mirror"}; do
        if ! vpnmax_boot_base_allowed "$base"; then
            printf '[x] vpnmax: 引导源不在白名单（%s），已拒绝
' "$base" >&2
            continue
        fi
        tmp=$(mktemp "$VPNMAX_LIB_HOME/boot.sh.vpnmax.XXXXXX" 2>/dev/null) || return 1
        if curl -fsSL --connect-timeout 5 --max-time 20 "${base%/}/lib/boot.sh" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
            got=$(sed 's/^BOOT_SHA256=".*"/BOOT_SHA256=""/' "$tmp" 2>/dev/null | sha256sum 2>/dev/null | awk '{print $1}' || true)
            if [ "$got" = "$VPNMAX_BOOT_SHA256" ]; then
                mv -f "$tmp" "$VPNMAX_LIB_HOME/boot.sh"
                return 0
            fi
            printf '[x] vpnmax: boot.sh 哈希校验失败（期望 %s 实得 %s），拒绝执行
' "${VPNMAX_BOOT_SHA256:0:12}" "${got:-空}" >&2
        fi
        rm -f "$tmp" 2>/dev/null || true
    done
    return 1
}
if [ -r "$VPNMAX_SCRIPT_DIR/lib/boot.sh" ]; then
    . "$VPNMAX_SCRIPT_DIR/lib/boot.sh"
else
    mkdir -p "$VPNMAX_LIB_HOME" 2>/dev/null || true
    vpnmax_fetch_boot || {
        printf '[x] vpnmax: 无法获取可信引导脚本（检查网络，或改用 git clone 后运行）
' >&2
        exit 1
    }
    . "$VPNMAX_LIB_HOME/boot.sh" 2>/dev/null || {
        printf '[x] vpnmax: 引导脚本加载失败
' >&2
        exit 1
    }
fi
if [ "${BOOT_SHA256:-}" != "$VPNMAX_BOOT_SHA256" ]; then
    printf '[x] vpnmax: 引导脚本哈希与入口信任锚不一致，拒绝继续
' >&2
    exit 1
fi
vpnmax_load "$VPNMAX_MODULES_ALL $VPNMAX_MODULES_VERIFY" || {
    printf '[✗] vpnmax: 无法加载 lib（网络或仓库不可达）\n' >&2
    exit 1
}

SERVER_IP="${SERVER_IP:-${1:-}}" # 兼容两种用法：SERVER_IP=x.x.x.x bash verify.sh 或 bash verify.sh x.x.x.x
VMESS_LOCK="${VMESS_LOCK:-off}"

PASS=0
FAIL=0
# 「没这项可查」与「查了没通过」是两件事。
# 组件没部署（如 VMESS_LOCK=off、WARP 未装、TUIC inbound 不存在）时，
# 原来的做法是少算几项就完事——总数从 39 掉到 37，汇总仍报「全部通过」，
# 用户看不出「检查范围变小了」。这里显式计数并印出来。
SKIP=0
skip() {
    printf '%s[-]%s   %s
' "$CYAN" "$N" "$*"
    SKIP=$((SKIP + 1))
}

check() {
    local desc="$1"
    shift
    if "$@" 2>/dev/null; then
        ok "$desc"
        PASS=$((PASS + 1))
    else
        fail "$desc"
        FAIL=$((FAIL + 1))
    fi
    # 恒返回 0：脚本是 set -e，若这里返回 1，verify 会在「第一个失败项」当场退出，
    # 后面的检查一项都跑不到 —— 而验证脚本的价值恰恰是把问题一次全列出来。
    # 结果由 PASS/FAIL 计数与汇总段体现，不靠返回值。
    return 0
}

echo ""
echo "========================================="
echo "  vpnmax 部署验证"
echo "========================================="
echo ""

# 1. 基础
echo "--- 基础状态 ---"
check "sb 命令存在" command -v sb
SB_BIN=""
for _b in /usr/bin/sing-box /usr/local/bin/sing-box /etc/s-box/sing-box; do [ -x "$_b" ] && {
    SB_BIN="$_b"
    break
}; done
check "sing-box 二进制" [ -n "$SB_BIN" ]

# 内核能否解析当前配置——用真实解析器判定，不看版本号。
# 早先这里按「版本号 > 1.13 判失败」，实测 1.14.4 用真实 sb.json 跑 sing-box check 是通过的
# （旧 DNS 格式仍被接受，只要注入 ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS）。
# 硬编码版本号既会误杀可用版本，也挡不住「版本够新但配置真坏」。
if [ -n "$SB_BIN" ] && [ -f /etc/s-box/sb.json ]; then
    _SB_VER=$("$SB_BIN" version 2>/dev/null | awk '/version/{print $NF; exit}' 2>/dev/null || true)
    if _sb_out=$(ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true "$SB_BIN" check -c /etc/s-box/sb.json 2>&1); then
        ok "sing-box ${_SB_VER:-?} 能解析当前配置（sing-box check 通过）"
        PASS=$((PASS + 1))
    else
        fail "sing-box ${_SB_VER:-?} 无法解析 /etc/s-box/sb.json —— 节点起不来"
        printf '%s
' "$_sb_out" | grep -E 'FATAL|ERROR|decode|unknown field' | head -2 | sed 's/^/     /'
        warn "换一个能解析当前配置的内核版本，或升级 vendor/sb.sh（见 vendor/README.md）"
    fi
fi
check "/etc/s-box 目录" [ -d /etc/s-box ]

if command -v modinfo >/dev/null 2>&1; then
    if modinfo tcp_bbr 2>/dev/null | grep -qi 'bbr3\|bbr v3'; then
        ok "BBRv3 内核模块已就位"
        PASS=$((PASS + 1))
    else
        warn "tcp_bbr 为主线 BBRv1（未启用 BBRv3 内核，先执行 deploy_optimize.sh）"
    fi
else
    warn "modinfo 不可用，跳过 BBRv3 检测"
fi

IFACE=$(ip route 2>/dev/null | awk '/default/ {print $5; exit}' || true)
if [ -n "$IFACE" ] && command -v ethtool >/dev/null 2>&1; then
    if ethtool -k "$IFACE" 2>/dev/null | grep -q 'tx-udp-segmentation: on'; then
        ok "UDP 分段卸载已开启（Hy2/Tuic）"
        PASS=$((PASS + 1))
    else
        warn "UDP 分段卸载未开启或驱动不支持"
    fi
fi
if [ -n "$IFACE" ] && command -v tc >/dev/null 2>&1; then
    if tc qdisc show dev "$IFACE" 2>/dev/null | grep -qE '(^| )fq([ _]|$)'; then
        ok "默认网卡 fq 队列调度已启用"
        PASS=$((PASS + 1))
    else
        warn "默认网卡未检测到 fq 队列调度"
    fi
fi

# 调优参数落地：把 /etc/sysctl.d/99-vpnmax-brutal.conf 的每一项读回来核。
# 只查 BBR/fq 是不够的——sysctl --system 对「键不存在 / 模块未加载 / 被后序文件覆盖」
# 全都静默跳过，配置写着、内核里没生效，是这个层面最常见的问题。
_SYS_CONF="/etc/sysctl.d/99-vpnmax-brutal.conf"
if [ -f "$_SYS_CONF" ]; then
    _sys_n=0
    _sys_bad=""
    while IFS= read -r _line; do
        case "$_line" in '' | \#*) continue ;; esac
        _k=$(printf '%s' "$_line" | cut -d= -f1 | tr -d ' 	')
        _w=$(printf '%s' "$_line" | cut -d= -f2- | sed 's/[[:space:]]*#.*$//; s/^ *//; s/ *$//')
        [ -n "$_k" ] && [ -n "$_w" ] || continue
        _sys_n=$((_sys_n + 1))
        sysctl_expect "$_k" "$_w" || _sys_bad="$_sys_bad
      ${_k}（配置=$_w 实际=$(sysctl -n "$_k" 2>/dev/null || echo 读不到)）"
    done <"$_SYS_CONF"
    if [ -z "$_sys_bad" ]; then
        ok "内核调优 $_sys_n 项全部与配置一致（$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)/$(sysctl -n net.core.default_qdisc 2>/dev/null)）"
        PASS=$((PASS + 1))
    else
        warn "以下调优项未生效（配置与内核实际不符，共 $_sys_n 项里）：$_sys_bad"
        warn "排查：sysctl --system 2>&1 | grep 99-vpnmax-brutal ；注意 /etc/sysctl.d 按文件名排序，后序文件会覆盖前者"
    fi
else
    warn "未找到 $_SYS_CONF（未执行 deploy_optimize.sh？）"
fi
if systemctl is-active --quiet vpnmax-net-tuning.service 2>/dev/null; then
    ok "持久化网络调优服务运行中"
    PASS=$((PASS + 1))
    systemctl is-enabled --quiet vpnmax-net-tuning.service 2>/dev/null && ok "网络调优服务已启用(开机自启)" || warn "网络调优服务未 enable"
else
    warn "持久化网络调优服务未运行（可能尚未执行 deploy_optimize.sh）"
fi

# 防火墙持久化恢复单元（#2026-08-25：防重启后 VPNMAX_* 链丢失）
if [ -f /etc/systemd/system/vpnmax-netfilter-restore.service ]; then
    ok "vpnmax-netfilter-restore.service 存在"
    PASS=$((PASS + 1))
    systemctl is-enabled --quiet vpnmax-netfilter-restore.service 2>/dev/null && ok "防火墙恢复单元已启用" || warn "防火墙恢复单元未 enable"
else
    warn "未检测到 vpnmax-netfilter-restore.service（重启后端口跳跃/防探测规则可能不自动恢复）"
fi
# 日志轮转配置
if [ -f /etc/logrotate.d/vpnmax ]; then
    ok "日志轮转配置存在"
    PASS=$((PASS + 1))
else warn "未检测到 logrotate 配置"; fi

# 1a. sing-box 1.12+ legacy 环境变量（2026-08-27 JP/HK 崩溃根因）
echo "--- sing-box 兼容 ---"
if vpnmax_systemd_dropin_get sing-box Environment 2>/dev/null | grep -q "ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS"; then
    ok "sing-box legacy env 已注入"
    PASS=$((PASS + 1))
else warn "sing-box legacy env 缺失（1.12+ 会 FATAL 崩溃，需 ensure_singbox_legacy_env）"; fi
if grep -q "^precedence ::ffff:0:0/96 100" /etc/gai.conf 2>/dev/null && [ "$(grep -c "^precedence ::ffff:0:0/96 100" /etc/gai.conf 2>/dev/null)" -eq 1 ]; then
    ok "gai.conf IPv4 优先单行"
    PASS=$((PASS + 1))
else warn "gai.conf 重复或缺失 precedence ::ffff:0:0/96 100（去重后应为单行）"; fi
# IPv4 锁定校验（G2 vpnmax：目标 prefer_ipv4，与 7 台调优最佳状态对齐）
if [ -f /etc/s-box/sb.json ]; then
    _ipv4_bad=""
    _ipv4_bad+=$(jq -r '.route.rules[]? | select(.strategy != null and .strategy != "prefer_ipv4") | .strategy' /etc/s-box/sb.json 2>/dev/null | head -1 || true)
    _ipv4_bad+=$(jq -r '.outbounds[]? | select(.type=="direct" or .type=="socks") | select(.domain_strategy != "prefer_ipv4") | .type+":"+(.domain_strategy//"null")' /etc/s-box/sb.json 2>/dev/null | head -1 || true)
    _ipv4_bad+=$(jq -r '.dns.strategy? // empty | select(. != "prefer_ipv4")' /etc/s-box/sb.json 2>/dev/null | head -1 || true)
    if [ -z "$_ipv4_bad" ]; then
        ok "IPv4 锁定 prefer_ipv4 已生效（route/outbounds/dns）"
        PASS=$((PASS + 1))
    else warn "IPv4 未锁定: $_ipv4_bad 仍非 prefer_ipv4，重跑 deploy 即自动对齐"; fi
else warn "sb.json 不存在，跳过 IPv4 锁定校验"; fi
# 入口IP（订阅 server:）校验：server_ip.log 应为 IPv4，否则订阅入口仍是 v6，verify 会漏报
if [ -f /etc/s-box/server_ip.log ]; then
    _srv=$(cat /etc/s-box/server_ip.log 2>/dev/null | tr -d '[]' | tr -d '\r\n')
    if echo "$_srv" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
        ok "订阅入口IP已切 IPv4 ($_srv)"
        PASS=$((PASS + 1))
    else warn "订阅入口仍非 IPv4 ($_srv)，建议 sb→15→1 或 bash deploy_singbox.sh --force"; fi
else warn "server_ip.log 不存在，跳过入口IP校验"; fi

# 1c. 调优缺口回归（vpnmax G1/G3/G5/G6/G7：7 台实测缺口，只读告警）
echo "--- 调优缺口回归 ---"
# G1：SSH 加固（判定时必须用运行中的 /usr/sbin/sshd，裸 sshd 可能是 /usr/local 自编译版）
_SSHD_BIN="/usr/sbin/sshd"
[ -x "$_SSHD_BIN" ] || _SSHD_BIN="sshd"
# 必须先把输出收进变量，不能写成 `sshd -T | grep -q`：
# 脚本是 set -o pipefail，而 grep -q 一旦命中就立刻退出、关掉管道 →
# sshd 还在写 → SIGPIPE → sshd 退出码非 0 → pipefail 让整条管道失败 →
# if 走 else 分支，把「密码登录开着」误判成「已关」。
# 2026-11-16 YDL 实测：这台机器 root 密码登录是开着的，verify 却报「已关」。
_SSHD_DUMP=$("$_SSHD_BIN" -T -f /etc/ssh/sshd_config 2>/dev/null || true)
if [ -z "$_SSHD_DUMP" ]; then
    # 读不到 ≠ 已加固。原来这里也走 else，等于「查不到就算通过」。
    skip "G1: 读不到 sshd 生效配置，跳过 SSH 加固检查（无法判定）"
else
    if printf '%s
' "$_SSHD_DUMP" | grep -qi '^passwordauthentication yes'; then
        warn "G1: SSH 密码登录仍开着（应为 no）"
    else
        ok "G1: SSH 密码登录已关"
        PASS=$((PASS + 1))
    fi
    if printf '%s
' "$_SSHD_DUMP" | grep -qi '^permitrootlogin yes'; then
        warn "G1: PermitRootLogin 仍是 yes（应为 prohibit-password）"
    else
        ok "G1: root 仅密钥登录"
        PASS=$((PASS + 1))
    fi
fi
# G3：旧 ACVPN 残留
_G3_LEFTOVER=""
for _lf in /etc/sysctl.d/99-acvpn.conf /etc/sysctl.d/99-ACVPN-security.conf /etc/sysctl.d/99-ACVPN-brutal.conf /etc/systemd/system/sing-box.service.d/99-acvpn.conf; do
    [ -f "$_lf" ] && _G3_LEFTOVER="$_G3_LEFTOVER $_lf"
done
if [ -n "$_G3_LEFTOVER" ]; then warn "G3: 旧 ACVPN 残留未清:$_G3_LEFTOVER（重跑 deploy_optimize.sh 自动清）"; else
    ok "G3: 无旧 ACVPN 残留"
    PASS=$((PASS + 1))
fi
# G5：内核版本一致性（BBRv3-max 小版本漂移告警）
_KVER=$(uname -r 2>/dev/null || true)
if echo "$_KVER" | grep -q 'bbrv3'; then
    ok "G5: BBRv3 内核 $_KVER"
    PASS=$((PASS + 1))
else warn "G5: 当前内核非 bbrv3 ($_KVER)，需跑 deploy_optimize.sh"; fi
# G6：cloudflared 版本（pin 2026.8.3， drift 告警不强更）
_CF_BIN=""
for _cb in /etc/s-box/cloudflared /usr/local/bin/cloudflared; do [ -x "$_cb" ] && {
    _CF_BIN="$_cb"
    break
}; done
if [ -n "$_CF_BIN" ]; then
    _CF_VER=$("$_CF_BIN" --version 2>/dev/null | grep -oE '20[0-9.]+' | head -1 || true)
    if [ "$_CF_VER" = "2026.8.3" ]; then
        ok "G6: cloudflared $_CF_VER（已 pin）"
        PASS=$((PASS + 1))
    else warn "G6: cloudflared $_CF_VER 非 pin 版 2026.8.3（手动升级指引见 README）"; fi
else warn "G6: cloudflared 二进制缺失"; fi
# G7：订阅-隧道一致性（运行域名必须出现在 Argo 订阅产物里）
_RUN_DOM=$(grep -ao 'https://[a-z0-9.-]*\.trycloudflare\.com' /etc/s-box/argo.log 2>/dev/null | tail -1 | sed 's|https://||' || true)
if [ -n "$_RUN_DOM" ]; then
    _G7_OK=true
    for _sf in /etc/s-box/jhsub.txt /etc/s-box/jhdy.txt /etc/s-box/clmi.yaml /etc/s-box/sbox.json /etc/s-box/vm_ws_argols.txt; do
        if [ -f "$_sf" ] && grep -q 'trycloudflare' "$_sf" 2>/dev/null && ! grep -q "$_RUN_DOM" "$_sf" 2>/dev/null; then
            warn "G7: $_sf 仍是旧域名（运行域 $_RUN_DOM），keepalive 下轮补同步"
            _G7_OK=false
        fi
    done
    $_G7_OK && {
        ok "G7: 订阅与运行隧道域名一致 ($_RUN_DOM)"
        PASS=$((PASS + 1))
    }
else warn "G7: argo.log 无运行域名，隧道可能未启动"; fi
# 品牌切割回归：旧 vpnplus/ACVPN 资产应已被迁移，无残留
_MIG_OK=true
for _mf in /etc/systemd/system/vpnplus-net-tuning.service /etc/systemd/system/vpnplus-netfilter-restore.service /usr/local/sbin/vpnplus-argo-keepalive.sh /etc/logrotate.d/vpnplus /etc/systemd/system/sing-box.service.d/99-vpnplus.conf /etc/.vpnplus-optimized /etc/.vpnplus-singbox; do
    if [ -e "$_mf" ]; then
        warn "迁移残留: $_mf 仍存在（重跑 deploy 即接管清理）"
        _MIG_OK=false
    fi
done
for _mc in ACVPN_PORTHOP ACVPN_ANTIPROBE ACVPN_RSS; do
    if iptables -L "$_mc" -n >/dev/null 2>&1 || iptables -t nat -L "$_mc" -n >/dev/null 2>&1; then
        warn "迁移残留: 旧链 $_mc 仍存在（重跑 deploy 即拆除）"
        _MIG_OK=false
    fi
done
$_MIG_OK && {
    ok "品牌切割无残留（旧 units/链/marker 已接管）"
    PASS=$((PASS + 1))
}

# 1b. 时间同步（P0：Reality/VMess 握手对时，漂移>90s 全不通，但端口照常通）
if declare -F verify_time >/dev/null 2>&1; then verify_time; else
    echo "--- 时间同步 ---"
    if command -v chronyc >/dev/null 2>&1; then
        if chronyc tracking 2>/dev/null | grep -q 'Leap status.*Normal'; then
            ok "chrony 已同步（Leap Normal）"
            PASS=$((PASS + 1))
        else warn "chrony 未 Normal（$(chronyc tracking 2>/dev/null | grep 'Leap status' | head -1)）"; fi
        if chronyc sources -v 2>/dev/null | grep -q '\^'; then
            ok "chrony 源可达"
            PASS=$((PASS + 1))
        else warn "chrony 源不可达或未配置国内源"; fi
    else
        warn "chrony 未安装（时间漂移会导致 bad timestamp 全不通，建议 apt install chrony）"
    fi
    if timedatectl 2>/dev/null | grep -q 'System clock synchronized: yes'; then
        ok "System clock synchronized: yes"
        PASS=$((PASS + 1))
    else warn "System clock synchronized: no（timedatectl）"; fi
    _off=$(timeout 5 ntpdate -q ntp.aliyun.com 2>&1 | grep -oE 'offset .* sec' | head -1 || true)
    [ -n "$_off" ] && info "NTP 偏移: $_off"
fi

# 2. 进程
echo "--- 进程检查 ---"
# -x 按进程名（comm）精确匹配：旧的 -f 写法会被命令行里带 sing-box 字样的无关进程
# （tail -f /var/log/sing-box.log 等）假命中，和 cleanup/optimize 的 pkill -x 口径保持一致。
if pgrep -x sing-box >/dev/null; then
    ok "sing-box 进程运行中"
    PASS=$((PASS + 1))
    pgrep -ax sing-box 2>/dev/null | while read -r line; do info "$line"; done || true
else
    fail "sing-box 进程未运行"
    FAIL=$((FAIL + 1))
fi

# 3. 端口 + 独立防火墙链
echo "--- 端口与防火墙 ---"
PORTS=$(ss -tlnp 2>/dev/null | grep sing-box | awk '{print $4}' | grep -oE '[0-9]+$' | sort -n | tr '\n' ' ' || true)
if [ -n "$PORTS" ]; then
    ok "监听端口: $PORTS"
    PASS=$((PASS + 1))
else
    fail "未检测到 sing-box 监听端口"
    FAIL=$((FAIL + 1))
fi
if ss -ulnp 2>/dev/null | grep -q sing-box; then
    ok "UDP 端口监听正常（Hysteria2）"
    PASS=$((PASS + 1))
else warn "未检测到 UDP 端口"; fi

# 独立命名链存在性（vpnmax 防火墙设计核心）
if iptables -t nat -L "$CHAIN_PORTHOP" -n >/dev/null 2>&1; then
    ok "端口跳跃链 ${CHAIN_PORTHOP:-VPNMAX_PORTHOP} 存在"
    PASS=$((PASS + 1))
else warn "端口跳跃链不存在（可能未配置端口跳跃）"; fi
# PREROUTING 是否残留指向过期端口的孤立跳跃段规则（会导致 hy2/tuic 端口跳跃握手无响应）
# 注意：40000:42000 / 43000:45000 与 deploy_singbox.sh 顶部的 HOP_HY_RANGE / HOP_TU_RANGE 保持同步
HOP_LEAK=$(iptables -t nat -L PREROUTING -n --line-numbers 2>/dev/null | grep -E "DNAT|REDIRECT" | grep -E "40000:42000|43000:45000" | grep -v "VPNMAX_PORTHOP" | head -1 || true)
if [ -n "$HOP_LEAK" ]; then warn "检测到 PREROUTING 残留过期端口跳跃规则: $HOP_LEAK（重跑 deploy_singbox.sh 会自动清理）"; else
    ok "PREROUTING 无残留端口跳跃段"
    PASS=$((PASS + 1))
fi
if iptables -L "$CHAIN_ANTIPROBE" -n >/dev/null 2>&1; then
    ok "防探测链 ${CHAIN_ANTIPROBE:-VPNMAX_ANTIPROBE} 存在"
    PASS=$((PASS + 1))
else warn "防探测链不存在"; fi

# 计数助手：lib/verify/*.sh 里的检查函数用它回报结果，
# 否则 PASS/FAIL 会少算（原来靠内联副本自己 +1，删副本后要从这里补）
check_pass() {
    ok "$*"
    PASS=$((PASS + 1))
}
check_fail() {
    fail "$*"
    FAIL=$((FAIL + 1))
}

# 3b. TUIC 端口可用性（P0：40254 为已知易被墙端口）
verify_tuic # 唯一实现在 lib/verify/tuic.sh；此处不再留内联副本

if [ "$VMESS_LOCK" = "on" ]; then
    if iptables-save 2>/dev/null | grep -q '! -i lo'; then
        ok "VMess 明文端口公网封锁中"
        PASS=$((PASS + 1))
    else
        warn "未检测到 VMess 明文端口回环锁定规则"
    fi
else
    skip "VMESS_LOCK=off：跳过明文 VMess 公网封锁检查（默认不启用该策略）"
fi

# 3c. 三处对齐（sb.json vs clmi.yaml vs iptables）— 捕获 rn1 40254/54321 岔裂
# 自动化比对：sb.json 的每个 inbound 端口 是否等于 clmi.yaml 同名 proxy 的 port，且跳跃 DNAT 是否指向它
if [ -f /etc/s-box/sb.json ] && [ -f /etc/s-box/clmi.yaml ]; then
    echo "--- 三处对齐 ---"
    _align_ok=true
    while IFS='|' read -r _sb_port _sb_type; do
        [ -z "$_sb_port" ] || [ "$_sb_port" = "null" ] && continue
        # 跳过 vmess-argo 等 clmi 中 server 为 cloudflare 的项，只比直连
        _clmi_port=$(grep -A2 "type: $_sb_type" /etc/s-box/clmi.yaml 2>/dev/null | grep -oE 'port: [0-9]+' | head -1 | grep -oE '[0-9]+' || true)
        # 若 sb.json 某类型在 clmi 找不到（比如 argo），跳过
        [ -z "$_clmi_port" ] && continue
        if [ "$_sb_port" != "$_clmi_port" ]; then
            warn "三处岔裂: sb.json $_sb_type $_sb_port ≠ clmi.yaml $_clmi_port（订阅与监听不一致，客户端按订阅连会不通）"
            _align_ok=false
        fi
    done < <(jq -r '.inbounds[] | "\(.listen_port)|\(.type)"' /etc/s-box/sb.json 2>/dev/null || true)
    $_align_ok && {
        ok "sb.json 与 clmi.yaml 端口一致"
        PASS=$((PASS + 1))
    }
    # 额外：若 sb.json TUIC 已是 54321 但 iptables 仍指 40254，也算岔裂（上次 rn1 就是）
    _tu_now=$(jq -r '.inbounds[] | select(.type=="tuic") | .listen_port' /etc/s-box/sb.json 2>/dev/null || true)
    if [ -n "$_tu_now" ] && [ "$_tu_now" != "null" ] && ! iptables -t nat -L "$CHAIN_PORTHOP" -n 2>/dev/null | grep -q "to::${_tu_now}"; then
        warn "三处岔裂: iptables 跳跃未指向当前 TUIC $_tu_now（$CHAIN_PORTHOP 需 DNAT 43000:45000→:$_tu_now）"
    fi
fi

# 4. Argo
echo "--- Argo 隧道 ---"
if [ -f /etc/s-box/argo.log ]; then
    # 取最后一条（与 G7 / keepalive 的 get_url 同口径）：日志里若有历史域名，head -1 是旧域名。
    ARGO_URL=$(grep -ao 'https://[a-z0-9.-]*\.trycloudflare\.com' /etc/s-box/argo.log 2>/dev/null | tail -1)
    if [ -n "$ARGO_URL" ]; then
        ok "Argo 隧道: $ARGO_URL"
        PASS=$((PASS + 1))
        HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "$ARGO_URL" 2>/dev/null || echo "000")
        # 隧道代理的是 sing-box WS 服务：根路径 404/4xx 属正常响应（能拿到状态码=Cloudflare 边缘→隧道→本地链路通）
        # 只有 000（连不上边缘/超时）才算不可达
        if [ "$HTTP_CODE" != "000" ]; then
            ok "Argo 端点可达 (HTTP $HTTP_CODE，根路径无内容属正常)"
            PASS=$((PASS + 1))
        else warn "Argo 端点不可达"; fi
    else
        fail "argo.log 中未找到 trycloudflare.com URL"
        FAIL=$((FAIL + 1))
    fi
else
    fail "/etc/s-box/argo.log 不存在"
    FAIL=$((FAIL + 1))
fi

# Argo 自愈保活（v3）：脚本存在 + cron 每 3 分钟 + flock 依赖可用
if [ -x /usr/local/sbin/vpnmax-argo-keepalive.sh ]; then
    ok "Argo 保活脚本存在"
    PASS=$((PASS + 1))
    if crontab -l 2>/dev/null | grep -q 'vpnmax-argo-keepalive'; then
        ok "保活 cron 已注册(每3分钟)"
        PASS=$((PASS + 1))
    else warn "保活 cron 未注册"; fi
    command -v flock >/dev/null 2>&1 && ok "flock 可用(保活互斥)" || warn "flock 缺失(util-linux)"
else
    warn "Argo 保活脚本不存在（重跑 deploy_singbox.sh 可重建）"
fi

# 5. 订阅链接
echo "--- 订阅链接 ---"
if [ -f /etc/s-box/subport.log ] && [ -f /etc/s-box/subtoken.log ]; then
    SUBPORT=$(cat /etc/s-box/subport.log)
    SUBTOKEN=$(cat /etc/s-box/subtoken.log)
    ok "订阅端口: $SUBPORT"
    # 绑定地址必须是 0.0.0.0/[::]，不能只有 127.0.0.1——订阅链接印的是公网 IP，
    # 绑回环时客户端 ConnectionRefused，而只测 127.0.0.1 的检查一路绿灯。
    # 2026-11-16 YDL 重启后实测踩到：httpd 只绑 127.0.0.1，外网取不到订阅。
    _BIND=$(ss -tln 2>/dev/null | awk -v p=":$SUBPORT\$" '$4 ~ p {print $4}' | head -1)
    case "$_BIND" in
    127.0.0.1:* | \[::1\]:*)
        fail "订阅只绑定在回环地址（$_BIND）——公网客户端连不上，订阅链接等于废的"
        warn "修法：把启动命令里的 127.0.0.1: 去掉（busybox httpd -p PORT 即绑 0.0.0.0），重跑 deploy_singbox.sh --force"
        ;;
    "") warn "未读到订阅端口的监听地址（可能未启动）" ;;
    *)
        ok "订阅监听在 $_BIND（公网可达）"
        PASS=$((PASS + 1))
        ;;
    esac
    if [ -n "$SERVER_IP" ]; then
        for fmt in clmi.yaml sbox.json jhsub.txt; do
            # token 可能为空（sb 未生成 token 时订阅路径是 /<file>），不能硬拼出 //
            _sp="/${fmt}"
            [ -n "$SUBTOKEN" ] && _sp="/${SUBTOKEN}/${fmt}"
            # --noproxy：这里测的是「我们自己的服务器有没有在服务」，
            # 用户机器上残留 http_proxy 时请求会被送进代理，代理回 502，
            # 于是整项误判为不可访问（实测）——必须绕代理直连。
            HTTP_CODE=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "http://${SERVER_IP}:${SUBPORT}${_sp}" 2>/dev/null)
            # curl 失败时 %{http_code} 会输出 000；不要再 `|| echo 000`（会把两个 000 粘成 000000）
            [ -z "$HTTP_CODE" ] && HTTP_CODE=000
            if [ "$HTTP_CODE" = "200" ]; then
                ok "$fmt 可访问 (HTTP 200)"
                PASS=$((PASS + 1))
            else
                fail "$fmt 不可访问 (HTTP $HTTP_CODE)"
                FAIL=$((FAIL + 1))
            fi
        done
    else
        LOCAL_HTTP=000
        for fmt in clmi.yaml sbox.json jhsub.txt; do
            _sp="/${fmt}"
            [ -n "$SUBTOKEN" ] && _sp="/${SUBTOKEN}/${fmt}"
            # --noproxy：本机回环不能被 http_proxy 送进代理（否则测的是代理不是服务）
            LOCAL_HTTP=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "http://127.0.0.1:${SUBPORT}${_sp}" 2>/dev/null)
            [ -z "$LOCAL_HTTP" ] && LOCAL_HTTP=000
            [ "$LOCAL_HTTP" = "200" ] && {
                ok "$fmt 本机可访问 (HTTP 200)"
                break
            }
        done
        if [ "$LOCAL_HTTP" = "200" ]; then PASS=$((PASS + 1)); else
            fail "订阅服务未响应（本机 HTTP $LOCAL_HTTP）— 检查 busybox httpd"
            FAIL=$((FAIL + 1))
        fi
    fi

    # 订阅「能访问」不等于「内容可用」：sb 的订阅生成在某些菜单路径下会产出
    # port/uuid 全空的配置（链接形如 vless://@1.2.3.4:?），HTTP 照样 200。
    # 这里直接查内容里有没有空字段，避免「订阅打得开但导入后连不上」的假绿灯。
    if [ -f /etc/s-box/clmi.yaml ]; then
        _empty=$(grep -nE "^\s*(port|uuid):\s*$" /etc/s-box/clmi.yaml 2>/dev/null | head -3 || true)
        # grep -c 无匹配时会打印 0 但返回 1；不要再接 || echo 0，否则会输出两行 0 导致整数比较报错
        _badlink=$(grep -cE "://@?[0-9a-fA-F.:]*:\\?" /etc/s-box/jhsub.txt 2>/dev/null || true)
        _badlink=${_badlink:-0}
        if [ -n "$_empty" ] || [ "${_badlink:-0}" -gt 0 ]; then
            fail "订阅内容有空字段（clmi 空 port/uuid=${_empty:-无}；jhsub 残缺链接=${_badlink} 条）"
            warn "现象：订阅能打开，但导入客户端后节点无端口/UUID，连不上。重跑 deploy_singbox.sh --force 或手动 sb → 3 → 8 → 1 重新生成"
        else
            ok "订阅内容完整（port/uuid 非空，链接无残缺）"
            PASS=$((PASS + 1))
        fi
    fi
else
    fail "订阅配置文件缺失 (subport.log / subtoken.log)"
    FAIL=$((FAIL + 1))
fi

# 6. 域名分流
# 旧实现检查 /etc/s-box/sbwpph.json，但该文件在所有 sb.sh 版本里都不存在（属永久误报，一直 warn）。
# 改为检真实的部署配置 /etc/s-box/sb.json 里含 domain 的 route 规则数。
echo "--- 域名分流 ---"
_DY_CONF="/etc/s-box/sb.json"
if [ -f "$_DY_CONF" ] && command -v jq >/dev/null 2>&1; then
    # 只数 `.domain` 是错的：sb.sh 实际写的是 `domain_suffix`（还有 domain_keyword/domain_regex）。
    # 2026-11-16 YDL 实机实测：分流明明是好的（domain_suffix 19 个域名指向 socks-out），
    # 这里却数出 0 条并报「分流丢了」——假红灯把人引去查一个不存在的问题。
    _DYSEL='(.domain // .domain_suffix // .domain_keyword // .domain_regex) != null'
    DOMAIN_COUNT=$(jq "[.route.rules[]? | select($_DYSEL)] | length" "$_DY_CONF" 2>/dev/null || echo "?")
    # 再确认这些规则真的指向非 direct 出口（指向 direct 等于没分流）
    DOMAIN_ROUTED=$(jq "[.route.rules[]? | select($_DYSEL) | select((.outbound // \"\") != \"\" and (.outbound // \"\") != \"direct\")] | length" "$_DY_CONF" 2>/dev/null || echo 0)
    if [ "$DOMAIN_COUNT" != "0" ] && [ "$DOMAIN_COUNT" != "?" ]; then
        ok "域名分流已配置（域名规则 ${DOMAIN_COUNT} 条，其中指向非 direct 出口 ${DOMAIN_ROUTED} 条）"
        PASS=$((PASS + 1))
    else
        # 真跑一次判据（与 lib/warp.sh:setup_domain_routing 同口径），
        # 不能用未定义的变量——那样永远走 skip，把真问题当「没部署」放过。
        if [ -f /etc/s-box/sbwpph ] && pgrep -f sbwpph >/dev/null 2>&1; then
            warn "未检测到域名分流规则（WARP 进程在跑，但 sb.json 里没有 domain 规则——分流丢了）"
        else
            skip "未检测到域名分流规则（WARP 未运行，域名分流本就未启用）"
        fi
    fi
else
    warn "无法检测域名分流（/etc/s-box/sb.json 缺失或缺少 jq）"
fi

echo ""
echo "========================================="
echo -e "  通过: ${GREEN}${PASS}${N} / 失败: ${RED}${FAIL}${N} / 跳过: ${CYAN}${SKIP}${N}"
[ "${SKIP:-0}" -gt 0 ] && info "  跳过 = 该组件未部署或未启用（不是故障）；跳过越多，本次体检覆盖越少"
echo "========================================="
[ $FAIL -eq 0 ] && echo -e "${GREEN}部署验证全部通过。${N}" || {
    echo -e "${RED}存在失败项，请按上方提示排查。${N}"
    exit 1
}
