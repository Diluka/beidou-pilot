"""幂等打开客户端并用普通 GUI 完成已有角色登录。"""

import json
import os
from pathlib import Path
import time
from typing import cast
import uuid

from .backend import Backend, JsonObject
from .errors import ClientError
from .profile import LoginProfile


def _fsync_directory(directory: Path) -> None:
    descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def _persist_character_attempt(path: Path, attempt: JsonObject) -> None:
    descriptor = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        json.dump(attempt, stream, ensure_ascii=False, indent=2)
        stream.flush()
        os.fsync(stream.fileno())
    _fsync_directory(path.parent)


def open_game(backend: Backend, *, profile: LoginProfile,
              server: Path | None = None,
              timeout: float = 90) -> JsonObject:
    """使用本镜像的正常 GUI 流程登录并核对本容器角色。"""
    channel = profile.channel + 1
    if not 1 <= channel <= 20 or not 5 <= timeout <= 180:
        raise ClientError("invalid_open_options", "频道须为 1 至 20，等待时间须为 5 至 180 秒。")
    if profile.world != 0:
        raise ClientError("unsupported_world", "原版 GUI 自动登录仅支持世界 0。", {"requested": profile.world})
    runtime = backend.runtime
    runtime.verify_request(server)
    if not runtime.running:
        raise ClientError("client_not_running", "本容器客户端已退出，请使用工作台入口重新启动。")
    character_attempt_path = runtime.run_dir / "open-character-attempt.json"
    character_attempt: JsonObject | None = None
    if character_attempt_path.exists():
        try:
            raw_attempt = json.loads(character_attempt_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise ClientError("open_character_attempt_invalid",
                              "选角提交记录不可读，已停止全部登录输入并保留现场。",
                              {"attempt": str(character_attempt_path), "reason": str(error)}) from error
        if (not isinstance(raw_attempt, dict) or raw_attempt.get("protocol") != 1
                or raw_attempt.get("operation") != "select_character"
                or raw_attempt.get("run_id") != runtime.run_id
                or raw_attempt.get("character_id") != profile.character_id
                or not isinstance(raw_attempt.get("request_id"), str)):
            raise ClientError("open_character_attempt_invalid",
                              "选角提交记录与当前运行或目标角色不一致，已停止全部登录输入。",
                              {"attempt": str(character_attempt_path)})
        character_attempt = cast(JsonObject, raw_attempt)
    deadline = time.monotonic() + timeout

    def observe_stage(pause: float = 0) -> JsonObject:
        # 只重读阶段，不重放任何输入。确认选中角色时也使用同一观察期限。
        while True:
            remaining = deadline - time.monotonic()
            if pause and remaining > 0:
                time.sleep(min(pause, remaining))
            report = backend.read("stage", "--open-deadline", str(deadline))
            if ("observation_error" not in report or report.get("renderer") == "software"
                    or time.monotonic() >= deadline):
                return report
            pause = .1

    stage = observe_stage()
    resumed = stage["stage"] == "IN_GAME"
    completed: list[str] = []
    while True:
        current = stage["stage"]
        if current == "IN_GAME" and time.monotonic() < deadline:
            if (backend.root / "state/agent-bridge-build.json").is_file():
                from .bridge import BridgeClient

                try:
                    native_ready = BridgeClient(backend.root).snapshot()["ready"]
                except ClientError as error:
                    if error.code not in {"bridge_unavailable", "stale_bridge_state", "bridge_session_mismatch"}:
                        raise
                    native_ready = False
                if not native_ready:
                    if time.monotonic() >= deadline:
                        raise ClientError("in_game_observation_unavailable", "角色已入图，但原生桥尚未恢复有效采样。", stage)
                    stage = observe_stage(.1)
                    continue
            observed = backend.read("observe")
            current_character = observed.get("character")
            if (time.monotonic() >= deadline or observed.get("native_values_valid") is not True
                    or observed.get("position") is None or not isinstance(current_character, dict)):
                raise ClientError("in_game_observation_unavailable", "入图状态尚不能可靠确认。", stage)
            if current_character.get("id") != profile.character_id:
                raise ClientError("open_character_identity_mismatch", "客户端已入图，但角色 CID 与账号配置不一致。",
                                  {"expected_character_id": profile.character_id, "character": current_character})
            return {"ready": True, "started": False, "resumed": resumed,
                    "skipped_login": "login" not in completed, "actions": completed,
                    "character": current_character, "channel": channel,
                    "server_file": str(backend.root / "server.json"),
                    "source_revision": runtime.source_revision, "image": runtime.image,
                    "stage": stage, "state": observed}
        if current in {"STOPPED", "UNKNOWN"} or time.monotonic() >= deadline:
            diagnostic = backend.root / "runtime/runs" / ("open-diagnostic-" + uuid.uuid4().hex + ".json")
            diagnostic.parent.mkdir(parents=True, exist_ok=True)
            with diagnostic.open("x") as stream:
                json.dump({"stage": stage, "completed_actions": completed,
                           "requested_channel": channel, "requested_character_id": profile.character_id,
                           "character_attempt": character_attempt,
                           "server_file": str(backend.root / "server.json")},
                          stream, ensure_ascii=False, indent=2)
            code = ("open_character_result_unknown" if character_attempt is not None
                    else "open_stage_unknown" if current in {"STOPPED", "UNKNOWN"} else "open_timeout")
            raise ClientError(code,
                              "选角提交结果未知，已停止全部登录输入并保留现场。"
                              if character_attempt is not None
                              else "客户端未达到可确认的入图状态，已保存诊断并保留现场。",
                              {"stage": stage, "completed_actions": completed,
                               "character_attempt": character_attempt, "attempt": str(character_attempt_path),
                               "diagnostic": str(diagnostic), "server_file": str(backend.root / "server.json")})
        if character_attempt is not None:
            stage = observe_stage(.1)
            continue
        if stage.get("renderer") == "software":
            raise ClientError("software_renderer", "当前客户端使用软件渲染，停止自动登录并保留诊断现场。", stage)
        login = stage.get("login")
        pending = isinstance(login, dict) and (login.get("request_pending") or login.get("transition_pending"))
        if current in {"LOGIN", "WORLD_SELECT", "CHANNEL_SELECT", "CHARACTER_SELECT"} and not pending:
            geometry = stage.get("game_geometry")
            if not isinstance(geometry, dict) or geometry.get("width") != 1280 or geometry.get("height") != 720:
                raise ClientError("unsupported_login_geometry", "登录布局须为当前已验证的 1280×720 游戏区。", stage)
            x, y = cast(int, geometry["x"]), cast(int, geometry["y"])
            if current == "LOGIN" and "login" not in completed:
                if stage.get("renderer") != "intel":
                    stage = observe_stage(.5)
                    continue
                backend.desktop([{"action": "click", "x": x + 727, "y": y + 308}])
                backend.text("runtime-ui", "key", "ctrl+a")
                backend.text("runtime-ui", "type-private", payload=profile.username)
                backend.desktop([{"action": "click", "x": x + 727, "y": y + 336}])
                backend.text("runtime-ui", "key", "ctrl+a")
                backend.text("runtime-ui", "type-private", payload=profile.password)
                backend.desktop([{"action": "click", "x": x + 880, "y": y + 306}])
                completed.append("login")
            elif current == "WORLD_SELECT" and "world" not in completed:
                backend.desktop([{"action": "click", "x": x + 483, "y": y + 213},
                               {"action": "wait", "seconds": 0.7},
                               {"action": "hold", "keys": ["Return"], "seconds": 0.1}])
                completed.append("world")
            elif current == "CHANNEL_SELECT" and "channel" not in completed:
                panel = cast(JsonObject, stage["channel_panel"])
                channels = cast(list[JsonObject], panel["channels"])
                matches = [entry for entry in channels if entry["channel"] == channel]
                if len(matches) != 1:
                    raise ClientError("channel_unavailable", "频道面板未提供请求频道。",
                                      {"requested": channel, "channels": channels})
                rect = matches[0]["root_rect"]
                if not isinstance(rect, dict):
                    raise ClientError("channel_layout_unavailable", "频道格子尚未获得可靠窗口投影，未点击。", stage)
                backend.desktop([{"action": "double-click", "x": (cast(int, rect["left"]) + cast(int, rect["right"])) // 2,
                               "y": (cast(int, rect["top"]) + cast(int, rect["bottom"])) // 2}])
                completed.append("channel")
            elif current == "CHARACTER_SELECT" and "character" not in completed:
                if cast(JsonObject, login).get("characters_available") is not True:
                    raise ClientError("character_list_unavailable", "角色页已识别，但角色名单尚不能可靠解析；未发送选角输入。", stage)
                characters = cast(list[JsonObject], cast(JsonObject, login)["characters"])
                matches = [entry for entry in characters if entry["id"] == profile.character_id]
                if len(matches) != 1:
                    raise ClientError("character_not_unique", "角色列表未唯一匹配目标角色；不自动创建角色。",
                                      {"requested": profile.character_id, "characters": characters})
                selected = matches[0]
                active_index = cast(int, cast(JsonObject, login)["selected_index"])
                desired_index = cast(int, selected["index"])
                # CUIAvatar 的 Left/Right 会同步 CLogin 索引，并自动切换每页三个角色。
                while active_index != desired_index:
                    expected_index = 0 if active_index == -1 else active_index + (1 if active_index < desired_index else -1)
                    key = "Right" if active_index < desired_index else "Left"
                    backend.desktop([{"action": "hold", "keys": [key], "seconds": 0.08},
                                     {"action": "wait", "seconds": 0.15}])
                    selection = observe_stage()
                    selected_login = selection.get("login")
                    if (time.monotonic() >= deadline or selection["stage"] != "CHARACTER_SELECT"
                            or not isinstance(selected_login, dict) or selected_login.get("selected_index") != expected_index):
                        raise ClientError("character_selection_unconfirmed", "角色键盘选择未由客户端索引确认，未继续输入或开始游戏。", selection)
                    active_index = expected_index
                submission = observe_stage()
                submission_login = submission.get("login")
                windows = submission.get("windows")
                if (time.monotonic() >= deadline or submission.get("stage") != "CHARACTER_SELECT"
                        or not isinstance(submission_login, dict)
                        or submission_login.get("selected_index") != desired_index
                        or submission_login.get("characters_available") is not True
                        or not isinstance(windows, list)):
                    raise ClientError("character_selection_changed",
                                      "角色页或选中角色在最终提交前发生变化，未发布原生请求。", submission)
                target_windows = [window for window in windows
                                  if isinstance(window, dict) and isinstance(window.get("vtables"), list)
                                  and window["vtables"] and window["vtables"][0] == "0xaf6d90"]
                if len(target_windows) != 1 or not isinstance(target_windows[0].get("address"), str):
                    raise ClientError("character_window_not_unique", "角色页最终确认窗口未唯一识别，未发布原生请求。",
                                      {"windows": windows})
                from .bridge import BridgeClient

                bridge = BridgeClient(backend.root)
                identity = bridge.snapshot()
                if identity["run_id"] != runtime.run_id:
                    raise ClientError("bridge_identity_changed", "角色页原生桥运行身份与当前客户端 run 不一致，未发布选角请求。")
                request_id = uuid.uuid4().hex
                deadline_ms = int(time.time() * 1000) + 2000
                character_attempt = {
                    "protocol": 1, "operation": "select_character", "request_id": request_id,
                    "instance_id": identity["instance_id"], "run_id": identity["run_id"],
                    "pid": identity["pid"], "deadline_ms": deadline_ms,
                    "character_id": profile.character_id, "selected_index": desired_index,
                    "window": target_windows[0]["address"], "status": "unknown",
                }
                try:
                    _persist_character_attempt(character_attempt_path, cast(JsonObject, character_attempt))
                except FileExistsError as error:
                    raise ClientError("open_character_result_unknown",
                                      "已有选角提交记录，已停止全部登录输入并保留现场。",
                                      {"attempt": str(character_attempt_path)}) from error
                except OSError as error:
                    raise ClientError("open_character_attempt_write_failed",
                                      "选角提交记录未持久化，未发布原生请求并保留现场。",
                                      {"attempt": str(character_attempt_path), "reason": str(error)}) from error
                try:
                    bridge.login_action("select_character", cast(str, target_windows[0]["address"]),
                                        str(desired_index), str(profile.character_id), request_id=request_id,
                                        deadline_ms=deadline_ms, expected_run_id=identity["run_id"],
                                        expected_pid=identity["pid"])
                except ClientError as error:
                    if error.code == "gui_native_action_rejected":
                        try:
                            character_attempt_path.unlink()
                            _fsync_directory(runtime.run_dir)
                        except OSError as clear_error:
                            restore_error: OSError | None = None
                            if not character_attempt_path.exists():
                                try:
                                    _persist_character_attempt(character_attempt_path, cast(JsonObject, character_attempt))
                                except FileExistsError:
                                    pass
                                except OSError as failure:
                                    restore_error = failure
                            raise ClientError(
                                "open_character_attempt_clear_failed",
                                "原生桥明确未调用，但选角提交记录未可靠清除；已禁止重试并保留现场。",
                                {"attempt": str(character_attempt_path), "retry_allowed": False,
                                 "reason": str(clear_error),
                                 "restore_reason": str(restore_error) if restore_error is not None else None},
                            ) from clear_error
                        character_attempt = None
                        raise
                else:
                    completed.append("character")
        stage = observe_stage(.5)
