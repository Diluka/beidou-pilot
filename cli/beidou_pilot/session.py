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


def _start_ready(windows: list[JsonObject], page: JsonObject) -> bool:
    # V17：角色列表可以先于详情窗出现。详情窗与开始处理器共享“当前可选”的条件，
    # 仅凭 selected_index 和按钮处理函数存在，可能在原版仍会直接返回时就消耗一次性请求。
    buttons = cast(list[JsonObject], page.get("buttons") or [])
    return (any(w.get("vtables", [None])[0] == "0xaf6e3c" for w in windows)
            and any(b.get("control_id") == 1000 and b.get("enabled") is True for b in buttons))


def _idle_selection(stage: JsonObject, attempt: JsonObject) -> bool:
    """只有同一运行、同一空闲角色页的正面证据才允许宿主考虑换实例。"""
    login, client, windows = stage.get("login"), stage.get("client"), stage.get("windows")
    if (stage.get("stage") != "CHARACTER_SELECT" or stage.get("unavailable") != []
            or not isinstance(client, dict) or client.get("run_id") != attempt["run_id"]
            or stage.get("instance_id") != attempt["instance_id"] or not isinstance(login, dict)
            or login.get("request_pending") is not False or login.get("transition_pending") is not False
            or login.get("characters_available") is not True or login.get("selected_index") != attempt["selected_index"]
            or not isinstance(windows, list)):
        return False
    matches = [c["index"] for c in login["characters"] if c["id"] == attempt["character_id"]]
    pages = [w for w in windows if w["vtables"][0] == "0xaf6d90"]
    return (matches == [attempt["selected_index"]] and len(pages) == 1 and pages[0]["address"] == attempt["window"]
            and _start_ready(windows, pages[0]))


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
    sent_login_page: str | None = None
    selection: JsonObject = {"status": "prior" if character_attempt else "not_started"}
    idle_since = last_idle = 0.0
    idle_samples = 0
    progressed = False
    refreshed = False
    while True:
        current = stage["stage"]
        if character_attempt and "observation_error" not in stage:
            selection["last_stage"] = current
            if selection["status"] == "dispatched" and not progressed:
                if _idle_selection(stage, character_attempt):
                    now = time.monotonic()
                    # 超过桥快照的一秒新鲜期不能算连续空闲；只统计确实观察到的时间。
                    if not idle_samples or now - last_idle > 1:
                        idle_since, idle_samples = now, 0
                    last_idle = now
                    idle_samples += 1
                else:
                    progressed = True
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
            # 截止时的 STARTING 可能只是观察已超时，不用它覆盖最后的真实页面。原生动作的
            # 两秒有效期内不能仅凭一次空闲采样判定停滞，宿主关闭前还要重新读同一页。
            selection["idle_samples"] = idle_samples
            selection["stalled"] = (not progressed and idle_samples >= 2 and last_idle - idle_since >= 2
                                    and deadline - last_idle <= 1 and time.monotonic() >= deadline)
            diagnostic = backend.root / "runtime/runs" / ("open-diagnostic-" + uuid.uuid4().hex + ".json")
            diagnostic.parent.mkdir(parents=True, exist_ok=True)
            with diagnostic.open("x") as stream:
                json.dump({"stage": stage, "completed_actions": completed,
                           "requested_channel": channel, "requested_character_id": profile.character_id,
                           "character_attempt": character_attempt, "selection": selection,
                           "server_file": str(backend.root / "server.json")},
                          stream, ensure_ascii=False, indent=2)
            code = ("open_character_result_unknown" if character_attempt is not None
                    else "open_stage_unknown" if current in {"STOPPED", "UNKNOWN"} else "open_timeout")
            raise ClientError(code,
                              "选角提交结果未知，已停止全部登录输入并保留现场。"
                              if character_attempt is not None
                              else "客户端未达到可确认的入图状态，已保存诊断并保留现场。",
                              {"stage": stage, "completed_actions": completed,
                               "character_attempt": character_attempt, "selection": selection, "attempt": str(character_attempt_path),
                               "diagnostic": str(diagnostic), "server_file": str(backend.root / "server.json")})
        if character_attempt is not None:
            stage = observe_stage(.1)
            continue
        if stage.get("renderer") == "software":
            raise ClientError("software_renderer", "当前客户端使用软件渲染，停止自动登录并保留诊断现场。", stage)
        login = stage.get("login")
        pending = isinstance(login, dict) and (login.get("request_pending") or login.get("transition_pending"))
        if current in {"LOGIN", "WORLD_SELECT", "CHANNEL_SELECT", "CHARACTER_SELECT"} and not pending:
            if current in {"LOGIN", "WORLD_SELECT", "CHANNEL_SELECT"}:
                from .gui_login import advance_existing_login
                from .profile import AccountProfile

                try:
                    page = advance_existing_login(
                        backend,
                        AccountProfile(profile.username, profile.password, profile.world, profile.channel),
                        accept_terms=False,
                        gender="female",
                        sent_page=sent_login_page,
                    )
                except ClientError as error:
                    if error.code == "stale_bridge_state":
                        stage = observe_stage(.1)
                        continue
                    raise ClientError(
                        "gui_login_action_unknown",
                        "登录页原生动作失败，已停止输入并保留现场。",
                        {"reason": error.code, "detail": error.details},
                    ) from error
                if page is None:
                    stage = observe_stage(.1)
                    continue
                sent_login_page = page
                completed.append({"credentials": "login", "world": "world", "channel": "channel"}[page])
                stage = observe_stage()
                continue
            if current == "CHARACTER_SELECT" and "character" not in completed:
                if cast(JsonObject, login).get("characters_available") is not True:
                    raise ClientError("character_list_unavailable", "角色页已识别，但角色名单尚不能可靠解析；未发送选角输入。", stage)
                characters = cast(list[JsonObject], cast(JsonObject, login)["characters"])
                matches = [entry for entry in characters if entry["id"] == profile.character_id]
                if len(matches) != 1:
                    raise ClientError("character_not_unique", "角色列表未唯一匹配目标角色；不自动创建角色。",
                                      {"requested": profile.character_id, "characters": characters})
                active_index = cast(int, cast(JsonObject, login)["selected_index"])
                desired_index = cast(int, matches[0]["index"])
                # 首次入图可能没有默认选中项。先选中头像，原版随后才会显示角色详情。
                needs_focus = active_index != desired_index
                submission = stage if needs_focus else observe_stage()
                submission_login = submission.get("login")
                windows = submission.get("windows")
                if (time.monotonic() >= deadline or submission.get("stage") != "CHARACTER_SELECT"
                        or not isinstance(submission_login, dict)
                        or submission_login.get("selected_index") != active_index
                        or submission_login.get("characters_available") is not True
                        or [c["index"] for c in submission_login["characters"]
                            if c["id"] == profile.character_id] != [desired_index]
                        or not isinstance(windows, list)):
                    raise ClientError("character_selection_changed",
                                      "角色页或选中角色在最终提交前发生变化，未发布原生请求。", submission)
                target_windows = [window for window in windows
                                  if isinstance(window, dict) and isinstance(window.get("vtables"), list)
                                  and window["vtables"] and window["vtables"][0] == "0xaf6d90"]
                if len(target_windows) != 1 or not isinstance(target_windows[0].get("address"), str):
                    raise ClientError("character_window_not_unique", "角色页最终确认窗口未唯一识别，未发布原生请求。",
                                      {"windows": windows})
                if (submission_login.get("request_pending") or submission_login.get("transition_pending")
                        or (not needs_focus and not _start_ready(windows, target_windows[0]))):
                    stage = observe_stage(.1)
                    continue
                from .bridge import BridgeClient

                bridge = BridgeClient(backend.root)
                try:
                    identity = bridge.snapshot()
                except ClientError as error:
                    if error.code != "stale_bridge_state":
                        raise
                    stage = observe_stage(.1)
                    continue
                if identity["run_id"] != runtime.run_id:
                    raise ClientError("bridge_identity_changed", "角色页原生桥运行身份与当前客户端 run 不一致，未发布选角请求。")
                started = time.monotonic()
                deadline_ms = int(time.time() * 1000) + min(2000, int((deadline - started) * 1000))
                if needs_focus:
                    from .gui_login import mark_login_action

                    mark_login_action(runtime, "gui-character-focus-submitted")
                    bridge.login_action("focus_character", cast(str, target_windows[0]["address"]),
                                        str(desired_index), str(profile.character_id), deadline_ms=deadline_ms,
                                        expected_run_id=identity["run_id"], expected_pid=identity["pid"])
                    stage = observe_stage()
                    focused = stage.get("login")
                    if (stage["stage"] != "CHARACTER_SELECT" or not isinstance(focused, dict)
                            or focused.get("selected_index") != desired_index):
                        raise ClientError("character_selection_unconfirmed", "原版未确认选中目标角色，未开始游戏。", stage)
                    continue
                request_id = uuid.uuid4().hex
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
                selection["persist_ms"] = round((time.monotonic() - started) * 1000)
                selection.pop("reason", None)
                try:
                    bridge.login_action("select_character", cast(str, target_windows[0]["address"]),
                                        str(desired_index), str(profile.character_id), request_id=request_id,
                                        deadline_ms=deadline_ms, expected_run_id=identity["run_id"],
                                        expected_pid=identity["pid"])
                except ClientError as error:
                    # login_action 唯一一次 snapshot 在发布前；硬链接或回执失败都不走此分支。
                    selection["reason"] = error.details.get("reason", error.code)
                    if error.code in {"gui_native_action_rejected", "stale_bridge_state"}:
                        selection["status"] = "not_invoked"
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
                        if (not refreshed and (error.code == "stale_bridge_state" or
                                              error.details.get("reason") == "login_action_expired")):
                            refreshed = True
                            stage = observe_stage(.1)
                            continue
                        raise
                    selection["status"] = "unknown"
                else:
                    selection["status"] = "dispatched"
                    completed.append("character")
                selection["elapsed_ms"] = round((time.monotonic() - started) * 1000)
        stage = observe_stage(.5)
