"""协作 v1 的 JSON 边界。只核对调用方提供的身份、时钟和已提交游标，不做 IO。"""

import re
from typing import NotRequired, TypedDict

from .errors import JsonObject

UPSTREAM_EVENTS = (
    "session.hello",
    "presence.heartbeat",
    "state.update",
    "telemetry.samples",
    "assignment.result",
    "fact.observed",
    "barrier.ready",
    "fault.reported",
)
DOWNSTREAM_EVENTS = ("sync.snapshot", "assignment.update", "assignment.cancel")
CAPABILITIES = UPSTREAM_EVENTS[1:] + DOWNSTREAM_EVENTS[1:]
_CONNECTION = ("session.hello", "sync.snapshot", "presence.heartbeat", "telemetry.samples")
_RESULTS = ("accepted", "executing", "submitted", "observed", "rejected", "failed", "unknown", "released")


class Decision(TypedDict):
    ok: bool
    code: str
    message: NotRequired[JsonObject]


class ValidationOptions(TypedDict):
    binding: JsonObject
    now: int
    lastMessageId: NotRequired[str]
    lastSequence: NotRequired[int]
    serverId: NotRequired[str]
    context: NotRequired[JsonObject]
    assignment: NotRequired[JsonObject]
    capabilities: NotRequired[list[str]]


def _reject(code: str) -> Decision:
    return {"ok": False, "code": code}


def _integer(x, minimum=-9007199254740991):
    return (type(x) is int or isinstance(x, float) and x.is_integer()) and minimum <= x <= 9007199254740991


def supports_advisory(report: JsonObject) -> bool:
    version = report.get("advisory_version")
    return _integer(version) and version == 1


def _coordinate(x):
    return type(x) in (int, float) and abs(x) <= 2147483648


def _matches(x, pattern):
    return isinstance(x, str) and re.fullmatch(pattern, x) is not None


def _id(x):
    return _matches(x, r"[\w.:-]{1,160}")


_POINT = {"schema", "run", "seq", "ts_ms", "elapsed_ms", "character_id", "map_id", "scene_generation"}
_COUNTS = {"job", "skill", "hp", "mp", "exp", "mesos", "ammo", "potions", "attacks", "reward_seq", "reward_exp"}
_IDS = {"level", "weapon", "party_id", "party_generation", "platform"}
_TAGS = {"terrain_version", "equipment", "skill_profile", "roster"}
_SAMPLE = (
    _POINT
    | _COUNTS
    | _IDS
    | _TAGS
    | {
        "mode",
        "phase",
        "scope",
        "combat_task",
        "combat",
        "channel",
        "party_members",
        "rope",
        "gap",
        "x",
        "y",
        "policy",
        "positioning",
        "participant_count",
        "wall_precision_ms",
        "zone",
        "edges",
        "platforms",
        "mobs",
        "hp_margin",
        "heat",
    }
)


def _valid_heat(value: object, elapsed: int) -> bool:
    if not isinstance(value, dict) or value.keys() != {
        "from_ms",
        "to_ms",
        "other_players",
        "party_relation",
        "exp_sharing",
        "cells",
    }:
        return False
    start, end, cells = value["from_ms"], value["to_ms"], value["cells"]
    if (
        not _integer(start, 0)
        or not _integer(end, start)
        or end > elapsed
        or end - start > 300_000
        or value["other_players"] not in ("none", "seen", "incomplete")
        or value["party_relation"] not in ("teammate", "non_teammate", "mixed", "unknown")
        or value["exp_sharing"] != "unknown"
        or not isinstance(cells, list)
        or len(cells) > 32
    ):
        return False
    distinct = set()
    for row in cells:
        if not isinstance(row, list) or len(row) != 14 or not all(map(_integer, row)):
            return False
        (
            platform,
            left,
            right,
            exp_ms,
            exp,
            hp_ms,
            loss,
            mob_ms,
            count_ms,
            last_exp,
            last_hp,
            last_mob,
            recent_ms,
            recent_count,
        ) = row
        key = (platform, left, right)
        if (
            key in distinct
            or not 1 <= platform <= 256
            or not _coordinate(left)
            or not _coordinate(right)
            or left >= right
            or min(row[3:]) < 0
            or recent_ms > min(60_000, mob_ms)
            or recent_count > count_ms
            or recent_count > recent_ms * 512
            or count_ms > mob_ms * 512
        ):
            return False
        distinct.add(key)
        for ms, amount, last in ((exp_ms, exp, last_exp), (hp_ms, loss, last_hp), (mob_ms, count_ms, last_mob)):
            if ms > end - start or (not start <= last <= end if ms else amount != 0 or last != 0):
                return False
    return True


