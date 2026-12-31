"""只读主控现场和两代 Hunt 采样；不持有游戏控制权。"""

import json
import os
from pathlib import Path
import stat
from uuid import uuid4

from ..bridge import BridgeClient, script_by_id
from ..coop_protocol import is_hunt_sample, support_snapshot, valid_battlefield, valid_intent, validate_event
from ..errors import ClientError, JsonObject

FRESH_MS = 2500
COORDINATION = frozenset(
    "schema sample_seq character_id policy eligible reason request_id goal_id party_status party_id party_generation "
    "party_member_ids terrain_left terrain_right visible_ids players_complete applied platform_version terrain_version "
    "advisory_version".split()
)
APPLIED = frozenset(
    "session_id character_id request_id party_id party_generation participants goal_id map_id scene_generation epoch "
    "generation revision phase result lease_until_ms x_min x_max x_max_inclusive assist_px hunt_version reason "
    "terrain_version platforms advisory".split()
)


def publication(path: Path) -> tuple[JsonObject, int] | None:
    """读取同一个文件描述符的内容和发布时间；拒绝链接和非常规文件。"""
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
            info = os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size > 1024 * 1024:
                return None
            data = json.loads(file.read(info.st_size))
    except (OSError, ValueError, RecursionError):
        # 文件尚未出现、轮转或损坏都不能刷新上一份状态。
        return None
    if isinstance(data, dict):
        return data, info.st_mtime_ns // 1_000_000
    return None


def observation(
    bridge: BridgeClient, folder: Path, machine: JsonObject, character_id: int, now: int
) -> JsonObject | None:
    published = publication(folder / "state.json")
    if not published:
        return None
    state, stamp = published
    session = state.get("session_id")
    sample = state.get("coordination")
    if (
        not 0 <= now - stamp < FRESH_MS
        or state.get("mode") != "agent"
        or not isinstance(session, str)
        or not isinstance(sample, dict)
        or sample.get("character_id") != character_id
    ):
        return None
    try:
        native = bridge.snapshot()
    except ClientError:
        return None  # 尚未入图、原生桥过期或运行已变更。
    script = script_by_id(native, session)
    actor = native.get("character")
    if (
        not native["ready"]
        or native["run_id"] != machine["runId"]
        or not actor
        or actor["id"] != character_id
        or not script
        or script["status"] != "running"
        or native["map_id"] != state.get("map_id")
        or native["scene_generation"] != state.get("scene_generation")
    ):
        return None
    source = {**machine, "instanceId": native["instance_id"], "characterId": character_id, "sessionId": session}
    coordination = {k: sample[k] for k in COORDINATION & sample.keys()}
    applied = coordination.get("applied")
    if isinstance(applied, dict):
        coordination["applied"] = {k: applied[k] for k in APPLIED & applied.keys()}
    seq = sample.get("sample_seq")
    event = {
        "v": 1,
        "messageId": f"state-{session}-{seq}",
        "source": source,
        "context": {},
        "sequence": seq,
        "observedAt": stamp,
        "expiresAt": stamp + FRESH_MS,
        "payload": {
            "mapId": native["map_id"],
            "sceneGeneration": native["scene_generation"],
            "x": state.get("x"),
            "y": state.get("y"),
            "coordination": coordination,
        },
    }
    support = support_snapshot(state.get("support"))
    if support:
        event["payload"]["support"] = support
    if not validate_event("state.update", event, {"binding": source, "now": now})["ok"]:
        return None
    if support and valid_battlefield(state.get("battlefield"), coordination.get("terrain_version")):
        event["payload"]["battlefield"] = state["battlefield"]
        if valid_intent(state.get("intent"), event["payload"]):
            event["payload"]["intent"] = state["intent"]
    return event


def cursor_key(point: JsonObject) -> str:
    return f"{point['run']}:{point['character_id']}:{point['map_id']}:{point['scene_generation']}"


class HuntReader:
    """每个连接从服务端水位恢复，只保留两代文件的字节位置和一个待确认批次。"""

    def __init__(self, folder: Path, character_id: int, cursors: dict[str, int]):
        self.folder = folder
        self.character_id = character_id
        self.cursors = cursors.copy()
        self.rescanned = False
        self.offsets: dict[int, int] = {}
        self.pending: list[JsonObject] = []
        self.message_id = ""

    def poll(self) -> list[JsonObject]:
        if self.pending:
            return self.pending
        seen = set()
        for name in ("hunt.1.jsonl", "hunt.jsonl"):
            try:
                fd = os.open(self.folder / name, os.O_NOFOLLOW | os.O_NONBLOCK | os.O_RDONLY)
            except OSError:
                continue
            with os.fdopen(fd, "rb") as file:
                info = os.fstat(fd)
                if not stat.S_ISREG(info.st_mode) or info.st_size > 2 * 1024 * 1024:
                    continue
                inode = info.st_ino
                seen.add(inode)
                start = self.offsets.get(inode, 0)
                if start > info.st_size:
                    start = 0
                file.seek(start)
                for _ in range(256):
                    line = file.readline()
                    if not line.endswith(b"\n"):
                        break  # 半行留待追加，轮转也不拼接不同文件。
                    try:
                        point = json.loads(line) if len(line) <= 32768 else None
                    except (ValueError, RecursionError):
                        point = None
                    if isinstance(point, dict):
                        # 本机复盘含接收者身份，只上传原有采样投影；其他未知字段仍由协议拒绝。
                        for field in (
                            "map_name",
                            "skill_name",
                            "max_hp",
                            "max_mp",
                            "buff_stats",
                            "assists",
                            "assist_dropped",
                            "order_version",
                            "verdict",
                        ):
                            point.pop(field, None)
                    if is_hunt_sample(point) and point["character_id"] == self.character_id:
                        if point["seq"] <= self.cursors.get(cursor_key(point), 0):
                            self.offsets[inode] = file.tell()
                            continue
                        if self.pending and (
                            file.tell() - start > 64 * 1024
                            or any(point[k] != self.pending[0][k] for k in ("run", "map_id", "scene_generation"))
                        ):
                            break
                        self.pending.append(point)
                    self.offsets[inode] = file.tell()
                    if len(self.pending) == 64:
                        break
            if self.pending:
                self.message_id = uuid4().hex
                return self.pending
        self.offsets = {k: v for k, v in self.offsets.items() if k in seen}
        return []

    def acknowledge(self, ack: JsonObject) -> bool:
        """连续游标以外只核销本批逐条确认项，不能猜测缺口已经提交。"""
        cursor, committed = ack.get("cursor"), ack.get("committed")
        if (
            ack.get("ok") is not True
            or type(cursor) is not int
            or cursor < 0
            or not isinstance(committed, list)
            or not all(type(seq) is int for seq in committed)
        ):
            return False
        left = [point for point in self.pending if point["seq"] > cursor and point["seq"] not in committed]
        if len(left) == len(self.pending):
            return False
        key = cursor_key(self.pending[0])
        self.pending = left
        self.message_id = uuid4().hex
        if not self.rescanned and cursor < self.cursors.get(key, 0):
            # 服务端清空后新点能单独提交，但连续水位会回退。核销本批后废弃旧快照，
            # 每次连接只回看一次两代原件，避免缺口或反复拒写触发循环重放。
            self.rescanned = True
            self.offsets.clear()
            self.cursors.clear()
        self.cursors[key] = cursor
        if len(self.cursors) > 12:
            self.cursors.pop(next(iter(self.cursors)))
        return True
