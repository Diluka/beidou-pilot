"""通过本地文件协议观察并控制当前游戏进程内的原生桥。"""

import base64
from contextlib import AbstractContextManager, contextmanager, nullcontext
import fcntl
import json
import math
import os
from pathlib import Path
import time
from typing import Callable, Iterator, Literal, NotRequired, TypedDict, cast
import uuid

from .control_lease import TOKEN_ENV, require_control_lease_owner, require_workflow_character
from .errors import ClientError, JsonObject, JsonValue
from .runtime import load_runtime
from .strategies import TickGear, parse_script_execution


# 脚本可持续执行，原更新停止采样仍须有界发现并进入停止收尾。
CONTINUOUS_STATE_MAX_AGE = 5.0


def _fsync_directory(directory: Path) -> None:
    descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def _discard_npc_talk_result(path: Path, directory: Path) -> None:
    """结果语义已经确定后尽力回收文件；回收故障不得改写原结果。"""
    try:
        path.unlink(missing_ok=True)
        _fsync_directory(directory)
    except OSError:
        return


def _cleanup_npc_talk_files(directory: Path, now_ms: int) -> None:
    """有界清除已过期的 talk 结果和临时文件，绝不触碰 action claim。"""
    removed = 0
    with os.scandir(directory) as entries:
        for scanned, entry in enumerate(entries, start=1):
            if scanned > 256 or removed >= 64:
                break
            name = entry.name
            result = name.startswith("npc-talk-result-") and name.endswith(".json")
            temporary = (
                name.startswith("npc-talk-result-") or name.startswith("npc-talk-action-")
            ) and name.endswith(".tmp")
            if not result and not temporary:
                continue
            expired = False
            path = Path(entry.path)
            if result:
                try:
                    raw: object = json.loads(path.read_text(encoding="utf-8"))
                except FileNotFoundError:
                    continue
                except (UnicodeError, ValueError):
                    raw = None
                if isinstance(raw, dict) and type(raw.get("deadline_ms")) is int:
                    expired = raw["deadline_ms"] <= now_ms
            if not expired:
                try:
                    expired = entry.stat().st_mtime_ns // 1_000_000 <= now_ms - 60_000
                except FileNotFoundError:
                    continue
            if expired:
                try:
                    path.unlink()
                except FileNotFoundError:
                    continue
                removed += 1
    if removed:
        _fsync_directory(directory)


class BridgePhysicsVelocity(TypedDict):
    x: float
    y: float


class BridgePhysicsPose(TypedDict, total=False):
    """同一原生更新的未插值物理末态；未知字段为 None，不做运动计算。"""

    update_id: int
    step_ms: int
    x: float
    y: float
    velocity: BridgePhysicsVelocity
    on_ground: bool | None
    support_foothold_id: int | None


class BridgeParty(TypedDict):
    status: Literal["joined", "none", "unknown"]
    departure: NotRequired[Literal["leave", "disband", "expel"]]
    generation: NotRequired[int]
    id: NotRequired[int]
    leader_id: NotRequired[int]
    member_ids: NotRequired[list[int]]


class BridgePartyAction(TypedDict):
    request_id: str
    action: Literal["invite", "leave", "disband"]
    status: Literal["dispatched", "rejected", "unknown"]
    reason: str


class BridgeScenePlayer(TypedDict):
    character_id: int | None
    name: str | None
    level: int | None


class BridgeAttackProfile(TypedDict):
    weapon_id: int
    family: str
    action_set: int
    move_action: int
    actions: NotRequired[dict[str, list[list[int]]]]  # 各动作的左向矩形 [lt.x, lt.y, rb.x, rb.y]
    actions_pending: NotRequired[Literal[True]]


class BridgeCharacter(TypedDict):
    id: int
    action_idle: bool | None
    party: NotRequired[BridgeParty]
    name: str
    level: int
    job: int
    hp: int
    max_hp: int
    mp: int
    max_mp: int
    strength: int
    dexterity: int
    intelligence: int
    luck: int
    ability_points: int
    skill_points: int
    experience: int
    physics: NotRequired[BridgePhysicsPose | None]
    attack_profile: NotRequired[BridgeAttackProfile]
    on_ground: bool | None


class BridgePosition(TypedDict):
    x: float
    y: float


class BridgeCommand(TypedDict):
    id: str | None
    status: Literal["idle", "running", "completed", "cancelled", "failed", "rejected"]
    reason: str | None


class RejectedCommand(TypedDict):
    id: str
    status: Literal["rejected"]
    reason: str


class BridgeTick(TypedDict):
    index: int
    gear: TickGear
    time: float
    delta: float
    scene_generation: int
    overrun: bool
    budget_ms: float | None
    budget_instructions: NotRequired[int]
    overrun_policy: Literal["abort", "skip"]
    abort_commit: bool
    overruns: int


BridgePlayerAction = Literal["jump", "attack", "skill", "use_item", "pickup"]
BridgePlayerInputAction = Literal[
    "jump", "attack", "skill", "use_item", "return_scroll", "pickup", "revive", "auto_ap", "skill_up", "equip"
]


class BridgePlayerSlot(TypedDict):
    input_action: BridgePlayerInputAction | None
    input_skill_id: int | None
    input_item_id: int | None
    session_id: str | None
    feedback_session_id: str | None
    reason: str
    effect: str
    dispatched: bool


class BridgePlayerSlots(TypedDict):
    attack: BridgePlayerSlot
    jump: BridgePlayerSlot
    item: BridgePlayerSlot
    pickup: BridgePlayerSlot
    transaction: BridgePlayerSlot


class BridgePlayer(TypedDict):
    moving: Literal["left", "right", "up", "down"] | None
    moving_x: Literal["left", "right"] | None
    moving_y: Literal["up", "down"] | None
    slots: BridgePlayerSlots
    input_action: BridgePlayerInputAction | None
    action: BridgePlayerAction | None
    phase: Literal["idle", "running", "unknown"]
    busy: bool | None
    blocked_reason: NotRequired[str | None]
    held: list[Literal["left", "right", "up", "down", "jump", "attack", "skill", "use_item", "pickup"]]
    reason: str | None
    effect: str
    dispatched: bool | None
    input_skill_id: NotRequired[int]
    input_item_id: NotRequired[int]
    skill_id: NotRequired[int]
    item_id: NotRequired[int]