def _valid_combat(value: object) -> bool:
    if not isinstance(value, dict) or value.keys() != {"at_ms", "after_seq", "last_seq", "events"}:
        return False
    at, after, last, events = value["at_ms"], value["after_seq"], value["last_seq"], value["events"]
    if (
        not _integer(at, 1)
        or at > 8640000000000000
        or not _integer(after, 0)
        or not _integer(last, after)
        or not isinstance(events, list)
        or len(events) != last - after
        or len(events) > 32
    ):
        return False
    earliest = 1
    for offset, row in enumerate(events, 1):
        if not isinstance(row, list) or len(row) != 8 or not all(map(_integer, row)):
            return False
        seq, time, skill, damage, hits, misses, targets, unknown = row
        if (
            seq != after + offset
            or not earliest <= time <= at
            or skill < -1
            or not -1 <= targets <= 15
            or min(hits, misses, unknown) < 0
            or not hits <= damage <= hits * 2147483647
            or not max(0, targets) <= hits + misses + unknown <= max(0, targets) * 15
        ):
            return False
        earliest = time
    return True


def is_hunt_sample(value: object) -> bool:
    """与 Web 的 isHuntSample 同口径，网络额外拒绝白名单外的字段。"""
    s = value
    if (
        not isinstance(s, dict)
        or not _POINT <= s.keys()
        or not _integer(s["schema"])
        or s["schema"] != 1
        or not _matches(s["run"], r"[a-fA-F0-9]{32}:[1-9][0-9]{0,12}")
        or not all(_integer(s[k], 1) for k in ("character_id", "scene_generation", "seq", "ts_ms"))
        or s["ts_ms"] > 8640000000000000
        or s.get("wall_precision_ms", 1000) != 1000
        or not _integer(s["elapsed_ms"], 0)
        or not _integer(s["map_id"], 0)
    ):
        return False
    if "end_reason" in s:
        return (
            s.keys() <= _POINT | {"end_reason", "gap", "wall_precision_ms"}
            and isinstance(s.get("gap", False), bool)
            and _matches(s["end_reason"], r"[a-z0-9_:.-]{1,96}")
        )
    if (
        not s.keys() <= _SAMPLE
        or "channel" in s and (not _integer(s["channel"], 1) or s["channel"] > 20)
        or "combat" in s
        and not _valid_combat(s["combat"])
        or "hp_margin" in s
        and (not _integer(s["hp_margin"], 0) or not _integer(s.get("hp"), s["hp_margin"]))
        or "heat" in s
        and (not s.get("terrain_version") or not _valid_heat(s["heat"], s["elapsed_ms"]))
        or s.get("phase") not in ("fight", "travel", "wait", "paused", "unknown")
        or s.get("mode") not in ("solo", "party", "coordinated", "unknown")
        or s["mode"] == "coordinated"
        and "scope" not in s
        or s["mode"] in ("coordinated", "party")
        and "party_id" not in s
        or any(not _integer(s[k], 0) for k in _COUNTS & s.keys())
        or any(not _integer(s[k], 1) for k in _IDS & s.keys())
        or any(not isinstance(s[k], bool) for k in {"gap", "rope", "positioning"} & s.keys())
        or any(not _coordinate(s[k]) for k in {"x", "y"} & s.keys())
        or any(not _matches(s[k], r"[a-zA-Z0-9_:.-]{1,96}") for k in {"combat_task", "scope"} & s.keys())
        or any(not _matches(s[k], r"[a-zA-Z0-9_:.-]{1,32}") for k in _TAGS & s.keys())
        or s.get("policy", "free") not in ("free", "fixed", "experience")
        or "participant_count" in s
        and (s["mode"] != "coordinated" or not _integer(s["participant_count"], 2) or s["participant_count"] > 6)
        or "zone" in s
        and not _matches(s["zone"], r"[0-9:.,-]{1,1024}")
    ):
        return False
    if "party_members" in s:
        members = s["party_members"]
        if (
            s["mode"] not in ("party", "coordinated")
            or not isinstance(members, list)
            or not 1 <= len(members) <= 6
            or not all(_integer(member, 1) for member in members)
            or s["character_id"] not in members
            or members != sorted(set(members))
        ):
            return False
    for key, width, limit in (("edges", 2, 512), ("mobs", 3, 256), ("platforms", 5, 256)):
        rows = s.get(key, [])
        if not isinstance(rows, list) or len(rows) > limit:
            return False
        for row in rows:
            if not isinstance(row, list) or len(row) != width:
                return False
            if key == "edges" and not all(_integer(n, 1) and n <= 256 for n in row):
                return False
            if key == "mobs" and not (_integer(row[0], 0) and _integer(row[1], 1) and _integer(row[2], 1)):
                return False
            if key == "platforms" and not (
                _integer(row[0], 1) and all(map(_coordinate, row[1:4])) and row[1] <= row[2] and _integer(row[4], 0)
            ):
                return False
    return sum(row[2] for row in s.get("mobs", [])) <= 512


