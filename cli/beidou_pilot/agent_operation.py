"""默认主控主动退出后的单次交接。文件只唤醒，动作和恢复点只取自原生终态。"""

import json
import os
from pathlib import Path
import re
import sys
import tempfile
from typing import cast

from .bot_package import is_agent_manager
from .bridge import BridgeScript
from .control_lease import maintenance_supported
from .errors import ClientError, JsonObject, JsonValue
from .supply_supervisor import HANDOFF_DELAYS, IdleRecovery, SupplyRequest, SupplySupervisor, SupplySupervisorError


_SALE_FIELDS = ("npc_id", "item_id", "slot", "count", "max_proceeds")
_SALES = ("shop_sell", "shop_sell_equipment")
_FIELDS = {
    "dismiss_notice": ("npc_id",),
    "claim_newbie": (),
    "redeem": ("count",),
    "expand": ("capacity",),
    "teleport": ("destination",),
    "pet_check": ("item_id", "slot"),
    "pet_login": ("item_id", "slot"),
    "pet_summon": ("item_id", "slot"),
    "pet_offers": (),
    "pet_offers_login": (),
    "pet_set": ("manifest",),
    "pet_set_login": ("manifest",),
    "pet_buy": ("item_id", "sn", "price", "credit", "pet_id"),
    "pet_wear": ("item_id", "slot", "pet_id", "instance"),
    "pet_wear_set": ("item_id", "slot", "pet_id", "instance", "manifest"),
    "pet_hp": ("item_id", "slot", "pet_id", "instance", "previous"),
    "pet_mp": ("item_id", "slot", "pet_id", "instance", "previous"),
    "shop_open": ("npc_id", "object_id"),
    "shop_buy": ("npc_id", "item_id", "count", "unit_price"),
    "shop_sell": _SALE_FIELDS,
    "shop_sell_equipment": (*_SALE_FIELDS, "subject_fingerprint", "dominator_slot", "dominator_fingerprint"),
    "shop_buy_equipment": (
        "npc_id",
        "item_id",
        "unit_price",
        "destination_slot",
        "current_fingerprint",
        "mesos_reserve",
    ),
    "shop_recharge": ("npc_id", "item_id", "slot", "quantity", "capacity", "cost"),
    "shop_buy_group": ("npc_id", "item_id", "capacity", "cost"),
    "shop_close": ("npc_id",),
}
_RANGES = {
    "dominator_slot": (-51, -1),
    "destination_slot": (-51, -1),
    "mesos_reserve": (0, 0xFFFFFFFF),
    "quantity": (0, 0xFFFFFFFF),
    "previous": (0, 0xFFFFFFFF),
    "count": (1, 1000),
    "unit_price": (1, 0x7FFFFFFF),
}
_TTL_MS = 30_000
_RESUME = "BEIDOU_AGENT_RESUME"


class _TeleportUnconfirmed(SupplySupervisorError):
    """同一笔传送已返回，但不能交还原行程。仅允许另行复核待命。"""


def _complete(value: JsonValue) -> bool:
    # TickRuntime::LuaResult 将过深、循环和超长返回值替换为标记，不能拿损坏的恢复点发起交易。
    if isinstance(value, dict):
        return "__truncated" not in value and all(_complete(child) for child in value.values())
    if isinstance(value, str):
        return value not in ("[depth limit]", "[cycle]", "[truncated]") and not value.endswith("...[truncated]")
    return not isinstance(value, list)


