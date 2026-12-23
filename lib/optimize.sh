#!/bin/bash
# lib/optimize.sh — BBRv3 与网络极限优化
[ -n "${VPNMAX_OPTIMIZE_LOADED:-}" ] && return 0
VPNMAX_OPTIMIZE_LOADED=1

# 原子 sysctl 补丁：整文件重写经 atomic_write 落盘（幂等可重入，并发/中断不留半文件）。
# 用法: vpnmax_sysctl_set <conf> <key> <value>  — key 不存在则追加，存在则整行替换。
vpnmax_sysctl_set() {
    local conf="$1" key="$2" val="$3" tmp
    local esc_key esc_val
    esc_key=$(printf '%s' "$key" | sed 's/[][^$.*\\]/\\&/g')
    esc_val=$(printf '%s' "$val" | sed 's/[&\\]/\\&/g')
    tmp=$(mktemp 2>/dev/null) || return 1
    if [ -f "$conf" ]; then
        sed "s|^${esc_key}[[:space:]]*=.*|${key} = ${esc_val}|" "$conf" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
        if ! grep -qE "^${esc_key}[[:space:]]*=" "$tmp" 2>/dev/null; then
            printf '%s = %s\n' "$key" "$val" >>"$tmp"
        fi
    else
        printf '%s = %s\n' "$key" "$val" >"$tmp"
    fi
    atomic_place "$tmp" "$conf" "bak"
}

# GRUB 文件备份+重载：备份到 $BAK_DIR（默认 /var/backups/vpnmax），优先 update-grub，回退 grub-mkconfig。
vpnmax_grub_backup() {
    local bakdir
    bakdir="${BAK_DIR:-/var/backups/vpnmax}/grub-$(date +%Y%m%d)"
    run mkdir -p "$bakdir" 2>/dev/null || true
    run cp -a /etc/default/grub "$bakdir/grub" 2>/dev/null || true
}
vpnmax_grub_update() {
    if run update-grub 2>/dev/null; then
        return 0
    fi
    warn "update-grub 不可用/失败，回退 grub-mkconfig -o /boot/grub/grub.cfg"
    run grub-mkconfig -o /boot/grub/grub.cfg || {
        warn "grub-mkconfig 亦失败，GRUB 更改仅在 /etc/default/grub，下次 update-grub 生效"
        return 1
    }
}

