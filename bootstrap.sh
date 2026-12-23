#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# ===================================================================
# vpnmax — 环境准备与依赖检查
# 用法:
#   bash bootstrap.sh [选项]        # 仓库模式 / 已下载
#   bash <(curl -fsSL https://raw.githubusercontent.com/ccAzy/vpnmax/main/bootstrap.sh) [选项]   # 一键
#
# 参数: bash bootstrap.sh [--dry-run] [--check-only]
#
# 只负责准备 Debian/Ubuntu VPS 的基础工具，不安装内核、不部署 sing-box、
# 不修改防火墙、不重启机器。
# ===================================================================
set -euo pipefail

# shellcheck disable=SC2034 # 本文件只放"配置常量 + 编排"，常量由 lib/*.sh 在运行时消费（跨文件）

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
vpnmax_load "$VPNMAX_MODULES_ALL" || {
    printf '[✗] vpnmax: 无法加载 lib（网络或仓库不可达）\n' >&2
    exit 1
}

DRY_RUN=false
CHECK_ONLY=false
FORCE=false
for arg in "$@"; do
    case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --check-only) CHECK_ONLY=true ;;
    --force) FORCE=true ;;
    --help | -h)
        cat <<'HELP'
vpnmax bootstrap.sh — 环境准备与依赖检查
用法: bash bootstrap.sh [--dry-run] [--check-only] [--force]
  --dry-run    只显示将安装的包，不修改系统
  --check-only 只检查，不执行 apt update/install
  --force      已安装也重装（覆盖安装，`bash <(curl ...) --force` 一键重跑）
HELP
        exit 0
        ;;
      *) fail "未知参数: $arg（bash bootstrap.sh --help）"; exit 2 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    fail "需要 root 权限。请先 sudo -i 切到 root，或在本条命令最前面加 sudo，然后重跑。"
    exit 1
fi
if ! command -v apt-get >/dev/null 2>&1; then
    fail "仅支持 Debian/Ubuntu（未找到 apt-get）"
    exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
    fail "未找到 systemd/systemctl，不能部署 sing-box"
    exit 1
fi

. /etc/os-release 2>/dev/null || true
case "${ID:-}" in
debian | ubuntu | linuxmint | pop) info "发行版: ${PRETTY_NAME:-$ID}" ;;
*) warn "未识别的 apt 发行版: ${PRETTY_NAME:-unknown}（继续前请确认兼容性）" ;;
esac

ARCH=$(uname -m)
case "$ARCH" in x86_64 | aarch64) ok "架构支持: $ARCH" ;; *)
    fail "不支持的架构: $ARCH"
    exit 1
    ;;
esac

MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
[ "$MEM_MB" -gt 0 ] && {
    info "内存: ${MEM_MB}MB"
    [ "$MEM_MB" -lt 512 ] && warn "内存低于 512MB，BBRv3/Argo/WARP 可能不稳定"
}
BOOT_MB=$(df -Pm /boot 2>/dev/null | awk 'NR==2 {print $4}')
[ -n "${BOOT_MB:-}" ] && [ "$BOOT_MB" -lt 200 ] && warn "/boot 可用空间低于 200MB（当前 ${BOOT_MB}MB）"

# 命令 -> Debian 包映射；这些包覆盖 vpnmax 两个部署阶段与 Hermes CLI 的基础环境。
PACKAGES=(
    ca-certificates curl jq git xz-utils tmux
    bash coreutils grep sed gawk
    iproute2 iptables iptables-persistent procps psmisc util-linux
    cron ethtool kmod logrotate chrony
)

missing=()
for pkg in "${PACKAGES[@]}"; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing+=("$pkg")
done

if $FORCE && [ "${#missing[@]}" -eq 0 ]; then
    info "--force 已启用，重装基础依赖"
    missing=("${PACKAGES[@]}")
fi
if [ "${#missing[@]}" -eq 0 ]; then
    ok "基础依赖已齐全"
elif $CHECK_ONLY; then
    warn "缺少软件包: ${missing[*]}"
    info "以上仅为检查（--check-only，未安装任何东西）。去掉该参数即安装；加 --dry-run 可先预览。"
    exit 2
elif $DRY_RUN; then
    info "[dry-run] 将安装: ${missing[*]}"
else
    info "缺少软件包: ${missing[*]}"
    info "刷新软件源索引..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || {
        fail "apt-get update 失败，检查软件源/网络"
        exit 1
    }
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" || {
        fail "依赖安装失败: ${missing[*]}"
        exit 1
    }
    ok "基础依赖安装完成"
fi

# 非安装性检查：提前告诉用户第二阶段会用到的工具是否仍缺失。
commands=(curl jq git xz tmux bash ip ss iptables iptables-save iptables-restore ip6tables-restore systemctl crontab pgrep pkill timeout sha256sum sysctl flock logrotate)
missing_cmd=()
for cmd in "${commands[@]}"; do command -v "$cmd" >/dev/null 2>&1 || missing_cmd+=("$cmd"); done
if [ "${#missing_cmd[@]}" -gt 0 ]; then
    warn "仍缺少命令: ${missing_cmd[*]}（可能由 VPS 镜像裁剪或包名差异造成）"
    $CHECK_ONLY && exit 2
else
    ok "部署所需基础命令已可用"
fi

# ── IPv4 优先（防 raw.githubusercontent 等 v6 黑洞导致 curl 卡 75s）──
# 幂等去重：移除所有旧 precedence ::ffff:0:0/96 行，仅保留一行
if $CHECK_ONLY; then
    grep -q '^precedence ::ffff:0:0/96 100' /etc/gai.conf 2>/dev/null && ok "gai.conf 已设 IPv4 优先" || warn "gai.conf 未设 IPv4 优先（建议：precedence ::ffff:0:0/96 100）"
elif $DRY_RUN; then
    grep -q '^precedence ::ffff:0:0/96 100' /etc/gai.conf 2>/dev/null && info "[dry-run] gai.conf 已是 IPv4 优先，跳过" || info "[dry-run] 将写入 /etc/gai.conf：precedence ::ffff:0:0/96 100（IPv4 优先，去重后单行）"
else
    if grep -q '^precedence ::ffff:0:0/96 100' /etc/gai.conf 2>/dev/null && [ "$(grep -c '^precedence ::ffff:0:0/96 100' /etc/gai.conf 2>/dev/null)" -eq 1 ]; then
        ok "gai.conf 已设 IPv4 优先"
    else
        ensure_gai_ipv4 && ok "已设 IPv4 优先（/etc/gai.conf，去重单行）" || warn "写入 /etc/gai.conf 失败（IPv4 优先未生效）"
    fi
fi

info "bootstrap 只准备环境；下一步执行 deploy_optimize.sh"