def _arguments(operation: JsonObject, session: str) -> list[str]:
    kind = operation.get("kind")
    if not isinstance(kind, str) or kind not in _FIELDS or set(operation) != {"kind", *_FIELDS[kind]}:
        raise SupplySupervisorError("未知主控操作或字段。")
    if kind in ("pet_set", "pet_set_login"):
        manifest = operation["manifest"]
        if not isinstance(manifest, str) or not re.fullmatch(r"(?:[0-9]{7}:[0-9]{8}:[0-9]{1,10};){10}", manifest):
            raise SupplySupervisorError("宠物清单格式无效。")
        return ["pet", "login-buy-set" if kind == "pet_set_login" else "buy-set", "--manifest", manifest]
    for key in _FIELDS[kind]:
        value = operation[key]
        if key == "manifest":
            if not isinstance(value, str) or not re.fullmatch(r"(?:[0-9]{7}:(?:[1-9]|1[0-9]|2[0-4]);){1,9}", value):
                raise SupplySupervisorError("宠物穿戴清单格式无效。")
            continue
        if key.endswith("_fingerprint"):
            if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{32}", value):
                raise SupplySupervisorError(f"主控装备指纹无效：{key}")
            continue
        low, high = _RANGES.get(key, (1, 0xFFFFFFFF))
        if type(value) is not int or not low <= value <= high:
            raise SupplySupervisorError(f"主控操作参数无效：{key}")
    if kind == "dismiss_notice":
        if operation["npc_id"] != 9000066:
            raise SupplySupervisorError("不是可核实的任务提示。")
        return ["dialog", "dismiss-notice", "--npc-id", str(operation["npc_id"])]
    if kind == "claim_newbie":
        return ["quick", "claim", "newbie", "--request-id", session]
    if kind == "redeem":
        if operation["count"] > 10:
            raise SupplySupervisorError("指导书兑换超过单批上限。")
        return ["quick", "redeem", "--count", str(operation["count"]), "--request-id", session]
    if kind == "expand":
        if operation["capacity"] > 88:
            raise SupplySupervisorError("消耗栏增加 8 格将超过 96 格。")
        return ["quick", "expand", "--capacity", str(operation["capacity"]), "--request-id", session]
    if kind in ("pet_offers", "pet_offers_login"):
        return ["pet", "login-offers" if kind == "pet_offers_login" else "offers"]
    if kind == "pet_wear_set":
        return [
            "pet",
            "wear-set",
            "--manifest",
            str(operation["manifest"]),
            "--pet-id",
            str(operation["pet_id"]),
            "--pet-instance",
            str(operation["instance"]),
        ]
    if kind in ("pet_buy", "pet_wear", "pet_hp", "pet_mp"):
        args = ["pet", kind.removeprefix("pet_"), str(operation["item_id"])]
        for field in _FIELDS[kind][1:]:
            args.extend(
                ["--" + ("pet-instance" if field == "instance" else field.replace("_", "-")), str(operation[field])]
            )
        return args
    if kind == "pet_login":
        return ["pet", "login-check", str(operation["item_id"]), "--slot", str(operation["slot"])]
    if kind in ("pet_check", "pet_summon"):
        return [
            "pet",
            "check" if kind == "pet_check" else "summon",
            str(operation["item_id"]),
            "--slot",
            str(operation["slot"]),
        ]
    if kind == "teleport":
        return ["quick", "teleport", "apply", "--destination", str(operation["destination"]), "--request-id", session]
    npc = str(operation["npc_id"])
    if kind == "shop_open":
        return ["shop", "open", "--npc-template-id", npc, "--npc-object-id", str(operation["object_id"])]
    if kind == "shop_close":
        return ["shop", "close"]
    bag = cast(int, operation["item_id"]) // 1000000
    if kind in _SALES:
        if (
            operation["slot"] > 0x7FFF
            or (kind == "shop_sell" and bag not in (2, 4))
            or (kind == "shop_sell_equipment" and (bag != 1 or operation["count"] != 1))
        ):
            raise SupplySupervisorError("出售类型、槽位或数量不符。")
        args = ["shop", "sell", str(operation["item_id"]), "--expect-npc", npc]
        for field in _FIELDS[kind][2:]:
            args.extend(["--" + field.replace("_", "-"), str(operation[field])])
        return args
    if kind in ("shop_recharge", "shop_buy_group"):
        args = [
            "shop",
            "recharge" if kind == "shop_recharge" else "buy-group",
            str(operation["item_id"]),
            "--expect-npc",
            npc,
            "--capacity",
            str(operation["capacity"]),
            "--cost",
            str(operation["cost"]),
        ]
        if kind == "shop_recharge":
            args.extend(["--slot", str(operation["slot"]), "--quantity-before", str(operation["quantity"])])
        return args
    if (kind == "shop_buy_equipment") != (bag == 1):
        raise SupplySupervisorError("装备须按定向购装交接。")
    args = [
        "shop",
        "buy",
        str(operation["item_id"]),
        "--count",
        str(operation.get("count", 1)),
        "--expect-npc",
        npc,
        "--expect-unit-price",
        str(operation["unit_price"]),
    ]
    if kind == "shop_buy_equipment":
        for field in _FIELDS[kind][3:]:
            args.extend(["--" + field.replace("_", "-"), str(operation[field])])
    return args


def _shop_observation(
    supervisor: SupplySupervisor,
    request: SupplyRequest,
    operation: JsonObject,
    *,
    quote: bool = False,
    groups: bool = False,
) -> JsonObject:
    # 只在原租约和原交接期限内等待新鲜快照。这里不能接收交易命令，也不能重启主控。
    args = ["shop", "read", "--no-names"] if quote else ["bridge", "status"]
    if groups:
        args.append("--include-recharges")
    label = f"{operation['kind']} / {' '.join(args)}"
    code = "handoff_expired"
    deadline = request.created_ms + _TTL_MS
    for index in range(5):
        if index:
            if not 150 < deadline - supervisor.now_ms() <= _TTL_MS:
                break
            supervisor.sleep(0.15)
        remaining = deadline - supervisor.now_ms()
        if not 0 < remaining <= _TTL_MS:
            break
        try:
            report = supervisor.runner(args, min(10, remaining / 1000))
        except SupplySupervisorError as failure:
            raise SupplySupervisorError(
                f"{label} 读取失败：{failure.message}",
                uncertain=failure.uncertain,
                retain_lease=failure.retain_lease,
            ) from failure
        data, error = report.get("data"), report.get("error")
        if report.get("ok") is True and isinstance(data, dict):
            return data
        code = error["code"] if isinstance(error, dict) and isinstance(error.get("code"), str) else "invalid_response"
        if report.get("ok") is not False or code != "stale_bridge_state":
            break
    raise SupplySupervisorError(f"{label} 读取失败：{code}。")


