#!/usr/bin/env python3
"""核对 Agent 单次交接及补给结果，处理聊天回执、转职与领奖续启，监督常驻主控。"""

from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass, replace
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

from . import client_views, resident
from .backend import Backend
from .bot_package import is_agent_manager
from .bridge import BridgeScript
from .control_lease import CHARACTER_ENV, TOKEN_ENV, atomic_write_text, durable_unlink, hold_workflow_lock
from .errors import ClientError, JsonObject
from .quick_rewards import TIERS
from .quick_service import reward_map_blocked


SLOTS = range(1, 9)
MAX_REQUEST_BYTES = 16 * 1024
MAX_REQUEST_AGE_MS = 5 * 60 * 1000
CLI = "/usr/local/bin/beidou-pilot"
_TRANSIENT_BRIDGE = {
    "stale_bridge_state", "bridge_not_ready", "bridge_unavailable", "query_timeout", "query_unavailable"
}
_TRANSIENT_OBSERVATION = {
    "native_observation_busy", "native_observation_timeout", "native_observation_not_ready",
    "native_observation_unavailable", "native_observation_invalid", "observation_unavailable",
}
# 先用原有的五次短采样，再覆盖实测 13 秒长帧及换图等待。每次均重新核实身份。
HANDOFF_DELAYS = (0, 0.15, 0.15, 0.15, 0.15) + (1,) * 30
PET_SHOP_OPERATIONS = ("pet_set", "pet_set_login", "pet_fill")
SHOP_OPERATIONS = ("shop_open", "shop_close", "shop_buy_equipment", "shop_recharge", "shop_buy_group")


@dataclass(frozen=True)
class SupplyRequest:
    request_id: str
    sender: str
    created_ms: int
    run_id: str
    instance_id: str
    character_id: int | None = None


@dataclass(frozen=True)
class IdleRecovery:
    request: SupplyRequest
    action: JsonObject
    command: JsonObject
    reward: JsonObject | None = None
    gacha_not_dispatched: bool = False
    lease_token: str | None = None
    admitted_script: str | None = None
    wear: JsonObject | None = None


class SupplySupervisorError(Exception):
    def __init__(self, message: str, *, uncertain: bool = False, retain_lease: bool = False) -> None:
        super().__init__(message)
        self.message = message
        self.uncertain = uncertain
        self.retain_lease = retain_lease

    @property
    def lock_busy(self) -> bool:
        cause = self.__cause__
        if isinstance(cause, ClientError) and cause.code == "input_busy":
            cause = cause.__cause__
        return not self.uncertain and isinstance(cause, BlockingIOError)


class _QuickFailure(SupplySupervisorError):
    """错误码不能单独证明脚本尚未发布。未知状态不允许重发。"""

    def __init__(self, stage: str, code: str, details: JsonObject | None = None) -> None:
        details = details or {}
        submitted = details.get("script_submitted")
        if type(submitted) is not bool:
            submitted = None
        not_admitted = details.get("script_admitted") is False
        if not stage.endswith(".start"):
            submitted = False
        flag = "unknown" if submitted is None else str(submitted).lower()
        # 发布后的帧或启动回执晚到，不代表接手失败。原主控的移动结果仍由新会话写入。
        late = submitted is True and code in _TRANSIENT_BRIDGE | {"bridge_timeout", "bot_sessions_unconfirmed"}
        super().__init__(f"stage={stage} code={code} script_submitted={flag}",
                         uncertain=submitted is None or (late and not_admitted is False))
        self.code = code
        self.stage = stage
        self.submitted = submitted
        self.not_admitted = not_admitted
        self.rejected_command: JsonObject | None = None
        self.admitted_script: str | None = None
        if submitted is True and code == "bridge_command_rejected" and not_admitted:
            request_id = details.get("request_id")
            if isinstance(request_id, str) and request_id and details.get("reason") == "invalid_or_stale_command":
                self.rejected_command = {"id": request_id, "status": "rejected", "reason": details["reason"]}
        if submitted is True and code == "bot_sessions_unconfirmed" and not not_admitted:
            script_id = details.get("script_id")
            if isinstance(script_id, str) and re.fullmatch(r"[0-9a-f]{32}", script_id):
                self.admitted_script = script_id

    @property
    def retryable(self) -> bool:
        return self.submitted is False and (
            self.code in _TRANSIENT_BRIDGE | {"strategy_scene_unavailable"}
            or self.stage in ("idle.cashshop", "idle.shop", "shop_close / shop read")
            and self.code in _TRANSIENT_OBSERVATION
        )