install_bbrv3() {
    # vpnmax融合：内核产物自供（本仓 kernel/ 定时构建发 release）。
    # BBR_RELEASE_REPO 默认 ccAzy/vpnmax；在 vpnmax 首个构建落地前桥接回退老仓（过渡期，用 warn 标明）。
    local _repo_primary="${BBR_RELEASE_REPO:-ccAzy/vpnmax}" _repo_fallback="ccAzy/Actions-bbr-v3"
    bbr_api_get() { # $1=API 路径；按 主仓→桥接仓 顺序取首个有效响应
        local _p="$1" _r _out
        for _r in "$_repo_primary" "$_repo_fallback"; do
            _out=$(curl -fsL -H "$UA" --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 20 "https://api.github.com/repos/$_r/$_p" 2>/dev/null || true)
            if [ -n "$_out" ] && ! echo "$_out" | grep -q '"message"'; then
                [ "$_r" != "$_repo_primary" ] && warn "vpnmax 暂无对应产物，桥接使用 $_r（过渡期）"
                printf '%s' "$_out"
                return 0
            fi
        done
        return 1
    }
    if echo "$CUR_KERNEL" | grep -q "bbrv3"; then
        local cur_ver latest_tag latest_ver
        cur_ver=$(echo "$CUR_KERNEL" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)
        latest_tag=$(bbr_api_get "releases?per_page=10" 2>/dev/null |
            jq -r '.[].tag_name // empty' | grep -F 'max' | head -1 || true)
        latest_ver=$(echo "$latest_tag" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
        if [ -z "$latest_ver" ]; then
            ok "已是 BBRv3: $CUR_KERNEL（无法确认最新版本，跳过）"
            return 0
        elif [ "$cur_ver" = "$latest_ver" ]; then
            ok "已是最新 BBRv3: $CUR_KERNEL"
            return 0
        else
            warn "当前 $CUR_KERNEL，最新 ${latest_ver}，开始升级..."
        fi
    fi

    # 已装好、只差重启：直接跳过下载。否则会白下 141MB（2026-09-23 实测约 3 分钟）。
    local _installed_kernel="" _k
    for _k in /boot/vmlinuz-*bbrv3*; do
        [ -e "$_k" ] && {
            _installed_kernel="$_k"
            break
        }
    done
    if [ -n "$_installed_kernel" ]; then
        ok "BBRv3 内核已安装（$_installed_kernel），只差重启生效 —— 跳过下载"
        return 0
    fi

    info "获取 BBRv3 内核..."
    local TAG="" DOWNLOAD_URL="" api_json

    if [ -n "$VERSION_PIN" ]; then
        # 显式锁定版本：TAG = ${ARCH}-${VERSION}-max
        local arch_tag="$DEB_ARCH"
        [ "$DEB_ARCH" = "amd64" ] && arch_tag="x86_64"
        TAG="${arch_tag}-${VERSION_PIN}-max"
        info "锁定版本: $TAG"
        api_json=$(bbr_api_get "releases/tags/${TAG}" 2>/dev/null || true)
        DOWNLOAD_URL=$(echo "$api_json" | jq -r '.assets[]?.browser_download_url // empty' |
            grep -F "linux-image-" | grep -F "joeyblog-bbrv3" | grep -F "$DEB_ARCH.deb" | head -1 || true)
    else
        # 默认：取最新 -max release
        api_json=$(bbr_api_get "releases?per_page=10" 2>/dev/null || true)
        DOWNLOAD_URL=$(echo "$api_json" | jq -r '.[].assets[]?.browser_download_url // empty' |
            grep -F "linux-image-" | grep -F "joeyblog-bbrv3-max" | grep -F "$DEB_ARCH.deb" | head -1 || true)
    fi

    [ -z "$DOWNLOAD_URL" ] && {
        fail "无法获取任何可用的 BBRv3 下载地址（API 与 kernel.org 均失败）"
        return 1
    }

    info "下载 BBRv3... ($(basename "$DOWNLOAD_URL"))"
    # 私有临时目录（0700）：不再用可被本地用户预置符号链接的固定 /tmp/bbrv3.deb。
    if [ -z "${BBR_TMPDIR:-}" ]; then
        BBR_TMPDIR=$(mktemp -d /tmp/vpnmax-bbr.XXXXXX) || {
            fail "无法创建内核下载临时目录"
            return 1
        }
        chmod 700 "$BBR_TMPDIR" 2>/dev/null || true
    fi
    local _deb="$BBR_TMPDIR/linux-image.deb" _sums="$BBR_TMPDIR/SHA256SUMS"
    vpnmax_download "$DOWNLOAD_URL" "$_deb" || return 1

    # ── 校验和：硬门禁 ──
    # Release 工作流会随每个 .deb 一同上传 SHA256SUMS。缺少清单、清单里没有本包、
    # 或摘要不一致都拒绝 dpkg -i（root 安装内核不能“只告警继续”）。
    # 迁移期例外：旧 Release 没有清单时，必须显式设置 VPNMAX_ALLOW_UNVERIFIED_KERNEL=1
    # 才允许继续，并在日志里留痕。
    local pkg_name sha_url expected actual
    pkg_name=$(basename "$DOWNLOAD_URL")
    sha_url="$(dirname "$DOWNLOAD_URL")/SHA256SUMS"
    actual=$(sha256sum "$_deb" 2>/dev/null | awk '{print $1}' || true)
    expected=""
    if curl -fsSL -H "$UA" --retry 1 --connect-timeout 10 --max-time 30 -o "$_sums" "$sha_url" 2>/dev/null && [ -s "$_sums" ]; then
        expected=$(awk -v f="$pkg_name" '$2 == f || $2 == "*" f {print $1; exit}' "$_sums" 2>/dev/null || true)
    fi
    if [ -n "$expected" ] && [ -n "$actual" ] && [ "$expected" = "$actual" ]; then
        ok "SHA256 校验通过 ($actual)"
    elif [ "${VPNMAX_ALLOW_UNVERIFIED_KERNEL:-0}" = "1" ]; then
        warn "SHA256 未通过（expected=${expected:-缺失} actual=${actual:-空}）—— 已显式设置 VPNMAX_ALLOW_UNVERIFIED_KERNEL=1，按迁移期例外继续"
        manifest "SECURITY WARNING: unverified kernel allowed by VPNMAX_ALLOW_UNVERIFIED_KERNEL=1 pkg=$pkg_name expected=${expected:-none} actual=${actual:-none}"
    else
        fail "BBRv3 内核校验失败：期望 ${expected:-缺失} 实得 ${actual:-空}（SHA256SUMS: $sha_url）"
        info "拒绝安装未校验内核。若这是尚未补 SHA256SUMS 的旧 Release，可显式 VPNMAX_ALLOW_UNVERIFIED_KERNEL=1 重试。"
        return 1
    fi
    manifest "BBRv3 $pkg_name sha256=${actual:-unknown} url=$DOWNLOAD_URL"

    if ! run dpkg -i "$_deb"; then
        run apt-get install -f -y -qq || true
        run dpkg -i "$_deb" || {
            fail "BBRv3 安装失败"
            return 1
        }
    fi

    # 验证新内核文件已就位（防 dpkg 成功但未解包，重启后无法开机）
    local kernel_file
    kernel_file=$(find /boot -maxdepth 1 -type f -name 'vmlinuz-*bbrv3*' -print -quit 2>/dev/null || true)
    if [ -n "$kernel_file" ]; then
        ok "新内核文件已就位: $kernel_file"
    else
        fail "未检测到 bbrv3 内核文件，安装可能未生效，中止重启"
        return 1
    fi

    # grub 菜单可见（部分 VPS 默认 timeout=0；Ubuntu 默认 TIMEOUT_STYLE=hidden，timeout 再大也不显示菜单）
    if grep -q '^GRUB_TIMEOUT=0' /etc/default/grub 2>/dev/null || grep -q '^GRUB_TIMEOUT_STYLE=hidden' /etc/default/grub 2>/dev/null; then
        vpnmax_grub_backup || true
        if grep -q '^GRUB_TIMEOUT=' /etc/default/grub 2>/dev/null; then
            run sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=10/' /etc/default/grub
        else
            run bash -c 'printf "%s\n" "GRUB_TIMEOUT=10" >> /etc/default/grub'
        fi
        if grep -q '^GRUB_TIMEOUT_STYLE=' /etc/default/grub 2>/dev/null; then
            run sed -i 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' /etc/default/grub
        else
            run bash -c 'printf "%s\n" "GRUB_TIMEOUT_STYLE=menu" >> /etc/default/grub'
        fi
        vpnmax_grub_update || warn "GRUB 菜单可能未更新（已备份，见 \$BAK_DIR/grub-*）"
    fi
    rm -f "$_deb" "$_sums" 2>/dev/null || true
    ok "BBRv3 已安装（重启后生效）"
}

apply_sysctl() {
    # G3修复：部署路径顺手清除旧 ACVPN 时代残留 sysctl（线上 cc/vn/qq2 实测残留）。
    # vpnmax 的 security 文件是其超集，删旧不丢配置；先备份到 /var/backups/vpnmax/。
    clean_stale_acvpn_sysctl

    info "应用网络暴力优化..."
    local mem_kb mem_mb RMEM TCPMEM CONNTRACK_MAX CONNTRACK_HASH
    mem_kb=$(grep MemTotal /proc/meminfo 2>/dev/null | awk '{print $2}' || echo 0)
    mem_mb=$((mem_kb / 1024))
    if [ "$mem_mb" -ge 8192 ]; then
        RMEM="134217728"
        TCPMEM="65536 262144 1048576" # ≥8GB，页数=256MB/1GB/4GB
    elif [ "$mem_mb" -ge 2048 ]; then
        RMEM="67108864"
        TCPMEM="32768 65536 131072" # 2-8GB，页数=128MB/256MB/512MB
    else
        RMEM="16777216"
        TCPMEM="16384 32768 65536" # <2GB，页数=64MB/128MB/256MB
    fi

    if [ "$mem_mb" -ge 8192 ]; then
        CONNTRACK_MAX=1000000
        CONNTRACK_HASH=262144
    elif [ "$mem_mb" -ge 2048 ]; then
        CONNTRACK_MAX=500000
        CONNTRACK_HASH=131072
    else
        CONNTRACK_MAX=130000
        CONNTRACK_HASH=32768
    fi

    if command -v modprobe >/dev/null 2>&1; then
        if ! run modprobe tcp_bbr; then
            warn "tcp_bbr 模块加载失败，BBR 可能不可用"
        fi
        run modprobe nf_conntrack || true
    fi
    # 开机也要有 nf_conntrack：否则 /etc/sysctl.d 里那行 nf_conntrack_max 在 boot 时写不进去
    # （2026-09-23 实测：重启后 /proc/sys/net/netfilter/nf_conntrack_max 不存在，130000 丢失）。
    # systemd-sysctl.service 排在 systemd-modules-load.service 之后，所以这条能让它开机先生效。
    # 只写「真以模块形式存在」的情况：若某内核把 nf_conntrack 编成内建（CONFIG_NF_CONNTRACK=y），
    # 写了会让 systemd-modules-load 开机报「module not found」——Debian/Ubuntu 不同内核都可能出现。
    if modinfo -n nf_conntrack >/dev/null 2>&1; then
        mkdir -p /etc/modules-load.d 2>/dev/null || true
        atomic_write /etc/modules-load.d/vpnmax-conntrack.conf <<'MODS'
# vpnmax：让 nf_conntrack 开机加载，保证 net.netfilter.nf_conntrack_max 能应用
nf_conntrack
MODS
    else
        info "nf_conntrack 为内建（非模块），无需写 modules-load.d"
    fi
    if [ -w /sys/module/nf_conntrack/parameters/hashsize ]; then
        if ! run bash -c "printf '%s\\n' '$CONNTRACK_HASH' > /sys/module/nf_conntrack/parameters/hashsize"; then
            warn "nf_conntrack hashsize 写入失败，连接跟踪仍使用内核默认桶数"
        fi
    fi

    local conf="/etc/sysctl.d/99-vpnmax-brutal.conf"
    atomic_write "$conf" <<SYS
# vpnmax 网络优化配置（按物理内存分级生成；tcp_mem 单位＝内存页）
# 本次生成：RMEM=${RMEM}B  TCPMEM=${TCPMEM}(页)  conntrack=${CONNTRACK_MAX}
# 别手改本文件 —— 重跑 deploy_optimize.sh 会整份重写（备份见同目录 .bak）

# ── 1. 拥塞控制与队列调度（一切的前提）──
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# ── 2. TCP 缓冲（单连接上限 + 全系统上限，两者必须配套）──
net.core.rmem_max = $RMEM
net.core.wmem_max = $RMEM
net.ipv4.tcp_rmem = 4096 87380 $RMEM
net.ipv4.tcp_wmem = 4096 65536 $RMEM
net.ipv4.tcp_mem = $TCPMEM
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_limit_output_bytes = 262144
net.ipv4.tcp_app_win = 0

# ── 3. 连接队列与端口（高并发代理必备）──
net.core.netdev_max_backlog = 262144
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_tw_reuse = 1

# ── 4. 时延与丢包（长连接/视频暂停恢复/路径 MTU）──
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_early_retrans = 3
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_retrans_collapse = 0
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_comp_sack_nr = 3

# ── 5. 存活与快速重连 ──
net.ipv4.tcp_keepalive_time = 120
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 3
net.ipv4.tcp_fastopen = 3

# ── 6. UDP / QUIC（Hysteria2、TUIC 走的就是这条）──
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
net.core.optmem_max = 204800

# ── 7. conntrack（9 类入站 + QUIC 会大量占用）──
net.netfilter.nf_conntrack_max = $CONNTRACK_MAX

# ── 8. 忙轮询：显式关闭 ──
# busy_read 是 SO_BUSY_POLL 的**系统级默认值**（内核在 sock_init_data 里直接赋给每个新 socket）。
# 写成 50 意味着所有 socket 在数据未就绪时都会空转 50µs 再睡 —— 代理场景的瓶颈是广域网 RTT
# （几十毫秒），这 50µs 换不来可感知的延迟收益，却会在 1~2 vCPU 的小机器上白烧 CPU
# （云厂商按 CPU 积分计费时尤其明显）。除非跑的是 OLTP 且确认 CPU 富余，否则保持关闭。
net.core.busy_read = 0
net.core.busy_poll = 0
SYS
    if ! run sysctl --system; then
        warn "sysctl --system 执行失败，部分网络参数可能未生效"
    fi
    manifest "conntrack max=$CONNTRACK_MAX hash=$CONNTRACK_HASH"
    # 回读校验：conntrack 是「写了不等于生效」的典型——模块没加载时 sysctl 会静默失败。
    # 这里把调优里最关键的几个键都读回来核一遍，避免「打了一堆参数、其实只有一半生效」。
    local _ck _chk _k _w _bad=""
    _ck=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || true)
    for _chk in \
        "net.ipv4.tcp_congestion_control=bbr" \
        "net.core.default_qdisc=fq" \
        "net.core.rmem_max=$RMEM" \
        "net.ipv4.tcp_rmem=4096 87380 $RMEM" \
        "net.ipv4.tcp_mem=$TCPMEM" \
        "net.ipv4.tcp_mtu_probing=1" \
        "net.ipv4.tcp_tw_reuse=1" \
        "net.core.busy_read=0" \
        "net.ipv4.ip_local_port_range=1024 65535" \
        "net.netfilter.nf_conntrack_max=$CONNTRACK_MAX"; do
        _k="${_chk%%=*}"
        _w="${_chk#*=}"
        sysctl_expect "$_k" "$_w" ||
            _bad="$_bad ${_k}(实得 $(sysctl -n "$_k" 2>/dev/null || echo 读不到))"
    done
    if [ -z "$_bad" ]; then
        ok "网络参数已写入 $conf 并逐项回读通过（rmem_max=$((RMEM / 1024 / 1024))MB, conntrack=$CONNTRACK_MAX）"
    else
        warn "以下参数未按预期生效：$_bad"
        [ "$_ck" = "$CONNTRACK_MAX" ] ||
            warn "conntrack 未生效（已尝试写 /etc/modules-load.d/vpnmax-conntrack.conf，重启后应自动生效）"
        warn "排查：sysctl --system 2>&1 | grep -i 99-vpnmax-brutal ；各 sysctl.d 文件按文件名排序，后者覆盖前者"
    fi
}

