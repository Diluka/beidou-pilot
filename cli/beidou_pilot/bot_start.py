"""镜像 Agent 主控的启动、复用和交接，以及 tick 脚本的共用装载边界。"""

from contextlib import AbstractContextManager
import json
import os
from pathlib import Path
import time
from typing import Callable, cast

from .backend import Backend, ClientError, JsonObject
from .bot_management import bot_root
from .bot_package import AGENT_SESSIONS, IMAGE_BOT_ROOT, agent_executor_kind, is_agent_executor, is_agent_manager
from .bridge import BridgeClient, BridgeScript, BridgeSnapshot, script_by_id
from .control import control
from .control_lease import (
    CHARACTER_ENV,
    TOKEN_ENV,
    atomic_write_text,
    maintenance_supported,
    require_workflow_character,
)
from .quick_mailbox import quick_observe
from . import resident, workflow_restart
from .strategies import StrategyMetadata, compile_strategy, parse_options, read_strategy_entry


WORKBENCH_SCRIPTS = Path("/work/scripts")


def find_script_package_root(path: Path) -> Path | None:
    """镜像 Bot 共用包根，其他单文件入口从所在目录向上查找 lib/。"""
    resolved = path.resolve()
    if resolved.is_dir():
        return resolved
    if resolved.is_relative_to(IMAGE_BOT_ROOT):
        return IMAGE_BOT_ROOT
    for parent in (resolved.parent, *resolved.parent.parents):
        if parent == Path(parent.anchor):
            break
        library = parent / "lib"
        inside_scripts = parent == WORKBENCH_SCRIPTS or WORKBENCH_SCRIPTS in parent.parents
        if library.is_dir() and (inside_scripts or any(library.rglob("*.lua"))):
            return parent
        if parent == WORKBENCH_SCRIPTS:
            break
    return None


def package_entry(package: Path) -> Path:
    return package / ("agent_main.lua" if package == IMAGE_BOT_ROOT else "main.lua")


def read_script_package(package: Path) -> tuple[str, StrategyMetadata]:
    entry = package_entry(package)
    if not entry.is_file():
        if package == IMAGE_BOT_ROOT:
            raise ClientError(
                "image_bot_package_missing", "客户端镜像缺少公共 Bot 入口，请重建镜像。", {"path": str(entry)}
            )
        raise ClientError(
            "script_package_entry_missing",
            "目录脚本包缺少入口 main.lua，未发布执行请求。",
            {"path": str(package)},
        )
    return read_strategy_entry(entry)


def launch_script(
    bridge: BridgeClient,
    entry: Path,
    source: str,
    options: JsonObject,
    *,
    package_root: Path | None,
    seconds: float | None,
    wait_for_start: bool,
    admission_control: AbstractContextManager[None] | None = None,
    extra_context: JsonObject | None = None,
    before_publish: Callable[[BridgeSnapshot, str], None] | None = None,
) -> JsonObject:
    from .strategy_scene import scene_context

    try:
        scene = scene_context(bridge.snapshot())
    except ClientError as error:
        error.details["script_submitted"] = False
        raise
    report = bridge.run_script(
        None,
        seconds=seconds,
        code=compile_strategy(source, options, scene, extra_context, isolated_package=package_root == IMAGE_BOT_ROOT),
        package_root=str(package_root) if package_root is not None else None,
        wait_for_start=wait_for_start,
        admission_control=admission_control,
        before_publish=before_publish,
    )
    return {**report, "script_file": str(entry), "policy_entry": "main(context)"}


AGENT_SESSION_WAIT_SECONDS = 10.0
AGENT_SESSION_POLL_SECONDS = 0.1


def _agent_session_ids(scripts: list[BridgeScript], package_root: Path) -> JsonObject:
    found: JsonObject = {}
    for script in scripts:
        if script.get("status") != "running" or script.get("error") is not None:
            continue
        kind = agent_executor_kind(script, package_root)
        if kind is not None:
            found.setdefault(kind, script.get("id"))
    return found


