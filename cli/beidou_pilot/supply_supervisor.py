#!/usr/bin/env python3
"""消费游戏内 ``#补给`` 请求或低水位事件，先预检再批准撤退，并在补货后恢复狩猎。"""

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

from .control_lease import CHARACTER_ENV, TOKEN_ENV, atomic_write_text, durable_unlink, hold_workflow_lock
from .errors import ClientError, JsonObject


SLOTS = range(1, 9)
MAX_REQUEST_BYTES = 16 * 1024
MAX_REQUEST_AGE_MS = 5 * 60 * 1000
CLI = "/usr/local/bin/beidou-pilot"
SUPPLY_TOOL = "/opt/beidou-pilot/tools/bot_supply.py"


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


Runner = Callable[[list[str], float], JsonObject]
PreflightRunner = Callable[..., JsonObject]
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


def _run_supply_tool(arguments: list[str], *, apply: bool) -> JsonObject:
    environment = os.environ.copy()
    environment["BOT_SUPPLY_CLIENT_ROOT"] = environment.get("CLIENT_ROOT", "/work")
    command = [sys.executable, SUPPLY_TOOL, *arguments]
    try:
        result = subprocess.run(
            command, text=True, capture_output=True, timeout=20 * 60, check=False, env=environment
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SupplySupervisorError(
            "补货事务结果未知，已停止且不会重放。", uncertain=True, retain_lease=apply
        ) from error
    try:
        report = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        if not apply:
            raise SupplySupervisorError("补给预检没有返回可核对结果：" + (result.stderr or result.stdout)[-500:]) from error
        raise SupplySupervisorError(
            "补货事务缺少可核对回执，已停止且不会重放。", uncertain=True, retain_lease=True
        ) from error
    if not isinstance(report, dict):
        raise SupplySupervisorError("补货事务回执无效。", uncertain=apply, retain_lease=apply)
    if result.returncode:
        retain = apply and report.get("retain_lease") is not False
        raise SupplySupervisorError(str(report.get("error") or "补货事务失败。"), uncertain=retain, retain_lease=retain)
    return cast(JsonObject, report)


def run_supply_preflight(request_id: str, *, decision: bool) -> JsonObject:
    arguments = ["preflight", "container", "--request-id", request_id]
    if decision:
        arguments.append("--decision")
    return _run_supply_tool(arguments, apply=False)


def run_supply_cycle(session_id: str) -> JsonObject:
    return _run_supply_tool(["cycle", "container", "--session", session_id, "--apply"], apply=True)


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
        preflight_runner: PreflightRunner = run_supply_preflight,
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
        if not self.control_lease_path.is_file():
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
            if not path.is_file():
                continue
            for line in path.read_text(encoding="utf-8").splitlines():
                try:
                    value = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(value, dict):
                    events.append(cast(JsonObject, value))
        return events

    def _data(self, arguments: list[str], timeout: float = 10) -> JsonObject:
        response = self.runner(arguments, timeout)
        if response.get("ok") is not True or not isinstance(response.get("data"), dict):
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

    def _await_handoff(
        self, request: SupplyRequest, *, auto: bool = False, timeout: float = 3600
    ) -> tuple[str | None, str]:
        deadline = time.monotonic() + timeout
        start_deadline = time.monotonic() + min(120, timeout)
        started = False
        reported_recovery: set[str] = set()
        while True:
            self._validate_identity(request)
            rejected = self.bot_root / "queue/rejected" / request.request_id
            if not auto and rejected.is_file():
                raise SupplySupervisorError("机器人拒绝了补给撤退指令：" + rejected.read_text(encoding="utf-8").strip())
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
                if event.get("type") == "supply/command":
                    command = data
                elif event.get("type") == "supply/retreat":
                    retreat = data
            session_id: str | None = None
            if isinstance(command, dict):
                result = command.get("result")
                if result == "already_full":
                    return None, "补给已达到安全水位，无需购买。"
                if result == "error":
                    raise SupplySupervisorError("补给检查失败：" + str(command.get("reason") or "unknown"))
                candidate = command.get("session_id")
                if result == "retreat" and isinstance(candidate, str) and candidate:
                    session_id = candidate
            if auto and isinstance(retreat, dict):
                candidate = retreat.get("session_id")
                if isinstance(candidate, str) and candidate:
                    session_id = candidate
            if isinstance(retreat, dict) and retreat.get("result") == "failed" and retreat.get(
                "session_id"
            ) == session_id:
                raise SupplySupervisorError("安全撤退失败：" + str(retreat.get("reason") or "unknown"))
            if session_id is not None:
                started = True
            if session_id is not None and isinstance(retreat, dict) and retreat.get("session_id") == session_id:
                if retreat.get("result") == "arrived":
                    report = self._data(["script", "status", "--session", session_id])
                    if self._released(report, session_id):
                        return session_id, "安全撤退完成。"
            if not started and time.monotonic() >= start_deadline:
                raise SupplySupervisorError("机器人未在期限内开始安全撤退；未购买。")
            if time.monotonic() >= deadline:
                raise SupplySupervisorError("未在期限内确认安全撤退和放键，未购买。")
            self.sleep(min(0.2, max(0, deadline - time.monotonic())))

    def _decision_path(self, request: SupplyRequest) -> Path:
        return self.root / ("decision." + request.request_id)

    def _write_decision(self, request: SupplyRequest, *, ok: bool, reason: str | None = None) -> None:
        atomic_write_text(self._decision_path(request), "ok\n" if ok else "reject=" + str(reason or "unknown") + "\n")

    def _reject_bot_command(self, request: SupplyRequest, reason: str) -> None:
        """Poison a queued Bot command so a later Bot session cannot execute it out of context."""
        path = self.bot_root / "queue/rejected" / request.request_id
        path.parent.mkdir(parents=True, exist_ok=True)
        atomic_write_text(path, "rejected=" + reason + "\n")

    def _released_session(self, session_id: str) -> bool:
        try:
            return self._released(self._data(["script", "status", "--session", session_id]), session_id)
        except SupplySupervisorError:
            return False

    def _current_character_id(self) -> int | None:
        try:
            data = self._data(["inspect", "character"])
        except SupplySupervisorError:
            return None
        character = data.get("character")
        character_id = character.get("id") if isinstance(character, dict) else None
        return character_id if type(character_id) is int else None

    def _retreat_character_matches(self, request: SupplyRequest, retreat: JsonObject) -> bool:
        """A continued retreat must belong to the same character as the current request."""
        session_character = retreat.get("character_id")
        if type(session_character) is not int:
            return False
        expected = request.character_id if request.character_id is not None else self._current_character_id()
        return expected is not None and session_character == expected

    def _arrived_retreat_session(self, request: SupplyRequest) -> str | None:
        """Return the session of a confirmed low-water retreat this request may continue."""
        latest: dict[str, object] | None = None
        for event in self._events():
            data = event.get("data")
            if event.get("type") != "supply/retreat" or not isinstance(data, dict):
                continue
            if data.get("result") != "arrived" or data.get("reason") != "low":
                continue
            if not isinstance(data.get("session_id"), str) or not data["session_id"]:
                continue
            latest = data
        if latest is None:
            return None
        if not self._retreat_character_matches(request, cast(JsonObject, latest)):
            return None
        session_id = cast(str, latest["session_id"])
        if self._released_session(session_id):
            return session_id
        return None

    def _clear_stale_decisions(self) -> None:
        now = time.time()
        for path in self.root.glob("decision.*"):
            try:
                if now - path.stat().st_mtime > 600:
                    path.unlink()
            except OSError:
                continue

    @contextmanager
    def _workflow_control(self, request: SupplyRequest, session_id: str) -> Iterator[None]:
        self.bridge_lock_path.parent.mkdir(parents=True, exist_ok=True)
        self.input_lock_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            workflow = hold_workflow_lock(self.workflow_lock_path)
            workflow.__enter__()
        except ClientError as error:
            raise SupplySupervisorError(error.message) from error
        release_lease = True
        token = uuid.uuid4().hex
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
                if self.control_lease_path.exists():
                    raise SupplySupervisorError("客户端已有控制租约，未执行购买。", uncertain=True)
                report = self._data(["script", "status"])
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
            previous = {key: os.environ.get(key) for key in environment}
            os.environ.update(environment)
            try:
                yield
            except SupplySupervisorError as error:
                release_lease = not error.retain_lease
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
                    durable_unlink(self.control_lease_path)
            workflow.__exit__(None, None, None)

    def preflight_request(self, request: SupplyRequest) -> JsonObject:
        """Resolve predictable failures before an explicit entry interrupts the current plan."""
        self._validate_request(request)
        try:
            return self.preflight_runner(request.request_id, decision=True)
        except SupplySupervisorError:
            # A Bot that later reads this request must never fall back into a half-checked retreat.
            self._write_decision(request, ok=False, reason="preflight_error")
            raise

    def _process(
        self,
        slot: int | None,
        processing: Path | None,
        request: SupplyRequest,
        *,
        arrived_session: str | None = None,
        preflighted: bool = False,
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
        # Low-water requests are raised by the Bot itself and have no mailbox slot.
        auto = slot is None and arrived_session is None and request.sender == "bot"
        self._write_fence(request, "processing", "preflight", "补给请求已受理，先核对目的地和路线。")
        try:
            if arrived_session is None:
                bot_status = self._data(["script", "status"])
                running = [
                    script for script in cast(list[object], bot_status.get("scripts") or [])
                    if isinstance(script, dict) and script.get("status") == "running"
                ]
                if len(running) > 1:
                    raise SupplySupervisorError("有多个活动脚本，未撤退也未购买。")
                if not running:
                    # The request may arrive after the Bot already retreated and released input
                    # (supervisor restart, in-game request after an unattended retreat). Continue
                    # that proven handoff instead of forcing the operator to restart the Bot.
                    arrived_session = self._arrived_retreat_session(request)
                    if arrived_session is None:
                        self._reject_bot_command(request, "no_active_bot")
                        raise SupplySupervisorError("没有活动的公共 Bot，也没有可确认的撤退交接；未撤退也未购买。")
                    self._reject_bot_command(request, "already_retreated")
            if arrived_session is None and preflighted:
                self._write_fence(request, "processing", "retreat:wait", "补给预检已通过，等待安全撤退。")
                if self.progress is not None:
                    self.progress("补给预检已通过，等待安全撤退。")
                session_id, message = self._await_handoff(request, auto=auto)
            elif arrived_session is None:
                try:
                    decision = self.preflight_runner(request.request_id, decision=True)
                except SupplySupervisorError:
                    # A waiting Bot must never fall back into a half-checked retreat.
                    self._write_decision(request, ok=False, reason="preflight_error")
                    raise
                if str(decision.get("status") or "rejected") != "ready":
                    reason = str(decision.get("reason") or "preflight_failed")
                    message = "补给预检未通过，未撤退：" + reason
                    self._write_fence(request, "completed", "preflight:" + reason, message)
                    if slot is not None:
                        self._reply(slot, request, message)
                    return
                self._write_fence(request, "processing", "retreat:wait", "补给预检通过，等待安全撤退。")
                if self.progress is not None:
                    self.progress("补给预检通过，等待安全撤退。")
                session_id, message = self._await_handoff(request, auto=auto)
            else:
                self._reject_bot_command(request, "already_retreated")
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
                    or not self._retreat_character_matches(request, latest_retreat)
                ):
                    raise SupplySupervisorError("没有当前角色可接续的自动低补给撤退；未执行补给。")
                if not self._released(self._data(["script", "status", "--session", arrived_session]), arrived_session):
                    raise SupplySupervisorError("撤退脚本尚未确认正常结束并放键，未执行补给。")
                decision = self.preflight_runner(request.request_id, decision=False)
                if str(decision.get("status") or "rejected") != "ready":
                    reason = str(decision.get("reason") or "preflight_failed")
                    raise SupplySupervisorError("补给预检未通过：" + reason)
                session_id, message = arrived_session, "已确认自动撤退。"
            if self.character_check is not None:
                self.character_check()
            if session_id is None:
                self._write_fence(request, "completed", "already-full", message)
            else:
                with self._workflow_control(request, session_id):
                    self._validate_identity(request)
                    if self.character_check is not None:
                        self.character_check()
                    if self.progress is not None:
                        self.progress("已确认撤退和放键，正在执行补货。")
                    self._write_fence(
                        request,
                        "processing",
                        "cycle:dispatch",
                        "已取得独占控制，正在执行预检后的补货。",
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
                elif status == "resumed_original":
                    message = "补货未发生交易，已自动恢复原计划并请求回归狩猎。"
                elif status == "partial_stopped":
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

    def poll_once(self) -> bool:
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
        return False

    def _low_water_requests(self) -> list[SupplyRequest]:
        try:
            run_id, instance_id = self._identity()
        except SupplySupervisorError:
            return []
        requests: list[SupplyRequest] = []
        seen: set[str] = set()
        for event in self._events():
            data = event.get("data")
            if event.get("type") != "supply/low" or not isinstance(data, dict):
                continue
            request_id, session_id = data.get("request_id"), data.get("session_id")
            created_ms = event.get("ts_ms")
            if not isinstance(request_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", request_id):
                continue
            if not isinstance(session_id, str) or not session_id or type(created_ms) is not int:
                continue
            if request_id in seen:
                continue
            seen.add(request_id)
            request = SupplyRequest(request_id, "bot", created_ms, run_id, instance_id)
            try:
                self._validate_request(request)
            except SupplySupervisorError:
                continue
            requests.append(request)
        return requests

    def poll_low_water(self) -> bool:
        """Drive unattended restock: preflight, approve the retreat, trade, resume hunting."""
        for request in self._low_water_requests():
            try:
                if self._read_fence(request) is not None:
                    continue
            except SupplySupervisorError:
                continue
            try:
                self._process(None, None, request)
            except SupplySupervisorError as error:
                if self.progress is not None:
                    self.progress("自动补给停止：" + error.message)
            return True
        return False

    def run(self) -> None:
        self._clear_stale_decisions()
        while True:
            if self.poll_once():
                continue
            if self.poll_low_water():
                continue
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
    raise SystemExit(main())
