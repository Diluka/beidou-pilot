"""提交冒险家一转方向请求，并读取常驻任务监督器的结果。"""

from dataclasses import dataclass
import math
import os
from pathlib import Path
import time
import uuid

from .errors import ClientError, JsonObject


REQUEST_PREFIX = "first-job:"
SLOTS = range(1, 9)


@dataclass(frozen=True)
class FirstJobPlan:
    target_job: int
    min_level: int
    map_id: int
    npc_id: int


PLANS = {
    "warrior": FirstJobPlan(100, 10, 102000003, 1022000),
    "magician": FirstJobPlan(200, 8, 101000003, 1032001),
    "bowman": FirstJobPlan(300, 10, 100000201, 1012100),
    "thief": FirstJobPlan(400, 10, 103000003, 1052001),
    "pirate": FirstJobPlan(500, 10, 120000101, 1090000),
}


def direction_from_selector(value: str) -> str | None:
    if not value.startswith(REQUEST_PREFIX):
        return None
    return value[len(REQUEST_PREFIX) :]


def _advancement_root(root: Path) -> Path:
    configured = os.environ.get("BEIDOU_QUEST_ROOT")
    return Path(configured).parent / "advancement" if configured else root / "bot/advancement"


def _reply(path: Path, request_id: str, run_id: str) -> JsonObject | None:
    if not path.is_file():
        return None
    fields: dict[str, str] = {}
    message_lines: list[str] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if message_lines:
            message_lines.append(line)
            continue
        key, separator, value = line.partition("=")
        if separator and key in {"run_id", "created_ms", "sender", "outcome", "message"} and key not in fields:
            fields[key] = value
            if key == "message":
                message_lines.append(value)
            continue
        raise ClientError("advancement_reply_invalid", "转职任务结果格式无效，未删除结果文件。")
    if (
        set(fields) != {"run_id", "created_ms", "sender", "outcome", "message"}
        or not fields["created_ms"].isdecimal()
        or fields["outcome"] not in {"succeeded", "stopped", "unknown"}
    ):
        raise ClientError("advancement_reply_invalid", "转职任务结果字段不完整，未删除结果文件。")
    if fields["run_id"] != run_id or fields["sender"] != "first-job:" + request_id:
        raise ClientError("advancement_reply_identity", "转职任务结果身份不匹配，未删除结果文件。")
    return {
        "status": fields["outcome"],
        "request_id": request_id,
        "message": "\n".join(message_lines).strip(),
        "created_ms": int(fields["created_ms"]),
    }


def result(root: Path, request_id: str, slot: int, run_id: str) -> JsonObject:
    if slot not in SLOTS or not request_id or not run_id:
        raise ClientError("usage", "转职结果需要有效的 request_id、slot 和当前 run_id。")
    reply = _advancement_root(root) / f"slot{slot}.reply"
    value = _reply(reply, request_id, run_id)
    if value is None:
        return {"status": "pending", "request_id": request_id, "slot": slot}
    reply.unlink()
    return {**value, "slot": slot}


def start(root: Path, direction: str, run_id: str) -> JsonObject:
    if direction not in PLANS:
        raise ClientError("usage", "一转方向必须是 warrior、magician、bowman、thief 或 pirate。")
    if not run_id:
        raise ClientError("client_identity_unavailable", "当前客户端 run_id 不可用，未提交转职任务。")
    request_id = uuid.uuid4().hex
    sender = "first-job:" + request_id
    created_ms = int(time.time() * 1000)
    content = (
        f"id={request_id}\n"
        f"sender={sender}\n"
        f"selector={REQUEST_PREFIX}{direction}\n"
        f"created_ms={created_ms}\n"
        f"run_id={run_id}\n"
    )
    advancement_root = _advancement_root(root)
    advancement_root.mkdir(parents=True, exist_ok=True)
    temporary = advancement_root / f".first-job-{os.getpid()}-{request_id}.request"
    temporary.write_text(content, encoding="utf-8")
    slot = None
    try:
        for candidate in SLOTS:
            if any(
                (advancement_root / f"slot{candidate}.{suffix}").exists()
                for suffix in ("request", "processing", "reply")
            ):
                continue
            try:
                os.link(temporary, advancement_root / f"slot{candidate}.request")
            except FileExistsError:
                continue
            slot = candidate
            break
    finally:
        temporary.unlink(missing_ok=True)
    if slot is None:
        raise ClientError("advancement_queue_full", "转职任务槽位已满，未提交。")
    return {
        "status": "pending",
        "request_id": request_id,
        "slot": slot,
        "direction": direction,
    }


def wait(root: Path, request_id: str, slot: int, seconds: float, run_id: str) -> JsonObject:
    if not math.isfinite(seconds) or seconds < 0 or seconds > 900:
        raise ClientError("usage", "转职等待秒数须在 0 到 900 之间。")
    deadline = time.monotonic() + seconds
    while True:
        value = result(root, request_id, slot, run_id)
        if value["status"] != "pending" or time.monotonic() >= deadline:
            return value
        time.sleep(0.2)
