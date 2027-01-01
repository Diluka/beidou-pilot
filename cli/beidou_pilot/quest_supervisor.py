"""提供只读任务列表，并通过固定槽回复聊天查询。"""

from __future__ import annotations

from dataclasses import dataclass
import fcntl
import os
from pathlib import Path
import time
from typing import cast

from . import client_views
from .bot_management import bot_root
from .bridge import BridgeCharacter
from .catalog import Catalog
from .errors import ClientError, JsonObject
from .quest_catalog import QuestCatalog, QuestRecord


SLOTS = range(1, 9)
MAX_REQUEST_BYTES = 16 * 1024
MAX_REQUEST_AGE_MS = 5 * 60 * 1000


@dataclass(frozen=True)
class QuestRequest:
    request_id: str
    sender: str
    selector: str
    created_ms: int
    run_id: str


@dataclass(frozen=True)
class QuestState:
    state: str
    progress: str | None


class SupervisorError(Exception):
    pass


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


class QuestSupervisor:
    def __init__(
        self,
        client_root: Path,
        quest_root: Path | None = None,
        quest_catalog: QuestCatalog | None = None,
        catalog: Catalog | None = None,
        read_only: bool = False,
    ) -> None:
        self.client_root = client_root
        configured = os.environ.get("BEIDOU_QUEST_ROOT")
        self.root = quest_root or (Path(configured) if configured else bot_root(client_root) / "quest")
        self.quest_catalog = quest_catalog
        self.catalog = catalog
        if read_only:
            return
        self.root.mkdir(parents=True, exist_ok=True)
        self.lock_file = (self.root / ".supervisor.lock").open("a+", encoding="utf-8")
        try:
            fcntl.flock(self.lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            self.lock_file.close()
            raise SupervisorError("已有任务查询服务持有该角色固定槽，已停止第二实例。") from error

    def _inspect(self, subject: str) -> JsonObject:
        try:
            return client_views.read(self.client_root, lambda backend: client_views.inspect(backend, subject))
        except ClientError as error:
            raise SupervisorError(f"{error.code}: {error.message}") from error

    def _quest_data(self) -> QuestCatalog:
        if self.quest_catalog is None:
            self.quest_catalog = QuestCatalog(self.client_root)
        return self.quest_catalog

    def _static_data(self) -> Catalog:
        if self.catalog is None:
            self.catalog = Catalog(self.client_root)
        return self.catalog

    @staticmethod
    def _quest_records(data: JsonObject) -> tuple[dict[int, QuestState], bool]:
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
                or state not in ("started", "completed", "unknown", "not_in_client_records")
                or (progress is not None and not isinstance(progress, str))
            ):
                raise SupervisorError("当前任务列表包含无法识别的记录，已停下。")
            result[quest_id] = QuestState(cast(str, state), cast(str | None, progress))
        return result, bool(unavailable)

    def _character(self) -> JsonObject:
        character = self._inspect("character").get("character")
        if not isinstance(character, dict):
            raise SupervisorError("角色状态不可用，已停下。")
        return cast(JsonObject, character)

    @staticmethod
    def _inventory_counts(inventory: JsonObject, *, unknown: set[int] | None = None) -> dict[int, int] | None:
        items, equipped = inventory.get("items"), inventory.get("equipped")
        if (
            inventory.get("native_values_valid") is not True
            or not isinstance(items, list)
            or not isinstance(equipped, list)
        ):
            return None
        counts: dict[int, int] = {}
        for item in [*items, *equipped]:
            item_id, quantity = (item.get("item_id"), item.get("quantity")) if isinstance(item, dict) else (None, None)
            if type(item_id) is not int or item_id <= 0:
                if unknown is not None:
                    return None
            elif type(quantity) is int and quantity >= 0:
                counts[item_id] = counts.get(item_id, 0) + quantity
            elif unknown is not None:
                # 已用尽的飞镖数量可为 0；未知数量只影响依赖这个物品的前置条件。
                unknown.add(item_id)
        return counts

    def _eligible(
        self,
        quest: QuestRecord,
        character: JsonObject,
        records: dict[int, QuestState],
        inventory: dict[int, int],
    ) -> bool:
        if quest.accept_unsupported or quest.accept_info_numbers:
            return False
        job, level = character.get("job"), character.get("level")
        if not isinstance(job, int) or not isinstance(level, int):
            raise SupervisorError("角色职业或等级不可用，已停下。")
        if quest.jobs and job not in quest.jobs:
            return False
        if quest.min_level is not None and level < quest.min_level:
            return False
        if quest.max_level is not None and level > quest.max_level:
            return False
        for prerequisite in quest.prerequisites:
            actual = records.get(prerequisite.quest_id)
            matched = prerequisite.state == 2 and actual is not None and actual.state == "completed"
            matched = matched or prerequisite.state == 1 and actual is not None and actual.state == "started"
            matched = matched or prerequisite.state == 0 and actual is None
            if not matched:
                return False
        for required in quest.accept_items:
            current = inventory.get(required.item_id, 0)
            if required.count > 0 and current < required.count:
                return False
            if required.count <= 0 and current > 0:
                return False
        return True

    def _objective_status(self, quest: QuestRecord, state: QuestState, inventory: dict[int, int]) -> str:
        blockers = quest.completion_unsupported
        if quest.completion_info_numbers:
            blockers += ("infoNumber",)
        if blockers:
            return "进行中；完成条件暂不支持：" + "、".join(blockers)
        mobs = tuple(objective for objective in quest.objectives if objective.kind == "mob")
        items = tuple(objective for objective in quest.objectives if objective.kind == "item")
        mob_counts: list[int] = []
        if mobs:
            raw = state.progress
            if not isinstance(raw, str) or not raw.isdecimal():
                return "进行中；击杀进度原文无法解析"
            if len(mobs) == 1:
                mob_counts = [int(raw)]
            elif len(raw) == len(mobs) * 3:
                mob_counts = [int(raw[index : index + 3]) for index in range(0, len(raw), 3)]
            else:
                return "进行中；多目标击杀进度编码暂不能确认"
        complete = True
        parts: list[str] = []
        static = self._static_data()
        for objective, current in zip(mobs, mob_counts, strict=True):
            name = static.monster_name(objective.target_id) or str(objective.target_id)
            parts.append(f"{name} {current}/{objective.count}")
            if current < objective.count:
                complete = False
        for objective in items:
            current = inventory.get(objective.target_id, 0)
            name = static.item_name(objective.target_id) or str(objective.target_id)
            if objective.count <= 0:
                parts.append(f"{name} 当前 {current}（要求不持有）")
                if current > 0:
                    complete = False
                continue
            parts.append(f"{name} {current}/{objective.count}")
            if current < objective.count:
                complete = False
        summary = "，".join(parts) if parts else "对话目标待交付"
        return f"{'待交' if complete else '进行中'}；{summary}"

    def _observe(self) -> tuple[dict[int, QuestState], dict[int, int], list[QuestRecord], bool]:
        self._quest_data()
        records, incomplete = self._quest_records(self._inspect("quests"))
        inventory = self._inventory_counts(self._inspect("inventory"))
        if inventory is None:
            raise SupervisorError("背包状态不可用，已停下。")
        character = self._character()
        available = [] if incomplete else self._available(character, records, inventory)
        return records, inventory, available, incomplete

    def _available(
        self, character: JsonObject, records: dict[int, QuestState], inventory: dict[int, int]
    ) -> list[QuestRecord]:
        return [
            quest
            for quest in self._quest_data().entries()
            if quest.quest_id not in records
            and quest.start_npc is not None
            and self._eligible(quest, character, records, inventory)
        ]

    def list_from_snapshot(
        self, quests: JsonObject, inventory: JsonObject | None, character: BridgeCharacter
    ) -> JsonObject:
        """调用方已核对角色和场景；只消费本轮全栏样本，背包未知时仅列已接任务。"""
        records, incomplete = self._quest_records(quests)
        unknown: set[int] = set()
        counts = self._inventory_counts(inventory, unknown=unknown) if inventory is not None else None
        if incomplete or counts is None or not self._quest_data().list_complete:
            return self._structured(records, [], True)
        available = self._available({"job": character.get("job"), "level": character.get("level")}, records, counts)
        if unknown:
            available = [
                quest for quest in available if not any(item.item_id in unknown for item in quest.accept_items)
            ]
        return self._structured(
            records, available, bool(unknown) or any(s.state == "unknown" for s in records.values())
        )

    def structured_list(self) -> JsonObject:
        records, _, available, incomplete = self._observe()
        return self._structured(records, available, incomplete)

    def _structured(self, records: dict[int, QuestState], available: list[QuestRecord], incomplete: bool) -> JsonObject:
        catalog = self._quest_data()
        accepted = []
        for quest_id, state in sorted(records.items()):
            if state.state != "started" or catalog.is_internal_counter(quest_id):
                continue
            quest = catalog.get(quest_id)
            if quest is None:
                incomplete = True
            accepted.append({"id": quest_id, "name": quest.name if quest else "原版普通任务资料缺失"})
        return {
            "accepted": accepted,
            "available": [{"id": quest.quest_id, "name": quest.name} for quest in available],
            "incomplete": incomplete,
        }

    def _list_message(self) -> str:
        catalog = self._quest_data()
        records, inventory, available, records_incomplete = self._observe()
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
            started.append(f"{quest_id} {name}（{self._objective_status(quest, state, inventory)}）")
        if records_incomplete:
            unknown.append("客户端任务记录不完整，静态可接任务未列出")
        messages = ["已接任务：" + "；".join(started)] if started else []
        if available:
            messages.append("静态条件可接：" + "；".join(f"{quest.quest_id} {quest.name}" for quest in available))
        if unknown:
            messages.append("状态未知、未列出：" + "；".join(unknown))
        return "\n".join(messages) if messages else "当前没有已接任务，也没有可完整核验为可接的任务。"

    @staticmethod
    def _request_error(request: QuestRequest) -> str | None:
        current_run = os.environ.get("RUN_ID", "test-run")
        age = int(time.time() * 1000) - request.created_ms
        if request.run_id != current_run:
            return "任务请求来自旧客户端会话，未执行；请重新发送 #任务。"
        if age < 0 or age > MAX_REQUEST_AGE_MS:
            return "任务请求已过期，未执行；请重新发送 #任务。"
        return None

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
        self._write_reply(slot, request, "上次任务查询中断，请重新发送 #任务。")
        processing.unlink(missing_ok=True)

    def poll_once(self) -> int:
        self.root.mkdir(parents=True, exist_ok=True)
        handled = 0
        for slot in SLOTS:
            request_path = self.root / f"slot{slot}.request"
            processing = self.root / f"slot{slot}.processing"
            reply = self.root / f"slot{slot}.reply"
            if reply.exists():
                if processing.exists():
                    processing.unlink(missing_ok=True)
                continue
            if processing.exists():
                self._recover_interrupted(slot, processing)
                handled += 1
                continue
            if not request_path.exists():
                continue
            try:
                request_path.rename(processing)
            except FileNotFoundError:
                continue
            try:
                request = parse_request(processing)
            except SupervisorError:
                processing.unlink(missing_ok=True)
                continue
            message = self._request_error(request)
            if message is None:
                try:
                    message = "聊天只支持查询任务列表，请发送 #任务" if request.selector else self._list_message()
                except SupervisorError as error:
                    message = str(error)
            self._write_reply(slot, request, message)
            processing.unlink(missing_ok=True)
            handled += 1
        return handled

    def close(self) -> None:
        if not self.lock_file.closed:
            fcntl.flock(self.lock_file.fileno(), fcntl.LOCK_UN)
            self.lock_file.close()

    def __del__(self) -> None:
        lock_file = getattr(self, "lock_file", None)
        if lock_file is not None and not lock_file.closed:
            lock_file.close()
