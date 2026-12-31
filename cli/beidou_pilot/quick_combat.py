"""Web 快捷战斗：在当前角色附近区域或指定目标上发起 combat Goal。

快捷战斗只作用于当前唯一活动的 Agent 主控，目标区域由提交时的现场位置推导；
等待主控的终态回执后返回。
"""

from collections.abc import Callable
import time
import uuid

from .backend import Backend, ClientError, JsonObject
from .bot_package import is_agent_manager
from .bridge import BridgeClient
from .quick_mailbox import bot_mailbox, publish_quick_command
from .quick_move import _active_scripts, _current_context

COMBAT_MODES = ("area_continuous", "area_single", "objects")
COMBAT_ERRORS = {
    "invalid_mob_ids": "主攻类型须为 1 至 32 个不重复的正整数模板 ID，以英文逗号分隔",
    "invalid_map_id": "无法核对主攻类型所属的地图编号",
    "character_changed": "当前角色已变化，请重新选择目标",
    "session_changed": "机器人会话已变化，请重新选择目标",
    "window_blocked": "对话或商店窗口尚未关闭，未开始新动作，可用停止撤销原目标",
    "no_attack_skill": "没有可用的自动攻击方案",
    "skill_not_learned": "尚未学习该技能",
    "skill_range_unverified": "无法确认技能射程",
    "skills_unavailable": "未读全角色技能，请刷新状态",
    "skill_resource_unavailable": "未读到该等级的技能数据，请检查客户端技能资源和桥版本",
    "job_mismatch": "当前职业不能使用所选技能",
    "weapon_unknown": "无法确认已装备的武器",
    "mp_unknown": "无法确认角色当前魔力值",
    "cancelled": "已停止战斗",
    "map_changed": "角色已换图，停止战斗",
    "weapon_mismatch": "当前武器不适合该技能",
    "projectile_ammo_unverified": "无法确认投射物或弹药",
    "mp_insufficient": "魔力不足",
    "attack_stance_unavailable": "未能找到可出手的站位",
    "target_not_found": "所选范围内没有可见目标，请调整区域或改选怪物",
    "target_left_region": "目标仍存活但已走出选怪区域，已停止追击",
    "monsters_incomplete": "怪物列表未读全，请等场景更新后再试",
    "target_gone": "目标已不在当前范围",
    "attack_stalled": "攻击未能取得进展",
    "hp_floor": "生命值达到停止战斗的下限",
}


def validate_mob_selection(mob_ids: str | None, target_map_id: int | None) -> None:
    if target_map_id is not None and (type(target_map_id) is not int or not 0 <= target_map_id <= 2_147_483_647):
        raise ClientError("invalid_map_id", COMBAT_ERRORS["invalid_map_id"])
    if mob_ids is None:
        return
    # 与 Lua 邮箱使用同一规范十进制格式，不清洗空项、重复项、前导零或控制字符。
    parts = mob_ids.split(",", 32) if isinstance(mob_ids, str) else []
    if (
        not 1 <= len(parts) <= 32
        or len(set(parts)) != len(parts)
        or not all(
            1 <= len(part) <= 10
            and part.isascii()
            and part.isdecimal()
            and part[0] != "0"
            and int(part) <= 2_147_483_647
            for part in parts
        )
    ):
        raise ClientError("invalid_mob_ids", COMBAT_ERRORS["invalid_mob_ids"])


