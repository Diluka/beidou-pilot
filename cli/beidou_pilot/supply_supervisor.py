#!/usr/bin/env python3
"""消费游戏内 ``#补给`` 固定槽请求并交给白名单补货闭环。"""

from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import cast
import uuid

from .bot_package import is_agent_manager
from .bridge import BridgeScript
from .control_lease import CHARACTER_ENV, TOKEN_ENV, atomic_write_text, durable_unlink, hold_workflow_lock
from .errors import ClientError, JsonObject
from .quick_rewards import TIERS
from .workflow_window import WorkflowWindow


SLOTS = range(1, 9)
MAX_REQUEST_BYTES = 16 * 1024
MAX_REQUEST_AGE_MS = 5 * 60 * 1000
CLI = "/usr/local/bin/beidou-pilot"
SUPPLY_TOOL = "/opt/beidou-pilot/tools/bot_supply.py"
_TRANSIENT_BRIDGE = {"stale_bridge_state", "bridge_not_ready", "bridge_unavailable"}


@dataclass(frozen=True)
class SupplyRequest:
    request_id: str
    sender: str
    created_ms: int
    run_id: str
    instance_id: str
    character_id: int | None = None


class SupplySupervisorError(Exception):
    def __init__(self, message: str, *, uncertain: bool = False, retain_lease: bool = False) -> None:
        super().__init__(message)
        self.message = message
        self.uncertain = uncertain
        self.retain_lease = retain_lease


class _QuickFailure(SupplySupervisorError):
    """错误码不能单独证明脚本尚未发布。未知状态不允许重发。"""

    def __init__(self, stage: str, code: str, submitted: bool | None = None) -> None:
        if stage != "reward.start":
            submitted = False
        flag = "unknown" if submitted is None else str(submitted).lower()
        super().__init__(f"stage={stage} code={code} script_submitted={flag}", uncertain=submitted is None)
        self.code = code
        self.submitted = submitted


Runner = Callable[[list[str], float], JsonObject]
CycleRunner = Callable[[str], JsonObject]


