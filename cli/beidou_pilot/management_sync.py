"""把角色授权发布给同一实例的 Lua、原生组队与快捷操作，永不复制凭据。"""

import json
import os
from pathlib import Path
import sys
import time

from .control_lease import atomic_write_text
from .workbench_config import load


def project(directory: Path, account: dict[str, str | int]) -> None:
    state = directory / "bot/management.state"
    try:
        config = load(directory)
        if config.account.fields(snapshot=True) != account:
            raise ValueError("本次运行账号与工作台绑定不符。")
    except (OSError, ValueError):
        # 编辑中、损坏或切换账号时撤销旧授权。不能把旧设置沿用到另一角色。
        atomic_write_text(state, "")
        print("工作台配置无效或绑定发生变化，已撤销本次托管授权。请核对 config.yml。", file=sys.stderr, flush=True)
        return
    lines = [f"manage_{module}=1\n" for module in config.management]
    if config.target_job is not None:
        lines.append(f"target_job={config.target_job}\n")
    lines.append(f"management_generation={config.generation}\n")
    atomic_write_text(state, "".join(lines))


def main() -> None:
    directory = Path(os.environ["BEIDOU_BOT_ROOT"]).parent
    account = json.loads((Path(os.environ["CLIENT_ROOT"]) / "account.json").read_text(encoding="utf-8"))
    path = directory / "config.yml"
    previous = None
    while True:
        try:
            info = path.lstat()
            version = (info.st_ino, info.st_mtime_ns, info.st_ctime_ns)
        except OSError:
            version = ()
        if version != previous:
            project(directory, account)
            previous = version
        if "--once" in sys.argv:
            return
        time.sleep(0.2)


if __name__ == "__main__":
    main()