# G3：清除旧 ACVPN 残留 sysctl（部署路径，不是清理路径——线上机只跑部署不跑清理）
clean_stale_acvpn_sysctl() {
    local f bakdir
    bakdir="/var/backups/vpnmax/stale-acvpn-$(date +%Y%m%d)"
    for f in /etc/sysctl.d/99-acvpn.conf /etc/sysctl.d/99-ACVPN-security.conf /etc/sysctl.d/99-ACVPN-brutal.conf; do
        if [ -f "$f" ]; then
            run mkdir -p "$bakdir"
            run cp -a "$f" "$bakdir/" || true
            run rm -f "$f"
            ok "已清除旧 ACVPN 残留: $f（备份于 $bakdir）"
        fi
    done
}

apply_ethtool() {
    command -v ethtool >/dev/null 2>&1 || {
        info "ethtool 未安装，跳过网卡深度优化"
        return 0
    }
    local iface
    iface=$(ip route 2>/dev/null | awk '/default/ {print $5; exit}' || true)
    if [ -z "$iface" ] || [ ! -d "/sys/class/net/$iface" ]; then
        warn "无法识别默认网卡，跳过 ethtool"
        return 1
    fi
    run ethtool -G "$iface" rx 4096 tx 4096 || true
    run ethtool -K "$iface" tx-checksumming on rx-checksumming on || true
    run ethtool -K "$iface" tso on gso on gro on || true
    run ethtool -K "$iface" tx-udp-segmentation on || true
    run ethtool -C "$iface" adaptive-rx off adaptive-tx off || true
    run ethtool -C "$iface" rx-usecs 16 tx-usecs 16 || true
    ok "ethtool 深度优化完成（不支持的项已自动跳过）"
}

