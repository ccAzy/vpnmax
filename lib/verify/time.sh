#!/bin/bash
# lib/verify/time.sh — verify 侧时间检查
[ -n "${VPNMAX_VERIFY_TIME_LOADED:-}" ] && return 0
VPNMAX_VERIFY_TIME_LOADED=1

verify_time() {
    local _track=""
    echo "--- 时间同步 ---"
    if command -v chronyc >/dev/null 2>&1; then
        _track=$(chronyc tracking 2>/dev/null || true)
        # 判据与 lib/time.sh:ensure_time_sync 对齐：Leap status Normal 只说明没有闰秒事件，
        # 不代表已选中参考源（未同步时 Reference ID 以 '.' 开头）。只看 Leap 会报假绿灯。
        if printf '%s\n' "$_track" | grep -qE 'Leap status *: *Normal' &&
           ! printf '%s\n' "$_track" | grep -qE 'Reference ID *: *\.'; then
            ok "chrony 已同步（Leap Normal 且已选中参考源）"
            PASS=$((PASS + 1))
        else warn "chrony 未同步（$(printf '%s\n' "$_track" | grep -E 'Leap status|Reference ID' | tr '\n' ' ' | sed 's/ *$//')）"; fi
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
    local _off
    _off=$(timeout 5 ntpdate -q ntp.aliyun.com 2>&1 | grep -oE 'offset .* sec' | head -1 || true)
    [ -n "$_off" ] && info "NTP 偏移: $_off"
    # 恒返回 0：调用方（verify.sh）是 set -e 且裸调用本函数；
    # 若这里以「[ -n ] && ...」收尾，取不到 NTP 偏移时函数返回 1，
    # 会让 verify.sh 在「时间同步」这一段当场退出，后面所有检查全部跳过。
    return 0
}
