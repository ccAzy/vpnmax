#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# lib/common.sh — 统一日志/运行/清单，供所有部署脚本 source
# 保持幂等：重复 source 不重复定义
# shellcheck disable=SC2034 # 颜色常量是给入口脚本用的（如 deploy_optimize.sh 的 banner），跨文件 shellcheck 看不到
[ -n "${VPNMAX_COMMON_LOADED:-}" ] && return 0
VPNMAX_COMMON_LOADED=1

# 颜色与日志（若已定义则不覆盖）
# 颜色只在交互终端启用：被管道/重定向/写日志时不吐转义码（否则日志里全是 ^[[0;36m）
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    RED=$'[0;31m' GREEN=$'[0;32m' YELLOW=$'[1;33m'
    CYAN=$'[0;36m' WHITE=$'[1;37m' N=$'[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' WHITE='' N=''
fi

# 统一日志函数（唯一来源；入口脚本不再各抄一份，故不加 declare -F 守卫——
# 守卫会让残留的旧副本悄悄胜出，制造「改 lib 不生效」）
# 状态前缀一律 3 列 ASCII：✓ / ✗ 是宽字符，渲染宽度随终端字体而变（1~2 列），
# 会让整段输出参差；ASCII 在任何字体下都严格对齐。
info() { printf '%s[*]%s   %s
' "$CYAN" "$N" "$*"; }
ok() { printf '%s[+]%s   %s
' "$GREEN" "$N" "$*"; }
# 警告收集：部署动辄几百行输出，[!] 散在中间会被忽略——收尾时统一重列一遍
VPNMAX_WARNINGS=()
warn() {
    printf '%s[!]%s   %s
' "$YELLOW" "$N" "$*"
    VPNMAX_WARNINGS+=("$*")
}
# 可选组件/环境限制专用：WARP、Argo 这类失败不影响核心代理，
# 与「订阅坏了」同用 [!] 会让用户分不清哪条真要命。
VPNMAX_NOTES=()
note() {
    printf '%s[i]%s   %s
' "$CYAN" "$N" "$*"
    VPNMAX_NOTES+=("$*")
}
# 长期提示（不是本次部署的问题）：只原地打印，不进入收尾汇总，
# 否则一句永久免责声明会在末尾重复出现一次。
hint() { printf '%s[i]%s   %s
' "$CYAN" "$N" "$*"; }

# ── 步骤横幅 / 耗时 / 收尾汇总（唯一来源；入口脚本不再各抄一份）──
# 部署全程 4~6 分钟，中间没有心跳的话，卡住和正常等待长得一模一样。
step() {
    step_elapsed
    echo ""
    echo -e "${YELLOW}╔══════════════════════════════════════════════════╗${N}"
    echo -e "${YELLOW}║  [$1] $2"
    echo -e "${YELLOW}╚══════════════════════════════════════════════════╝${N}"
    _STEP_T0=$SECONDS
    _STEP_LABEL="[$1] $2"
}

step_elapsed() {
    [ -n "${_STEP_T0:-}" ] && [ -n "${_STEP_LABEL:-}" ] &&         printf '        └─ %s 用时 %ds
' "$_STEP_LABEL" "$((SECONDS - _STEP_T0))"
    return 0
}

# 进程互斥：同一时间只允许一个 vpnmax 实例改动系统状态。
# 实测两个 deploy 并发时「两个都报成功」，但后完成那个会把订阅重新生成一遍，
# 先完成者交给用户的链接当场变旧值；deploy 与 cleanup 并发更糟（清到一半被装回）。
#
# 为什么用 pidfile 而不是 flock：本脚本会起常驻子进程（cloudflared / busybox httpd），
# 它们会**继承 flock 的文件描述符**并一直持有，于是那次部署结束后锁永远不释放，
# 之后每次运行都被自己拒掉（实测踩到）。pidfile + kill -0 没有继承问题，
# 且进程被杀后残留的陈旧 pidfile 能自愈。
vpnmax_lock() {
    local name="${1:-system}"
    # VPNMAX_LOCK_DIR 可覆盖：测试用临时目录，线上默认 /var/lock
    local lockdir="${VPNMAX_LOCK_DIR:-/var/lock}"
    local lockfile="$lockdir/vpnmax-${name}.pid" old i
    mkdir -p "$lockdir" 2>/dev/null || true
    for i in 1 2 3; do
        # 原子抢锁：noclobber 重定向在目标已存在时失败，避免两个实例同时穿过 check-then-write。
        if ( set -o noclobber; printf '%s\n' "$$" >"$lockfile" ) 2>/dev/null; then
            VPNMAX_LOCK_FILE="$lockfile"   # 全局：EXIT trap 触发时局部变量早已出栈
            trap 'rm -f "${VPNMAX_LOCK_FILE:-}" 2>/dev/null || true' EXIT INT TERM
            return 0
        fi
        old=$(tr -cd '0-9' <"$lockfile" 2>/dev/null || true)
        if [ -n "$old" ] && [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null; then
            fail "另一个 vpnmax 实例正在运行（PID $old，锁：$lockfile）"
            info "等它跑完再执行；若确认该进程已不存在，重跑会自动接管"
            exit 1
        fi
        # 陈旧锁（空/进程已死）：删掉后重试原子抢锁；可能有竞争者，所以循环有限次。
        rm -f "$lockfile" 2>/dev/null || true
        sleep 0.1
    done
    fail "无法获取部署锁：$lockfile（可能有并发实例在反复抢锁）"
    exit 1
}

# 收尾汇总：几百行输出里的 [!] 会被忽略，这里重列一遍，并区分
# 「核心警告」（要处理）与「可选组件未就绪」（不影响能上网）。
summary_warnings() {
    local n=${#VPNMAX_WARNINGS[@]} m=${#VPNMAX_NOTES[@]} w
    if [ "$n" -eq 0 ] && [ "$m" -eq 0 ]; then
        ok "全程无警告"
        return 0
    fi
    if [ "$n" -gt 0 ]; then
        echo ""
        info "━━━ 需要注意（$n 条）━━━"
        for w in "${VPNMAX_WARNINGS[@]}"; do printf '     - %s
' "$w"; done
        info "   处理完跑: bash verify.sh 复查"
    fi
    if [ "$m" -gt 0 ]; then
        echo ""
        info "━━━ 可选组件未就绪（$m 条，不影响代理可用）━━━"
        for w in "${VPNMAX_NOTES[@]}"; do printf '     - %s
' "$w"; done
        info "   Argo: sb → 4    WARP: sb → 14    分流: sb → 5"
    fi
    return 0
}

fail() { printf '%s[x]%s   %s
' "$RED" "$N" "$*"; }

# 脏数据/清理场景需要「报错并终止」的变体
die() {
    printf '%s[x]%s   %s
' "$RED" "$N" "$*"
    exit 1
}

# 部署清单（若外层已定义 MANIFEST 则复用）
MANIFEST=${MANIFEST:-"/var/log/vpnmax-manifest.log"}
manifest() { echo "[$(date -Is)] $*" >>"$MANIFEST" 2>/dev/null || true; }

# sysctl 生效校验：读回实际值并把空白归一化后比较。
# 为什么需要：sysctl --system 对「键不存在 / 模块未加载 / 被后续文件覆盖」都是静默跳过，
# 写了不等于生效；只靠 echo 成功提示会给出假绿灯。
# 返回：0=一致  1=不一致  2=读不到该键
sysctl_expect() { # <key> <期望值>
    local k="$1" want="$2" got
    got=$(sysctl -n "$k" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ *$//' || true)
    [ -z "$got" ] && return 2
    [ "$got" = "$want" ] && return 0
    return 1
}

# DRY_RUN 感知的执行包装——两种语义，按调用方需要选，别混用：
#   run    — 失败即失败（set -e 下中止），保留 stderr，可观测。用于「必须成功」的部署动作。
#   run_ok — 吞掉失败与 stderr。用于「尽力而为」的清理/探测动作。
# 历史遗留：入口脚本各自定义 run（deploy_* 传播、cleanup 吞错），而 `if ! declare -F run`
# 守卫让顶层那份胜出 → 改 lib 静默失效。已收敛到本文件，故不再加守卫。
run() {
    if ${DRY_RUN:-false}; then
        info "[dry-run] $*"
        return 0
    fi
    "$@"
}

run_ok() {
    if ${DRY_RUN:-false}; then
        info "[dry-run] $*"
        return 0
    fi
    "$@" 2>/dev/null || true
}

# 断点续传下载：慢速链路下固定 --max-time 必然失败——141MB 的内核 deb 在 0.84MB/s 上需 161s，
# 而原来给的是 --max-time 120（2026-09-23 线上实测卡死）；且不带 -C - 的 --retry 会把已下载的
# 字节全部丢弃重下（curl 日志里的 "Throwing away N bytes"）。改为：
#   ① -C - 断点续传，进度跨重试累积；② --speed-limit/--speed-time 做「停滞判定」——
#   只在下行持续低于 10KB/s 达 60s 时才放弃，不按总时长砍；③ 用 Content-Length 校验完整性。
# 用法: vpnmax_download <url> <输出文件>
# shellcheck disable=SC2086 # -H "$UA" 允许 UA 未设置时用默认值
vpnmax_download() {
    local url="$1" out="$2" want="" sz=0 i=0
    if ${DRY_RUN:-false}; then
        info "[dry-run] 下载 $url → $out"
        return 0
    fi
    want=$(curl -fsSLI -H "${UA:-User-Agent: vpnmax}" --connect-timeout 15 --max-time 30 "$url" 2>/dev/null |
        awk 'tolower($0) ~ /^content-length:/ {gsub(/[^0-9]/, "", $2); print $2}' | tail -1 || true)
    while [ "$i" -lt 20 ]; do
        i=$((i + 1))
        # 上一次异常退出可能把文件写超（旧版带 --retry 的副作用）→ 删掉重下
        if [ -n "$want" ] && [ "$(stat -c%s "$out" 2>/dev/null || echo 0)" -gt "$want" ]; then
            warn "本地文件比远端大（$(stat -c%s "$out")B > ${want}B），删除重下"
            rm -f "$out"
        fi
        # 刻意不加 --retry：curl 的内部重试不重算续传偏移，会把数据从旧偏移再写一遍
        # → 文件被写重/写坏。重试一律交给外层 while（每次重新读文件大小、重算 Range）。
        if curl -fL# -H "${UA:-User-Agent: vpnmax}" -C - --connect-timeout 15 \
            --speed-limit 10240 --speed-time 60 -o "$out" "$url"; then
            break
        fi
        sz=$(stat -c%s "$out" 2>/dev/null || echo 0)
        if [ -n "$want" ] && [ "$sz" = "$want" ]; then break; fi # 服务端对已完整文件回 416
        warn "下载中断（已得 ${sz}B${want:+ / ${want}B}），续传重试 ${i}/20…"
        sleep 3
    done
    sz=$(stat -c%s "$out" 2>/dev/null || echo 0)
    if [ -z "$want" ]; then
        warn "远端未返回 Content-Length，无法校验完整性（已下载 ${sz}B）"
        if [ "$sz" -gt 0 ]; then return 0; fi
        return 1
    fi
    if [ "$sz" != "$want" ]; then
        fail "下载不完整：${sz}B / ${want}B"
        return 1
    fi
    ok "下载完成：${sz}B（与远端 Content-Length 一致）"
    return 0
}

# 原子写入：先写同目录临时文件，内容非空才 mv 覆盖。
# 为什么需要：sb.json / iptables rules.v4 / systemd drop-in 这类文件写到一半被中断
# 就是「配置残缺」——轻则服务起不来，重则节点失联。同文件系统内 mv 是原子的。
# 用法:  cmd | atomic_write /etc/x.conf [备份后缀]
#        atomic_place /tmp/gen.json /etc/x.json [备份后缀]
atomic_write() {
    local target="$1" bak="${2:-}" tmp
    if ${DRY_RUN:-false}; then
        info "[dry-run] 原子写 $target"
        cat >/dev/null 2>&1 || true
        return 0
    fi
    mkdir -p "$(dirname "$target")" 2>/dev/null || true
    tmp="$(mktemp "${target}.vpnmax.XXXXXX" 2>/dev/null)" || {
        warn "原子写失败：无法在 $(dirname "$target") 建临时文件"
        cat >/dev/null 2>&1 || true
        return 1
    }
    if ! cat >"$tmp" 2>/dev/null || [ ! -s "$tmp" ]; then
        rm -f "$tmp" 2>/dev/null || true
        warn "原子写失败：内容为空或写入出错（$target 保持原样）"
        return 1
    fi
    atomic_place "$tmp" "$target" "$bak"
}

# 把已生成的 <src> 原子落位到 <target>（同文件系统内 mv）
atomic_place() {
    local src="$1" target="$2" bak="${3:-}"
    [ -s "$src" ] || {
        rm -f "$src" 2>/dev/null || true
        return 1
    }
    if [ -n "$bak" ] && [ -e "$target" ]; then
        cp -a "$target" "${target}.${bak}" 2>/dev/null || true
    fi
    chmod --reference="$target" "$src" 2>/dev/null || true
    chown --reference="$target" "$src" 2>/dev/null || true
    mv -f "$src" "$target"
}

# systemd drop-in 的 [Service] 键值幂等写入（hardening 与 legacy-env 两个调用方共用）。
# 旧实现有两处各写 /etc/systemd/system/<svc>.service.d/99-vpnmax.conf：
#   hardening 只写 LimitNOFILE，singbox 的 legacy 段又用 echo 整文件覆盖（sb/xr 会丢 LimitNOFILE）。
# 这里按键合并：保留无关行，删除同名旧键，确保 [Service] 头存在，再追加新键，整文件原子替换。
# VPNMAX_SYSTEMD_DIR 仅测试用；线上默认 /etc/systemd/system。
vpnmax_systemd_dropin_set() { # <unit> <key> <value>
    local unit="${1:-}" key="${2:-}" val="${3:-}"
    local sysdir="${VPNMAX_SYSTEMD_DIR:-/etc/systemd/system}"
    local dir="$sysdir/${unit}.service.d" file tmp
    file="$dir/99-vpnmax.conf"
    [ -n "$unit" ] && [ -n "$key" ] || return 1
    mkdir -p "$dir" 2>/dev/null || return 1
    tmp=$(mktemp "${file}.vpnmax.XXXXXX" 2>/dev/null) || return 1
    if [ -f "$file" ]; then
        grep -v -- "^${key}=" "$file" >"$tmp" 2>/dev/null || true
        grep -q '^\[Service\]' "$tmp" 2>/dev/null || printf '[Service]\n' >>"$tmp"
    else
        printf '[Service]\n' >"$tmp"
    fi
    printf '%s=%s\n' "$key" "$val" >>"$tmp" || {
        rm -f "$tmp" 2>/dev/null || true
        return 1
    }
    chmod 0644 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$file"
}

# 读取 vpnmax_systemd_dropin_set 写入的键值（同一路径约定：<sysdir>/<unit>.service.d/99-vpnmax.conf）。
# verify.sh 等只读检查统一走这里，别再自己硬编码 /etc/systemd/system/... 路径去 grep。
vpnmax_systemd_dropin_get() { # <unit> <key>
    local unit="${1:-}" key="${2:-}"
    local sysdir="${VPNMAX_SYSTEMD_DIR:-/etc/systemd/system}"
    local file line
    [ -n "$unit" ] && [ -n "$key" ] || return 1
    file="$sysdir/${unit}.service.d/99-vpnmax.conf"
    [ -f "$file" ] || return 1
    # 先取行再返回值：不依赖 pipefail（cut 对空输入也退 0，会让「键不存在」误判成读到空值）。
    line=$(grep -m1 -E "^${key}=" "$file" 2>/dev/null) || return 1
    printf '%s\n' "${line#*=}"
}

# IPv4 优先（gai.conf）幂等单行。bootstrap 与 deploy_optimize 共用，故收在 common。
# 用 mktemp 而非固定 /tmp 名：脚本以 root 运行，固定名可被本地用户预置符号链接利用。
ensure_gai_ipv4() {
    if grep -q '^precedence ::ffff:0:0/96 100' /etc/gai.conf 2>/dev/null &&
        [ "$(grep -c '^precedence ::ffff:0:0/96 100' /etc/gai.conf 2>/dev/null)" -eq 1 ]; then
        return 0
    fi
    {
        grep -v '^precedence ::ffff:0:0/96' /etc/gai.conf 2>/dev/null || true
        echo 'precedence ::ffff:0:0/96 100'
    } | atomic_write /etc/gai.conf "bak"
}

# 基础依赖（两阶段共用，含 chrony 时间同步）
# shellcheck disable=SC2034 # used by callers after source
BASE_PACKAGES=(ca-certificates curl jq git xz-utils tmux iproute2 iptables iptables-persistent procps psmisc util-linux cron ethtool kmod logrotate chrony)

# vpnmax品牌切割迁移：认旧（vpnplus时代）资产并接管，幂等，只做一次有效。
# 覆盖：旧 systemd units、旧 keepalive 脚本+锁+crontab、旧 logrotate、旧 drop-in、旧 marker。
# 新资产由正常安装路径重建；调用方须在安装新资产之前调用本函数（先剥旧后立新，防双跑）。
migrate_legacy_units() {
    if ${DRY_RUN:-false}; then
        info "[dry-run] 将迁移旧 vpnplus 资产（units/keepalive/cron/logrotate/drop-in/marker）"
        return 0
    fi
    local _changed=false _u _f _old _new _pair
    for _u in vpnplus-net-tuning.service vpnplus-netfilter-restore.service; do
        if [ -e "/etc/systemd/system/$_u" ]; then
            run systemctl stop "$_u" 2>/dev/null || true
            run systemctl disable "$_u" 2>/dev/null || true
            run rm -f "/etc/systemd/system/$_u" 2>/dev/null || true
            _changed=true
        fi
    done
    for _f in /usr/local/sbin/vpnplus-argo-keepalive.sh /usr/local/sbin/vpnplus-net-tuning.sh /var/lock/vpnplus-argo-keepalive.lock /etc/logrotate.d/vpnplus; do
        if [ -e "$_f" ]; then
            run rm -rf "$_f" 2>/dev/null || true
            _changed=true
        fi
    done
    if crontab -l 2>/dev/null | grep -qE 'vpnplus-argo-keepalive|acvpn-argo-keepalive' 2>/dev/null; then
        (crontab -l 2>/dev/null | grep -vE 'vpnplus-argo-keepalive|acvpn-argo-keepalive|acvn-argo-keepalive' || true) | crontab - 2>/dev/null || true
        _changed=true
    fi
    if [ -f /etc/systemd/system/sing-box.service.d/99-vpnplus.conf ] && [ ! -f /etc/systemd/system/sing-box.service.d/99-vpnmax.conf ]; then
        run mv /etc/systemd/system/sing-box.service.d/99-vpnplus.conf /etc/systemd/system/sing-box.service.d/99-vpnmax.conf 2>/dev/null || true
        _changed=true
    fi
    for _pair in "/etc/.vpnplus-optimized:/etc/.vpnmax-optimized" "/etc/.vpnplus-singbox:/etc/.vpnmax-singbox"; do
        _old="${_pair%%:*}"
        _new="${_pair##*:}"
        if [ -f "$_old" ] && [ ! -f "$_new" ]; then
            run touch "$_new" 2>/dev/null || true
            _changed=true
        fi
    done
    if $_changed; then
        run systemctl daemon-reload 2>/dev/null || true
        ok "旧 vpnplus 资产已迁移接管"
    fi
}

# 日志落盘（若 /var/log 可写）
if [ -w /var/log ] && [ -d /var/log ] && [ -z "${VPNMAX_COMMON_LOGGED:-}" ]; then
    LOG_FILE="/var/log/vpnmax-common.log"
    : >"$LOG_FILE" 2>/dev/null || true
    VPNMAX_COMMON_LOGGED=1
fi