apply_qdisc() {
    local iface
    iface=$(ip route 2>/dev/null | awk '/default/ {print $5; exit}' || true)
    if [ -z "$iface" ]; then
        warn "无法识别默认网卡，跳过 fq 队列调度"
        return 1
    fi
    if ! run tc qdisc replace dev "$iface" root fq; then
        warn "fq 队列调度应用失败，BBR 仍会运行但节奏控制可能不理想"
        return 1
    fi
    ok "fq 队列调度已应用到 $iface"
}

boost_limits() {
    atomic_write /etc/security/limits.d/99-vpnmax.conf <<'LIMITS'
* soft nofile 1048576
* hard nofile 1048576
* soft nproc 655360
* hard nproc 655360
root soft nofile 1048576
root hard nofile 1048576
root soft nproc 655360
root hard nproc 655360
LIMITS
    ok "资源限制已提升"
}

apply_rss() {
    # 多队列网络调优：所有 RX/TX 队列的 RPS/XPS + ethtool + fq 持久化。
    atomic_write /usr/local/sbin/vpnmax-net-tuning.sh <<'TUNE'
#!/bin/bash
set -u

iface=$(ip route 2>/dev/null | awk '/default/ {print $5; exit}')
[ -n "$iface" ] || { echo '[vpnmax-net-tuning] no default interface' >&2; exit 1; }
[ -d "/sys/class/net/$iface" ] || { echo "[vpnmax-net-tuning] interface not found: $iface" >&2; exit 1; }

cores=$(nproc 2>/dev/null || echo 1)
if [ "$cores" -ge 64 ]; then
    cpu_mask=ffffffffffffffff
else
    cpu_mask=$(printf '%x' $(( (1 << cores) - 1 )))
fi
rps_flow=$((cores * 32768))

command -v ethtool >/dev/null 2>&1 && {
    ethtool -G "$iface" rx 4096 tx 4096 2>/dev/null || true
    ethtool -K "$iface" tx-checksumming on rx-checksumming on 2>/dev/null || true
    ethtool -K "$iface" tso on gso on gro on 2>/dev/null || true
    ethtool -K "$iface" tx-udp-segmentation on 2>/dev/null || true
    ethtool -C "$iface" adaptive-rx off adaptive-tx off 2>/dev/null || true
    ethtool -C "$iface" rx-usecs 16 tx-usecs 16 2>/dev/null || true
}

rx_count=0
for queue in /sys/class/net/$iface/queues/rx-*; do
    [ -d "$queue" ] || continue
    printf '%s\\n' "$cpu_mask" > "$queue/rps_cpus" 2>/dev/null || true
    printf '%s\\n' "$rps_flow" > "$queue/rps_flow_cnt" 2>/dev/null || true
    rx_count=$((rx_count + 1))
done
for queue in /sys/class/net/$iface/queues/tx-*; do
    [ -d "$queue" ] || continue
    printf '%s\\n' "$cpu_mask" > "$queue/xps_cpus" 2>/dev/null || true
done

tc qdisc replace dev "$iface" root fq 2>/dev/null || true
if [ "$rx_count" -gt 0 ]; then
    sysctl -w net.core.rps_sock_flow_entries=$((rx_count * rps_flow)) >/dev/null 2>&1 || true
fi
echo "[vpnmax-net-tuning] applied iface=$iface cores=$cores rx_queues=$rx_count mask=$cpu_mask"
TUNE
    chmod +x /usr/local/sbin/vpnmax-net-tuning.sh
    atomic_write /etc/systemd/system/vpnmax-net-tuning.service <<'UNIT'
[Unit]
Description=vpnmax persistent network tuning
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/vpnmax-net-tuning.sh
[Install]
WantedBy=multi-user.target
UNIT
    run systemctl daemon-reload || true
    if ! run systemctl enable --now vpnmax-net-tuning.service; then
        warn "网络调优 systemd 服务启用失败，重启后可能不会自动恢复网卡参数"
    fi
    ok "多队列 RPS/XPS、ethtool、fq 已配置并持久化 (vpnmax-net-tuning.service)"
}

