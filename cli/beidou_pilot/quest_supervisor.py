#!/usr/bin/env python3
"""消费游戏内 ``#任务`` 固定槽请求并按原版任务事实编排当前可执行步骤。"""

from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass, field
import fcntl
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
from typing import cast
import uuid

from .catalog import Catalog
from .control_lease import TOKEN_ENV, atomic_write_text, durable_unlink, hold_workflow_lock
from .errors import ClientError, JsonObject, JsonValue
from .quest_catalog import AmbiguousQuestName, QuestCatalog, QuestRecord


SLOTS = range(1, 9)
MAX_REQUEST_BYTES = 16 * 1024
MAX_REQUEST_AGE_MS = 5 * 60 * 1000
CLI = "/usr/local/bin/beidou-pilot"
HANS_MAP = 101000003
HANS_TOWN_MAP = 101000000
HANS_ENTRY_PORTAL = "jobin00"
HANS_ENTRY_X = 334
HANS_ENTRY_Y = -3987
HUNT_SECONDS = 240
ADVANCEMENT_APPROACH_SECONDS = 300


@dataclass(frozen=True)
class InteractionPlan:
    map_id: int
    npc_id: int
    selectors: tuple[str, ...]
    confirmation_selector: str | None = None


@dataclass(frozen=True)
class ObjectiveStatus:
    complete: bool
    summary: str
    missing_mobs: tuple[int, ...]
    missing_items: tuple[tuple[int, int], ...]
    item_counts: tuple[tuple[int, int, int], ...]
    progress_token: tuple[object, ...]
    unsupported: str | None = None


@dataclass(frozen=True)
class QuestStep:
    kind: str | None
    message: str | None = None
    objectives: ObjectiveStatus | None = None


@dataclass(frozen=True)
class QuestRequest:
    request_id: str
    sender: str
    selector: str
    created_ms: int = field(default_factory=lambda: int(time.time() * 1000))
    run_id: str = field(default_factory=lambda: os.environ.get("RUN_ID", "test-run"))


@dataclass(frozen=True)
class QuestState:
    state: str
    progress: str | None


@dataclass(frozen=True)
class AdvancementHandover:
    handover_id: str
    session_id: str
    character_id: int
    from_job: int
    from_level: int
    mode: str
    target: str | None
    map_id: int
    created_ms: int
    skill_template: str = "auto"
    target_job: int | None = None
    config_fingerprint: str = "absent"
    hunt_plan_fingerprint: str | None = None
    blocked_reason: str | None = None
    route_fingerprint: str | None = None


ADVANCEMENT_ROUTES: dict[str, tuple[int, int, int, int]] = {
    "hero": (100, 110, 111, 112),
    "paladin": (100, 120, 121, 122),
    "dark-knight": (100, 130, 131, 132),
    "fire-poison": (200, 210, 211, 212),
    "ice-lightning": (200, 220, 221, 222),
    "bishop": (200, 230, 231, 232),
    "bowmaster": (300, 310, 311, 312),
    "marksman": (300, 320, 321, 322),
    "night-lord": (400, 410, 411, 412),
    "shadower": (400, 420, 421, 422),
    "buccaneer": (500, 510, 511, 512),
    "corsair": (500, 520, 521, 522),
}
MAGE_SECOND_JOB = frozenset({210, 220, 230})
MAGE_INSTRUCTOR_MAP = 101020000
MAGE_EXAM_MAP = 108000200
MAGE_LETTER = 4031009
MAGE_PROOF = 4031012
MAGE_MARBLE = 4031013
MAGE_EXAM_MOBS = (9000001, 9000002)
MAGE_INSTRUCTOR = "1072001"
MAGE_EXAM_INSTRUCTOR = "1072005"
MAGE_ROUTE_SELECTION = {210: "0", 220: "1", 230: "2"}


class SupervisorError(Exception):
    def __init__(
        self,
        message: str,
        *,
        uncertain: bool = False,
        retain_lease: bool = False,
        retryable: bool = False,
    ) -> None:
        super().__init__(message)
        self.message = message
        self.uncertain = uncertain
        self.retain_lease = retain_lease
        self.retryable = retryable


Runner = Callable[[list[str], float], JsonObject]


