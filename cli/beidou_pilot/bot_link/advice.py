"""只投影与本次现场上报匹配的同队建议，不授予执行权。"""

from pathlib import Path

from ..control_lease import atomic_write_text
from ..errors import JsonObject
from . import FRESH_MS


def _line(state: JsonObject, ack: JsonObject, now: int) -> str:
    advice = ack.get("advice")
    if (
        ack.keys() - {"support"} != {"ok", "advice"}
        or ack["ok"] is not True
        or not isinstance(advice, dict)
        or advice.keys() != {"kind", "forMessage", "peerId", "observedAt", "expiresAt"}
        or advice["kind"] != "shared"
        or advice["forMessage"] != state["messageId"]
        or any(type(advice[k]) is not int for k in ("peerId", "observedAt", "expiresAt"))
    ):
        return ""
    peer, observed, expires = advice["peerId"], advice["observedAt"], advice["expiresAt"]
    source, payload = state["source"], state["payload"]
    c = payload["coordination"]
    members = c.get("party_member_ids") or []
    prior = c.get("applied")
    if prior and prior["result"] not in ("released", "expired"):
        if prior["result"] != "rejected" or prior["lease_until_ms"] > state["observedAt"]:
            return ""
    if (
        not 0 < observed <= now < expires <= min(state["expiresAt"], observed + FRESH_MS)
        or c["policy"] != "auto"
        or not c["eligible"]
        or c["party_status"] != "joined"
        or not all(c.get(k) for k in ("request_id", "goal_id", "party_id", "party_generation"))
        or len(set(members)) != len(members)
        or source["characterId"] not in members
        or peer == source["characterId"]
        or peer not in members
        or not c.get("players_complete")
        or (c.get("visible_ids") or []).count(peer) != 1
    ):
        return ""
    # 身份与代次只取已校验的本端 state；协议允许整数值浮点数，文件只写十进制整数。
    line = (
        f"shared {source['sessionId']} {int(source['characterId'])} {c['request_id']} {c['goal_id']} "
        f"{int(payload['mapId'])} {int(payload['sceneGeneration'])} {int(c['party_id'])} {int(c['party_generation'])} "
        f"{int(state['sequence'])} {peer} {observed} {expires}\n"
    )
    return line if line.isascii() else ""


class AdviceWriter:
    def __init__(self, folder: Path):
        self.path = folder / "advice.conf"
        self.published = False
        self.session = None
        self.sequence = 0

    def update(self, state: JsonObject, ack: JsonObject, current: JsonObject | None, now: int) -> None:
        # 重连可以重发 state，但同一主控的同一份样本不能重新产生建议。
        session, sequence = state["source"]["sessionId"], state["sequence"]
        if session == self.session and sequence < self.sequence:
            return
        fresh = session != self.session or sequence > self.sequence
        self.session, self.sequence = session, sequence
        line = _line(state, ack, now) if fresh and state == current else ""
        if not line and not self.published:
            return
        try:
            atomic_write_text(self.path, line)
        except OSError:
            print("战场建议写入失败，旧建议按原期限失效。", flush=True)
            return
        self.published = bool(line)
