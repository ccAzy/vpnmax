#!/bin/bash
# lib/singbox.sh — sing-box 安装与投喂
[ -n "${VPNMAX_SINGBOX_LOADED:-}" ] && return 0
VPNMAX_SINGBOX_LOADED=1

# Argo 补丁哈希记录（apply_argo_patch 写入，仅作部署审计；可信判定以当前双哈希常量为准）
readonly SB_PATCH_MARKER="/etc/s-box/.sb-argo-patched.sha256"

sb_feed() { # sb_feed <超时秒数> - <<'KEYS'  ... KB: 用 stdin 传入按键
    local secs="${1:-120}"
    shift
    local out _before _after _pid _new_pids=""
    # 非交互环境里 TERM 常为 unknown/未设，sb 里的 tput 会报
    #   'unknown': I need something more specific.
    # 这是 ncurses 找不到终端类型，不是脚本错误——但用户会当成报错。
    local _term_orig="${TERM:-}"
    case "$_term_orig" in ''|unknown|UNKNOWN) export TERM=xterm ;; esac
    # 记录本函数开始前已有的 sb 进程，只杀本次新产生的孤儿（不误伤同机其他 sb 会话）
    _before=$(pgrep -f 'bash /usr/bin/sb' 2>/dev/null | sort -n | tr '\n' ' ' || true)
    out=$(timeout "$secs" sb "$@" 2>&1 || true) || true
    _after=$(pgrep -f 'bash /usr/bin/sb' 2>/dev/null | sort -n | tr '\n' ' ' || true)
    [ -z "$_term_orig" ] || export TERM="$_term_orig"
    for _pid in $_after; do
        case " $_before " in *" $_pid "*) ;; *) _new_pids="$_new_pids $_pid" ;; esac
    done
    [ -n "$_new_pids" ] && { for _pid in $_new_pids; do kill -9 "$_pid" 2>/dev/null || true; done; }
    # 输出追加进诊断日志（去色 + 脱敏），失败时便于回溯 sb 到底做了什么/卡在哪。
    # sb 每次调用会打印节点摘要/本地订阅地址（含 UUID/token）：这份日志必须 0600 且先脱敏，
    # 不能像旧实现那样把原样 stdout 追加到 world-readable 日志里（与 README「不留 token」矛盾）。
    if [ -n "$out" ]; then
        local _sblog="/var/log/vpnmax-sbfeed.log"
        if [ ! -e "$_sblog" ]; then ( umask 077; : >>"$_sblog" ) 2>/dev/null || true; fi
        chmod 600 "$_sblog" 2>/dev/null || true
        {
            printf '──[sb_feed t=%s] %s\n' "$secs" "$(date -Is)"
            printf '%s\n' "$out" | sed -E \
                -e 's/\x1B\[[0-9;]*[mK]//g' \
                -e 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/<uuid>/g' \
                -e 's#((vless|vmess|trojan|hysteria2|hy2|tuic|anytls)://)[^[:space:]]+#\1<redacted>#g' \
                -e 's#(https?://[^[:space:]/]+:[0-9]+)/[A-Za-z0-9_-]{8,64}/[^[:space:]]*#\1/<redacted>/#g'
        } >>"$_sblog" 2>/dev/null || true
    fi
    printf '%s' "$out" | _sb_console_filter
}