class BridgeModule(TypedDict):
    name: str
    file: str


class BridgeScript(TypedDict):
    id: str
    status: Literal["running", "completed", "cancelled", "failed", "rejected"]
    reason: str | None
    error: str | None
    return_value: NotRequired[JsonValue]
    return_reason: NotRequired[JsonValue]
    log_tail: NotRequired[list[str]]
    resumes: int
    budget_yields: int
    last_resume_us: float
    max_resume_us: float
    mode: Literal["tick"]
    control_released: bool
    tick: BridgeTick
    player: BridgePlayer
    module_root: NotRequired[str]
    modules: NotRequired[list[BridgeModule]]


class BridgeMonsterTemplateError(TypedDict):
    code: Literal["missing_file", "invalid_img", "unsupported_img", "io_error", "invalid_link", "link_cycle"]
    template_id: int


class BridgeMonster(TypedDict):
    object_id: int
    template_id: int | None
    name: str | None
    x: float
    y: float
    active: bool
    can_fly: NotRequired[bool]
    undead: NotRequired[bool]
    template_error: NotRequired[BridgeMonsterTemplateError]
    hp_percent: NotRequired[int | None]
    hp_sequence: NotRequired[int | None]
    hp_source: NotRequired[str | None]


class SkillUpRecord(TypedDict):
    request_id: str
    run_id: str
    instance_id: str
    character_id: int
    skill_id: int
    scene_generation: int
    job: int
    beginner: bool
    level_before: int
    sp_before: int
    status: Literal["pending", "confirmed", "unresolved"]


class BridgeSnapshot(TypedDict):
    protocol: Literal[1]
    instance_id: str
    pid: int
    run_id: str
    seq: int
    observed_at_ms: int
    scene_generation: int
    ready: bool
    map_id: int | None
    character: BridgeCharacter | None
    position: BridgePosition | None
    held_keys: list[int]
    command: BridgeCommand
    rejected_command: RejectedCommand | None
    input_events: int
    script: NotRequired[BridgeScript | None]
    scripts: NotRequired[list[BridgeScript]]
    # Managed observers have a startup diagnostic row before a Lua state exists.
    observers: NotRequired[list[JsonObject]]
    skill_up_records: NotRequired[list[SkillUpRecord]]
    players: NotRequired[list[BridgeScenePlayer] | None]
    players_complete: NotRequired[bool | None]
    party_action: NotRequired[BridgePartyAction | None]
    monsters: NotRequired[list[BridgeMonster] | None]
    monsters_complete: NotRequired[bool | None]
    drops_complete: NotRequired[bool | None]
    capabilities: NotRequired[dict[str, bool] | None]
    facing: NotRequired[Literal["Left", "Right"] | None]
    dead: NotRequired[bool | None]
    revive_requestable: NotRequired[bool | None]


def script_by_id(state: BridgeSnapshot, script_id: str) -> BridgeScript | None:
    """按会话数组定位 tick 脚本。"""
    return next((script for script in state.get("scripts", []) if script["id"] == script_id), None)


def require_input_idle(bridge: "BridgeClient", instance_id: str, run_id: str) -> None:
    """仅在同一新鲜实例的全部脚本均已释放输入时允许 GUI 操作。"""
    state = bridge.snapshot()
    if state["instance_id"] != instance_id or state["run_id"] != run_id:
        raise ClientError("bridge_identity_changed", "原生桥实例身份已变化，未发送输入。")
    if any(
        script["status"] not in {"completed", "cancelled", "failed", "rejected"}
        or script["control_released"] is not True
        for script in state.get("scripts", [])
    ) or state["command"]["status"] not in {"idle", "completed", "cancelled", "failed", "rejected"} or state["held_keys"]:
        raise ClientError("input_busy", "原生脚本或输入状态不空闲，未发送输入。")



def _cleanup_request_files(directory: Path, now_ms: int, base: str) -> None:
    """有界清除指定请求族的过期结果和临时文件，绝不触碰 action claim。"""
    removed = 0
    with os.scandir(directory) as entries:
        for scanned, entry in enumerate(entries, start=1):
            if scanned > 256 or removed >= 64:
                break
            name = entry.name
            result = name.startswith(base + "result-") and name.endswith(".json")
            temporary = (
                name.startswith(base + "result-") or name.startswith(base + "action-")
            ) and name.endswith(".tmp")
            if not result and not temporary:
                continue
            path = Path(entry.path)
            expired = False
            if result:
                try:
                    raw: object = json.loads(path.read_text(encoding="utf-8"))
                except FileNotFoundError:
                    continue
                except (UnicodeError, ValueError):
                    raw = None
                if isinstance(raw, dict) and type(raw.get("deadline_ms")) is int:
                    expired = raw["deadline_ms"] <= now_ms
            if not expired:
                continue
            try:
                path.unlink()
                removed += 1
            except FileNotFoundError:
                continue
            except OSError:
                continue
    if removed:
        _fsync_directory(directory)


