"""核对稳定更新清单。只读两个本地 JSON 文件，不触发发布。"""
import json
from pathlib import Path
import re
import sys


def identity(path, tag):
    manifest = json.loads(Path(path).read_text(encoding="utf-8"))
    version, build = manifest["version"], manifest["build"]
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
        raise ValueError("稳定版版本号格式错误")
    if tag != "v" + version or type(build) is not int or build <= 0:
        raise ValueError("稳定版标签、版本号或构建号无效")
    parts = [int(n) for n in version.split(".")]
    return parts + [0] * (3 - len(parts)), build


if __name__ == "__main__":
    previous, current, old_tag, new_tag = sys.argv[1:]
    old_version, old_build = identity(previous, old_tag)
    new_version, new_build = identity(current, new_tag)
    if new_version <= old_version or new_build <= old_build:
        sys.exit(f"::error::版本号和构建号必须同时递增，上一稳定版为 {old_tag} (Build {old_build})")
