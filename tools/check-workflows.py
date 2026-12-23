#!/usr/bin/env python3
"""GitHub Actions 工作流自检 —— 让「CI 配错了」在推之前就暴露。

背景（2026-12-23）：vpnmax 的发布与内核构建都押在 workflow 上，但仓库里
`.yamllint` 从未被任何门禁调用，`test.yml` 也只检查 shell 源码。历史上
workflow 里写坏一个 `run:` 块或漏 pin 一个 action，只能等 push 后看 Actions
报错。本脚本把三道检查搬进本地门禁（learned from ccAzy/immortalwrt 分支 B
的「工作流自检（run 块 shell 语法）」）：

  1. YAML 可解析且无重复 key（PyYAML SafeLoader + 重复 key 检测）；
  2. 每个 step 的 `run:` 块单独过 `bash -n`（三引号 heredoc、多行脚本都覆盖）；
  3. 每个 `uses:` 必须是 `owner/repo@<40 位 commit SHA>`（拒绝浮动 tag/branch），
     `./` 本地 action 与 `docker://` 除外。

用法: python3 tools/check-workflows.py
退出码: 0 通过 / 1 有违规 / 2 缺少依赖（PyYAML 或 bash）
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover - CI 会先装 python3-yaml
    print("[FAIL] 缺少 PyYAML：apt-get install -y python3-yaml / pip install pyyaml", file=sys.stderr)
    sys.exit(2)

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / ".github" / "workflows"
PINNED_USES = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[^@]*)?@[0-9a-f]{40}$")


class UniqueKeyLoader(yaml.SafeLoader):
    """SafeLoader，但同一 mapping 里出现重复 key 时直接报错。"""


def _construct_mapping(loader: yaml.SafeLoader, node: yaml.MappingNode, deep: bool = False):
    mapping = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in mapping:
            raise yaml.constructor.ConstructorError(
                "while constructing a mapping",
                node.start_mark,
                f"发现重复的 key: {key!r}",
                key_node.start_mark,
            )
        mapping[key] = loader.construct_object(value_node, deep=deep)
    return mapping


UniqueKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_mapping
)


def find_bash() -> str | None:
    """找一个能真正执行的 bash。Windows 上 shutil.which('bash') 可能命中 WSL 存根。"""
    env = os.environ.get("VPNMAX_BASH")
    if env and Path(env).is_file():
        return env
    if os.name == "nt":
        for cand in (
            r"C:\Program Files\Git\usr\bin\bash.exe",
            r"C:\Program Files\Git\bin\bash.exe",
        ):
            if Path(cand).is_file():
                return cand
        return None
    return shutil.which("bash")


def step_label(wf: str, job: str, idx: int, step: dict) -> str:
    name = step.get("name") or step.get("id") or f"#{idx}"
    return f"{wf}:{job}:{name}"


def main() -> int:
    bash = find_bash()
    if not bash:
        print("[FAIL] 找不到可用的 bash（可用 VPNMAX_BASH 指定路径）", file=sys.stderr)
        return 2
    files = sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")])
    if not files:
        print(f"[FAIL] {WORKFLOWS} 下没有工作流文件", file=sys.stderr)
        return 1

    violations: list[str] = []
    jobs = 0
    run_blocks = 0
    uses_count = 0

    for path in files:
        rel = path.relative_to(ROOT).as_posix()
        try:
            data = yaml.load(path.read_text(encoding="utf-8"), Loader=UniqueKeyLoader)
        except yaml.YAMLError as exc:
            violations.append(f"{rel}: YAML 解析失败: {str(exc).splitlines()[0]}")
            continue
        if not isinstance(data, dict):
            violations.append(f"{rel}: 顶层不是 mapping")
            continue
        # PyYAML 按 YAML 1.1 解析，未加引号的 on: 会变成布尔键 True
        if "on" not in data and True not in data:
            violations.append(f"{rel}: 缺少触发条件 on:")
        body = data.get("jobs")
        if not isinstance(body, dict) or not body:
            violations.append(f"{rel}: 缺少 jobs:")
            continue

        for job_name, job in body.items():
            jobs += 1
            if not isinstance(job, dict):
                violations.append(f"{rel}:{job_name}: job 不是 mapping")
                continue
            if "uses" not in job and "runs-on" not in job:
                violations.append(f"{rel}:{job_name}: 既没有 runs-on 也没有 uses")
            if "runs-on" in job and "steps" not in job:
                violations.append(f"{rel}:{job_name}: 有 runs-on 但没有 steps")
            for idx, step in enumerate(job.get("steps") or []):
                if not isinstance(step, dict):
                    violations.append(f"{rel}:{job_name}: step #{idx} 不是 mapping")
                    continue
                if "uses" in step:
                    uses_count += 1
                    uses = step["uses"]
                    if not isinstance(uses, str):
                        violations.append(f"{rel}:{job_name}: step #{idx} 的 uses 不是字符串")
                    elif uses.startswith("./") or uses.startswith("docker://"):
                        pass
                    elif not PINNED_USES.match(uses):
                        violations.append(
                            f"{rel}:{job_name}:{step.get('name', idx)}: action 未 pin 到 40 位 SHA: {uses}"
                        )
                if "run" not in step:
                    continue
                script = step["run"]
                if not isinstance(script, str):
                    violations.append(f"{rel}:{job_name}:{step.get('name', idx)}: run 不是字符串")
                    continue
                run_blocks += 1
                with tempfile.NamedTemporaryFile(
                    "w", encoding="utf-8", suffix=".sh", newline="\n", delete=False
                ) as fh:
                    fh.write(script)
                    tmp = Path(fh.name)
                try:
                    res = subprocess.run(
                        [bash, "-n", str(tmp)],
                        capture_output=True,
                        text=True,
                        errors="replace",
                        timeout=30,
                        check=False,
                    )
                finally:
                    tmp.unlink(missing_ok=True)
                if res.returncode != 0:
                    detail = (res.stderr or res.stdout or "").strip().splitlines()
                    violations.append(
                        f"{step_label(rel, str(job_name), idx, step)}: bash -n 失败: "
                        + (detail[0] if detail else f"exit {res.returncode}")
                    )

    if violations:
        print(f"[FAIL] 工作流自检发现 {len(violations)} 处问题：", file=sys.stderr)
        for item in violations:
            print("  - " + item, file=sys.stderr)
        return 1
    print(
        f"[OK] 工作流自检通过：{len(files)} 个文件 / {jobs} 个 job / "
        f"{run_blocks} 个 run 块（bash -n）/ {uses_count} 个 action（全部 SHA pin）"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
