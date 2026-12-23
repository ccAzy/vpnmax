#!/usr/bin/env bats
# tests/test_regressions.bats
#
# 2026-11-15 那轮「修 → 测 → 修」循环里暴露过的缺陷，逐个钉成回归。
# 每条都对应一个真实发生过的事故（见 CHANGELOG.md 同名日期）。

# ─────────────────────────── P0：订阅全空 ───────────────────────────

@test "vendor/sb.sh 不再用 sed 's://.*::g' 破坏 JSON（P0 订阅全空根因）" {
    # 那个 sed 的分隔符是 ':'，实际语义是「从 // 删到行尾」。
    # WARP private_key 是 base64，约 1% 概率含 //，一出现整条订阅静默变空。
    run grep -c "sed 's://.*::g'" vendor/sb.sh
    [ "$output" = "0" ]
}

@test "含 // 的 JSON 值经 cat|jq 后完好（P0 语义回归）" {
    command -v jq >/dev/null 2>&1 || skip "jq 缺失"
    run bash -c 'printf "%s" "{\"private_key\":\"mBqPJven//fRcu218=\"}" | cat | jq -r .private_key'
    [ "$output" = "mBqPJven//fRcu218=" ]
    [ "$status" -eq 0 ]
}

# ─────────────────────────── 并发互斥 ───────────────────────────

@test "并发锁：活进程持有的锁会拒绝第二个实例" {
    d=$(mktemp -d)
    sleep 30 &
    holder=$!
    printf '%s\n' "$holder" >"$d/vpnmax-system.pid"
    run env VPNMAX_LOCK_DIR="$d" bash -c 'source lib/common.sh; vpnmax_lock system'
    kill "$holder" 2>/dev/null || true
    rm -rf "$d"
    [ "$status" -ne 0 ]
    [[ "$output" == *"另一个 vpnmax 实例正在运行"* ]]
}

@test "并发锁：陈旧 pidfile（进程已死）会被自动接管" {
    d=$(mktemp -d)
    printf '999999\n' >"$d/vpnmax-system.pid"   # 几乎不可能存在的 PID
    run env VPNMAX_LOCK_DIR="$d" bash -c 'source lib/common.sh; vpnmax_lock system; echo acquired'
    rm -rf "$d"
    [ "$status" -eq 0 ]
    [[ "$output" == *"acquired"* ]]
}

@test "并发锁：正常退出后锁文件被清掉（EXIT trap 用全局变量）" {
    d=$(mktemp -d)
    # 关键回归：trap 里若引用函数内的 local lockfile，函数返回后变量已出栈，
    # 会报 "lockfile: unbound variable" 且锁文件删不掉。
    run env VPNMAX_LOCK_DIR="$d" bash -c 'source lib/common.sh; vpnmax_lock system'
    found=$(ls "$d"/vpnmax-system.pid 2>/dev/null | wc -l)
    rm -rf "$d"
    [ "$status" -eq 0 ]
    [ "$found" -eq 0 ]
    [[ "$output" != *"unbound variable"* ]]
}

# ─────────────────────────── 订阅 server 真相源 ───────────────────────────

@test "sub_server_ip 优先取 clmi.yaml 的 server（而不去查外部 IP）" {
    d=$(mktemp -d)
    printf 'proxies:\n  - name: x\n    server: 203.0.113.9\n    port: 443\n' >"$d/clmi.yaml"
    # 直接调用真实函数（VPNMAX_CLMI_YAML 是测试用路径覆盖，默认仍是 /etc/s-box/clmi.yaml）。
    # 旧测试自己重抄了一遍 grep|sed|tr 管道——函数改坏了测试照样绿，等于没钉住。
    run env VPNMAX_CLMI_YAML="$d/clmi.yaml" bash -c 'source lib/common.sh; source lib/subscription.sh; sub_server_ip'
    rm -rf "$d"
    [ "$status" -eq 0 ]
    [ "$output" = "203.0.113.9" ]
}

@test "端口 / token 白名单拒绝畸形值（订阅链接拼接前的防线）" {
    run bash -c '
        source lib/common.sh
        source lib/subscription.sh
        vpnmax_valid_subport 48245 || exit 1
        vpnmax_valid_subport 80    && exit 1     # 低于 1024
        vpnmax_valid_subport abc   && exit 1
        vpnmax_valid_subtoken "b52aa6ff-b2b2-4994-9ab8-ef7aab8e17c5" || exit 1
        vpnmax_valid_subtoken "ab" && exit 1      # 太短
        vpnmax_valid_subtoken "has space" && exit 1
        exit 0
    '
    [ "$status" -eq 0 ]
}

# ─────────────────────────── verify 的孤儿进程泄漏 ───────────────────────────

@test "TUIC 自检按唯一配置名清理，不退回 kill \\$!（每跑一次漏一个进程）" {
    # 旧写法 kill -9 $_vpid 杀的是 timeout，sing-box 会被孤儿化继续跑
    run grep -c 'kill -9 \$_vpid' lib/verify/tuic.sh
    [ "$output" = "0" ]
    run grep -c "pkill -9 -f 'vpnmax-verify-tuic" lib/verify/tuic.sh
    [ "$output" -ge 1 ]
}