# 从 grub.cfg 解析 BBRv3 菜单项的完整标题路径（「子菜单>条目」；顶层则只有条目）。
# 独立成函数是为了可离线回归（ensure_grub_boot 调用它，测试可直接喂样例 grub.cfg）。
vpnmax_grub_find_bbrv3_entry() { # <grub.cfg>
    awk -F"'" '
        /^[[:space:]]*submenu /   { d++; st[d]=$2; next }
        /^[[:space:]]*menuentry / {
            if ($2 ~ /bbrv3/) { p=""; for (i=1;i<=d;i++) p=p st[i] ">"; print p $2; exit }
            inentry=1; next
        }
        # 只有 submenu 自己的收尾 } 才让 d 出栈：旧写法把同层前一个 menuentry 的收尾 }
        # 也当成 submenu 结束 → bbrv3 条目不是子菜单第一项时路径丢了「子菜单>」前缀。
        /^\}/                     { if (inentry) inentry=0; else if (d>0) d-- }
    ' "${1:-/boot/grub/grub.cfg}" 2>/dev/null || true
}

ensure_grub_boot() {
    [ -f /boot/grub/grub.cfg ] || {
        warn "未找到 /boot/grub/grub.cfg，跳过默认内核校验"
        return 1
    }
    # 用「子菜单>条目」的完整路径定位 BBRv3，而不是数字索引。
    # 为什么：grub.cfg 顶层既有 menuentry 也有 submenu，只数 menuentry 会把索引算错——
    # 2026-09-23 实测：脚本算出 index 1，而真实 index 1 是「Advanced options for <发行版>」
    # 子菜单（BBRv3 实际在子菜单第 0 项）——Ubuntu 与 Debian 的标题不同，但本函数是从 grub.cfg
    # 现读标题的，两个发行版都能解析。那次侬幸进对了，但装了新内核后子菜单第 0 项
    # 会变成新内核 → 引导到错内核。用标题路径则不受索引漂移影响（GRUB 手册：submenu>entry）。
    local path gd
    path=$(vpnmax_grub_find_bbrv3_entry /boot/grub/grub.cfg)

    if [ -z "$path" ]; then
        if grep -q 'vmlinuz-.*bbrv3' /boot/grub/grub.cfg 2>/dev/null; then
            warn "未解析出 BBRv3 独立菜单项（grub.cfg 里有 bbrv3 内核）；重启后用 uname -r 确认"
            return 0
        fi
        warn "grub.cfg 中未找到 BBRv3 菜单项"
        return 1
    fi

    gd=$(grep -oP '^GRUB_DEFAULT=\K.*' /etc/default/grub 2>/dev/null | head -1 || true)
    if [ "$gd" = "\"$path\"" ]; then
        ok "GRUB 默认引导项已指向 BBRv3（$path）"
        return 0
    fi

    local _esc="${path//&/\\&}"
    vpnmax_grub_backup || true
    if grep -q '^GRUB_DEFAULT=' /etc/default/grub 2>/dev/null; then
        run sed -i "s|^GRUB_DEFAULT=.*|GRUB_DEFAULT=\"$_esc\"|" /etc/default/grub
    else
        run bash -c "printf '%s\n' 'GRUB_DEFAULT=\"$_esc\"' >> /etc/default/grub"
    fi
    if ! command -v grub-script-check >/dev/null 2>&1 || grub-script-check /boot/grub/grub.cfg >/dev/null 2>&1; then
        info "grub.cfg 语法检查通过（或无 grub-script-check，直接更新）"
    else
        warn "现 grub.cfg 语法异常，仍尝试更新（已备份，失败可回滚）"
    fi
    if ! vpnmax_grub_update; then
        warn "GRUB 默认项可能未保存（已备份，见 \$BAK_DIR/grub-*）"
        return 1
    fi
    ok "GRUB 默认引导项已设为 BBRv3：$path"
    local setdef
    setdef=$(grep -oP '^[[:space:]]*set default=\K.*' /boot/grub/grub.cfg 2>/dev/null | tail -1 || true)
    [ -n "$setdef" ] && info "grub.cfg: set default=$setdef"
    return 0
}

