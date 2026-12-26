"""按原观察投影同队状态。只有网关能核对远端连接；本端再核对消息、名册和互见。"""

from pathlib import Path

from ..control_lease import atomic_write_text
from ..coop_protocol import INTENT_FIELDS, RESOURCES, validate_event
from ..errors import JsonObject


def _roster(state: JsonObject) -> set[int] | None:
    payload = state["payload"]
    c = payload["coordination"]
    members = c.get("party_member_ids") or []
    roster = set(members)
    if (
        "support" not in payload
        or c["policy"] != "auto"
        or c["party_status"] != "joined"
        or not c.get("party_id")
        or not c.get("party_generation")
        or not c.get("players_complete")
        or c.get("visible_ids") is None
        or len(roster) != len(members)
        or c["character_id"] not in roster
    ):
        return None
    return roster


def _peer_line(identity: str, payload: JsonObject) -> str:
    support = payload["support"]
    resources = " ".join(str(int(support[k])) if k in support else "-" for k in RESOURCES)
    states = "-"
    if "states" in support:
        rows = []
        for row in support["states"]:
            fields = [row["stat"], str(int(row["disease"]))]
            fields.extend(str(int(row[k])) if k in row else "-" for k in ("value", "source", "remaining_ms"))
            rows.append(",".join(fields))
        states = ";".join(rows) or "0"
    pressure = " pressure" if "pressure" in support else ""
    position = f"{int(payload['x'])} {int(payload['y'])}"
    return f"peer {identity} {position} {support['activity']} {resources} {states}{pressure}\n"


def _projection(state: JsonObject, ack: JsonObject, now: int) -> tuple[str, str]:
    report = ack.get("support")
    roster = _roster(state)
    if (
        not roster
        or not state["observedAt"] <= now < state["expiresAt"]
        or ack.keys() - {"advice"} != {"ok", "support"}
        or ack["ok"] is not True
        or not isinstance(report, dict)
        or report.keys() != {"forMessage", "peers"}
        or report["forMessage"] != state["messageId"]
        or not isinstance(report["peers"], list)
        or len(report["peers"]) > len(roster) - 1
    ):
        return "", ""
    source, payload = state["source"], state["payload"]
    c = payload["coordination"]
    header = (
        f"v1 {source['sessionId']} {int(source['characterId'])} {int(payload['mapId'])} "
        f"{int(payload['sceneGeneration'])} {int(c['party_id'])} {int(c['party_generation'])} "
        f"{int(state['sequence'])} {int(state['expiresAt'])}\n"
    )
    lines = [header]
    fields = [header] if "battlefield" in payload else []
    seen = {k: {source[k]} for k in ("characterId", "workbench", "sessionId")}
    for peer in report["peers"]:
        if not isinstance(peer, dict) or not isinstance(peer.get("source"), dict):
            return "", ""
        other = peer["source"]
        binding = {**other, "environment": source["environment"]}
        if not validate_event("state.update", peer, {"binding": binding, "now": now})["ok"]:
            return "", ""
        remote = peer["payload"]
        p = remote["coordination"]
        if (
            any(other[k] in ids for k, ids in seen.items())
            or _roster(peer) != roster
            or remote["mapId"] != payload["mapId"]
            or p["party_id"] != c["party_id"]
            or c["visible_ids"].count(other["characterId"]) != 1
            or p["visible_ids"].count(source["characterId"]) != 1
        ):
            return "", ""
        for key, ids in seen.items():
            ids.add(other[key])
        identity = (
            f"{int(other['characterId'])} {other['sessionId']} {int(remote['sceneGeneration'])} "
            f"{int(p['party_generation'])} {int(peer['sequence'])} {int(peer['observedAt'])} {int(peer['expiresAt'])}"
        )
        lines.append(_peer_line(identity, remote))
        field = remote.get("battlefield")
        if fields and field and field["terrain"] == c["terrain_version"]:
            rows = ";".join(",".join(str(int(n)) for n in row) for row in field["rows"]) or "-"
            if "intent" in remote:
                intent = remote["intent"]
                rows += " " + ",".join(
                    intent[k] if isinstance(intent[k], str) else str(int(intent[k])) for k in INTENT_FIELDS
                )
            fields.append(
                f"field {identity} {field['terrain']} {int(field['complete'])} {int(field['platform'])} {rows}\n"
            )
    text = "".join(lines)
    return (text, "".join(fields)) if text.isascii() else ("", "")


class SupportWriter:
    def __init__(self, folder: Path):
        self.support = folder / "support.conf"
        self.battlefield = folder / "battlefield.conf"
        self.session = None
        self.sequence = 0
        self.published = {path for path in (self.support, self.battlefield) if path.exists()}

    def publish(self, support: str, battlefield: str = "") -> None:
        for path, text in ((self.support, support), (self.battlefield, battlefield)):
            if not text and path not in self.published:
                continue
            try:
                atomic_write_text(path, text)
            except OSError:
                print(f"{path.name} 写入失败，旧状态按原期限失效。", flush=True)
                continue
            if text:
                self.published.add(path)
            else:
                self.published.discard(path)

    def update(self, state: JsonObject, ack: JsonObject, current: JsonObject | None, now: int) -> None:
        # 跨重连保留本端水位，重发同一份样本不能重新挂上已撤回的队友。
        session, sequence = state["source"]["sessionId"], state["sequence"]
        if self.session == session and sequence <= self.sequence:
            self.publish("")
            return
        self.session, self.sequence = session, sequence
        if state != current:
            self.publish("")
            return
        self.publish(*_projection(state, ack, now))