def _await_agent_sessions(
    bridge: BridgeClient, scripts: list[BridgeScript], *, controller_id: str, package_root: Path = IMAGE_BOT_ROOT
) -> JsonObject:
    expected = set(AGENT_SESSIONS)
    deadline = time.monotonic() + AGENT_SESSION_WAIT_SECONDS
    while True:
        found = _agent_session_ids(scripts, package_root)
        controller = next((item for item in scripts if item.get("id") == controller_id), None)
        if controller:
            if controller.get("status") == "failed":
                raise _agent_start_error(controller)
            if controller["status"] != "running" and controller.get("control_released") is True:
                if controller["status"] == "completed" and controller.get("return_reason") in (
                    "agent_handoff",
                    "advance_handoff",
                    "reward_handoff",
                ):
                    return {
                        "agent_sessions": found,
                        "handoff": str(controller["return_reason"]).removesuffix("_handoff"),
                    }
                raise ClientError("bot_start_failed", "主控已退出，未确认执行体启动。", {"script_id": controller_id})
        if controller and controller["status"] == "running":
            if expected.issubset(found):
                return {"agent_sessions": found}
            value = controller.get("return_value")
            if isinstance(value, dict) and "profession" in value:
                return {"agent_sessions": found, "profession": value["profession"]}
            if isinstance(value, dict) and isinstance(value.get("rewards"), dict):
                return {"agent_sessions": found, "rewards": value["rewards"]}
        if time.monotonic() >= deadline:
            raise ClientError(
                "bot_sessions_unconfirmed",
                "主控已受理，但未确认主控和全部执行体仍在运行；请检查 script status，不要重复提交。",
                {"script_id": controller_id, "agent_sessions": found, "missing": sorted(expected.difference(found))},
            )
        time.sleep(AGENT_SESSION_POLL_SECONDS)
        # 已受理的主控可能立即复活换图。只重读状态，不能重发 start。
        try:
            scripts = bridge.snapshot().get("scripts", [])
        except ClientError as error:
            if error.code != "stale_bridge_state" or time.monotonic() >= deadline:
                raise
            continue


def _agent_start_error(script: JsonObject) -> ClientError:
    reason = script.get("return_reason") or script.get("error")
    return ClientError(
        "bot_start_failed",
        f"Agent 启动失败：{reason}。请核对工作台 config.yml 的托管授权、目标职业和当前职业。",
        {"reason": reason, "script_id": script.get("id")},
    )


def _bot_context(seconds: float | None) -> JsonObject:
    # 执行体由主控按路径加载；缺文件时在发布主控前停止，避免等待不可能出现的会话。
    for filename, _ in AGENT_SESSIONS.values():
        entry = IMAGE_BOT_ROOT / filename
        if not entry.is_file():
            raise ClientError(
                "image_bot_package_missing", f"客户端镜像缺少 {filename}，请重建镜像。", {"path": str(entry)}
            )
    extra: JsonObject = {
        "plugin_root": str(IMAGE_BOT_ROOT),
        "plugin_package_root": "Z:" + str(IMAGE_BOT_ROOT).replace("/", "\\"),
    }
    if seconds is not None:
        if not 0.001 <= seconds <= 0xFFFFFFFF / 1000:
            raise ClientError("invalid_bridge_options", "脚本时限须为正数且不超过4294967.295秒；持续执行使用None。")
        extra["bot_deadline_ms"] = int((time.time() + seconds) * 1000)
    return extra


