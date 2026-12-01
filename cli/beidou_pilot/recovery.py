"""按明确请求完成本端正常复活，并核对同一角色恢复。"""

import time
from typing import cast

from .backend import Backend, ClientError, JsonObject
from .bot_package import is_survival_script
from .bridge import BridgeClient
from .ui import read_ui


def revive(backend: Backend, *, expected_run: tuple[str, str] | None = None) -> JsonObject:
    """提交一次普通复活动作，并核对同一角色恢复。"""
    before = backend.read("observe")
    character = cast(JsonObject | None, before["character"])
    if character is None or before["native_values_valid"] is not True:
        raise ClientError("character_unavailable", "尚无可用角色读数。")
    if cast(int, character["hp"]) > 0:
        return {"status": "already_alive", "changed": False, "state": before}
    deadline = time.monotonic() + 3
    window = None
    while time.monotonic() < deadline:
        ui = read_ui(backend)
        matches = [w for w in ui["windows"] if w["vtables"][0] == "0xb3b1a8"]
        if len(matches) == 1:
            window = matches[0]
            break
        time.sleep(0.15)
    if window is None:
        raise ClientError("revive_dialog_unavailable", "角色已死亡，尚未出现唯一复活确认窗口，未发送请求。")
    buttons = window["buttons"]
    if len(buttons) != 1 or buttons[0]["control_id"] != 1 or buttons[0].get("enabled") is not True:
        raise ClientError("revive_layout_changed", "复活窗口确认按钮不可用，未发送请求。", {"window": window})
    from .strategies import compile_strategy
    from .strategy_scene import scene_context

    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    snapshot = bridge.snapshot()
    if expected_run is not None and (snapshot["instance_id"], snapshot["run_id"]) != expected_run:
        raise ClientError("bridge_identity_changed", "原生桥实例身份已变化，未发送复活请求。")
    scripts = snapshot.get("scripts", [])
    running = [script for script in scripts if script["status"] == "running"]
    # Only the bundled potion-only session can coexist with a dead-character
    # revive. Its own item input still has to be released before admission.
    guard = None
    if len(running) == 1 and running[0]["error"] is None and is_survival_script(running[0]):
        guard = running[0]["id"]
    terminal = {"completed", "cancelled", "failed", "rejected"}
    command = snapshot["command"]
    if (
        any(
            script["id"] != guard and (script["status"] not in terminal or script["control_released"] is not True)
            for script in scripts
        )
        or (command["status"] not in terminal | {"idle"} and (guard is None or command.get("script_id") != guard))
        or snapshot["held_keys"]
    ):
        raise ClientError("input_busy", "原生脚本或输入尚未释放，未发送复活请求。")
    scene = scene_context(snapshot)
    if scene["character_id"] != character["id"]:
        raise ClientError("character_changed", "提交期间角色已变化，停止操作。")
    script = """local requested = false
local retry_until
local function main(context)
    if requested then
        local status = context.game.player.status().slots.transaction
        if status.feedback_session_id == context.tick.script_id then
            local reason = status.reason
            if reason == "character_unavailable" or reason == "already_alive"
                or reason == "revive_not_requestable" or reason == "revive_ui_unavailable"
                or reason == "revive_dialog_ambiguous" or reason == "revive_dialog_unavailable"
                or reason == "revive_layout_changed" or reason == "revive_already_dispatched"
                or status.effect == "rejected" then error(reason or "revive_request_rejected") end
            -- A cleared intent only advances to the read-only recovery check.
            if status.dispatched or reason == "native_input_cleared" then return "done" end
            if status.input_action ~= "revive" then error(reason or "revive_not_dispatched") end
        end
        if status.session_id ~= context.tick.script_id or status.input_action ~= "revive" then
            error("revive_not_dispatched")
        end
        return
    end
    if retry_until and context.tick.time >= retry_until then error("input_busy") end
    local ok, reason = context.game.player.revive()
    if not ok then
        if reason == "input_busy" then
            retry_until = retry_until or context.tick.time + 2
            return
        end
        error(reason or "revive_request_rejected")
    end
    requested = true
end
"""
    request = bridge.run_script(
        code=compile_strategy(
            script,
            {},
            scene,
        ),
        seconds=6,
        timeout=9,
    )
    deadline = time.monotonic() + 6
    after = before
    while time.monotonic() < deadline:
        after = backend.read("observe")
        updated = cast(JsonObject | None, after["character"])
        if updated is not None and after["native_values_valid"] is True:
            if updated["id"] != character["id"]:
                raise ClientError("character_changed", "确认期间角色已变化，停止操作。")
            if cast(int, updated["hp"]) > 0 and after["map_id"] is not None and after["position"] is not None:
                ui_after = read_ui(backend)
                remaining = [window for window in ui_after["windows"] if window["vtables"][0] == "0xb3b1a8"]
                if not ui_after["unavailable"] and not remaining:
                    return {"status": "revived", "changed": True, "before_map": before["map_id"], "state": after}
        time.sleep(0.15)
    raise ClientError("revive_not_confirmed", "复活请求结果尚未确认，未观察到恢复，不重复请求。", {"state": after})