_BAND = {"x_min", "x_max", "x_max_inclusive", "assist_px"}
_PLAN = {
    "session_id",
    "character_id",
    "request_id",
    "goal_id",
    "map_id",
    "scene_generation",
    "party_id",
    "party_generation",
    "participants",
    "epoch",
    "generation",
    "revision",
    "phase",
    "lease_until_ms",
}


def _plan(a, extra):
    if not isinstance(a, dict):
        return False
    platform = "platforms" in a
    keys = _PLAN | ({"terrain_version", "platforms"} if platform else _BAND)
    if (
        not keys <= a.keys() <= keys | extra | {"advisory"}
        or "advisory" in a
        and (a["phase"] != "active" or a["advisory"] is not True)
        or not all(_id(a[k]) for k in ("session_id", "request_id", "goal_id"))
        or not all(
            _integer(a[k], 1)
            for k in (
                "character_id",
                "scene_generation",
                "party_id",
                "party_generation",
                "generation",
                "revision",
                "lease_until_ms",
            )
        )
        or not _integer(a["map_id"], 0)
        or not _matches(a["epoch"], r"[a-f0-9]{32}")
        or a["phase"] not in ("hold", "active", "release")
        or not _matches(a["participants"], r"[1-9][0-9]{0,15}(,[1-9][0-9]{0,15}){1,5}")
    ):
        return False
    members = list(map(int, a["participants"].split(",")))
    if a["character_id"] not in members or members != sorted(set(members)) or not _integer(members[-1]):
        return False
    if not platform:
        if not (
            _integer(a["x_min"])
            and _integer(a["x_max"])
            and isinstance(a["x_max_inclusive"], bool)
            and _integer(a["assist_px"], 0)
            and a["assist_px"] <= 20
        ):
            return False
        if a["phase"] == "active":
            return a["x_min"] < a["x_max"]
        return a["x_min"] == a["x_max"] == a["assist_px"] == 0 and not a["x_max_inclusive"]
    if (
        a["phase"] != "active"
        or not _matches(a["terrain_version"], r"t1-[a-f0-9]{8}")
        or not isinstance(a["platforms"], str)
        or len(a["platforms"]) > 480
    ):
        return False
    seen = set()
    for part in a["platforms"].split(","):
        if not _matches(part, r"[1-9][0-9]*:-?[0-9]+:-?[0-9]+"):
            return False
        index, left, right = map(int, part.split(":"))
        if part != f"{index}:{left}:{right}":
            return False
        if index in seen or index > 256 or not _coordinate(left) or not _coordinate(right) or left > right:
            return False
        seen.add(index)
    return True


_COORDINATION = {
    "schema",
    "sample_seq",
    "character_id",
    "policy",
    "eligible",
    "party_status",
    "party_id",
    "party_generation",
    "party_member_ids",
    "request_id",
    "goal_id",
    "reason",
    "terrain_left",
    "terrain_right",
    "players_complete",
    "visible_ids",
    "applied",
    "terrain_version",
    "platform_version",
    "advisory_version",
}


RESOURCES = ("hp", "max_hp", "mp", "max_mp")
_STATE_FIELDS = {"stat", "disease", "value", "source", "remaining_ms"}


def _int32(value):
    return _integer(value, -(2**31)) and value < 2**31