def _running_agent(state: BridgeSnapshot, *, check_handoff_in: Path | None) -> BridgeScript | None:
    """只复用能确认的唯一主控；不接管旧镜像、用户脚本或尚未放键的会话。"""
    scripts = state.get("scripts")
    if scripts is None:
        raise ClientError("input_busy", "无法核实当前脚本会话，未启动主控。")
    latest = state.get("script")
    if latest and not any(script.get("id") == latest.get("id") for script in scripts):
        scripts = [*scripts, latest]
    manager = None
    executors = []
    for script in scripts:
        if (
            script.get("status") in ("completed", "cancelled", "failed", "rejected")
            and script.get("control_released") is True
        ):
            continue
        if script.get("status") == "running" and script.get("id") and not script.get("error"):
            if manager is None and is_agent_manager(script, IMAGE_BOT_ROOT):
                manager = script
                continue
            if is_agent_executor(script, IMAGE_BOT_ROOT):
                executors.append(script["id"])
                continue
        raise ClientError(
            "input_busy",
            "存在其他主控或无法确认已释放的脚本，请先检查 script status。",
            {"script_id": script.get("id")},
        )
    if manager is None:
        if executors:
            raise ClientError(
                "bot_orphan_sessions", "主控已退出但执行体仍在运行，请先核对并停止。", {"sessions": executors}
            )
        if state["held_keys"] or state["command"]["status"] not in (
            "idle",
            "completed",
            "cancelled",
            "failed",
            "rejected",
        ):
            raise ClientError("input_busy", "客户端输入尚未释放，未启动主控。")
        if check_handoff_in is not None:
            _check_pending_handoff(check_handoff_in, scripts)
    return manager


def _check_pending_handoff(root: Path, scripts: list[BridgeScript]) -> None:
    # 主控放键到监督器取得租约之间，唤醒文件仍属于原主控，不能抢先启动。
    requests = {"agent_handoff": "agent-operation", "reward_handoff": "reward", "advance_handoff": "advance"}
    previous = next((s for s in reversed(scripts) if is_agent_manager(s, IMAGE_BOT_ROOT)), None)
    if not previous or previous["status"] != "completed":
        return
    kind = requests.get(previous.get("return_reason") or "")
    if kind:
        try:
            with (root / f"{kind}.request").open("rb") as wake:
                signal = wake.read(35)
        except FileNotFoundError:
            return
        except OSError as error:
            raise ClientError("input_busy", "无法核实主控交接，未启动主控。") from error
        if signal in ((previous["id"] + "\n").encode(), (previous["id"] + "\r\n").encode()):
            raise ClientError("input_busy", "主控交接尚未结束，请在续启后核对状态。")