# 控制台瘦身：上游 sb 每次调用都重刷整套 ASCII banner + 菜单 + VPS 状态 + 节点摘要
# （7 次调用实测 921 行里 500+ 行是重复装饰，我方进度只占 53 行）。
# 过滤只去三类完全无信息量的东西，完整原文全量落在 /var/log/vpnmax-sbfeed.log：
#   ① 装饰：░ 拼字、~/- 分隔线、作者链接、菜单项
#   ② 状态块：VPS 状态 / 节点摘要（每次调用都刷一遍，且末尾会有我们自己的整洁版）
#   ③ 超长行：WARP 分流域名清单（上百个域名挤一行）
# 错误、提示、提问、确认一律保留——宁可多留，不能吞掉真正的报错。
_sb_console_filter() {
    sed -E 's/\x1B\[[0-9;]*[mK]//g; s/\x1B\[[0-9;]*[HJK]//g' | awk '
        BEGIN { skip = 0; n = 0; blank = 0 }
        { sub(/[ \t]+$/, "") }
        index($0, "░")            { next }
        /^~+$/                     { next }
        /^-{5,}$/                  { next }
        /甬哥/                     { next }
        /脚本快捷方式/             { next }
        /五协议共存脚本/           { next }
        /^ *[0-9]{1,2}\. /         { next }
        /VPS状态如下/              { skip = 1; n = 0; next }
        /Sing-box节点关键信息/     { skip = 1; n = 0; next }
        skip { n++; if (n > 12 || $0 ~ /^[[:space:]]*$/) skip = 0; next }
        /WARP-plus-Socks5状态：/   { next }
        /warp-socks5-ipv4优先/     { next }
        /本地IP订阅地址：/         { next }
        /^[[:space:]]*$/ { if (blank) next; blank = 1; print ""; next }
        { blank = 0; print }
    '
    return 0
}

# /usr/bin/sb 是否需要重新安装：不存在，或用户明确传了 --force。
# 独立成函数是为了可离线回归；2026-09-23 线上事故正是 FORCE=true 仍保留旧 sb。
sb_needs_install() {
    if ! command -v sb >/dev/null 2>&1; then
        return 0
    fi
    ${FORCE:-false}
}

# 只信任当前 vendor 的原版哈希和当前 Argo 补丁版哈希。
# 旧 marker 里保存的是“历史补丁哈希”，不能据此信任旧版本，否则更新永远不生效。
sb_hash_trusted() {
    local cur="${1:-}"
    [ -n "$cur" ] || return 1
    [ "$cur" = "$SB_SHA256" ] && return 0
    [ -n "${SB_ARGO_PATCHED_SHA256:-}" ] && [ "$cur" = "$SB_ARGO_PATCHED_SHA256" ] && return 0
    return 1
}

# 同目录暂存 → 校验暂存文件哈希 → 原子替换。
# 不能只检查 install 后目标非空：安装失败时旧 sb 仍非空，会把失败误报成成功。
install_sb_atomic() { # <源文件> <期望SHA256> [目标路径]
    local src="${1:-}" expected="${2:-}" dest="${3:-/usr/bin/sb}" stage got
    [ -s "$src" ] && [ -n "$expected" ] || return 1
    stage="${dest}.vpnmax.$$"
    rm -f "$stage" 2>/dev/null || true
    install -m 0755 "$src" "$stage" 2>/dev/null || {
        rm -f "$stage" 2>/dev/null || true
        return 1
    }
    got=$(sha256sum "$stage" 2>/dev/null | awk '{print $1}' || true)
    if [ "$got" != "$expected" ]; then
        rm -f "$stage" 2>/dev/null || true
        return 1
    fi
    mv -f "$stage" "$dest"
}

# vpnmax融合：sb.sh 零上游获取。顺序：①仓库自带 vendor/sb.sh
# ②自家 vpnmax raw（非上游）；两条路都走 SHA256 校验。
fetch_sb_sh() { # $1=输出路径
    local out="$1" src="" d
    for d in "${SCRIPT_DIR:-.}/vendor" "./vendor" "$(dirname "${BASH_SOURCE[0]:-.}")/../vendor" "/usr/local/lib/vpnmax/vendor"; do
        if [ -s "$d/sb.sh" ]; then
            src="$d/sb.sh"
            break
        fi
    done
    if [ -n "$src" ]; then
        info "使用仓库自带 vendor/sb.sh（零上游调用）"
        cp -a "$src" "$out" 2>/dev/null || return 1
    else
        info "本地无 vendor，回退自家 vpnmax raw（非上游）..."
        run curl -fsSL --connect-timeout 15 --max-time 120 -o "$out" "$SB_URL" || return 1
    fi
    [ -s "$out" ]
}