def _check_scene(
    supervisor: SupplySupervisor,
    request: SupplyRequest,
    handoff: JsonObject,
    *,
    arrived: bool = False,
    shop_return: bool | None = False,
    potion_script: str | None = None,
) -> JsonObject:
    operation = cast(JsonObject, handoff["operation"])
    target = operation["destination"] if arrived else handoff["map_id"]
    original_scene = cast(int, handoff["scene_generation"])
    # 快捷服务已核实本次传送的落点和精确扣款。独立的后验读取可能撞到过渡帧，
    # 只重读状态，不重新执行传送；原角色、运行和放键条件始终不变。
    for delay in HANDOFF_DELAYS if arrived else (0,):
        if delay:
            supervisor.sleep(delay)
        if str(operation["kind"]).startswith("shop_"):
            state = _shop_observation(supervisor, request, operation)
        else:
            report = supervisor.runner(["bridge", "status"], 3 if arrived else 10)
            state, error = report.get("data"), report.get("error")
            if report.get("ok") is not True or not isinstance(state, dict):
                code = error.get("code") if isinstance(error, dict) else None
                if code == "stale_bridge_state" and arrived:
                    continue
                raise SupplySupervisorError(f"{operation['kind']} / bridge status 读取失败：{code or 'invalid_response'}。")
        if state.get("run_id") != request.run_id or state.get("instance_id") != request.instance_id:
            raise SupplySupervisorError("主控交接的客户端实例或运行已变化。")
        actor, command = state.get("character"), state.get("command")
        if actor is not None and (not isinstance(actor, dict) or actor.get("id") != request.character_id):
            raise SupplySupervisorError("主控交接的角色已变化。")
        if (
            not isinstance(command, dict)
            or command.get("status") != "completed"
            or command.get("reason") != "script_returned"
            or not supervisor._released(state, potion_script or request.request_id)
        ):
            raise SupplySupervisorError("主控交接的脚本终态或放键状态变化。")
        if potion_script and not any(
            script.get("id") == request.request_id
            and script.get("return_reason") == "agent_handoff"
            and script.get("status") == "completed"
            for script in state["scripts"]
        ):
            raise SupplySupervisorError("配药后的原主控交接记录不符。")
        scene = state.get("scene_generation")
        if type(scene) is not int or scene < original_scene:
            raise SupplySupervisorError("主控交接场景代次无效或回退。")
        if arrived and state.get("ready") is not True and state.get("map_id") in (None, target, handoff["map_id"]):
            continue
        if state.get("ready") is not True or not actor or state.get("map_id") != target:
            raise SupplySupervisorError(
                f"主控交接未确认角色就绪或目标地图：期望 {target}，实际 {state.get('map_id')}。"
            )
        if ((arrived or shop_return) and scene == original_scene) or (
            not arrived and shop_return is False and scene != original_scene
        ):
            raise SupplySupervisorError(f"主控交接的场景代次不符：{original_scene} → {scene}。")
        return {"map_id": target, "scene_generation": scene}
    raise _TeleportUnconfirmed("传送回执已收到，但未读到新鲜、就绪的落地场景，未重发。")


def _shop(
    supervisor: SupplySupervisor, request: SupplyRequest, operation: JsonObject, *, groups: bool = False
) -> JsonObject | None:
    shop = _shop_observation(supervisor, request, operation, quote=True, groups=groups)
    npc = operation["npc_id"]
    rows = shop.get("buy_items")
    if (
        shop.get("open") is not True
        or shop.get("npc_id") != npc
        or shop.get("unavailable") != []
        or shop.get("quantity_dialog") is not None
        or not isinstance(rows, list)
        or not all(isinstance(row, dict) for row in rows)
    ):
        return None
    window = shop.get("window")
    ref = window.get("instance_ref") if isinstance(window, dict) else None
    tab = shop.get("buy_tab_index")
    return {
        "open": True,
        "npc_id": npc,
        "busy": shop.get("busy"),
        **({"window_ref": ref} if isinstance(ref, str) and ref else {}),
        **({"buy_tab_index": tab} if type(tab) is int and tab in (0, 1) else {}),
        **({"recharges": shop.get("recharges"), "groups": shop.get("groups")} if groups else {}),
        "buy_items": [
            {key: item[key] for key in ("item_id", "unit_price", "bundle_quantity", "body_slots") if key in item}
            for item in cast(list[JsonObject], rows)
        ],
    }


def _commerce_receipt(data: JsonObject, operation: JsonObject) -> JsonObject:
    """商店只处理了一笔；整槽和定向购装还须证实具体槽位和实际收支。"""
    selling = operation["kind"] in _SALES
    for key in (
        "mesos_before",
        "mesos_after",
        "quantity_before",
        "quantity_after",
        "shop_quote",
        "slot",
        "count",
        "slot_quantity_after",
        "inventory_slot",
    ):
        value = data.get(key)
        if type(value) is not int or value < 0:
            raise SupplySupervisorError(f"商店成交凭据缺失：{key}")
    count = cast(int, data["count"])
    total = cast(int, data["shop_quote"]) * count
    if (
        data.get("npc_id") != operation["npc_id"]
        or data["slot"] != data.get("inventory_slot")
        or not 0 < data["slot"] <= 0x7FFF
        or data.get("slot_quantity_changed") is not True
        or data.get("actual_total_price") != total
        or data["quantity_after"] != data["quantity_before"] + (-count if selling else count)
        or data["mesos_after"] != data["mesos_before"] + (total if selling else -total)
    ):
        raise SupplySupervisorError("商店、物品槽位、库存或金币变动与交接不符。")
    result: JsonObject = {
        "ok": True,
        "mesos_before": data["mesos_before"],
        "mesos_after": data["mesos_after"],
        "slot": data["slot"],
        "quantity_after": data["quantity_after"],
    }
    if selling:
        if (
            data["slot"] != operation["slot"]
            or type(data.get("slot_quantity_before")) is not int
            or data.get("slot_quantity_before") != count
            or data.get("slot_quantity_after") != 0
            or data.get("slot_cleared") is not True
            or total > operation["max_proceeds"]
        ):
            raise SupplySupervisorError("整槽出售的原槽或成交金额不符。")
        return {**result, "status": "sold", "proceeds": total}
    fingerprint, reference = data.get("fingerprint"), data.get("object_ref")
    if (
        data["mesos_after"] < operation["mesos_reserve"]
        or data.get("slot_quantity_after") != 1
        or not isinstance(fingerprint, str)
        or not re.fullmatch(r"[0-9a-f]{32}", fingerprint)
        or not isinstance(reference, str)
        or not reference
    ):
        raise SupplySupervisorError("购装后未确认保留金币和新增的唯一装备实例。")
    return {**result, "status": "bought", "object_ref": reference, "fingerprint": fingerprint}


