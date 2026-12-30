"""为默认主控投影只读路线。与 lib.navigation.query 共用单槽 TSV，不执行或选择路线。"""

from dataclasses import dataclass
import os
from pathlib import Path
import re
import sys
import time
from typing import cast

from .backend import Backend
from .bot_package import is_agent_manager
from .bridge import BridgeClient, script_by_id
from .errors import ClientError, JsonObject, JsonValue
from .observations import NativeObserver
from .teleport_catalog import destination_for, teleport_plan


@dataclass(frozen=True)
class _Request:
    header: str
    instance: str
    session: str
    character: int
    generation: int
    start: int
    expires: int
    batch: bool
    quote_from: int | None
    goals: tuple[int, ...]


def _header(path: Path) -> str:
    try:
        with path.open("rb") as file:
            return file.readline(2048).decode("ascii")
    except (FileNotFoundError, UnicodeDecodeError):
        return ""


def _request(root: Path) -> _Request | None:
    header = _header(root / "agent-routes.request")
    if not header.endswith("\n") or _header(root / "agent-routes.result") == header:
        return None
    fields = header[:-1].split("\t")
    if not 10 <= len(fields) <= 73:
        return None
    version, instance, session, character, generation, start, expires, serial, mode, *goals = fields
    if (
        version != "R1"
        or not re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", instance)
        or not re.fullmatch(r"[a-f0-9]{32}", session)
        or mode not in ("batch", "full", "quote")
        or (mode == "full" and len(goals) != 1)
        or (mode == "quote" and len(goals) != 2)
        or not all(s.isdecimal() and 0 < int(s) <= 2147483647 for s in (character, generation, expires, serial))
        or not all(s.isdecimal() and 0 < int(s) < 999999999 for s in (start, *goals))
        or not 0 < int(expires) - time.time() <= 90
    ):
        return None
    quote_from = int(goals.pop(0)) if mode == "quote" else None
    return _Request(
        header,
        instance,
        session,
        int(character),
        int(generation),
        int(start),
        int(expires),
        mode == "batch",
        quote_from,
        tuple(dict.fromkeys(map(int, goals))),
    )


def _coordinates(points: JsonValue) -> str:
    if not isinstance(points, list):
        raise ClientError("invalid_native_route", "原生门户坐标缺失。")
    pairs = []
    for point in points:
        if not isinstance(point, list) or len(point) != 2 or not all(type(n) is int for n in point):
            raise ClientError("invalid_native_route", "原生门户坐标无效。")
        pairs.append(f"{point[0]},{point[1]}")
    return ";".join(pairs)


def _append_legs(rows: list[str], legs: JsonValue) -> None:
    if not isinstance(legs, list):
        raise ClientError("invalid_native_route", "原生路线缺失。")
    for leg in legs:
        if not isinstance(leg, dict) or type(leg.get("from")) is not int or type(leg.get("to")) is not int:
            raise ClientError("invalid_native_route", "原生路线地图号无效。")
        name = leg.get("portal")
        if not isinstance(name, str) or any(c in name for c in "\r\n\t"):
            raise ClientError("invalid_native_route", "原生门户名称无效。")
        source = _coordinates(leg.get("portal_at"))
        receiver = _coordinates(leg.get("receiver_at", []))
        rows.append(f"L\t{leg['from']}\t{leg['to']}\t{name}\t{source}\t{receiver}")