def support_snapshot(value: object) -> JsonObject | None:
    """本地按白名单取完整的资源组和状态列表；部分列表不能证明某个状态不存在。"""
    if not isinstance(value, dict) or value.get("activity") not in ("hunt", "idle", "busy"):
        return None
    result = {"activity": value["activity"]}
    if (
        all(_int32(value.get(k)) for k in RESOURCES)
        and 0 < value["hp"] <= value["max_hp"]
        and 0 <= value["mp"] <= value["max_mp"]
    ):
        result.update({k: value[k] for k in RESOURCES})
        if value.get("pressure") is True and value["activity"] == "hunt" and value["hp"] < value["max_hp"]:
            result["pressure"] = True
    states = value.get("states")
    if not isinstance(states, list) or len(states) > 32:
        return result
    seen = set()
    rows = []
    for row in states:
        if (
            not isinstance(row, dict)
            or not _matches(row.get("stat"), r"[A-Za-z][A-Za-z0-9_]{0,47}")
            or not isinstance(row.get("disease"), bool)
            or any(k in row and not _int32(row[k]) for k in ("value", "source", "remaining_ms"))
            or row.get("remaining_ms", 0) < 0
            or (row["disease"], row["stat"]) in seen
        ):
            return result
        seen.add((row["disease"], row["stat"]))
        rows.append({k: row[k] for k in _STATE_FIELDS & row.keys()})
    result["states"] = rows
    return result


def valid_battlefield(value: object, terrain: object) -> bool:
    """只接受本次地形的原始分组；不截断、合并或转发附加字段。"""
    if (
        not isinstance(value, dict)
        or value.keys() != {"terrain", "complete", "platform", "rows"}
        or not _matches(value["terrain"], r"t1-[a-f0-9]{8}")
        or value["terrain"] != terrain
        or not isinstance(value["complete"], bool)
        or not _integer(value["platform"], 0)
        or value["platform"] > 65535
        or not isinstance(value["rows"], list)
        or len(value["rows"]) > 96
    ):
        return False
    seen = set()
    total = 0
    for row in value["rows"]:
        if not isinstance(row, list) or len(row) != 3:
            return False
        platform, template, count = row
        if (
            not _integer(platform, -1)
            or platform > 65535
            or not _integer(template, 1)
            or template > 9_999_999
            or not _integer(count, 1)
            or total + count > 512
            or (platform, template) in seen
        ):
            return False
        total += count
        seen.add((platform, template))
    return True


INTENT_FIELDS = ("request_id", "goal_id", "version", "phase", "platform", "left", "right", "eta_ms", "damage", "heal")
_INTENT_BOUNDS = {
    "version": (1, 2_147_483_647),
    "platform": (1, 256),
    "left": (-32768, 32767),
    "right": (-32768, 32767),
    "eta_ms": (0, 60000),
    "damage": (0, 15),
    "heal": (0, 1),
}


def valid_intent(value: object, payload: JsonObject) -> bool:
    """仅绑定同一份已经校验的现场与狩猎请求。"""
    c = payload["coordination"]
    if (
        "battlefield" not in payload
        or payload["support"]["activity"] != "hunt"
        or not c["eligible"]
        or c["policy"] != "auto"
        or not isinstance(value, dict)
        or value.keys() != set(INTENT_FIELDS)
        or any(
            not _matches(value[k], r"[A-Za-z0-9_:-]{1,128}") or value[k] != c.get(k) for k in ("request_id", "goal_id")
        )
        or any(not _integer(value[k], low) or value[k] > high for k, (low, high) in _INTENT_BOUNDS.items())
        or not 0 <= value["right"] - value["left"] <= 400
        or value["damage"] + value["heal"] < 1
    ):
        return False
    if value["phase"] == "travel":
        return value["eta_ms"] > 0
    return (
        value["phase"] == "arrived" and value["eta_ms"] == 0 and payload["battlefield"]["platform"] == value["platform"]
    )


