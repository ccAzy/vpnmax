#!/usr/bin/env bash
# 本地门禁：一条命令复刻 CI 的四道检查（bats / shellcheck / lib 完整性 / 工作流自检）。
#
#   bash tools/run-tests.sh              # 全跑（与 CI 同口径）
#   bash tools/run-tests.sh --tests-only # 只跑 bats
#
# 任一道失败即返回非 0。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# Windows/MSYS 与部分精简镜像默认 locale 不是 UTF-8：bats 会把中文测试名编坏，
# 报 `bats: unknown test name` 且只执行 4/30（CI 是 Ubuntu，所以看不出来）。
# 这里显式挑一个真的可用 UTF-8 的 locale。
pick_locale() {
    local cand
    for cand in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
        if [ "$(LC_ALL=$cand locale charmap 2>/dev/null)" = "UTF-8" ]; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

case "${LC_ALL:-}" in
*[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*) : ;;
*)
    if vpnmax_locale="$(pick_locale)"; then
        export LC_ALL="$vpnmax_locale"
    else
        echo "警告：没找到可用的 UTF-8 locale，bats 可能把中文测试名编坏（表现为只跑 4/30）" >&2
    fi
    ;;
esac

PY="python3"
command -v python3 >/dev/null 2>&1 || PY="python"

TESTS_ONLY=false
for arg in "$@"; do
    case "$arg" in
    --tests-only) TESTS_ONLY=true ;;
    -h | --help)
        grep '^#' "$0" | grep -v '^#!' | head -6 | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    *)
        echo "未知参数: $arg（bash tools/run-tests.sh --help）" >&2
        exit 2
        ;;
    esac
done

fail=0
step() { printf '\n═══ %s ═══\n' "$1"; }

step "bats 单元测试（LC_ALL=${LC_ALL:-默认}）"
if ! command -v bats >/dev/null 2>&1; then
    echo "缺少 bats：apt-get install -y bats / npm i -g bats" >&2
    fail=1
else
    bats tests/ || fail=1
fi

if ! $TESTS_ONLY; then
    step "shellcheck（自有代码，与 CI 同口径）"
    if ! command -v shellcheck >/dev/null 2>&1; then
        echo "缺少 shellcheck：apt-get install -y shellcheck" >&2
        fail=1
    else
        # SC1090/SC1091 = 非字面量 source（lib 动态加载）；SC2015 = 本项目有意为之的 A && B || C 三元
        # 先拿退出码：shellcheck 0=无问题 1=有问题 >=2=自身出错（后者不能当成“过滤后为空”放行）
        sc_out=$(shellcheck -x --severity=warning -f gcc ./*.sh lib/*.sh lib/verify/*.sh tools/*.sh 2>&1)
        sc_rc=$?
        if [ "$sc_rc" -gt 1 ]; then
            printf 'shellcheck 自身失败（退出码 %s）：\n%s\n' "$sc_rc" "$sc_out"
            fail=1
        else
            sc_filtered=$(printf '%s\n' "$sc_out" | grep -vE 'SC1090|SC1091|SC2015' | grep -vE '^[[:space:]]*$' || true)
            if [ -n "$sc_filtered" ]; then
                printf '%s\n' "$sc_filtered"
                fail=1
            else
                echo "ok：无 warning 及以上问题"
            fi
        fi
    fi

    step "lib 完整性门禁（R1-R7）"
    "$PY" tools/check-lib-integrity.py || fail=1

    # workflow 也是代码：YAML 重复 key、run: 块 shell 语法、action 是否 pin 到 SHA。
    # 依赖 PyYAML（python3-yaml）；缺失时脚本退 2，按门禁失败处理而不是静默跳过。
    step "工作流自检（YAML / 内嵌 shell / action SHA pin）"
    "$PY" tools/check-workflows.py || fail=1
fi

if [ "$fail" -ne 0 ]; then
    printf '\n❌ 门禁未通过\n' >&2
    exit 1
fi
printf '\n✅ 门禁全部通过\n'