class BridgeClient:
    def __init__(self, client_root: Path, backend: str = "beidou", instance: str = "default") -> None:
        from .instances import InstancePaths

        self.root = client_root.resolve()
        self.backend = backend
        self.instance = instance
        paths = InstancePaths(self.root, backend, instance)
        self.directory = paths.bridge
        self.control_lease = paths.control_lease

    def snapshot(self, max_age: float = 1.0) -> BridgeSnapshot:
        """只读当前登记会话的新鲜采样；文件存在不能证明桥已就绪。"""
        if not math.isfinite(max_age) or not max_age > 0:
            raise ClientError("invalid_bridge_options", "桥接快照有效期须大于0秒。")
        runtime = load_runtime(self.root, self.backend, self.instance)
        if not runtime.running:
            raise ClientError("bridge_session_unavailable", "本容器的客户端进程已退出。")
        # 原主控已放键，窗口操作中途的旧帧不应打断交接。只等新采样，不重发上一步输入。
        until = time.monotonic() + 1 if os.environ.get(TOKEN_ENV) else None
        while True:
            state = self._read_state(runtime.run_id)
            age = time.time() - state["observed_at_ms"] / 1000
            if 0 <= age <= max_age:
                return state
            if until is None or time.monotonic() >= until:
                raise ClientError("stale_bridge_state", "原生桥快照已过期或采样时间无效。",
                                  {"age_seconds": round(age, 4), "max_age_seconds": max_age})
            time.sleep(0.05)

    def _read_state(self, run_id: str) -> BridgeSnapshot:
        try:
            raw = json.loads((self.directory / "state.json").read_text())
        except OSError as error:
            raise ClientError("bridge_unavailable", "无法读取本容器的原生桥。",
                              {"reason": str(error)}) from error
        except json.JSONDecodeError as error:
            raise ClientError("invalid_bridge_state", "原生桥不是有效JSON。",
                              {"reason": error.msg}) from error
        state = cast(BridgeSnapshot, raw)
        if state["run_id"] != run_id:
            raise ClientError("bridge_session_mismatch", "原生桥快照不属于当前登记的客户端会话。")
        return state

    def login_action(
        self, action: str, *arguments: str | bytes, timeout: float = 2.0,
        request_id: str | None = None, deadline_ms: int | None = None,
        expected_run_id: str | None = None, expected_pid: int | None = None,
    ) -> JsonObject:
        """发布一次绑定当前桥进程的登录/建角动作并等待同请求结果；不自动重试。"""
        if not math.isfinite(timeout) or timeout <= 0:
            raise ClientError("invalid_bridge_options", "原生登录动作等待时间须为正有限数。")
        if len(arguments) > 3 or any(not isinstance(argument, (str, bytes)) for argument in arguments):
            raise ClientError("invalid_bridge_request", "原生登录动作参数无效。")
        state = self.snapshot()
        if ((expected_run_id is not None and state["run_id"] != expected_run_id)
                or (expected_pid is not None and state["pid"] != expected_pid)):
            raise ClientError("bridge_identity_changed", "原生桥运行身份已变化，未发布登录动作。")
        if request_id is None:
            request_id = uuid.uuid4().hex
        if len(request_id) != 32 or any(character not in "0123456789abcdef" for character in request_id):
            raise ClientError("invalid_bridge_request", "原生登录动作 request ID 无效。")
        now_ms = int(time.time() * 1000)
        if deadline_ms is None:
            deadline_ms = now_ms + max(1, math.ceil(timeout * 1000))
        if action == "select_character" and type(deadline_ms) is int and deadline_ms <= now_ms:
            raise ClientError("gui_native_action_rejected", "选角意图落盘期间已过期，未发布。",
                              {"request_id": request_id, "reason": "login_action_expired"})
        if type(deadline_ms) is not int or deadline_ms <= now_ms:
            raise ClientError("invalid_bridge_request", "原生登录动作截止时间无效。")
        encoded = [
            base64.b64encode(argument if isinstance(argument, bytes) else argument.encode("cp936")).decode("ascii")
            for argument in arguments
        ]
        encoded += ["-"] * (3 - len(encoded))
        line = " ".join(("2", state["instance_id"], state["run_id"], str(state["pid"]), request_id,
                         str(deadline_ms), action, *encoded)) + "\n"
        if len(line) >= 4096:
            raise ClientError("gui_native_action_too_large", "原生登录动作请求超出长度上限，未发布。")
        temporary = self.directory / ("login-action-" + request_id + ".tmp")
        request_path = self.directory / "login-action.txt"
        result_path = self.directory / ("login-action-result-" + request_id + ".json")
        try:
            with temporary.open("x", encoding="ascii") as handle:
                handle.write(line)
                handle.flush()
                os.fsync(handle.fileno())
            if action == "select_character" and int(time.time() * 1000) >= deadline_ms:
                raise ClientError("gui_native_action_rejected", "选角请求落盘期间已过期，未发布。",
                                  {"request_id": request_id, "reason": "login_action_expired"})
            os.link(temporary, request_path)
            _fsync_directory(self.directory)
        except OSError as error:
            raise ClientError("login_action_publish_failed", "原生登录动作发布未确认，未自动重放。",
                              {"request_id": request_id, "reason": str(error)}) from error
        finally:
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                pass
        until = time.monotonic() + timeout
        while True:
            raw: object = None
            try:
                raw = json.loads(result_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                raw = None
            if isinstance(raw, dict) and raw.get("request_id") == request_id:
                valid = (raw.get("protocol") == 2 and raw.get("instance_id") == state["instance_id"]
                         and raw.get("run_id") == state["run_id"] and raw.get("pid") == state["pid"]
                         and raw.get("deadline_ms") == deadline_ms and raw.get("action") == action
                         and raw.get("status") in {"dispatched", "rejected", "unknown"})
                if valid and raw["status"] == "dispatched":
                    return cast(JsonObject, raw)
                if valid and raw["status"] == "unknown":
                    raise ClientError("gui_native_action_unknown", "原生登录动作已跨过调用边界但结果未知，未重放。",
                                      {"action": action, "reason": raw.get("reason"), "request_id": request_id})
                if valid:
                    raise ClientError("gui_native_action_rejected", "原生桥拒绝了登录动作，未重放。",
                                      {"action": action, "reason": raw.get("reason"), "request_id": request_id})
            if time.monotonic() >= until:
                raise ClientError("gui_native_action_timeout", "未在期限内确认原生登录动作结果。",
                                  {"request_id": request_id, "action": action,
                                   "instance_id": state["instance_id"], "run_id": state["run_id"],
                                   "pid": state["pid"], "deadline_ms": deadline_ms})
            time.sleep(0.02)

    def npc_talk(
        self, npc_object_id: int, npc_template_id: int, npc_x: int, npc_y: int, *, timeout: float = 2.0
    ) -> JsonObject:
        """提交一次绑定当前原生场景与 NPC 身份的对话调用；未知结果不重放。"""
        values = (npc_object_id, npc_template_id, npc_x, npc_y)
        if (any(type(value) is not int for value in values) or npc_object_id <= 0 or npc_template_id <= 0
                or not -(2**31) <= npc_x < 2**31 or not -(2**31) <= npc_y < 2**31
                or not math.isfinite(timeout) or timeout <= 0):
            raise ClientError("invalid_npc_talk_request", "NPC 对话目标或等待时间无效。")
        cleanup_now_ms = int(time.time() * 1000)
        try:
            _cleanup_npc_talk_files(self.directory, cleanup_now_ms)
        except OSError as error:
            raise ClientError("npc_talk_cleanup_failed", "无法清理过期的 NPC 对话结果，未发布新请求。",
                              {"reason": str(error)}) from error
        state = self.snapshot()
        character = state.get("character")
        if (state.get("ready") is not True or not isinstance(character, dict)
                or type(character.get("id")) is not int or character["id"] <= 0):
            raise ClientError("character_unavailable", "角色状态不可用于提交 NPC 对话请求。")
        request_id = uuid.uuid4().hex
        request_now_ms = int(time.time() * 1000)
        deadline_ms = request_now_ms + max(1, math.ceil(timeout * 1000))
        require_workflow_character(character["id"])
        line = (
            f"1 {state['instance_id']} {state['run_id']} {state['pid']} {request_id} {deadline_ms} "
            f"{state['scene_generation']} {character['id']} {npc_object_id} {npc_template_id} {npc_x} {npc_y}\n"
        )
        temporary = self.directory / ("npc-talk-action-" + request_id + ".tmp")
        request_path = self.directory / "npc-talk-action.txt"
        result_path = self.directory / ("npc-talk-result-" + request_id + ".json")
        try:
            with temporary.open("x", encoding="ascii") as handle:
                handle.write(line)
                handle.flush()
                os.fsync(handle.fileno())
            os.link(temporary, request_path)
            _fsync_directory(self.directory)
        except OSError as error:
            raise ClientError(
                "npc_talk_publish_failed", "原生 NPC 对话请求发布结果未知，未自动重放。",
                {"request_id": request_id, "reason": str(error)},
            ) from error
        finally:
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                pass
        identity: JsonObject = {
            "request_id": request_id, "instance_id": state["instance_id"], "run_id": state["run_id"],
            "pid": state["pid"], "deadline_ms": deadline_ms, "scene_generation": state["scene_generation"],
            "character_id": character["id"], "npc_object_id": npc_object_id,
            "npc_template_id": npc_template_id, "npc_x": npc_x, "npc_y": npc_y,
        }
        until = time.monotonic() + timeout
        while True:
            try:
                raw: object = json.loads(result_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                raw = None
            if isinstance(raw, dict) and raw.get("request_id") == request_id:
                valid = (raw.get("protocol") == 1 and all(raw.get(key) == value for key, value in identity.items())
                         and raw.get("status") in {"sent", "rejected", "unknown"}
                         and isinstance(raw.get("reason"), str))
                if valid:
                    _discard_npc_talk_result(result_path, self.directory)
                if valid and raw["status"] == "sent":
                    return identity
                if valid and raw["status"] == "rejected":
                    raise ClientError("npc_talk_rejected", "原生桥明确拒绝了 NPC 对话请求，未调用。",
                                      {**identity, "reason": raw["reason"]})
                if valid:
                    raise ClientError("npc_talk_not_confirmed", "原生 NPC 对话调用结果未知，未自动重放。",
                                      {"talk_result": "unknown", **identity, "reason": raw["reason"]})
            if time.monotonic() >= until:
                raise ClientError("npc_talk_not_confirmed", "未确认原生 NPC 对话是否已调用，未自动重放。",
                                  {"talk_result": "unknown", **identity})
            time.sleep(0.02)

    def script_center(
        self, action: str, *, dialog_type: int | None = None, choice: int | None = None,
        selection: int | None = None, x: int | None = None, y: int | None = None, timeout: float = 2.0,
        dialog_seq: int | None = None,
    ) -> JsonObject:
        """发布一次绑定当前场景与角色的脚本中心请求；未知结果不自动重放。"""
        if action not in {"open", "talk_more", "click", "close"}:
            raise ClientError("invalid_script_center_request", "脚本中心请求动作无效。")
        if (not math.isfinite(timeout) or timeout <= 0
                or (action == "talk_more" and (
                    type(dialog_type) is not int or not 0 <= dialog_type <= 16 or dialog_type == 2
                    or type(choice) is not int or choice not in (-1, 0, 1)
                    or type(selection) is not int or not 0 <= selection <= 65535))
                or (action == "close" and (type(dialog_seq) is not int or not 0 < dialog_seq < 2**64
                                          or x is not None or y is not None))
                or (action == "click" and (
                    type(x) is not int or not 0 <= x <= 8191 or type(y) is not int or not 0 <= y <= 8191))):
            raise ClientError("invalid_script_center_request", "脚本中心请求参数或等待时间无效。")
        cleanup_now_ms = int(time.time() * 1000)
        try:
            _cleanup_request_files(self.directory, cleanup_now_ms, "script-center-")
        except OSError as error:
            raise ClientError("script_center_cleanup_failed", "无法清理过期的脚本中心结果，未发布新请求。",
                              {"reason": str(error)}) from error
        state = self.snapshot()
        character = state.get("character")
        if (state.get("ready") is not True or not isinstance(character, dict)
                or type(character.get("id")) is not int or character["id"] <= 0):
            raise ClientError("character_unavailable", "角色状态不可用于提交脚本中心请求。")
        request_id = uuid.uuid4().hex
        request_now_ms = int(time.time() * 1000)
        deadline_ms = request_now_ms + max(1, math.ceil(timeout * 1000))
        require_workflow_character(character["id"])
        fields = [state["instance_id"], state["run_id"], state["pid"], request_id, deadline_ms,
                  state["scene_generation"], character["id"]]
        version = {"open": 1, "talk_more": 2, "click": 3, "close": 4}[action]
        if action == "talk_more":
            fields += [cast(int, dialog_type), cast(int, choice), cast(int, selection)]
        elif action == "click":
            fields += [cast(int, x), cast(int, y)]
        elif action == "close":
            fields += [cast(int, dialog_seq)]
        line = f"{version} " + " ".join(map(str, fields)) + "\n"
        temporary = self.directory / ("script-center-action-" + request_id + ".tmp")
        request_path = self.directory / "script-center-action.txt"
        result_path = self.directory / ("script-center-result-" + request_id + ".json")
        try:
            with temporary.open("x", encoding="ascii") as handle:
                handle.write(line)
                handle.flush()
                os.fsync(handle.fileno())
            os.link(temporary, request_path)
            _fsync_directory(self.directory)
        except FileExistsError as error:
            raise ClientError("script_center_pending", "上一次脚本中心请求尚未被原生桥消费，未发布新请求。",
                              {"reason": str(error)}) from error
        except OSError as error:
            raise ClientError("script_center_publish_failed", "脚本中心请求发布结果未知，未自动重放。",
                              {"request_id": request_id, "reason": str(error)}) from error
        finally:
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                pass
        identity: JsonObject = {
            "request_id": request_id, "instance_id": state["instance_id"], "run_id": state["run_id"],
            "pid": state["pid"], "deadline_ms": deadline_ms, "scene_generation": state["scene_generation"],
            "character_id": character["id"], "action": action,
        }
        until = time.monotonic() + timeout
        while True:
            try:
                raw: object = json.loads(result_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                raw = None
            if isinstance(raw, dict) and raw.get("request_id") == request_id:
                valid = (raw.get("protocol") == 1 and all(raw.get(key) == value for key, value in identity.items())
                         and raw.get("status") in {"sent", "rejected", "unknown"}
                         and isinstance(raw.get("reason"), str))
                if valid:
                    try:
                        result_path.unlink(missing_ok=True)
                        _fsync_directory(self.directory)
                    except OSError:
                        pass
                if valid and raw["status"] == "sent":
                    return identity
                if valid and raw["status"] == "rejected":
                    raise ClientError("script_center_rejected", "原生桥明确拒绝了脚本中心请求，未发送。",
                                      {**identity, "reason": raw["reason"]})
                if valid:
                    raise ClientError("script_center_not_confirmed", "脚本中心请求结果未知，未自动重放。",
                                      {"script_center_result": "unknown", **identity, "reason": raw["reason"]})
            if time.monotonic() >= until:
                raise ClientError("script_center_not_confirmed", "未确认脚本中心请求是否已发送，未自动重放。",
                                  {"script_center_result": "unknown", **identity})
            time.sleep(0.02)

    def cashshop_open(self, *, timeout: float = 2.0) -> JsonObject:
        """发布一次绑定当前场景与角色的进入现金商城请求；未知结果不自动重放。"""
        if not math.isfinite(timeout) or timeout <= 0:
            raise ClientError("invalid_cashshop_request", "现金商城请求等待时间无效。")
        cleanup_now_ms = int(time.time() * 1000)
        try:
            _cleanup_request_files(self.directory, cleanup_now_ms, "cashshop-")
        except OSError as error:
            raise ClientError("cashshop_cleanup_failed", "无法清理过期的现金商城结果，未发布新请求。",
                              {"reason": str(error)}) from error
        state = self.snapshot()
        character = state.get("character")
        if (state.get("ready") is not True or not isinstance(character, dict)
                or type(character.get("id")) is not int or character["id"] <= 0):
            raise ClientError("character_unavailable", "角色状态不可用于提交现金商城请求。")
        request_id = uuid.uuid4().hex
        request_now_ms = int(time.time() * 1000)
        deadline_ms = request_now_ms + max(1, math.ceil(timeout * 1000))
        require_workflow_character(character["id"])
        fields = [state["instance_id"], state["run_id"], state["pid"], request_id, deadline_ms,
                  state["scene_generation"], character["id"]]
        line = "1 " + " ".join(map(str, fields)) + "\n"
        temporary = self.directory / ("cashshop-action-" + request_id + ".tmp")
        request_path = self.directory / "cashshop-action.txt"
        result_path = self.directory / ("cashshop-result-" + request_id + ".json")
        try:
            with temporary.open("x", encoding="ascii") as handle:
                handle.write(line)
                handle.flush()
                os.fsync(handle.fileno())
            os.link(temporary, request_path)
            _fsync_directory(self.directory)
        except FileExistsError as error:
            raise ClientError("cashshop_pending", "上一次现金商城请求尚未被原生桥消费，未发布新请求。",
                              {"reason": str(error)}) from error
        except OSError as error:
            raise ClientError("cashshop_publish_failed", "现金商城请求发布结果未知，未自动重放。",
                              {"request_id": request_id, "reason": str(error)}) from error
        finally:
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                pass
        identity: JsonObject = {
            "request_id": request_id, "instance_id": state["instance_id"], "run_id": state["run_id"],
            "pid": state["pid"], "deadline_ms": deadline_ms, "scene_generation": state["scene_generation"],
            "character_id": character["id"], "action": "open",
        }
        until = time.monotonic() + timeout
        while True:
            try:
                raw: object = json.loads(result_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                raw = None
            if isinstance(raw, dict) and raw.get("request_id") == request_id:
                valid = (raw.get("protocol") == 1 and all(raw.get(key) == value for key, value in identity.items())
                         and raw.get("status") in {"sent", "rejected", "unknown"}
                         and isinstance(raw.get("reason"), str))
                if valid:
                    try:
                        result_path.unlink(missing_ok=True)
                        _fsync_directory(self.directory)
                    except OSError:
                        pass
                if valid and raw["status"] == "sent":
                    return identity
                if valid and raw["status"] == "rejected":
                    raise ClientError("cashshop_rejected", "原生桥明确拒绝了现金商城请求，未发送。",
                                      {**identity, "reason": raw["reason"]})
                if valid:
                    raise ClientError("cashshop_not_confirmed", "现金商城请求结果未知，未自动重放。",
                                      {"cashshop_result": "unknown", **identity, "reason": raw["reason"]})
            if time.monotonic() >= until:
                raise ClientError("cashshop_not_confirmed", "未确认现金商城请求是否已发送，未自动重放。",
                                  {"cashshop_result": "unknown", **identity})
            time.sleep(0.02)

    def win32_input(
        self, action: str, *, x: int | None = None, y: int | None = None, key: int | None = None,
        down: int | None = None, timeout: float = 2.0, cash_shop: bool = False,
    ) -> JsonObject:
        """发布一次绑定当前场景与角色的 Win32 输入请求；未知结果不自动重放。"""
        if action not in {"click", "key"}:
            raise ClientError("invalid_win32_input_request", "Win32 输入请求动作无效。")
        if (not math.isfinite(timeout) or timeout <= 0
                or (action == "click" and (
                    type(x) is not int or not 0 <= x <= 8191 or type(y) is not int or not 0 <= y <= 8191))
                or (action == "key" and (
                    type(key) is not int or not 0 <= key <= 255 or type(down) is not int or down not in (0, 1)))):
            raise ClientError("invalid_win32_input_request", "Win32 输入请求参数或等待时间无效。")
        state = self.snapshot()
        character = state.get("character")
        character_usable = (isinstance(character, dict) and type(character.get("id")) is int
                            and character["id"] > 0)
        # 现金商城会移除场景角色，ready 为 false；调用方必须先用商城观察确认窗口在场。
        if not (state.get("ready") is True and character_usable) and not (
                cash_shop and state.get("ready") is False and character_usable):
            raise ClientError("character_unavailable", "角色状态不可用于提交 Win32 输入请求。")
        request_id = uuid.uuid4().hex
        request_now_ms = int(time.time() * 1000)
        deadline_ms = request_now_ms + max(1, math.ceil(timeout * 1000))
        require_workflow_character(character["id"])
        fields = [state["instance_id"], state["run_id"], state["pid"], request_id, deadline_ms,
                  state["scene_generation"], character["id"]]
        if action == "click":
            version = 1
            fields += [cast(int, x), cast(int, y)]
        else:
            version = 2
            fields += [cast(int, key), cast(int, down)]
        line = f"{version} " + " ".join(map(str, fields)) + "\n"
        temporary = self.directory / ("win32-input-action-" + request_id + ".tmp")
        request_path = self.directory / "win32-input-action.txt"
        result_path = self.directory / ("win32-input-result-" + request_id + ".json")
        try:
            with temporary.open("x", encoding="ascii") as handle:
                handle.write(line)
                handle.flush()
                os.fsync(handle.fileno())
            os.link(temporary, request_path)
            _fsync_directory(self.directory)
        except FileExistsError as error:
            raise ClientError("win32_input_pending", "上一次 Win32 输入请求尚未被原生桥消费，未发布新请求。",
                              {"reason": str(error)}) from error
        except OSError as error:
            raise ClientError("win32_input_publish_failed", "Win32 输入请求发布结果未知，未自动重放。",
                              {"request_id": request_id, "reason": str(error)}) from error
        finally:
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                pass
        identity: JsonObject = {
            "request_id": request_id, "instance_id": state["instance_id"], "run_id": state["run_id"],
            "pid": state["pid"], "deadline_ms": deadline_ms, "scene_generation": state["scene_generation"],
            "character_id": character["id"], "action": action,
        }
        until = time.monotonic() + timeout
        while True:
            try:
                raw: object = json.loads(result_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                raw = None
            if isinstance(raw, dict) and raw.get("request_id") == request_id:
                valid = (raw.get("protocol") == 1 and all(raw.get(key) == value for key, value in identity.items())
                         and raw.get("status") in {"sent", "rejected", "unknown"}
                         and isinstance(raw.get("reason"), str))
                if valid:
                    try:
                        result_path.unlink(missing_ok=True)
                        _fsync_directory(self.directory)
                    except OSError:
                        pass
                if valid and raw["status"] == "sent":
                    return identity
                if valid and raw["status"] == "rejected":
                    raise ClientError("win32_input_rejected", "原生桥明确拒绝了 Win32 输入请求，未发送。",
                                      {**identity, "reason": raw["reason"]})
                if valid:
                    raise ClientError("win32_input_not_confirmed", "Win32 输入请求结果未知，未自动重放。",
                                      {"win32_input_result": "unknown", **identity, "reason": raw["reason"]})
            if time.monotonic() >= until:
                raise ClientError("win32_input_not_confirmed", "未确认 Win32 输入请求是否已发送，未自动重放。",
                                  {"win32_input_result": "unknown", **identity})
            time.sleep(0.02)

    @contextmanager
    def _control(self) -> Iterator[None]:
        try:
            handle = (self.directory / "control.lock").open("a")
        except OSError as error:
            raise ClientError("bridge_unavailable", "无法取得原生桥命令文件的控制权。",
                              {"reason": str(error)}) from error
        with handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise ClientError("input_busy", "另一个命令正在控制原生桥。") from error
            require_control_lease_owner(self.control_lease)
            yield

    def _publish(self, state: BridgeSnapshot, action: str, argument: int, values: list[str]) -> str:
        request_id = uuid.uuid4().hex
        line = " ".join(map(str, (1, state["instance_id"], state["scene_generation"],
                                  request_id, action, argument, *values))) + "\n"
        temporary = self.directory / ("command-" + request_id + ".tmp")
        try:
            with temporary.open("x", encoding="ascii") as handle:
                handle.write(line)
            temporary.replace(self.directory / "command.txt")
        except OSError as error:
            raise ClientError("bridge_command_write_failed", "无法原子发布原生桥命令；未自动重放。",
                              {"request_id": request_id, "reason": str(error)}) from error
        return request_id

    def _wait(self, before: BridgeSnapshot, request_id: str, timeout: float | None,
              cancel_file: Path | None = None, poll_interval: float = 0.01,
              wait_for_start: bool = False, script_id: str | None = None) -> BridgeSnapshot | None:
        until = time.monotonic() + timeout if timeout is not None else None
        max_age = (max(0, time.time() - before["observed_at_ms"] / 1000) + timeout + 1
                   if timeout is not None else CONTINUOUS_STATE_MAX_AGE)
        while True:
            # 换图加载会暂停原更新；继续等本请求的新序号，仍受总期限限制。
            state = self.snapshot(max_age=max_age)
            if state["instance_id"] != before["instance_id"]:
                raise ClientError("bridge_identity_changed", "原生桥进程实例已变化，旧动作结果未确认。",
                                  {"request_id": request_id})
            command = state["command"]
            rejected = state["rejected_command"]
            if state["seq"] > before["seq"] and (
                    (rejected is not None and rejected["id"] == request_id)
                    or (command["id"] == request_id and command["status"] == "rejected")):
                details: JsonObject = {"request_id": request_id,
                                       "reason": rejected["reason"] if rejected is not None and rejected["id"] == request_id
                                       else command["reason"], "held_keys": state["held_keys"]}
                if "script" in state:
                    details["script"] = cast(JsonObject | None, state["script"])
                # 被拒绝的脚本会话不会成为最新接纳会话，但仍保留在 scripts
                # 中；按本次 script_id 投影它，调用方才能看到模块与行号等错误。
                if script_id is not None and "scripts" in state:
                    rejected_script = script_by_id(state, script_id)
                    if rejected_script is not None:
                        details["script"] = rejected_script
                    elif wait_for_start and (state.get("script") or {}).get("id") != script_id:
                        # 同一请求明确拒收且没有新会话；发布过命令不等于脚本已受理。
                        details["script_admitted"] = False
                raise ClientError("bridge_command_rejected", "原生桥拒绝了本次请求。", details)
            script = script_by_id(state, script_id) if script_id is not None else None
            if state["seq"] > before["seq"]:
                if script_id is not None:
                    if script is not None and (script["status"] != "running" or wait_for_start):
                        return state
                elif (command["id"] == request_id
                      and (command["status"] in ("completed", "cancelled", "failed")
                           or wait_for_start and command["status"] == "running")):
                    return state
            if cancel_file is not None and cancel_file.exists():
                return None
            if until is not None and time.monotonic() >= until:
                raise ClientError("bridge_timeout", "未在期限内确认原生桥命令状态。",
                                  {"request_id": request_id, "script_id": script_id,
                                   "last_status": script["status"] if script is not None else command["status"],
                                   "held_keys": state["held_keys"]})
            time.sleep(poll_interval)

    def _stop(self, before: BridgeSnapshot, timeout: float) -> BridgeSnapshot:
        # 清理始终绑定原进程实例；换图后的同一实例仍可释放按键。
        request_id = self._publish(before, "stop", 0, [])
        state = cast(BridgeSnapshot, self._wait(before, request_id, timeout))
        script = state.get("script")
        if (state["command"]["status"] != "completed" or state["held_keys"]
                or (script is not None and script["status"] == "running")
                or any(item["status"] == "running" for item in state.get("scripts", []))):
            raise ClientError("bridge_release_unconfirmed", "原生桥尚未确认停止脚本并释放全部按键。",
                              {"request_id": request_id, "status": state["command"]["status"],
                               "reason": state["command"]["reason"], "held_keys": state["held_keys"],
                               "script_status": script["status"] if script is not None else None})
        return state

    def _ready_state(self) -> BridgeSnapshot:
        state = self.snapshot()
        if not state["ready"]:
            raise ClientError("bridge_not_ready", "原生桥当前没有可操作的游戏角色。")
        if not isinstance(state.get("scripts"), list):
            raise ClientError("bridge_tick_unsupported", "当前原生桥未提供tick引擎，未发布脚本请求。")
        return state

    def _execute(self, before: BridgeSnapshot, action: str, argument: int, values: list[str],
                 timeout: float | None, cancel_file: Path | None = None,
                 poll_interval: float = 0.01,
                 wait_for_start: bool = False, script_id: str = "") -> tuple[BridgeSnapshot, str | None, bool]:
        if cancel_file is not None and cancel_file.exists():
            return before, None, True
        try:
            request_id = self._publish(before, action, argument, values)
        except ClientError as error:
            if error.code == "bridge_command_write_failed":
                error.details.update(script_submitted=False, script_admitted=False)
            raise
        # 等待进程不拥有原生任务；中断或观察失败不改变已发布任务。
        try:
            result = self._wait(before, request_id, timeout, cancel_file, poll_interval, wait_for_start, script_id)
        except ClientError as error:
            error.details.update(script_submitted=True, request_id=request_id, script_id=script_id)
            raise
        if result is None:
            state, _ = self._cancel(before, script_id, 2)
            return state, request_id, True
        return result, request_id, False

    def run_script(self, path: Path | None = None, seconds: float | None = 30, timeout: float | None = None,
                   cancel_file: Path | None = None, *, code: str | None = None,
                   package_root: str | None = None,
                   wait_for_start: bool = False,
                   admission_control: AbstractContextManager[None] | None = None,
                   before_publish: Callable[[BridgeSnapshot, str], None] | None = None) -> JsonObject:
        """执行受信Lua；锁只保护发布/受理，终态等待不拥有原生会话。"""
        if (path is None) == (code is None):
            raise ClientError("invalid_bridge_options", "Lua文件与直接源码须且只能提供一项。")
        if package_root is not None and (
                not package_root.startswith("/") or "\n" in package_root or "\r" in package_root):
            raise ClientError("invalid_bridge_options", "目录脚本包根须为容器内绝对路径。")
        if (seconds is not None and not 0.001 <= seconds <= 0xFFFFFFFF / 1000
                or timeout is not None and (not math.isfinite(timeout) or not timeout > 0)):
            raise ClientError("invalid_bridge_options", "脚本时限须为正数且不超过4294967.295秒；持续执行使用None。")
        try:
            source = path.read_bytes() if path is not None else cast(str, code).encode("utf-8")
            parse_script_execution(source.decode("utf-8"))
        except (OSError, UnicodeError) as error:
            raise ClientError("invalid_script_file" if path is not None else "invalid_script_source",
                              "无法准备UTF-8 Lua脚本，未发布执行请求。",
                              {"path": str(path) if path is not None else None, "reason": str(error)}) from error
        started = time.monotonic()
        wait_seconds = timeout
        if wait_seconds is None:
            wait_seconds = 3 if wait_for_start else seconds + 2 if seconds is not None else None
        with admission_control or nullcontext(), self._control():
            # 同样的快照过期也可能来自发布后的 _wait，只有发布前可以明确告知未提交。
            try:
                before = self._ready_state()
            except ClientError as error:
                error.details["script_submitted"] = False
                raise
            character = before["character"]
            require_workflow_character(character["id"] if character is not None else None)
            script_id = uuid.uuid4().hex
            try:
                scripts = self.directory / "scripts"
                scripts.mkdir(mode=0o700, exist_ok=True)
                temporary = scripts / (script_id + ".tmp")
                with temporary.open("xb") as handle:
                    handle.write(source)
                temporary.replace(scripts / (script_id + ".lua"))
                if package_root is not None:
                    temporary = scripts / (script_id + ".package.tmp")
                    with temporary.open("xb") as handle:
                        handle.write((package_root + "\n").encode("utf-8"))
                    temporary.replace(scripts / (script_id + ".package"))
            except OSError as error:
                raise ClientError("invalid_script_file" if path is not None else "invalid_script_source",
                                  "无法准备UTF-8 Lua脚本，未发布执行请求。",
                                  {"path": str(path) if path is not None else None, "reason": str(error)}) from error
            if before_publish is not None:
                try:
                    before_publish(before, script_id)
                except ClientError as error:
                    error.details["script_submitted"] = False
                    raise
            state, request_id, locally_cancelled = self._execute(
                before, "script", round(seconds * 1000) if seconds is not None else 0,
                [script_id], min(wait_seconds, 3) if wait_seconds is not None else 3,
                cancel_file, poll_interval=0.05, wait_for_start=True, script_id=script_id)
        script = script_by_id(state, script_id) if request_id is not None else None
        if not wait_for_start and not locally_cancelled and script is not None and script["status"] == "running":
            remaining = max(0, wait_seconds - (time.monotonic() - started)) if wait_seconds is not None else None
            result = self._wait(before, cast(str, request_id), remaining, cancel_file,
                                poll_interval=0.05, script_id=script_id)
            if result is None:
                with self._control():
                    state, _ = self._cancel(self.snapshot(), script_id, 2)
                locally_cancelled = True
            else:
                state = result
            script = script_by_id(state, script_id)
        if request_id is not None and script is None:
            raise ClientError("invalid_bridge_state", "脚本状态与本次脚本身份不符。",
                              {"request_id": request_id, "script_id": script_id, "script_submitted": True})
        if script is not None and script["status"] != "running":
            released = script.get("control_released")
            if released is not True:
                raise ClientError("bridge_release_unconfirmed", "脚本已结束，但所属输入释放尚未确认。",
                                  {"request_id": request_id, "script_id": script_id, "script_submitted": True,
                                   "held_keys": state["held_keys"], "script": cast(JsonObject, script)})
        cancelled = locally_cancelled or script is not None and script["status"] == "cancelled"
        report: JsonObject = {
            "source": "client-native-bridge", "instance_id": state["instance_id"], "run_id": state["run_id"],
            "request_id": request_id, "script_id": script_id, "mode": "tick",
            "script_file": str(path) if path is not None else None, "package_root": package_root,
            "seconds": seconds, "continuous": seconds is None,
            "status": "cancelled" if cancelled else script["status"] if script is not None else state["command"]["status"],
            "cancelled": cancelled,
            "reason": "cancel_requested" if locally_cancelled else script["reason"] if script is not None else None,
            "elapsed_seconds": round(time.monotonic() - started, 4),
            "script": cast(JsonObject | None, script), "last_state": cast(JsonObject, state),
        }
        if script is not None and (script["error"] is not None or script["status"] == "failed"):
            message = ("已受理Lua会话报告错误，尚在结束收尾；请按script_id观察终态及输入释放。"
                       if script["status"] == "running" else "原生Lua脚本执行失败，脚本已停止并释放所属输入。")
            raise ClientError("bridge_script_error", message, {**report, "script_submitted": True})
        return report

    def _cancel(self, before: BridgeSnapshot, script_id: str, timeout: float) -> tuple[BridgeSnapshot, str]:
        request_id = self._publish(before, "cancel_script", 0, [script_id])
        state = self._wait(before, request_id, timeout, script_id=script_id)
        assert state is not None
        script = script_by_id(state, script_id)
        if script is None or script["status"] == "running" or script.get("control_released") is not True:
            raise ClientError("bridge_release_unconfirmed", "目标脚本尚未确认停止并释放所属输入。",
                              {"request_id": request_id, "script_id": script_id,
                               "held_keys": state["held_keys"], "script": cast(JsonObject | None, script)})
        return state, request_id

    def cancel_script(self, script_id: str, timeout: float = 2.0, *,
                      admission_control: AbstractContextManager[None] | None = None) -> JsonObject:
        """只取消匹配的Lua会话；其他会话持键不影响目标的释放确认。"""
        if not math.isfinite(timeout) or timeout <= 0:
            raise ClientError("invalid_bridge_options", "取消须指定script status中的脚本ID与正数等待期限。")
        with admission_control or nullcontext(), self._control():
            before = self.snapshot()
            script = script_by_id(before, script_id)
            if script is None:
                current = before.get("script")
                raise ClientError("script_session_mismatch", "当前Lua会话与指定脚本不符，未发送取消。",
                                  {"script_id": script_id,
                                   "current_script_id": current["id"] if current is not None else None})
            already_stopped = script["status"] != "running" and script.get("control_released") is True
            state, request_id = (before, None) if already_stopped else self._cancel(before, script_id, timeout)
            return {"source": "client-native-bridge", "instance_id": state["instance_id"], "run_id": state["run_id"],
                    "request_id": request_id, "script_id": script_id,
                    "status": "already_stopped" if already_stopped else "cancelled", "already_stopped": already_stopped,
                    "control_released": True, "script": cast(JsonObject | None, script_by_id(state, script_id)),
                    "held_keys": state["held_keys"], "last_state": cast(JsonObject, state)}

    def stop(self, timeout: float = 2.0) -> JsonObject:
        """释放当前实例的桥接按键；不会向后继游戏进程补发旧停止请求。"""
        if not math.isfinite(timeout) or not timeout > 0:
            raise ClientError("invalid_bridge_options", "停止等待期限须大于0秒。")
        with self._control():
            state = self._stop(self.snapshot(), timeout)
            return {"source": "client-native-bridge", "request_id": state["command"]["id"],
                    "status": "completed", "held_keys": [], "last_state": cast(JsonObject, state)}