def _receipt(response: JsonObject, handoff: JsonObject, request: SupplyRequest) -> JsonObject:
    operation = cast(JsonObject, handoff["operation"])
    data, error = response.get("data"), response.get("error")
    if response.get("ok") is False and isinstance(error, dict):
        # 仅接续明确未派发的错误；提交后观察失败、超时、无回执都不能作为拒绝重试。
        code = error.get("code")
        if operation["kind"] in _SALES and code == "shop_action_rejected":
            details = error.get("details")
            if isinstance(details, dict) and details.get("reason") == "shop_sell_proceeds_limit":
                return {"ok": False, "status": "rejected", "reason": details["reason"]}
        if operation["kind"] == "dismiss_notice" and code in ("agent_notice_rejected", "agent_notice_unconfirmed"):
            # 只恢复观察。原任务会记住这次尝试，不再对该页点击或代答。
            return {"ok": False, "status": "unconfirmed", "reason": code}
        details = error.get("details")
        cause = details.get("cause") if isinstance(details, dict) else None
        if str(operation["kind"]).startswith("pet_"):
            print(f"宠物操作停止：{operation['kind']} {code} {cause or ''}", file=sys.stderr, flush=True)
        if (operation["kind"], code) in (
            ("shop_recharge", "shop_recharge_rejected"),
            ("pet_wear", "pet_wear_rejected"),
            ("pet_wear_set", "pet_wear_rejected"),
        ):
            return {
                "ok": False,
                "status": "rejected",
                "reason": code,
                **({"cause": cause} if isinstance(cause, str) and cause else {}),
            }
        if operation["kind"] in (
            "pet_check",
            "pet_summon",
            "pet_login",
            "pet_offers_login",
            "pet_set_login",
        ) and code in (
            "pet_target_invalid",
            "pet_preflight_failed",
            "pet_target_changed",
            "pet_window_blocked",
            "pet_guide_not_closed",
            "pet_focus_blocked",
            "pet_slot_unavailable",
            "pet_window_missing",
            "pet_state_changed",
            "pet_key_changed",
            "pet_indicator_unavailable",
        ):
            print(f"宠物核验停止：{code} {error.get('message', '')}", file=sys.stderr, flush=True)
            if code == "pet_slot_unavailable":
                return {"ok": False, "status": "rejected", "reason": code, "cause": cause}
            return {"ok": False, "status": "unconfirmed", "reason": code}
        if code == "pet_potion_rejected" and operation["kind"] in ("pet_hp", "pet_mp"):
            return {
                "ok": False,
                "status": "rejected",
                "reason": code,
                "script_id": details.get("script_id") if isinstance(details, dict) else None,
            }
        if code in (
            "pet_purchase_rejected",
            "shop_action_rejected",
            "shop_sale_guard_invalid",
            "shop_sale_subject_changed",
            "shop_sale_dominator_changed",
            "shop_current_equipment_changed",
            "inventory_full",
            "skills_unavailable",
            "shop_lifecycle_rejected",
            "shop_action_publish_failed",
            "shop_lifecycle_publish_failed",
            "shop_open_npc_out_of_range",
            "shop_open_npc_changed",
            "shop_open_scene_unavailable",
            "shop_blocks_open",
            "dialog_blocks_shop_open",
            "shop_closed",
            "shop_unavailable",
            "shop_window_unavailable",
            "shop_item_unsupported",
            "shop_item_missing",
            "shop_item_ambiguous",
            "shop_price_unsupported",
            "insufficient_mesos",
            "insufficient_items",
            "mesos_unavailable",
            "inventory_unavailable",
            "shop_quote_changed",
            "shop_transaction_pending",
            "shop_quantity_dialog_open",
            "reservation_failed",
            "input_busy",
        ):
            return {"ok": False, "status": "rejected", "reason": code}
    if response.get("ok") is not True or not isinstance(data, dict):
        code = error.get("code") if isinstance(error, dict) else None
        if str(operation["kind"]).startswith("shop_") and isinstance(code, str):
            raise SupplySupervisorError(f"{operation['kind']} 未确认：{code}。")
        raise SupplySupervisorError("主控操作缺少明确回执。")
    kind = operation["kind"]
    if kind == "dismiss_notice":
        if (
            data.get("status") not in ("dismissed", "already_closed")
            or data.get("character_id") != request.character_id
            or data.get("npc_id") != operation["npc_id"]
        ):
            raise SupplySupervisorError("任务说明页回执不属于当前角色或原窗口。")
        status = data["status"]
    elif kind in ("redeem", "expand"):
        status = data.get("status")
        if data.get("request_id") != request.request_id or data.get("character_id") not in (None, request.character_id):
            raise SupplySupervisorError("补给快捷服务回执身份不匹配。")
        if status == "rejected":
            return {"ok": False, "status": status, "reason": data.get("reason")}
        # 未确认只恢复待命，主控保留该项未决收据，不会误把重复请求当作成交。
        if status != "claimed" or data.get("character_id") != request.character_id:
            return {"ok": False, "status": "unconfirmed", "reason": data.get("reason")}
        if kind == "redeem" and type(data.get("count")) is int and data["count"] == operation["count"]:
            return {"ok": True, "status": "redeemed", "count": data["count"]}
        if (
            kind == "expand"
            and data.get("capacity_before") == operation["capacity"]
            and data.get("capacity_after") == cast(int, operation["capacity"]) + 8
            and data.get("price") == 6800
        ):
            return {"ok": True, "status": "expanded", "capacity_after": data["capacity_after"], "price": data["price"]}
        return {"ok": False, "status": "unconfirmed", "reason": "receipt_mismatch"}
    elif kind in ("claim_newbie", "teleport"):
        status = data.get("status")
        if data.get("request_id") != request.request_id or data.get("character_id") != request.character_id:
            raise SupplySupervisorError("快捷服务回执身份不匹配。")
        if status == "rejected":
            return {"ok": False, "status": status, "reason": data.get("reason")}
        if kind == "teleport":
            if status == "unknown" and data.get("destination") == operation["destination"]:
                raise _TeleportUnconfirmed(f"传送结果未确认：{data.get('reason')}。未重发。")
            if status != "arrived" or data.get("map_id") != operation["destination"]:
                raise SupplySupervisorError("传送结果未确认。")
        elif status not in ("claimed", "already_claimed"):
            raise SupplySupervisorError("新人福利结果未确认。")
    elif kind in ("pet_set", "pet_set_login"):
        if data.get("character_id") != request.character_id:
            raise SupplySupervisorError("宠物首购回执角色不符。")
        if data.get("status") == "stored_in_locker":
            return {"ok": True, "status": "stored_in_locker", "character_id": request.character_id}
        credit, manifest = data.get("credit"), data.get("manifest")
        if (
            type(credit) is not int
            or credit < 0
            or not isinstance(manifest, str)
            or not re.fullmatch(r"(?:[0-9]{7}:[0-9]{8}:[1-9][0-9]{0,9};){10}", manifest)
        ):
            raise SupplySupervisorError("未确认宠物整套报价与余额。")
        quoted = [tuple(map(int, row.split(":"))) for row in manifest[:-1].split(";")]
        if operation["manifest"] not in (manifest, "".join(f"{item}:{sn}:0;" for item, sn, _ in quoted)):
            raise SupplySupervisorError("商城返回的清单与主控预设或原价不符。")
        remaining = credit - sum(price for _, _, price in quoted)
        rows = data.get("items")
        if remaining < 0:
            if data.get("status") != "insufficient_credit" or rows is not None or "credit_after" in data:
                raise SupplySupervisorError("整套预算不足时出现不一致的交易记录。")
        else:
            if (
                data.get("status") != "delivered_set"
                or data.get("credit_after") != remaining
                or not isinstance(rows, list)
                or len(rows) != len(quoted)
            ):
                raise SupplySupervisorError("未确认宠物整套到账。")
            for row, (item, sn, price) in zip(rows, quoted):
                credit -= price
                if (
                    not isinstance(row, dict)
                    or (row.get("item_id"), row.get("sn"), row.get("price"), row.get("credit_after"))
                    != (item, sn, price, credit)
                    or type(row.get("slot")) is not int
                    or not 1 <= row["slot"] <= 24
                    or not isinstance(row.get("instance"), str)
                    or not re.fullmatch(r"[1-9][0-9]*", row["instance"])
                ):
                    raise SupplySupervisorError("单件取出或扣款与整套清单不符。")
        return {**data, "ok": True}
    elif kind in ("pet_offers", "pet_offers_login"):
        if data.get("status") == "unavailable":
            return {"ok": False, "status": "unavailable", "reason": data.get("reason")}
        if data.get("character_id") != request.character_id or data.get("status") not in ("quoted", "stored_in_locker"):
            raise SupplySupervisorError("商城报价角色或清单状态不符。")
        return {
            "ok": True,
            **{key: data[key] for key in ("status", "credit", "offers", "ambiguous_offers") if key in data},
        }
    elif kind in ("pet_buy", "pet_wear", "pet_wear_set", "pet_hp", "pet_mp"):
        if data.get("character_id") != request.character_id:
            raise SupplySupervisorError("宠物操作的角色不符。")
        if kind == "pet_buy":
            if (
                data.get("status") != "delivered"
                or any(data.get(k) != operation[k] for k in ("item_id", "sn", "price"))
                or data.get("credit_after") != operation["credit"] - operation["price"]
                or not isinstance(data.get("instance"), str)
                or not data["instance"].isdecimal()
                or type(data.get("slot")) is not int
                or data["slot"] <= 0
            ):
                raise SupplySupervisorError("商城成交回执与原清单不符。")
        elif kind == "pet_wear_set":
            completed = data.get("completed")
            total = cast(str, operation["manifest"]).count(";")
            if (
                any(data.get(key) != operation[key] for key in ("pet_id", "instance", "manifest"))
                or type(data.get("instance")) is not int
                or type(completed) is not int
                or not 0 <= completed <= total
                or data.get("status") != ("equipped" if completed == total else "interrupted")
            ):
                raise SupplySupervisorError("穿戴进度与原宠物、待穿清单或完成状态不符。")
        elif kind == "pet_wear":
            if data.get("status") != "equipped" or any(data.get(k) != operation[k] for k in _FIELDS[kind]):
                raise SupplySupervisorError("宠物穿戴物品或原实例不符。")
        elif (
            data.get("status") != "bound"
            or data.get("column") != kind.removeprefix("pet_")
            or any(data.get(k) != operation[k] for k in _FIELDS[kind])
        ):
            raise SupplySupervisorError("未确认宠物药栏、原宠物实例和药品剂量。")
        return {**data, "ok": True}
    elif kind in ("pet_check", "pet_summon", "pet_login"):
        if (
            data.get("character_id") != request.character_id
            or data.get("item_id") != operation["item_id"]
            or data.get("slot") != operation["slot"]
            or data.get("status") not in ("stored", "active", "unconfirmed")
        ):
            raise SupplySupervisorError("宠物出战核对的身份或状态不符。")
        status = data["status"]
    elif kind == "shop_open" and data.get("opened") is True and data.get("npc_id") == operation["npc_id"]:
        status = "opened"
    elif kind == "shop_close" and data.get("closed") is True:
        status = "closed"
    elif kind in ("shop_recharge", "shop_buy_group"):
        if (
            data.get("completed") is not True
            or data.get("character_id") != request.character_id
            or data.get("instance_id") != request.instance_id
            or data.get("run_id") != request.run_id
            or data.get("scene_generation") != handoff["scene_generation"]
            or any(data.get(k) != operation[k] for k in ("item_id", "npc_id"))
            or type(data.get("mesos_before")) is not int
            or data.get("mesos_after") != data["mesos_before"] - operation["cost"]
        ):
            raise SupplySupervisorError("补充组的实例、槽位或扣款不符。")
        if kind == "shop_recharge":
            if (
                data.get("slot") != operation["slot"]
                or data.get("quantity_before") != operation["quantity"]
                or data.get("quantity_after") != operation["capacity"]
            ):
                raise SupplySupervisorError("充值原槽或充满数量不符。")
            status = "recharged"
        elif (
            data.get("capacity") == operation["capacity"]
            and data.get("shop_quote") == operation["cost"]
            and data.get("count") == 1
        ):
            status = "bought_group"
        else:
            raise SupplySupervisorError("未确认一笔新增一整组。")
    elif (
        kind in ("shop_buy", "shop_buy_equipment", *_SALES)
        and data.get("completed") is True
        and data.get("trade_result") is True
        and data.get("direction") == ("sell" if kind in _SALES else "buy")
        and data.get("item_id") == operation["item_id"]
        and data.get("count") == operation.get("count", 1)
        and (kind in _SALES or data.get("shop_quote") == operation["unit_price"])
        and data.get("character_id") == request.character_id
        and data.get("run_id") == request.run_id
        and data.get("instance_id") == request.instance_id
        and data.get("scene_generation") == handoff["scene_generation"]
    ):
        if kind != "shop_buy":
            return _commerce_receipt(data, operation)
        status = "bought"
    else:
        raise SupplySupervisorError("商店回执与本次操作不符。")
    result: JsonObject = {"ok": True, "status": status}
    for key in ("cash_before", "cash_after", "mesos_before", "mesos_after", "quantity_after", "close_error", "price"):
        if key in data:
            result[key] = data[key]
    return result