def run_cli(arguments: list[str], timeout: float) -> JsonObject:
    try:
        result = subprocess.run(
            [CLI, "--json", *arguments], text=True, capture_output=True, timeout=timeout, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SupplySupervisorError("客户端命令结果未知。", uncertain=True) from error
    try:
        response = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise SupplySupervisorError("客户端命令没有返回可核对结果。", uncertain=True) from error
    if not isinstance(response, dict):
        raise SupplySupervisorError("客户端命令结果格式无效。", uncertain=True)
    return cast(JsonObject, response)


def _run_supply_tool(session_id: str, *, apply: bool) -> JsonObject:
    environment = os.environ.copy()
    environment["BOT_SUPPLY_CLIENT_ROOT"] = environment.get("CLIENT_ROOT", "/work")
    command = [sys.executable, SUPPLY_TOOL, "cycle", "container", "--session", session_id]
    if apply:
        command.extend(("--watch-seconds", "0"))
    else:
        # Preview only: the cycle itself executes by default now.
        command.extend(("--watch-seconds", "0", "--dry-run"))
    try:
        result = subprocess.run(command, text=True, capture_output=True, timeout=20 * 60, check=False, env=environment)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SupplySupervisorError(
            "补货事务结果未知，已停止且不会重放。", uncertain=True, retain_lease=apply
        ) from error
    try:
        report = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        if not apply:
            raise SupplySupervisorError("补货前置检查失败：" + (result.stderr or result.stdout)[-500:]) from error
        raise SupplySupervisorError(
            "补货事务缺少可核对回执，已停止且不会重放。", uncertain=True, retain_lease=True
        ) from error
    if not isinstance(report, dict):
        raise SupplySupervisorError("补货事务回执无效。", uncertain=apply, retain_lease=apply)
    if result.returncode:
        retain = apply and report.get("retain_lease") is not False
        raise SupplySupervisorError(str(report.get("error") or "补货事务失败。"), uncertain=retain, retain_lease=retain)
    return cast(JsonObject, report)


def run_supply_preflight(session_id: str) -> JsonObject:
    return _run_supply_tool(session_id, apply=False)


def run_supply_cycle(session_id: str) -> JsonObject:
    return _run_supply_tool(session_id, apply=True)


def parse_request(path: Path) -> SupplyRequest:
    data = path.read_bytes()
    if len(data) > MAX_REQUEST_BYTES:
        raise SupplySupervisorError("补给请求过大。")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as error:
        raise SupplySupervisorError("补给请求不是有效 UTF-8。") from error
    fields: dict[str, str] = {}
    for line in text.splitlines():
        key, separator, value = line.partition("=")
        if not separator or key in fields:
            raise SupplySupervisorError("补给请求格式无效。")
        fields[key] = value
    if set(fields) != {"id", "sender", "created_ms", "run_id", "instance_id"}:
        raise SupplySupervisorError("补给请求字段无效。")
    request_id = fields["id"]
    if not re.fullmatch(r"[A-Za-z0-9_-]+", request_id) or not fields["sender"]:
        raise SupplySupervisorError("补给请求身份无效。")
    try:
        created_ms = int(fields["created_ms"])
    except ValueError as error:
        raise SupplySupervisorError("补给请求时间无效。") from error
    return SupplyRequest(request_id, fields["sender"], created_ms, fields["run_id"], fields["instance_id"])


class SupplySupervisor:
    def __init__(
        self,
        client_root: Path,
        runner: Runner = run_cli,
        preflight_runner: CycleRunner = run_supply_preflight,
        cycle_runner: CycleRunner = run_supply_cycle,
        supply_root: Path | None = None,
        sleep: Callable[[float], None] = time.sleep,
        now_ms: Callable[[], int] = lambda: int(time.time() * 1000),
        consume_slots: bool = True,
        progress: Callable[[str], None] | None = None,
        character_check: Callable[[], None] | None = None,
    ) -> None:
        self.client_root = client_root
        configured = os.environ.get("BEIDOU_SUPPLY_ROOT")
        self.root = supply_root or (Path(configured) if configured else client_root / "bot/supply")
        self.root.mkdir(parents=True, exist_ok=True)
        self.bot_root = self.root.parent
        self.fences = self.root / "fences"
        self.runner = runner
        self.preflight_runner = preflight_runner
        self.cycle_runner = cycle_runner
        self.sleep = sleep
        self.now_ms = now_ms
        self.progress = progress
        self.character_check = character_check
        self.active: set[Path] = set()
        self.consume_slots = consume_slots
        self._last_auto_handoff: str | None = None
        self.control_lease_path = client_root / "state/maple-input.lease"
        self.workflow_lock_path = client_root / "state/maple-workflow.lock"
        self.input_lock_path = client_root / "state/maple-input.lock"
        self.bridge_lock_path = client_root / "runtime/bridge/control.lock"
        if consume_slots:
            self.lock_file = (self.root / ".supervisor.lock").open("a+", encoding="utf-8")
            try:
                fcntl.flock(self.lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                self.lock_file.close()
                raise SupplySupervisorError("已有补给编排器持有固定槽。", uncertain=True) from error
            self._recover_completed_lease()

    def _identity(self) -> tuple[str, str]:
        run_id = os.environ.get("RUN_ID", "")
        try:
            state = json.loads((self.client_root / "runtime/bridge/state.json").read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise SupplySupervisorError("客户端运行身份无法核验。", uncertain=True) from error
        instance_id = state.get("instance_id") if isinstance(state, dict) else None
        state_run = state.get("run_id") if isinstance(state, dict) else None
        if not run_id or state_run != run_id or not isinstance(instance_id, str) or not instance_id:
            raise SupplySupervisorError("客户端运行身份不一致。", uncertain=True)
        return run_id, instance_id

    def _validate_identity(self, request: SupplyRequest) -> None:
        run_id, instance_id = self._identity()
        if request.run_id != run_id or request.instance_id != instance_id:
            raise SupplySupervisorError("补给请求不属于当前客户端运行。", uncertain=True, retain_lease=True)

    def _validate_request(self, request: SupplyRequest) -> None:
        self._validate_identity(request)
        age = self.now_ms() - request.created_ms
        if age < 0 or age > MAX_REQUEST_AGE_MS:
            raise SupplySupervisorError("补给请求已过期。")

    def _recover_completed_lease(self) -> None:
        if not self.control_lease_path.is_file() or (self.bot_root / "workflow-input.conf").exists():
            return
        try:
            with hold_workflow_lock(self.workflow_lock_path):
                lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
                run_id, instance_id = self._identity()
                valid = (
                    isinstance(lease, dict)
                    and lease.get("owner") == "supply"
                    and isinstance(lease.get("token"), str)
                    and bool(lease["token"])
                    and lease.get("run_id") == run_id
                    and lease.get("instance_id") == instance_id
                    and isinstance(lease.get("request_id"), str)
                    and bool(lease["request_id"])
                    and isinstance(lease.get("sender"), str)
                    and bool(lease["sender"])
                    and type(lease.get("request_created_ms")) is int
                    and isinstance(lease.get("session_id"), str)
                    and bool(lease["session_id"])
                    and type(lease.get("pid")) is int
                    and type(lease.get("created_ms")) is int
                )
                if not valid:
                    return
                request = SupplyRequest(
                    cast(str, lease["request_id"]),
                    cast(str, lease["sender"]),
                    cast(int, lease["request_created_ms"]),
                    run_id,
                    instance_id,
                )
                fence = self._read_fence(request)
                if fence is None or fence.get("status") != "completed":
                    return
                session_id = cast(str, lease["session_id"])
                if not self._released(self._data(["script", "status", "--session", session_id]), session_id):
                    return
                durable_unlink(self.control_lease_path)
        except (ClientError, OSError, ValueError, SupplySupervisorError):
            return

    def _fence_path(self, request: SupplyRequest) -> Path:
        digest = hashlib.sha256((request.sender + "\x00" + request.request_id).encode()).hexdigest()
        return self.fences / (digest + ".json")

    def _read_fence(self, request: SupplyRequest) -> JsonObject | None:
        path = self._fence_path(request)
        if not path.is_file():
            return None
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise SupplySupervisorError("补给防重放记录不可读。", uncertain=True) from error
        if not isinstance(value, dict) or any(
            value.get(key) != expected
            for key, expected in (
                ("id", request.request_id),
                ("sender", request.sender),
                ("created_ms", request.created_ms),
                ("run_id", request.run_id),
                ("instance_id", request.instance_id),
            )
        ):
            raise SupplySupervisorError("补给防重放记录身份不符。", uncertain=True)
        return cast(JsonObject, value)

    def _write_fence(
        self, request: SupplyRequest, status: str, step: str, message: str, session_id: str | None = None
    ) -> None:
        self.fences.mkdir(parents=True, exist_ok=True)
        value: JsonObject = {
            "schema": 1,
            "id": request.request_id,
            "sender": request.sender,
            "created_ms": request.created_ms,
            "run_id": request.run_id,
            "instance_id": request.instance_id,
            "status": status,
            "step": step,
            "message": message,
            "updated_ms": self.now_ms(),
        }
        if session_id is not None:
            value["session_id"] = session_id
        atomic_write_text(
            self._fence_path(request), json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n"
        )

    def _reply(self, slot: int, request: SupplyRequest, message: str) -> None:
        safe_message = message.replace("\r", " ").replace("\n", " ")
        atomic_write_text(
            self.root / f"slot{slot}.reply",
            f"run_id={request.run_id}\ninstance_id={request.instance_id}\n"
            f"request_created_ms={request.created_ms}\nreply_created_ms={self.now_ms()}\n"
            f"sender={request.sender}\nrequest_id={request.request_id}\nmessage={safe_message}\n",
        )

    def _events(self) -> list[JsonObject]:
        events: list[JsonObject] = []
        for path in (self.bot_root / "events.1.jsonl", self.bot_root / "events.jsonl"):
            try:
                text = path.read_text(encoding="utf-8")
            except FileNotFoundError:
                continue
            for line in text.splitlines():
                try:
                    value = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(value, dict):
                    events.append(cast(JsonObject, value))
        return events

    def _data(self, arguments: list[str], timeout: float = 10, *, stage: str = "") -> JsonObject:
        try:
            response = self.runner(arguments, timeout)
        except SupplySupervisorError as error:
            if not stage:
                raise
            raise _QuickFailure(stage, "command_unconfirmed") from error
        if response.get("ok") is not True or not isinstance(response.get("data"), dict):
            if stage:
                error = response.get("error") if response.get("ok") is False else None
                code = error.get("code") if isinstance(error, dict) else None
                details = error.get("details") if isinstance(error, dict) else None
                submitted = details.get("script_submitted") if isinstance(details, dict) else None
                raise _QuickFailure(
                    stage,
                    code if isinstance(code, str) and re.fullmatch(r"[a-z0-9_]+", code) else "invalid_response",
                    submitted if isinstance(submitted, bool) else None,
                )
            raise SupplySupervisorError("客户端状态检查失败。")
        return cast(JsonObject, response["data"])

    @staticmethod
    def _released(report: JsonObject, session_id: str | None = None) -> bool:
        scripts = report.get("scripts")
        terminal = {"completed", "cancelled", "failed", "rejected"}
        if (
            not isinstance(scripts, list)
            or any(not isinstance(script, dict) for script in scripts)
            or any(
                script.get("status") not in terminal or script.get("control_released") is not True for script in scripts
            )
        ):
            return False
        if session_id is not None:
            script = report.get("script")
            if (
                not isinstance(script, dict)
                or script.get("id") != session_id
                or script.get("status") != "completed"
                or script.get("control_released") is not True
            ):
                return False
        return report.get("held_keys") == []

    def _arrival_ready(self, report: JsonObject, arrival: JsonObject, request: SupplyRequest, session_id: str) -> bool:
        if arrival.get("handoff_mode") != "scoped":
            return self._released(report, session_id)
        handoff, character = arrival.get("handoff_id"), arrival.get("character_id")
        if (
            not isinstance(handoff, str)
            or not re.fullmatch(re.escape(session_id) + r"-[0-9]+", handoff)
            or type(character) is not int
            or character <= 0
            or type(arrival.get("scene_generation")) is not int
            or type(arrival.get("goal")) is not int
            or (request.character_id is not None and request.character_id != character)
            or report.get("instance_id") != request.instance_id
            or report.get("run_id") != request.run_id
            or report.get("held_keys") != []
        ):
            return False
        script = report.get("script")
        if (
            not isinstance(script, dict)
            or script.get("id") != session_id
            or script.get("status") != "running"
            or (script.get("control_released") is not True)
        ):
            return False
        try:
            state = json.loads((self.bot_root / "state.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return False
        retreat = state.get("supply_retreat") if isinstance(state, dict) else None
        return (
            isinstance(retreat, dict)
            and retreat.get("status") == "arrived"
            and retreat.get("handoff_id") == handoff
            and state.get("session_id") == session_id
            and state.get("mode") == "supply_hold"
            and state.get("scene_generation") == arrival.get("scene_generation")
            and state.get("map_id") == arrival.get("goal")
        )

    def _await_handoff(
        self, request: SupplyRequest, timeout: float = 3600
    ) -> tuple[str | None, str, JsonObject | None]:
        deadline = time.monotonic() + timeout
        reported_recovery: set[str] = set()
        while True:
            self._validate_identity(request)
            # 聊天请求由固定槽监听器等待，不能在等待期间堵住同一个监听器的单次操作入口。
            if self.consume_slots:
                from . import agent_operation

                agent_operation.poll(self)
            rejected = self.bot_root / "queue/rejected" / request.request_id
            if rejected.is_file():
                raise SupplySupervisorError("机器人拒绝了补给撤退指令：" + rejected.read_text(encoding="utf-8").strip())
            result_path = self.bot_root / "queue/move-results" / request.request_id
            if (
                result_path.is_file()
                and result_path.read_text(encoding="utf-8").strip() == "rejected=agent_handoff_failed"
            ):
                raise SupplySupervisorError("主控交接未完成，未继续操作。", uncertain=True)
            command = None
            retreat = None
            for event in self._events():
                data = event.get("data")
                if not isinstance(data, dict):
                    continue
                if self.progress is not None and event.get("type") == "revive" and data.get("id") == request.request_id:
                    reason = data.get("reason")
                    if isinstance(reason, str) and reason not in reported_recovery:
                        if reason == "revive_requested_by_command":
                            self.progress("角色已死亡，等待按需复活确认后再补给。")
                        elif reason == "revived":
                            self.progress("已确认角色复活，继续补给编排。")
                        reported_recovery.add(reason)
                if data.get("request_id") != request.request_id:
                    continue
                if event.get("type") == "agent/supply":
                    outcome = data.get("status")
                    messages = {
                        "complete": "已核对全部适用物资，补给完成。",
                        "partial_safe": "补给部分完成，仍有未补齐项目。",
                        "partial_unsafe": "补给部分完成，尚未达到安全库存。",
                    }
                    if not isinstance(outcome, str) or outcome not in messages:
                        raise SupplySupervisorError(f"新版补给停止：{outcome}")
                    return None, messages[outcome], {"agent_result": outcome}
                if event.get("type") == "supply/command":
                    command = data
                elif event.get("type") == "supply/retreat":
                    retreat = data
            if isinstance(command, dict):
                result = command.get("result")
                if result == "already_full":
                    return None, "补给已达到安全水位，无需购买。", None
                if result == "error":
                    raise SupplySupervisorError("补给检查失败：" + str(command.get("reason") or "unknown"))
                session_id = command.get("session_id")
                if result == "retreat" and isinstance(session_id, str) and session_id:
                    if isinstance(retreat, dict) and retreat.get("session_id") == session_id:
                        if retreat.get("result") == "failed":
                            raise SupplySupervisorError("安全撤退失败：" + str(retreat.get("reason") or "unknown"))
                        if retreat.get("result") == "arrived":
                            report = self._data(["script", "status", "--session", session_id])
                            if self._arrival_ready(report, retreat, request, session_id):
                                return session_id, "安全撤退完成。", retreat
            if time.monotonic() >= deadline:
                raise SupplySupervisorError("未在期限内确认安全撤退和放键，未购买。")
            self.sleep(min(0.2, max(0, deadline - time.monotonic())))

    @contextmanager
    def _workflow_control(self, request: SupplyRequest, session_id: str, arrival: JsonObject | None) -> Iterator[None]:
        self.bridge_lock_path.parent.mkdir(parents=True, exist_ok=True)
        self.input_lock_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            workflow = hold_workflow_lock(self.workflow_lock_path)
            workflow.__enter__()
        except ClientError as error:
            raise SupplySupervisorError(error.message) from error
        release_lease = False
        token = uuid.uuid4().hex
        window: WorkflowWindow | None = None
        handoff: str | None = None
        try:
            with (
                self.input_lock_path.open("a+", encoding="utf-8") as input_lock,
                self.bridge_lock_path.open("a+", encoding="utf-8") as bridge_lock,
            ):
                try:
                    fcntl.flock(input_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    fcntl.flock(bridge_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError as error:
                    raise SupplySupervisorError("另一个命令正在控制客户端。") from error
                self._validate_identity(request)
                if self.control_lease_path.exists() or (self.bot_root / "workflow-input.conf").exists():
                    raise SupplySupervisorError("客户端已有控制租约，未执行购买。", uncertain=True)
                if arrival is not None and arrival.get("handoff_mode") == "scoped":
                    report = self._data(["script", "status", "--session", session_id])
                    if not self._arrival_ready(report, arrival, request, session_id):
                        raise SupplySupervisorError("补给到达交接发生变化，未执行购买。")
                    window = WorkflowWindow.from_status(self.bot_root, "supply", token, report)
                    if (
                        window is None
                        or window.controller != session_id
                        or window.character != arrival.get("character_id")
                    ):
                        raise SupplySupervisorError("补给控制器身份未确认，未执行购买。")
                    handoff = cast(str, arrival["handoff_id"])
                else:
                    report = self._data(
                        ["script", "status"], stage="reward.release" if request.sender == "reward" else ""
                    )
                    if not self._released(report):
                        raise SupplySupervisorError("Lua 输入尚未全部释放，未执行购买。")
                atomic_write_text(
                    self.control_lease_path,
                    json.dumps(
                        {
                            "token": token,
                            "owner": "supply",
                            "run_id": request.run_id,
                            "instance_id": request.instance_id,
                            "request_id": request.request_id,
                            "sender": request.sender,
                            "request_created_ms": request.created_ms,
                            "session_id": session_id,
                            **({"handoff_id": handoff, "character_id": window.character} if window else {}),
                            "pid": os.getpid(),
                            "created_ms": self.now_ms(),
                        },
                        ensure_ascii=False,
                        separators=(",", ":"),
                    )
                    + "\n",
                )
            environment = {TOKEN_ENV: token}
            if request.character_id is not None:
                environment[CHARACTER_ENV] = str(request.character_id)
            if window is not None and handoff is not None:
                environment.update(
                    {
                        CHARACTER_ENV: str(window.character),
                        "BEIDOU_SCOPED_SUPPLY": "1",
                        "BEIDOU_SCOPED_SUPPLY_HANDOFF_ID": handoff,
                    }
                )
            previous = {key: os.environ.get(key) for key in environment}
            os.environ.update(environment)
            try:
                if window is not None and arrival is not None:
                    try:
                        window.project(report, expected_scene=arrival.get("scene_generation"))
                        for _ in range(25):
                            if window.ready(self._data(["script", "status"])):
                                break
                            self.sleep(0.2)
                        else:
                            raise SupplySupervisorError("协调器未确认局部放键，未购买。")
                    except (ClientError, OSError) as error:
                        raise SupplySupervisorError(str(error), uncertain=True, retain_lease=True) from error
                yield
                release_lease = True
            except SupplySupervisorError as error:
                release_lease = not error.retain_lease and not (window is not None and error.uncertain)
                raise
            finally:
                for key, value in previous.items():
                    if value is None:
                        os.environ.pop(key, None)
                    else:
                        os.environ[key] = value
        finally:
            if release_lease:
                try:
                    lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    lease = None
                if isinstance(lease, dict) and lease.get("token") == token:
                    if window is not None:
                        window.release()
                    durable_unlink(self.control_lease_path)
            workflow.__exit__(None, None, None)

    def _process(
        self,
        slot: int | None,
        processing: Path | None,
        request: SupplyRequest,
        *,
        arrived_session: str | None = None,
        expected_handoff: str | None = None,
    ) -> None:
        self._validate_request(request)
        fence = self._read_fence(request)
        if fence is not None:
            message = fence.get("message")
            if not isinstance(message, str) or not message:
                message = "已有补给事务记录，未重放。"
            if slot is not None:
                self._reply(slot, request, message)
            return
        self._write_fence(request, "processing", "retreat:wait", "补给请求已受理，核对安全撤退。")
        try:
            if arrived_session is None:
                session_id, message, arrival = self._await_handoff(request)
            else:
                latest_retreat = next(
                    (
                        data
                        for event in reversed(self._events())
                        if event.get("type") == "supply/retreat"
                        and isinstance(data := event.get("data"), dict)
                        and data.get("session_id") == arrived_session
                    ),
                    None,
                )
                if (
                    latest_retreat is None
                    or latest_retreat.get("reason") != "low"
                    or latest_retreat.get("result") != "arrived"
                    or latest_retreat.get("request_id") is not None
                    or type(latest_retreat.get("character_id")) is not int
                    or latest_retreat["character_id"] != request.character_id
                    or expected_handoff is not None
                    and latest_retreat.get("handoff_id") != expected_handoff
                ):
                    raise SupplySupervisorError("没有当前角色可接续的自动低补给撤退；未执行补给。")
                if not self._arrival_ready(
                    self._data(["script", "status", "--session", arrived_session]),
                    latest_retreat,
                    request,
                    arrived_session,
                ):
                    raise SupplySupervisorError("撤退脚本尚未确认到达和放键，未执行补给。")
                # The cycle still independently verifies the low event, safe map,
                # supplies, routes and the per-handoff purchase fence.
                session_id, message, arrival = arrived_session, "已确认自动撤退。", latest_retreat
            if self.character_check is not None:
                self.character_check()
            if session_id is None:
                outcome = arrival.get("agent_result") if arrival else None
                self._write_fence(request, "completed", f"agent:{outcome}" if outcome else "already-full", message)
            else:
                scoped = arrival is not None and arrival.get("handoff_mode") == "scoped"
                if not scoped:
                    self.preflight_runner(session_id)
                with self._workflow_control(request, session_id, arrival):
                    if scoped:
                        self.preflight_runner(session_id)
                    self._validate_identity(request)
                    if self.character_check is not None:
                        self.character_check()
                    if self.progress is not None:
                        self.progress("已确认撤退和放键，正在执行补货。")
                    self._write_fence(
                        request,
                        "processing",
                        "cycle:dispatch",
                        "已取得局部交接，正在执行白名单补货。" if scoped else "已取得独占控制，正在执行白名单补货。",
                        session_id,
                    )
                    report = self.cycle_runner(session_id)
                    self._validate_identity(request)
                    if self.character_check is not None:
                        self.character_check()
                status = str(report.get("status") or "unknown")
                restock = report.get("restock")
                after = restock.get("after") if isinstance(restock, dict) else None
                if status == "resume_requested":
                    if isinstance(after, dict) and after.get("complete") is False:
                        status = "partial_resumed"
                        message = "补给部分完成，已达到安全水位并请求恢复打猎。"
                    else:
                        message = "补给完成，已请求恢复打猎。"
                elif status == "partial_stopped":
                    unfulfilled_ammo = after.get("unfulfilled_ammo") if isinstance(after, dict) else None
                    if isinstance(unfulfilled_ammo, str):
                        message = f"药水库存已核对；当前不支持自动补充{unfulfilled_ammo}，角色未恢复打猎。"
                    else:
                        message = "补给未达到安全水位，已停止，未恢复打猎。请查看库存和现场。"
                else:
                    message = "补给事务已停止：" + status
                self._write_fence(request, "completed", "cycle:" + status, message, session_id)
        except SupplySupervisorError as error:
            status = "unknown" if error.uncertain else "completed"
            message = error.message + (" 请先核对现场；旧请求不会重放。" if error.uncertain else "")
            self._write_fence(request, status, "stopped", message)
        fence = self._read_fence(request)
        message = fence.get("message") if fence else None
        if slot is not None:
            self._reply(slot, request, message if isinstance(message, str) else "补给请求已停止。")

    def _poll_arrived(self) -> bool:
        if self.control_lease_path.exists() or (self.bot_root / "workflow-input.conf").exists():
            return False
        try:
            state = json.loads((self.bot_root / "state.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return False
        if not isinstance(state, dict) or state.get("mode") != "supply_hold":
            return False
        retreat, controller = state.get("supply_retreat"), state.get("session_id")
        if (
            not isinstance(retreat, dict)
            or retreat.get("status") != "arrived"
            or retreat.get("trigger") != "low"
            or retreat.get("request_id") is not None
            or retreat.get("resume_kind") not in ("idle", "hunt", "follow")
            or not isinstance(controller, str)
            or not re.fullmatch(r"[0-9a-f]{32}", controller)
            or not isinstance(handoff := retreat.get("handoff_id"), str)
            or not re.fullmatch(re.escape(controller) + r"-[0-9]+", handoff)
            or handoff == self._last_auto_handoff
        ):
            return False
        for event in reversed(self._events()):
            if event.get("type") != "supply/retreat" or not isinstance(arrival := event.get("data"), dict):
                continue
            if arrival.get("session_id") != controller or arrival.get("handoff_id") != handoff:
                continue
            character, created = arrival.get("character_id"), event.get("ts_ms")
            if (
                arrival.get("version") != 2
                or arrival.get("automatic") is not True
                or arrival.get("handoff_mode") != "scoped"
                or arrival.get("reason") != "low"
                or arrival.get("result") != "arrived"
                or arrival.get("request_id") is not None
                or arrival.get("resume_kind") != retreat["resume_kind"]
                or type(character) is not int
                or character <= 0
                or type(created) is not int
                or not 0 <= self.now_ms() - created <= MAX_REQUEST_AGE_MS
            ):
                return False
            try:
                run, instance = self._identity()
                request = SupplyRequest("auto-" + handoff, "resident-supply", created, run, instance, character)
                if not self._arrival_ready(
                    self._data(["script", "status", "--session", controller]), arrival, request, controller
                ):
                    return False
                if self._read_fence(request) is not None:
                    self._last_auto_handoff = handoff
                    return False
                self._process(None, None, request, arrived_session=controller, expected_handoff=handoff)
            except SupplySupervisorError:
                return False
            self._last_auto_handoff = handoff
            return True
        return False

    def _claim_reward(self, request: SupplyRequest, action: JsonObject) -> JsonObject:
        session = request.request_id
        reward, tier = action["reward"], action.get("tier")
        args = ["quick", "claim", str(reward), "--request-id", session]
        if tier is not None:
            args.extend(["--tier", str(tier)])
        # 请求号已消耗。子命令退出或回执丢失时仍可续启主控，但不得再领本项。
        unknown: JsonObject = {"session": session, "status": "unknown", "reason": "reward_unconfirmed"}
        try:
            result = self._data(args, timeout=150, stage="reward.claim")
        except SupplySupervisorError as error:
            print(f"领奖未确认：{error} reward_submitted=unknown", file=sys.stderr, flush=True)
            return unknown
        minutes, claimed = result.get("online_minutes"), result.get("claimed_tiers", [])
        if (
            result.get("request_id") != session
            or result.get("character_id") != request.character_id
            or result.get("reward") != reward
            or result.get("tier") != tier
            or result.get("status") not in ("claimed", "already_claimed", "rejected", "unknown")
            or (minutes is not None and (type(minutes) is not int or minutes < 0))
            or not isinstance(claimed, list)
            or any(type(value) is not int or value not in TIERS for value in claimed)
        ):
            print("stage=reward.claim code=receipt_mismatch reward_submitted=unknown", file=sys.stderr, flush=True)
            return unknown
        return {
            "session": session,
            "status": result["status"],
            "reason": result.get("reason"),
            "reward_submitted": result.get("reward_submitted"),
            "close_attempts": result.get("close_attempts"),
            "close_error": result.get("close_error"),
            "online_minutes": minutes,
            "claimed_tiers": claimed,
        }

    @staticmethod
    def _quick_manager(report: JsonObject, session: str) -> BridgeScript | None:
        # 顶层 script 是最后接纳的外部脚本，可能是更晚执行且已经结束的短探针。
        # 按原生接纳顺序只认最后一个镜像主控，不能从历史记录复活被接管的主控。
        scripts = report.get("scripts")
        if isinstance(scripts, list):
            for script in reversed(scripts):
                if isinstance(script, dict) and is_agent_manager(cast(BridgeScript, script)):
                    return cast(BridgeScript, script) if script.get("id") == session else None
        return None

    def _check_quick(
        self, request: SupplyRequest, action: JsonObject, command: JsonObject, current: JsonObject, stage: str
    ) -> None:
        manager = self._quick_manager(current, request.request_id)
        actor = current.get("character")
        if (
            not manager
            or manager.get("status") != "completed"
            or manager.get("reason") != "script_returned"
            or manager.get("return_reason") != f"{request.sender}_handoff"
            or manager.get("return_value") != action
            or not self._released(current)
            or current.get("command") != command
            or current.get("run_id") != request.run_id
            or current.get("instance_id") != request.instance_id
            or current.get("scene_generation") != action.get("scene_generation")
            or current.get("map_id") not in (None, action["map_id"])
            or actor is not None
            and (
                not isinstance(actor, dict)
                or actor.get("id") != request.character_id
                or actor.get("job") != action["before"]
            )
        ):
            raise _QuickFailure(stage, "handoff_changed")
        if current.get("ready") is not True or current.get("map_id") is None or actor is None:
            raise _QuickFailure(stage, "bridge_not_ready")

    def _resume_reward(
        self, request: SupplyRequest, action: JsonObject, command: JsonObject, resume: JsonObject
    ) -> None:
        # 与传送落地复核一样，只短时重采。每次启动前都重验原主控、场景及租约；绝不重进领取。
        deadline = action.get("deadline_ms")
        starts = 0
        for attempt in range(5):
            if attempt:
                self.sleep(0.15)
            try:
                current = self._data(["bridge", "status"], 3, stage="reward.recheck")
                self._check_quick(request, action, command, current, "reward.recheck")
            except _QuickFailure as error:
                if error.code not in _TRANSIENT_BRIDGE or attempt == 4:
                    raise
                continue
            try:
                lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
            except (OSError, ValueError) as error:
                raise _QuickFailure("reward.recheck", "lease_unavailable") from error
            if (
                not isinstance(lease, dict)
                or lease.get("run_id") != request.run_id
                or lease.get("instance_id") != request.instance_id
                or lease.get("session_id") != request.request_id
                or lease.get("token") != os.environ[TOKEN_ENV]
            ):
                raise _QuickFailure("reward.recheck", "lease_changed")
            args = ["script", "start"]
            if isinstance(deadline, int):
                remaining = deadline - self.now_ms()
                if remaining <= 0:
                    return
                args.extend(["--seconds", str(remaining / 1000)])
            starts += 1
            os.environ["BEIDOU_REWARD_RESUME"] = json.dumps(resume)
            try:
                started = self._data(args, 20, stage="reward.start")
            except _QuickFailure as error:
                if (
                    error.submitted is not False
                    or error.code not in _TRANSIENT_BRIDGE | {"strategy_scene_unavailable"}
                    or starts == 3
                    or attempt == 4
                ):
                    raise
                print(f"主控续启将复核：{error} attempt={starts}", file=sys.stderr, flush=True)
                continue
            finally:
                del os.environ["BEIDOU_REWARD_RESUME"]
            if started.get("reused") or not (started.get("status") == "running" or started.get("handoff")):
                raise _QuickFailure("reward.start", "unexpected_controller")
            return

    def _poll_quick(self, kind: str) -> bool:
        """复用现有 GUI 编排进程和工作流锁。文件只唤醒，操作参数取自原生主控终态。"""
        path = self.bot_root / f"{kind}.request"
        try:
            with path.open("rb") as wake:
                signal = wake.read(34)
        except FileNotFoundError:
            return False
        if not re.fullmatch(rb"[0-9a-f]{32}\n", signal):
            path.unlink()
            raise SupplySupervisorError("快捷服务交接会话号无效。")
        session = signal[:32].decode("ascii")
        state = self._data(["bridge", "status"], stage=f"{kind}.initial")
        controller = self._quick_manager(state, session)
        if controller and controller.get("status") == "running":
            return False  # 本次 tick 尚未返回。
        if not controller or controller.get("status") != "completed" or not self._released(state):
            path.unlink()
            raise SupplySupervisorError("快捷服务主控未正常结束或输入未释放。")
        action = controller.get("return_value")
        command = state.get("command")
        if (
            controller.get("reason") != "script_returned"
            or controller.get("return_reason") != f"{kind}_handoff"
            or not isinstance(command, dict)
            or command.get("status") != "completed"
            or command.get("reason") != "script_returned"
            or not isinstance(action, dict)
            or action.get("session") != session
            or action.get("done") is not True
            or type(action.get("map_id")) is not int
            or type(action.get("scene_generation")) is not int
            or type(action.get("before")) is not int
        ):
            path.unlink()
            raise SupplySupervisorError("无法核对新版主控的快捷服务交接。")
        action, command = action.copy(), command.copy()
        run, instance = self._identity()
        cid, job, created, deadline = (action.get(k) for k in ("character_id", "job", "created_ms", "deadline_ms"))
        reward, tier = action.get("reward"), action.get("tier")
        if kind == "advance":
            valid_target = type(job) is int and job > 0
        else:
            valid_target = (reward == "daily" and tier is None) or (
                reward == "online" and type(tier) is int and tier in TIERS
            )
        if (
            not valid_target
            or type(cid) is not int
            or cid <= 0
            or type(created) is not int
            or not 0 <= self.now_ms() - created <= 30_000
            or (deadline is not None and (type(deadline) is not int or deadline <= self.now_ms()))
            or state.get("run_id") != run
            or state.get("instance_id") != instance
        ):
            path.unlink()
            raise SupplySupervisorError("快捷服务交接已过期、目标或身份无效。")
        request = SupplyRequest(session, kind, created, run, instance, cid)
        # script start 可能尚在持有短锁等本次交接。取得工作流控制权之前保留唤醒，
        # 由下一轮重新核验；一旦可能发布 quick，就绝不再消费这次唤醒。
        with self._workflow_control(request, session, None):
            current = self._data(["bridge", "status"], stage=f"{kind}.handoff")
            try:
                self._check_quick(request, action, command, current, f"{kind}.handoff")
            except _QuickFailure as error:
                # 暂时没有就绪帧时请求尚未发出，下轮仍受原 30 秒期限限制。
                if kind == "reward" and error.code == "bridge_not_ready":
                    return False
                durable_unlink(path)
                raise
            durable_unlink(path)
            if kind == "reward":
                stop = self.bot_root / "reward.stop"
                try:
                    cancelled = stop.read_bytes() == signal
                    if cancelled:
                        durable_unlink(stop)
                except FileNotFoundError:
                    cancelled = False
                except OSError as error:
                    raise _QuickFailure("reward.handoff", "stop_unreadable") from error
                if cancelled:
                    resume = {
                        "session": session,
                        "status": "rejected",
                        "reason": "cancelled",
                        "reward_submitted": False,
                    }
                else:
                    resume = self._claim_reward(request, action)
                try:
                    self._resume_reward(request, action, command, resume)
                except _QuickFailure as error:
                    submitted = resume.get("reward_submitted")
                    if resume["status"] == "claimed":
                        submitted = True
                    flag = str(submitted).lower() if isinstance(submitted, bool) else "unknown"
                    raise SupplySupervisorError(
                        f"{error} reward_status={resume['status']} reward_submitted={flag}", uncertain=error.uncertain
                    ) from error
                return True
            else:
                result = self._data(["quick", "advance", "--job", str(job), "--request-id", session], timeout=100)
                status = result.get("status")
                if (
                    result.get("request_id") != session
                    or result.get("character_id") != cid
                    or result.get("before") != action["before"]
                    or result.get("target") != job
                    or status not in ("changed", "rejected", "unknown")
                    or (status == "changed" and result.get("after") != job)
                ):
                    raise SupplySupervisorError("转职回执不匹配，不重放。")
                if status == "rejected":
                    atomic_write_text(self.bot_root / "advance.rejected", f"session={session}\n")
                resume = {"session": session, "status": status, "reason": result.get("reason")}
            args = ["script", "start"]
            if deadline is not None:
                remaining = deadline - self.now_ms()
                if remaining <= 0:
                    return True
                args.extend(["--seconds", str(remaining / 1000)])
            variable = f"BEIDOU_{kind.upper()}_RESUME"
            os.environ[variable] = json.dumps(resume)
            try:
                self._data(args, timeout=20)
            finally:
                del os.environ[variable]
        return True

    def poll_once(self) -> bool:
        from . import agent_operation

        if agent_operation.poll(self):
            return True
        try:
            if self._poll_quick("advance") or self._poll_quick("reward"):
                return True
        except (OSError, SupplySupervisorError) as error:
            print(f"快捷服务交接停止：{error}", file=sys.stderr, flush=True)
            return False
        for slot in SLOTS:
            processing = self.root / f"slot{slot}.processing"
            reply = self.root / f"slot{slot}.reply"
            request_path = self.root / f"slot{slot}.request"
            if reply.exists():
                continue
            if processing.exists() and processing not in self.active:
                try:
                    request = parse_request(processing)
                    self._validate_identity(request)
                except (OSError, SupplySupervisorError):
                    processing.unlink(missing_ok=True)
                    continue
                fence = self._read_fence(request)
                if fence is None or fence.get("status") == "processing":
                    message = "上次补给编排中断，结果未知；旧请求不会重放。"
                    self._write_fence(request, "unknown", "interrupted", message)
                    self._reply(slot, request, message)
                    return True
                self._reply(slot, request, str(fence.get("message") or "已有补给事务记录，未重放。"))
                return True
            if processing.exists() or not request_path.exists():
                continue
            try:
                request_path.rename(processing)
            except FileNotFoundError:
                continue
            self.active.add(processing)
            try:
                request = parse_request(processing)
                self._process(slot, processing, request)
            except (OSError, SupplySupervisorError):
                processing.unlink(missing_ok=True)
            finally:
                self.active.discard(processing)
            return True
        return self._poll_arrived()

    def run(self) -> None:
        while True:
            if not self.poll_once():
                self.sleep(0.2)


def main() -> int:
    root = Path(os.environ.get("CLIENT_ROOT", "/work"))
    try:
        SupplySupervisor(root).run()
    except SupplySupervisorError as error:
        print(error.message, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    # 与 agent_operation 共用包内的 SupplySupervisorError 类型。
    from .supply_supervisor import main as run_supervisor

    raise SystemExit(run_supervisor())
