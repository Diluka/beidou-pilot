"""向当前角色的 Agent 主控请求全图狩猎，只等受理回执。"""

from collections.abc import Callable
import time
import uuid

from .backend import Backend, ClientError, JsonObject
from .bot_package import is_agent_manager
from .bridge import BridgeClient
from .quick_combat import COMBAT_ERRORS, validate_mob_selection
from .quick_mailbox import bot_mailbox, publish_quick_command
from .quick_move import _active_scripts, _current_context

HUNT_ERRORS = {
    **COMBAT_ERRORS,
    "skill_kind_mismatch": "技能类型与指定的单体或群体技能栏不符",
    "superseded": "已有更新的指令取代本次狩猎",
    "expired": "狩猎请求已过期",
    "map_changed": "角色已换图，请核对当前地图",
    "character_changed": "当前角色已变化，请刷新后再试",
    "session_changed": "机器人会话已变化，请刷新后再试",
    "character_dead": "角色已死亡，无法开始狩猎",
}


def quick_hunt(
    backend: Backend,
    *,
    progress: Callable[[JsonObject], None] | None = None,
    mob_ids: str | None = None,
    target_map_id: int | None = None,
    skill_id: int | None = None,
    area_skill_id: int | None = None,
    hp_floor: float = 0.3,
    avoid_damage: bool = True,
) -> JsonObject:
    from .control import control

    validate_mob_selection(mob_ids, target_map_id)
    for selected in (skill_id, area_skill_id):
        if selected is not None and not 1 <= selected <= 2_147_483_647:
            raise ClientError("invalid_hunt_option", "技能 ID 必须是正整数且不超过 2147483647。")
    if area_skill_id is not None and area_skill_id == skill_id:
        raise ClientError("invalid_hunt_option", "单体与群攻不能指定同一个技能 ID。")
    if not 0 <= hp_floor <= 1:
        raise ClientError("invalid_hunt_option", "HP 下限须为 0 至 1 的比例。")

    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, "quick hunt"):
        state, observed, character = _current_context(backend)
        active = _active_scripts(state)
        if len(active) != 1 or not is_agent_manager(active[0]):
            raise ClientError("input_busy", "没有唯一活动的 Agent 主控，未请求狩猎。")
        map_id = observed.get("map_id")
        if observed.get("map_checksum_valid") is not True or type(map_id) is not int or map_id < 0:
            raise ClientError("map_unavailable", "无法确认当前地图，未请求狩猎。")
        if target_map_id is not None and target_map_id != map_id:
            raise ClientError("map_changed", "角色已换图，请重新选择狩猎目标。")
        final = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        if final["instance_id"] != state["instance_id"] or final["run_id"] != state["run_id"]:
            raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
        if not final["character"] or final["character"]["id"] != character["id"]:
            raise ClientError("character_changed", "当前角色已变化，请刷新后再试。")
        if not final["ready"] or final["map_id"] != map_id:
            raise ClientError("map_unavailable", "当前地图已变化或尚未就绪，未请求狩猎。")
        current = _active_scripts(final)
        if len(current) != 1 or current[0]["id"] != active[0]["id"] or not is_agent_manager(current[0]):
            raise ClientError("input_busy", "机器人会话已变化，未请求狩猎。")
        extra: dict[str, str | int | float] = {
            "map_id": map_id,
            "hp_floor": hp_floor,
            "avoid_damage": int(avoid_damage),
        }
        if mob_ids is not None:
            extra["mob_ids"] = mob_ids
        if skill_id is not None:
            extra["skill_id"] = skill_id
        if area_skill_id is not None:
            extra["area_skill_id"] = area_skill_id
        publish_quick_command(
            queue, "hunt", request_id, time.time_ns() // 1_000_000, active[0]["id"], character["id"],
            progress=progress, extra=extra,
        )

    deadline = time.monotonic() + 17
    while time.monotonic() < deadline:
        if (queue / "done" / request_id).is_file():
            return {"status": "accepted", "request_id": request_id, "message": "已受理全图狩猎，请查看实时状态。"}
        rejected = queue / "rejected" / request_id
        if rejected.is_file():
            reason = rejected.read_text(encoding="utf-8").strip().removeprefix("rejected=")
            detail = HUNT_ERRORS.get(reason, "全图狩猎请求未受理")
            raise ClientError(reason, f"{detail}（{reason}）。", {"request_id": request_id})
        time.sleep(0.1)
    raise ClientError(
        "hunt_not_confirmed", "狩猎请求是否受理尚未确认，请核对机器人状态，不要重复提交。", {"request_id": request_id}
    )