# sb.sh 生成的配置格式与 sing-box 内核版本是**成对**的：
# 内核能不能用，不由版本号决定，由**真实解析器**决定。
#
# 早先这里用「版本号 > 1.13 就判失败」，依据是「1.14 删除了旧 DNS server 格式」。
# 实测 1.14.4 用真实 sb.json 跑 `sing-box check`：**旧 DNS 格式仍然接受**，
# 真正需要的是 ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true
# （本项目 systemd drop-in 里本来就注入了）。也就是说硬编码版本号既会误杀可用版本，
# 也挡不住「版本号够新但配置真坏」的情况。
#
# 改为直接跑 `sing-box check -c sb.json`：解析通过 = 能用，解析失败 = 不能用，
# 不管装的是 1.13 还是 1.15。版本号只用于日志。
assert_singbox_core_compat() {
    local bin="/etc/s-box/sing-box" cfg="/etc/s-box/sb.json" ver out
    if [ ! -x "$bin" ]; then
        warn "未找到 $bin，跳过配置兼容性校验"
        return 0
    fi
    if [ ! -f "$cfg" ]; then
        warn "未找到 $cfg，跳过配置兼容性校验"
        return 0
    fi
    ver=$("$bin" version 2>/dev/null | awk '/version/{print $NF; exit}' || true)
    # 与服务运行时同一组兼容开关：只在 shell 里 export，不改服务配置
    out=$(ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true           ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true           "$bin" check -c "$cfg" 2>&1) && {
        ok "sing-box ${ver:-?} 能解析当前配置（sing-box check 通过）"
        return 0
    }
    fail "sing-box ${ver:-?} 无法解析 /etc/s-box/sb.json —— 装上去也起不来"
    printf '%s
' "$out" | grep -E 'FATAL|ERROR|decode|unknown field' | head -3 | sed 's/^/     /'
    warn "二选一：①换一个能解析当前配置的内核版本（VPNMAX_SINGBOX_PIN=<版本> 重跑）"
    warn "        ②升级 vendor/sb.sh 让配置生成跟上内核（见 vendor/README.md）"
    return 1
}

