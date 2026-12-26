"""只把本机协调者授予当前角色的分区或建议交给 Lua；执行回执只来自主控观察。"""

import fcntl
import os
from pathlib import Path
import stat
import time
from uuid import uuid4

from .bot_link import publication
from .coop_protocol import supports_advisory, validate_event
from .errors import JsonObject

_RESULTS = {
    "hold": "accepted",
    "positioning": "executing",
    "active": "observed",
    "released": "released",
    "expired": "failed",
    "rejected": "rejected",
}


class AssignmentWriter:
    def __init__(self, directory: Path):
        self.directory = directory
        self.offset = time.time_ns() - time.monotonic_ns()
        self.gateway_advisory = False
        self.current: JsonObject | None = None
        self.reported: str | None = None

    def apply(self, event: str, message: JsonObject, source: JsonObject, server_id: str) -> JsonObject:
        if event not in ("assignment.update", "assignment.cancel") or not isinstance(message, dict):
            return {"ok": False, "code": "unsupported_event"}
        payload = message.get("payload")
        if not isinstance(payload, dict) or not isinstance(payload.get("assignment"), dict):
            return {"ok": False, "code": "invalid_payload"}
        try:
            fd = os.open(self.directory, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
            try:
                # 和协调器的写权交接互斥。先锁目录再读授权，不能让旧连接延迟覆盖新 CLI 的文件。
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self._deliver(event, message, payload, source, server_id)
            finally:
                os.close(fd)
        except OSError:
            return {"ok": False, "code": "write_failed"}

    def _deliver(
        self, event: str, message: JsonObject, payload: JsonObject, source: JsonObject, server_id: str
    ) -> JsonObject:
        owner = publication(self.directory / "coord-writer.json")
        if not owner or owner[0].get("serverId") != server_id or owner[0].get("target") != source:
            return {"ok": False, "code": "not_owner"}
        grant = owner[0]
        identity = grant.get("identity")
        if not isinstance(identity, dict):
            return {"ok": False, "code": "identity_mismatch"}
        assignment = payload["assignment"]
        expected = {**assignment, **identity, **{k: grant.get(k) for k in ("epoch", "generation", "participants")}}
        now = (time.monotonic_ns() + self.offset) // 1_000_000
        if abs(now - time.time_ns() // 1_000_000) > 1000:
            return {"ok": False, "code": "clock_skew"}
        options = {
            "binding": source,
            "serverId": server_id,
            "now": now,
            "context": grant.get("context"),
            "assignment": {"assignmentId": grant.get("assignmentId"), "assignment": expected},
        }
        if self.current and self.current["payload"]["assignmentId"] == grant.get("assignmentId"):
            options.update(lastMessageId=self.current["messageId"], lastSequence=self.current["sequence"])
        decision = validate_event(event, message, options)
        if not decision["ok"]:
            return {"ok": False, "code": decision["code"]}
        published = publication(self.directory / "state.json")
        if not published or not 0 <= now - published[1] < 2500:
            return {"ok": False, "code": "observation_stale"}
        state = published[0]
        c = state.get("coordination")
        if state.get("mode") != "agent" or not isinstance(c, dict) or c.get("schema") != 2:
            return {"ok": False, "code": "unsupported_capability"}
        if any(assignment[k] != state.get(k) for k in ("session_id", "map_id", "scene_generation")) or any(
            assignment[k] != c.get(k) for k in ("character_id", "request_id", "goal_id", "party_id", "party_generation")
        ):
            return {"ok": False, "code": "identity_mismatch"}
        if event == "assignment.update" and (c.get("eligible") is not True or c.get("policy") != "auto"):
            return {"ok": False, "code": "local_override"}
        if assignment.get("advisory") and not (self.gateway_advisory and supports_advisory(c)):
            return {"ok": False, "code": "unsupported_capability"}
        if assignment["schema"] == 3 and (
            c.get("platform_version") != 1 or c.get("terrain_version") != assignment["terrain_version"]
        ):
            return {"ok": False, "code": "unsupported_capability"}

        # The actual publication is also the high-water mark across a link restart.
        file = self.directory / "coord.conf"
        previous = {}
        try:
            with os.fdopen(os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as last:
                if not stat.S_ISREG(os.fstat(last.fileno()).st_mode):
                    return {"ok": False, "code": "write_failed"}
                previous = dict(line.split(b"=", 1) for line in last.read().splitlines() if b"=" in line)
        except FileNotFoundError:
            pass
        same = (
            previous.get(b"epoch") == assignment["epoch"].encode()
            and previous.get(b"generation") == str(assignment["generation"]).encode()
        )
        revision = previous.get(b"revision", b"")
        if same and (
            previous.get(b"phase") == b"release"
            or not revision.isdigit()
            or len(revision) > 16
            or int(revision) >= assignment["revision"]
        ):
            return {"ok": False, "code": "stale_assignment"}
        if (assignment["phase"] == "hold") == same:
            return {"ok": False, "code": "stale_assignment"}
        temporary = file.with_name(f"coord.{uuid4().hex}.tmp")
        try:
            with temporary.open("x", encoding="utf-8") as output:
                for key, value in assignment.items():
                    output.write(f"{key}={int(value) if isinstance(value, (bool, float)) else value}\n")
            temporary.replace(file)
        finally:
            temporary.unlink(missing_ok=True)
        self.current = message
        self.reported = None
        return {"ok": True, "code": "accepted"}

    def result(self, coordination: JsonObject) -> tuple[JsonObject, JsonObject] | None:
        ack = coordination.get("applied")
        if not self.current or not isinstance(ack, dict):
            return None
        payload = self.current["payload"]
        assignment = payload["assignment"]
        if ack.get("advisory") is not assignment.get("advisory"):
            return None
        if any(ack.get(k) != v for k, v in assignment.items() if k not in ("bot_id", "issued_ms", "schema")):
            return None
        result = _RESULTS.get(ack.get("result"))
        if not result or result == self.reported:
            return None
        return self.current["context"], {**payload, "result": result}

    def matches(self, payload: JsonObject) -> bool:
        return self.current is not None and all(
            self.current["payload"][key] == payload.get(key) for key in ("assignmentId", "assignment")
        )

    def acknowledge(self, payload: JsonObject) -> None:
        if self.matches(payload):
            self.reported = payload["result"]
