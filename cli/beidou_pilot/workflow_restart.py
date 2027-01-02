"""工作流重建只交接持续猎令。宿主在旧容器停稳后执行，不依赖客户端包或运行快照。"""

from __future__ import annotations

import json
from pathlib import Path
import re
import stat
import sys
from typing import TYPE_CHECKING, TypedDict, cast

if TYPE_CHECKING:
    from .errors import JsonObject


OFFER = "state/workflow-hunt.json"
STOP = "state/workflow-hunt.stop"
RESUME = "workflow-resume.json"
RUN = r"[0-9]{8}T[0-9]{6}\.[0-9]+Z"
SESSION = r"[0-9a-f]{32}"


class Offer(TypedDict):
    run_id: str
    session: str
    restart_hunt: JsonObject


class Resume(TypedDict):
    run_id: str
    source_run_id: str
    restart_hunt: JsonObject


def valid_hunt(hunt: object, cid: int | None) -> bool:
    if not isinstance(hunt, dict) or hunt.keys() - {
        "request_id",
        "character_id",
        "map_id",
        "management",
        "skill_id",
        "area_skill_id",
        "mob_ids",
        "avoid_damage",
    }:
        return False
    if (
        type(hunt.get("character_id")) is not int
        or hunt["character_id"] != cid
        or not 0 < hunt["character_id"] < 2**31
        or type(hunt.get("map_id")) is not int
        or not 0 <= hunt["map_id"] < 2**31
        or type(hunt.get("avoid_damage")) is not bool
        or not isinstance(hunt.get("request_id"), str)
        or not re.fullmatch(SESSION + r"|chat(?:_[0-9]{1,20}){4}", hunt["request_id"])
        or not isinstance(hunt.get("management"), str)
        or not re.fullmatch(r"hunt(?:,[a-z_]+)*:(?:0|[0-9]{3}):[0-9a-f]{16}", hunt["management"])
    ):
        return False
    skills = [hunt[key] for key in ("skill_id", "area_skill_id") if key in hunt]
    if any(type(skill) is not int or not 0 < skill < 2**31 for skill in skills) or len(skills) != len(set(skills)):
        return False
    if "mob_ids" in hunt:
        if not isinstance(hunt["mob_ids"], str):
            return False
        parts = hunt["mob_ids"].split(",", 32)
        if (
            len(parts) > 32
            or len(set(parts)) != len(parts)
            or not all(re.fullmatch(r"[1-9][0-9]{0,9}", part) and int(part) < 2**31 for part in parts)
        ):
            return False
    return True


def _small(path: Path) -> str:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > 4096 or path.resolve() != path:
        raise ValueError("交接文件不是本目录内的普通小文件。")
    return path.read_text(encoding="utf-8")


def _read(path: Path, run: str, cid: int | None) -> JsonObject | None:
    try:
        data = json.loads(_small(path))
    except FileNotFoundError:
        return None
    except (OSError, ValueError, RecursionError) as error:
        print(f"忽略无效的工作流交接：{type(error).__name__}", file=sys.stderr)
        return None
    if isinstance(data, dict) and data.get("run_id") == run and valid_hunt(data.get("restart_hunt"), cid):
        return data
    return None


def read_offer(root: Path, run: str, cid: int) -> Offer | None:
    data = _read(root / OFFER, run, cid)
    if (
        data
        and data.keys() == {"run_id", "session", "restart_hunt"}
        and isinstance(data["session"], str)
        and re.fullmatch(SESSION, data["session"])
    ):
        return cast(Offer, data)
    return None


def _superseded(queue: Path, session: str, hunt: JsonObject) -> bool:
    # .cmd 可与同槽已认领的 .processing 并存；不消费或重绑旧邮箱，回执仍由 Lua 处理。
    slots = [f"slot{i}.{ext}" for i in range(1, 9) for ext in ("cmd", "processing")]
    for name in [*slots, "pending.processing"]:
        try:
            text = _small(queue / name)
        except FileNotFoundError:
            continue
        fields = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
        if fields.get("session_id") != session or fields.get("character_id") != str(hunt["character_id"]):
            continue
        if fields.get("kind") in ("status", "revive"):
            continue
        if fields.get("kind") == "stop" and fields.get("if_request_id", hunt["request_id"]) != hunt["request_id"]:
            continue
        return True
    return False


def transfer(source: Path, target: Path, queue: Path, cid: int, config: JsonObject) -> str | None:
    """生命周期锁内，仅为刚停下的运行和刚创建的直接后继签发一次。"""
    try:
        data = read_offer(source, source.name, cid)
        if not data:
            return None
        hunt, session = data["restart_hunt"], data["session"]
        if (
            source == target
            or source.parent != target.parent
            or config.get("characterId") != cid
            or config.get("revision") != hunt["management"]
            or not isinstance(config.get("enabled"), list)
            or "hunt" not in config["enabled"]
            or target.resolve() != target
        ):
            return None
        try:
            if _small(source / STOP) == session + "\n":
                return None
        except FileNotFoundError:
            pass
        if _superseded(queue, session, hunt):
            return None
        with (target / RESUME).open("x", encoding="utf-8") as stream:
            json.dump({"run_id": target.name, "source_run_id": source.name, "restart_hunt": hunt}, stream)
        return cast(str, hunt["request_id"])
    except (OSError, ValueError) as error:
        print(f"工作流重建未交接猎令：{type(error).__name__}", file=sys.stderr)
        return None


def read_resume(root: Path, run: str, cid: int | None) -> Resume | None:
    data = _read(root / RESUME, run, cid)
    if (
        data
        and data.keys() == {"run_id", "source_run_id", "restart_hunt"}
        and isinstance(data["source_run_id"], str)
        and re.fullmatch(RUN, data["source_run_id"])
        and data["source_run_id"] != run
    ):
        return cast(Resume, data)
    return None


if __name__ == "__main__":
    _, source, target, queue, cid = sys.argv
    print(transfer(Path(source), Path(target), Path(queue), int(cid), json.load(sys.stdin)) or "")
