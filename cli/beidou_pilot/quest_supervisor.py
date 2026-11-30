#!/usr/bin/env python3
"""消费游戏内 ``#任务`` 固定槽请求并编排已覆盖任务。"""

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

from .control_lease import TOKEN_ENV, atomic_write_text, durable_unlink, hold_workflow_lock

from .errors import ClientError, JsonObject, JsonValue


SLOTS = range(1, 9)
MAX_REQUEST_BYTES = 16 * 1024
MAX_REQUEST_AGE_MS = 5 * 60 * 1000
CLI = "/usr/local/bin/beidou-pilot"
HANS_MAP = 101000003
HANS_TOWN_MAP = 101000000
HANS_ENTRY_PORTAL = "jobin00"
HANS_ENTRY_X = 334
HANS_ENTRY_Y = -3987


@dataclass(frozen=True)
class InteractionPlan:
    map_id: int
    npc: str
    selector: str
    confirmation_selector: str | None = None


@dataclass(frozen=True)
class QuestDefinition:
    quest_id: int
    name: str
    mob_ids: tuple[int, ...]
    count: int
    hunt_map: int
    hunt_seconds: int
    eligible_jobs: frozenset[int]
    max_level: int
    attack_skills: frozenset[int]
    interaction_verified: bool
    accept: InteractionPlan
    turn_in: InteractionPlan


QUEST_2132 = QuestDefinition(
    quest_id=2132,
    name="新手法师的第一次修炼",
    mob_ids=(210100,),
    count=8,
    hunt_map=101010000,
    hunt_seconds=240,
    eligible_jobs=frozenset({200, 210, 211, 212, 220, 221, 222, 230, 231, 232, 1200, 1210, 1211, 1212}),
    max_level=40,
    attack_skills=frozenset({2001004, 2001005}),
    interaction_verified=True,
    accept=InteractionPlan(
        map_id=HANS_MAP,
        npc="1032001",
        selector="新手法师的第一次修炼",
        confirmation_selector="我们开始修炼吧。",
    ),
    turn_in=InteractionPlan(map_id=HANS_MAP, npc="1032001", selector="新手法师的第一次修炼 (可完成)"),
)
COVERED_QUESTS = (QUEST_2132,)
OBSERVED_QUEST_NAMES = {2137: "新手弓箭手的第二次修炼"}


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
    progress: int | None