# ── 智能带宽调优（移植自 byJoey/Actions-bbr-v3，非交互化） ──
# 根据服务器内存 + 带宽 + 线路区域自动计算 TCP buffer 大小
# 用法: VPNMAX_BUFFER_MODE=apac|smart|default bash deploy_optimize.sh
#   apac   = 亚太固定档（tcp_wmem 12MB / tcp_rmem 32MB）
#   smart  = 自动测速 + 按区域算 buffer
#   default = 不覆盖，保持 apply_sysctl 的默认值
get_tcp_buffer_cap_mb() {
    local mem_kb
    mem_kb=$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    if ! [[ "$mem_kb" =~ ^[0-9]+$ ]]; then
        echo 64
    elif ((mem_kb < 524288)); then
        echo 16
    elif ((mem_kb < 1048576)); then
        echo 32
    else
        echo 64
    fi
}

calculate_smart_buffer_mb() {
    local bandwidth="$1" region="$2" cap="$3"
    local buf=16
    bandwidth="${bandwidth%.*}"
    [[ "$bandwidth" =~ ^[0-9]+$ ]] && ((bandwidth > 0)) || bandwidth=1000
    if [[ "$region" == "overseas" ]]; then
        if ((bandwidth < 500)); then
            buf=16
        elif ((bandwidth < 1000)); then
            buf=48
        else buf=64; fi
    else # asia
        if ((bandwidth < 500)); then
            buf=8
        elif ((bandwidth < 1000)); then
            buf=12
        elif ((bandwidth < 2000)); then
            buf=16
        elif ((bandwidth < 5000)); then
            buf=24
        elif ((bandwidth < 10000)); then
            buf=28
        else buf=32; fi
    fi
    ((buf > cap)) && buf="$cap"
    echo "$buf"
}