def _execute(supervisor: SupplySupervisor, request: SupplyRequest, handoff: JsonObject) -> JsonObject:
    session = request.request_id
    operation = cast(JsonObject, handoff["operation"])
    args = _arguments(operation, session)
    kind = operation["kind"]
    if kind == "pet_summon":
        target = cast(JsonObject, handoff["resume"]).get("login_pet")
        if target is not None:
            if (
                not isinstance(target, dict)
                or target.get("character_id") != request.character_id
                or target.get("slot") != operation["slot"]
                or target.get("item_id") != operation["item_id"]
                or not isinstance(target.get("instance"), str)
                or not re.fullmatch(r"[1-9][0-9]*", target["instance"])
            ):
                raise SupplySupervisorError("召唤目标与登录时的原宠不符。")
            args.extend(["--pet-instance", target["instance"]])
    if kind in ("redeem", "expand"):
        resume = cast(JsonObject, handoff["resume"])
        if resume.get("kind") != kind or resume.get("auto") is not True or resume.get("previous"):
            raise SupplySupervisorError("不是闲时补给的原交接。")
    if kind in ("pet_set", "pet_set_login"):
        resume = cast(JsonObject, handoff["resume"])
        startup = resume.get("startup")
        if (
            resume.get("kind") != "pet"
            or resume.get("purchase") is not True
            or not isinstance(startup, dict)
            or startup.get("phase") != kind
            or startup.get("manifest") != operation["manifest"]
            or startup.get("character_id") != request.character_id
            or startup.get("instance") is not None
            or startup.get("resume_only")
            or not operation["manifest"].startswith(f"{startup.get('pet_id')}:")
            or bool(startup.get("quoted")) != (":0;" not in operation["manifest"])
        ):
            raise SupplySupervisorError("整套首购必须来自同角色主控的未交付原清单。")
    if kind == "pet_wear_set":
        resume = cast(JsonObject, handoff["resume"])
        startup = resume.get("startup")
        origin = handoff.get("origin")
        manifest = cast(str, operation["manifest"])
        if (
            resume.get("kind") != "pet"
            or resume.get("purchase") is not True
            or not isinstance(startup, dict)
            or startup.get("phase") != kind
            or startup.get("character_id") != request.character_id
            or startup.get("pet_id") != operation["pet_id"]
            or startup.get("instance") != str(operation["instance"])
            or startup.get("worn") != 9 - manifest.count(";")
            or not manifest.startswith(f"{operation['item_id']}:{operation['slot']};")
            or not isinstance(origin, dict)
            or any(type(origin.get(k)) is not int for k in ("x", "y", "hp"))
            or origin["hp"] <= 0
        ):
            raise SupplySupervisorError("整套穿戴缺少同角色的受控落点或原宠物进度。")
        positions = startup.get("positions")
        if not isinstance(positions, dict) or any(
            positions.get(item) != int(slot) for item, slot in (row.split(":") for row in manifest[:-1].split(";"))
        ):
            raise SupplySupervisorError("待穿清单与主控核实的装备槽不符。")
        args.extend(["--origin", str(origin["x"]), str(origin["y"]), str(origin["hp"])])
    shop = _shop(supervisor, request, operation) if kind == "shop_close" else None
    _check_scene(supervisor, request, handoff)
    if not 0 <= supervisor.now_ms() - request.created_ms <= _TTL_MS:
        raise SupplySupervisorError("主控交接已过期。")
    supervisor._write_fence(request, "processing", "agent:dispatch", str(kind), session)
    try:
        if kind == "shop_close" and (not shop or shop["busy"] is not False):
            result: JsonObject = {"ok": False, "status": "rejected", "reason": "shop_changed"}
        else:
            response = supervisor.runner(args, 150 if args[0] in ("quick", "pet") else 20)
            result = _receipt(response, handoff, request)
        if kind in ("shop_open", "shop_buy", "shop_buy_equipment", "shop_buy_group", "shop_recharge", *_SALES):
            # 后续报价缺失不能抹掉已确认的本次成交或明确拒绝，也不能沿用旧报价。
            try:
                result["shop"] = _shop(
                    supervisor,
                    request,
                    operation,
                    groups=cast(JsonObject, handoff["resume"]).get("needs_groups") is True,
                )
            except SupplySupervisorError as error:
                result["shop_error"] = error.message
        shopping = kind in ("pet_offers", "pet_offers_login", "pet_buy", "pet_set", "pet_set_login", "expand")
        potion_script = None
        if kind in ("pet_hp", "pet_mp"):
            potion_script = result.get("script_id")
            if (potion_script is not None or result["ok"]) and (
                not isinstance(potion_script, str)
                or not re.fullmatch(r"[a-f0-9]{32}", potion_script)
                or potion_script == session
            ):
                raise SupplySupervisorError("药栏操作缺少独立脚本终态。")
        # 明确拒绝可能发生在入店前，或进入商城核价后正常返回原地图。后者场景代次已增加，
        # 不能把一次未成交的安全退出升级为未知扣款、冻结角色。仍须同一实例、角色、地图和放键终态。
        shop_return = (True if result["ok"] else None) if shopping else False
        result.update(
            _check_scene(
                supervisor,
                request,
                handoff,
                arrived=result["status"] == "arrived",
                shop_return=shop_return,
                potion_script=potion_script,
            )
        )
    except SupplySupervisorError as error:
        supervisor._write_fence(request, "unknown", "agent:stopped", error.message, session)
        if isinstance(error, _TeleportUnconfirmed):
            raise
        raise SupplySupervisorError(error.message, uncertain=True, retain_lease=True) from error

    # 落盘先于续启。即使续启回执丢失，也不可重做已完成的交易。
    supervisor._write_fence(request, "completed", "agent:" + str(result["status"]), str(kind), session)
    return {
        "previous_session": session,
        "character_id": request.character_id,
        "resume": handoff["resume"],
        "operation": operation,
        "result": result,
    }