@test "TUIC 自检临时文件落在私有 mktemp 目录，不再写固定 /tmp 名" {
    # root 对固定 /tmp 名做 ">" 会被本地用户预置符号链接利用覆盖任意文件。
    run grep -c '/tmp/vpnmax-verify-tuic\.json' lib/verify/tuic.sh
    [ "$output" = "0" ]
    run grep -c 'mktemp -d /tmp/vpnmax-verify-tuic\.XXXXXX' lib/verify/tuic.sh
    [ "$output" -ge 1 ]
    run grep -c 'rm -rf "\$_tdir"' lib/verify/tuic.sh
    [ "$output" -ge 1 ]
}

@test "cleanup/deploy_optimize 按进程名精确杀 sing-box/xray（不再 pkill -f）" {
    run grep -c 'pkill -[0-9]* -f sing-box' cleanup.sh
    [ "$output" = "0" ]
    run grep -c 'pkill -[0-9]* -f xray' deploy_optimize.sh
    [ "$output" = "0" ]
    run grep -c 'pkill -15 -x sing-box' cleanup.sh
    [ "$output" -ge 1 ]
    run grep -c 'pkill -9 -x sing-box' deploy_optimize.sh
    [ "$output" -ge 1 ]
}

@test "verify.sh 不再保留 TUIC 检查的第二份内联副本" {
    # 双实现是那个 bug 两份都有的根源；只保留 lib/verify/tuic.sh 一份
    run grep -c 'timeout 4 /etc/s-box/sing-box run -c /tmp/vpnmax-verify-tuic.json' verify.sh
    [ "$output" = "0" ]
    run grep -c 'verify_tuic' verify.sh
    [ "$output" -ge 1 ]
}

# ─────────────────────────── 参数与输出分级 ───────────────────────────

@test "未知参数被拒（--no-reboo 曾会重启服务器）" {
    for f in deploy_optimize.sh deploy_singbox.sh bootstrap.sh; do
        run bash "$f" --bogus-flag
        [ "$status" -eq 2 ] || return 1
        [[ "$output" == *"未知参数"* ]] || return 1
    done
}

@test "警告分级：warn 进汇总、note 进可选组、hint 不进汇总" {
    run bash -c '
        source lib/common.sh
        warn "核心问题" >/dev/null
        note "可选组件" >/dev/null
        hint "长期提示" >/dev/null
        printf "%s|%s\n" "${#VPNMAX_WARNINGS[@]}" "${#VPNMAX_NOTES[@]}"
    '
    [ "$output" = "1|1" ]
}

# ─────────────────────────── 部署输出瘦身 ───────────────────────────

@test "上游装饰行被过滤（banner/菜单/分隔线），错误与提示保留" {
    run bash -c '
        source lib/common.sh
        source lib/singbox.sh
        printf "%s\n" \
          "  ░██   ░██  " \
          "~~~~~~" \
          "甬哥Github项目" \
          " 1. 一键安装 Sing-box" \
          "Sing-box状态：未安装" \
          "下载失败：网络不可达" | _sb_console_filter
    '
    [[ "$output" != *"░"* ]]
    [[ "$output" != *"甬哥"* ]]
    [[ "$output" != *"1. 一键安装"* ]]
    [[ "$output" == *"下载失败"* ]]
}

# ───────────────────────── 门禁脚本自身（tools/run-tests.sh） ─────────────────────────

@test "tools/run-tests.sh --help 退 0，且不把 shebang 当说明打出来" {
    run bash tools/run-tests.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"本地门禁"* ]]
    [[ "$output" != *"#!/usr/bin/env bash"* ]]
}

@test "tools/run-tests.sh 未知参数退 2，不静默跑全量" {
    run bash tools/run-tests.sh --bogus-flag
    [ "$status" -eq 2 ]
    [[ "$output" == *"未知参数"* ]]
}

# ───────────────────────── 三轮质检：生命周期 / 口径一致性回归 ─────────────────────────

@test "deploy_optimize：拿锁后重装 EXIT trap（vpnmax_lock 的 trap 会覆盖 cleanup，BBR_TMPDIR 泄漏）" {
    run bash -c 'awk "/vpnmax_lock system/{seen=1} seen && /^trap cleanup EXIT/{found=1} END{exit !found}" deploy_optimize.sh'
    [ "$status" -eq 0 ]
}

@test "verify.sh 进程检查用 pgrep -x sing-box（与 cleanup/optimize 的 pkill -x 同口径）" {
    run grep -c 'pgrep -f sing-box' verify.sh
    [ "$output" = "0" ]
    run grep -c 'pgrep -x sing-box' verify.sh
    [ "$output" -ge 1 ]
}

@test "deploy_singbox：RESET_SUB=true 归一为 1（否则已部署机整段跳过，轮转不生效）" {
    run grep -c '1 | true | yes) RESET_SUB=1' deploy_singbox.sh
    [ "$output" -ge 1 ]
}

@test "check-lib-integrity：先判违规再打 [OK]（失败时不再先印一行「全部通过」）" {
    run bash -c 'awk "/^if violations:/{v=NR} /print\(f\"\[OK\]/{o=NR} END{exit !(v && o && v < o)}" tools/check-lib-integrity.py'
    [ "$status" -eq 0 ]
}
