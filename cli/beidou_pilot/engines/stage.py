#!/usr/bin/env python3
"""通过客户端原生 API 读取启动和登录阶段，保留桌面坐标投影。"""

import argparse
import json
import math
from pathlib import Path
import re
import time

from . import engine_parser
from ..errors import ClientError, JsonObject
from ..observations import NativeObserver, project_geometry


def read_stage(root: Path | None = None, backend: str | None = None, *,
               open_deadline: float | None = None, observer: NativeObserver | None = None) -> JsonObject:
    observer = observer or NativeObserver(root, backend)
    if observer.session is None:
        return {"stage": "STOPPED", "running": False, "readonly": True,
                "backend": observer.backend, "source": "client-native-api", "unavailable": []}
    try:
        if open_deadline is None:
            report = observer.observe("stage")
        else:
            remaining = open_deadline - time.monotonic()
            if remaining <= 0:
                raise ClientError("native_observation_timeout", "登录等待期限已结束，未发布原生阶段观察请求。")
            # NativeObserver 可分别用完一次快照等待和一次只读请求等待。
            report = observer.observe("stage", timeout=min(3, remaining / 2))
    except ClientError as error:
        if error.code != "native_observation_not_ready" and (
                open_deadline is None or error.code not in {"native_observation_timeout", "native_observation_busy"}):
            raise
        report = {"stage": "STARTING", "source": "client-native-api", "readonly": True,
                  "backend": observer.backend,
                  "client": {"container_id": observer.session.container_id[:12],
                             "run_id": observer.session.run_id, "run_dir": str(observer.session.run_dir)},
                  "unavailable": [error.message]}
        if open_deadline is not None:
            report["observation_error"] = {"code": error.code, "message": error.message, "details": error.details}
    report["running"] = True
    report = project_geometry(report)
    report["renderer"] = None
    if observer.backend == "beidou":
        for filename in ("renderer.log", "wine.log"):
            path = observer.session.run_dir / filename
            if path.is_file():
                with path.open(errors="replace") as stream:
                    hardware = re.search(r'(?:GL_RENDERER:|renderer=|OpenGL renderer string:).*?(Intel|llvmpipe|softpipe|swrast)',
                                         stream.read(262144), re.IGNORECASE)
                if hardware:
                    report["renderer"] = "intel" if hardware[1].lower() == "intel" else "software"
                    break
    return report


def parse_open_deadline(arguments: tuple[str, ...] | None = None) -> float | None:
    parser = engine_parser(__doc__, arguments)
    parser.add_argument("--open-deadline", type=float, help=argparse.SUPPRESS)
    args = parser.parse_args(arguments)
    if args.open_deadline is not None and not math.isfinite(args.open_deadline):
        parser.error("登录等待期限必须是有限数。")
    return args.open_deadline


def main() -> None:
    print(json.dumps(read_stage(open_deadline=parse_open_deadline()), ensure_ascii=False))


if __name__ == "__main__":
    main()