def _resume(supervisor: SupplySupervisor, payload: JsonObject) -> None:
    previous = os.environ.get(_RESUME)
    os.environ[_RESUME] = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    try:
        started = supervisor._data(["script", "start"])
        if started.get("status") not in ("running", "completed"):
            raise SupplySupervisorError("续启主控未运行。")
    finally:
        if previous is None:
            os.environ.pop(_RESUME, None)
        else:
            os.environ[_RESUME] = previous


def _reject_handoff(destination: Path) -> None:
    # 原子发布且不覆盖已经到达的结果。
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=destination.parent, delete=False) as output:
        temporary = Path(output.name)
        output.write(b"rejected=agent_handoff_failed\n")
    try:
        os.link(temporary, destination)
    except FileExistsError:
        return
    finally:
        temporary.unlink()


def poll(supervisor: SupplySupervisor) -> bool:
    if not maintenance_supported():
        return False
    path = supervisor.bot_root / "agent-operation.request"
    queue_result = None
    consumed = False
    try:
        try:
            with path.open("rb") as wake:
                signal = wake.read(35)
                wake_ms = os.fstat(wake.fileno()).st_mtime_ns // 1_000_000
        except FileNotFoundError:
            return False
        if not re.fullmatch(rb"[0-9a-f]{32}\r?\n", signal):
            path.unlink()
            return True
        session = signal[:32].decode("ascii")
        # _data 会丢失具体错误码。仅初读快照过旧允许等下次采样，不能把写入后的同名错误当未派发。
        response = supervisor.runner(["script", "status"], 10)
        age = supervisor.now_ms() - wake_ms
        report = response.get("data")
        if response.get("ok") is not True or not isinstance(report, dict):
            failure = response.get("error")
            if (
                response.get("ok") is False
                and isinstance(failure, dict)
                and failure.get("code") == "stale_bridge_state"
                and 0 <= age <= _TTL_MS
            ):
                return False
            raise SupplySupervisorError("未能取得当前主控终态。")
        script = report.get("script")
        if (
            age <= _TTL_MS
            and isinstance(script, dict)
            and script.get("id") == session
            and script.get("status") == "running"
        ):
            # 唤醒先于 Lua return，等原生完成发布，不能在此窗口派发。
            return False
        if not supervisor._released(report, session):
            raise SupplySupervisorError("主控未正常结束或尚有输入未释放。")
        controller = cast(BridgeScript, script)
        handoff = controller.get("return_value")
        if (
            not is_agent_manager(controller)
            or controller.get("reason") != "script_returned"
            or controller.get("return_reason") != "agent_handoff"
            or not isinstance(handoff, dict)
            or handoff.get("kind") != "agent_operation"
            or handoff.get("done") is not True
            or not isinstance(handoff.get("operation"), dict)
            or not isinstance(handoff.get("resume"), dict)
            or not _complete(handoff)
        ):
            raise SupplySupervisorError("没有已确认的镜像主控交接。")
        character, scene, origin = handoff.get("character_id"), handoff.get("scene_generation"), handoff.get("map_id")
        created = handoff.get("created_ms")
        run, instance = supervisor._identity()
        if (
            type(character) is not int
            or character <= 0
            or type(scene) is not int
            or scene <= 0
            or type(origin) is not int
            or origin < 0
            or type(created) is not int
            or report.get("run_id") != run
            or report.get("instance_id") != instance
            or report.get("scene_generation") != scene
        ):
            raise SupplySupervisorError("主控交接身份不匹配。")
        request = SupplyRequest(session, "agent-operation", created, run, instance, character)
        if supervisor._read_fence(request) is not None:
            path.unlink()
            return True
        resume = cast(JsonObject, handoff["resume"])
        identifier = resume.get("id")
        if resume.get("kind") == "move" or (resume.get("kind") == "supply" and identifier not in (None, "")):
            if not isinstance(identifier, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", identifier):
                raise SupplySupervisorError("交接回执 ID 无效。")
            directory = supervisor.bot_root / "queue/move-results"
            if directory.resolve() != supervisor.bot_root.resolve() / "queue/move-results":
                raise SupplySupervisorError("交接回执目录不属于当前机器人邮箱。")
            queue_result = directory / identifier
            if queue_result.exists():
                path.unlink()
                return True
        if age > _TTL_MS or not 0 <= supervisor.now_ms() - created <= _TTL_MS:
            raise SupplySupervisorError("主控交接已过期。")
        try:
            with supervisor._workflow_control(request):
                # 取得独占租约才消费唤醒。续启可能立即发布下一条，退出时不能再删同名文件。
                path.unlink()
                consumed = True
                if supervisor._read_fence(request) is not None:
                    return True
                command = report.get("command")
                if (
                    not isinstance(command, dict)
                    or command.get("status") != "completed"
                    or command.get("reason") != "script_returned"
                ):
                    raise SupplySupervisorError("原交接命令终态不符。")
                command = command.copy()
                try:
                    payload = _execute(supervisor, request, handoff)
                except _TeleportUnconfirmed:
                    supervisor.pending_idle = IdleRecovery(request, handoff, command)
                    raise
                try:
                    if handoff["operation"]["kind"] == "teleport":
                        supervisor.resume_handoff(request, handoff, command, payload)
                    else:
                        _resume(supervisor, payload)
                    queue_result = None
                except SupplySupervisorError as error:
                    if error.uncertain:
                        # 续启回执丢失不能证明新主控没有接手，避免与其真实结果冲突。
                        queue_result = None
                    raise
        except SupplySupervisorError as error:
            cause = error.__cause__
            if isinstance(cause, ClientError) and cause.code == "input_busy":
                cause = cause.__cause__
            if not consumed and not error.uncertain and isinstance(cause, BlockingIOError):
                # 只等锁，不重写文件和授权时间。每轮都重新核验同一原生终态与防重记录。
                return False
            raise
    except (OSError, SupplySupervisorError) as error:
        print(f"主控交接停止：{error}", file=sys.stderr)
        try:
            if not consumed:
                path.unlink(missing_ok=True)
            if queue_result is not None:
                _reject_handoff(queue_result)
        except OSError as failure:
            print(f"主控交接清理或写入回执失败：{failure}", file=sys.stderr)
            return False
    return True