class SupervisorError(Exception):
    def __init__(self, message: str, *, uncertain: bool = False, retain_lease: bool = False) -> None:
        super().__init__(message)
        self.message = message
        self.uncertain = uncertain
        self.retain_lease = retain_lease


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
    ) -> None:
        self.client_root = client_root
        configured = os.environ.get("BEIDOU_QUEST_ROOT")
        self.root = quest_root or (Path(configured) if configured else client_root / "bot/quest")
        self.root.mkdir(parents=True, exist_ok=True)
        self.bot_root = self.root.parent
        self.fences = self.root / "fences"
        self.runner = runner
        self.sleep = sleep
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
                raise SupervisorError("另一个命令正在控制客户端；本次任务未执行。") from error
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
                        raise SupervisorError("客户端已有不可恢复的控制租约；本次任务未执行。", uncertain=True) from error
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
                        raise SupervisorError("恢复旧控制租约后另一个命令已取得客户端控制权。", uncertain=True) from error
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

    def _resolve(self, selector: str) -> QuestDefinition | None:
        if selector.isdecimal():
            quest_id = int(selector)
            return next((quest for quest in COVERED_QUESTS if quest.quest_id == quest_id), None)
        return next((quest for quest in COVERED_QUESTS if quest.name == selector), None)

    @staticmethod
    def _quest_state(record: JsonObject) -> QuestState:
        state = record.get("state")
        if state not in {"started", "completed", "unknown", "not_in_client_records"}:
            raise SupervisorError("任务状态无法识别，已停下。")
        progress_raw = record.get("progress")
        progress: int | None = None
        if state == "started":
            if isinstance(progress_raw, str) and progress_raw.isdecimal():
                progress = int(progress_raw)
            else:
                raise SupervisorError("任务进度无法确认，已停下。")
        return QuestState(cast(str, state), progress)

    def _inspect_quest(self, quest: QuestDefinition) -> QuestState:
        data = self._data(["inspect", "quests", str(quest.quest_id)])
        records = data.get("quests")
        if (
            not isinstance(records, list)
            or len(records) != 1
            or not isinstance(records[0], dict)
            or records[0].get("quest_id") != quest.quest_id
        ):
            raise SupervisorError("任务状态不可用，已停下。")
        return self._quest_state(cast(JsonObject, records[0]))

    def _inspect_all_quests(self) -> tuple[dict[int, JsonObject], bool]:
        data = self._data(["inspect", "quests"])
        records = data.get("quests")
        unavailable = data.get("unavailable")
        if (
            not isinstance(records, list)
            or not isinstance(unavailable, list)
            or any(not isinstance(value, str) for value in unavailable)
        ):
            raise SupervisorError("任务列表不可用，已停下。")
        observed: dict[int, JsonObject] = {}
        for raw in records:
            if not isinstance(raw, dict):
                raise SupervisorError("任务列表格式无效，已停下。")
            quest_id = raw.get("quest_id")
            state = raw.get("state")
            progress = raw.get("progress")
            if (
                type(quest_id) is not int
                or not 1 <= quest_id <= 65535
                or state not in {"started", "completed", "unknown", "not_in_client_records"}
                or (progress is not None and not isinstance(progress, str))
                or quest_id in observed
            ):
                raise SupervisorError("任务列表格式无效，已停下。")
            observed[quest_id] = cast(JsonObject, raw)
        return observed, bool(unavailable)

    def _eligible(self, quest: QuestDefinition) -> bool:
        data = self._data(["inspect", "character"])
        character = data.get("character")
        if not isinstance(character, dict):
            raise SupervisorError("角色职业或等级不可用，已停下。")
        job = character.get("job")
        level = character.get("level")
        if not isinstance(job, int) or not isinstance(level, int):
            raise SupervisorError("角色职业或等级不可用，已停下。")
        return job in quest.eligible_jobs and level <= quest.max_level

    def _hunting_ready(self, quest: QuestDefinition) -> bool:
        data = self._data(["inspect", "character"])
        character = data.get("character")
        if not isinstance(character, dict):
            raise SupervisorError("角色职业或等级不可用，已停下。")
        character_id = character.get("id")
        job = character.get("job")
        level = character.get("level")
        if not isinstance(character_id, int) or not isinstance(job, int) or not isinstance(level, int):
            raise SupervisorError("角色职业或等级不可用，已停下。")
        if job not in quest.eligible_jobs or level > quest.max_level:
            return False

        try:
            lines = (self.bot_root / "config.conf").read_text(encoding="utf-8").splitlines()
        except OSError:
            return False
        config = {
            key.strip(): value.strip()
            for line in lines
            if "=" in line and not line.lstrip().startswith("#")
            for key, value in [line.split("=", 1)]
        }
        skill_text = config.get("attack_skill_id", "")
        if config.get("attack_mode") != "skill" or not skill_text.isdecimal():
            return False
        skill_id = int(skill_text)
        if skill_id not in quest.attack_skills:
            return False
        skill_job = skill_id // 10000
        if job == 200:
            allowed_skill_jobs = {200}
        elif 210 <= job <= 232:
            branch = job // 10 * 10
            allowed_skill_jobs = {200, *range(branch, job + 1)}
        elif job == 1200:
            allowed_skill_jobs = {1200}
        elif 1210 <= job <= 1212:
            allowed_skill_jobs = {1200, *range(1210, job + 1)}
        else:
            return False
        if skill_job not in allowed_skill_jobs:
            return False

        learned = self._data(["inspect", "skills"])
        skills = learned.get("skills")
        if learned.get("skills_complete") is not True or learned.get("character_id") != character_id:
            return False
        if not isinstance(skills, dict):
            return False
        record = skills.get(str(skill_id))
        return isinstance(record, dict) and isinstance(record.get("level"), int) and record["level"] > 0

    def _list_message(self) -> str:
        records, unavailable = self._inspect_all_quests()
        covered_entries = []
        observed_uncovered = []
        unknown = []
        covered_ids = {quest.quest_id for quest in COVERED_QUESTS}
        for quest in COVERED_QUESTS:
            record = records.get(quest.quest_id)
            state = (
                self._quest_state(record)
                if record is not None
                else QuestState("unknown" if unavailable else "not_in_client_records", None)
            )
            if state.state == "not_in_client_records":
                if self._eligible(quest):
                    covered_entries.append(f"{quest.quest_id} {quest.name}（可接：静态条件）")
                continue
            if state.state == "unknown":
                unknown.append(f"{quest.quest_id} {quest.name}")
                continue
            if state.state != "started":
                continue
            assert state.progress is not None
            label = (
                f"待交 {state.progress}/{quest.count}"
                if state.progress >= quest.count
                else f"进行中 {state.progress}/{quest.count}"
            )
            covered_entries.append(f"{quest.quest_id} {quest.name}（{label}）")
        for quest_id, record in sorted(records.items()):
            if quest_id in covered_ids:
                continue
            name = OBSERVED_QUEST_NAMES.get(quest_id)
            label = f"{quest_id} {name}" if name else str(quest_id)
            if record["state"] == "started":
                observed_uncovered.append(f"{label}（进行中，未覆盖自动执行）")
            elif record["state"] == "unknown":
                unknown.append(label)
        messages = []
        if covered_entries:
            messages.append("可执行的已覆盖任务：" + "；".join(covered_entries))
        if observed_uncovered:
            messages.append("客户端已接但未覆盖自动执行：" + "；".join(observed_uncovered))
        if unknown:
            messages.append("状态未知、未列出：" + "；".join(unknown))
        return (
            "；".join(messages)
            if messages
            else "当前未观察到已接任务，也没有满足静态条件的已覆盖可接任务。"
        )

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
                raise SupervisorError(
                    "Lua 未确认终止并释放输入，已保留控制租约。", uncertain=True, retain_lease=True
                )
        try:
            final = self._script_status()
        except SupervisorError as error:
            raise SupervisorError(
                "Lua 最终放键状态无法确认，已保留控制租约。", uncertain=True, retain_lease=True
            ) from error
        if not self._released(final):
            raise SupervisorError(
                "Lua 输入释放状态无法确认，已保留控制租约。", uncertain=True, retain_lease=True
            )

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
        self, request: QuestRequest, quest: QuestDefinition, state: QuestState
    ) -> tuple[QuestState, str | None]:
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
            return state, return_reason if isinstance(return_reason, str) and return_reason else _error_text(response)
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
        last_progress = state.progress
        unchanged = 0
        polls_per_second = 4
        try:
            for _ in range(quest.hunt_seconds * polls_per_second):
                self.sleep(1 / polls_per_second)
                try:
                    observed = self._inspect_quest(quest)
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
                    return observed, failure if script_report.get("status") == "failed" else None
                if observed.state == "completed" or (
                    observed.state == "started" and observed.progress is not None and observed.progress >= quest.count
                ):
                    stop_hunt("hunt:objective-complete")
                    return observed, None
                if observed.state != "started" or observed.progress is None:
                    stop_hunt("hunt:state-changed")
                    return observed, None
                if observed.progress == last_progress:
                    unchanged += 1
                else:
                    unchanged = 0
                    last_progress = observed.progress
                if unchanged >= 60 * polls_per_second:
                    stop_hunt("hunt:no-progress")
                    return observed, None
            stop_hunt("hunt:time-limit")
            return observed, "time_limit"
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

    def _write_route(self, start: int, goal: int, route: JsonObject) -> None:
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
        path = self.bot_root / "route.json"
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
            _, failure = self._run_script(request, "bot/travel.lua", 240, step + ":travel", budget_ms=500)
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

    def _write_quest_conf(self, quest: QuestDefinition) -> None:
        path = self.bot_root / "quest.conf"
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        temporary.write_text(
            f"quest_id={quest.quest_id}\n"
            f"mob_ids={','.join(str(mob_id) for mob_id in quest.mob_ids)}\n"
            f"count={quest.count}\n"
            f"seconds={quest.hunt_seconds}\n"
            "external_state=1\n",
            encoding="utf-8",
        )
        temporary.replace(path)

    def _write_quest_target(self, plan: InteractionPlan) -> None:
        path = self.bot_root / "quest_target.conf"
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        temporary.write_text(f"map_id={plan.map_id}\nnpc_id={plan.npc}\n", encoding="utf-8")
        temporary.replace(path)

    def _interaction(self, request: QuestRequest, quest: QuestDefinition, phase: str) -> tuple[str, QuestState | None]:
        if not quest.interaction_verified:
            action = "接取" if phase == "accept" else "交付"
            return f"{quest.quest_id} {quest.name}：完成方式尚未验证，请手动向汉斯{action}。", None
        plan = quest.accept if phase == "accept" else quest.turn_in
        self._ensure_lua_released(request, phase + ":stop")
        self._navigate(request, plan.map_id, phase + ":navigate")
        self._write_quest_target(plan)
        _, approach_failure = self._run_script(
            request, "bot/quest_approach.lua", 35, phase + ":approach", budget_ms=250
        )
        if approach_failure is not None:
            raise SupervisorError("任务 NPC 接近失败，已停下：" + approach_failure)
        def dispatch(arguments: list[str], name: str, timeout: float = 15) -> None:
            self._ensure_lua_released(request, phase + ":" + name + ":preflight")
            self._write_fence(request, "processing", step=phase + ":" + name + ":dispatch")
            if self._call(arguments, timeout).get("ok") is not True:
                raise SupervisorError("NPC 操作结果未知，未重放。", uncertain=True)

        dispatch(["talk", plan.npc], "talk")
        dialog = self._data(["dialog", "read"])
        choices = dialog.get("choices")
        if not isinstance(choices, list):
            raise SupervisorError("NPC 任务选项无法确认，未重放。", uncertain=True)

        def has_choice(selector: str) -> bool:
            return any(isinstance(choice, dict) and str(choice.get("text", "")).strip() == selector for choice in choices)

        if has_choice(plan.selector):
            dispatch(["dialog", "select", plan.selector], "select-task")
            dialog = self._data(["dialog", "read"])
            choices = dialog.get("choices")
            if not isinstance(choices, list):
                raise SupervisorError("NPC 任务确认选项无法确认，未重放。", uncertain=True)
        elif plan.confirmation_selector is None or not has_choice(plan.confirmation_selector):
            raise SupervisorError("NPC 任务选项与已验证页面不符，未重放。", uncertain=True)

        if plan.confirmation_selector is not None:
            if not has_choice(plan.confirmation_selector):
                raise SupervisorError("NPC 任务确认选项与已验证页面不符，未重放。", uncertain=True)
            dispatch(["dialog", "select", plan.confirmation_selector], "select-confirmation")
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
        message = (
            f"{quest.quest_id} {quest.name}：已确认接取。"
            if phase == "accept"
            else f"{quest.quest_id} {quest.name}：已确认完成。"
        )
        return message, observed

    def _run_quest(self, request: QuestRequest, quest: QuestDefinition, state: QuestState) -> str:
        if state.state == "completed":
            return f"{quest.quest_id} {quest.name}：已完成。"
        if state.state == "unknown":
            return f"{quest.quest_id} {quest.name}：状态未知，已停下。"
        if state.state == "not_in_client_records":
            if not self._eligible(quest):
                return f"{quest.quest_id} {quest.name}：当前职业或等级不满足已核验的静态条件。"
            message, accepted = self._interaction(request, quest, "accept")
            if accepted is not None:
                return self._run_quest(request, quest, accepted)
            return message
        assert state.progress is not None
        if state.progress >= quest.count:
            message, _ = self._interaction(request, quest, "turn_in")
            return message
        if not self._hunting_ready(quest):
            return f"{quest.quest_id} {quest.name}：未确认当前法师职业已学会配置的职业攻击技能，未开始狩猎。"

        self._write_fence(request, "processing", step="hunt:stop")
        self._ensure_lua_released(request, "hunt:stop")
        self._navigate(request, quest.hunt_map, "hunt:navigate")
        self._write_quest_conf(quest)
        try:
            observed = self._inspect_quest(quest)
        except SupervisorError as error:
            raise SupervisorError("狩猎前的任务状态无法确认，未重放。", uncertain=True) from error
        if observed.state == "completed":
            return f"{quest.quest_id} {quest.name}：已完成。"
        if observed.state != "started" or observed.progress is None:
            return f"{quest.quest_id} {quest.name}：狩猎后状态未知，已停下。"
        if observed.progress >= quest.count:
            message, _ = self._interaction(request, quest, "turn_in")
            return message
        observed, failure = self._run_hunt(request, quest, observed)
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
        if observed.state == "completed":
            return f"{quest.quest_id} {quest.name}：已完成。"
        if observed.state == "started" and observed.progress is not None and observed.progress >= quest.count:
            message, _ = self._interaction(request, quest, "turn_in")
            return message
        if observed.state == "started" and observed.progress is not None:
            suffix = f"，狩猎已停下（{failure}）" if failure else "，狩猎已停下"
            return f"{quest.quest_id} {quest.name}：进行中 {observed.progress}/{quest.count}{suffix}{safety_note}。"
        return f"{quest.quest_id} {quest.name}：狩猎后状态未知，已停下。"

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
        quest = self._resolve(request.selector)
        if quest is None:
            return "未覆盖该任务。可用：2132 新手法师的第一次修炼。"
        try:
            with self._workflow_control(request):
                message = self._run_quest(request, quest, self._inspect_quest(quest))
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
