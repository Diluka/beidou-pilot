"""本轮工作台的私有客户端服务。一个连接只受理一条请求，进度与终态在原连接上返回。"""

from collections.abc import Callable
import json
import os
from pathlib import Path
import signal
from socketserver import StreamRequestHandler, ThreadingUnixStreamServer
from threading import Thread
import time

from . import agent_routes, client_actions, client_views
from .backend import Backend, ClientError, JsonObject
from .bot_management import bot_root
from .bridge import BridgeClient
from .chat_facts import FACT_SECTIONS, inspect_chat, scene_activity
from .management_sync import ManagementSync
from .projection import concise
from .quest_supervisor import QuestSupervisor
from .quick_mailbox import bound_character, command_receiver, handoff_active
from .snapshot import collect


def _bot_state(backend: Backend, status: JsonObject) -> tuple[JsonObject, JsonObject | None]:
    """就绪以原生会话和主控心跳共同确认；目标还必须属于同一人在同一次入图的观察。"""
    try:
        state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        actor = bound_character(backend, state)
    except ClientError as error:
        return {"ready": False, "reason": error.code}, None
    if status["stage"] != "IN_GAME" and status.get("instance_id") is None:
        status["instance_id"] = state["instance_id"]
    character = status.get("character")
    if (
        status.get("instance_id") != state["instance_id"]
        or status["run_id"] != state["run_id"]
        or isinstance(character, dict)
        and character.get("id") != actor["id"]
    ):
        return {"ready": False, "reason": "bridge_identity_changed"}, None
    scripts = state.get("scripts")
    if not isinstance(scripts, list):
        return {"ready": False, "reason": "native_scripts_invalid"}, None
    if len({s["id"] for s in scripts}) != len(scripts):
        return {"ready": False, "reason": "native_script_ambiguous"}, None
    receiver = command_receiver(state, actor["id"])
    if not receiver:
        active = any(s["status"] == "running" or not s.get("control_released") for s in scripts)
        return {"ready": False, "reason": "unknown_script_running" if active else "script_not_running"}, None
    if receiver["status"] == "completed" and not handoff_active(backend, state, receiver):
        return {"ready": False, "canReceive": False, "reason": "handoff_unconfirmed"}, None
    manager = receiver["id"]
    root = bot_root(backend.root)
    if not all((root / "queue" / name).is_dir() for name in ("done", "rejected")):
        return {"ready": False, "reason": "mailbox_missing"}, None
    # 过场只接收不依赖当前地图的命令。交接收件权来自原生前驱，不从旧心跳推断。
    identity: JsonObject = {"sessionId": manager, "characterId": actor["id"]}
    intake: JsonObject = {"canReceive": True, "receiver": identity, "ready": False}
    if (
        not state["ready"]
        or status["stage"] != "IN_GAME"
        or type(state["map_id"]) is not int
        or state["map_id"] < 0
        or state["map_id"] != status.get("map_id")
        or state["scene_generation"] <= 0
    ):
        return {**intake, "reason": "map_unavailable"}, None
    identity["scene"] = {"mapId": state["map_id"], "generation": state["scene_generation"]}
    if receiver["status"] == "completed":
        return {**intake, "reason": "command_handoff"}, None
    try:
        heartbeat = client_views.manager_heartbeat(root, manager)
    except FileNotFoundError:
        return {**intake, "reason": "state_not_published"}, None
    except (OSError, ValueError):
        return {**intake, "reason": "state_invalid"}, None
    except ClientError as error:
        if error.code == "state_invalid":
            return {"ready": False, "reason": error.code}, None
        return {**intake, "reason": error.code}, None
    bot: JsonObject = {**intake, "ready": True, "reason": None}
    if isinstance(heartbeat.get("management"), str):
        bot["management"] = heartbeat["management"]
    activity = scene_activity(heartbeat, state, actor["id"])
    lpq = heartbeat.get("lpq")
    if activity and activity.get("kind") == "lpq" and activity.get("phase") == "active" and isinstance(lpq, dict):
        level = lpq.get("level")
        if type(level) is int and 1 <= level <= 11:
            bot["lpq"] = {"level": level}
    try:
        targets = json.loads((root / "targets.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return bot, None
    if (
        not isinstance(targets, dict)
        or targets.get("character_id") != actor["id"]
        or targets.get("session_id") != manager
        or any(
            targets.get(key) != state[key] or heartbeat.get(key) != state[key] for key in ("map_id", "scene_generation")
        )
    ):
        return bot, None
    return bot, targets


def respond(backend: Backend, envelope: JsonObject, progress: Callable[[JsonObject], None]) -> JsonObject:
    runtime = backend.runtime
    request = envelope.get("request")
    if envelope.get("version") != 1 or not isinstance(request, dict):
        raise ClientError("usage", "客户端操作协议无效。")
    container = envelope.get("containerId")
    if (
        envelope.get("environment") != os.environ["BEIDOU_WORKBENCH_ENV"]
        or not runtime.running
        or envelope.get("runId") != runtime.run_id
        or envelope.get("image") != runtime.image
        or not isinstance(container, str)
        or runtime.container_id not in (container, container[:12])
        or envelope.get("characterId") != runtime.character_id
    ):
        raise ClientError("target_changed", "工作台运行身份已变化，未提交操作。")
    if request == {"action": "run"}:
        state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        bound_character(backend, state)
        return {"ok": True, "data": {"run_id": state["run_id"]}}
    if request == {"action": "status"}:
        status = client_views.status(backend)
        bot, targets = _bot_state(backend, status)
        return {"ok": True, "data": status, "bot": bot, "targets": targets}
    if request.get("action") == "bot-start":
        from .bot_start import start_manager

        seconds = request.get("seconds")
        if request.keys() - {"action", "seconds"} or (
            "seconds" in request and (type(seconds) not in (float, int) or not 0.001 <= seconds <= 4294967.295)
        ):
            raise ClientError("usage", "启动主控仅允许可选的运行秒数。")
        try:
            report = start_manager(backend, seconds)
        except ClientError as error:
            if error.details.get("script_submitted") is True:
                raise ClientError("bot_not_confirmed", "主控已提交但结果未确认，请检查脚本状态，不要重发。") from error
            raise
        if report.get("handoff"):
            data = {"status": "handoff", "message": "主控已交接，请刷新状态核对。"}
        elif report.get("status") == "running":
            data = {"status": "running", "message": "已复用当前主控。" if report.get("reused") else "已确认主控运行。"}
        else:
            raise ClientError("bot_not_confirmed", "未确认主控运行，请检查脚本状态。")
    elif request == {"action": "snapshot"}:
        data = concise(collect(backend))
        data.pop("login", None)
    elif request == {"action": "stage"}:
        stage = backend.read("stage")
        data = {key: stage.get(key) for key in ("stage", "instance_id", "character", "channel")}
        data["client"] = {"run_id": runtime.run_id}
    elif request.get("action") == "facts":
        sections = request.get("sections")
        if (
            request.keys() != {"action", "sections"}
            or not isinstance(sections, list)
            or not sections
            or any(s not in FACT_SECTIONS for s in sections)
        ):
            raise ClientError("usage", "角色资料查询范围无效。")
        data = inspect_chat(backend, set(sections))
    else:
        data = client_actions.execute(backend, request, progress)
    return {"ok": True, "data": data}


class ClientHandler(StreamRequestHandler):
    timeout = 5

    def send(self, message: JsonObject) -> None:
        self.wfile.write(
            (json.dumps(message, ensure_ascii=False, allow_nan=False, separators=(",", ":")) + "\n").encode()
        )

    def handle(self) -> None:
        try:
            line = self.rfile.readline(131073)
            if len(line) > 131072 or not line.endswith(b"\n"):
                raise ClientError("usage", "请求过长或不完整。")
            try:
                envelope = json.loads(line)
            except ValueError as error:
                raise ClientError("usage", "请求格式无效。") from error
            if not isinstance(envelope, dict):
                raise ClientError("usage", "请求必须是对象。")
            backend = Backend(Path(os.environ["CLIENT_ROOT"]))
            result = respond(backend, envelope, lambda value: self.send({"progress": value}))
        except ClientError as error:
            result = {"ok": False, "error": {"code": error.code, "message": error.message, "details": error.details}}
        self.send(result)


class ClientServer(ThreadingUnixStreamServer):
    # 不能让长时间等待到达或补给回执的连接阻塞停止请求或容器关闭。
    daemon_threads = True


def main() -> None:
    os.umask(0o077)
    root = Path(os.environ["CLIENT_ROOT"])
    endpoint = root / "state/client.sock"
    management = ManagementSync(root)
    quests = QuestSupervisor(root)

    def poll_quests() -> None:
        while True:
            quests.poll_once()
            time.sleep(0.2)

    def stop(_signum: int, _frame: object) -> None:
        raise SystemExit(0)

    workers = [Thread(target=poll_quests, daemon=True)]
    if os.environ.get("BEIDOU_WORKBENCH_ENV") in ("dev", "live"):
        workers.append(Thread(target=agent_routes.serve_forever, daemon=True))
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    with ClientServer(str(endpoint), ClientHandler) as server:
        try:
            for worker in workers:
                worker.start()
            server.timeout = 0.2
            while all(worker.is_alive() for worker in workers):
                management.refresh()
                server.handle_request()
            raise SystemExit("客户端查询服务已异常退出。")
        finally:
            endpoint.unlink(missing_ok=True)
            quests.close()


if __name__ == "__main__":
    main()