# 亚太固定档：大 buffer，适合低延迟高带宽线路
apply_apac_tuning() {
    info "应用亚太线路 TCP 调优（固定档: wmem 12MB / rmem 32MB）..."
    local wmem_max=12582912 rmem_max=33554432
    local conf="/etc/sysctl.d/99-vpnmax-brutal.conf"
    # 全原子写：逐键经 vpnmax_sysctl_set 整文件重写（替代裸 sed -i），运行时经 sysctl --system 生效
    if [ -f "$conf" ]; then
        vpnmax_sysctl_set "$conf" "net.ipv4.tcp_wmem" "4096 16384 $wmem_max" || true
        vpnmax_sysctl_set "$conf" "net.ipv4.tcp_rmem" "4096 131072 $rmem_max" || true
        vpnmax_sysctl_set "$conf" "net.core.rmem_max" "$rmem_max" || true
        vpnmax_sysctl_set "$conf" "net.core.wmem_max" "$wmem_max" || true
    fi
    run sysctl --system >/dev/null 2>&1 || {
        run sysctl -w net.ipv4.tcp_wmem="4096 16384 $wmem_max" >/dev/null 2>&1 || true
        run sysctl -w net.ipv4.tcp_rmem="4096 131072 $rmem_max" >/dev/null 2>&1 || true
        run sysctl -w net.core.rmem_max="$rmem_max" >/dev/null 2>&1 || true
        run sysctl -w net.core.wmem_max="$wmem_max" >/dev/null 2>&1 || true
    }
    ok "亚太 TCP 调优已生效（wmem_max=$((wmem_max / 1024 / 1024))MB, rmem_max=$((rmem_max / 1024 / 1024))MB）"
    manifest "apac_tuning wmem_max=$wmem_max rmem_max=$rmem_max"
}