Runner = Callable[[list[str], float], JsonObject]


def run_cli(arguments: list[str], timeout: float) -> JsonObject:
    """仅隔离会控制客户端的交易和脚本启动；超时不能证明尚未提交。"""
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
        supply_root: Path | None = None,
        sleep: Callable[[float], None] = time.sleep,
        now_ms: Callable[[], int] = lambda: int(time.time() * 1000),
        consume_slots: bool = True,
        character_check: Callable[[], None] | None = None,
    ) -> None:
        self.client_root = client_root
        configured = os.environ.get("BEIDOU_SUPPLY_ROOT")
        self.root = supply_root or (Path(configured) if configured else client_root / "bot/supply")
        self.root.mkdir(parents=True, exist_ok=True)
        self.bot_root = self.root.parent
        self.fences = self.root / "fences"
        self.runner = runner
        self.sleep = sleep
        self.now_ms = now_ms
        self.character_check = character_check
        self.consume_slots = consume_slots
        self.pending_idle: IdleRecovery | None = None
        self.next_resident_check_ms = 0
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
                report = client_views.read(
                    self.client_root, lambda backend: client_views.script_status(backend, session_id)
                )
                if not self._released(report, session_id):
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

    def _read(self, view: Callable[[Backend], JsonObject], timeout: float = 10, *, stage: str) -> JsonObject:
        try:
            return client_views.read(self.client_root, view, timeout)
        except ClientError as error:
            # Backend.read 在普通商店观察外统一包装 backend_failed。只挑出明确的原生暂态。
            cause = error.__cause__
            if (
                error.code == "backend_failed"
                and isinstance(cause, ClientError)
                and cause.code in _TRANSIENT_OBSERVATION
            ):
                raise _QuickFailure(stage, cause.code) from error
            raise _QuickFailure(stage, error.code) from error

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
                raise _QuickFailure(
                    stage,
                    code if isinstance(code, str) and re.fullmatch(r"[a-z0-9_]+", code) else "invalid_response",
                    details if isinstance(details, dict) else None,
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

    def _await_supply(self, request: SupplyRequest, timeout: float = 3600) -> tuple[str, str]:
        deadline = time.monotonic() + timeout
        interrupted = {"cancelled": "补给已停止。", "superseded": "补给已被新指令替换。"}
        while True:
            self._validate_identity(request)
            # 聊天请求由固定槽监听器等待，不能在等待期间堵住同一个监听器的单次操作入口。
            if self.consume_slots:
                from . import agent_operation

                if not agent_operation.poll(self):
                    self._poll_resident()
            rejected = self.bot_root / "queue/rejected" / request.request_id
            if rejected.is_file():
                rejection = rejected.read_text(encoding="utf-8").strip()
                if rejection in ("rejected=cancelled", "rejected=superseded"):
                    outcome = rejection.removeprefix("rejected=")
                    return outcome, interrupted[outcome]
                raise SupplySupervisorError("主控拒绝了补给请求：" + rejection)
            result_path = self.bot_root / "queue/move-results" / request.request_id
            if (
                result_path.is_file()
                and result_path.read_text(encoding="utf-8").strip() == "rejected=agent_handoff_failed"
            ):
                raise SupplySupervisorError("主控交接未完成，未继续操作。", uncertain=True)
            for event in self._events():
                data = event.get("data")
                if (
                    event.get("type") != "agent/supply"
                    or not isinstance(data, dict)
                    or data.get("request_id") != request.request_id
                ):
                    continue
                outcome = data.get("status")
                messages = {
                    **interrupted,
                    "complete": "已核对全部适用物资，补给完成。",
                    "partial_safe": "补给部分完成，仍有未补齐项目。",
                    "partial_unsafe": "补给部分完成，尚未达到安全库存。",
                }
                if not isinstance(outcome, str) or outcome not in messages:
                    raise SupplySupervisorError(f"补给停止：{outcome}")
                message = messages[outcome]
                sold, discarded = data.get("sold_slots"), data.get("discarded")
                if type(sold) is int and sold > 0:
                    message += f"已整槽出售 {sold} 格。"
                if type(discarded) is int and discarded > 0:
                    message += f"已丢弃无用禁售药 {discarded} 件。"
                return outcome, message
            if time.monotonic() >= deadline:
                raise SupplySupervisorError("未在期限内确认本轮补给结果。", uncertain=True)
            self.sleep(min(0.2, max(0, deadline - time.monotonic())))

    def _check_lease(self, request: SupplyRequest, token: str, stage: str) -> None:
        try:
            lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise _QuickFailure(stage, "lease_unavailable") from error
        if (
            not isinstance(lease, dict)
            or lease.get("owner") != "supply"
            or lease.get("run_id") != request.run_id
            or lease.get("instance_id") != request.instance_id
            or lease.get("sender") != request.sender
            or lease.get("request_created_ms") != request.created_ms
            or lease.get("request_id") != request.request_id
            or lease.get("session_id") != request.request_id
            or lease.get("token") != token
        ):
            raise _QuickFailure(stage, "lease_changed")

    @contextmanager
    def _workflow_control(self, request: SupplyRequest, *, recovery: IdleRecovery | None = None) -> Iterator[None]:
        self.bridge_lock_path.parent.mkdir(parents=True, exist_ok=True)
        self.input_lock_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            workflow = hold_workflow_lock(self.workflow_lock_path)
            workflow.__enter__()
        except ClientError as error:
            raise SupplySupervisorError(error.message) from error
        release_lease = False
        retained = recovery.lease_token if recovery else None
        token = retained or uuid.uuid4().hex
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
                if retained:
                    self._check_lease(request, token, "idle.release")
                    fence = self._read_fence(request)
                    if not fence or fence.get("status") != "unknown" or fence.get("session_id") != request.request_id:
                        raise _QuickFailure("idle.release", "fence_changed")
                elif self.control_lease_path.exists():
                    raise SupplySupervisorError("客户端已有控制租约，未执行操作。", uncertain=True)
                stage = "reward.release" if request.sender == "reward" else "agent.release"
                report = self._read(client_views.script_status, stage=stage)
                if recovery and recovery.admitted_script:
                    # 已受理只核实本次主控接替，不再要求新主控放键或签发第二次启动。
                    manager = self._quick_manager(report, recovery.admitted_script)
                    if (
                        not retained or recovery.admitted_script == request.request_id
                        or report.get("run_id") != request.run_id or report.get("instance_id") != request.instance_id
                        or report.get("character_id") not in (None, request.character_id)
                    ):
                        raise _QuickFailure("idle.takeover", "handoff_changed")
                    if not manager or not report.get("character_id") or manager.get("status") == "rejected":
                        raise _QuickFailure("idle.takeover", "bridge_not_ready")
                    if manager.get("status") != "running" and manager.get("control_released") is not True:
                        raise _QuickFailure("idle.takeover", "bridge_not_ready")
                    self._check_lease(request, token, "idle.takeover")
                elif not self._released(report):
                    if recovery and self._quick_manager(report, request.request_id):
                        raise _QuickFailure("idle.release", "bridge_not_ready")
                    raise SupplySupervisorError("Lua 输入尚未全部释放，未执行操作。")
                if not retained:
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
                                "session_id": request.request_id,
                                "pid": os.getpid(),
                                "created_ms": self.now_ms(),
                            },
                            ensure_ascii=False,
                            separators=(",", ":"),
                        )
                        + "\n",
                    )
            environment = {TOKEN_ENV: token, "BEIDOU_HANDOFF_FROM": request.request_id}
            if request.character_id is not None:
                environment[CHARACTER_ENV] = str(request.character_id)
            previous = {key: os.environ.get(key) for key in environment}
            os.environ.update(environment)
            try:
                yield
                release_lease = True
            except SupplySupervisorError as error:
                release_lease = not retained and not error.retain_lease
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

    def await_result(self, request: SupplyRequest) -> JsonObject:
        """只等待已提交请求的对应终态；同一请求再次出现时只读原回执。"""
        self._validate_request(request)
        fence = self._read_fence(request)
        if fence is not None:
            return fence
        self._write_fence(request, "processing", "agent:wait", "正在等待主控补给结果。")
        try:
            outcome, message = self._await_supply(request)
            if self.character_check is not None:
                self.character_check()
            self._write_fence(request, "completed", f"agent:{outcome}", message)
        except SupplySupervisorError as error:
            status = "unknown" if error.uncertain else "completed"
            message = error.message + (" 请先核对现场；旧请求不会重放。" if error.uncertain else "")
            self._write_fence(request, status, "stopped", message)
        fence = self._read_fence(request)
        if fence is None:
            raise SupplySupervisorError("补给回执缺失，结果未知。", uncertain=True)
        return fence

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
        travel = request.sender == "agent-operation"
        if stage in ("idle.recheck", "pet_wear_set.recheck") and manager and (
            not self._released(current)
            or request.sender == "advance" and isinstance(actor, dict) and actor.get("job") is None
        ):
            raise _QuickFailure(stage, "bridge_not_ready")
        if (
            not manager
            or manager.get("status") != "completed"
            or manager.get("reason") != "script_returned"
            or manager.get("return_reason") != ("agent_handoff" if travel else f"{request.sender}_handoff")
            or manager.get("return_value") != action
            or not self._released(current, request.request_id if travel else None)
            or current.get("command") != command
            or current.get("run_id") != request.run_id
            or current.get("instance_id") != request.instance_id
            or actor is not None
            and (
                not isinstance(actor, dict)
                or actor.get("id") != request.character_id
                or not travel and actor.get("job") != action["before"]
                and not (request.sender == "advance" and stage in ("advance.recheck", "idle.recheck")
                         and actor.get("job") == action["job"])
            )
        ):
            raise _QuickFailure(stage, "handoff_changed")
        if current.get("ready") is not True or current.get("map_id") is None or actor is None:
            raise _QuickFailure(stage, "bridge_not_ready")
        if travel:
            operation = cast(JsonObject, action["operation"])
            kind = operation["kind"]
            scene = current.get("scene_generation")
            if type(scene) is not int:
                raise _QuickFailure(stage, "unexpected_scene")
            if kind == "teleport" and not (
                current["map_id"] == operation["destination"] and scene > cast(int, action["scene_generation"])
                or current["map_id"] == action["map_id"] and scene == action["scene_generation"]
            ):
                raise _QuickFailure(stage, "unexpected_scene")
            if kind in SHOP_OPERATIONS and not (
                current["map_id"] == action["map_id"] and scene == action["scene_generation"]
            ):
                raise _QuickFailure(stage, "unexpected_scene")

    def resume_handoff(
        self, request: SupplyRequest, action: JsonObject, command: JsonObject, resume: JsonObject
    ) -> None:
        # 重采和续启都不能重新进入快捷服务；限时任务不延长。
        travel = request.sender == "agent-operation"
        kind = cast(JsonObject, action["operation"])["kind"] if travel else request.sender
        variable = "BEIDOU_AGENT_RESUME" if travel else f"BEIDOU_{request.sender.upper()}_RESUME"
        reward = resume if request.sender == "reward" else None
        recheck = f"{kind}.recheck"
        deadline = action.get("deadline_ms")
        starts = 0
        delays = HANDOFF_DELAYS[:5] if deadline is not None else HANDOFF_DELAYS
        for attempt, delay in enumerate(delays, 1):
            if delay:
                self.sleep(delay)
            try:
                current = self._read(client_views.bridge_status, 3, stage=recheck)
                self._check_quick(request, action, command, current, recheck)
                if travel:
                    result = cast(JsonObject, resume["result"])
                    if kind in ("teleport", *SHOP_OPERATIONS) and any(
                        current[key] != result[key] for key in ("map_id", "scene_generation")
                    ):
                        raise _QuickFailure(recheck, "unexpected_scene")
                    result.update(map_id=current["map_id"], scene_generation=current["scene_generation"])
            except _QuickFailure as error:
                if error.code not in _TRANSIENT_BRIDGE:
                    raise
                if attempt == len(delays):
                    if deadline is None:
                        self.pending_idle = IdleRecovery(request, action, command, reward)
                    raise
                continue
            self._check_lease(request, os.environ[TOKEN_ENV], recheck)
            args = ["script", "start"]
            if isinstance(deadline, int):
                remaining = deadline - self.now_ms()
                if remaining <= 0:
                    return
                args.extend(["--seconds", str(remaining / 1000)])
            starts += 1
            previous = os.environ.get(variable)
            os.environ[variable] = json.dumps(resume)
            try:
                started = self._data(args, 20, stage=f"{kind}.start")
            except _QuickFailure as error:
                if error.not_admitted and deadline is None:
                    self.pending_idle = IdleRecovery(request, action, error.rejected_command or command, reward)
                if not error.retryable:
                    raise
                if starts == 3 or attempt == len(delays):
                    if deadline is None:
                        self.pending_idle = IdleRecovery(request, action, command, reward)
                    raise
                print(f"主控续启将复核：{error} attempt={starts}", file=sys.stderr, flush=True)
                continue
            finally:
                if previous is None:
                    del os.environ[variable]
                else:
                    os.environ[variable] = previous
            if started.get("reused") or not (started.get("status") == "running" or started.get("handoff")):
                raise _QuickFailure(f"{kind}.start", "unexpected_controller")
            return

    def restart_interrupted(self, request: SupplyRequest, result: JsonObject, action: JsonObject) -> bool:
        """只有确定未提交的界面中断才可重建，不交接这次操作。"""
        if result.get("status") != "rejected" or result.get("reason") not in (
            "dialog_changed", "dialog_closed", "page_not_confirmed", "button_unavailable", "layout_unavailable",
            "script_center_rejected", "script_center_not_confirmed", "script_center_publish_failed",
        ):
            return False
        resident.request_restart(
            self.client_root, request.run_id, request.request_id, request.character_id, action.get("restart_hunt")
        )
        print(f"工作流在提交前中断，已请求重启：{result['reason']}", file=sys.stderr, flush=True)
        return True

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
        state = self._read(client_views.bridge_status, stage=f"{kind}.initial")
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
            or not 0 < created <= self.now_ms()
            or (deadline is not None and (type(deadline) is not int or deadline <= self.now_ms()))
            or state.get("run_id") != run
            or state.get("instance_id") != instance
        ):
            path.unlink()
            raise SupplySupervisorError("快捷服务交接已过期、目标或身份无效。")
        request = SupplyRequest(session, kind, created, run, instance, cid)
        if self.now_ms() - created > 30_000:
            durable_unlink(path)
            if deadline is None:
                self.pending_idle = IdleRecovery(request, action, command)
            raise SupplySupervisorError("快捷服务交接已过期。")
        # script start 可能尚在持有短锁等本次交接。取得工作流控制权之前保留唤醒，
        # 由下一轮重新核验；一旦可能发布 quick，就绝不再消费这次唤醒。
        with self._workflow_control(request):
            current = self._read(client_views.bridge_status, stage=f"{kind}.handoff")
            try:
                self._check_quick(request, action, command, current, f"{kind}.handoff")
            except _QuickFailure as error:
                # 暂时没有就绪帧时请求尚未发出，下轮仍受原 30 秒期限限制。
                if error.code == "bridge_not_ready":
                    return False
                durable_unlink(path)
                raise
            if self.now_ms() - created > 30_000:
                return False  # 下次只处理过期，不再执行快捷动作。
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
                elif reward_map_blocked(current.get("map_id")):
                    resume = {
                        "session": session,
                        "status": "rejected",
                        "reason": "party_quest_map",
                        "reward_submitted": False,
                    }
                else:
                    resume = self._claim_reward(request, action)
                try:
                    self.resume_handoff(request, action, command, resume)
                except _QuickFailure as error:
                    if self.pending_idle:
                        print(f"领奖续启转待命复核：{error}", file=sys.stderr, flush=True)
                        return True
                    submitted = resume.get("reward_submitted")
                    if resume["status"] == "claimed":
                        submitted = True
                    flag = str(submitted).lower() if isinstance(submitted, bool) else "unknown"
                    raise SupplySupervisorError(
                        f"{error} reward_status={resume['status']} reward_submitted={flag}", uncertain=error.uncertain
                    ) from error
                return True
            else:
                try:
                    result = self._data(["quick", "advance", "--job", str(job), "--request-id", session], timeout=100)
                except SupplySupervisorError as error:
                    if deadline is None:
                        self.pending_idle = IdleRecovery(request, action, command)
                    raise SupplySupervisorError(f"转职结果未知，不重放：{error}", uncertain=True) from error
                status = result.get("status")
                if (deadline is None and result.get("request_id") == session and status == "rejected"
                        and "character_id" not in result and result.get("reason") in _TRANSIENT_BRIDGE | {"character_unavailable"}):
                    # 服务已消费请求号，首帧尚未绑定到角色。只交回待命，不重放转职。
                    self.pending_idle = IdleRecovery(request, action, command)
                    return True
                if (
                    result.get("request_id") != session
                    or result.get("character_id") != cid
                    or result.get("before") != action["before"]
                    or result.get("target") != job
                    or status not in ("changed", "rejected", "unknown")
                    or (status == "changed" and result.get("after") != job)
                ):
                    if deadline is None:
                        self.pending_idle = IdleRecovery(request, action, command)
                    raise SupplySupervisorError("转职回执不匹配，不重放。", uncertain=True)
                if status == "rejected":
                    marker = f"session={session}\n"
                    if result.get("reason") == "requirements_not_met":
                        marker += "reason=requirements_not_met\n"
                    atomic_write_text(self.bot_root / "advance.rejected", marker)
                    if deadline is None and self.restart_interrupted(request, result, action):
                        return True
                resume = {"session": session, "status": status, "reason": result.get("reason")}
                self.resume_handoff(request, action, command, resume)
        return True

    def _check_idle_window(self, operation: str) -> None:
        # 未决收据不核销。只读核实原生通道与窗口，不能代答商城提示或再次下单。
        bridge = self.bridge_lock_path.parent
        if any((bridge / name).exists() for name in (
            "shop-action.txt", "shop-lifecycle-action.txt", "cashshop-action.txt"
        )):
            raise _QuickFailure("idle.recheck", "bridge_not_ready")
        if operation in PET_SHOP_OPERATIONS:
            from .cashshop import read_cashshop

            page = self._read(read_cashshop, 3, stage="idle.cashshop")
            if page.get("unavailable") or any(
                page.get(key) != 0 for key in ("grid_count", "modal_count", "notice_count")
            ):
                raise _QuickFailure("idle.cashshop", "bridge_not_ready")
        else:
            shop = self._read(lambda backend: client_views.shop_status(backend, groups=False), 3, stage="idle.shop")
            if shop.get("unavailable") != [] or shop.get("open") is not False and (
                shop.get("busy") is not False or shop.get("quantity_dialog") is not None
            ):
                raise _QuickFailure("idle.shop", "bridge_not_ready")

    def _recover_idle(self, pending: IdleRecovery) -> bool:
        # 只保留本进程亲自交接、明确未启动的恢复意图。未决交易继续持有原令牌，
        # 不从历史记录猜测是否应重启，也不再进入 quick 或恢复旧任务。
        request, action = pending.request, pending.action
        kind = "reward" if pending.reward is not None else "resident"
        operation = ""
        if request.sender == "agent-operation":
            operation = str(cast(JsonObject, action["operation"])["kind"])
            if operation in ("teleport", "shop_close"):
                kind = operation
            elif operation == "gacha" and pending.gacha_not_dispatched:
                kind = "gacha_rejected"
        self.pending_idle = None
        try:
            with self._workflow_control(request, recovery=pending):
                if pending.admitted_script:
                    return True
                bridge = self.bridge_lock_path.parent
                if (bridge / "command.txt").exists() or (bridge / "script-center-action.txt").exists():
                    raise _QuickFailure("idle.recheck", "bridge_not_ready")
                if pending.wear is not None:
                    # 超过短时重采窗口也只接回穿戴回执，不重新调用穿戴器。
                    self.resume_handoff(request, action, pending.command, pending.wear)
                    return True
                if pending.lease_token or operation == "shop_close":
                    self._check_idle_window(operation)
                state = self._read(client_views.bridge_status, 3, stage="idle.recheck")
                self._check_quick(request, action, pending.command, state, "idle.recheck")
                self._check_lease(request, os.environ[TOKEN_ENV], "idle.recheck")
                os.environ["BEIDOU_HANDOFF_IDLE"] = kind
                if pending.reward is not None:
                    os.environ["BEIDOU_REWARD_RESUME"] = json.dumps(pending.reward)
                try:
                    started = self._data(["script", "start"], 20, stage="idle.start")
                finally:
                    del os.environ["BEIDOU_HANDOFF_IDLE"]
                    if pending.reward is not None:
                        del os.environ["BEIDOU_REWARD_RESUME"]
                if started.get("reused") or started.get("status") != "running":
                    raise _QuickFailure("idle.start", "unexpected_controller")
        except SupplySupervisorError as error:
            if isinstance(error, _QuickFailure) and pending.lease_token and error.admitted_script:
                pending = replace(pending, admitted_script=error.admitted_script)
            elif isinstance(error, _QuickFailure) and error.rejected_command:
                pending = replace(pending, command=error.rejected_command)
            elif not (error.lock_busy or isinstance(error, _QuickFailure) and (error.retryable or error.not_admitted)):
                raise
            self.pending_idle = pending
            self.sleep(1)
            return False
        print(f"交接失败后已恢复待命：{kind}", file=sys.stderr, flush=True)
        return True

    def _poll_resident(self) -> bool:
        now = self.now_ms()
        if not self.consume_slots or self.pending_idle or now < self.next_resident_check_ms:
            return False
        self.next_resident_check_ms = now + 1000
        return resident.poll(self.client_root)

    def poll_once(self) -> bool:
        from . import agent_operation

        if self.pending_idle:
            try:
                return self._recover_idle(self.pending_idle)
            except (OSError, SupplySupervisorError) as error:
                print(f"待命恢复停止：{error}", file=sys.stderr, flush=True)
                return False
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
            if processing.exists():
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
            if not request_path.exists():
                continue
            try:
                request_path.rename(processing)
            except FileNotFoundError:
                continue
            try:
                request = parse_request(processing)
                fence = self.await_result(request)
                self._reply(slot, request, str(fence.get("message") or "已有补给事务记录，未重放。"))
            except (OSError, SupplySupervisorError):
                processing.unlink(missing_ok=True)
            return True
        return self._poll_resident()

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