def _handoff_context(backend: Backend, state: BridgeSnapshot, seconds: float | None) -> JsonObject:
    # control 在没有租约时允许普通操作；无路径续启必须有本轮监督器实际签发的租约。
    predecessor = os.environ.get("BEIDOU_HANDOFF_FROM")
    try:
        lease = json.loads(backend.paths.control_lease.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise ClientError("agent_resume_invalid", "无法核实交接租约。") from error
    if (
        not isinstance(lease, dict)
        or lease.get("owner") != "supply"
        or not predecessor
        or lease.get("request_id") != predecessor
        or lease.get("session_id") != predecessor
        or lease.get("run_id") != state["run_id"]
        or lease.get("instance_id") != state["instance_id"]
        or not os.environ.get(TOKEN_ENV)
        or lease.get("token") != os.environ[TOKEN_ENV]
        or not os.environ.get(CHARACTER_ENV)
    ):
        raise ClientError("agent_resume_invalid", "当前运行与原主控交接租约不符。")
    character = state.get("character")
    if not state["ready"] or not character:
        raise ClientError("bridge_not_ready", "当前角色未就绪。")
    require_workflow_character(character["id"])
    if character["id"] != backend.runtime.character_id:
        raise ClientError("character_changed", "当前角色与工作台启动时绑定的角色不符。")
    extra: JsonObject = {"handoff_from": predecessor}
    sender = lease.get("sender")
    if sender not in ("agent-operation", "reward", "advance"):
        raise ClientError("agent_resume_invalid", "无法识别主控交接来源。")
    idle = os.environ.get("BEIDOU_HANDOFF_IDLE")
    if idle:
        if (
            not maintenance_supported()
            or seconds is not None
            or (
                idle != "resident"
                and (sender, idle)
                not in (
                    ("agent-operation", "teleport"),
                    ("agent-operation", "shop_close"),
                    ("agent-operation", "gacha_rejected"),
                    ("reward", "reward"),
                )
            )
            or os.environ.get("BEIDOU_AGENT_RESUME")
        ):
            raise ClientError("agent_resume_invalid", "交接待命只能由原编排器单独启动。")
        extra["handoff_idle"] = idle
        if idle == "resident":
            if os.environ.get("BEIDOU_REWARD_RESUME") or os.environ.get("BEIDOU_ADVANCE_RESUME"):
                raise ClientError("agent_resume_invalid", "恢复待命不能附带原交接回执。")
            return extra
        # 只从已核验的前驱接收新指令或失败通知，不传已中断的任务和路线。
        if sender == "agent-operation":
            script = script_by_id(state, predecessor)
            if script and is_agent_manager(script, IMAGE_BOT_ROOT):
                match script.get("return_value"):
                    case {
                        "operation": {"kind": "gacha", "pool": pool},
                        "resume": {"kind": "gacha", "id": request, "drawn": drawn, "tickets_before": tickets},
                    } if idle == "gacha_rejected":
                        # 不交回可续抽的任务。主控只按原单券身份和现场库存核销拒绝。
                        extra["gacha_rejected"] = {
                            "id": request,
                            "pool": pool,
                            "drawn": drawn,
                            "tickets_before": tickets,
                        }
                    case {"operation": {"kind": "shop_close"}, "resume": dict(job)} if idle == "shop_close":
                        extra["handoff_intake"] = {
                            key: job[key] for key in ("pending_id", "pending_chat", "last_command_ms") if key in job
                        }
                    case {
                        "resume": {"kind": "follow_travel", "previous": {"sender": str(name), "target": str(target)}}
                    } if idle == "teleport":
                        extra["stopped_follow"] = {"sender": name, "target": target}
            return extra
    kind = "agent" if sender == "agent-operation" else sender
    try:
        payload = json.loads(os.environ.get(f"BEIDOU_{kind.upper()}_RESUME", ""))
    except ValueError as error:
        raise ClientError("agent_resume_invalid", "无法读取主控交接回执。") from error
    key = "previous_session" if kind == "agent" else "session"
    if not isinstance(payload, dict) or payload.get(key) != predecessor:
        raise ClientError("agent_resume_invalid", "交接回执与原主控会话不符。")
    if kind == "agent" and (
        not maintenance_supported() or seconds is not None or character["id"] != payload.get("character_id")
    ):
        raise ClientError("agent_resume_invalid", "仅接受同一角色的常驻补给交接。")
    match payload:
        case {"operation": {"kind": "pet_wear_set"}, "result": dict(result)} if kind == "agent":
            result.update(map_id=state["map_id"], scene_generation=state["scene_generation"])
    extra[f"{kind}_resume"] = payload
    return extra


def start_manager(backend: Backend, seconds: float | None = None) -> JsonObject:
    """按工作台当前绑定启动或复用镜像主控。"""
    with control(backend, "bot-start"):
        return _start_default_bot(backend, seconds)


def resume_manager(backend: Backend, seconds: float | None) -> JsonObject:
    """仅供持有当前交接租约的监督进程续启。"""
    with control(backend, "script start"):
        return _start_default_bot(backend, seconds, handoff=True)


def autostart_manager(backend: Backend) -> JsonObject:
    """open 已持有实例输入锁。"""
    run = backend.runtime.run_dir
    attempt = run / "bot-autostart.attempt"
    first = not attempt.exists() and not (run / resident.RECORD).exists()
    try:
        return _start_default_bot(backend, None, automatic=True)
    except ClientError as error:
        # 入图已经确认，缺帧可能发生在首次观察，也可能发生在准备资料后的发布前检查。
        # 只把本次明确未提交的首启留给常驻监督，不占着输入锁等帧，也不消费未知提交。
        if (
            first
            and error.details.get("script_submitted") is False
            and error.code
            in (
                "stale_bridge_state",
                "bridge_not_ready",
                "strategy_scene_unavailable",
                "bridge_unavailable",
                "bridge_command_write_failed",
            )
        ):
            try:
                (run / resident.PENDING_START).touch(mode=0o600)
                if error.code == "bridge_command_write_failed":
                    (run / resident.RECORD).unlink(missing_ok=True)
                attempt.unlink(missing_ok=True)
            except OSError as failure:
                raise ClientError("bot_autostart_record_failed", "无法登记等待新帧的首次启动。") from failure
        raise


def _start_default_bot(
    backend: Backend,
    seconds: float | None,
    *,
    automatic: bool = False,
    handoff: bool = False,
    recover: str | None = None,
) -> JsonObject:
    """只提交镜像 Agent 主控；调度、移动和战斗会话由主控启动并监督。"""
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    package_root = IMAGE_BOT_ROOT
    entry = package_entry(package_root)
    root = bot_root(backend.root)
    try:
        for folder in ("done", "rejected", "move-results"):
            (root / "queue" / folder).mkdir(parents=True, exist_ok=True)
    except OSError as error:
        raise ClientError("mailbox_unavailable", "无法准备机器人邮箱。", {"script_submitted": False}) from error
    try:
        source, metadata = read_script_package(package_root)
        options = parse_options(metadata, [])
        extra = _bot_context(seconds)
        state = bridge.snapshot() if automatic or handoff else quick_observe(backend)[0]
        if handoff:
            extra.update(_handoff_context(backend, state, seconds))
        elif automatic:
            resident.check_identity(backend, state)
        manager = _running_agent(state, check_handoff_in=None if handoff else root)
    except ClientError as error:
        error.details["script_submitted"] = False
        raise
    if manager is not None:
        return {
            "status": "running",
            "reused": True,
            "instance_id": state["instance_id"],
            "run_id": state["run_id"],
            "script_id": manager["id"],
            "script_file": str(entry),
            "script": cast(JsonObject, manager),
            **_await_agent_sessions(bridge, state["scripts"], controller_id=manager["id"], package_root=package_root),
        }
    if automatic:
        # Fence the submission before publishing: an interrupted admission is not safe to replay.
        attempt = backend.runtime.run_dir / "bot-autostart.attempt"
        try:
            attempt.touch(mode=0o600, exist_ok=False)
        except FileExistsError as error:
            raise ClientError(
                "bot_autostart_already_attempted",
                "本次客户端运行已尝试自动启动且当前没有可确认的活动机器人；请先检查 script status，不自动重发。",
            ) from error
        except OSError as error:
            raise ClientError("bot_autostart_record_failed", "无法记录机器人自动启动尝试，未发布请求。") from error
    resume = None
    if maintenance_supported():
        from . import condition_catalog, supply_catalog

        # 只有无限期运行的主控才可交还控制权后续启，不能把有限脚本延长为常驻。
        extra["agent_maintenance"] = seconds is None
        extra["agent_login"] = automatic
        # 无原生会话的拒收重试还须在发布锁内通过原命令复核。已受理的失败只补待命。
        if automatic or (recover and script_by_id(state, recover) is None):
            resume = workflow_restart.read_resume(backend.root, state["run_id"], backend.runtime.character_id)
            if resume:
                extra["restart_hunt"] = resume["restart_hunt"]
        character = state.get("character")
        job = character.get("job") if character else None
        profile = character.get("attack_profile") if character else None
        catalog_path = backend.runtime.run_dir / "agent-supply.tsv"
        try:
            catalog_error = supply_catalog.prepare(
                backend,
                catalog_path,
                job=job,
                weapon_id=profile["weapon_id"] if profile else None,
                maintenance=seconds is None,
            )
        except ClientError as error:
            if error.code != "supply_catalog_unavailable":
                raise
            extra["supply_error"] = error.code
        else:
            extra["supply_catalog"] = str(catalog_path)
            if catalog_error:
                extra["supply_error"] = catalog_error
        condition_path = backend.runtime.run_dir / "agent-condition.tsv"
        try:
            condition_catalog.prepare(backend, condition_path, job)
        except ClientError as error:
            if error.code != "condition_catalog_unavailable":
                raise
            extra["condition_error"] = error.code
        else:
            extra["condition_catalog"] = str(condition_path)
    if recover and not resume:
        # 只保留接令与自保，不把失败前的命令、登录维护或交接意图带到新会话。
        extra["handoff_idle"] = "resident"

    def before_publish(current: BridgeSnapshot, script_id: str) -> None:
        resident.check_identity(backend, current)
        if (
            current["instance_id"] != state["instance_id"]
            or _running_agent(current, check_handoff_in=None if handoff else root) is not None
        ):
            raise ClientError("input_busy", "主控或客户端实例已变化，未启动主控。")
        if recover and resident.recoverable(backend, current, package_root) != (recover, False):
            raise ClientError("input_busy", "原主控已变化，未恢复待命。")
        # 新启动取代先前等待首帧的意图，限时主控结束后不能由旧标记延长。
        (backend.runtime.run_dir / resident.PENDING_START).unlink(missing_ok=True)
        # 先消费再发布。只有桥明确未受理本次启动才可交还；丢回执时绝不重放。
        try:
            (backend.root / workflow_restart.RESUME).unlink(missing_ok=not resume)
            (backend.root / workflow_restart.OFFER).unlink(missing_ok=True)
        except OSError as error:
            raise ClientError("bot_autostart_record_failed", "无法核销工作流交接，未发布主控。") from error
        if seconds is None:
            resident.record(backend, current, script_id)

    try:
        report = launch_script(
            bridge,
            entry,
            source,
            options,
            package_root=package_root,
            seconds=seconds,
            wait_for_start=True,
            extra_context=extra,
            before_publish=before_publish,
        )
    except ClientError as error:
        if (
            seconds is None
            and (not recover or script_by_id(state, recover) is None)
            and error.code == "bridge_command_rejected"
            and error.details.get("script_admitted") is False
            and error.details.get("reason") == "invalid_or_stale_command"
        ):
            resident.record(
                backend,
                state,
                cast(str, error.details["script_id"]),
                rejected_command=cast(str, error.details["request_id"]),
            )
        elif recover and error.details.get("script_admitted") is False:
            # 仍持有输入锁，只有明确未受理才可交回原待命意图。回执丢失时保留新 ID。
            rejected = state["command"]["id"] if script_by_id(state, recover) is None else None
            resident.record(backend, state, recover, rejected_command=rejected)
        if resume and error.details.get("script_admitted") is False:
            atomic_write_text(backend.root / workflow_restart.RESUME, json.dumps(resume) + "\n")
        script = error.details.get("script")
        if error.code == "bridge_script_error" and isinstance(script, dict) and script.get("return_reason"):
            failure = _agent_start_error(script)
            failure.details["script_submitted"] = True
            raise failure from error
        raise
    if report.get("status") == "running":
        try:
            sessions = _await_agent_sessions(
                bridge,
                [report["script"]] if report.get("script") else [],
                controller_id=report["script_id"],
                package_root=package_root,
            )
        except ClientError as error:
            error.details.update(script_submitted=True, script_id=report["script_id"])
            raise
        report.update(sessions)
    if report["status"] == "completed":
        completed = report.get("script")
        if isinstance(completed, dict) and completed.get("control_released") is True:
            if completed.get("return_reason") in ("advance_handoff", "reward_handoff"):
                report["handoff"] = str(completed["return_reason"]).removesuffix("_handoff")
            elif completed.get("return_reason") == "agent_handoff" and extra.get("agent_maintenance"):
                report["handoff"] = "agent"
    if automatic and report["status"] != "running" and not report.get("handoff"):
        raise ClientError("bot_autostart_not_running", "机器人未进入运行状态。", report)
    return report