def _state(p, bot, seq):
    c = p.get("coordination")
    if (
        p.keys() - {"support", "battlefield", "intent"} != {"mapId", "sceneGeneration", "x", "y", "coordination"}
        or "support" in p
        and (p["support"] is None or support_snapshot(p["support"]) != p["support"])
        or not _integer(p["mapId"], 0)
        or not _integer(p["sceneGeneration"], 1)
        or not _coordinate(p["x"])
        or not _coordinate(p["y"])
        or not isinstance(c, dict)
        or not c.keys() <= _COORDINATION
        or c.get("schema") != 2
        or not _integer(c.get("sample_seq"))
        or c["sample_seq"] != seq
        or not _integer(c.get("character_id"))
        or c["character_id"] != bot["characterId"]
        or c.get("policy") not in ("auto", "off")
        or not isinstance(c.get("eligible"), bool)
        or c.get("party_status") not in ("joined", "none", "unknown")
        or any(c.get(k) is not None and not _id(c[k]) for k in ("request_id", "goal_id", "reason"))
        or any(c.get(k) is not None and not _integer(c[k], 1) for k in ("party_id", "party_generation"))
        or any(c.get(k) is not None and not _integer(c[k]) for k in ("terrain_left", "terrain_right"))
        or c.get("players_complete") is not None
        and not isinstance(c["players_complete"], bool)
        or c.get("platform_version") is not None
        and not (_integer(c["platform_version"]) and c["platform_version"] == 1)
        or "advisory_version" in c
        and not supports_advisory(c)
        or c.get("terrain_version") is not None
        and not _matches(c["terrain_version"], r"t1-[a-f0-9]{8}")
        or "battlefield" in p
        and ("support" not in p or not valid_battlefield(p["battlefield"], c.get("terrain_version")))
        or "intent" in p
        and not valid_intent(p["intent"], p)
    ):
        return False
    for key in ("party_member_ids", "visible_ids"):
        ids = c.get(key)
        if ids is not None and (
            not isinstance(ids, list)
            or key == "party_member_ids"
            and len(ids) > 6
            or not all(_integer(n, 1) for n in ids)
        ):
            return False
    ack = c.get("applied")
    return ack is None or (
        _plan(ack, {"result", "reason", "hunt_version"})
        and ack.get("result") in ("hold", "positioning", "active", "released", "expired", "rejected")
        and ("advisory" not in ack or "advisory_version" in c and ack["result"] != "positioning")
        and (ack.get("reason") is None or _id(ack["reason"]))
        and (ack.get("hunt_version") is None or _integer(ack["hunt_version"], 1))
    )


_ENVELOPE = {"v", "messageId", "source", "context", "sequence", "observedAt", "payload"}
_BOT = {"environment", "workbench", "runId", "instanceId", "characterId", "sessionId"}
_CONTEXT = {"missionId", "stageId", "attempt", "groupId", "rosterVersion", "sceneId", "partyRef"}