def run_cli(arguments: list[str], timeout: float) -> JsonObject:
    """运行镜像内 CLI；传输超时视为可能已经派发，交给上层收敛。"""
    try:
        result = subprocess.run(
            [CLI, "--json", *arguments],
            text=True,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as error:
        raise SupervisorError("客户端命令超时，结果未知。", uncertain=True) from error
    except OSError as error:
        raise SupervisorError("客户端命令不可用。", uncertain=True) from error
    try:
        response = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise SupervisorError("客户端命令没有返回可核对结果。", uncertain=True) from error
    if not isinstance(response, dict):
        raise SupervisorError("客户端命令结果格式无效。", uncertain=True)
    return cast(JsonObject, response)


def parse_request(path: Path) -> QuestRequest:
    raw = path.read_bytes()
    if len(raw) > MAX_REQUEST_BYTES:
        raise SupervisorError("任务请求过长，已拒绝。")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as error:
        raise SupervisorError("任务请求不是 UTF-8，已拒绝。") from error
    fields: dict[str, str] = {}
    for line in text.splitlines():
        if not line:
            continue
        key, separator, value = line.partition("=")
        if not separator or key not in {"id", "sender", "selector", "created_ms", "run_id"} or key in fields:
            raise SupervisorError("任务请求格式无效，已拒绝。")
        fields[key] = value
    if set(fields) != {"id", "sender", "selector", "created_ms", "run_id"}:
        raise SupervisorError("任务请求缺少 id、sender、selector、created_ms 或 run_id，已拒绝。")
    if (
        not fields["id"]
        or not fields["sender"]
        or not fields["run_id"]
        or not fields["created_ms"].isdecimal()
        or "\x00" in text
    ):
        raise SupervisorError("任务请求身份无效，已拒绝。")
    return QuestRequest(
        fields["id"],
        fields["sender"],
        fields["selector"].strip(),
        int(fields["created_ms"]),
        fields["run_id"],
    )


def parse_advancement_handover(path: Path) -> AdvancementHandover:
    raw = path.read_bytes()
    if len(raw) > MAX_REQUEST_BYTES:
        raise SupervisorError("转职交接记录过长，已停下。", uncertain=True)
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as error:
        raise SupervisorError("转职交接记录不是 UTF-8，已停下。", uncertain=True) from error
    allowed = {
        "schema",
        "id",
        "session_id",
        "character_id",
        "from_job",
        "from_level",
        "mode",
        "target",
        "map_id",
        "created_ms",
        "skill_template",
        "target_job",
        "config_fingerprint",
        "hunt_plan_fingerprint",
        "blocked_reason",
        "route_fingerprint",
    }
    fields: dict[str, str] = {}
    for line in text.splitlines():
        if not line:
            continue
        key, separator, value = line.partition("=")
        if not separator or key not in allowed or key in fields:
            raise SupervisorError("转职交接记录格式无效，已停下。", uncertain=True)
        fields[key] = value
    required = allowed - {"target", "target_job", "hunt_plan_fingerprint", "blocked_reason", "route_fingerprint"}
    if not required.issubset(fields) or fields["schema"] != "1" or fields["mode"] not in {"hunt", "follow", "travel"}:
        raise SupervisorError("转职交接记录缺少必要字段，已停下。", uncertain=True)
    numeric = ("character_id", "from_job", "from_level", "map_id", "created_ms")
    if any(not fields[name].isdecimal() for name in numeric) or (
        "target_job" in fields and not fields["target_job"].isdecimal()
    ):
        raise SupervisorError("转职交接记录数值无效，已停下。", uncertain=True)
    if (
        not fields["id"]
        or not fields["id"].replace("-", "").replace("_", "").isalnum()
        or len(fields["session_id"]) != 32
        or not fields["session_id"].isalnum()
        or int(fields["character_id"]) <= 0
        or int(fields["from_job"]) <= 0
        or int(fields["from_level"]) <= 0
        or int(fields["map_id"]) <= 0
        or fields["skill_template"] not in {"auto", *ADVANCEMENT_ROUTES}
        or ("target_job" in fields and int(fields["target_job"]) <= 0)
        or (fields["mode"] in {"follow", "travel"} and not fields.get("target"))
        or (
            fields["config_fingerprint"] != "absent"
            and (
                len(fields["config_fingerprint"]) != 8
                or any(character not in "0123456789abcdef" for character in fields["config_fingerprint"])
            )
        )
        or (fields["mode"] == "hunt" and not fields.get("hunt_plan_fingerprint"))
        or (
            fields.get("hunt_plan_fingerprint") is not None
            and fields["hunt_plan_fingerprint"] != "absent"
            and (
                len(fields["hunt_plan_fingerprint"]) != 8
                or any(character not in "0123456789abcdef" for character in fields["hunt_plan_fingerprint"])
            )
        )
        or (
            fields["mode"] == "travel"
            and not fields.get("route_fingerprint")
            and "travel_route_unavailable" not in fields.get("blocked_reason", "")
        )
        or (
            fields.get("route_fingerprint") is not None
            and (
                len(fields["route_fingerprint"]) != 8
                or any(character not in "0123456789abcdef" for character in fields["route_fingerprint"])
            )
        )
    ):
        raise SupervisorError("转职交接记录身份无效，已停下。", uncertain=True)
    return AdvancementHandover(
        handover_id=fields["id"],
        session_id=fields["session_id"],
        character_id=int(fields["character_id"]),
        from_job=int(fields["from_job"]),
        from_level=int(fields["from_level"]),
        mode=fields["mode"],
        target=fields.get("target") or None,
        map_id=int(fields["map_id"]),
        created_ms=int(fields["created_ms"]),
        skill_template=fields["skill_template"],
        target_job=int(fields["target_job"]) if "target_job" in fields else None,
        config_fingerprint=fields["config_fingerprint"],
        hunt_plan_fingerprint=fields.get("hunt_plan_fingerprint") or None,
        blocked_reason=fields.get("blocked_reason") or None,
        route_fingerprint=fields.get("route_fingerprint") or None,
    )


def _dictionary(value: JsonValue | None) -> JsonObject:
    if not isinstance(value, dict):
        raise SupervisorError("客户端结果缺少数据。", uncertain=True)
    return cast(JsonObject, value)


def _error_text(response: JsonObject) -> str:
    error = response.get("error")
    if not isinstance(error, dict):
        return "客户端命令失败"
    code = error.get("code")
    message = error.get("message")
    if isinstance(message, str) and message:
        return f"{code}: {message}" if isinstance(code, str) and code else message
    return str(code or "客户端命令失败")


class QuestSupervisor:
    def __init__(
        self,
        client_root: Path,
        runner: Runner = run_cli,
        quest_root: Path | None = None,
        sleep: Callable[[float], None] = time.sleep,
        quest_catalog: QuestCatalog | None = None,
        catalog: Catalog | None = None,
    ) -> None:
        self.client_root = client_root
        configured = os.environ.get("BEIDOU_QUEST_ROOT")
        self.root = quest_root or (Path(configured) if configured else client_root / "bot/quest")
        self.root.mkdir(parents=True, exist_ok=True)
        self.bot_root = self.root.parent
        self.advancement_root = self.bot_root / "advancement"
        self.advancement_root.mkdir(parents=True, exist_ok=True)
        self.advancement_handover_path = self.advancement_root / "handover.conf"
        self.advancement_ack_path = self.advancement_root / "ack.conf"
        self.advancement_state_path = self.advancement_root / "state.json"
        self.advancement_resume_gate_path = self.advancement_root / "resume-gate.conf"
        self.advancement_resume_complete_path = self.advancement_root / "resume-complete.conf"
        self.fences = self.root / "fences"
        self.runner = runner
        self.sleep = sleep
        self.quest_catalog = quest_catalog
        self.catalog = catalog
        self.active: set[Path] = set()
        self.input_lock_path = client_root / "state/maple-input.lock"
        self.bridge_lock_path = client_root / "runtime/bridge/control.lock"
        self.control_lease_path = client_root / "state/maple-input.lease"
        self.workflow_lock_path = client_root / "state/maple-workflow.lock"
        self.input_lock_path.parent.mkdir(parents=True, exist_ok=True)
        self.lock_file = (self.root / ".supervisor.lock").open("a+", encoding="utf-8")
        try:
            fcntl.flock(self.lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            self.lock_file.close()
            raise SupervisorError("已有任务编排器持有该角色固定槽，已停止第二实例。", uncertain=True) from error
        # 只有持有跨 supervisor workflow 锁、且租约属于 quest 并确认放键时，才可回收遗留租约。
        if self.control_lease_path.exists():
            try:
                with hold_workflow_lock(self.workflow_lock_path):
                    lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
                    if self._quest_lease_valid(lease) and self._released(self._script_status()):
                        durable_unlink(self.control_lease_path)
            except (ClientError, OSError, ValueError, SupervisorError):
                pass

    @staticmethod
    def _quest_lease_valid(lease: object) -> bool:
        return (
            isinstance(lease, dict)
            and lease.get("owner") == "quest"
            and isinstance(lease.get("token"), str)
            and bool(lease["token"])
            and lease.get("run_id") == os.environ.get("RUN_ID", "test-run")
            and isinstance(lease.get("request_id"), str)
            and bool(lease["request_id"])
            and type(lease.get("pid")) is int
            and type(lease.get("created_ms")) is int
        )

    def _call(self, arguments: list[str], timeout: float = 10) -> JsonObject:
        return self.runner(arguments, timeout)

    def _data(self, arguments: list[str], timeout: float = 10) -> JsonObject:
        response = self._call(arguments, timeout)
        if response.get("ok") is not True:
            raise SupervisorError(_error_text(response))
        return _dictionary(response.get("data"))

    def _quest_data(self) -> QuestCatalog:
        if self.quest_catalog is None:
            self.quest_catalog = QuestCatalog(self.client_root)
        return self.quest_catalog

    def _static_data(self) -> Catalog:
        if self.catalog is None:
            self.catalog = Catalog(self.client_root)
        return self.catalog

    def _fence_path(self, request: QuestRequest) -> Path:
        digest = hashlib.sha256((request.sender + "\x00" + request.request_id).encode("utf-8")).hexdigest()
        return self.fences / (digest + ".json")

    def _read_fence(self, request: QuestRequest) -> JsonObject | None:
        path = self._fence_path(request)
        if not path.is_file():
            return None
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, UnicodeError) as error:
            raise SupervisorError("已有任务防重放记录不可读，已停下。", uncertain=True) from error
        if (
            not isinstance(value, dict)
            or value.get("id") != request.request_id
            or value.get("sender") != request.sender
            or value.get("run_id") != request.run_id
            or value.get("created_ms") != request.created_ms
        ):
            raise SupervisorError("已有任务防重放记录身份不符，已停下。", uncertain=True)
        return cast(JsonObject, value)

    @contextmanager
    def _workflow_control(self, request: QuestRequest) -> Iterator[None]:
        try:
            with hold_workflow_lock(self.workflow_lock_path), self._lease_control(request):
                yield
        except ClientError as error:
            raise SupervisorError(error.message) from error

    @contextmanager
    def _lease_control(self, request: QuestRequest) -> Iterator[None]:
        self.bridge_lock_path.parent.mkdir(parents=True, exist_ok=True)
        with (
            self.input_lock_path.open("a+", encoding="utf-8") as input_lock,
            self.bridge_lock_path.open("a+", encoding="utf-8") as bridge_lock,
        ):
            try:
                fcntl.flock(input_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(bridge_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise SupervisorError("另一个命令正在控制客户端；稍后重试。", retryable=True) from error
            if self.control_lease_path.exists():
                try:
                    existing_lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
                except (OSError, ValueError) as error:
                    raise SupervisorError("客户端已有不可恢复的控制租约；本次任务未执行。", uncertain=True) from error
                if not self._quest_lease_valid(existing_lease):
                    raise SupervisorError("控制租约缺少完整 quest 身份或属于其他编排器；本次任务未执行。", uncertain=True)
                try:
                    report = self._script_status()
                except SupervisorError as error:
                    raise SupervisorError("客户端已有状态未知的控制租约；本次任务未执行。", uncertain=True) from error
                if not self._released(report):
                    try:
                        stale_lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
                    except (OSError, ValueError) as error:
                        raise SupervisorError(
                            "客户端已有不可恢复的控制租约；本次任务未执行。", uncertain=True
                        ) from error
                    stale_token = stale_lease.get("token") if isinstance(stale_lease, dict) else None
                    if not isinstance(stale_token, str) or not stale_token:
                        raise SupervisorError("客户端已有不可恢复的控制租约；本次任务未执行。", uncertain=True)
                    fcntl.flock(bridge_lock.fileno(), fcntl.LOCK_UN)
                    fcntl.flock(input_lock.fileno(), fcntl.LOCK_UN)
                    previous_token = os.environ.get(TOKEN_ENV)
                    os.environ[TOKEN_ENV] = stale_token
                    try:
                        self._ensure_lua_released(request, "lease-recovery")
                    finally:
                        if previous_token is None:
                            os.environ.pop(TOKEN_ENV, None)
                        else:
                            os.environ[TOKEN_ENV] = previous_token
                    try:
                        fcntl.flock(input_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                        fcntl.flock(bridge_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError as error:
                        raise SupervisorError(
                            "恢复旧控制租约后另一个命令已取得客户端控制权。", uncertain=True
                        ) from error
                    try:
                        recovered_lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
                    except (OSError, ValueError) as error:
                        raise SupervisorError("恢复期间控制租约身份无法确认。", uncertain=True) from error
                    if not self._quest_lease_valid(recovered_lease) or recovered_lease.get("token") != stale_token:
                        raise SupervisorError("恢复期间控制租约身份发生变化。", uncertain=True)
                    try:
                        recovered_report = self._script_status()
                    except SupervisorError as error:
                        raise SupervisorError("恢复后的 Lua 放键状态无法确认。", uncertain=True) from error
                    if not self._released(recovered_report):
                        raise SupervisorError("恢复后的 Lua 输入仍未确认释放。", uncertain=True)
                durable_unlink(self.control_lease_path)
            token = uuid.uuid4().hex
            atomic_write_text(
                self.control_lease_path,
                json.dumps(
                    {
                        "token": token,
                        "owner": "quest",
                        "run_id": request.run_id,
                        "request_id": request.request_id,
                        "pid": os.getpid(),
                        "created_ms": int(time.time() * 1000),
                    },
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
                + "\n",
            )
        previous_token = os.environ.get(TOKEN_ENV)
        release_lease = True
        os.environ[TOKEN_ENV] = token
        try:
            yield
        except SupervisorError as error:
            release_lease = not error.retain_lease
            raise
        except BaseException:
            release_lease = False
            raise
        finally:
            if previous_token is None:
                os.environ.pop(TOKEN_ENV, None)
            else:
                os.environ[TOKEN_ENV] = previous_token
            try:
                lease = json.loads(self.control_lease_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                lease = None
            if release_lease and isinstance(lease, dict) and lease.get("token") == token:
                durable_unlink(self.control_lease_path)

    def _write_fence(self, request: QuestRequest, status: str, *, step: str, message: str | None = None) -> None:
        self.fences.mkdir(parents=True, exist_ok=True)
        value: JsonObject = {
            "schema": 2,
            "id": request.request_id,
            "sender": request.sender,
            "selector": request.selector,
            "created_ms": request.created_ms,
            "run_id": request.run_id,
            "status": status,
            "step": step,
        }
        if message is not None:
            value["message"] = message
        atomic_write_text(
            self._fence_path(request), json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n"
        )

    def _read_advancement_state(self) -> JsonObject | None:
        if not self.advancement_state_path.is_file():
            return None
        try:
            value = json.loads(self.advancement_state_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeError, json.JSONDecodeError) as error:
            raise SupervisorError("转职防重放状态不可读，已停下。", uncertain=True) from error
        if not isinstance(value, dict) or value.get("schema") != 1:
            raise SupervisorError("转职防重放状态格式无效，已停下。", uncertain=True)
        return cast(JsonObject, value)

    def _write_advancement_state(
        self,
        handover: AdvancementHandover,
        request: QuestRequest,
        status: str,
        step: str,
        *,
        target_job: int | None = None,
        message: str | None = None,
        extra: JsonObject | None = None,
    ) -> None:
        value: JsonObject = {
            "schema": 1,
            "id": handover.handover_id,
            "run_id": request.run_id,
            "session_id": handover.session_id,
            "character_id": handover.character_id,
            "from_job": handover.from_job,
            "from_level": handover.from_level,
            "mode": handover.mode,
            "target": handover.target,
            "map_id": handover.map_id,
            "created_ms": handover.created_ms,
            "skill_template": handover.skill_template,
            "handover_target_job": handover.target_job,
            "config_fingerprint": handover.config_fingerprint,
            "hunt_plan_fingerprint": handover.hunt_plan_fingerprint,
            "blocked_reason": handover.blocked_reason,
            "route_fingerprint": handover.route_fingerprint,
            "status": status,
            "step": step,
            "updated_ms": int(time.time() * 1000),
        }
        if target_job is not None:
            value["target_job"] = target_job
        if message is not None:
            value["message"] = message
        if extra:
            value.update(extra)
        temporary = self.advancement_state_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf-8")
        temporary.replace(self.advancement_state_path)

    def _release_resume_guard(self, handover_id: str, resume_session: str) -> bool:
        if not self.advancement_resume_gate_path.is_file():
            try:
                self.advancement_resume_complete_path.unlink(missing_ok=True)
            except OSError:
                pass
            return True
        temporary = self.advancement_resume_complete_path.with_suffix(".tmp")
        try:
            temporary.write_text(
                f"schema=1\nid={handover_id}\nresume_session_id={resume_session}\n",
                encoding="utf-8",
            )
            temporary.replace(self.advancement_resume_complete_path)
        except OSError:
            return False
        try:
            self.advancement_resume_gate_path.unlink()
        except OSError:
            return True
        try:
            self.advancement_resume_complete_path.unlink(missing_ok=True)
        except OSError:
            pass
        return True

    @staticmethod
    def _advancement_handover_from_state(value: JsonObject) -> AdvancementHandover | None:
        required_ints = ("character_id", "from_job", "from_level", "map_id", "created_ms")
        required_strings = ("id", "session_id", "mode", "skill_template", "config_fingerprint")
        if value.get("schema") != 1 or any(not isinstance(value.get(key), int) for key in required_ints):
            return None
        if any(not isinstance(value.get(key), str) or not value.get(key) for key in required_strings):
            return None
        target = value.get("target")
        target_job = value.get("handover_target_job")
        hunt_plan_fingerprint = value.get("hunt_plan_fingerprint")
        blocked_reason = value.get("blocked_reason")
        route_fingerprint = value.get("route_fingerprint")
        if (
            target is not None
            and not isinstance(target, str)
            or target_job is not None
            and not isinstance(target_job, int)
            or hunt_plan_fingerprint is not None
            and not isinstance(hunt_plan_fingerprint, str)
            or blocked_reason is not None
            and not isinstance(blocked_reason, str)
            or route_fingerprint is not None
            and not isinstance(route_fingerprint, str)
        ):
            return None
        return AdvancementHandover(
            handover_id=cast(str, value["id"]),
            session_id=cast(str, value["session_id"]),
            character_id=cast(int, value["character_id"]),
            from_job=cast(int, value["from_job"]),
            from_level=cast(int, value["from_level"]),
            mode=cast(str, value["mode"]),
            target=cast(str | None, target),
            map_id=cast(int, value["map_id"]),
            created_ms=cast(int, value["created_ms"]),
            skill_template=cast(str, value["skill_template"]),
            target_job=cast(int | None, target_job),
            config_fingerprint=cast(str, value["config_fingerprint"]),
            hunt_plan_fingerprint=cast(str | None, hunt_plan_fingerprint),
            blocked_reason=cast(str | None, blocked_reason),
            route_fingerprint=cast(str | None, route_fingerprint),
        )

    @staticmethod
    def _fingerprint(content: bytes) -> str:
        value = 2166136261
        for byte in content:
            value = ((value ^ byte) * 16777619) & 0xFFFFFFFF
        return f"{value:08x}"

    def _config_fingerprint(self) -> str:
        try:
            return self._fingerprint((self.bot_root / "config.conf").read_bytes())
        except FileNotFoundError:
            return "absent"
        except OSError as error:
            raise SupervisorError("机器人配置无法读取，转职分支未知。") from error

    def _bot_config(self) -> dict[str, str]:
        try:
            lines = (self.bot_root / "config.conf").read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            return {}
        except (OSError, UnicodeError) as error:
            raise SupervisorError("机器人配置无法读取，转职分支未知。") from error
        values: dict[str, str] = {}
        for line in lines:
            if not line:
                continue
            key, separator, value = line.partition("=")
            if not separator or key in values:
                raise SupervisorError("机器人配置格式无效，转职分支未知。")
            values[key] = value
        return values

    def _advancement_template(self) -> str:
        return self._bot_config().get("skill_template", "auto")

    @staticmethod
    def _advancement_target(from_job: int, template: str) -> int | None:
        chain = ADVANCEMENT_ROUTES.get(template)
        if chain is None:
            return None
        try:
            stage = chain.index(from_job)
        except ValueError:
            return None
        return chain[stage + 1] if stage < len(chain) - 1 else None

    def _advancement_character(self) -> tuple[int, JsonObject]:
        data = self._data(["inspect", "character"])
        map_id = data.get("map_id")
        character = data.get("character")
        if not isinstance(map_id, int) or map_id <= 0 or not isinstance(character, dict):
            raise SupervisorError("当前角色或地图无法确认，已停下。")
        required = (
            "id",
            "job",
            "level",
            "strength",
            "dexterity",
            "intelligence",
            "luck",
            "ability_points",
            "skill_points",
        )
        if any(not isinstance(character.get(field), int) or cast(int, character[field]) < 0 for field in required):
            raise SupervisorError("角色属性或点数观察不完整，已停下。", uncertain=True)
        return map_id, cast(JsonObject, character)

    def _inventory_count(self, item_id: int) -> int:
        data = self._data(["inspect", "inventory", str(item_id)])
        items = data.get("items")
        if not isinstance(items, list):
            raise SupervisorError("背包状态无法确认，已停下。")
        total = 0
        for item in items:
            if not isinstance(item, dict):
                raise SupervisorError("背包状态格式无效，已停下。")
            if item.get("item_id") == item_id:
                quantity = item.get("quantity")
                if not isinstance(quantity, int) or quantity < 0:
                    raise SupervisorError("背包数量无法确认，已停下。")
                total += quantity
        return total

    def _advancement_skills(self) -> dict[int, int]:
        data = self._data(["inspect", "skills"])
        skills = data.get("skills")
        if data.get("skills_complete") is not True or not isinstance(skills, dict):
            raise SupervisorError("技能状态不完整，已停下。")
        levels: dict[int, int] = {}
        for skill_id, facts in skills.items():
            if (
                not str(skill_id).isdecimal()
                or not isinstance(facts, dict)
                or not isinstance(facts.get("level"), int)
                or cast(int, facts["level"]) < 0
            ):
                raise SupervisorError("技能状态格式无效，已停下。")
            levels[int(skill_id)] = cast(int, facts["level"])
        return levels

    @staticmethod
    def _assert_advancement_identity(
        character: JsonObject,
        handover: AdvancementHandover,
        expected_jobs: tuple[int, ...],
    ) -> None:
        level = character.get("level")
        if (
            character.get("id") != handover.character_id
            or character.get("job") not in expected_jobs
            or not isinstance(level, int)
            or level < handover.from_level
        ):
            raise SupervisorError("转职期间角色身份发生变化，已停下。", uncertain=True)

    @staticmethod
    def _assert_advancement_points_unchanged(
        before_character: JsonObject,
        before_skills: dict[int, int],
        after_character: JsonObject,
        after_skills: dict[int, int],
    ) -> None:
        stable_fields = ("strength", "dexterity", "intelligence", "luck")
        if any(after_character[field] != before_character[field] for field in stable_fields):
            raise SupervisorError("转职期间检测到属性变化，未恢复原任务。", uncertain=True)
        if cast(int, after_character["ability_points"]) < cast(int, before_character["ability_points"]):
            raise SupervisorError("转职期间检测到 AP 减少，未恢复原任务。", uncertain=True)
        if any(after_skills.get(skill_id) != level for skill_id, level in before_skills.items()) or any(
            skill_id not in before_skills and level > 0 for skill_id, level in after_skills.items()
        ):
            raise SupervisorError("转职期间检测到技能点已被投入，未恢复原任务。", uncertain=True)
        if cast(int, after_character["skill_points"]) < cast(int, before_character["skill_points"]):
            raise SupervisorError("转职期间检测到 SP 减少，未恢复原任务。", uncertain=True)

    def _write_advancement_ack(self, handover: AdvancementHandover) -> None:
        temporary = self.advancement_ack_path.with_suffix(".tmp")
        temporary.write_text(
            f"id={handover.handover_id}\nsession_id={handover.session_id}\n",
            encoding="utf-8",
        )
        temporary.replace(self.advancement_ack_path)

    def _wait_advancement_release(
        self, request: QuestRequest, handover: AdvancementHandover, *, seconds: float = 8
    ) -> None:
        self._write_fence(request, "processing", step="advancement:release:ack")
        self._write_advancement_ack(handover)
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            try:
                report = self._script_status()
            except SupervisorError as error:
                raise SupervisorError(
                    "转职交接脚本状态未知，已保留控制租约。", uncertain=True, retain_lease=True
                ) from error
            scripts = report.get("scripts")
            if not isinstance(scripts, list):
                raise SupervisorError("Lua 会话列表无法确认，已保留控制租约。", uncertain=True, retain_lease=True)
            matching = [
                script for script in scripts if isinstance(script, dict) and script.get("id") == handover.session_id
            ]
            if (
                len(matching) == 1
                and matching[0].get("status") != "running"
                and matching[0].get("control_released") is True
            ):
                if self._released(report):
                    return
            self.sleep(0.1)
        self._write_fence(request, "processing", step="advancement:release:cancel")
        self._cancel_session_and_confirm(handover.session_id, "转职交接脚本未确认终止并放键。")

    def _resolve(self, selector: str) -> QuestRecord:
        catalog = self._quest_data()
        if selector.isdecimal():
            quest_id = int(selector)
            if catalog.is_internal_counter(quest_id):
                raise SupervisorError(f"{quest_id} 是任务内部进度记录，不是可单独执行的任务。")
            quest = catalog.get(quest_id)
        else:
            try:
                quest = catalog.resolve_name(selector)
            except AmbiguousQuestName as error:
                candidates = "、".join(str(match.quest_id) for match in error.matches)
                raise SupervisorError(f"任务名称“{selector}”不唯一，请改用 ID：{candidates}。") from error
        if quest is None:
            raise SupervisorError(f"没有找到真实任务“{selector}”。请使用任务 ID 或精确名称。")
        if catalog.is_internal_counter(quest.quest_id):
            raise SupervisorError(f"{quest.quest_id} 是任务内部进度记录，不是可单独执行的任务。")
        return quest

    def _inspect_quest(self, quest: QuestRecord) -> QuestState:
        data = self._data(["inspect", "quests", str(quest.quest_id)])
        records = data.get("quests")
        if (
            not isinstance(records, list)
            or len(records) != 1
            or not isinstance(records[0], dict)
            or type(records[0].get("quest_id")) is not int
            or records[0]["quest_id"] != quest.quest_id
        ):
            raise SupervisorError("任务状态不可用，已停下。")
        record = records[0]
        state = record.get("state")
        if state not in {"started", "completed", "unknown", "not_in_client_records"}:
            raise SupervisorError("任务状态无法识别，已停下。")
        progress = record.get("progress")
        if progress is not None and not isinstance(progress, str):
            raise SupervisorError("任务进度原文无法确认，已停下。")
        return QuestState(cast(str, state), cast(str | None, progress))

    def _quest_records(self) -> tuple[dict[int, QuestState], bool]:
        data = self._data(["inspect", "quests"])
        records = data.get("quests")
        unavailable = data.get("unavailable")
        if (
            not isinstance(records, list)
            or not isinstance(unavailable, list)
            or any(not isinstance(value, str) for value in unavailable)
        ):
            raise SupervisorError("当前任务列表不可用，已停下。")
        result: dict[int, QuestState] = {}
        for record in records:
            if not isinstance(record, dict):
                raise SupervisorError("当前任务列表包含无效记录，已停下。")
            quest_id = record.get("quest_id")
            state = record.get("state")
            progress = record.get("progress")
            if (
                type(quest_id) is not int
                or not 1 <= quest_id <= 65535
                or quest_id in result
                or state not in {"started", "completed", "unknown", "not_in_client_records"}
                or (progress is not None and not isinstance(progress, str))
            ):
                raise SupervisorError("当前任务列表包含无法识别的记录，已停下。")
            result[quest_id] = QuestState(cast(str, state), cast(str | None, progress))
        return result, bool(unavailable)

    def _character(self) -> JsonObject:
        character = self._data(["inspect", "character"]).get("character")
        if not isinstance(character, dict):
            raise SupervisorError("角色状态不可用，已停下。")
        return cast(JsonObject, character)

    def _inventory_counts(self) -> dict[int, int]:
        inventory = self._data(["inspect", "inventory"])
        items, equipped = inventory.get("items"), inventory.get("equipped")
        if not isinstance(items, list) or not isinstance(equipped, list):
            raise SupervisorError("背包状态不可用，已停下。")
        counts: dict[int, int] = {}
        for item in [*items, *equipped]:
            if not isinstance(item, dict):
                continue
            item_id, quantity = item.get("item_id"), item.get("quantity")
            if isinstance(item_id, int) and isinstance(quantity, int) and quantity > 0:
                counts[item_id] = counts.get(item_id, 0) + quantity
        return counts

    def _eligibility(
        self,
        quest: QuestRecord,
        character: JsonObject,
        records: dict[int, QuestState],
        inventory: dict[int, int],
    ) -> tuple[bool | None, str | None]:
        unsupported = quest.accept_unsupported
        if quest.accept_info_numbers:
            unsupported += ("infoNumber",)
        if unsupported:
            return None, "接取条件暂不能核验：" + "、".join(unsupported)
        job, level = character.get("job"), character.get("level")
        if not isinstance(job, int) or not isinstance(level, int):
            raise SupervisorError("角色职业或等级不可用，已停下。")
        if quest.jobs and job not in quest.jobs:
            return False, "当前职业不满足任务原版条件"
        if quest.min_level is not None and level < quest.min_level:
            return False, f"需要等级 {quest.min_level}"
        if quest.max_level is not None and level > quest.max_level:
            return False, f"任务要求等级不高于 {quest.max_level}"
        for prerequisite in quest.prerequisites:
            actual = records.get(prerequisite.quest_id)
            matched = prerequisite.state == 2 and actual is not None and actual.state == "completed"
            matched = matched or prerequisite.state == 1 and actual is not None and actual.state == "started"
            matched = matched or prerequisite.state == 0 and actual is None
            if not matched:
                return False, f"前置任务 {prerequisite.quest_id} 状态不满足"
        for required in quest.accept_items:
            current = inventory.get(required.item_id, 0)
            if required.count > 0 and current < required.count:
                return False, f"缺少接取物品 {required.item_id} ×{required.count}"
            if required.count <= 0 and current > 0:
                return False, f"接取条件要求不持有物品 {required.item_id}"
        return True, None

    @staticmethod
    def _skill_jobs(job: int) -> set[int]:
        root = job // 1000 * 1000 if job >= 1000 else 0
        first = job // 100 * 100
        allowed = {root, first}
        if job % 100:
            branch = job // 10 * 10
            allowed.update(range(branch, job + 1))
        return allowed

    def _combat_unavailable(self) -> str | None:
        try:
            lines = (self.bot_root / "config.conf").read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            lines = []
        except OSError as error:
            raise SupervisorError("攻击配置不可读，已停下。") from error
        config = {
            key.strip(): value.strip()
            for line in lines
            if "=" in line and not line.lstrip().startswith("#")
            for key, value in [line.split("=", 1)]
        }
        mode = config.get("attack_mode", "melee")
        if mode not in {"melee", "ranged", "skill"}:
            return f"当前攻击模式 {mode} 不受支持"
        if mode != "skill":
            return None
        skill_text = config.get("attack_skill_id", "")
        if not skill_text.isdecimal() or int(skill_text) <= 0:
            return "skill 模式未配置有效 attack_skill_id"
        skill_id = int(skill_text)
        character = self._character()
        character_id, job = character.get("id"), character.get("job")
        if not isinstance(character_id, int) or not isinstance(job, int):
            raise SupervisorError("角色职业不可用，已停下。")
        if skill_id // 10000 not in self._skill_jobs(job):
            return f"技能 {skill_id} 不属于当前职业路径"
        learned = self._data(["inspect", "skills"])
        skills = learned.get("skills")
        if learned.get("skills_complete") is not True or learned.get("character_id") != character_id:
            return "当前已学技能列表无法完整确认"
        if not isinstance(skills, dict):
            return "当前已学技能列表无法读取"
        record = skills.get(str(skill_id))
        if not isinstance(record, dict) or not isinstance(record.get("level"), int) or record["level"] <= 0:
            return f"当前角色尚未学会配置技能 {skill_id}"
        return None

    def _objective_status(
        self, quest: QuestRecord, state: QuestState, inventory: dict[int, int] | None = None
    ) -> ObjectiveStatus:
        blockers = quest.completion_unsupported
        if quest.completion_info_numbers:
            blockers += ("infoNumber",)
        if blockers:
            return ObjectiveStatus(False, "", (), (), (), (state.progress,), "完成条件暂不支持：" + "、".join(blockers))
        mobs = tuple(objective for objective in quest.objectives if objective.kind in {"mob", "kill"})
        items = tuple(objective for objective in quest.objectives if objective.kind == "item")
        mob_counts: list[int] = []
        if mobs:
            raw = state.progress
            if not isinstance(raw, str) or not raw.isdecimal():
                return ObjectiveStatus(False, "", (), (), (), (raw,), "击杀进度原文无法解析")
            if len(mobs) == 1:
                mob_counts = [int(raw)]
            elif len(raw) == len(mobs) * 3:
                mob_counts = [int(raw[index : index + 3]) for index in range(0, len(raw), 3)]
            else:
                return ObjectiveStatus(False, "", (), (), (), (raw,), "多目标击杀进度编码暂不能确认")
        inventory = inventory if inventory is not None else (self._inventory_counts() if items else {})
        missing_mobs: list[int] = []
        missing_items: list[tuple[int, int]] = []
        item_counts: list[tuple[int, int, int]] = []
        parts: list[str] = []
        static = self._static_data()
        for objective, current in zip(mobs, mob_counts, strict=True):
            if objective.count is None:
                return ObjectiveStatus(
                    False, "", (), (), (), (state.progress,), f"怪物 {objective.target_id} 目标数量未知"
                )
            name = static.monster_name(objective.target_id) or str(objective.target_id)
            parts.append(f"{name} {current}/{objective.count}")
            if current < objective.count:
                missing_mobs.append(objective.target_id)
        for objective in items:
            current = inventory.get(objective.target_id, 0)
            name = static.item_name(objective.target_id) or str(objective.target_id)
            if objective.count <= 0:
                parts.append(f"{name} 当前 {current}（要求不持有）")
                if current > 0:
                    return ObjectiveStatus(
                        False,
                        "，".join(parts),
                        tuple(missing_mobs),
                        (),
                        tuple(item_counts),
                        (state.progress, current),
                        f"任务要求不持有物品 {objective.target_id}，自动丢弃不支持",
                    )
                item_counts.append((objective.target_id, current, 0))
                continue
            parts.append(f"{name} {current}/{objective.count}")
            item_counts.append((objective.target_id, current, objective.count))
            if current < objective.count:
                missing_items.append((objective.target_id, objective.count))
        return ObjectiveStatus(
            not missing_mobs and not missing_items,
            "，".join(parts) if parts else "对话目标待交付",
            tuple(missing_mobs),
            tuple(missing_items),
            tuple(item_counts),
            (state.progress, *(current for _, current, _ in item_counts)),
        )

    def _plan(self, quest: QuestRecord, state: QuestState) -> QuestStep:
        label = f"{quest.quest_id} {quest.name}"
        if state.state == "completed":
            return QuestStep(None, f"{label}：已完成。")
        if state.state == "unknown":
            return QuestStep(None, f"{label}：状态未知，已停下。")
        if state.state == "not_in_client_records":
            records, records_incomplete = self._quest_records()
            if records_incomplete:
                return QuestStep(None, f"{label}：接取条件无法核验（客户端任务记录不完整）。")
            eligible, reason = self._eligibility(quest, self._character(), records, self._inventory_counts())
            if eligible is False:
                return QuestStep(None, f"{label}：当前不满足任务条件（{reason}）。")
            if eligible is None:
                return QuestStep(None, f"{label}：接取步骤不支持（{reason}）。")
            if quest.start_npc is None:
                return QuestStep(None, f"{label}：接取步骤不支持（原版资料没有可定位的开始 NPC）。")
            return QuestStep("accept")
        inventory = None
        if quest.consumable_item_id is not None:
            count = self._consumable_count(self._data(["inspect", "inventory"]), quest.consumable_item_id)
            if count > 1:
                return QuestStep(None, f"{label}：消费物品数量不是 0 或 1，已停下。")
            inventory = {quest.consumable_item_id: count}
            targets = [objective for objective in quest.objectives if objective.kind == "item" and objective.count == 0]
            if len(quest.objectives) != 1 or len(targets) != 1 or targets[0].target_id != quest.consumable_item_id:
                return QuestStep(None, f"{label}：消费目标不唯一，已停下。")
            if (not quest.completion_unsupported and not quest.completion_info_numbers
                and len(quest.objectives) == 1 and len(targets) == 1 and targets[0].target_id == quest.consumable_item_id
                and count == 1):
                return QuestStep("use")
        status = self._objective_status(quest, state, inventory)
        if status.unsupported is not None:
            return QuestStep(None, f"{label}：当前步骤不支持（{status.unsupported}）。", status)
        if status.complete:
            if quest.end_npc is None:
                return QuestStep(None, f"{label}：交付步骤不支持（原版资料没有可定位的结束 NPC）。", status)
            return QuestStep("turn_in", objectives=status)
        mob_ids = set(status.missing_mobs)
        if status.missing_items:
            if len(quest.referenced_mobs) != 1:
                items = "、".join(f"{item_id} ×{count}" for item_id, count in status.missing_items)
                return QuestStep(
                    None,
                    f"{label}：收集步骤不支持（无法从原版客户端资料唯一确认 {items} 的来源怪物）。",
                    status,
                )
            mob_ids.add(quest.referenced_mobs[0])
        if not mob_ids:
            return QuestStep(None, f"{label}：当前目标缺少可执行的怪物或物品来源。", status)
        unavailable = self._combat_unavailable()
        if unavailable is not None:
            return QuestStep(None, f"{label}：狩猎步骤不支持（{unavailable}）。", status)
        return QuestStep("hunt", objectives=status)

    def _list_message(self) -> str:
        catalog = self._quest_data()
        records, records_incomplete = self._quest_records()
        inventory = self._inventory_counts()
        character = self._character()
        started: list[str] = []
        unknown: list[str] = []
        for quest_id, state in sorted(records.items()):
            if catalog.is_internal_counter(quest_id):
                continue
            quest = catalog.get(quest_id)
            name = quest.name if quest is not None else "原版普通任务资料缺失"
            if state.state == "unknown":
                unknown.append(f"{quest_id} {name}")
                continue
            if state.state != "started":
                continue
            if quest is None:
                started.append(f"{quest_id} {name}（进行中）")
                continue
            status = self._objective_status(quest, state, inventory)
            if status.unsupported is not None:
                started.append(f"{quest_id} {name}（进行中；{status.unsupported}）")
            else:
                started.append(f"{quest_id} {name}（{'待交' if status.complete else '进行中'}；{status.summary}）")
        available: list[str] = []
        if not records_incomplete:
            for quest in catalog.entries():
                if quest.quest_id in records or quest.start_npc is None:
                    continue
                eligible, _ = self._eligibility(quest, character, records, inventory)
                if eligible is True:
                    available.append(f"{quest.quest_id} {quest.name}")
        if records_incomplete:
            unknown.append("客户端任务记录不完整，静态可接任务未列出")
        messages = ["已接任务：" + "；".join(started)] if started else []
        if available:
            messages.append("静态条件可接：" + "；".join(available))
        if unknown:
            messages.append("状态未知、未列出：" + "；".join(unknown))
        return "\n".join(messages) if messages else "当前没有已接任务，也没有可完整核验为可接的任务。"

    def _script_status(self) -> JsonObject:
        return self._data(["script", "status"])

    @staticmethod
    def _script_released(report: JsonObject) -> bool:
        script = report.get("script")
        terminal = {"completed", "cancelled", "failed", "rejected"}
        return script is None or (
            isinstance(script, dict)
            and script.get("status") in terminal
            and script.get("control_released") is True
        )

    @classmethod
    def _released(cls, report: JsonObject) -> bool:
        state = report.get("last_state")
        held_keys = report.get("held_keys")
        scripts = report.get("scripts")
        if isinstance(state, dict):
            if held_keys is None:
                held_keys = state.get("held_keys")
            if scripts is None:
                scripts = state.get("scripts")
        if isinstance(scripts, list):
            terminal = {"completed", "cancelled", "failed", "rejected"}
            for script in scripts:
                if not isinstance(script, dict):
                    return False
                if script.get("status") not in terminal or script.get("control_released") is not True:
                    return False
        return isinstance(held_keys, list) and not held_keys and cls._script_released(report)

    def _cancel_session_and_confirm(self, script_id: str, message: str) -> None:
        try:
            response = self._call(["script", "cancel", "--session", script_id], 10)
        except SupervisorError as error:
            raise SupervisorError(message, uncertain=True, retain_lease=True) from error
        report = response.get("data") if response.get("ok") is True else None
        if not isinstance(report, dict) or not self._script_released(cast(JsonObject, report)):
            raise SupervisorError(message, uncertain=True, retain_lease=True)
        try:
            final = self._script_status()
        except SupervisorError as error:
            raise SupervisorError(message, uncertain=True, retain_lease=True) from error
        if not self._released(final):
            raise SupervisorError(message, uncertain=True, retain_lease=True)

    def _ensure_lua_released(self, request: QuestRequest, step: str) -> None:
        try:
            report = self._script_status()
        except SupervisorError as error:
            raise SupervisorError(
                "Lua 会话状态无法确认，已保留控制租约。", uncertain=True, retain_lease=True
            ) from error
        scripts = report.get("scripts")
        sessions_to_cancel: list[str] = []
        if isinstance(scripts, list):
            for script in scripts:
                if (
                    isinstance(script, dict)
                    and (script.get("status") == "running" or script.get("control_released") is not True)
                    and isinstance(script.get("id"), str)
                ):
                    sessions_to_cancel.append(cast(str, script["id"]))
        current = report.get("script")
        if (
            isinstance(current, dict)
            and (current.get("status") == "running" or current.get("control_released") is not True)
            and isinstance(current.get("id"), str)
        ):
            current_id = cast(str, current["id"])
            if current_id not in sessions_to_cancel:
                sessions_to_cancel.append(current_id)
        for script_id in sessions_to_cancel:
            self._write_fence(request, "processing", step=step + ":cancel:" + script_id)
            try:
                response = self._call(["script", "cancel", "--session", script_id], 10)
            except SupervisorError as error:
                raise SupervisorError(
                    "Lua 取消结果未知，已保留控制租约。", uncertain=True, retain_lease=True
                ) from error
            cancel_report = response.get("data") if response.get("ok") is True else None
            if not isinstance(cancel_report, dict) or not self._script_released(cast(JsonObject, cancel_report)):
                raise SupervisorError("Lua 未确认终止并释放输入，已保留控制租约。", uncertain=True, retain_lease=True)
        try:
            final = self._script_status()
        except SupervisorError as error:
            raise SupervisorError(
                "Lua 最终放键状态无法确认，已保留控制租约。", uncertain=True, retain_lease=True
            ) from error
        if not self._released(final):
            raise SupervisorError("Lua 输入释放状态无法确认，已保留控制租约。", uncertain=True, retain_lease=True)

    def _run_script(
        self, request: QuestRequest, script: str, seconds: int, step: str, *, budget_ms: int = 100
    ) -> tuple[JsonObject, str | None]:
        self._ensure_lua_released(request, step + ":preflight")
        self._write_fence(request, "processing", step=step + ":dispatch")
        try:
            response = self._call(
                [
                    "script",
                    "run",
                    script,
                    "--package-root",
                    "/work/scripts/bot",
                    "--seconds",
                    str(seconds),
                    "--budget-ms",
                    str(budget_ms),
                ],
                seconds + 20,
            )
        except SupervisorError as error:
            try:
                self._ensure_lua_released(request, step + ":result-unknown")
            except SupervisorError as cleanup_error:
                raise cleanup_error from error
            raise
        if response.get("ok") is True:
            report = _dictionary(response.get("data"))
            failure = None
        else:
            error = response.get("error")
            details = error.get("details") if isinstance(error, dict) else None
            report = _dictionary(cast(JsonValue | None, details))
            script_report = report.get("script")
            return_reason = script_report.get("return_reason") if isinstance(script_report, dict) else None
            failure = return_reason if isinstance(return_reason, str) and return_reason else _error_text(response)
        if not self._released(report):
            self._ensure_lua_released(request, step + ":release-unknown")
            raise SupervisorError("Lua 运行结果未确认放键，已停下。", uncertain=True)
        return report, failure

    def _run_hunt(
        self, request: QuestRequest, quest: QuestRecord, state: QuestState, objectives: ObjectiveStatus
    ) -> tuple[QuestState, ObjectiveStatus, str | None]:
        self._ensure_lua_released(request, "hunt:preflight")
        stop_path = self.bot_root / "quest.stop"
        stop_path.unlink(missing_ok=True)

        def request_stop() -> None:
            temporary = stop_path.with_suffix(".tmp")
            try:
                temporary.write_text("stop\n", encoding="utf-8")
                temporary.replace(stop_path)
            except OSError:
                temporary.unlink(missing_ok=True)

        self._write_fence(request, "processing", step="hunt:dispatch")
        try:
            response = self._call(
                [
                    "script",
                    "start",
                    "bot/quest_hunt.lua",
                    "--package-root",
                    "/work/scripts/bot",
                    "--continuous",
                    "--budget-ms",
                    "100",
                ],
                20,
            )
        except SupervisorError as error:
            request_stop()
            try:
                self._ensure_lua_released(request, "hunt:start-unknown")
            except SupervisorError as cleanup_error:
                raise cleanup_error from error
            stop_path.unlink(missing_ok=True)
            raise
        if response.get("ok") is not True:
            error = response.get("error")
            details = error.get("details") if isinstance(error, dict) else None
            report = _dictionary(cast(JsonValue | None, details))
            if not self._released(report):
                request_stop()
                self._ensure_lua_released(request, "hunt:start-failed")
                stop_path.unlink(missing_ok=True)
            script_report = report.get("script")
            return_reason = script_report.get("return_reason") if isinstance(script_report, dict) else None
            return (
                state,
                objectives,
                return_reason if isinstance(return_reason, str) and return_reason else _error_text(response),
            )
        started = _dictionary(response.get("data"))
        script_id = started.get("script_id")
        if not isinstance(script_id, str) or not script_id:
            request_stop()
            self._ensure_lua_released(request, "hunt:missing-session")
            stop_path.unlink(missing_ok=True)
            raise SupervisorError("狩猎脚本会话身份不可用，已停下。", uncertain=True)

        cleanup_attempted = False

        def stop_hunt(step: str) -> None:
            nonlocal cleanup_attempted
            cleanup_attempted = True
            release_confirmed = False
            request_stop()
            try:
                if stop_path.exists():
                    for _ in range(30):
                        self.sleep(1)
                        try:
                            report = self._script_status()
                        except SupervisorError:
                            break
                        scripts = report.get("scripts")
                        current = report.get("script")
                        running = (
                            isinstance(current, dict)
                            and current.get("id") == script_id
                            and current.get("status") == "running"
                        )
                        if isinstance(scripts, list):
                            running = running or any(
                                isinstance(script, dict)
                                and script.get("id") == script_id
                                and script.get("status") == "running"
                                for script in scripts
                            )
                        if not running:
                            if not self._released(report):
                                break
                            release_confirmed = True
                            return
                self._write_fence(request, "processing", step=step + ":cancel:" + script_id)
                try:
                    cancelled = self._call(["script", "cancel", "--session", script_id], 10)
                except SupervisorError as error:
                    raise SupervisorError(
                        "狩猎脚本取消结果未知，已保留控制租约。", uncertain=True, retain_lease=True
                    ) from error
                cancel_report = cancelled.get("data") if cancelled.get("ok") is True else None
                if not isinstance(cancel_report, dict) or not self._script_released(cast(JsonObject, cancel_report)):
                    raise SupervisorError(
                        "狩猎脚本未确认终止并释放输入，已保留控制租约。",
                        uncertain=True,
                        retain_lease=True,
                    )
                try:
                    released = self._released(self._script_status())
                except SupervisorError as error:
                    raise SupervisorError(
                        "狩猎脚本终止后的放键状态未知，已保留控制租约。",
                        uncertain=True,
                        retain_lease=True,
                    ) from error
                if not released:
                    raise SupervisorError(
                        "狩猎脚本终止后的放键状态未知，已保留控制租约。",
                        uncertain=True,
                        retain_lease=True,
                    )
                release_confirmed = True
            finally:
                if release_confirmed:
                    stop_path.unlink(missing_ok=True)

        observed = state
        current_objectives = objectives
        last_progress = objectives.progress_token
        unchanged = 0
        polls_per_second = 4
        try:
            for _ in range(HUNT_SECONDS * polls_per_second):
                self.sleep(1 / polls_per_second)
                try:
                    observed = self._inspect_quest(quest)
                    if observed.state == "started":
                        current_objectives = self._objective_status(quest, observed)
                except SupervisorError as error:
                    raise SupervisorError("狩猎中的任务状态无法确认，未重放。", uncertain=True) from error
                report = self._script_status()
                scripts = report.get("scripts")
                current = report.get("script")
                script_report = current if isinstance(current, dict) and current.get("id") == script_id else None
                if script_report is None and isinstance(scripts, list):
                    script_report = next(
                        (script for script in scripts if isinstance(script, dict) and script.get("id") == script_id),
                        None,
                    )
                if not isinstance(script_report, dict):
                    raise SupervisorError("狩猎脚本状态无法确认，未重放。", uncertain=True)
                if script_report.get("status") != "running":
                    if not self._released(report):
                        raise SupervisorError("狩猎脚本结束后的放键状态未知，已停下。", uncertain=True)
                    return_reason = script_report.get("return_reason")
                    failure = return_reason if isinstance(return_reason, str) and return_reason else None
                    return observed, current_objectives, failure if script_report.get("status") == "failed" else None
                if observed.state == "completed" or current_objectives.complete:
                    stop_hunt("hunt:objective-complete")
                    return observed, current_objectives, None
                if observed.state != "started" or current_objectives.unsupported is not None:
                    stop_hunt("hunt:state-changed")
                    return observed, current_objectives, None
                if current_objectives.progress_token == last_progress:
                    unchanged += 1
                else:
                    unchanged = 0
                    last_progress = current_objectives.progress_token
                if unchanged >= 60 * polls_per_second:
                    stop_hunt("hunt:no-progress")
                    return observed, current_objectives, None
            stop_hunt("hunt:time-limit")
            return observed, current_objectives, "time_limit"
        except SupervisorError as error:
            if not cleanup_attempted:
                try:
                    stop_hunt("hunt:status-unknown")
                except SupervisorError as cleanup_error:
                    raise cleanup_error from error
            raise

    def _current_map(self) -> int:
        data = self._data(["inspect", "character"])
        map_id = data.get("map_id")
        if not isinstance(map_id, int) or map_id <= 0:
            raise SupervisorError("当前地图无法确认，已停下。")
        return map_id

    def _write_route(
        self,
        start: int,
        goal: int,
        route: JsonObject,
        path: Path | None = None,
    ) -> None:
        legs = route.get("legs")
        if route.get("status") != "ok" or not isinstance(legs, list):
            raise SupervisorError("当前地图到任务地图没有可用普通门户路线。")
        waypoints: list[JsonObject] = []
        for leg in legs:
            if not isinstance(leg, dict):
                raise SupervisorError("任务路线包含无效路径段。")
            portal_at = leg.get("portal_at")
            if (
                not isinstance(portal_at, list)
                or not portal_at
                or not isinstance(portal_at[0], list)
                or len(portal_at[0]) != 2
                or not all(isinstance(value, (int, float)) for value in portal_at[0])
                or not isinstance(leg.get("from"), int)
                or not isinstance(leg.get("portal"), str)
            ):
                raise SupervisorError("任务路线缺少可核对的门户坐标。")
            x, y = portal_at[0]
            waypoints.append({"map": leg["from"], "portal": leg["portal"], "x": x, "y": y})
        if start != goal and not waypoints:
            raise SupervisorError("任务路线为空，未开始移动。")
        path = path or self.bot_root / "supervisor/route.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        temporary.write_text(
            json.dumps({"from": start, "goal": goal, "legs": waypoints}, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        temporary.replace(path)

    @staticmethod
    def _dialog_closed(dialog: JsonObject) -> bool:
        return dialog.get("dialog_open") is False or (
            dialog.get("dialog_open") is None
            and dialog.get("script_dialog_open") is False
            and dialog.get("focused_talk_dialog_open") is False
            and dialog.get("registered_talk_dialog_open") is False
            and dialog.get("registered_talk_count") == 0
        )

    def _close_quest_guide(self, request: QuestRequest, step: str) -> bool:
        dialog = self._data(["dialog", "read"])
        if not (
            dialog.get("dialog_open") is True
            and dialog.get("focused_talk_dialog_open") is True
            and dialog.get("registered_talk_dialog_open") is True
            and dialog.get("registered_talk_count") == 1
            and dialog.get("npc_id") == 9000066
            and dialog.get("dialog_type") == 0
            and dialog.get("lines") == ["你需要前往相应的地图收集进度，去寻找踪迹吧！"]
            and dialog.get("choices") == []
        ):
            return False
        self._ensure_lua_released(request, step + ":preflight")
        self._write_fence(request, "processing", step=step + ":dispatch")
        if self._call(["dialog", "advance", "--seconds", "5"], 10).get("ok") is not True:
            raise SupervisorError("任务引导窗口关闭结果未知，未重放。", uncertain=True)
        if not self._dialog_closed(self._data(["dialog", "read"])):
            raise SupervisorError("任务引导窗口关闭无法确认，未重放。", uncertain=True)
        return True

    def _navigate(self, request: QuestRequest, goal: int, step: str) -> None:
        guide_closed = self._close_quest_guide(request, step + ":guide-close")
        while True:
            start = self._current_map()
            if start == goal:
                return
            self._ensure_lua_released(request, step + ":route-preflight")
            route_goal = goal
            if goal == HANS_MAP and start != HANS_MAP:
                if start == HANS_TOWN_MAP:
                    route = {
                        "status": "ok",
                        "legs": [
                            {
                                "from": HANS_TOWN_MAP,
                                "portal": HANS_ENTRY_PORTAL,
                                "portal_at": [[HANS_ENTRY_X, HANS_ENTRY_Y]],
                            }
                        ],
                    }
                else:
                    route_goal = HANS_TOWN_MAP
                    route = self._data(["world-map", "route", str(start), str(route_goal)], 20)
            else:
                route = self._data(["world-map", "route", str(start), str(route_goal)], 20)
            self._write_route(start, route_goal, route)
            _, failure = self._run_script(request, "bot/supervisor_travel.lua", 240, step + ":travel", budget_ms=750)
            if failure is not None:
                if not guide_closed and self._close_quest_guide(request, step + ":guide-close"):
                    guide_closed = True
                    continue
                raise SupervisorError("导航脚本失败，已停下：" + failure)
            try:
                current = self._current_map()
            except SupervisorError as error:
                raise SupervisorError("导航后的地图状态无法确认，未重放。", uncertain=True) from error
            if current != route_goal:
                raise SupervisorError("导航结束但未到任务地图，已停下。")
            if current != goal:
                continue
            return

    def _select_map(self, candidates: tuple[int, ...], hints: tuple[int, ...] = ()) -> int | None:
        if not candidates:
            return None
        hint_set = set(hints)
        hint_matches = tuple(candidate for candidate in candidates if candidate in hint_set)
        eligible = hint_matches or candidates
        start = self._current_map()
        if start in eligible:
            return start
        scored: list[tuple[int, int]] = []
        for goal in eligible:
            route_goal = HANS_TOWN_MAP if goal == HANS_MAP else goal
            route = self._data(["world-map", "route", str(start), str(route_goal)], 20)
            legs = route.get("legs")
            if route.get("status") == "ok" and isinstance(legs, list):
                scored.append((len(legs) + (1 if goal == HANS_MAP else 0), goal))
        return min(scored)[1] if scored else None

    def _write_quest_conf(
        self, quest: QuestRecord, mob_ids: tuple[int, ...], item_targets: tuple[tuple[int, int], ...]
    ) -> None:
        lines = [
            f"quest_id={quest.quest_id}",
            f"mob_ids={','.join(str(mob_id) for mob_id in mob_ids)}",
            "count=1",
            f"seconds={HUNT_SECONDS}",
            "external_state=1",
        ]
        if item_targets:
            lines.append("item_targets=" + ",".join(f"{item_id}:{count}" for item_id, count in item_targets))
        path = self.bot_root / "quest.conf"
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        temporary.write_text("\n".join(lines) + "\n", encoding="utf-8")
        temporary.replace(path)

    def _write_quest_target(self, plan: InteractionPlan, *, timeout_seconds: int | None = None) -> None:
        lines = [f"map_id={plan.map_id}", f"npc_id={plan.npc_id}"]
        if timeout_seconds is not None:
            lines.append(f"timeout_seconds={timeout_seconds}")
        path = self.bot_root / "quest_target.conf"
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        temporary.write_text("\n".join(lines) + "\n", encoding="utf-8")
        temporary.replace(path)

    def _approach_advancement_npc(self, request: QuestRequest, map_id: int, npc: str, step: str) -> None:
        self._navigate(request, map_id, step + ":navigate")
        self._write_quest_target(
            InteractionPlan(map_id=map_id, npc_id=int(npc), selectors=()),
            timeout_seconds=ADVANCEMENT_APPROACH_SECONDS,
        )
        _, failure = self._run_script(
            request,
            "bot/quest_approach.lua",
            ADVANCEMENT_APPROACH_SECONDS + 5,
            step + ":approach",
            budget_ms=750,
        )
        if failure is not None:
            raise SupervisorError("转职 NPC 接近失败，已停下：" + failure)

    def _open_advancement_dialog(self, request: QuestRequest, npc: str, step: str) -> JsonObject:
        self._ensure_lua_released(request, step + ":preflight")
        self._write_fence(request, "processing", step=step + ":talk-dispatch")
        try:
            response = self._call(["talk", npc], 15)
        except SupervisorError as error:
            raise SupervisorError("转职 NPC 对话结果未知，未重放。", uncertain=True, retain_lease=True) from error
        dialog = self._data(["dialog", "read"])
        if response.get("ok") is not True and not (
            npc == "1032001" and dialog.get("dialog_open") is True and dialog.get("npc_id") in {1032001, 9010000}
        ):
            raise SupervisorError("转职 NPC 对话结果未知，未重放。", uncertain=True, retain_lease=True)
        if npc == "1032001" and dialog.get("npc_id") == 9010000:
            raise SupervisorError("汉斯存在待处理的任务代理页面，转职已停下。")
        if dialog.get("dialog_open") is not True or dialog.get("npc_id") != int(npc):
            raise SupervisorError("转职 NPC 页面与已验证身份不符，已停下。")
        return dialog

    def _run_advancement_hunt(self, request: QuestRequest, handover: AdvancementHandover, target_job: int) -> None:
        config = self._advancement_template()
        if config not in ADVANCEMENT_ROUTES or self._advancement_target(handover.from_job, config) != target_job:
            raise SupervisorError("转职期间技能路线发生变化，已停下。")
        configured = self._bot_config()
        attack_skill = (
            int(configured.get("attack_skill_id", "0")) if configured.get("attack_skill_id", "0").isdigit() else 0
        )
        if attack_skill not in {2001004, 2001005} or self._advancement_skills().get(attack_skill, 0) <= 0:
            raise SupervisorError("没有已学会的法师职业攻击技能，转职考试已停下。")
        quest_path = self.bot_root / "quest.conf"
        temporary = quest_path.with_suffix(".tmp")
        temporary.write_text(
            "quest_id=100007\n"
            f"mob_ids={','.join(str(mob_id) for mob_id in MAGE_EXAM_MOBS)}\n"
            "count=30\nseconds=600\nexternal_state=1\n",
            encoding="utf-8",
        )
        temporary.replace(quest_path)
        stop_path = self.bot_root / "quest.stop"
        stop_path.unlink(missing_ok=True)
        self._write_advancement_state(
            handover,
            request,
            "processing",
            "exam:hunt",
            target_job=target_job,
            extra={"marbles": self._inventory_count(MAGE_MARBLE)},
        )
        self._write_fence(request, "processing", step="advancement:exam:hunt:start")
        try:
            response = self._call(
                [
                    "script",
                    "start",
                    "bot/quest_hunt.lua",
                    "--package-root",
                    "/work/scripts/bot",
                    "--continuous",
                    "--budget-ms",
                    "100",
                ],
                15,
            )
        except SupervisorError as error:
            raise SupervisorError(
                "转职考试狩猎脚本启动结果未知，未重放。", uncertain=True, retain_lease=True
            ) from error
        data = response.get("data") if response.get("ok") is True else None
        script_id = data.get("script_id") if isinstance(data, dict) else None
        if not isinstance(script_id, str) or not script_id:
            raise SupervisorError("转职考试狩猎脚本启动结果未知，未重放。", uncertain=True, retain_lease=True)
        deadline = time.monotonic() + 600
        try:
            while time.monotonic() < deadline:
                marbles = self._inventory_count(MAGE_MARBLE)
                if marbles >= 30:
                    stop_path.write_text("stop\n", encoding="utf-8")
                    break
                report = self._script_status()
                scripts = report.get("scripts")
                matching = [
                    script for script in scripts or [] if isinstance(script, dict) and script.get("id") == script_id
                ]
                if len(matching) != 1 or matching[0].get("status") != "running":
                    raise SupervisorError("转职考试狩猎提前结束，已停下。")
                self.sleep(0.5)
            else:
                raise SupervisorError("转职考试十分钟内未收集到 30 个黑珠，已停下。")
        finally:
            try:
                report = self._script_status()
            except SupervisorError:
                self._cancel_session_and_confirm(script_id, "转职考试狩猎未确认放键。")
            else:
                scripts = report.get("scripts")
                matching = [
                    script for script in scripts or [] if isinstance(script, dict) and script.get("id") == script_id
                ]
                if len(matching) != 1 or (
                    matching[0].get("status") == "running" or matching[0].get("control_released") is not True
                ):
                    self._cancel_session_and_confirm(script_id, "转职考试狩猎未确认放键。")
                elif not self._released(report):
                    raise SupervisorError("转职考试狩猎后的全局放键无法确认。", uncertain=True, retain_lease=True)
        if self._inventory_count(MAGE_MARBLE) < 30:
            raise SupervisorError("转职考试黑珠数量未达到 30，已停下。")

    def _interaction(self, request: QuestRequest, quest: QuestRecord, phase: str) -> QuestState:
        npc_id = quest.start_npc if phase == "accept" else quest.end_npc
        if npc_id is None:
            raise SupervisorError(f"{phase} 步骤没有可定位 NPC。")
        target_map = self._select_map(self._static_data().maps_with_npc(npc_id), quest.referenced_maps)
        if target_map is None:
            action = "接取" if phase == "accept" else "交付"
            raise SupervisorError(f"{quest.quest_id} {quest.name}：{action}步骤不支持（无法定位可达 NPC {npc_id}）。")
        selectors = (
            (quest.name, quest.name + " (开始)", quest.name + "(开始)")
            if phase == "accept"
            else (
                quest.name + " (可完成)",
                quest.name + "(可完成)",
                quest.name + " (完成)",
                quest.name + "(完成)",
            )
        )
        plan = InteractionPlan(target_map, npc_id, selectors, quest.accept_choice if phase == "accept" else None)
        self._ensure_lua_released(request, phase + ":stop")
        self._navigate(request, plan.map_id, phase + ":navigate")
        self._write_quest_target(plan)
        _, approach_failure = self._run_script(
            request, "bot/quest_approach.lua", 35, phase + ":approach", budget_ms=750
        )
        if approach_failure is not None:
            raise SupervisorError("任务 NPC 接近失败，已停下：" + approach_failure)

        def dispatch(arguments: list[str], name: str, timeout: float = 15) -> None:
            self._ensure_lua_released(request, phase + ":" + name + ":preflight")
            self._write_fence(request, "processing", step=phase + ":" + name + ":dispatch")
            if self._call(arguments, timeout).get("ok") is not True:
                raise SupervisorError("NPC 操作结果未知，未重放。", uncertain=True)

        dispatch(["talk", str(plan.npc_id)], "talk")
        dialog = self._data(["dialog", "read"])
        choices = dialog.get("choices")
        if not isinstance(choices, list):
            raise SupervisorError("NPC 任务选项无法确认，未重放。", uncertain=True)

        def matching(selectors_to_match: tuple[str, ...]) -> list[str]:
            available = {str(choice.get("text", "")).strip() for choice in choices if isinstance(choice, dict)}
            return list(dict.fromkeys(selector for selector in selectors_to_match if selector in available))

        task_matches = matching(plan.selectors)
        if len(task_matches) == 1:
            dispatch(["dialog", "select", task_matches[0]], "select-task")
            dialog = self._data(["dialog", "read"])
            choices = dialog.get("choices")
            if not isinstance(choices, list):
                raise SupervisorError("NPC 任务确认选项无法确认，未重放。", uncertain=True)
        elif len(task_matches) > 1:
            raise SupervisorError("NPC 页面出现多个同名任务选项，已停下。")
        else:
            direct_confirmation = [] if plan.confirmation_selector is None else matching((plan.confirmation_selector,))
            if len(direct_confirmation) != 1:
                if choices:
                    raise SupervisorError("NPC 页面没有精确任务选项，已停下。")
                raise SupervisorError("NPC 初始页面没有任务特异性证据，当前交互步骤不支持。")

        observed: QuestState | None = None
        if plan.confirmation_selector is not None:
            confirmation = matching((plan.confirmation_selector,))
            if not confirmation and not choices:
                dispatch(["dialog", "advance", "--seconds", "10"], "advance-to-confirmation")
                dialog = self._data(["dialog", "read"])
                choices = dialog.get("choices")
                if not isinstance(choices, list):
                    raise SupervisorError("NPC 任务确认选项无法确认，未重放。", uncertain=True)
                confirmation = matching((plan.confirmation_selector,))
                if dialog.get("dialog_open") is not True:
                    observed = self._inspect_quest(quest)
                    if observed.state != "started":
                        raise SupervisorError("NPC 操作后的任务状态无法确认，未重放。", uncertain=True)
            if observed is None:
                if len(confirmation) != 1:
                    raise SupervisorError("NPC 接取确认选项无法唯一确认，已停下。")
                dispatch(["dialog", "select", confirmation[0]], "select-confirmation")
        elif choices:
            raise SupervisorError("NPC 页面仍有未解析选项，当前交互步骤不支持。")
        if observed is None:
            dispatch(["dialog", "advance", "--accept", "--seconds", "10"], "advance")
            observed = self._inspect_quest(quest)
        confirmed = observed.state == "started" if phase == "accept" else observed.state == "completed"
        if not confirmed:
            raise SupervisorError("NPC 操作后的任务状态无法确认，未重放。", uncertain=True)
        dialog = self._data(["dialog", "read"])
        if dialog.get("dialog_open") is True:
            self._data(["dialog", "end"])
            dialog = self._data(["dialog", "read"])
        if not self._dialog_closed(dialog):
            raise SupervisorError("NPC 窗口关闭无法确认，未重放。", uncertain=True)
        movement_report, movement_failure = self._run_script(
            request, "bot/movement_probe.lua", 5, phase + ":movement-probe"
        )
        movement_script = movement_report.get("script")
        movement_reason = movement_script.get("return_reason") if isinstance(movement_script, dict) else None
        if movement_failure is not None or movement_reason != "movement_confirmed":
            raise SupervisorError("NPC 操作后实际移动未确认，未恢复自动任务。", uncertain=True)
        return observed

    def _consumable_quest_state(self, quest: QuestRecord, request: QuestRequest, instance: str, generation: int) -> QuestState:
        data = self._data(["inspect", "quests", str(quest.quest_id)])
        client = _dictionary(data.get("client"))
        records = data.get("quests")
        if (data.get("instance_id") != instance or data.get("scene_generation") != generation
            or client.get("run_id") != request.run_id or client.get("instance_id") != instance
            or data.get("unavailable") != [] or not isinstance(records, list) or len(records) != 1
            or not isinstance(records[0], dict) or records[0].get("quest_id") != quest.quest_id
            or records[0].get("state") != "started"):
            raise SupervisorError("消费任务状态或身份无法确认。", uncertain=True)
        return QuestState("started", cast(str | None, records[0].get("progress")))

    @staticmethod
    def _consumable_count(inventory: JsonObject, item_id: int) -> int:
        items, capacities = inventory.get("items"), inventory.get("capacities")
        if (inventory.get("native_values_valid") is not True or inventory.get("checksums_valid") is not True
            or inventory.get("unavailable") != [] or not isinstance(items, list) or not isinstance(capacities, dict)
            or type(capacities.get("2")) is not int or capacities["2"] <= 0):
            raise SupervisorError("消费栏数据不可信。", uncertain=True)
        slots: set[int] = set()
        total = 0
        for item in items:
            if not isinstance(item, dict) or type(item.get("inventory_type")) is not int or not 1 <= item["inventory_type"] <= 5:
                raise SupervisorError("消费栏数据不可信。", uncertain=True)
            if item["inventory_type"] != 2:
                continue
            slot, current_id, quantity = item.get("slot"), item.get("item_id"), item.get("quantity")
            if (type(slot) is not int or not 1 <= slot <= capacities["2"] or slot in slots
                or type(current_id) is not int or current_id <= 0 or type(quantity) is not int or quantity <= 0):
                raise SupervisorError("消费栏数据不可信。", uncertain=True)
            slots.add(slot)
            if current_id == item_id:
                total += quantity
        return total

    def _save_consumable_fence(self, path: Path, status: str, character_id: int, quest_id: int, item_id: int, request: QuestRequest) -> None:
        temporary = path.with_suffix(".tmp")
        with temporary.open("w", encoding="utf-8") as stream:
            json.dump({"status": status, "character_id": character_id, "quest_id": quest_id, "item_id": item_id,
                       "request_id": request.request_id, "sender": request.sender}, stream)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(path)
        directory_fd = os.open(self.fences, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)

    def _run_quest(self, request: QuestRequest, quest: QuestRecord, state: QuestState) -> str:
        label = f"{quest.quest_id} {quest.name}"
        retry_rejected = False
        if quest.consumable_item_id is not None:
            character_id = self._character().get("id")
            if type(character_id) is not int or character_id <= 0:
                raise SupervisorError("消费记录的角色身份无法确认。", uncertain=True)
            fence = self.fences / f"consumable-{character_id}-{quest.quest_id}-{quest.consumable_item_id}.json"
            if fence.exists():
                try:
                    saved = json.loads(fence.read_text(encoding="utf-8"))
                except (OSError, ValueError, UnicodeError) as error:
                    raise SupervisorError("消费记录不可读，已停下。", uncertain=True) from error
                if (not isinstance(saved, dict) or saved.get("character_id") != character_id
                    or saved.get("quest_id") != quest.quest_id or saved.get("item_id") != quest.consumable_item_id):
                    raise SupervisorError("消费记录身份不符，禁止继续任务。", uncertain=True)
                if saved.get("status") == "rejected":
                    if (not isinstance(saved.get("request_id"), str) or not isinstance(saved.get("sender"), str)
                        or (saved["request_id"], saved["sender"]) == (request.request_id, request.sender)):
                        raise SupervisorError("上次消费未派发，请使用新请求。")
                    retry_rejected = True
                elif saved.get("status") != "confirmed":
                    raise SupervisorError("消费结果未知，禁止继续任务。", uncertain=True)
        for _ in range(8):
            plan = self._plan(quest, state)
            if plan.message is not None:
                return plan.message
            if plan.kind == "use":
                item_id = quest.consumable_item_id
                character_data = self._data(["inspect", "character"])
                character = _dictionary(character_data.get("character"))
                expected_character_id = character_id
                character_id, map_id = character.get("id"), character_data.get("map_id")
                inventory = self._data(["inspect", "inventory"])
                client = _dictionary(inventory.get("client"))
                instance, generation = inventory.get("instance_id"), inventory.get("scene_generation")
                items = inventory.get("items")
                if (character_data.get("native_values_valid") is not True or character_data.get("map_checksum_valid") is not True
                    or character_data.get("character_checksum_valid") is not True or character_data.get("unavailable") != []
                    or type(character_id) is not int or character_id <= 0 or character_id != expected_character_id or type(map_id) is not int or map_id <= 0
                    or not isinstance(instance, str) or not instance or type(generation) is not int
                    or client.get("run_id") != request.run_id or client.get("instance_id") != instance
                    or character_data.get("instance_id") != instance or character_data.get("scene_generation") != generation
                    or _dictionary(character_data.get("client")).get("run_id") != request.run_id
                    or self._consumable_count(inventory, cast(int, item_id)) != 1
                    or self._consumable_quest_state(quest, request, instance, generation).state != "started"):
                    raise SupervisorError("消费前身份、任务或背包无法确认，已停下。", uncertain=True)
                self.fences.mkdir(parents=True, exist_ok=True)
                fence = self.fences / f"consumable-{character_id}-{quest.quest_id}-{item_id}.json"
                try:
                    if retry_rejected:
                        self._save_consumable_fence(fence, "pending", character_id, quest.quest_id, cast(int, item_id), request)
                    else:
                        with fence.open("x", encoding="utf-8") as stream:
                            json.dump({"status": "pending", "character_id": character_id, "quest_id": quest.quest_id, "item_id": item_id}, stream)
                            stream.flush()
                            os.fsync(stream.fileno())
                        directory_fd = os.open(self.fences, os.O_RDONLY | os.O_DIRECTORY)
                        try:
                            os.fsync(directory_fd)
                        finally:
                            os.close(directory_fd)
                except FileExistsError as error:
                    raise SupervisorError("已有消费防重放记录，未再次派发。", uncertain=True) from error
                config = self.root / "consumable.conf"
                config.write_text(f"item_id={item_id}\ncharacter_id={character_id}\nmap_id={map_id}\ninstance_id={instance}\nscene_generation={generation}\n", encoding="utf-8")
                try:
                    report, failure = self._run_script(request, "bot/quest_consumable.lua", 10, "use")
                    script = _dictionary(report.get("script"))
                    released_session = (isinstance(script.get("id"), str) and bool(script["id"])
                                        and script.get("control_released") is True)
                    if (failure in {"invalid_config", "identity_mismatch", "inventory_unknown", "inventory_quantity_not_one", "draft_rejected"}
                        and released_session and script.get("status") == "failed" and script.get("return_reason") == failure):
                        self._save_consumable_fence(fence, "rejected", character_id, quest.quest_id, cast(int, item_id), request)
                        return f"{label}：消费未派发，已停下（{failure}）。"
                    after = self._data(["inspect", "inventory"])
                    after_client = _dictionary(after.get("client"))
                    after_items = after.get("items")
                    if (failure is not None or not released_session or script.get("status") != "completed"
                        or script.get("return_reason") != "dispatched"
                        or after.get("instance_id") != instance or after.get("scene_generation") != generation
                        or after_client.get("run_id") != request.run_id or after_client.get("instance_id") != instance
                        or self._consumable_count(after, cast(int, item_id)) != 0):
                        raise SupervisorError("消费结果无法确认，未重放。", uncertain=True)
                    final_character = self._data(["inspect", "character"])
                    final_client = _dictionary(final_character.get("client"))
                    if (final_character.get("native_values_valid") is not True or final_character.get("map_checksum_valid") is not True
                        or final_character.get("character_checksum_valid") is not True or final_character.get("unavailable") != []
                        or _dictionary(final_character.get("character")).get("id") != character_id
                        or final_character.get("map_id") != map_id or final_character.get("instance_id") != instance
                        or final_character.get("scene_generation") != generation
                        or final_client.get("run_id") != request.run_id or final_client.get("instance_id") != instance):
                        raise SupervisorError("消费后角色身份无法确认。", uncertain=True)
                    state = self._consumable_quest_state(quest, request, instance, generation)
                    if state.state != "started":
                        raise SupervisorError("消费后任务状态无法确认。", uncertain=True)
                    self._save_consumable_fence(fence, "confirmed", character_id, quest.quest_id, cast(int, item_id), request)
                except SupervisorError as error:
                    raise SupervisorError("消费结果未知，未重放。", uncertain=True, retain_lease=error.retain_lease) from error
                except (OSError, ValueError, TypeError) as error:
                    raise SupervisorError("消费结果未知，未重放。", uncertain=True) from error
                continue
            if plan.kind in {"accept", "turn_in"}:
                state = self._interaction(request, quest, cast(str, plan.kind))
                continue
            if plan.kind != "hunt" or plan.objectives is None:
                return f"{label}：当前步骤无法规划，已停下。"

            objectives = plan.objectives
            mob_ids = set(objectives.missing_mobs)
            if objectives.missing_items:
                mob_ids.update(quest.referenced_mobs)
            candidate_scores: dict[int, int] = {}
            static = self._static_data()
            for mob_id in mob_ids:
                for map_id in static.maps_with_monster(mob_id):
                    candidate_scores[map_id] = candidate_scores.get(map_id, 0) + 1
            ordered_maps = tuple(
                map_id for map_id, _ in sorted(candidate_scores.items(), key=lambda entry: (-entry[1], entry[0]))
            )
            target_map = self._select_map(ordered_maps, quest.referenced_maps)
            if target_map is None:
                return f"{label}：狩猎步骤不支持（无法定位可达的目标怪物地图）。"
            self._write_fence(request, "processing", step="hunt:stop")
            self._ensure_lua_released(request, "hunt:stop")
            self._navigate(request, target_map, "hunt:navigate")
            self._write_quest_conf(quest, tuple(sorted(mob_ids)), objectives.missing_items)
            try:
                observed = self._inspect_quest(quest)
            except SupervisorError as error:
                raise SupervisorError("狩猎前的任务状态无法确认，未重放。", uncertain=True) from error
            if observed.state == "completed":
                state = observed
                continue
            if observed.state != "started":
                raise SupervisorError("狩猎前的任务状态无法确认，未重放。", uncertain=True)
            observed_objectives = self._objective_status(quest, observed)
            if observed_objectives.complete:
                state = observed
                continue
            observed, observed_objectives, failure = self._run_hunt(request, quest, observed, observed_objectives)
            safety_note = ""
            if failure in {"low_supply_hp", "low_supply_mp", "skill_mp_unavailable"}:
                safety_report, safety_failure = self._run_script(request, "bot/safe_spot.lua", 30, "hunt:safe-spot")
                safety_script = safety_report.get("script")
                safety_reason = safety_script.get("return_reason") if isinstance(safety_script, dict) else None
                safety_note = (
                    "；安全停点已确认"
                    if safety_failure is None and safety_reason in {"already_safe", "arrived_safe"}
                    else "；安全停点未确认"
                )
            if observed.state == "completed" or observed_objectives.complete:
                state = observed
                continue
            if failure is not None and failure.startswith("combat_action_"):
                return f"{label}：狩猎步骤不支持（{failure}）。"
            if observed.state == "started":
                suffix = f"，狩猎已停下（{failure}）" if failure else "，狩猎已停下"
                return f"{label}：进行中；{observed_objectives.summary}{suffix}{safety_note}。"
            return f"{label}：狩猎后状态未知，已停下。"
        return f"{label}：连续步骤超过安全上限，已停下。"

    def _run_mage_second_job(self, request: QuestRequest, handover: AdvancementHandover, target_job: int) -> None:
        def dispatch(arguments: list[str], step: str, *, timeout: float = 15) -> JsonObject:
            self._ensure_lua_released(request, step + ":preflight")
            self._write_fence(request, "processing", step=step + ":dispatch")
            try:
                response = self._call(arguments, timeout)
            except SupervisorError as error:
                raise SupervisorError("转职对话结果未知，未重放。", uncertain=True, retain_lease=True) from error
            if response.get("ok") is not True:
                raise SupervisorError("转职对话结果未知，未重放。", uncertain=True, retain_lease=True)
            return _dictionary(response.get("data"))

        proof = self._inventory_count(MAGE_PROOF)
        letter = self._inventory_count(MAGE_LETTER)
        map_id, character = self._advancement_character()
        self._assert_advancement_identity(character, handover, (200, target_job))
        if character["job"] == target_job:
            return
        if proof == 0 and map_id != MAGE_EXAM_MAP and letter == 0:
            self._write_advancement_state(handover, request, "processing", "letter:navigate", target_job=target_job)
            self._approach_advancement_npc(request, HANS_MAP, "1032001", "advancement:letter")
            _, character = self._advancement_character()
            self._assert_advancement_identity(character, handover, (200,))
            dialog = self._open_advancement_dialog(request, "1032001", "advancement:letter")
            if dialog.get("dialog_type") not in {0, None} or dialog.get("choices") not in ([], None):
                raise SupervisorError("汉斯发信页面与已验证流程不符，已停下。")
            dispatch(["dialog", "advance", "--seconds", "10"], "advancement:letter:advance")
            if self._inventory_count(MAGE_LETTER) != 1:
                raise SupervisorError("汉斯信件发放无法确认，未重放。", uncertain=True, retain_lease=True)
            letter = 1

        map_id, character = self._advancement_character()
        self._assert_advancement_identity(character, handover, (200,))
        if proof == 0 and map_id != MAGE_EXAM_MAP:
            if letter != 1:
                raise SupervisorError("进入法师二转考场所需信件无法确认，已停下。")
            self._write_advancement_state(handover, request, "processing", "exam:entry", target_job=target_job)
            self._approach_advancement_npc(request, MAGE_INSTRUCTOR_MAP, MAGE_INSTRUCTOR, "advancement:exam-entry")
            _, character = self._advancement_character()
            self._assert_advancement_identity(character, handover, (200,))
            dialog = self._open_advancement_dialog(request, MAGE_INSTRUCTOR, "advancement:exam-entry")
            entry = dispatch(
                ["dialog", "advance", "--accept", "--seconds", "12"],
                "advancement:exam-entry:advance",
                timeout=20,
            )
            if entry.get("status") not in {"closed", "budget_reached"}:
                raise SupervisorError("法师二转考场确认页没有完整推进，已停下。")
            map_id, character = self._advancement_character()
            self._assert_advancement_identity(character, handover, (200,))
            if map_id != MAGE_EXAM_MAP:
                if self._inventory_count(MAGE_LETTER) == 0:
                    self._approach_advancement_npc(
                        request, MAGE_INSTRUCTOR_MAP, MAGE_INSTRUCTOR, "advancement:exam-reentry"
                    )
                    self._open_advancement_dialog(request, MAGE_INSTRUCTOR, "advancement:exam-reentry")
                    reentry = dispatch(
                        ["dialog", "advance", "--accept", "--seconds", "8"],
                        "advancement:exam-reentry:advance",
                    )
                    if reentry.get("status") not in {"closed", "budget_reached"}:
                        raise SupervisorError("法师二转考场重新进入页面没有完整推进，已停下。")
                    map_id, character = self._advancement_character()
            self._assert_advancement_identity(character, handover, (200,))
            if map_id != MAGE_EXAM_MAP:
                raise SupervisorError("法师二转考场传送无法确认，未重放。", uncertain=True, retain_lease=True)

        if proof == 0:
            marbles = self._inventory_count(MAGE_MARBLE)
            if marbles < 30:
                self._run_advancement_hunt(request, handover, target_job)
            _, character = self._advancement_character()
            self._assert_advancement_identity(character, handover, (200,))
            self._write_advancement_state(
                handover,
                request,
                "processing",
                "exam:turn-in",
                target_job=target_job,
                extra={"marbles": self._inventory_count(MAGE_MARBLE)},
            )
            self._approach_advancement_npc(request, MAGE_EXAM_MAP, MAGE_EXAM_INSTRUCTOR, "advancement:exam-turn-in")
            _, character = self._advancement_character()
            self._assert_advancement_identity(character, handover, (200,))
            dialog = self._open_advancement_dialog(request, MAGE_EXAM_INSTRUCTOR, "advancement:exam-turn-in")
            if dialog.get("dialog_type") not in {0, None} or dialog.get("choices") not in ([], None):
                raise SupervisorError("考场交珠页面与已验证流程不符，已停下。")
            dispatch(
                ["dialog", "advance", "--seconds", "10"],
                "advancement:exam-turn-in:advance",
            )
            if self._inventory_count(MAGE_PROOF) != 1:
                raise SupervisorError("英雄证书发放无法确认，未重放。", uncertain=True, retain_lease=True)

        if (
            self._config_fingerprint() != handover.config_fingerprint
            or self._advancement_template() != handover.skill_template
            or self._advancement_target(handover.from_job, handover.skill_template) != target_job
        ):
            raise SupervisorError("转职期间技能路线发生变化，已停下。")
        self._write_advancement_state(handover, request, "processing", "final:navigate", target_job=target_job)
        self._approach_advancement_npc(request, HANS_MAP, "1032001", "advancement:final")
        _, character = self._advancement_character()
        self._assert_advancement_identity(character, handover, (200,))
        dialog = self._open_advancement_dialog(request, "1032001", "advancement:final")
        if dialog.get("dialog_type") not in {0, None}:
            raise SupervisorError("汉斯转职认可页面与已验证流程不符，已停下。")
        dispatch(["dialog", "next"], "advancement:final:menu")
        dialog = self._data(["dialog", "read"])
        choices = dialog.get("choices")
        first_menu = {
            choice.get("link_id"): str(choice.get("text", "")).strip()
            for choice in choices or []
            if isinstance(choice, dict)
        }
        if set(first_menu) != {0, 1, 2, 3} or "选择" not in first_menu[3]:
            raise SupervisorError("汉斯第一层职业菜单与已验证流程不符，已停下。")
        dispatch(["dialog", "select", "3"], "advancement:final:choose-menu")
        dialog = self._data(["dialog", "read"])
        choices = dialog.get("choices")
        second_menu = {
            choice.get("link_id"): str(choice.get("text", "")).strip()
            for choice in choices or []
            if isinstance(choice, dict)
        }
        expected = {0: "火", 1: "冰", 2: "牧师"}
        selection = int(MAGE_ROUTE_SELECTION[target_job])
        if set(second_menu) != {0, 1, 2} or expected[selection] not in second_menu[selection]:
            raise SupervisorError("汉斯第二层职业菜单与已验证流程不符，已停下。")
        dispatch(
            ["dialog", "select", MAGE_ROUTE_SELECTION[target_job]],
            "advancement:final:select-branch",
        )
        dialog = self._data(["dialog", "read"])
        buttons = dialog.get("buttons")
        button_ids = {button.get("control_id") for button in buttons or [] if isinstance(button, dict)}
        _, character = self._advancement_character()
        self._assert_advancement_identity(character, handover, (200,))
        if (
            dialog.get("npc_id") != 1032001
            or button_ids != {2, 6, 7}
            or self._inventory_count(MAGE_PROOF) != 1
            or self._config_fingerprint() != handover.config_fingerprint
            or self._advancement_template() != handover.skill_template
            or self._advancement_target(handover.from_job, handover.skill_template) != target_job
        ):
            raise SupervisorError("汉斯最终确认页与已验证流程不符，已停下。")
        self._write_advancement_state(handover, request, "processing", "final:confirm-dispatch", target_job=target_job)
        try:
            dispatch(["dialog", "yes"], "advancement:final:confirm")
        except SupervisorError as error:
            _, observed = self._advancement_character()
            try:
                self._assert_advancement_identity(observed, handover, (target_job,))
            except SupervisorError:
                raise SupervisorError("最终转职结果未知，未重放。", uncertain=True, retain_lease=True) from error
        _, observed = self._advancement_character()
        try:
            self._assert_advancement_identity(observed, handover, (target_job,))
        except SupervisorError as error:
            raise SupervisorError("实际职业没有变为目标分支，未重放。", uncertain=True, retain_lease=True) from error
        dialog = self._data(["dialog", "read"])
        if dialog.get("dialog_open") is True:
            dispatch(["dialog", "advance", "--seconds", "10"], "advancement:final:close")
            dialog = self._data(["dialog", "read"])
        if dialog.get("dialog_open") is True:
            dispatch(["dialog", "end"], "advancement:final:end")
        if not self._dialog_closed(self._data(["dialog", "read"])):
            raise SupervisorError("转职完成后的 NPC 窗口关闭无法确认，已停下。", uncertain=True)

    def _reject_advancement_queue(self) -> None:
        queue = self.bot_root / "queue"
        rejected = queue / "rejected"
        rejected.mkdir(parents=True, exist_ok=True)
        for slot in range(1, 9):
            for suffix in ("cmd", "processing"):
                path = queue / f"slot{slot}.{suffix}"
                if not path.is_file():
                    continue
                fields: dict[str, str] = {}
                try:
                    for line in path.read_text(encoding="utf-8").splitlines():
                        key, separator, value = line.partition("=")
                        if separator and key not in fields:
                            fields[key] = value
                except (OSError, UnicodeError):
                    fields = {}
                command_id = fields.get("id")
                if command_id and command_id.replace("-", "").replace("_", "").isalnum():
                    receipt = rejected / command_id
                    if not receipt.exists():
                        temporary = receipt.with_suffix(".tmp")
                        temporary.write_text("rejected=advancement_preempted\n", encoding="utf-8")
                        temporary.replace(receipt)
                path.unlink(missing_ok=True)

    def _resume_advancement(
        self,
        request: QuestRequest,
        handover: AdvancementHandover,
        target_job: int,
        expected_character: JsonObject,
        expected_skills: dict[int, int],
    ) -> str:
        if handover.mode == "travel":
            try:
                route_bytes = (self.bot_root / "route.summon.json").read_bytes()
            except OSError as error:
                raise SupervisorError("召回路线无法重新读取，已保持停止。") from error
            route_hash = 2166136261
            for byte in route_bytes:
                route_hash = ((route_hash ^ byte) * 16777619) & 0xFFFFFFFF
            if f"{route_hash:08x}" != handover.route_fingerprint:
                raise SupervisorError("召回路线在转职期间发生变化，已保持停止。")
            try:
                saved_route = json.loads(route_bytes)
            except (UnicodeError, json.JSONDecodeError) as error:
                raise SupervisorError("召回路线内容无法核对，已保持停止。") from error
            goal = saved_route.get("goal") if isinstance(saved_route, dict) else None
            if not isinstance(goal, int) or goal <= 0:
                raise SupervisorError("召回路线目标无法核对，已保持停止。")
            route = self._data(["world-map", "route", str(handover.map_id), str(goal)], 20)
            self._write_route(handover.map_id, goal, route, self.bot_root / "route.summon.json")
        elif handover.mode == "hunt":
            plan_path = self.bot_root / "plan.conf"
            try:
                plan_bytes = plan_path.read_bytes()
            except FileNotFoundError:
                plan_bytes = None
            except OSError as error:
                raise SupervisorError("狩猎计划无法重新读取，已保持停止。") from error
            if plan_bytes is None:
                current_fingerprint = "absent"
                plan_lines: list[str] = []
            else:
                route_hash = 2166136261
                for byte in plan_bytes:
                    route_hash = ((route_hash ^ byte) * 16777619) & 0xFFFFFFFF
                current_fingerprint = f"{route_hash:08x}"
                try:
                    plan_lines = plan_bytes.decode("utf-8").splitlines()
                except UnicodeDecodeError as error:
                    raise SupervisorError("狩猎计划无法重新读取，已保持停止。") from error
            if current_fingerprint != handover.hunt_plan_fingerprint:
                raise SupervisorError("狩猎计划在转职期间发生变化，已保持停止。")
            plan: dict[str, str] = {}
            for line in plan_lines:
                if not line:
                    continue
                key, separator, value = line.partition("=")
                key, value = key.strip(), value.strip()
                if not separator or not key or key in plan:
                    raise SupervisorError("狩猎计划格式无效，已保持停止。")
                plan[key] = value
            hunt_map_text = plan.get("hunt_map")
            if hunt_map_text and hunt_map_text.isdecimal():
                hunt_map = int(hunt_map_text)
                if hunt_map > 0 and hunt_map != handover.map_id:
                    route = self._data(["world-map", "route", str(handover.map_id), str(hunt_map)], 20)
                    route_path = self.bot_root / "route.json"
                    configured_route = plan.get("route")
                    if configured_route:
                        prefix = "/work/bot/"
                        if not configured_route.startswith(prefix) or ".." in Path(configured_route).parts:
                            raise SupervisorError("狩猎路线文件不在机器人工作目录内，已保持停止。")
                        route_path = self.bot_root / configured_route.removeprefix(prefix)
                    self._write_route(handover.map_id, hunt_map, route, route_path)
        self._reject_advancement_queue()
        gate_temporary = self.advancement_resume_gate_path.with_suffix(".tmp")
        try:
            self.advancement_resume_complete_path.unlink(missing_ok=True)
            gate_temporary.write_text(
                f"schema=1\nid={handover.handover_id}\ntarget_job={target_job}\n",
                encoding="utf-8",
            )
            gate_temporary.replace(self.advancement_resume_gate_path)
        except OSError as error:
            raise SupervisorError("恢复期加点保护无法写入，已保持停止。") from error
        self._write_advancement_state(handover, request, "processing", "resume:start-dispatch", target_job=target_job)
        try:
            self.advancement_ack_path.unlink(missing_ok=True)
            self.advancement_handover_path.unlink(missing_ok=True)
        except OSError as error:
            raise SupervisorError("旧转职交接无法清理，未启动恢复会话。", uncertain=True, retain_lease=True) from error
        try:
            response = self._call(["script", "start", "bot", "--continuous"], 15)
        except SupervisorError as error:
            raise SupervisorError("机器人重启结果未知，未重放。", uncertain=True, retain_lease=True) from error
        data = response.get("data") if response.get("ok") is True else None
        script_id = data.get("script_id") if isinstance(data, dict) else None
        if not isinstance(script_id, str) or not script_id:
            raise SupervisorError("机器人重启结果未知，未重放。", uncertain=True, retain_lease=True)
        state_path = self.bot_root / "state.json"
        deadline = time.monotonic() + 12
        bot_state: JsonObject | None = None
        while time.monotonic() < deadline:
            try:
                value = json.loads(state_path.read_text(encoding="utf-8"))
            except (FileNotFoundError, OSError, UnicodeError, json.JSONDecodeError):
                value = None
            if (
                isinstance(value, dict)
                and value.get("session_id") == script_id
                and value.get("mode") in {"recover", "idle"}
            ):
                bot_state = cast(JsonObject, value)
                break
            self.sleep(0.1)
        if bot_state is None:
            self._cancel_session_and_confirm(script_id, "新机器人会话状态与放键无法确认，已保持停止。")
            raise SupervisorError("新机器人会话状态无法确认，已保持停止。")
        command_id = "adv-resume-" + uuid.uuid4().hex
        self._write_advancement_state(
            handover,
            request,
            "processing",
            "resume:command-dispatch",
            target_job=target_job,
            extra={"resume_session_id": script_id, "resume_command_id": command_id},
        )
        queue = self.bot_root / "queue"
        (queue / "done").mkdir(parents=True, exist_ok=True)
        (queue / "rejected").mkdir(parents=True, exist_ok=True)
        text = f"id={command_id}\nkind={handover.mode}\nttl=0\nsource=host\n"
        if handover.target is not None:
            text += f"target={handover.target}\n"
        temporary = queue / ("." + command_id + ".tmp")
        temporary.write_text(text, encoding="utf-8")
        published = False
        try:
            for slot in range(1, 9):
                try:
                    os.link(temporary, queue / f"slot{slot}.cmd")
                except FileExistsError:
                    continue
                published = True
                break
        finally:
            temporary.unlink(missing_ok=True)
        if not published:
            self._cancel_session_and_confirm(script_id, "恢复邮箱已满且新会话放键无法确认。")
            raise SupervisorError("机器人恢复邮箱已满，已保持停止。")
        done = queue / "done" / command_id
        rejected = queue / "rejected" / command_id
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and not done.exists() and not rejected.exists():
            self.sleep(0.1)
        if not done.exists():
            self._cancel_session_and_confirm(script_id, "恢复命令结果未知且新会话未确认放键。")
            raise SupervisorError("恢复命令未确认接受，已保持停止。")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                value = json.loads(state_path.read_text(encoding="utf-8"))
            except (FileNotFoundError, OSError, UnicodeError, json.JSONDecodeError):
                value = None
            expected_mode = (
                value.get("mode") in {"travel", "follow"}
                if handover.mode == "travel" and isinstance(value, dict)
                else isinstance(value, dict) and value.get("mode") == handover.mode
            )
            expected_target = handover.target is None or (
                isinstance(value, dict) and value.get("target") == handover.target
            )
            if isinstance(value, dict) and value.get("session_id") == script_id and expected_mode and expected_target:
                try:
                    report = self._script_status()
                except SupervisorError:
                    self._cancel_session_and_confirm(script_id, "恢复后的机器人会话状态与放键无法确认。")
                    raise SupervisorError("恢复后的机器人会话状态无法确认，已保持停止。")
                scripts = report.get("scripts")
                matching = [
                    script for script in scripts or [] if isinstance(script, dict) and script.get("id") == script_id
                ]
                if len(matching) != 1 or matching[0].get("status") != "running":
                    self._cancel_session_and_confirm(script_id, "恢复后的机器人会话未保持运行且放键无法确认。")
                    raise SupervisorError("恢复后的机器人会话未保持运行，已保持停止。")
                try:
                    _, resumed_character = self._advancement_character()
                    self._assert_advancement_identity(resumed_character, handover, (target_job,))
                    resumed_skills = self._advancement_skills()
                    self._assert_advancement_points_unchanged(
                        expected_character, expected_skills, resumed_character, resumed_skills
                    )
                except SupervisorError as error:
                    self._cancel_session_and_confirm(script_id, "恢复期加点检查失败且新会话放键无法确认。")
                    raise error
                return script_id
            self.sleep(0.1)
        self._cancel_session_and_confirm(script_id, "恢复后的机器人模式与放键无法确认。")
        raise SupervisorError("恢复后的机器人模式无法确认，已保持停止。")

    def poll_advancement_once(self) -> int:
        if not self.advancement_handover_path.is_file():
            try:
                previous = self._read_advancement_state()
            except SupervisorError:
                return 1
            if previous is not None and previous.get("status") == "completed":
                resume_session = previous.get("resume_session_id")
                handover_id = previous.get("id")
                if (
                    self.advancement_resume_gate_path.is_file()
                    and isinstance(resume_session, str)
                    and resume_session
                    and isinstance(handover_id, str)
                    and handover_id
                ):
                    self._release_resume_guard(handover_id, resume_session)
                    return 1
                return 0
            if previous is None or previous.get("status") != "processing":
                return 0
            handover = self._advancement_handover_from_state(previous)
            run_id = previous.get("run_id")
            if handover is None or not isinstance(run_id, str) or not run_id:
                return 1
            request = QuestRequest(
                handover.handover_id,
                "advancement",
                handover.skill_template,
                handover.created_ms,
                run_id,
            )
            try:
                with self._workflow_control(request):
                    resume_session = previous.get("resume_session_id")
                    if isinstance(resume_session, str) and resume_session:
                        self._cancel_session_and_confirm(resume_session, "中断的恢复会话未确认终止并放键。")
                    else:
                        self._ensure_lua_released(request, "advancement:resume-interrupted")
                    self._write_advancement_state(
                        handover,
                        request,
                        "unknown",
                        "resume:interrupted",
                        target_job=handover.target_job,
                        message="恢复编排在完成前中断，已停止残留会话且未自动重放。",
                    )
            except SupervisorError as error:
                return 0 if error.retryable else 1
            return 1
        try:
            handover = parse_advancement_handover(self.advancement_handover_path)
        except SupervisorError as error:
            self.advancement_root.mkdir(parents=True, exist_ok=True)
            temporary = self.advancement_state_path.with_suffix(".tmp")
            temporary.write_text(
                json.dumps(
                    {"schema": 1, "status": "unknown", "step": "handover:invalid", "message": error.message},
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
                + "\n",
                encoding="utf-8",
            )
            temporary.replace(self.advancement_state_path)
            return 1
        try:
            previous = self._read_advancement_state()
        except SupervisorError:
            return 1
        handover_identity = {
            "id": handover.handover_id,
            "session_id": handover.session_id,
            "character_id": handover.character_id,
            "from_job": handover.from_job,
            "from_level": handover.from_level,
            "mode": handover.mode,
            "target": handover.target,
            "map_id": handover.map_id,
            "created_ms": handover.created_ms,
            "skill_template": handover.skill_template,
            "handover_target_job": handover.target_job,
            "config_fingerprint": handover.config_fingerprint,
            "hunt_plan_fingerprint": handover.hunt_plan_fingerprint,
            "blocked_reason": handover.blocked_reason,
            "route_fingerprint": handover.route_fingerprint,
        }
        same_key = previous is not None and (
            previous.get("id") == handover.handover_id and previous.get("session_id") == handover.session_id
        )
        same_previous = (
            same_key
            and previous is not None
            and all(previous.get(key) == value for key, value in handover_identity.items())
        )
        if same_key and not same_previous and previous is not None:
            mismatch_request = QuestRequest(
                handover.handover_id,
                "advancement",
                handover.skill_template,
                handover.created_ms,
                previous.get("run_id") if isinstance(previous.get("run_id"), str) else "unknown",
            )
            self._write_advancement_state(
                handover,
                mismatch_request,
                "unknown",
                "handover:fence-identity-mismatch",
                target_job=handover.target_job,
                message="同一转职交接的防重放身份不完整或不一致，已保持停止。",
            )
            return 1
        if same_previous and previous is not None and previous.get("status") == "completed":
            self.advancement_ack_path.unlink(missing_ok=True)
            self.advancement_handover_path.unlink(missing_ok=True)
            return 1
        if same_previous and previous is not None and previous.get("status") in {"blocked", "unknown"}:
            return 1
        if same_previous and previous is not None and previous.get("status") not in {"processing"}:
            invalid_request = QuestRequest(
                handover.handover_id,
                "advancement",
                handover.skill_template,
                handover.created_ms,
                previous.get("run_id") if isinstance(previous.get("run_id"), str) else "unknown",
            )
            self._write_advancement_state(
                handover,
                invalid_request,
                "unknown",
                "handover:fence-status-invalid",
                target_job=handover.target_job,
                message="转职防重放终态无效，已保持停止。",
            )
            return 1
        status = self._data(["status"])
        character = status.get("character")
        milestone = status.get("advancement")
        run_id = status.get("run_id")
        if (
            same_previous
            and previous is not None
            and previous.get("status") == "processing"
            and isinstance(character, dict)
            and character.get("id") == handover.character_id
            and character.get("job") != handover.from_job
            and isinstance(run_id, str)
            and run_id
        ):
            interrupted_request = QuestRequest(
                handover.handover_id,
                "advancement",
                handover.skill_template,
                handover.created_ms,
                run_id,
            )
            target = previous.get("target_job")
            self._write_advancement_state(
                handover,
                interrupted_request,
                "unknown",
                "handover:job-changed-after-interruption",
                target_job=target if isinstance(target, int) else None,
                message="转职编排中断后观察到职业已变化，未自动恢复或重放。",
            )
            return 1
        if (
            not isinstance(character, dict)
            or character.get("id") != handover.character_id
            or character.get("job") != handover.from_job
            or character.get("level") != handover.from_level
            or not isinstance(milestone, dict)
            or milestone.get("due") is not True
            or milestone.get("job") != handover.from_job
            or not isinstance(run_id, str)
            or not run_id
        ):
            mismatch_request = QuestRequest(
                handover.handover_id,
                "advancement",
                handover.skill_template,
                handover.created_ms,
                run_id if isinstance(run_id, str) and run_id else "unknown",
            )
            self._write_advancement_state(
                handover,
                mismatch_request,
                "unknown",
                "handover:identity-mismatch",
                target_job=handover.target_job,
                message="转职交接与当前角色成长节点不匹配，已停下。",
            )
            return 1
        request = QuestRequest(
            request_id=handover.handover_id,
            sender="advancement",
            selector=handover.skill_template,
            created_ms=handover.created_ms,
            run_id=run_id,
        )
        stop_only = same_previous and previous is not None and previous.get("status") == "processing"
        target_job = self._advancement_target(handover.from_job, request.selector)
        try:
            with self._workflow_control(request):
                self._write_advancement_state(
                    handover,
                    request,
                    "processing",
                    "handover:observed",
                    target_job=target_job,
                )
                self._write_advancement_state(
                    handover,
                    request,
                    "processing",
                    "handover:release",
                    target_job=target_job,
                )
                if stop_only:
                    self._write_advancement_ack(handover)
                    self._ensure_lua_released(request, "advancement:interrupted-cleanup")
                    if previous is not None and previous.get("status") == "processing":
                        self._write_advancement_state(
                            handover,
                            request,
                            "unknown",
                            "handover:interrupted",
                            target_job=target_job,
                            message="上次转职编排在处理中断，未自动重放。",
                        )
                    return 1
                try:
                    source_report = self._script_status()
                except SupervisorError as error:
                    raise SupervisorError(
                        "转职来源会话在交接确认前状态未知，未发送 ack。",
                        uncertain=True,
                        retain_lease=True,
                    ) from error
                source_scripts = source_report.get("scripts")
                source_matches = (
                    [
                        script
                        for script in source_scripts
                        if isinstance(script, dict) and script.get("id") == handover.session_id
                    ]
                    if isinstance(source_scripts, list)
                    else []
                )
                if len(source_matches) != 1 or source_matches[0].get("status") != "running":
                    raise SupervisorError("转职来源会话未处于可协作交接的运行态，未发送 ack。", uncertain=True)
                self._wait_advancement_release(request, handover)
                if self._config_fingerprint() != handover.config_fingerprint:
                    self._write_advancement_state(
                        handover,
                        request,
                        "blocked",
                        "config:changed",
                        target_job=target_job,
                        message="转职交接后机器人配置已变化，保持停止。",
                    )
                    return 1
                if self._advancement_template() != handover.skill_template:
                    self._write_advancement_state(
                        handover,
                        request,
                        "blocked",
                        "route:changed",
                        target_job=target_job,
                        message="转职交接后 skill_template 已变化，保持停止。",
                    )
                    return 1
                if handover.target_job != target_job:
                    self._write_advancement_state(
                        handover,
                        request,
                        "unknown",
                        "route:identity-mismatch",
                        target_job=target_job,
                        message="转职交接中的目标职业与路线不一致，保持停止。",
                    )
                    return 1
                if handover.blocked_reason:
                    self._write_advancement_state(
                        handover,
                        request,
                        "blocked",
                        "handover:blocked",
                        target_job=target_job,
                        message=handover.blocked_reason,
                    )
                    return 1
                if target_job is None:
                    self._write_advancement_state(
                        handover,
                        request,
                        "blocked",
                        "route:required",
                        message="skill_template 未唯一指定当前转职分支。",
                    )
                    return 1
                if handover.from_job != 200 or target_job not in MAGE_SECOND_JOB:
                    self._write_advancement_state(
                        handover,
                        request,
                        "blocked",
                        "package:unsupported",
                        target_job=target_job,
                        message="当前只完成并验证了冒险家法师二转内容包。",
                    )
                    return 1
                _, before_character = self._advancement_character()
                before_skills = self._advancement_skills()
                self._run_mage_second_job(request, handover, target_job)
                _, after_character = self._advancement_character()
                after_skills = self._advancement_skills()
                self._assert_advancement_points_unchanged(
                    before_character, before_skills, after_character, after_skills
                )
                final_status = self._data(["status"])
                final_character = _dictionary(final_status.get("character"))
                final_milestone = final_status.get("advancement")
                final_level = final_character.get("level")
                if (
                    final_character.get("id") != handover.character_id
                    or final_character.get("job") != target_job
                    or not isinstance(final_level, int)
                    or final_level < handover.from_level
                ):
                    raise SupervisorError("目标角色或职业变化无法确认，未恢复原任务。", uncertain=True)
                if (
                    not isinstance(final_milestone, dict)
                    or not isinstance(final_milestone.get("due"), bool)
                    or final_milestone.get("job") != target_job
                ):
                    raise SupervisorError("转职里程碑事实不完整，未恢复原任务。", uncertain=True)
                if final_milestone["due"] is True:
                    self._write_advancement_state(
                        handover,
                        request,
                        "blocked",
                        "next-advancement:due",
                        target_job=target_job,
                        message="转职后仍到达下一转节点，保持停止。",
                    )
                    return 1
                self._write_advancement_state(
                    handover,
                    request,
                    "processing",
                    "return:navigate",
                    target_job=target_job,
                )
                self._navigate(request, handover.map_id, "advancement:return")
                if self._current_map() != handover.map_id:
                    raise SupervisorError("转职后返回原地图无法确认，已保持停止。")
                resume_session = self._resume_advancement(request, handover, target_job, after_character, after_skills)
                self._write_advancement_state(
                    handover,
                    request,
                    "completed",
                    "resume:confirmed",
                    target_job=target_job,
                    message="转职完成并已从当前现场重新规划恢复原任务。",
                    extra={"resume_session_id": resume_session},
                )
                if not self._release_resume_guard(handover.handover_id, resume_session):
                    return 1
        except SupervisorError as error:
            if error.retryable:
                return 0
            self._write_advancement_state(
                handover,
                request,
                "unknown" if error.uncertain else "blocked",
                "stopped",
                target_job=target_job,
                message=error.message,
            )
            return 1
        self.advancement_ack_path.unlink(missing_ok=True)
        self.advancement_handover_path.unlink(missing_ok=True)
        return 1

    @staticmethod
    def _request_error(request: QuestRequest) -> str | None:
        current_run = os.environ.get("RUN_ID", "test-run")
        age = int(time.time() * 1000) - request.created_ms
        if request.run_id != current_run:
            return "任务请求来自旧客户端会话，未执行；请重新发送 #任务。"
        if age < 0 or age > MAX_REQUEST_AGE_MS:
            return "任务请求已过期，未执行；请重新发送 #任务。"
        return None

    def process(self, request: QuestRequest) -> str:
        invalid = self._request_error(request)
        if invalid is not None:
            return invalid
        previous = self._read_fence(request)
        if previous is not None:
            if previous.get("selector") != request.selector:
                return "同一请求 ID 的任务参数不同，已拒绝。"
            if previous.get("status") == "completed" and isinstance(previous.get("message"), str):
                return cast(str, previous["message"])
            return "上次任务操作结果未知，为避免重复操作未重放；请先查看任务状态后用新请求继续。"
        if not request.selector:
            return self._list_message()
        try:
            quest = self._resolve(request.selector)
            state = self._inspect_quest(quest)
            plan = self._plan(quest, state)
            if plan.message is not None:
                message = plan.message
            else:
                with self._workflow_control(request):
                    message = self._run_quest(request, quest, self._inspect_quest(quest))
        except OSError:
            return "任务状态文件读写失败，结果未知，已停下；请人工核查。"
        except SupervisorError as error:
            if error.uncertain:
                self._write_fence(request, "unknown", step="unknown", message=error.message)
            else:
                self._write_fence(request, "completed", step="stopped", message=error.message)
            return error.message
        self._write_fence(request, "completed", step="reply", message=message)
        return message

    @staticmethod
    def _reply_text(request: QuestRequest, message: str, created_ms: int | None = None) -> str:
        sender = request.sender.replace("\r", "").replace("\n", "").replace("\x00", "")
        run_id = request.run_id.replace("\r", "").replace("\n", "").replace("\x00", "")
        message = message.replace("\r", "").replace("\x00", "").strip()
        first, separator, rest = message.partition("\n")
        reply_created_ms = int(time.time() * 1000) if created_ms is None else created_ms
        header = f"run_id={run_id}\ncreated_ms={reply_created_ms}\nsender={sender}\nmessage={first}\n"
        return header + (rest + "\n" if separator else "")

    def _write_reply(self, slot: int, request: QuestRequest, message: str) -> None:
        path = self.root / f"slot{slot}.reply"
        temporary = self.root / f"slot{slot}.reply.tmp"
        temporary.write_text(self._reply_text(request, message), encoding="utf-8")
        temporary.replace(path)

    def _recover_interrupted(self, slot: int, processing: Path) -> None:
        try:
            request = parse_request(processing)
        except SupervisorError:
            processing.unlink(missing_ok=True)
            return
        if self._request_error(request) is not None:
            processing.unlink(missing_ok=True)
            return
        previous = self._read_fence(request)
        if previous is not None and isinstance(previous.get("message"), str):
            message = cast(str, previous["message"])
        else:
            message = "上次任务操作中断，结果未知，为避免重复操作未重放；请先查看任务状态后用新请求继续。"
            self._write_fence(request, "unknown", step="interrupted", message=message)
        self._write_reply(slot, request, message)
        processing.unlink(missing_ok=True)

    def poll_once(self) -> int:
        self.root.mkdir(parents=True, exist_ok=True)
        handled = 0
        for slot in SLOTS:
            request_path = self.root / f"slot{slot}.request"
            processing = self.root / f"slot{slot}.processing"
            reply = self.root / f"slot{slot}.reply"
            if reply.exists():
                if processing.exists() and processing not in self.active:
                    processing.unlink(missing_ok=True)
                continue
            if processing.exists() and processing not in self.active:
                self._recover_interrupted(slot, processing)
                handled += 1
                continue
            if processing.exists() or not request_path.exists():
                continue
            try:
                request_path.rename(processing)
            except FileNotFoundError:
                continue
            self.active.add(processing)
            try:
                request = parse_request(processing)
                message = self.process(request)
                self._write_reply(slot, request, message)
                processing.unlink(missing_ok=True)
                handled += 1
            except SupervisorError as error:
                try:
                    request = parse_request(processing)
                except SupervisorError:
                    processing.unlink(missing_ok=True)
                else:
                    self._write_reply(slot, request, error.message)
                    processing.unlink(missing_ok=True)
                    handled += 1
            finally:
                self.active.discard(processing)
        return handled

    def close(self) -> None:
        if not self.lock_file.closed:
            fcntl.flock(self.lock_file.fileno(), fcntl.LOCK_UN)
            self.lock_file.close()

    def __del__(self) -> None:
        lock_file = getattr(self, "lock_file", None)
        if lock_file is not None and not lock_file.closed:
            lock_file.close()

    def stop(self, _signum: int, _frame: object) -> None:
        raise SystemExit(0)

    def serve_forever(self, interval: float = 0.2) -> None:
        signal.signal(signal.SIGTERM, self.stop)
        signal.signal(signal.SIGINT, self.stop)
        while True:
            self.poll_advancement_once()
            self.poll_once()
            time.sleep(interval)


def main() -> None:
    os.umask(0o077)
    supervisor = QuestSupervisor(Path(os.environ.get("CLIENT_ROOT", "/work")))
    try:
        supervisor.serve_forever()
    finally:
        supervisor.close()


if __name__ == "__main__":
    try:
        main()
    except (OSError, SupervisorError) as error:
        print(f"quest supervisor stopped: {error}", file=sys.stderr, flush=True)
        raise SystemExit(2)
