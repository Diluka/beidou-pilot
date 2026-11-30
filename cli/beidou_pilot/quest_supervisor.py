#!/usr/bin/env python3
"""消费普通任务与冒险家一转固定槽请求，并按当前事实编排可执行步骤。"""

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

from .bot_package import IMAGE_BOT_ROOT
from .catalog import Catalog
from .control_lease import TOKEN_ENV, atomic_write_text, durable_unlink, hold_workflow_lock
from .errors import ClientError, JsonObject, JsonValue
from .first_job import PLANS as FIRST_JOB_PLANS, direction_from_selector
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


class QuestResult(str):
    def __new__(cls, message: str, status: str) -> QuestResult:
        result = str.__new__(cls, message)
        result.status = status
        return result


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
        quest_catalog: QuestCatalog | None = None,
        catalog: Catalog | None = None,
        read_only: bool = False,
        direct: bool = False,
        identity_check: Callable[[], None] | None = None,
    ) -> None:
        self.client_root = client_root
        configured = os.environ.get("BEIDOU_QUEST_ROOT")
        self.root = quest_root or (Path(configured) if configured else client_root / "bot/quest")
        self.root.mkdir(parents=True, exist_ok=True)
        self.bot_root = self.root.parent
        self.advancement_root = self.bot_root / "advancement"
        self.first_job_unresolved_path = self.advancement_root / "unresolved.json"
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
        self.identity_check = identity_check
        if read_only or direct:
            return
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
    def _workflow_control(self, request: QuestRequest, *, recover_stale: bool = True) -> Iterator[None]:
        try:
            with hold_workflow_lock(self.workflow_lock_path), self._lease_control(
                request, recover_stale=recover_stale
            ):
                yield
        except ClientError as error:
            raise SupervisorError(error.message) from error

    @contextmanager
    def _lease_control(self, request: QuestRequest, *, recover_stale: bool = True) -> Iterator[None]:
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
                    raise SupervisorError(
                        "控制租约缺少完整 quest 身份或属于其他编排器；本次任务未执行。", uncertain=True
                    )
                try:
                    report = self._script_status()
                except SupervisorError as error:
                    raise SupervisorError("客户端已有状态未知的控制租约；本次任务未执行。", uncertain=True) from error
                if not self._released(report):
                    if not recover_stale:
                        raise SupervisorError(
                            "客户端已有未释放的任务控制租约；一转未执行，请先人工核对并释放原任务。"
                        )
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
            if (
                not quest.completion_unsupported
                and not quest.completion_info_numbers
                and len(quest.objectives) == 1
                and len(targets) == 1
                and targets[0].target_id == quest.consumable_item_id
                and count == 1
            ):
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

    def structured_list(self) -> JsonObject:
        catalog = self._quest_data()
        records, incomplete = self._quest_records()
        inventory = self._inventory_counts()
        character = self._character()
        accepted = []
        for quest_id, state in sorted(records.items()):
            if state.state != "started" or catalog.is_internal_counter(quest_id):
                continue
            quest = catalog.get(quest_id)
            accepted.append({"id": quest_id, "name": quest.name if quest else "原版普通任务资料缺失"})
        available = []
        if not incomplete:
            for quest in catalog.entries():
                if quest.quest_id in records or quest.start_npc is None:
                    continue
                eligible, _ = self._eligibility(quest, character, records, inventory)
                if eligible is True:
                    available.append({"id": quest.quest_id, "name": quest.name})
        return {"accepted": accepted, "available": available, "incomplete": incomplete}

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
            isinstance(script, dict) and script.get("status") in terminal and script.get("control_released") is True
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
                    str(IMAGE_BOT_ROOT / Path(script).relative_to("bot")),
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
                    str(IMAGE_BOT_ROOT / "quest_hunt.lua"),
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

    def _write_quest_target(self, plan: InteractionPlan) -> None:
        path = self.bot_root / "quest_target.conf"
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        temporary.write_text(f"map_id={plan.map_id}\nnpc_id={plan.npc_id}\n", encoding="utf-8")
        temporary.replace(path)

    def _read_first_job_unresolved(self) -> JsonObject | None:
        if not self.first_job_unresolved_path.is_file():
            return None
        try:
            value = json.loads(self.first_job_unresolved_path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError, UnicodeError) as error:
            raise SupervisorError("已有一转未知结果记录不可读，未执行新请求。", uncertain=True) from error
        direction = value.get("direction") if isinstance(value, dict) else None
        if (
            not isinstance(value, dict)
            or value.get("schema") != 1
            or not isinstance(value.get("request_id"), str)
            or not value["request_id"]
            or not isinstance(value.get("sender"), str)
            or not value["sender"]
            or not isinstance(value.get("run_id"), str)
            or direction not in FIRST_JOB_PLANS
            or type(value.get("target_job")) is not int
            or value["target_job"] != FIRST_JOB_PLANS[cast(str, direction)].target_job
            or type(value.get("character_id")) is not int
            or value["character_id"] <= 0
            or type(value.get("created_ms")) is not int
        ):
            raise SupervisorError("已有一转未知结果记录字段无效，未执行新请求。", uncertain=True)
        return cast(JsonObject, value)

    def _write_first_job_unresolved(
        self, request: QuestRequest, direction: str, target_job: int, character_id: int
    ) -> None:
        self.advancement_root.mkdir(parents=True, exist_ok=True)
        atomic_write_text(
            self.first_job_unresolved_path,
            json.dumps(
                {
                    "schema": 1,
                    "request_id": request.request_id,
                    "sender": request.sender,
                    "run_id": request.run_id,
                    "direction": direction,
                    "target_job": target_job,
                    "character_id": character_id,
                    "created_ms": int(time.time() * 1000),
                },
                ensure_ascii=False,
                separators=(",", ":"),
            )
            + "\n",
        )

    def _run_first_job(self, request: QuestRequest, direction: str) -> str:
        plan = FIRST_JOB_PLANS[direction]
        character = self._character()
        character_id, job, level = character.get("id"), character.get("job"), character.get("level")
        if type(character_id) is not int or type(job) is not int or type(level) is not int:
            raise SupervisorError("角色身份、职业或等级不可用，已停下。")
        unresolved = self._read_first_job_unresolved()
        if unresolved is not None:
            if unresolved["character_id"] != character_id:
                raise SupervisorError(
                    "此前一转确认结果属于另一角色且仍未知；为避免错职业，未执行新一转。",
                    uncertain=True,
                )
            if job == 0:
                raise SupervisorError(
                    "此前一转确认结果仍未知且角色仍为新手；为避免重复确认，未执行新一转。",
                    uncertain=True,
                )
            durable_unlink(self.first_job_unresolved_path)
        if job == plan.target_job:
            return f"冒险家一转已完成：job={job}。"
        if job != 0:
            raise SupervisorError(f"当前职业 job={job} 不是冒险家新手，未执行一转。")
        if level < plan.min_level:
            raise SupervisorError(f"当前等级 {level} 未达到该方向的一转等级 {plan.min_level}。")

        try:
            script_status = self._script_status()
        except SupervisorError as error:
            raise SupervisorError("Lua 会话状态无法确认，未启动一转。") from error
        if not self._released(script_status):
            raise SupervisorError("当前 Lua 仍在运行或未确认放键；请先显式取消并确认释放后再启动一转。")
        self._navigate(request, plan.map_id, "first-job:navigate")
        self._write_quest_target(InteractionPlan(plan.map_id, plan.npc_id, ()))
        _, approach_failure = self._run_script(
            request, "bot/quest_approach.lua", 35, "first-job:approach", budget_ms=500
        )
        if approach_failure is not None:
            raise SupervisorError("一转导师接近失败，已停下：" + approach_failure)

        current = self._character()
        if current.get("id") != character_id or current.get("job") != 0:
            raise SupervisorError("接近导师后角色身份或职业发生变化，未继续。", uncertain=True)
        dialog = self._data(["dialog", "read"])
        if dialog.get("dialog_open") is not True:
            if not self._dialog_closed(dialog):
                raise SupervisorError("一转导师窗口状态无法确认，已停下。")
            self._ensure_lua_released(request, "first-job:talk:preflight")
            self._write_fence(request, "processing", step="first-job:talk:dispatch")
            if self._call(["talk", str(plan.npc_id)], 15).get("ok") is not True:
                raise SupervisorError("一转导师对话结果未知，未重放。", uncertain=True)
            dialog = self._data(["dialog", "read"])
        if (
            dialog.get("dialog_open") is not True
            or dialog.get("npc_id") != plan.npc_id
            or dialog.get("dialog_type") not in {0, 1}
            or dialog.get("choices") != []
        ):
            raise SupervisorError("一转导师没有打开可直接推进的精确职业页面，已停下。")

        self._write_first_job_unresolved(request, direction, plan.target_job, character_id)
        self._write_fence(request, "processing", step="first-job:advance:dispatch")
        response = self._call(["dialog", "advance", "--accept", "--seconds", "15"], 20)
        completed = self._character()
        if completed.get("id") != character_id:
            raise SupervisorError("一转后的角色身份无法确认，未重放。", uncertain=True)
        actual_job = completed.get("job")
        if actual_job == plan.target_job:
            durable_unlink(self.first_job_unresolved_path)
            return f"冒险家一转完成：{direction}，job={actual_job}。"
        if response.get("ok") is not True:
            raise SupervisorError("一转确认已派发但职业结果未知，未重放。", uncertain=True)
        if actual_job == 0:
            durable_unlink(self.first_job_unresolved_path)
            raise SupervisorError("导师未完成一转；请核对等级、属性要求和当前页面后重试。")
        if type(actual_job) is int:
            durable_unlink(self.first_job_unresolved_path)
            raise SupervisorError(f"导师操作后职业变为非目标 job={actual_job}，已停下。")
        raise SupervisorError("一转后的职业读数不可用，未重放。", uncertain=True)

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
            request, "bot/quest_approach.lua", 35, phase + ":approach", budget_ms=500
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

    def _consumable_quest_state(
        self, quest: QuestRecord, request: QuestRequest, instance: str, generation: int
    ) -> QuestState:
        data = self._data(["inspect", "quests", str(quest.quest_id)])
        client = _dictionary(data.get("client"))
        records = data.get("quests")
        if (
            data.get("instance_id") != instance
            or data.get("scene_generation") != generation
            or client.get("run_id") != request.run_id
            or client.get("instance_id") != instance
            or data.get("unavailable") != []
            or not isinstance(records, list)
            or len(records) != 1
            or not isinstance(records[0], dict)
            or records[0].get("quest_id") != quest.quest_id
            or records[0].get("state") != "started"
        ):
            raise SupervisorError("消费任务状态或身份无法确认。", uncertain=True)
        return QuestState("started", cast(str | None, records[0].get("progress")))

    @staticmethod
    def _consumable_count(inventory: JsonObject, item_id: int) -> int:
        items, capacities = inventory.get("items"), inventory.get("capacities")
        if (
            inventory.get("native_values_valid") is not True
            or inventory.get("checksums_valid") is not True
            or inventory.get("unavailable") != []
            or not isinstance(items, list)
            or not isinstance(capacities, dict)
            or type(capacities.get("2")) is not int
            or capacities["2"] <= 0
        ):
            raise SupervisorError("消费栏数据不可信。", uncertain=True)
        slots: set[int] = set()
        total = 0
        for item in items:
            if (
                not isinstance(item, dict)
                or type(item.get("inventory_type")) is not int
                or not 1 <= item["inventory_type"] <= 5
            ):
                raise SupervisorError("消费栏数据不可信。", uncertain=True)
            if item["inventory_type"] != 2:
                continue
            slot, current_id, quantity = item.get("slot"), item.get("item_id"), item.get("quantity")
            if (
                type(slot) is not int
                or not 1 <= slot <= capacities["2"]
                or slot in slots
                or type(current_id) is not int
                or current_id <= 0
                or type(quantity) is not int
                or quantity <= 0
            ):
                raise SupervisorError("消费栏数据不可信。", uncertain=True)
            slots.add(slot)
            if current_id == item_id:
                total += quantity
        return total

    def _save_consumable_fence(
        self, path: Path, status: str, character_id: int, quest_id: int, item_id: int, request: QuestRequest
    ) -> None:
        temporary = path.with_suffix(".tmp")
        with temporary.open("w", encoding="utf-8") as stream:
            json.dump(
                {
                    "status": status,
                    "character_id": character_id,
                    "quest_id": quest_id,
                    "item_id": item_id,
                    "request_id": request.request_id,
                    "sender": request.sender,
                },
                stream,
            )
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
                if (
                    not isinstance(saved, dict)
                    or saved.get("character_id") != character_id
                    or saved.get("quest_id") != quest.quest_id
                    or saved.get("item_id") != quest.consumable_item_id
                ):
                    raise SupervisorError("消费记录身份不符，禁止继续任务。", uncertain=True)
                if saved.get("status") == "rejected":
                    if (
                        not isinstance(saved.get("request_id"), str)
                        or not isinstance(saved.get("sender"), str)
                        or (saved["request_id"], saved["sender"]) == (request.request_id, request.sender)
                    ):
                        raise SupervisorError("上次消费未派发，请使用新请求。")
                    retry_rejected = True
                elif saved.get("status") != "confirmed":
                    raise SupervisorError("消费结果未知，禁止继续任务。", uncertain=True)
        for _ in range(8):
            plan = self._plan(quest, state)
            if plan.message is not None:
                return QuestResult(plan.message, "success" if state.state == "completed" else "blocked")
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
                if (
                    character_data.get("native_values_valid") is not True
                    or character_data.get("map_checksum_valid") is not True
                    or character_data.get("character_checksum_valid") is not True
                    or character_data.get("unavailable") != []
                    or type(character_id) is not int
                    or character_id <= 0
                    or character_id != expected_character_id
                    or type(map_id) is not int
                    or map_id <= 0
                    or not isinstance(instance, str)
                    or not instance
                    or type(generation) is not int
                    or client.get("run_id") != request.run_id
                    or client.get("instance_id") != instance
                    or character_data.get("instance_id") != instance
                    or character_data.get("scene_generation") != generation
                    or _dictionary(character_data.get("client")).get("run_id") != request.run_id
                    or self._consumable_count(inventory, cast(int, item_id)) != 1
                    or self._consumable_quest_state(quest, request, instance, generation).state != "started"
                ):
                    raise SupervisorError("消费前身份、任务或背包无法确认，已停下。", uncertain=True)
                self.fences.mkdir(parents=True, exist_ok=True)
                fence = self.fences / f"consumable-{character_id}-{quest.quest_id}-{item_id}.json"
                try:
                    if retry_rejected:
                        self._save_consumable_fence(
                            fence, "pending", character_id, quest.quest_id, cast(int, item_id), request
                        )
                    else:
                        with fence.open("x", encoding="utf-8") as stream:
                            json.dump(
                                {
                                    "status": "pending",
                                    "character_id": character_id,
                                    "quest_id": quest.quest_id,
                                    "item_id": item_id,
                                },
                                stream,
                            )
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
                config.write_text(
                    f"item_id={item_id}\ncharacter_id={character_id}\nmap_id={map_id}\ninstance_id={instance}\nscene_generation={generation}\n",
                    encoding="utf-8",
                )
                try:
                    report, failure = self._run_script(request, "bot/quest_consumable.lua", 10, "use")
                    script = _dictionary(report.get("script"))
                    released_session = (
                        isinstance(script.get("id"), str)
                        and bool(script["id"])
                        and script.get("control_released") is True
                    )
                    if (
                        failure
                        in {
                            "invalid_config",
                            "identity_mismatch",
                            "inventory_unknown",
                            "inventory_quantity_not_one",
                            "draft_rejected",
                        }
                        and released_session
                        and script.get("status") == "failed"
                        and script.get("return_reason") == failure
                    ):
                        self._save_consumable_fence(
                            fence, "rejected", character_id, quest.quest_id, cast(int, item_id), request
                        )
                        return QuestResult(f"{label}：消费未派发，已停下（{failure}）。", "blocked")
                    after = self._data(["inspect", "inventory"])
                    after_client = _dictionary(after.get("client"))
                    after_items = after.get("items")
                    if (
                        failure is not None
                        or not released_session
                        or script.get("status") != "completed"
                        or script.get("return_reason") != "dispatched"
                        or after.get("instance_id") != instance
                        or after.get("scene_generation") != generation
                        or after_client.get("run_id") != request.run_id
                        or after_client.get("instance_id") != instance
                        or self._consumable_count(after, cast(int, item_id)) != 0
                    ):
                        raise SupervisorError("消费结果无法确认，未重放。", uncertain=True)
                    final_character = self._data(["inspect", "character"])
                    final_client = _dictionary(final_character.get("client"))
                    if (
                        final_character.get("native_values_valid") is not True
                        or final_character.get("map_checksum_valid") is not True
                        or final_character.get("character_checksum_valid") is not True
                        or final_character.get("unavailable") != []
                        or _dictionary(final_character.get("character")).get("id") != character_id
                        or final_character.get("map_id") != map_id
                        or final_character.get("instance_id") != instance
                        or final_character.get("scene_generation") != generation
                        or final_client.get("run_id") != request.run_id
                        or final_client.get("instance_id") != instance
                    ):
                        raise SupervisorError("消费后角色身份无法确认。", uncertain=True)
                    state = self._consumable_quest_state(quest, request, instance, generation)
                    if state.state != "started":
                        raise SupervisorError("消费后任务状态无法确认。", uncertain=True)
                    self._save_consumable_fence(
                        fence, "confirmed", character_id, quest.quest_id, cast(int, item_id), request
                    )
                except SupervisorError as error:
                    raise SupervisorError(
                        "消费结果未知，未重放。", uncertain=True, retain_lease=error.retain_lease
                    ) from error
                except (OSError, ValueError, TypeError) as error:
                    raise SupervisorError("消费结果未知，未重放。", uncertain=True) from error
                continue
            if plan.kind in {"accept", "turn_in"}:
                state = self._interaction(request, quest, cast(str, plan.kind))
                continue
            if plan.kind != "hunt" or plan.objectives is None:
                return QuestResult(f"{label}：当前步骤无法规划，已停下。", "blocked")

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
                return QuestResult(f"{label}：狩猎步骤不支持（无法定位可达的目标怪物地图）。", "blocked")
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
                return QuestResult(f"{label}：狩猎步骤不支持（{failure}）。", "blocked")
            if observed.state == "started":
                suffix = f"，狩猎已停下（{failure}）" if failure else "，狩猎已停下"
                return QuestResult(f"{label}：进行中；{observed_objectives.summary}{suffix}{safety_note}。", "blocked")
            return QuestResult(f"{label}：狩猎后状态未知，已停下。", "unknown")
        return QuestResult(f"{label}：连续步骤超过安全上限，已停下。", "blocked")

    @staticmethod
    def _request_error(request: QuestRequest) -> str | None:
        current_run = os.environ.get("RUN_ID", "test-run")
        age = int(time.time() * 1000) - request.created_ms
        retry = (
            "请重新启动一转任务。"
            if direction_from_selector(request.selector) is not None
            else "请重新发送 #任务。"
        )
        if request.run_id != current_run:
            return "任务请求来自旧客户端会话，未执行；" + retry
        if age < 0 or age > MAX_REQUEST_AGE_MS:
            return "任务请求已过期，未执行；" + retry
        return None

    def process(self, request: QuestRequest) -> str:
        invalid = self._request_error(request)
        if invalid is not None:
            return QuestResult(invalid, "blocked")
        previous = self._read_fence(request)
        if previous is not None:
            if previous.get("selector") != request.selector:
                return QuestResult("同一请求 ID 的任务参数不同，已拒绝。", "blocked")
            if previous.get("status") == "completed" and isinstance(previous.get("message"), str):
                return QuestResult(cast(str, previous["message"]), "unknown")
            return QuestResult(
                "上次任务操作结果未知，为避免重复操作未重放；请先查看任务状态后用新请求继续。", "unknown"
            )
        if not request.selector:
            return self._list_message()
        first_job_direction = direction_from_selector(request.selector)
        try:
            if first_job_direction is not None:
                if first_job_direction not in FIRST_JOB_PLANS:
                    raise SupervisorError("未知的一转方向，未执行。")
                with self._workflow_control(request, recover_stale=False):
                    if self.identity_check is not None:
                        self.identity_check()
                    message = self._run_first_job(request, first_job_direction)
            else:
                quest = self._resolve(request.selector)
                state = self._inspect_quest(quest)
                plan = self._plan(quest, state)
                if plan.message is not None:
                    message = QuestResult(plan.message, "blocked")
                else:
                    with self._workflow_control(request):
                        if self.identity_check is not None:
                            self.identity_check()
                        observation = self._data(["inspect", "character"])
                        character = observation.get("character")
                        hp = character.get("hp") if isinstance(character, dict) else None
                        if observation.get("native_values_valid") is not True or type(hp) is not int or hp < 0:
                            raise SupervisorError("角色 HP 无法确认，任务未执行。")
                        if hp == 0:
                            self._ensure_lua_released(request, "revive:preflight")
                            self._write_fence(request, "processing", step="revive:request")
                            try:
                                reply = self._call(["revive"], 25)
                            except SupervisorError as error:
                                raise SupervisorError(
                                    "复活结果无法确认，任务未执行。", uncertain=True, retain_lease=True
                                ) from error
                            if reply.get("ok") is not True:
                                self._ensure_lua_released(request, "revive:failed")
                                raise SupervisorError("任务未执行：" + _error_text(reply))
                            outcome = _dictionary(reply.get("data"))
                            if outcome.get("status") not in {"revived", "already_alive"}:
                                raise SupervisorError(
                                    "复活结果无法确认，任务未执行。", uncertain=True, retain_lease=True
                                )
                        message = self._run_quest(request, quest, self._inspect_quest(quest))
        except OSError:
            return QuestResult("任务状态文件读写失败，结果未知，已停下；请人工核查。", "unknown")
        except SupervisorError as error:
            if error.uncertain:
                self._write_fence(request, "unknown", step="unknown", message=error.message)
            else:
                self._write_fence(request, "completed", step="stopped", message=error.message)
            return QuestResult(error.message, "unknown" if error.uncertain else "blocked")
        self._write_fence(request, "completed", step="reply", message=message)
        return message

    @staticmethod
    def _reply_text(
        request: QuestRequest,
        message: str,
        created_ms: int | None = None,
        *,
        outcome: str | None = None,
    ) -> str:
        sender = request.sender.replace("\r", "").replace("\n", "").replace("\x00", "")
        run_id = request.run_id.replace("\r", "").replace("\n", "").replace("\x00", "")
        message = message.replace("\r", "").replace("\x00", "").strip()
        first, separator, rest = message.partition("\n")
        reply_created_ms = int(time.time() * 1000) if created_ms is None else created_ms
        header = f"run_id={run_id}\ncreated_ms={reply_created_ms}\nsender={sender}\n"
        if outcome is not None:
            header += f"outcome={outcome}\n"
        header += f"message={first}\n"
        return header + (rest + "\n" if separator else "")

    def _advancement_outcome(self, request: QuestRequest) -> str:
        path = self._fence_path(request)
        if not path.is_file():
            return "stopped" if self._request_error(request) is not None else "unknown"
        try:
            fence = json.loads(path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError, UnicodeError):
            return "unknown"
        if (
            not isinstance(fence, dict)
            or fence.get("id") != request.request_id
            or fence.get("sender") != request.sender
        ):
            return "unknown"
        status = fence.get("status")
        if status in {"unknown", "processing"}:
            return "unknown"
        if status == "completed" and fence.get("step") == "reply":
            return "succeeded"
        if status == "completed" and fence.get("step") == "stopped":
            return "stopped"
        return "unknown"

    def _write_reply(
        self,
        slot: int,
        request: QuestRequest,
        message: str,
        root: Path | None = None,
        *,
        outcome: str | None = None,
    ) -> None:
        reply_root = root or self.root
        if reply_root == self.advancement_root and outcome is None:
            outcome = self._advancement_outcome(request)
        path = reply_root / f"slot{slot}.reply"
        temporary = reply_root / f"slot{slot}.reply.tmp"
        temporary.write_text(self._reply_text(request, message, outcome=outcome), encoding="utf-8")
        temporary.replace(path)

    def _recover_interrupted(self, slot: int, processing: Path, root: Path | None = None) -> None:
        reply_root = root or self.root
        try:
            request = parse_request(processing)
        except SupervisorError:
            processing.unlink(missing_ok=True)
            return
        invalid = self._request_error(request)
        if invalid is not None:
            if reply_root == self.advancement_root:
                self._write_reply(slot, request, invalid, reply_root)
            processing.unlink(missing_ok=True)
            return
        previous = self._read_fence(request)
        fallback = "上次任务操作中断，结果未知，为避免重复操作未重放；请先查看任务状态后用新请求继续。"
        if reply_root == self.advancement_root and (
            previous is None or previous.get("status") != "completed"
        ):
            message = (
                cast(str, previous["message"])
                if isinstance(previous, dict) and isinstance(previous.get("message"), str)
                else fallback
            )
            self._write_fence(request, "unknown", step="interrupted", message=message)
        elif previous is not None and isinstance(previous.get("message"), str):
            message = cast(str, previous["message"])
        else:
            message = fallback
            self._write_fence(request, "unknown", step="interrupted", message=message)
        self._write_reply(slot, request, message, root)
        processing.unlink(missing_ok=True)

    def _poll_root(self, root: Path, *, first_job_only: bool = False) -> int:
        root.mkdir(parents=True, exist_ok=True)
        handled = 0
        for slot in SLOTS:
            request_path = root / f"slot{slot}.request"
            processing = root / f"slot{slot}.processing"
            reply = root / f"slot{slot}.reply"
            if reply.exists():
                if processing.exists() and processing not in self.active:
                    processing.unlink(missing_ok=True)
                continue
            if processing.exists() and processing not in self.active:
                self._recover_interrupted(slot, processing, root)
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
                first_job_direction = direction_from_selector(request.selector)
                advancement_outcome = None
                if first_job_only and first_job_direction is None:
                    message = "一转任务槽只接受 first-job 方向请求，未执行。"
                    advancement_outcome = "stopped"
                elif not first_job_only and first_job_direction is not None:
                    message = "普通任务槽不接受一转请求；请使用 advancement start，未执行。"
                else:
                    message = self.process(request)
                self._write_reply(slot, request, message, root, outcome=advancement_outcome)
                processing.unlink(missing_ok=True)
                handled += 1
            except SupervisorError as error:
                try:
                    request = parse_request(processing)
                except SupervisorError:
                    processing.unlink(missing_ok=True)
                else:
                    self._write_reply(slot, request, error.message, root)
                    processing.unlink(missing_ok=True)
                    handled += 1
            finally:
                self.active.discard(processing)
        return handled

    def poll_once(self) -> int:
        return self._poll_root(self.root) + self._poll_root(self.advancement_root, first_job_only=True)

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
