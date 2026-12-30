#!/usr/bin/env python3
"""提供只读任务列表，并通过固定槽回复聊天查询。"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
from typing import cast

from .bot_management import bot_root
from .catalog import Catalog
from .errors import JsonObject
from .quest_catalog import QuestCatalog, QuestRecord


SLOTS = range(1, 9)
MAX_REQUEST_BYTES = 16 * 1024
MAX_REQUEST_AGE_MS = 5 * 60 * 1000
CLI = "/usr/local/bin/beidou-pilot"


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


Runner = Callable[[list[str], float], JsonObject]


def run_cli(arguments: list[str], timeout: float) -> JsonObject:
    try:
        result = subprocess.run(
            [CLI, "--json", *arguments],
            text=True,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as error:
        raise SupervisorError("客户端查询超时。") from error
    except OSError as error:
        raise SupervisorError("客户端命令不可用。") from error
    try:
        response = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise SupervisorError("客户端命令没有返回可核对结果。") from error
    if not isinstance(response, dict):
        raise SupervisorError("客户端命令结果格式无效。")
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
        quest_catalog: QuestCatalog | None = None,
        catalog: Catalog | None = None,
        read_only: bool = False,
    ) -> None:
        self.client_root = client_root
        configured = os.environ.get("BEIDOU_QUEST_ROOT")
        self.root = quest_root or (Path(configured) if configured else bot_root(client_root) / "quest")
        self.runner = runner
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
        response = self.runner(["inspect", subject], 10)
        if response.get("ok") is not True:
            raise SupervisorError(_error_text(response))
        data = response.get("data")
        if not isinstance(data, dict):
            raise SupervisorError("客户端结果缺少数据。")
        return cast(JsonObject, data)

    def _quest_data(self) -> QuestCatalog:
        if self.quest_catalog is None:
            self.quest_catalog = QuestCatalog(self.client_root)
        return self.quest_catalog

    def _static_data(self) -> Catalog:
        if self.catalog is None:
            self.catalog = Catalog(self.client_root)
        return self.catalog

    def _quest_records(self) -> tuple[dict[int, QuestState], bool]:
        data = self._inspect("quests")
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
        character = self._inspect("character").get("character")
        if not isinstance(character, dict):
            raise SupervisorError("角色状态不可用，已停下。")
        return cast(JsonObject, character)

    def _inventory_counts(self) -> dict[int, int]:
        inventory = self._inspect("inventory")
        items, equipped = inventory.get("items"), inventory.get("equipped")
        if (
            inventory.get("native_values_valid") is not True
            or not isinstance(items, list)
            or not isinstance(equipped, list)
        ):
            raise SupervisorError("背包状态不可用，已停下。")
        counts: dict[int, int] = {}
        for item in [*items, *equipped]:
            if not isinstance(item, dict):
                continue
            item_id, quantity = item.get("item_id"), item.get("quantity")
            if isinstance(item_id, int) and isinstance(quantity, int) and quantity > 0:
                counts[item_id] = counts.get(item_id, 0) + quantity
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
        catalog = self._quest_data()
        records, incomplete = self._quest_records()
        inventory = self._inventory_counts()
        character = self._character()
        available = []
        if not incomplete:
            available = [
                quest
                for quest in catalog.entries()
                if quest.quest_id not in records
                and quest.start_npc is not None
                and self._eligible(quest, character, records, inventory)
            ]
        return records, inventory, available, incomplete

    def structured_list(self) -> JsonObject:
        records, _, available, incomplete = self._observe()
        catalog = self._quest_data()
        accepted = []
        for quest_id, state in sorted(records.items()):
            if state.state != "started" or catalog.is_internal_counter(quest_id):
                continue
            quest = catalog.get(quest_id)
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