# 智能带宽调优：自动测速 → 按区域算 buffer → 写入 sysctl
apply_smart_bandwidth_tuning() {
    local bandwidth="${VPNMAX_BANDWIDTH:-}"
    local region="${VPNMAX_REGION:-}"
    # 自动检测区域（无交互）
    if [ -z "$region" ]; then
        local ip country
        ip=$(curl -s4m5 https://api.ipify.org 2>/dev/null || true)
        if [ -n "$ip" ]; then
            country=$(curl -s --connect-timeout 5 --max-time 8 "https://ipinfo.io/$ip/country" 2>/dev/null || true)
            case "$country" in
            JP | KR | TW | HK | SG | TH | VN | MY | ID | PH | IN | AU | NZ) region="asia" ;;
            US | CA | GB | DE | FR | NL | ES | IT | PL | CZ | SE | NO | FI | CH | AT | BE | IE | PT) region="overseas" ;;
            *) region="asia" ;; # 默认亚太（ vpnmax 主要用户群）
            esac
        else
            region="asia"
        fi
    fi
    # 自动测速（无交互，失败用默认值）
    if [ -z "$bandwidth" ]; then
        if command -v curl >/dev/null 2>&1; then
            local dl_bps dl_mbps
            # 用 curl 实测的平均速率 %{speed_download}（字节/秒），与下载实际耗时无关。
            # 旧写法拿下载字节数按「固定耗时 10s」折算，还多除了一个 10000：
            # 10MB/10s（真实 8 Mbit/s）会算成 800，带宽档永远顶格 → buffer 恒取最大档。
            dl_bps=$(curl -sLo /dev/null -w '%{speed_download}' --max-time 10 \
                "https://speed.cloudflare.com/__down?bytes=10000000" 2>/dev/null || true)
            dl_bps="${dl_bps%.*}"
            if [[ "$dl_bps" =~ ^[0-9]+$ ]] && ((dl_bps > 125000)); then   # >1 Mbit/s 才采信
                dl_mbps=$((dl_bps * 8 / 1000000))                        # 字节/秒 → Mbit/s
                [ "$dl_mbps" -ge 1 ] || dl_mbps=1
                bandwidth="$dl_mbps"
                info "自动测速: 约 ${dl_mbps} Mbit/s（10MB 下载实测）"
            fi
        fi
        [ -z "$bandwidth" ] && bandwidth=1000
    fi
    local cap buf_mb buf_bytes
    cap=$(get_tcp_buffer_cap_mb)
    buf_mb=$(calculate_smart_buffer_mb "$bandwidth" "$region" "$cap")
    buf_bytes=$((buf_mb * 1024 * 1024))
    local conf="/etc/sysctl.d/99-vpnmax-brutal.conf"
    if [ -f "$conf" ]; then
        vpnmax_sysctl_set "$conf" "net.ipv4.tcp_wmem" "4096 65536 $buf_bytes" || true
        vpnmax_sysctl_set "$conf" "net.ipv4.tcp_rmem" "4096 87380 $buf_bytes" || true
        vpnmax_sysctl_set "$conf" "net.core.rmem_max" "$buf_bytes" || true
        vpnmax_sysctl_set "$conf" "net.core.wmem_max" "$buf_bytes" || true
    fi
    run sysctl --system >/dev/null 2>&1 || {
        run sysctl -w net.ipv4.tcp_wmem="4096 65536 $buf_bytes" >/dev/null 2>&1 || true
        run sysctl -w net.ipv4.tcp_rmem="4096 87380 $buf_bytes" >/dev/null 2>&1 || true
        run sysctl -w net.core.rmem_max="$buf_bytes" >/dev/null 2>&1 || true
        run sysctl -w net.core.wmem_max="$buf_bytes" >/dev/null 2>&1 || true
    }
    ok "智能带宽调优已生效（区域=$region, 带宽=${bandwidth}Mbit, buffer=${buf_mb}MB, cap=${cap}MB）"
    manifest "smart_tuning region=$region bandwidth=${bandwidth}Mbit buffer=${buf_mb}MB cap=${cap}MB"
}
