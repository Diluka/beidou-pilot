"""GUI 独立进程。只有在线入口依赖 python-socketio。"""

import asyncio
from collections.abc import Awaitable, Callable
import os
from pathlib import Path
import time
from uuid import uuid4

from ..bot_management import bot_root
from ..bridge import BridgeClient
from ..coop_assignment import AssignmentWriter
from ..coop_protocol import supports_advisory, validate_event
from ..errors import JsonObject
from ..runtime import load_runtime
from . import HuntReader, observation, publication
from .advice import AdviceWriter
from .support import SupportWriter

CREDENTIAL = Path("/run/beidou-coop/client.json")
NAMESPACE = "/bots"
CAPABILITIES = [
    "presence.heartbeat",
    "state.update",
    "telemetry.samples",
    "assignment.update",
    "assignment.cancel",
    "assignment.result",
]


def clock() -> int:
    return time.time_ns() // 1_000_000


class Link:
    """每次连接重新握手。一次只等待一个 ACK，永远先处理身份、现场和执行反馈。"""

    def __init__(
        self,
        root: Path,
        machine: JsonObject,
        character_id: int,
        call: Callable[[str, JsonObject], Awaitable[JsonObject]],
    ):
        self.folder = bot_root(root)
        self.bridge = BridgeClient(root)
        self.character_id = character_id
        self.machine = machine
        self.call = call
        self.sequence = 0
        self.advice = AdviceWriter(self.folder)
        self.support = SupportWriter(self.folder)
        self.reset()

    def reset(self) -> None:
        self.support.publish("")
        self.source = None
        self.server_id = None
        self.capabilities = set()
        self.reader = None
        self.last_state = 0
        self.state_until = 0
        self.receipt: JsonObject | None = None
        self.heartbeat_at = 0
        self.retry_at = 0
        self.delay = 1
        self.pending = None

    def current(self) -> JsonObject | None:
        return observation(self.bridge, self.folder, self.machine, self.character_id, clock())

    def sync(self, message: JsonObject) -> None:
        if not self.source or not isinstance(message, dict) or not isinstance(message.get("source"), dict):
            return
        server_id = self.server_id or message["source"].get("serverId")
        options = {"serverId": server_id, "binding": self.source, "now": clock()}
        if message.get("target") != self.source or not validate_event("sync.snapshot", message, options)["ok"]:
            return
        self.server_id = server_id
        payload = message["payload"]
        self.capabilities = set(CAPABILITIES).intersection(payload["capabilities"])
        if self.reader is None and "characterId" in self.source:
            self.reader = HuntReader(self.folder, self.character_id, payload.get("cursors", {}))

    def apply(self, event: str, message: JsonObject) -> JsonObject:
        if event not in self.capabilities or not self.server_id:
            return {"ok": False, "code": "unsupported_capability"}
        state = self.current()
        if not state or state["source"] != self.source:
            return {"ok": False, "code": "identity_mismatch"}
        ack = self.writer.apply(event, message, self.source, self.server_id)
        if ack["ok"]:
            self.receipt = None  # 新修订或取消已替代旧回执，迟到的 ACK 不得跨版本推进。
        return ack

    def envelope(self, payload: JsonObject, observed: int) -> JsonObject:
        self.sequence = max(self.sequence + 1, time.time_ns() // 1000)
        return {
            "v": 1,
            "messageId": uuid4().hex,
            "source": self.source,
            "context": {},
            "sequence": self.sequence,
            "observedAt": observed,
            "payload": payload,
        }

    async def pump(self) -> None:
        state = self.current()
        # Wine can briefly remove state.json before renaming its replacement. Stay silent
        # during a missed read: no synthetic logout, stale report, heartbeat or renewal.
        if not state and clock() < self.state_until:
            return
        source = state["source"] if state else self.machine
        if source != self.source:
            self.support.publish("")
            self.source = source
            self.state_until = state["expiresAt"] if state else 0
            self.writer = AssignmentWriter(self.folder)
            self.receipt = None
            self.capabilities.clear()
            self.last_state = 0
            ack = await self.call("session.hello", self.envelope({"capabilities": CAPABILITIES}, clock()))
            if self.source is not source:
                return
            if ack.get("ok") is not True or not self.server_id or not self.capabilities:
                self.source = None
                self.capabilities.clear()
            else:
                self.writer.gateway_advisory = supports_advisory(ack)
            return  # 等待握手期间地图、主控或角色均可能变化，下一拍重新观察。
        if state and state["sequence"] > self.last_state and "state.update" in self.capabilities:
            binding = self.source
            # 旧网关严格校验字段。建议回执须整条省略，不能把它伪装成已执行的固定分区。
            report = state
            c = state["payload"]["coordination"]
            if not self.writer.gateway_advisory and "advisory_version" in c:
                legacy = c.copy()
                del legacy["advisory_version"]
                if legacy.get("applied") and legacy["applied"].get("advisory"):
                    del legacy["applied"]
                report = {**state, "payload": {**state["payload"], "coordination": legacy}}
            ack = await self.call("state.update", report)
            # 等待中可能断线并以同一角色重新握手，旧 ACK 不能推进新连接。
            if self.source is not binding:
                return
            can_project = (
                self.server_id and "state.update" in self.capabilities and ("advice" in ack or "support" in ack)
            )
            current = self.current() if can_project else None
            self.advice.update(state, ack, current, clock())
            self.support.update(state, ack, current, clock())
            if not ack.get("ok") and ack.get("code") != "duplicate":
                return
            self.last_state = state["sequence"]
            self.state_until = state["expiresAt"]
        if state and state["sequence"] == self.last_state and "assignment.result" in self.capabilities:
            # ACK 可能在新状态发布之前丢失；重试不依赖 sample_seq 再次增长。
            result = self.writer.result(state["payload"]["coordination"])
            now = clock()
            if not result or min(state["expiresAt"], result[1]["assignment"]["lease_until_ms"]) <= now:
                self.receipt = None
            else:
                context, payload = result
                if not self.receipt or self.receipt["payload"] != payload or self.receipt["context"] != context:
                    self.receipt = {
                        **self.envelope(payload, state["observedAt"]),
                        "context": context,
                        "expiresAt": payload["assignment"]["lease_until_ms"],
                    }
                receipt = self.receipt
                ack = await self.call("assignment.result", receipt)
                if self.receipt is receipt and (ack.get("ok") is True or ack.get("code") == "duplicate"):
                    self.writer.acknowledge(payload)
                    self.receipt = None
        if time.monotonic() >= self.heartbeat_at and "presence.heartbeat" in self.capabilities:
            now = clock()
            await self.call("presence.heartbeat", {**self.envelope({}, now), "expiresAt": now + 5000})
            self.heartbeat_at = time.monotonic() + 2
        reader = self.reader
        if reader is None or "telemetry.samples" not in self.capabilities or time.monotonic() < self.retry_at:
            return
        samples = reader.poll()
        if not samples:
            return
        last = samples[-1]
        if self.pending is None:
            self.pending = self.envelope({"samples": samples}, last["ts_ms"])
            self.pending["messageId"] = reader.message_id
        # 旧轮及断流后的回补不借用新主控的现场身份；原始 run、seq 和事件时间始终不变。
        if not (
            state
            and self.pending["source"] == source
            and last["run"].partition(":")[0] == source["sessionId"]
            and last["map_id"] == state["payload"]["mapId"]
            and last["scene_generation"] == state["payload"]["sceneGeneration"]
            and 0 <= clock() - last["ts_ms"] < 5000
        ):
            self.pending["source"] = self.machine
        ack = await self.call("telemetry.samples", self.pending)
        if reader.acknowledge(ack):
            self.pending = None
            self.delay = 1
        else:
            self.retry_at = time.monotonic() + self.delay
            self.delay = min(8, self.delay * 2)


async def connect(root: Path, credential: JsonObject, character_id: int) -> bool:
    import aiohttp
    import socketio

    machine = {k: credential[k] for k in ("environment", "workbench", "runId")}
    # 首连失败和重连耗尽时也要关闭底层会话。
    http = aiohttp.ClientSession()
    client = socketio.AsyncClient(
        http_session=http, reconnection_attempts=3, reconnection_delay_max=5, request_timeout=3
    )
    denied = False
    timeouts = 0

    async def call(name: str, data: JsonObject) -> JsonObject:
        nonlocal timeouts
        try:
            ack = await client.call(name, data, namespace=NAMESPACE, timeout=0.5)
        except socketio.exceptions.TimeoutError:
            # Socket.IO 在断开前保留未确认回调；控制累计上限，避免慢消费者无限占用。
            timeouts += 1
            if timeouts >= 8:
                await client.disconnect()
            return {}
        except socketio.exceptions.BadNamespaceError:
            return {}  # 恰逢重连，下次握手重读服务端已提交游标。
        return ack if isinstance(ack, dict) else {}

    link = Link(root, machine, character_id, call)

    @client.on("connect_error", namespace=NAMESPACE)
    def rejected(error):
        nonlocal denied
        if isinstance(error, dict) and error.get("message") == "identity_mismatch":
            denied = True

    @client.on("disconnect", namespace=NAMESPACE)
    def disconnected(reason):
        link.reset()

    client.on("sync.snapshot", link.sync, namespace=NAMESPACE)
    client.on("assignment.update", lambda data: link.apply("assignment.update", data), namespace=NAMESPACE)
    client.on("assignment.cancel", lambda data: link.apply("assignment.cancel", data), namespace=NAMESPACE)
    try:
        await client.connect(
            credential["url"],
            auth={**machine, "token": credential["token"]},
            transports=["websocket"],
            namespaces=[NAMESPACE],
            wait_timeout=3,
        )
        waiter = asyncio.create_task(client.wait())
        while not waiter.done() and not denied:
            if client.connected and NAMESPACE in client.namespaces:
                await link.pump()
            await asyncio.sleep(0.25)
        if denied:
            await client.shutdown()
        await waiter
    except socketio.exceptions.ConnectionError:
        # 首连失败由外层有界退避；不输出 URL、认证参数或底层异常内容。
        return denied
    finally:
        await client.shutdown()
        await http.close()
    return denied


async def main() -> None:
    root = Path(os.environ["CLIENT_ROOT"])
    runtime = load_runtime(root, "beidou")
    if not runtime.character_id:
        return  # 账号模式没有角色绑定，不能代表任一角色上线。
    rejected = None
    delay = 1
    while True:
        file = publication(CREDENTIAL)
        if file and file != rejected:
            credential, _ = file
            if (
                credential.get("environment") == os.environ["BEIDOU_WORKBENCH_ENV"]
                and credential.get("runId") == runtime.run_id
                and all(isinstance(credential.get(k), str) and credential[k] for k in ("workbench", "url", "token"))
            ):
                if await connect(root, credential, runtime.character_id):
                    rejected = file
                    print("协作认证被拒绝，等待凭据更新。", flush=True)
                else:
                    await asyncio.sleep(delay)
                    delay = min(8, delay * 2)
                    continue
        await asyncio.sleep(1)


if __name__ == "__main__":
    asyncio.run(main())