def serve_routes(backend: Backend | None, bot_root: Path) -> bool:
    """同步处理一单。预选每个不同目标只查一次；完整查询只允许单个目的地。"""
    request = _request(bot_root)
    if request is None:
        return False
    if backend is None:
        backend = Backend(Path(os.environ.get("CLIENT_ROOT", "/work")))
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    observer = NativeObserver(backend.root, backend.name, backend.instance)
    path = bot_root / "agent-routes.request"

    def owned() -> bool:
        # 原生首次建图可能超过桥采样周期。只等待新鲜状态，不放宽身份校验，也不重复查询已完成的腿。
        while _header(path) == request.header and time.time() < request.expires:
            try:
                state = bridge.snapshot()
                break
            except ClientError as error:
                if error.code != "stale_bridge_state":
                    raise
                time.sleep(0.05)
        else:
            return False
        script = script_by_id(state, request.session)
        return (
            state["ready"]
            and state["instance_id"] == request.instance
            and state["map_id"] == request.start
            and state["scene_generation"] == request.generation
            and state["character"] is not None
            and state["character"]["id"] == request.character
            and script is not None
            and script["status"] == "running"
            and is_agent_manager(script)
        )

    def route(start: int, goal: int) -> JsonObject:
        if not owned() or (remaining := request.expires - time.time()) <= 0:
            raise ClientError("route_cancelled", "路线请求已过期、撤销或主控场景已变化。")
        return observer.route(start, goal, timeout=min(20, remaining))

    # 仅路线起点可取候选店图；owned() 仍要求主控留在发单时的地图和场景。
    origin = request.quote_from or request.start
    rows: list[str] = []
    try:
        for goal in request.goals:
            rows.append(f"G\t{goal}")
            if goal == origin:
                continue
            ordinary = route(origin, goal)
            if (
                ordinary.get("source") != "native_world_map"
                or ordinary.get("start") != origin
                or ordinary.get("goal") != goal
            ):
                raise ClientError("invalid_native_route", "原生路线不属于当前查询。")
            direct_portal = False
            if ordinary.get("status") == "ok":
                legs = ordinary.get("legs")
                _append_legs(rows, legs)
                # 普通导航有直达门户时省略中转余程。返程询价保留全部可用候选，由 Lua 比较。
                if request.quote_from is None and isinstance(legs, list) and len(legs) == 1:
                    leg = cast(JsonObject, legs[0])
                    direct_portal = (
                        leg["from"] == origin
                        and leg["to"] == goal
                        and bool(leg["portal"])
                        and bool(leg["portal_at"])
                    )
            elif ordinary.get("status") not in ("map_unknown", "no_route", "route_too_long"):
                raise ClientError("invalid_native_route", "原生路线状态无效。")
            plan = teleport_plan(goal, None if request.batch or direct_portal else route)
            if plan["status"] == "unavailable" and plan["reason"] not in (
                "native_route_unavailable",
                "no_route",
                "source_map_unknown",
                "target_map_unknown",
                "route_too_long",
            ):
                raise ClientError(str(plan["reason"]), "无法取得传送余程。")
            for candidate in cast(list[JsonObject], plan["candidates"]):
                target = destination_for(cast(int, candidate["map_id"]))
                if not target or target.requires_scroll or target.category == "activity":
                    # 目录展示包括当前无法定位或没有可核实金币报价的落点，不作可执行交通边。
                    continue
                rows.append(f"T\t{candidate['map_id']}\t{candidate['price']}\t{candidate['category']}")
                _append_legs(rows, candidate["remaining"])
        rows.append("end")
    except ClientError as error:
        if error.code == "route_cancelled":
            return False
        rows = [f"error\t{error.code}"]
    # 读取可能跨过一次换图或主控交接，旧单不能覆盖后继请求的结果。
    if not owned():
        return False
    temporary = bot_root / "agent-routes.result.tmp"
    temporary.write_text(request.header + "\n".join(rows) + "\n", encoding="utf-8")
    temporary.replace(bot_root / "agent-routes.result")
    return True


def main() -> int:
    bot_root = Path(os.environ.get("BEIDOU_BOT_ROOT", "/work/bot"))
    last_error = None
    while True:
        try:
            serve_routes(None, bot_root)
            last_error = None
        except (ClientError, OSError) as error:
            # bootstrap 可能早于实例登记；保持监听，让仍在有效期内的请求继续等待。
            if str(error) != last_error:
                last_error = str(error)
                print(f"agent-routes: {last_error}", file=sys.stderr, flush=True)
        time.sleep(0.2)


if __name__ == "__main__":
    raise SystemExit(main())
