"""按原观察投影同队状态。只有网关能核对远端连接；本端再核对消息、名册和互见。"""

from pathlib import Path

from ..control_lease import atomic_write_text
from ..coop_protocol import RESOURCES, validate_event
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


def _peer_line(peer: JsonObject) -> str:
    source, payload = peer["source"], peer["payload"]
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
    return (
        f"peer {int(source['characterId'])} {source['sessionId']} {int(payload['sceneGeneration'])} "
        f"{int(payload['coordination']['party_generation'])} {int(peer['sequence'])} "
        f"{int(peer['observedAt'])} {int(peer['expiresAt'])} {int(payload['x'])} {int(payload['y'])} "
        f"{support['activity']} {resources} {states}\n"
    )


def _projection(state: JsonObject, ack: JsonObject, now: int) -> str:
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
        return ""
    source, payload = state["source"], state["payload"]
    c = payload["coordination"]
    lines = [
        f"v1 {source['sessionId']} {int(source['characterId'])} {int(payload['mapId'])} "
        f"{int(payload['sceneGeneration'])} {int(c['party_id'])} {int(c['party_generation'])} "
        f"{int(state['sequence'])} {int(state['expiresAt'])}\n"
    ]
    seen = {k: {source[k]} for k in ("characterId", "workbench", "sessionId")}
    for peer in report["peers"]:
        if not isinstance(peer, dict) or not isinstance(peer.get("source"), dict):
            return ""
        other = peer["source"]
        binding = {**other, "environment": source["environment"]}
        if not validate_event("state.update", peer, {"binding": binding, "now": now})["ok"]:
            return ""
        p = peer["payload"]["coordination"]
        if (
            any(other[k] in ids for k, ids in seen.items())
            or _roster(peer) != roster
            or peer["payload"]["mapId"] != payload["mapId"]
            or p["party_id"] != c["party_id"]
            or c["visible_ids"].count(other["characterId"]) != 1
            or p["visible_ids"].count(source["characterId"]) != 1
        ):
            return ""
        for key, ids in seen.items():
            ids.add(other[key])
        lines.append(_peer_line(peer))
    text = "".join(lines)
    return text if text.isascii() else ""


class SupportWriter:
    def __init__(self, folder: Path):
        self.path = folder / "support.conf"
        self.session = None
        self.sequence = 0
        self.published = self.path.exists()

    def publish(self, text: str) -> None:
        if not text and not self.published:
            return
        try:
            atomic_write_text(self.path, text)
        except OSError:
            print("同队状态写入失败，旧状态按原期限失效。", flush=True)
            return
        self.published = bool(text)

    def update(self, state: JsonObject, ack: JsonObject, current: JsonObject | None, now: int) -> None:
        # 跨重连保留本端水位，重发同一份样本不能重新挂上已撤回的队友。
        session, sequence = state["source"]["sessionId"], state["sequence"]
        if self.session == session and sequence <= self.sequence:
            self.publish("")
            return
        self.session, self.sequence = session, sequence
        self.publish(_projection(state, ack, now) if state == current else "")