install_singbox_yg() {
    if ! ${FORCE:-false} && command -v sb &>/dev/null && [ -f /etc/s-box/sb.json ]; then
        ok "sing-box-yg 已安装，跳过（--force 覆盖）"
        return 0
    fi
    if ${FORCE:-false} && command -v sb &>/dev/null; then info "--force 已启用，强制重装 sing-box-yg"; fi
    # --force 的语义必须是覆盖已有 /usr/bin/sb。旧逻辑仍进入“哈希可信”分支，
    # 而旧 Argo 补丁哈希一直被 marker 信任，导致新版 vendor/sb.sh 永远装不上服务器。
    if sb_needs_install; then
        info "获取 sing-box-yg 管理脚本（锁定 commit ${SB_COMMIT:0:8}，vendor 优先零上游）..."
        local tmp
        tmp=$(mktemp /tmp/vpnmax-sb.XXXXXX) || {
            fail "创建 sb.sh 临时文件失败"
            return 1
        }
        if ! fetch_sb_sh "$tmp" || [ ! -s "$tmp" ]; then
            fail "sb.sh 获取失败（vendor 缺失且 $SB_URL 不可达）"
            rm -f "$tmp" 2>/dev/null || true
            return 1
        fi
        local actual
        actual=$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}' || true)
        if [ "$actual" != "$SB_SHA256" ]; then
            fail "sb.sh SHA256 校验失败（期望 ${SB_SHA256:0:12}... 实得 ${actual:-空}）—— 中止，防供应链篡改"
            rm -f "$tmp" 2>/dev/null || true
            return 1
        fi
        ok "sb.sh SHA256 校验通过"
        if ! run install_sb_atomic "$tmp" "$actual" /usr/bin/sb; then
            fail "原子覆盖 /usr/bin/sb 失败，旧文件保持不变"
            rm -f "$tmp" 2>/dev/null || true
            return 1
        fi
        manifest "sb.sh installed commit=${SB_COMMIT} sha256=$actual"
        rm -f "$tmp" 2>/dev/null || true
        [ -s /usr/bin/sb ] || {
            fail "/usr/bin/sb 写入失败"
            return 1
        }
        ok "sing-box-yg 管理脚本已安装（commit ${SB_COMMIT:0:8}）"
    else
        # 重跑复查：即使 sb 已存在，也校验其哈希是否等于当前原版或当前 Argo 补丁版。
        # 历史补丁哈希不自动可信；vendor 更新后必须覆盖旧 sb。
        local cur_sha
        cur_sha=$(sha256sum /usr/bin/sb 2>/dev/null | awk '{print $1}' || true)
        if [ "$cur_sha" = "$SB_SHA256" ]; then
            ok "sing-box-yg 哈希与当前 vendor 原版一致，保持"
        elif sb_hash_trusted "$cur_sha"; then
            ok "sing-box-yg 哈希命中当前 Argo 补丁版白名单，保持"
        else
            warn "现有 /usr/bin/sb 哈希不在可信集合（原版/补丁版），从 vendor/自家源重新获取覆盖..."
            local tmp
            tmp=$(mktemp /tmp/vpnmax-sb.XXXXXX) || {
                fail "创建 sb.sh 临时文件失败"
                return 1
            }
            if ! fetch_sb_sh "$tmp" || [ ! -s "$tmp" ]; then
                fail "sb.sh 重新获取失败（vendor 缺失且 $SB_URL 不可达）"
                rm -f "$tmp" 2>/dev/null || true
                return 1
            fi
            local actual
            actual=$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}' || true)
            if [ "$actual" != "$SB_SHA256" ]; then
                fail "sb.sh 重新下载后 SHA256 仍不匹配（期望 ${SB_SHA256:0:12}... 实得 ${actual:-空}）—— 中止，防供应链篡改"
                rm -f "$tmp" 2>/dev/null || true
                return 1
            fi
            if ! run install_sb_atomic "$tmp" "$actual" /usr/bin/sb; then
                fail "原子覆盖 /usr/bin/sb 失败，旧文件保持不变"
                rm -f "$tmp" 2>/dev/null || true
                return 1
            fi
            manifest "sb.sh re-installed (hash drift) commit=${SB_COMMIT} sha256=$actual"
            rm -f "$tmp" 2>/dev/null || true
            [ -s /usr/bin/sb ] || {
                fail "/usr/bin/sb 写入失败"
                return 1
            }
            cur_sha="$actual"
            ok "sing-box-yg 已重新下载并校验"
        fi
        ok "sing-box-yg 管理脚本已就绪 (sha=${cur_sha:0:12})"
    fi
    sleep 1

    # 跳过条件必须同时满足「配置在」和「内核在」。
    # 只看 sb.json 的后果：内核被删/被升级失败/被杀软误删时，脚本仍判「已安装」并跳过，
    # 于是留下一个没有内核的机器（服务 crash loop，脚本却继续往下走）。
    [ -f /etc/s-box/sb.json ] && [ -x /etc/s-box/sing-box ] && {
        ok "sing-box 已安装，跳过"
        return 0
    }
    systemctl is-active sb >/dev/null 2>&1 && {
        ok "sing-box 服务运行中"
        return 0
    }
    systemctl is-active xr >/dev/null 2>&1 && {
        ok "xray 服务运行中"
        return 0
    }

    info "自动安装 sing-box（全默认配置，全程无需操作）..."
    sleep 2
    run rm -f /etc/systemd/system/sing-box.service /etc/systemd/system/sb.service /etc/systemd/system/xr.service
    run systemctl daemon-reload || true
    # 安装流程: 1 → ''(开放端口) → ''(最新内核) → ''(自签) → ''(随机端口) → ''(不共用)
    if ! $DRY_RUN; then
        printf '1\n\n\n\n\n0\n0\n0\n' | sb_feed 300 || { warn "sb 安装菜单执行异常"; }
    else
        info "[dry-run] printf '1\\n\\n\\n\\n\\n' | timeout 300 sb"
    fi

    if [ -f /etc/s-box/sb.json ]; then
        ok "sing-box 安装完成"
        return 0
    fi
    if systemctl is-active sb >/dev/null 2>&1 || systemctl is-active xr >/dev/null 2>&1; then
        ok "sing-box 已运行（检测到服务）"
        return 0
    fi
    fail "sing-box 未能自动完成安装"
    info "修复后重试: bash deploy_singbox.sh"
    return 1
}