def quick_combat(
    backend: Backend,
    *,
    progress: Callable[[JsonObject], None] | None = None,
    mode: str = "area_continuous",
    half_width: int = 200,
    half_height: int = 120,
    object_ids: str | None = None,
    mob_ids: str | None = None,
    target_map_id: int | None = None,
    skill_id: int | None = None,
    proximity_range: int | None = None,
    hp_floor: float | None = None,
) -> JsonObject:
    from .control import control

    if mode not in COMBAT_MODES:
        raise ClientError("invalid_combat_mode", "战斗模式无效。")
    validate_mob_selection(mob_ids, target_map_id)
    if mob_ids is not None and (mode == "objects" or object_ids is not None or proximity_range is not None):
        raise ClientError("invalid_mob_ids", "主攻类型不能与指定对象或代理射程同时使用。")
    if not 16 <= half_width <= 2000 or not 16 <= half_height <= 1000:
        raise ClientError("invalid_combat_region", "战斗区域半宽须为 16 至 2000、半高须为 16 至 1000。")
    if (mode == "objects" or object_ids is not None) and (not object_ids or not all(
        1 <= len(part) <= 10 and part.isascii() and part.isdecimal() and 0 < int(part) <= 4294967295
        for part in object_ids.split(",")
    )):
        raise ClientError("invalid_object_ids", "指定对象模式需要逗号分隔的正整数 object_id。")
    if skill_id is not None and not 1 <= skill_id <= 2_147_483_647:
        raise ClientError("invalid_combat_option", "技能 ID 必须是正整数。")
    if proximity_range is not None and skill_id is None:
        raise ClientError("invalid_combat_option", "指定代理射程时必须同时指定技能 ID。")
    if proximity_range is not None and not 1 <= proximity_range <= 2000:
        raise ClientError("invalid_combat_option", "代理射程须为 1 至 2000。")
    if hp_floor is not None and not 0 <= hp_floor <= 1:
        raise ClientError("invalid_combat_option", "HP 下限须为 0 至 1 的比例。")

    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, "quick combat"):
        state, observed, character = _current_context(backend)
        active = _active_scripts(state)
        if len(active) != 1 or not is_agent_manager(active[0]):
            raise ClientError("input_busy", "没有唯一活动的 Agent 主控，未请求战斗。")
        map_id = observed.get("map_id")
        if observed.get("map_checksum_valid") is not True or type(map_id) is not int or map_id < 0:
            raise ClientError("map_unavailable", "无法确认当前地图，未请求战斗。")
        if target_map_id is not None and target_map_id != map_id:
            raise ClientError("map_changed", "角色已换图，请重新选择战斗目标。")
        character_state = state.get("character")
        if not isinstance(character_state, dict) or not all(
            isinstance(character_state.get(field), (int, float)) for field in ("x", "y")
        ):
            raise ClientError("character_unavailable", "无法确认当前角色位置，未请求战斗。")
        extra: dict[str, str | int | float] = {"mode": mode}
        if mob_ids is not None or target_map_id is not None:
            extra["map_id"] = map_id
        if mob_ids is not None:
            extra["mob_ids"] = mob_ids
        if mode != "objects":
            x, y = character_state["x"], character_state["y"]
            extra.update(
                region_left=int(x - half_width),
                region_top=int(y - half_height),
                region_right=int(x + half_width),
                region_bottom=int(y + half_height),
            )
        else:
            extra["object_ids"] = object_ids
        if skill_id is not None:
            extra["skill_id"] = skill_id
        if proximity_range is not None:
            extra["proximity_range"] = proximity_range
        if hp_floor is not None:
            extra["hp_floor"] = hp_floor
        (queue / "move-results").mkdir(parents=True, exist_ok=True)
        final_state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        if "map_id" in extra and (
            state["map_id"] != map_id or not final_state["ready"] or final_state["map_id"] != map_id
        ):
            raise ClientError("map_changed", "当前地图已变化或尚未就绪，未请求战斗。")
        final_active = _active_scripts(final_state)
        if len(final_active) != 1 or final_active[0]["id"] != active[0]["id"]:
            raise ClientError("input_busy", "机器人会话已变化，未请求战斗。")
        publish_quick_command(
            queue,
            "combat",
            request_id,
            time.time_ns() // 1_000_000,
            active[0]["id"],
            character["id"],
            progress=progress, extra=extra,
        )
    deadline = time.monotonic() + 600
    announced = False
    while time.monotonic() < deadline:
        if not announced and (queue / "done" / request_id).is_file():
            if progress:
                progress({"message": "战斗请求已受理，正在等待战斗终态。"})
            announced = True
        result = queue / "move-results" / request_id
        rejected = queue / "rejected" / request_id
        if result.is_file():
            content = result.read_text(encoding="utf-8").strip()
            if content == "ok":
                message = "区域内已无可见目标。" if mode == "area_continuous" else "所选目标已不在场。"
                if mob_ids is not None and mode == "area_continuous":
                    message = "区域内已无所选类型的可见目标。"
                return {"status": "cleared", "message": message, "request_id": request_id}
            reason = content.removeprefix("rejected=")
            detail = COMBAT_ERRORS.get(reason, "接近目标失败" if reason.startswith("approach_") else "战斗未完成")
            raise ClientError(reason, f"{detail}（{reason}）。", {"request_id": request_id})
        if rejected.is_file():
            reason = rejected.read_text(encoding="utf-8").strip().removeprefix("rejected=")
            detail = COMBAT_ERRORS.get(reason, "接近目标失败" if reason.startswith("approach_") else "战斗请求未受理")
            raise ClientError(reason, f"{detail}（{reason}）。", {"request_id": request_id})
        time.sleep(0.1)
    raise ClientError(
        "combat_not_confirmed", "战斗结果未确认，请核对机器人状态，不要重复提交。", {"request_id": request_id}
    )
