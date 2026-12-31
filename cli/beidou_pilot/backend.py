"""为命令层提供固定客户端根目录和受控引擎执行边界。"""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from typing import Iterator, cast
import uuid

from .engines.desktop import DesktopActions
from .engines.inventory import query_inventory, read_inventory
from .engines.observe import read_observation
from .engines.quests import parse_quest_ids, read_quests
from .engines.stage import parse_open_deadline, read_stage
from .engines.ui import read_ui
from .errors import ClientError, JsonObject
from .instances import InstancePaths
from .observations import NativeObserver, project_geometry
from .runtime import load_runtime


_READS_WITH_OPTIONS = {"stage", "inventory", "quests"}
_GEOMETRY_READS = {"dialog", "hotkeys", "notifications", "shop"}
_NATIVE_READS = _READS_WITH_OPTIONS | _GEOMETRY_READS | {"observe", "scene", "character", "interaction", "ui"}


def _backend_failed(name: str, exit_code: int, stderr: str, stdout: str = "") -> ClientError:
    return ClientError("backend_failed", "客户端引擎执行失败。",
                       {"engine": name, "exit_code": exit_code, "stderr": stderr.strip(), "stdout": stdout})


class Backend:
    def __init__(self, client_root: Path, name: str = "beidou", instance: str = "default") -> None:
        self.root = client_root.resolve()
        self.name = name
        self.paths = InstancePaths(self.root, name, instance)
        self.instance = instance
        self.runtime = load_runtime(self.root, name, instance)

    def _run(self, name: str, arguments: list[str], *, payload: str | None = None,
             stream: bool = False, stream_stdout: bool = False) -> str:
        if name == "runtime-ui":
            command = [sys.executable, str(Path(__file__).resolve().parents[1] / "runtime-ui.py"), *arguments]
        elif name in _NATIVE_READS or name in {"desktop", "record"}:
            command = [sys.executable, "-P", "-m", "beidou_pilot.engines." + name.replace("-", "_"), *arguments]
        else:
            raise ClientError("unknown_engine", "未知客户端引擎。", {"engine": name})
        environment = os.environ.copy()
        environment["CLIENT_ROOT"] = str(self.root)
        environment["MAPLE_BACKEND"] = self.name
        environment["MAPLE_INSTANCE"] = self.instance
        environment["PYTHONPATH"] = str(Path(__file__).resolve().parents[1])
        cancel_path: Path | None = None
        if (name == "record" or (name == "desktop" and arguments and arguments[0] == "execute")) and "--cancel-file" not in arguments:
            stage = self.read("stage")
            client = cast(JsonObject | None, stage.get("client"))
            if client is None:
                raise ClientError("client_not_running", "操作前未确认运行中的客户端，请先 open。")
            cancel_name = "cli-" + name + "-cancel-" + uuid.uuid4().hex
            cancel_path = self.root / "runtime/runs" / cast(str, client["run_id"]) / cancel_name
            command += ["--cancel-file", cancel_name]
        try:
            if stream:
                process = subprocess.Popen(command, cwd=self.root, env=environment, text=True,
                                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                lines: list[str] = []
                try:
                    assert process.stdout is not None
                    for line in process.stdout:
                        print(line, end="", file=sys.stdout if stream_stdout else sys.stderr, flush=True)
                        lines.append(line)
                    process.wait()
                except KeyboardInterrupt:
                    if process.poll() is None:
                        process.send_signal(signal.SIGINT)
                        process.wait(timeout=5)
                    raise
                finally:
                    if process.stdout is not None:
                        process.stdout.close()
                output = "".join(lines)
                if process.returncode:
                    raise subprocess.CalledProcessError(process.returncode, command, output=output, stderr="")
                return output
            if cancel_path is not None:
                process = subprocess.Popen(command, cwd=self.root, env=environment, stdin=subprocess.PIPE,
                                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    output, errors = process.communicate(payload)
                except KeyboardInterrupt:
                    # 容器任务看到取消标记后收尾；桌面原语另在finally释放键鼠。
                    cancel_path.write_text("cli_interrupted")
                    process.communicate()
                    raise
                if process.returncode:
                    cancel_path.write_text(name + "_failed")
                    raise subprocess.CalledProcessError(process.returncode, command, output=output, stderr=errors)
                cancel_path.unlink(missing_ok=True)
                return output
            result = subprocess.run(command, cwd=self.root, env=environment, input=payload,
                                    text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
        except OSError as error:
            raise ClientError("backend_unavailable", "客户端引擎无法启动。",
                              {"engine": name, "reason": str(error)}) from error
        except subprocess.CalledProcessError as error:
            raise _backend_failed(name, error.returncode, error.stderr, error.stdout or "") from error
        return result.stdout or ""

    def _json(self, name: str, arguments: list[str], *, payload: str | None = None) -> JsonObject:
        output = self._run(name, arguments, payload=payload)
        try:
            value = json.loads(output)
        except json.JSONDecodeError as error:
            raise ClientError("invalid_backend_output", "客户端引擎未返回单个 JSON 对象。",
                              {"engine": name, "reason": error.msg}) from error
        if not isinstance(value, dict):
            raise ClientError("invalid_backend_output", "客户端引擎未返回 JSON 对象。", {"engine": name})
        return cast(JsonObject, value)

    @contextmanager
    def _observer(self, name: str) -> Iterator[NativeObserver]:
        """每次重新核对容器登记，并保留引擎失败与可重试阶段报告的区别。"""
        try:
            yield NativeObserver(self.root, self.name, self.instance)
        except argparse.ArgumentError as error:
            raise _backend_failed(name, 2, str(error)) from error
        except (ClientError, OSError, LookupError, ValueError, TypeError, AttributeError, OverflowError) as error:
            raise _backend_failed(name, 1, str(error)) from error

    def inventory(self, types: list[int], *, equipped: bool = False) -> JsonObject:
        with self._observer("inventory") as observer:
            return cast(JsonObject, read_inventory(types, equipped, observer=observer))

    def read(self, name: str, *arguments: str) -> JsonObject:
        # 仅直读单次原生观察；流、文本、录制和桌面动作仍由独立进程承接。
        if name not in _NATIVE_READS or (
            arguments and (name not in _READS_WITH_OPTIONS or "--help" in arguments or "-h" in arguments)
        ):
            return self._json(name, list(arguments))
        with self._observer(name) as observer:
            if name == "stage":
                deadline = parse_open_deadline(arguments) if arguments else None
                return read_stage(observer=observer, open_deadline=deadline)
            if name == "observe":
                return read_observation(observer)
            if name == "inventory":
                return query_inventory(arguments, observer=observer)
            if name == "quests":
                ids = parse_quest_ids(arguments) if arguments else None
                return cast(JsonObject, read_quests(ids, observer=observer))
            if name == "ui":
                return cast(JsonObject, read_ui(observer=observer))
            report = observer.observe(name)
            return project_geometry(report) if name in _GEOMETRY_READS else report

    def text(self, name: str, *arguments: str, payload: str | None = None) -> str:
        return self._run(name, list(arguments), payload=payload)

    def desktop(self, actions: DesktopActions) -> JsonObject:
        """GUI的短线性桌面原语，不承接角色控制循环。"""
        return self._json("desktop", ["execute"], payload=json.dumps(actions))

    def stream(self, name: str, args: list[str], *, stdout: bool = False) -> JsonObject:
        output = self._run(name, args, stream=True, stream_stdout=stdout)
        try:
            value = json.loads(output.strip().splitlines()[-1])
        except (json.JSONDecodeError, IndexError) as error:
            raise ClientError("invalid_backend_output", "流式命令没有可用的最终JSON结果。", {"engine": name}) from error
        if not isinstance(value, dict):
            raise ClientError("invalid_backend_output", "流式命令的最终结果不是JSON对象。", {"engine": name})
        return cast(JsonObject, value)