assert_sb_menu() {
    [ -x /usr/bin/sb ] || return 0
    local banner
    banner=$(printf '0\n0\n' | timeout 10 bash /usr/bin/sb 2>&1 | sed -E 's/\x1B\[[0-9;]*[mK]//g' || true)
    # 预期：部署脚本注释锁定的是 v2x 系列（sing-box-yg）。抓到版本号便于人工对表；
    # 抓不到也继续（可能 sb 启动即进子菜单），但记录到日志供排查。
    local ver
    ver=$(printf '%s' "$banner" | grep -oE 'v[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)
    if [ -n "$ver" ]; then
        info "sb 版本指纹: $ver（脚本投喂序列按锁定 SB_COMMIT 编写）"
        if ! printf '%s' "$ver" | grep -qE '^v2'; then
            warn "sb 版本 $ver 不是脚本预期的 v2x 系列，菜单序号可能漂移；若后续步骤失败请核对 SB_COMMIT/SB_SHA256 并检查 /var/log/vpnmax-sbfeed.log"
        fi
    else
        info "[sb] 未从横幅识别到版本号，继续（依赖 SB_SHA256 锁定的菜单结构）"
    fi
    # 菜单契约：下面各处的投喂序列写死了主菜单序号（1 安装 / 9 刷新 / 15 换IP / 0 退出）。
    # vendor/sb.sh 是 pin 死的；一旦将来 re-pin 换了菜单结构，这里在部署开头就告警，
    # 而不是等 printf 序列喂错、timeout 到点才发现「安装产物缺失」。
    local _m _miss=""
    for _m in '1. 一键安装 Sing-box' '9. 刷新并查看节点' '15. 更换IP刷新本地IP' '0. 退出脚本'; do
        grep -qF -- "$_m" /usr/bin/sb 2>/dev/null || _miss="$_miss [$_m]"
    done
    if [ -n "$_miss" ]; then
        warn "sb 主菜单与投喂序列契约不符（缺失:${_miss}）；序号可能已漂移，请复核 SB_COMMIT/SB_SHA256 与 lib/singbox.sh / lib/argo.sh 的 printf 序列"
    else
        info "sb 主菜单契约匹配（1/9/15/0 序号均在位）"
    fi
    manifest "sb banner probe ver=${ver:-none}"
    return 0
}

apply_argo_patch() {
    [ -f /usr/bin/sb ] || {
        warn "sb.sh 不存在，跳过 Argo 协议补丁"
        return 1
    }
    if grep -q -- '--protocol http2' /usr/bin/sb; then
        run sed -i 's/--protocol http2/--protocol auto/g' /usr/bin/sb
        if grep -q -- '--protocol auto' /usr/bin/sb && ! grep -q -- '--protocol http2' /usr/bin/sb; then
            ok "Argo 传输协议已优化: http2 → auto (QUIC 优先，自动回退)"
            # 记录补丁后的哈希到白名单标记，供重跑复查 /usr/bin/sb 时命中（见 install_singbox_yg）
            if ! $DRY_RUN; then
                sha256sum /usr/bin/sb 2>/dev/null | awk '{print $1}' >"$SB_PATCH_MARKER" 2>/dev/null || true
                manifest "argo patch applied; sb patched sha256 recorded"
            fi
        else
            warn "Argo 协议补丁未完全生效，请检查 /usr/bin/sb"
        fi
    else
        info "Argo 已是 auto 协议，跳过补丁"
    fi
    if pgrep -f 'cloudflared.*--protocol http2' >/dev/null 2>&1; then
        warn "检测到旧 http2 Argo 进程，下次重启 Argo 时生效"
    fi
    return 0
}

# ── IPv4 入口切换（SB 15-1）+ 出口校验（只读告警，不动库）──
# 入口IP（订阅 server:）走 SB 15-1：sb 管理 server_ip.log，最稳；出口 strategy 1.13 已无 SB 菜单，
# 若直接 jq 强写易 FATAL，故 deploy 仅切入口，出口由 verify 只读告警，手动 15-1 + --force 重跑兜底
force_ipv4_lock() {
    info "切换入口IP为 IPv4（SB 15-1）..."
    if [ ! -f /etc/s-box/sb.json ]; then
        warn "sb.json 不存在，跳过"
        return 0
    fi
    if ${DRY_RUN:-false}; then
        info "[dry-run] 将执行 SB 15-1 切换入口为 IPv4"
        return 0
    fi
    if declare -F ensure_singbox_legacy_env >/dev/null 2>&1; then ensure_singbox_legacy_env || true; fi
    # SB 15-1：刷新本地IP并选 IPv4 输出（回车默认即 IPv4）
    # 入口IP核心切换(ipuuid写server_ip.log)必然完成；sbshare重生成订阅耗时较长，
    # 给足 90s 超时并在其后校验订阅文件 server: 已同步 v4，未同步则提示下轮重试
    if command -v sb >/dev/null 2>&1; then
        printf "15\n1\n" | sb_feed 90 2>&1 | tail -n 5 || true
        sleep 3
        local cur_ip
        cur_ip=$(cat /etc/s-box/server_ip.log 2>/dev/null || true)
        if echo "$cur_ip" | grep -q "^[0-9]"; then
            ok "入口IP已切 IPv4 ($cur_ip)"
            # 校验订阅文件 server 字段是否已同步为 v4（sbshare 可能因超时未完成）。
            # 用 sub_server_ip 取，与下面链接打印同一真相源——各查各的会出现
            # 「告警说还是 IPv6、链接却全是 IPv4」的自相矛盾。
            local _env_srv=""
            declare -F sub_server_ip >/dev/null 2>&1 && _env_srv=$(sub_server_ip 2>/dev/null || true)
            if [ -z "$_env_srv" ] || printf '%s' "$_env_srv" | grep -q ':' || \
               printf '%s' "$_env_srv" | grep -q '\['; then
                warn "订阅 server 仍为 IPv6 ($_env_srv)，sbshare 可能未在超时内完成，建议重跑 bash deploy_singbox.sh --force"
            elif [ "$_env_srv" != "$cur_ip" ]; then
                warn "订阅 server ($_env_srv) 与入口 IP ($cur_ip) 不一致，建议重跑 bash deploy_singbox.sh --force"
            else ok "订阅 server: 已同步 IPv4 入口 ($_env_srv)"; fi
        else warn "入口IP仍非 IPv4 ($cur_ip)，请手动 sb→15→1"; fi
        # 此处不再打印订阅地址：末尾 step 7 之后统一打印一次（前文打印一次、文末又一次，
        # 两段完全相同，看着像重复输出的 bug）。
    else
        warn "sb 不存在，跳过入口切换"
    fi
    # 出口校验：G2（vpnmax）目标改为 prefer_ipv4——与 7 台调优最佳状态对齐
    # （ipv4_only 在有 v6 的机器上会掐断 v6 回退；prefer_ipv4 优先 v4、v4 不通回退 v6）。
    # 幂等：cmp 无变化不碰文件不动服务。
    # bad 分别收集两处不符合的值，用 / 连接；两处都空才算合格。
    # （旧写法直接字符串相加，一处为空就会拼出 prefer_ipv6null 这种假值）
    local bad="" _b1="" _b2=""
    _b1=$(jq -r '.route.rules[]? | select(.strategy != null and .strategy != "prefer_ipv4") | .strategy' /etc/s-box/sb.json 2>/dev/null | head -1 || true)
    _b2=$(jq -r '.outbounds[]? | select((.type=="direct" or .type=="socks") and .domain_strategy != "prefer_ipv4") | (.domain_strategy // "未设置")' /etc/s-box/sb.json 2>/dev/null | head -1 || true)
    if [ -n "$_b1" ] && [ -n "$_b2" ]; then bad="route=${_b1} / outbound=${_b2}"
    elif [ -n "$_b1" ]; then bad="route=${_b1}"
    elif [ -n "$_b2" ]; then bad="outbound=${_b2}"; fi
    if [ -n "$bad" ]; then
        info "出口非 prefer_ipv4 ($bad)，尝试对齐..."
        local _sj
        _sj="$(mktemp /etc/s-box/.sb.json.XXXXXX 2>/dev/null || true)"
        if [ -n "$_sj" ] && jq '(.route.rules[]? | select(.strategy != null) | .strategy) = "prefer_ipv4" | (.dns.strategy? | select(. != null)) = "prefer_ipv4" | (.dns.servers[]? | select(.strategy != null) | .strategy) = "prefer_ipv4" | (.outbounds[]? | select(.type=="direct" or .type=="socks") | .domain_strategy) = "prefer_ipv4"' /etc/s-box/sb.json >"$_sj" 2>/dev/null && [ -s "$_sj" ] && ! cmp -s /etc/s-box/sb.json "$_sj" 2>/dev/null; then
            atomic_place "$_sj" /etc/s-box/sb.json "bak.ipv4" || rm -f "$_sj" 2>/dev/null || true
            jq empty /etc/s-box/sb.json 2>/dev/null && systemctl try-restart sing-box 2>/dev/null || systemctl restart sing-box 2>/dev/null || true
            sleep 2
            ok "出口已切 prefer_ipv4"
        else
            rm -f "${_sj:-/nonexistent}" 2>/dev/null || true
            warn "出口修复失败，保持原状"
        fi
    else ok "出口已是 prefer_ipv4"; fi
}

# sing-box 1.12+ legacy domain_strategy 兼容：必须注入环境变量否则 FATAL
ensure_singbox_legacy_env() {
    local dropin="/etc/systemd/system/sing-box.service.d/99-vpnmax.conf"
    local _dropin_changed=false
    # 确保 drop-in 存在且包含 Environment
    if [ ! -f "$dropin" ] || ! grep -q "ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS" "$dropin" 2>/dev/null; then
        if ${DRY_RUN:-false}; then
            info "[dry-run] 将写入 $dropin: Environment=ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true"
            return 0
        fi
        # 按键合并写同一个 99-vpnmax.conf：保留 hardening 写入的 LimitNOFILE，不再整文件覆盖。
        vpnmax_systemd_dropin_set sing-box LimitNOFILE 1048576 || true
        if vpnmax_systemd_dropin_set sing-box Environment "ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true"; then
            ok "已注入 sing-box 兼容环境变量 ($dropin)"
            _dropin_changed=true
        else
            warn "写入 sing-box legacy 环境变量 drop-in 失败 ($dropin)"
        fi
        # 兼容 sb/xr 服务也注入（若存在）
        for svc in sb xr; do
            if [ -f "/etc/systemd/system/${svc}.service" ]; then
                vpnmax_systemd_dropin_set "$svc" Environment "ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true" ||
                    warn "写入 ${svc} legacy 环境变量 drop-in 失败"
            fi
        done
        systemctl daemon-reload 2>/dev/null || true
        # drop-in 有变化才重启（幂等：无变化不动服务）
        if [ "$_dropin_changed" = true ] && systemctl is-active sing-box >/dev/null 2>&1; then
            systemctl try-restart sing-box 2>/dev/null || systemctl restart sing-box 2>/dev/null || true
            sleep 2
        fi
    fi
    # 额外校验：若仍在 crash loop，强制重启一次
    if systemctl is-failed sing-box >/dev/null 2>&1; then
        warn "检测到 sing-box 失败状态，尝试重启"
        systemctl restart sing-box 2>/dev/null || true
        sleep 2
    fi
    # 重跑时 sing-box 常处在 sb 触发的重启窗口内，单次 is-active 会误报
    # 「仍未运行」——实测同一时刻查是 down、几秒后就是 active。
    local _i
    for _i in $(seq 1 10); do
        systemctl is-active sing-box >/dev/null 2>&1 && break
        sleep 1
    done
    if systemctl is-active sing-box >/dev/null 2>&1; then
        ok "sing-box 运行正常（legacy env 已生效）"
    else
        warn "sing-box 仍未运行，请检查 journalctl -u sing-box"
    fi
}