def validate_event(event: str, raw: object, options: ValidationOptions) -> Decision:
    """options 由本端提供；消息不能决定自己的身份、当前阶段、截止或去重水位。"""
    down = event in DOWNSTREAM_EVENTS
    if not down and event not in UPSTREAM_EVENTS:
        return _reject("unsupported_event")
    if not isinstance(raw, dict):
        return _reject("invalid_payload")
    if not _integer(raw.get("v")) or raw["v"] != 1:
        return _reject("unsupported_version")
    binding, now = options["binding"], options["now"]
    capabilities = options.get("capabilities")
    handshake = event in ("session.hello", "sync.snapshot")
    timed = not handshake and event != "telemetry.samples"
    keys = _ENVELOPE | ({"target"} if down else set()) | ({"expiresAt"} if timed else set())
    if (
        raw.keys() != keys
        or not _id(raw["messageId"])
        or not _integer(raw["sequence"], 1)
        or not _integer(raw["observedAt"], 1)
        or raw["observedAt"] > now
        or not all(isinstance(raw[k], dict) for k in ("source", "context", "payload"))
    ):
        return _reject("invalid_payload")
    source, context, p = raw["source"], raw["context"], raw["payload"]
    bot = raw["target"] if down else source
    if down and (
        not _id(source.get("serverId"))
        or source != {"environment": binding["environment"], "serverId": options.get("serverId")}
    ):
        return _reject("identity_mismatch")
    if (
        not isinstance(bot, dict)
        or not bot.keys() <= _BOT
        or bot.get("environment") not in ("dev", "live")
        or not _matches(bot.get("workbench"), r"[^\W_][\w.-]*")
        or not _id(bot.get("runId"))
        or any(k in bot and not _id(bot[k]) for k in ("instanceId", "sessionId"))
        or "characterId" in bot
        and not _integer(bot["characterId"], 1)
    ):
        return _reject("invalid_payload")
    if not binding.items() <= bot.items() or event not in _CONNECTION and not _BOT <= binding.keys():
        return _reject("identity_mismatch")
    if timed:
        expires = raw["expiresAt"]
        if (
            not _integer(expires, 1)
            or expires <= raw["observedAt"]
            or event == "state.update"
            and expires - raw["observedAt"] > 2500
            or event == "presence.heartbeat"
            and expires - raw["observedAt"] > 5000
        ):
            return _reject("invalid_payload")
        if expires <= now:
            return _reject("expired")
    if not handshake and capabilities is not None and event not in capabilities:
        return _reject("unsupported_capability")
    if event in _CONNECTION or event == "state.update":
        if context:
            return _reject("invalid_payload")
    else:
        if (
            not context.keys() <= _CONTEXT
            or not _integer(context.get("attempt"), 1)
            or not _integer(context.get("rosterVersion"), 1)
            or "partyRef" in context
            and not _id(context["partyRef"])
            or not all(_id(context.get(k)) for k in ("missionId", "stageId", "groupId", "sceneId"))
        ):
            return _reject("invalid_payload")
        if context != options.get("context"):
            return _reject("stale_attempt")
    if handshake:
        caps, cursors = p.get("capabilities"), p.get("cursors", {})
        if (
            not p.keys() <= ({"capabilities", "cursors"} if down else {"capabilities"})
            or not isinstance(caps, list)
            or not all(map(_id, caps))
            or not isinstance(cursors, dict)
            or not all(_id(k) and _integer(v, 0) for k, v in cursors.items())
        ):
            return _reject("invalid_payload")
        if any(c not in CAPABILITIES or capabilities is not None and c not in capabilities for c in caps):
            return _reject("unsupported_capability")
    elif event == "presence.heartbeat":
        if p:
            return _reject("invalid_payload")
    elif event == "state.update":
        if not _state(p, bot, raw["sequence"]):
            return _reject("invalid_payload")
    elif event == "telemetry.samples":
        samples = p.get("samples")
        if (
            p.keys() != {"samples"}
            or not isinstance(samples, list)
            or not 1 <= len(samples) <= 64
            or not all(is_hunt_sample(s) and s["ts_ms"] <= now for s in samples)
            or any(
                s[k] != samples[0][k] for s in samples for k in ("run", "character_id", "map_id", "scene_generation")
            )
        ):
            return _reject("invalid_payload")
        if "characterId" in bot and bot["characterId"] != samples[0]["character_id"]:
            return _reject("identity_mismatch")
    elif event in ("fact.observed", "barrier.ready"):
        if not _integer(p.get("mapId"), 0) or not _integer(p.get("sceneGeneration"), 1):
            return _reject("invalid_payload")
        if event == "barrier.ready":
            if (
                p.keys() != {"mapId", "sceneGeneration", "barrierId", "ready"}
                or not _id(p["barrierId"])
                or not isinstance(p["ready"], bool)
            ):
                return _reject("invalid_payload")
        elif (
            p.keys() != {"mapId", "sceneGeneration", "kind", "subject", "value", "basis"}
            or not _id(p["subject"])
            or not _integer(p["value"], 0)
            or p["basis"] not in ("direct", "reported", "inferred")
            or not (
                p["kind"] == "puzzle.clue"
                or p["kind"] == "scene.map"
                and p["basis"] == "direct"
                and p["value"] == p["mapId"]
            )
        ):
            return _reject("invalid_payload")
    else:
        a = p.get("assignment")
        extra = {"assignment.result": {"result"}, "fault.reported": {"code"}}.get(event, set())
        if (
            p.keys() != {"assignmentId", "assignment"} | extra
            or not _id(p["assignmentId"])
            or not _plan(a, {"schema", "bot_id", "issued_ms"})
            or a.get("schema") != (3 if "platforms" in a else 2)
            or not _integer(a.get("issued_ms"), 1)
            or a["issued_ms"] > raw["observedAt"]
            or raw["expiresAt"] != a["lease_until_ms"]
            or raw["expiresAt"] - a["issued_ms"] > 8000
            or down
            and (event == "assignment.cancel") != (a["phase"] == "release")
            or event == "assignment.result"
            and p["result"] not in _RESULTS
            or event == "fault.reported"
            and not _id(p["code"])
        ):
            return _reject("invalid_payload")
        if (
            a.get("bot_id") != f"{bot['environment']}/{bot['workbench']}"
            or a["character_id"] != bot["characterId"]
            or a["session_id"] != bot["sessionId"]
            or options.get("assignment") != {"assignmentId": p["assignmentId"], "assignment": a}
        ):
            return _reject("identity_mismatch")
    if raw["messageId"] == options.get("lastMessageId"):
        return _reject("duplicate")
    if raw["sequence"] <= options.get("lastSequence", 0):
        return _reject("stale_sequence")
    return {"ok": True, "code": "accept", "message": raw}
