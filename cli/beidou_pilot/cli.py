"""单一客户端入口，原生桥承接已验证的游戏动作。"""

import argparse
from contextlib import AbstractContextManager, contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import sys
from typing import TYPE_CHECKING, Iterator, cast

from .backend import Backend, ClientError, JsonObject
from .bot_package import BEHAVIOR_WORKERS, IMAGE_BOT_ROOT, behavior_worker, is_growth_script, is_survival_script
from .catalog import Catalog
from .control_lease import require_control_lease_owner
from . import dialogs
from .rules import advancement
from .snapshot import collect, format_snapshot
from .strategies import (
    compile_strategy,
    describe_strategy,
    parse_options,
    override_tick_budget,
    parse_script_execution,
    read_strategy_entry,
    StrategyMetadata,
    read_strategy_file,
)
from . import __version__

if TYPE_CHECKING:
    from .bridge import BridgeClient


WORKBENCH_SCRIPTS = Path("/work/scripts")
WORKBENCH_BOT_STATE = Path("/work/bot")
BOT_INPUT_CONTRACT = b"-- beidou-bot-input-contract: slots-v1"


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> None:
        raise ClientError("usage", message)


def map_number(text: str) -> int:
    try:
        value = int(text, 10)
    except ValueError as error:
        raise argparse.ArgumentTypeError("地图号须为正整数。") from error
    if value <= 0:
        raise argparse.ArgumentTypeError("地图号须为正整数。")
    return value


def script_path(text: str) -> Path:
    if not text:
        raise argparse.ArgumentTypeError("须指定 tick Lua 文件或目录脚本包。")
    return WORKBENCH_SCRIPTS / text


def find_script_package_root(path: Path) -> Path | None:
    """Find the nearest Lua module package containing lib/ around a script file."""
    resolved = path.resolve()
    if resolved.is_dir():
        return resolved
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


def parser() -> Parser:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument(
        "--json", action="store_true", default=argparse.SUPPRESS, help="单个JSON结果；watch与events watch使用JSONL"
    )
    common.add_argument("--root", type=Path, default=argparse.SUPPRESS, help="本容器运行目录，默认CLIENT_ROOT")
    common.add_argument("--debug", action="store_true", default=argparse.SUPPRESS, help="保留引擎原始来源和布局细节")
    common.add_argument("--instance", default=argparse.SUPPRESS, help="核对本容器实例名，默认MAPLE_INSTANCE")
    p = Parser(prog="beidou-pilot", description="北斗客户端：登录、状态观察、tick Lua脚本与GUI操作。", parents=[common])
    p.add_argument("--version", action="version", version="beidou-pilot " + __version__)
    sub = p.add_subparsers(dest="command", required=True, parser_class=Parser)

    def command(name: str, help_text: str, *, allow_abbrev: bool = True) -> argparse.ArgumentParser:
        return sub.add_parser(name, help=help_text, parents=[common], allow_abbrev=allow_abbrev)

    q = command("login", "观察登录状态，或显式授权 GUI 登录")
    q.add_argument("--timeout", type=float, default=None, help="等待秒数；观察默认一次，GUI 动作默认30秒")
    q.add_argument("--accept-terms", action="store_true", help="按需授权同意协议（GUI）")
    q.add_argument("--gender", choices=["female", "male"], help="显式指定账号性别（GUI）")
    q = command("character", "创建角色或查询既有建角请求")
    actions = q.add_subparsers(dest="character_action", required=True, parser_class=Parser)
    create = actions.add_parser("create", parents=[common], allow_abbrev=False)
    create.add_argument("--name", required=True)
    for option in ("job", "face", "hair", "hair-color", "skin", "top", "bottom", "shoes", "weapon"):
        create.add_argument("--" + option, type=int, required=True)
    create.add_argument("--gender", choices=["male", "female"], required=True)
    create.add_argument("--timeout", type=float, default=None, help="等待秒数；GUI默认90秒")
    result = actions.add_parser("result", parents=[common])
    result.add_argument("request_id")
    result.add_argument("--run-id", required=True, help="提交时的原运行身份")
    result.add_argument("--instance-id", required=True, help="提交时的原生实例身份")
    command("status", "当前客户端阶段与角色，不启动、不输入")
    command("capabilities", "读取原生动作能力与静态观察支持范围，不启动客户端")
    q = command("cashshop", "只读现金商城及扩容预检；购买尚未验证", allow_abbrev=False)
    q.add_argument("action", choices=["read", "expand"])
    q.add_argument("--type", choices=["equip", "use", "setup", "etc"])
    q.add_argument("--count", type=int, default=1)
    q.add_argument("--dry-run", action="store_true")
    q = command("world-map", "只读查询原生世界地图的跨图路线，不控制客户端")
    actions = q.add_subparsers(dest="world_map_action", required=True, parser_class=Parser)
    route = actions.add_parser("route", parents=[common], allow_abbrev=False)
    route.add_argument("start", type=map_number, help="起点地图号")
    route.add_argument("goal", type=map_number, help="终点地图号")
    command("doctor", "检查本地运行条件与读取能力，不启动客户端")
    q = command("bridge", "读取原生桥状态，或停止桥持有的按键")
    q.add_argument("action", choices=["status", "stop"], nargs="?", default="status")
    q = command("script", "运行tick Lua脚本，或只读当前脚本状态", allow_abbrev=False)
    q.add_argument("action", choices=["run", "start", "status", "cancel", "describe"])
    q.add_argument("--session", help="cancel必须指定script.id；status可按script.id查询指定会话")
    q.add_argument(
        "file",
        type=script_path,
        nargs="?",
        help="tick Lua 文件或目录包；相对路径从 /work/scripts 解析；start 省略路径时启动 bot 包并默认持续执行",
    )
    q.add_argument("--package-root", type=script_path, help="显式指定 require 模块搜索根目录")
    q.add_argument("--budget-ms", help="覆盖脚本的单次 tick 执行预算（正有限十进制毫秒数）")
    duration = q.add_mutually_exclusive_group()
    duration.add_argument("--seconds", type=float, help="客户端内脚本时限；显式指定脚本时默认30秒")
    duration.add_argument(
        "--continuous", action="store_true", help="明确持续执行；结束等待保留任务，取消须script cancel"
    )
    q = command("open", "完成本容器登录并确认已有角色入图")
    q.add_argument("--server", type=Path, help="本实例对应的服务器配置")
    q.add_argument("--account", type=Path, required=True, help="已有账号和角色的 0600 配置")
    q.add_argument("--timeout", type=float, default=90)
    command("close", "提示通过宿主工作台生命周期入口关闭本容器")
    command("stop", "显式释放当前客户端遗留控制")
    q = command("quick", "网页快捷操作", allow_abbrev=False)
    actions = q.add_subparsers(dest="quick_action", required=True, parser_class=Parser)
    for name in ("quests", "quest", "supply", "revive", "idle", "move"):
        action = actions.add_parser(name, parents=[common], allow_abbrev=False)
        if name == "quest":
            action.add_argument("quest_id")
        if name == "move":
            action.add_argument("move_kind", choices=["map", "npc", "point"])
            action.add_argument("target")
        action.add_argument("--instance-id", required=True)
        action.add_argument("--character-id", type=int, required=True)
    command("revive", "提交一次正常复活请求并核对同角色恢复；存活时跳过")
    q = command("skill-up", "逐点分配技能点并核对结果", allow_abbrev=False)
    q.add_argument("skill_id", type=int)
    q.add_argument("--points", type=int, default=1)
    q = command("skill-up-reconcile", "显式核对未知的原生加点请求，不发加点事件", allow_abbrev=False)
    q.add_argument("skill_id", type=int)
    q.add_argument("--request-id", required=True, help="原加点请求 ID")
    command("auto-ap", "一次自动分配全部AP并核对实际属性")
    q = command("snapshot", "场景、角色、对话与可操作引用")
    q.add_argument("--all", action="store_true", help="含画外实体")
    q.add_argument("-i", "--interactive", action="store_true", help="简洁列出NPC/对话/掉落")
    q = command("watch", "持续只读角色变化，输出JSONL")
    q.add_argument("--seconds", type=float, default=10)
    q.add_argument("--interval", type=float, default=0.5)
    q = command("events", "只读原生事件序列，或持续监听新事件")
    q.add_argument("action", nargs="?", choices=["read", "watch"], default="read")
    q.add_argument("--cursor", help="包含 instance_id、run_id、seq 的 JSON 游标")
    q.add_argument("--seconds", type=float, help="watch 的可选监听时长；省略则持续监听")
    q.add_argument("--interval", type=float, default=0.025, help="watch 读取间隔，0.01 至 1 秒")
    q = command("inspect", "按需读取一个领域或静态资源")
    q.add_argument(
        "kind",
        choices=["character", "scene", "inventory", "quests", "skills", "stage", "ui", "item", "npc", "monster", "map"],
    )
    q.add_argument("id", nargs="?", type=int)
    q = command("talk", "按当前NPC名称、模板ID或引用打开对话")
    q.add_argument("target")
    q = command("taxi", "执行或读取已验证的固定出租车一次性事务")
    q.add_argument("action", choices=["fixed", "status"])
    q.add_argument("policy", nargs="?")
    q = command("ship", "购买船票、检票并等待已验证定时船安全到站", allow_abbrev=False)
    ship_actions = q.add_subparsers(dest="action", required=True)
    for action, description in (
        ("ticket", "购买精确白名单船票"),
        ("board", "检票登船并启动安全 guard"),
    ):
        ship_action = ship_actions.add_parser(action, help=description, parents=[common], allow_abbrev=False)
        ship_action.add_argument("policy")
        ship_action.set_defaults(seconds=None)
    ship_action = ship_actions.add_parser(
        "await", help="观察或恢复航行直到安全到站", parents=[common], allow_abbrev=False
    )
    ship_action.add_argument("policy")
    ship_action.add_argument("--seconds", type=float, default=1200, help="等待秒数，默认1200，最多1800")
    ship_action = ship_actions.add_parser("status", help="读取持久定时船事务状态", parents=[common], allow_abbrev=False)
    ship_action.set_defaults(policy=None, seconds=None)
    q = command("click", "激活当前控件引用；GUI另可点击根桌面坐标")
    q.add_argument("target", help="当前控件引用；GUI也接受既有引用或x坐标")
    q.add_argument("y", nargs="?", type=int, help="仅GUI坐标点击")
    q.add_argument("--double", action="store_true", help="仅GUI桌面双击")
    q = command("dialog", "读当前对话、选文字、下一页或确认")
    q.add_argument(
        "action",
        nargs="?",
        default="read",
        choices=["read", "select", "next", "confirm", "yes", "no", "back", "end", "advance"],
    )
    q.add_argument("selector", nargs="?")
    q.add_argument("--accept", action="store_true", help="advance遇Yes/No时明确接受")
    q.add_argument("--seconds", type=float, default=20)
    q = command("notifications", "读取所有原生通知气泡，按当前引用响应真实按钮")
    q.add_argument("action", choices=["read", "respond"], default="read", nargs="?")
    q.add_argument("reference", nargs="?", help="notifications read返回的当前@notification引用")
    q.add_argument("--button", type=int, help="respond必须指定当前气泡实际存在的control_id")
    q = command("batch", "从JSON文件或stdin执行一组CLI命令，任一步失败立即停止")
    q.add_argument("--file", type=Path)
    q = command("ui", "只读当前已识别窗口与场景焦点")
    q.add_argument("action", choices=["read", "input-status"], default="read", nargs="?")
    q = command("equip", "按GUI背包路径装备物品，并核对身上负槽")
    q.add_argument("item")
    command("hotkeys", "读取客户端当前键位及快捷栏映射")
    q = command("bind", "正常拖动技能或物品到指定快捷键，并核对映射")
    q.add_argument("kind", choices=["item", "skill"])
    q.add_argument("id", type=int)
    q.add_argument("key")
    q = command("shop", "读取当前普通商店，并执行原生开关与已指定的买卖")
    q.add_argument("action", choices=["read", "open", "buy", "sell", "close"], default="read", nargs="?")
    q.add_argument("item", nargs="?", type=int)
    q.add_argument("--count", type=int, default=1)
    q.add_argument("--slot", type=int)
    q.add_argument("--max-proceeds", type=int, help="sell 成交总收入上限（正整数，最大 uint32）")
    q.add_argument("--npc-object-id", type=int)
    q.add_argument("--npc-template-id", type=int)
    q.add_argument("--subject-fingerprint")
    q.add_argument("--dominator-slot", type=int)
    q.add_argument("--dominator-fingerprint")
    q = command("screenshot", "保存原图及游戏裁剪，不直接向会话加载图片")
    q.add_argument("name", nargs="?")
    q = command("record", "有界采集当前游戏画面与逐帧时间戳，不发送输入")
    q.add_argument("name")
    q.add_argument("--seconds", type=float, default=10)
    q.add_argument("--fps", type=int, default=10)
    q = command("record-map", "只读录制旁观端当前地图的所有已同步场景和攻击", allow_abbrev=False)
    q.add_argument("name")
    q.add_argument("--seconds", type=float, default=60)
    q.add_argument("--interval-ms", type=int, default=50, help="场景取样间隔，25 至 1000 毫秒")
    return p


@contextmanager
def control(backend: Backend, name: str) -> Iterator[None]:
    backend.paths.state_directory.mkdir(parents=True, exist_ok=True)
    path = backend.paths.input_lock
    with path.open("a+") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ClientError("input_busy", "另一个beidou-pilot命令正在控制客户端；只读命令仍可使用。") from error
        require_control_lease_owner(
            getattr(backend.paths, "control_lease", backend.paths.state_directory / "maple-input.lease")
        )
        handle.seek(0)
        handle.truncate()
        json.dump({"pid": os.getpid(), "command": name}, handle)
        handle.flush()
        previous_handler = signal.signal(signal.SIGTERM, signal.default_int_handler)
        try:
            yield
        finally:
            signal.signal(signal.SIGTERM, previous_handler)
            fcntl.flock(handle, fcntl.LOCK_UN)


def read_script_package(package: Path) -> tuple[str, StrategyMetadata]:
    entry = package / "main.lua"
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
    bridge: "BridgeClient",
    entry: Path,
    source: str,
    options: JsonObject,
    *,
    package_root: Path | None,
    seconds: float | None,
    wait_for_start: bool,
    admission_control: AbstractContextManager[None] | None = None,
    extra_context: JsonObject | None = None,
) -> JsonObject:
    from .strategy_scene import scene_context

    scene = scene_context(bridge.snapshot())
    report = bridge.run_script(
        None,
        seconds=seconds,
        code=compile_strategy(source, options, scene, extra_context, isolated_package=package_root == IMAGE_BOT_ROOT),
        package_root=str(package_root) if package_root is not None else None,
        wait_for_start=wait_for_start,
        admission_control=admission_control,
    )
    return {**report, "script_file": str(entry), "policy_entry": "main(context)"}


@dataclass(frozen=True)
class LegacyBotPlugin:
    """公共插件清单中的 legacy 条目；迁移期由 CLI 启动现有会话。"""

    id: str
    role: str
    kind: str | None
    entry: str
    order: int


GROWTH_KINDS = ("equipment", "ap", "sp")
LEGACY_ROLES = frozenset(("survival", "behavior", "growth"))
MAX_BOT_PLUGIN_ENTRY = 256
MAX_BOT_PLUGIN_ORDER = 1_000_000
MAX_BOT_PLUGIN_INTERVAL_MS = 600_000

DEFAULT_LEGACY_BOT_PLUGINS: tuple[LegacyBotPlugin, ...] = (
    LegacyBotPlugin("survival", "survival", None, "survival.lua", 10),
    LegacyBotPlugin("idle", "behavior", "idle", "idle_resident.lua", 20),
    LegacyBotPlugin("navigate", "behavior", "navigate", "navigate_resident.lua", 21),
    LegacyBotPlugin("follow", "behavior", "follow", "follow_resident.lua", 22),
    LegacyBotPlugin("hunt", "behavior", "hunt", "hunt_resident.lua", 23),
    LegacyBotPlugin("equipment", "growth", "equipment", "equipment_resident.lua", 30),
    LegacyBotPlugin("ap", "growth", "ap", "ap_resident.lua", 31),
    LegacyBotPlugin("sp", "growth", "sp", "sp_resident.lua", 32),
)


def _positive_int(text: str) -> int | None:
    if not text.isascii() or not text.isdigit():
        return None
    value = int(text)
    return value if value > 0 else None


def _bot_plugin_manifest_error(message: str, details: JsonObject | None = None) -> ClientError:
    return ClientError("bot_plugin_manifest_invalid", message, details or {})


def _parse_bot_plugins(text: str) -> list[LegacyBotPlugin]:
    """解析公共插件清单；返回按 order 排序的启用 legacy 条目。"""
    entries: dict[str, dict[str, object]] = {}
    order_ids: list[str] = []
    for number, line in enumerate(text.splitlines(), 1):
        trimmed = line.strip()
        if not trimmed or trimmed.startswith("#"):
            continue
        key, separator, raw_value = trimmed.partition("=")
        match = re.fullmatch(r"plugin\.([A-Za-z0-9_-]+)\.([a-z_]+)", key.strip()) if separator else None
        if match is None:
            raise _bot_plugin_manifest_error(f"插件清单第 {number} 行格式无效。", {"line": number})
        plugin_id, field = match.group(1), match.group(2)
        value = raw_value.strip()
        entry = entries.get(plugin_id)
        if entry is None:
            entry = {"enabled": "0", "legacy": "0"}
            entries[plugin_id] = entry
            order_ids.append(plugin_id)
        if field in ("enabled", "legacy"):
            if value not in ("0", "1"):
                raise _bot_plugin_manifest_error(
                    f"插件 {plugin_id} 的 {field} 只接受 0 或 1。", {"line": number, "plugin": plugin_id}
                )
            entry[field] = value
        elif field == "interval_ms":
            parsed = _positive_int(value)
            if parsed is None or parsed > MAX_BOT_PLUGIN_INTERVAL_MS:
                raise _bot_plugin_manifest_error(f"插件 {plugin_id} 的 interval_ms 无效。", {"line": number})
            entry[field] = parsed
        elif field == "role":
            if value not in LEGACY_ROLES:
                raise _bot_plugin_manifest_error(f"插件 {plugin_id} 的 role 无效。", {"line": number})
            entry[field] = value
        elif field == "kind":
            if not value:
                raise _bot_plugin_manifest_error(f"插件 {plugin_id} 的 kind 为空。", {"line": number})
            entry[field] = value
        elif field == "entry":
            entry[field] = value
        elif field == "order":
            parsed = _positive_int(value)
            if parsed is None or parsed > MAX_BOT_PLUGIN_ORDER:
                raise _bot_plugin_manifest_error(f"插件 {plugin_id} 的 order 须为正整数。", {"line": number})
            entry[field] = parsed
        else:
            raise _bot_plugin_manifest_error(
                f"插件清单第 {number} 行含未知字段：{field}。", {"line": number, "plugin": plugin_id}
            )

    legacy: list[LegacyBotPlugin] = []
    for plugin_id in order_ids:
        entry = entries[plugin_id]
        if entry["legacy"] == "1":
            role = entry.get("role")
            kind = entry.get("kind")
            entry_path = entry.get("entry")
            order = entry.get("order")
            if not isinstance(role, str):
                raise _bot_plugin_manifest_error(f"legacy 插件 {plugin_id} 缺少 role。", {"plugin": plugin_id})
            if role == "survival":
                if kind is not None:
                    raise _bot_plugin_manifest_error(
                        f"legacy survival 插件 {plugin_id} 不应带 kind。", {"plugin": plugin_id}
                    )
            else:
                valid_kinds = BEHAVIOR_WORKERS if role == "behavior" else GROWTH_KINDS
                if not isinstance(kind, str) or kind not in valid_kinds:
                    raise _bot_plugin_manifest_error(
                        f"legacy 插件 {plugin_id} 的 kind 缺失或无效。", {"plugin": plugin_id}
                    )
            if (
                not isinstance(entry_path, str)
                or not entry_path
                or len(entry_path) > MAX_BOT_PLUGIN_ENTRY
                or entry_path.startswith(("/", "\\"))
                or ".." in entry_path
            ):
                raise _bot_plugin_manifest_error(
                    f"legacy 插件 {plugin_id} 的 entry 须为非空包内相对路径。", {"plugin": plugin_id}
                )
            if not isinstance(order, int):
                raise _bot_plugin_manifest_error(f"legacy 插件 {plugin_id} 缺少 order。", {"plugin": plugin_id})
            if entry["enabled"] == "1":
                legacy.append(LegacyBotPlugin(plugin_id, role, cast(str | None, kind), entry_path, order))
        elif any(field in entry for field in ("role", "kind", "entry", "order")):
            raise _bot_plugin_manifest_error(
                f"非 legacy 插件 {plugin_id} 不应声明 legacy 字段。", {"plugin": plugin_id}
            )

    survival = [plugin for plugin in legacy if plugin.role == "survival"]
    if len(survival) != 1:
        raise _bot_plugin_manifest_error("启用的 legacy 清单必须恰好包含一个 survival 条目。", {})
    behavior = [plugin for plugin in legacy if plugin.role == "behavior"]
    growth = [plugin for plugin in legacy if plugin.role == "growth"]
    if {plugin.kind for plugin in behavior} != set(BEHAVIOR_WORKERS) or len(behavior) != len(BEHAVIOR_WORKERS):
        raise _bot_plugin_manifest_error("启用的 legacy 清单缺少完整 behavior 条目集合。", {})
    if {plugin.kind for plugin in growth} != set(GROWTH_KINDS) or len(growth) != len(GROWTH_KINDS):
        raise _bot_plugin_manifest_error("启用的 legacy 清单缺少完整 growth 条目集合。", {})
    return sorted(legacy, key=lambda plugin: (plugin.order, plugin.id))


def read_bot_plugins(root: Path | None = None) -> list[LegacyBotPlugin]:
    """读取镜像公共插件清单；文件缺失（旧镜像）回退内置默认，存在但非法报错。"""
    manifest = (IMAGE_BOT_ROOT if root is None else root) / "plugins.conf"
    try:
        text = manifest.read_text(encoding="utf-8")
    except FileNotFoundError:
        return list(DEFAULT_LEGACY_BOT_PLUGINS)
    except OSError as error:
        raise ClientError(
            "bot_plugin_manifest_unavailable", f"无法读取公共插件清单：{manifest}。", {"path": str(manifest)}
        ) from error
    return _parse_bot_plugins(text)


def start_default_bot(
    backend: Backend,
    bridge: "BridgeClient",
    source: str,
    options: JsonObject,
    *,
    seconds: float | None = None,
    automatic: bool = False,
) -> JsonObject:
    """启动镜像公共机器人包；调用方持有客户端输入锁直到受理。"""
    if seconds is not None and not 0.001 <= seconds <= 0xFFFFFFFF / 1000:
        raise ClientError("invalid_bridge_options", "脚本时限须为正数且不超过4294967.295秒；持续执行使用None。")
    legacy_plugins = read_bot_plugins()
    state = bridge.snapshot()
    package_root = IMAGE_BOT_ROOT
    entry = package_root / "main.lua"
    scripts = state.get("scripts", [])
    guards = [
        (index, script)
        for index, script in enumerate(scripts)
        if script["status"] == "running" and is_survival_script(script, package_root)
    ]
    if len(guards) > 1 or any(script["error"] is not None for _, script in guards):
        raise ClientError("bot_survival_unavailable", "生存会话状态冲突或正在结束；请先检查 script status。")
    survival_id = guards[0][1]["id"] if guards else None
    dynamic = [
        (index, script)
        for index, script in enumerate(scripts)
        if script.get("module_root", "").replace("\\", "/").removeprefix("Z:") == package_root.as_posix()
        and any(module["name"] == "lib.idle" for module in script.get("modules", []))
        and behavior_worker(script, package_root) is None
    ]
    active = [script for _, script in dynamic if script["status"] == "running"]
    if len(active) > 1 or any(script["error"] is not None for script in active):
        raise ClientError("input_busy", "动态主控数量冲突或正在结束；请先检查 script status。")
    if active:
        if survival_id is None:
            raise ClientError("bot_survival_unavailable", "没有活动生存会话；请先取消当前动态会话，再重新启动机器人。")
        return {
            "status": "running",
            "reused": True,
            "instance_id": state["instance_id"],
            "run_id": state["run_id"],
            "script_id": active[0]["id"],
            "survival_session_id": survival_id,
            "script_file": str(entry),
            "script": cast(JsonObject, active[0]),
        }
    if guards and dynamic and dynamic[-1][0] > guards[0][0] and dynamic[-1][1].get("return_reason") == "supply_handoff":
        # The retiring guard may still be consuming the safe-town handoff.
        raise ClientError("bot_supply_handoff", "机器人正在交接补给；请先确认生存会话已结束。")
    workers: dict[str, str] = {}
    for script in scripts:
        if script["status"] != "running":
            continue
        kind = behavior_worker(script, package_root)
        if kind is not None:
            if script["error"] is not None or kind in workers:
                raise ClientError("input_busy", "活动行为会话存在冲突；未选择执行者。", {"behavior": kind})
            workers[kind] = script["id"]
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
    journal = backend.runtime.run_dir / "bot-behavior-sessions.json"
    if journal.exists():
        try:
            recorded = json.loads(journal.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise ClientError("bot_behavior_unknown", "行为会话记录不可读；未重发。") from error
        if not isinstance(recorded, dict) or any(
            k not in (*BEHAVIOR_WORKERS, "survival", "controller", "growth_equipment", "growth_ap", "growth_sp")
            or (v is not None and not isinstance(v, str))
            for k, v in recorded.items()
        ):
            raise ClientError("bot_behavior_unknown", "行为会话记录无效；未重发。")
    else:
        recorded = {}

    def save_behavior_journal() -> None:
        temporary = journal.with_suffix(".tmp")
        try:
            temporary.write_text(json.dumps(recorded), encoding="utf-8")
            os.replace(temporary, journal)
        except OSError as error:
            raise ClientError(
                "bot_behavior_record_failed",
                "无法保存行为会话记录；已停止启动，请检查已有会话，勿重发。",
                {"behavior_sessions": dict(recorded)},
            ) from error

    def require_previous_release(kind: str, current: str | None) -> None:
        if kind not in recorded:
            return
        previous = recorded[kind]
        if previous is None:
            raise ClientError("bot_behavior_unknown", "Bot 会话启动结果未知；未重发。", {"behavior": kind})
        if previous == current:
            return
        old = next((script for script in scripts if script["id"] == previous), None)
        if old is None or old["status"] == "running" or old.get("control_released") is not True:
            raise ClientError(
                "bot_behavior_unknown",
                "无法确认原 Bot 会话已结束并放键；未重发。",
                {"behavior": kind, "script_id": previous},
            )

    require_previous_release("controller", None)
    require_previous_release("survival", survival_id)
    growth_names = tuple(cast(str, plugin.kind) for plugin in legacy_plugins if plugin.role == "growth")
    growth_sessions: dict[str, str] = {}
    growth_observed = [script for script in scripts if is_growth_script(script, package_root)]
    legacy_attempt = backend.runtime.run_dir / "bot-growth-start.attempt"
    if legacy_attempt.exists() and not any("growth_" + name in recorded for name in growth_names):
        try:
            legacy = json.loads((backend.runtime.run_dir / "bot-growth-sessions.json").read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise ClientError("bot_behavior_unknown", "旧养成启动身份未确认；未重发。") from error
        if (
            not isinstance(legacy, dict)
            or set(legacy) != set(growth_names)
            or any(not isinstance(value, str) or not value for value in legacy.values())
            or len(set(legacy.values())) != 3
        ):
            raise ClientError("bot_behavior_unknown", "旧养成会话记录无效；未重发。")
        recorded.update({"growth_" + name: legacy[name] for name in growth_names})
        save_behavior_journal()
    elif growth_observed and not any("growth_" + name in recorded for name in growth_names):
        raise ClientError("bot_behavior_unknown", "发现身份未知的养成会话；未重发。")
    known_growth = {recorded.get("growth_" + name) for name in growth_names}
    if any(script["status"] == "running" and script["id"] not in known_growth for script in growth_observed):
        raise ClientError("bot_behavior_unknown", "发现身份未知的活动养成会话；未重发。")
    for name in growth_names:
        key = "growth_" + name
        previous = recorded.get(key)
        current = next(
            (
                script
                for script in growth_observed
                if script["id"] == previous and script["status"] == "running" and script["error"] is None
            ),
            None,
        )
        require_previous_release(key, current["id"] if current else None)
    for plugin in legacy_plugins:
        if plugin.role == "survival":
            if survival_id is None:
                protection_entry = package_root / plugin.entry
                protection_source, _ = read_strategy_entry(protection_entry)
                recorded["survival"] = None
                save_behavior_journal()
                protection = launch_script(
                    bridge,
                    protection_entry,
                    protection_source,
                    {},
                    package_root=package_root,
                    seconds=None,
                    wait_for_start=True,
                )
                if protection["status"] != "running":
                    raise ClientError(
                        "bot_survival_unavailable", "生存会话未进入运行状态，未启动动态会话。", protection
                    )
                survival_id = cast(str, protection["script_id"])
            recorded["survival"] = survival_id
        elif plugin.role == "behavior":
            kind = cast(str, plugin.kind)
            require_previous_release(kind, workers.get(kind))
            if kind in workers:
                recorded[kind] = workers[kind]
                continue
            prior = [script for script in scripts if behavior_worker(script, package_root) == kind]
            if any(script["status"] == "running" or script.get("control_released") is not True for script in prior):
                raise ClientError("bot_behavior_unknown", "行为会话尚未确认结束并放键；未重发。", {"behavior": kind})
            worker_entry = package_root / plugin.entry
            worker_source, _ = read_strategy_entry(worker_entry)
            recorded[kind] = None
            save_behavior_journal()
            try:
                worker = launch_script(
                    bridge,
                    worker_entry,
                    worker_source,
                    {},
                    package_root=package_root,
                    seconds=None,
                    wait_for_start=True,
                )
            except ClientError as error:
                raise ClientError(
                    "bot_behavior_unknown",
                    "行为会话启动未确认；已停止批次，不自动重发。",
                    {"behavior": kind, "cause": error.code, "details": error.details},
                ) from error
            if worker["status"] != "running":
                raise ClientError(
                    "bot_behavior_unknown", "行为会话未确认受理；未继续启动。", {"behavior": kind, "result": worker}
                )
            workers[kind] = cast(str, worker["script_id"])
            recorded[kind] = workers[kind]
            save_behavior_journal()
        else:
            name = cast(str, plugin.kind)
            key = "growth_" + name
            previous = recorded.get(key)
            current = next(
                (
                    script
                    for script in growth_observed
                    if script["id"] == previous and script["status"] == "running" and script["error"] is None
                ),
                None,
            )
            require_previous_release(key, current["id"] if current else None)
            if current:
                growth_sessions[name] = current["id"]
                continue
            worker_entry = package_root / plugin.entry
            worker_source, _ = read_strategy_entry(worker_entry)
            recorded[key] = None
            save_behavior_journal()
            try:
                worker = launch_script(
                    bridge,
                    worker_entry,
                    worker_source,
                    {},
                    package_root=package_root,
                    seconds=None,
                    wait_for_start=True,
                )
            except ClientError as error:
                raise ClientError(
                    "bot_behavior_unknown", "养成会话启动未确认；未继续启动。", {"behavior": key, "cause": error.code}
                ) from error
            if worker["status"] != "running":
                raise ClientError(
                    "bot_behavior_unknown", "养成会话未确认受理；未继续启动。", {"behavior": key, "result": worker}
                )
            growth_sessions[name] = cast(str, worker["script_id"])
            recorded[key] = growth_sessions[name]
            save_behavior_journal()
    # 公共 Bot 包在容器内的读取路径；插件入口读源用容器路径（Wine Z: 根）。
    plugin_root = str(IMAGE_BOT_ROOT)
    # context.plugins.start 由 Runtime 直接转给 StartPackage；桥会先把 CLI 的
    # 容器包根转成原生 Z: 路径（见 AgentBridge 的 packageRoot 转换），所以这里
    # 预先生成原生路径，避免插件 require 解析到错误位置。
    plugin_package_root = "Z:" + plugin_root.replace("/", "\\")
    extra_context: JsonObject = {
        "survival_session_id": survival_id,
        "behavior_sessions": workers,
        "growth_sessions": growth_sessions,
        "plugin_root": plugin_root,
        "plugin_package_root": plugin_package_root,
    }
    recorded["controller"] = None
    save_behavior_journal()
    report = launch_script(
        bridge,
        entry,
        source,
        options,
        package_root=package_root,
        seconds=seconds,
        wait_for_start=True,
        extra_context=extra_context,
    )
    if isinstance(report.get("script_id"), str):
        recorded["controller"] = report["script_id"]
        save_behavior_journal()
    report["survival_session_id"] = survival_id
    report["behavior_sessions"] = workers
    report["growth_sessions"] = growth_sessions
    report["growth_status"] = "running"
    if automatic and report["status"] != "running":
        completed = report.get("script")
        if not (
            report["status"] == "completed"
            and isinstance(completed, dict)
            and completed.get("return_reason") == "supply_handoff"
            and completed.get("control_released") is True
        ):
            raise ClientError("bot_autostart_not_running", "机器人未进入运行状态。", report)
        report["handoff"] = "supply"
    return report


def status(backend: Backend) -> JsonObject:
    stage = backend.read("stage")
    result: JsonObject = {
        "stage": stage["stage"],
        "running": stage["running"],
        "channel": stage.get("channel"),
        "character": stage.get("character"),
        "unavailable": stage.get("unavailable", []),
        "image": backend.runtime.image,
        "source_revision": backend.runtime.source_revision,
        "run_id": backend.runtime.run_id,
    }
    if stage["stage"] == "IN_GAME":
        state = backend.read("observe")
        result.update(
            character=state["character"],
            instance_id=state["instance_id"],
            native_values_valid=state["native_values_valid"],
            position=state["position"],
            map_id=state["map_id"],
            advancement=advancement(cast(JsonObject, state["character"])),
        )
    return result


def resolve_item(backend: Backend, selector: str) -> int:
    if selector.isdecimal():
        return int(selector)
    state = collect(backend, all_entities=True)
    if selector.startswith("@"):
        target = cast(JsonObject, cast(JsonObject, state["refs"]).get(selector))
        if not target or target["kind"] != "item":
            raise ClientError("stale_reference", "物品引用已失效，请重新 snapshot。", {"ref": selector})
    else:
        target = dialogs.choose(cast(list[JsonObject], state["inventory"]), selector, "name")
    return cast(int, target["item_id"])


def dispatch(backend: Backend, args: argparse.Namespace) -> JsonObject | None:
    cmd = args.command
    if cmd == "quick" and args.quick_action == "quests":
        from .quick_actions import quick_quests

        return quick_quests(backend, args.instance_id, args.character_id)
    if cmd == "quick" and args.quick_action == "quest":
        from .quick_actions import quick_quest

        return quick_quest(backend, args.instance_id, args.character_id, args.quest_id)
    if cmd == "quick" and args.quick_action == "supply":
        from .quick_supply import quick_supply

        return quick_supply(backend, args.instance_id, args.character_id)
    if cmd == "quick" and args.quick_action == "revive":
        from .quick_revive import quick_revive

        return quick_revive(backend, args.instance_id, args.character_id)
    if cmd == "quick" and args.quick_action == "idle":
        from .quick_move import quick_idle

        return quick_idle(backend, args.instance_id, args.character_id)
    if cmd == "quick" and args.quick_action == "move":
        from .quick_move import quick_move

        return quick_move(backend, args.instance_id, args.character_id, args.move_kind, args.target)
    if cmd in {"login", "character"}:
        from .first_character import execute

        if cmd == "login" and args.timeout is None:
            args.timeout = 30 if (args.accept_terms or args.gender is not None) else 0
        if cmd == "login" and (args.accept_terms or args.gender is not None):
            if args.gender is None:
                raise ClientError("usage", "GUI 登录动作必须明确指定性别。")
            with control(backend, "login"):
                return execute(backend, args)
        if cmd == "character" and args.character_action == "create":
            with control(backend, "character create"):
                return execute(backend, args)
        return execute(backend, args)
    if cmd in {
        "revive",
        "auto-ap",
        "skill-up",
        "skill-up-reconcile",
        "click",
        "talk",
        "taxi",
        "ship",
        "dialog",
        "ui",
        "equip",
        "bind",
        "shop",
        "cashshop",
        "notifications",
    } and not (
        cmd in {"dialog", "ui", "shop", "cashshop", "notifications"}
        and args.action == "read"
        or cmd == "cashshop"
        and args.action == "expand"
        and args.dry_run
        or cmd == "ui"
        and args.action == "input-status"
        or cmd == "taxi"
        and args.action == "status"
        or cmd == "ship"
        and args.action in {"status", "await"}
    ):
        from .bridge import BridgeClient

        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        if (bridge.directory / "state.json").exists():
            state = bridge.snapshot()
            script = next((item for item in state.get("scripts", []) if item["status"] == "running"), None)
            if script is not None:
                from .workflow_window import INTERACTION_ENV, require_interaction_window

                if os.environ.get(INTERACTION_ENV) and cmd in {"shop", "talk", "dialog"}:
                    require_interaction_window(state, "supply" if cmd == "shop" else "quest")
                else:
                    raise ClientError(
                        "input_busy",
                        "Lua仍在控制客户端；先显式取消对应脚本再操作窗口。",
                        {"script_id": script["id"]},
                    )
    if cmd == "cashshop":
        from . import cashshop

        if args.action == "read":
            if args.type is not None or args.count != 1 or args.dry_run:
                raise ClientError("usage", "cashshop read 不接收扩容选项。")
            return cashshop.read_cashshop(backend)
        if args.type is None:
            raise ClientError("usage", "cashshop expand 必须指定 --type。")
        return cashshop.expand(backend, args.type, args.count, args.dry_run)
    if cmd == "status":
        return status(backend)
    if cmd == "capabilities":
        from .bridge import BridgeClient
        from .observations import DOMAINS

        try:
            state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        except ClientError as error:
            if error.code not in {
                "bridge_unavailable",
                "bridge_session_unavailable",
                "stale_bridge_state",
                "bridge_session_mismatch",
            }:
                raise
            state = None
        domains = DOMAINS - {"interaction"}
        return {
            "connected": state is not None,
            "ready": state["ready"] if state is not None else False,
            "observation_domains": sorted(domains),
            "native_actions": cast(JsonObject | None, state.get("capabilities")) if state is not None else None,
        }
    if cmd == "world-map":
        from .observations import NativeObserver

        return NativeObserver(backend.root, backend.name, backend.instance).route(args.start, args.goal)
    if cmd == "doctor":
        from .resources import load_resources

        resources = load_resources(backend.root)
        available = resources.gui_client.is_dir()
        return {
            "backend": backend.name,
            "root": str(backend.root),
            "image": backend.runtime.image,
            "source_revision": backend.runtime.source_revision,
            "check": {"static_configuration_valid": available, "image_available": True, "client_started": False},
            "state": status(backend),
        }
    if cmd == "bridge":
        from .bridge import BridgeClient

        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        return cast(JsonObject, bridge.stop() if args.action == "stop" else bridge.snapshot())
    if cmd == "script":
        if args.action == "cancel":
            if args.session is None or args.file is not None:
                raise ClientError("usage", "script cancel需要--session，不接收Lua文件。")
            from .bridge import BridgeClient

            bridge = BridgeClient(backend.root, backend.name, backend.instance)
            return bridge.cancel_script(args.session, admission_control=control(backend, "script cancel"))
        if args.session is not None and args.action != "status":
            raise ClientError("usage", "--session仅用于script cancel/status。")
        if args.action == "status":
            if args.file is not None:
                raise ClientError("usage", "script status不接收脚本文件。")
            from .bridge import BridgeClient
            from .bridge import script_by_id

            bridge = BridgeClient(backend.root, backend.name, backend.instance)
            state = bridge.snapshot()
            script = state.get("script")
            if args.session is not None:
                if not re.fullmatch(r"[0-9a-fA-F]{32}", args.session):
                    raise ClientError("invalid_bridge_options", "--session须为script status中的32位脚本ID。")
                script = script_by_id(state, args.session)
                if script is None:
                    raise ClientError(
                        "script_session_mismatch", "当前原生状态没有指定脚本会话。", {"script_id": args.session}
                    )
            report: JsonObject = {
                "source": "client-native-bridge",
                "supported": "scripts" in state,
                "instance_id": state["instance_id"],
                "run_id": state["run_id"],
                "scene_generation": state.get("scene_generation"),
                "script": cast(JsonObject | None, script),
                "command": cast(JsonObject, state["command"]),
                "held_keys": state["held_keys"],
            }
            if "scripts" in state:
                report["scripts"] = cast(list[JsonObject], state["scripts"])
            if "observers" in state:
                report["observers"] = state["observers"]
            return report
        if args.file is None:
            raise ClientError("usage", "script run/start需要UTF-8 Lua文件或含main.lua的目录脚本包。")
        from .bridge import BridgeClient

        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        consumer_file = args.file
        source = cast(str, args.strategy_source)
        if args.budget_ms is not None:
            source = override_tick_budget(source, args.budget_ms)
        seconds = None if args.continuous else args.seconds
        if args.default_bot:
            with control(backend, "script start"):
                return start_default_bot(backend, bridge, source, args.strategy_options, seconds=seconds)
        package = args.script_package
        if args.package_root is not None:
            if not args.package_root.is_dir():
                raise ClientError(
                    "script_package_root_invalid",
                    "显式 --package-root 必须是容器内可读的现存目录。",
                    {"path": str(args.package_root)},
                )
            package_root = args.package_root.resolve()
        else:
            package_root = find_script_package_root(cast(Path, consumer_file))
        if package is not None and args.package_root is None:
            package_root = package.resolve()
        if package_root is None and re.search(r"\brequire\s*(?:\(\s*)?['\"]lib[./]", source):
            raise ClientError(
                "script_package_root_missing",
                "无法从脚本目录或父级识别包含 lib/ 的包根；请放入带 Lua 模块的 lib/，或显式传入 --package-root。",
                {"script_file": str(consumer_file)},
            )
        entry_file = cast(Path, package) / "main.lua" if package is not None else consumer_file
        resolved_entry = entry_file.resolve()
        workbench_bot = (WORKBENCH_SCRIPTS / "bot").resolve()
        if package_root == workbench_bot or resolved_entry.is_relative_to(workbench_bot):
            # An explicitly chosen older copy still needs the current action-slot contract.
            legacy_entry = workbench_bot / "main.lua"
            try:
                with legacy_entry.open("rb") as file:
                    header = file.readline(256).rstrip(b"\r\n")
            except OSError:
                header = b""
            if header != BOT_INPUT_CONTRACT:
                raise ClientError(
                    "bot_input_contract_mismatch",
                    "显式选择的工作台 Bot 不支持当前输入接口；请改用公共 Bot 或先迁移该副本。",
                    {"expected": "slots-v1"},
                )
        if (package_root == IMAGE_BOT_ROOT) != resolved_entry.is_relative_to(IMAGE_BOT_ROOT):
            raise ClientError(
                "script_package_root_invalid", "镜像公共 Bot 入口与依赖必须使用同一镜像包，不能与工作台脚本混用。"
            )
        return launch_script(
            bridge,
            entry_file,
            source,
            args.strategy_options,
            package_root=package_root,
            seconds=seconds,
            wait_for_start=args.action == "start",
            admission_control=control(backend, "script " + args.action),
        )
    if cmd == "notifications":
        from .notifications import read_notifications, respond

        if args.action == "read":
            if args.reference is not None or args.button is not None:
                raise ClientError("usage", "notifications read不接收气泡引用或按钮。")
            return read_notifications(backend)
        if args.reference is None or args.button is None:
            raise ClientError("usage", "notifications respond需要当前引用和--button CONTROL_ID。")
        return respond(backend, args.reference, args.button)
    if cmd == "open":
        from .profile import load_profile

        profile = load_profile(args.account)

        from .session import open_game

        opened = open_game(
            backend,
            profile=profile,
            server=args.server,
            timeout=args.timeout,
        )
        character = cast(JsonObject, opened["character"])
        opened["playable"] = cast(int, character["hp"]) > 0
        if not opened["playable"]:
            opened["next_action"] = "revive"
        queue = WORKBENCH_BOT_STATE / "queue"
        if (queue / "done").is_dir() and (queue / "rejected").is_dir():
            from .bridge import BridgeClient

            try:
                source, metadata = read_script_package(IMAGE_BOT_ROOT)
                bot = start_default_bot(
                    backend,
                    BridgeClient(backend.root, backend.name, backend.instance),
                    source,
                    parse_options(metadata, []),
                    automatic=True,
                )
            except ClientError as error:
                raise ClientError(
                    "bot_autostart_failed",
                    "角色已入图但机器人自动启动未确认：" + error.message,
                    {"client_ready": True, "cause": error.code, "details": error.details},
                ) from error
            opened["bot"] = {
                **{key: bot[key] for key in ("status", "script_id", "instance_id", "run_id", "script_file")},
                "reused": bot.get("reused", False),
                "survival_session_id": bot["survival_session_id"],
                **{key: bot[key] for key in ("behavior_sessions", "growth_sessions", "handoff") if key in bot},
            }
        return opened
    if cmd == "close":
        raise ClientError("host_lifecycle_required", "请通过宿主工作台入口 close 关闭并确认所属容器退出。")
    if cmd == "stop":
        from .bridge import BridgeClient

        return BridgeClient(backend.root, backend.name, backend.instance).stop()
    if cmd == "skill-up-reconcile":
        from .skill_up import reconcile_skill_up

        return reconcile_skill_up(backend, args.skill_id, args.request_id)
    if cmd == "skill-up":
        if args.skill_id <= 0 or args.points <= 0:
            raise ClientError("usage", "技能 ID 和点数须为正整数。")
        from .skill_up import preflight_skill_up, skill_up_once

        confirmed = []
        identity = None
        try:
            for remaining in range(args.points, 0, -1):
                if args.points == 1:
                    expected = preflight_skill_up(backend, args.skill_id, remaining)
                    if expected is None:
                        raise ClientError("skill_state_changed", "预检身份不可用。")
                    confirmed.append(skill_up_once(backend, args.skill_id, expected))
                else:
                    expected = preflight_skill_up(backend, args.skill_id, remaining, batch=True)
                    if expected is None:
                        raise ClientError("skill_state_changed", "批量预检身份不可用。")
                    if identity is None:
                        identity = expected[:3]
                    elif identity != expected[:3]:
                        raise ClientError("skill_state_changed", "批量加点期间角色或实例发生变化。")
                    confirmed.append(skill_up_once(backend, args.skill_id, expected))
                if remaining > 1 and confirmed[-1].get("fence_status") != "confirmed":
                    raise ClientError(
                        "skill_up_confirmation_pending",
                        "加点效果已确认，但原生确认门禁尚未核实；不要重发本点。",
                        {"request_id": confirmed[-1]["request_id"]},
                    )
        except ClientError as error:
            raise ClientError(error.code, error.message, {**error.details, "confirmed": confirmed}) from error
        if args.points == 1:
            return confirmed[0]
        return {"skill_id": args.skill_id, "confirmed_points": len(confirmed), "allocations": confirmed}
    if cmd == "auto-ap":
        from .auto_ap import auto_ap

        return auto_ap(backend)
    if cmd == "revive":
        from .recovery import revive

        return revive(backend)
    if cmd == "snapshot":
        return collect(backend, all_entities=args.all, debug=getattr(args, "debug", False))
    if cmd == "watch":
        report = backend.stream(
            "observe",
            ["--watch", "--seconds", str(args.seconds), "--interval", str(args.interval)],
            stdout=not getattr(args, "_batch", False),
        )
        return {"state": report} if getattr(args, "_batch", False) else None
    if cmd == "events":
        from .events import EventReader, parse_cursor

        cursor = parse_cursor(args.cursor)
        reader = EventReader(backend.root, backend.name, backend.instance)
        if args.action == "read":
            return reader.read(cursor)
        if getattr(args, "_batch", False):
            raise ClientError("usage", "events watch须独立运行，不进入动作批次。")
        for event in reader.watch(cursor, seconds=args.seconds, interval=args.interval):
            print(json.dumps(event, ensure_ascii=False, separators=(",", ":")), flush=True)
        return None
    if cmd == "inspect":
        kind = args.kind
        if kind == "character":
            if args.id is not None:
                raise ClientError("usage", "角色观察不接受 ID。")
            return backend.read("observe")
        if kind in ("item", "npc", "monster", "map"):
            identifier = args.id
            if identifier is None and kind == "map":
                identifier = backend.read("observe")["map_id"]
            if identifier is None:
                raise ClientError("usage", "资源检查需要ID。")
            return getattr(Catalog(backend.root), kind)(identifier)
        engine = "character" if kind == "skills" else kind
        values = (
            ["--type", "1", "--type", "2", "--type", "3", "--type", "4", "--type", "5", "--equipped"]
            if kind == "inventory"
            else []
        )
        if args.id is not None and kind == "quests":
            values += ["--quest-id", str(args.id)]
        return backend.read(engine, *values)
    if cmd == "talk":
        return dialogs.talk(backend, args.target)
    if cmd == "taxi":
        from . import taxi

        if args.action == "status":
            if args.policy is not None:
                raise ClientError("usage", "taxi status 不接收策略参数。")
            return taxi.status(backend)
        if args.policy is None:
            raise ClientError("usage", "taxi fixed 需要策略ID。")
        return taxi.fixed(backend, args.policy)
    if cmd == "ship":
        from . import ship

        if args.action == "status":
            if args.policy is not None:
                raise ClientError("usage", "ship status 不接收策略参数。")
            return ship.status(backend)
        if args.policy is None:
            raise ClientError("usage", f"ship {args.action} 需要策略ID。")
        if args.action == "ticket":
            return ship.ticket(backend, args.policy)
        if args.action == "board":
            return ship.board(backend, args.policy)
        return ship.await_arrival(
            backend,
            args.policy,
            seconds=args.seconds,
            control_factory=lambda: control(backend, "ship await"),
        )
    if cmd == "dialog":
        if args.action == "read":
            return backend.read("dialog")
        if args.action == "advance":
            return dialogs.advance(backend, accept=args.accept, seconds=args.seconds)
        if args.action == "select" and args.selector is None:
            raise ClientError("usage", "dialog select需要文字、索引或当前引用。")
        return dialogs.act(backend, args.action, args.selector)
    if cmd == "click":
        if args.y is not None:
            return backend.desktop(
                [{"action": "double-click" if args.double else "click", "x": int(args.target), "y": args.y}]
            )
        snapshot = collect(backend, all_entities=True)
        target = cast(JsonObject | None, cast(JsonObject, snapshot["refs"]).get(args.target))
        if target is None:
            raise ClientError("stale_reference", "引用已失效或不属于当前场景，请重新 snapshot。", {"ref": args.target})
        kind = target["kind"]
        if kind == "npcs":
            return dialogs.talk(backend, args.target)
        if kind == "choice":
            return dialogs.act(backend, "select", args.target)
        if kind == "button":
            return dialogs.act(backend, cast(str, target["action"]))
        if kind == "item":
            from . import items

            if target["inventory_type"] == 1:
                return items.equip(backend, cast(int, target["item_id"]))
            raise ClientError(
                "unsupported_capability", "GUI 物品引用只保留换装；消耗品使用已退役。", {"item_id": target["item_id"]}
            )
        raise ClientError("unsupported_click", "这个引用只用于观察；当前没有对应输入命令。", {"target": target})
    if cmd == "batch":
        raw = json.loads(args.file.read_text()) if args.file else json.load(sys.stdin)
        if not isinstance(raw, list) or not raw:
            raise ClientError("usage", 'batch需要非空JSON命令数组，例如[["status"],["snapshot"]]。')
        commands = []
        for index, words in enumerate(raw):
            if not isinstance(words, list) or not words or not all(type(v) in (str, int, float) for v in words):
                raise ClientError("usage", "每项命令须为字符串/数字参数数组。", {"index": index})
            parsed = parser().parse_args([str(v) for v in words])
            if parsed.command == "batch":
                raise ClientError("usage", "batch不支持嵌套；持续控制请使用tick脚本。", {"index": index})
            if parsed.command == "record-map":
                raise ClientError("usage", "record-map 须独立运行，不进入动作批次。", {"index": index})
            if parsed.command == "script" and parsed.action in {"run", "start", "describe"}:
                raise ClientError(
                    "usage",
                    "batch不执行需要先读文件的script动作；请独立运行script " + parsed.action + "。",
                    {"index": index},
                )
            if (
                getattr(parsed, "root", backend.root).resolve() != backend.root
                or getattr(parsed, "instance", backend.instance) != backend.instance
            ):
                raise ClientError("usage", "一批命令只控制同一客户端目录和实例。", {"index": index})
            commands.append(parsed)
        completed: list[JsonObject] = []
        for index, parsed in enumerate(commands):
            print(
                json.dumps({"event": "batch_step", "index": index, "command": parsed.command}, ensure_ascii=False),
                file=sys.stderr,
                flush=True,
            )
            parsed._batch = True
            try:
                result = dispatch(backend, parsed)
            except ClientError as error:
                raise ClientError(
                    error.code, error.message, {"index": index, "completed": completed, "cause": error.details}
                ) from error
            completed.append({"command": parsed.command, "result": concise(result) if result is not None else None})
        return {"status": "completed", "steps": completed}
    if cmd == "ui":
        if args.action == "input-status":
            from .ui import input_status

            return input_status(backend)
        return backend.read("ui")
    if cmd == "equip":
        from . import items

        return items.equip(backend, resolve_item(backend, args.item))
    if cmd in ("hotkeys", "bind"):
        from . import hotkeys

        if cmd == "hotkeys":
            return hotkeys.read_hotkeys(backend)
        return (hotkeys.bind_item if args.kind == "item" else hotkeys.bind_skill)(backend, args.id, args.key)
    if cmd == "shop":
        from . import shop

        sale_guard = (args.subject_fingerprint, args.dominator_slot, args.dominator_fingerprint)
        npc_target = (args.npc_object_id, args.npc_template_id)
        if args.action != "sell" and args.max_proceeds is not None:
            raise ClientError("usage", "成交金额上限只适用于 shop sell。")
        if args.action != "sell" and any(value is not None for value in sale_guard):
            raise ClientError("usage", "装备出售身份门禁只适用于 shop sell。")
        if args.action != "open" and any(value is not None for value in npc_target):
            raise ClientError("usage", "NPC 原生身份只适用于 shop open。")
        if args.action == "read":
            return shop.read_shop(backend)
        if args.action == "open":
            if (
                any(value is None for value in npc_target)
                or args.item is not None
                or args.count != 1
                or args.slot is not None
            ):
                raise ClientError("usage", "shop open 必须同时指定 --npc-object-id 与 --npc-template-id。")
            return shop.open_shop(backend, args.npc_object_id, args.npc_template_id)
        if args.action == "close":
            return shop.close_shop(backend)
        if args.item is None:
            raise ClientError("usage", "shop buy/sell需要物品ID。")
        return (
            shop.buy(backend, args.item, args.count)
            if args.action == "buy"
            else shop.sell(
                backend,
                args.item,
                args.count,
                slot=args.slot,
                max_proceeds=args.max_proceeds,
                subject_fingerprint=args.subject_fingerprint,
                dominator_slot=args.dominator_slot,
                dominator_fingerprint=args.dominator_fingerprint,
            )
        )
    if cmd == "screenshot":
        name = args.name or datetime.now(timezone.utc).strftime("shot-%Y%m%dT%H%M%S-") + str(os.getpid())
        return backend.read("desktop", "screenshot", name, "--game-crop")
    if cmd == "record":
        report = backend.read("record", args.name, "--seconds", str(args.seconds), "--fps", str(args.fps))
        if report["status"] != "completed":
            raise ClientError("record_incomplete", "画面录制未完整结束，保留已有帧与失败记录。", report)
        return report
    if cmd == "record-map":
        from .map_recording import record_map

        report = record_map(backend, args.name, seconds=args.seconds, interval_ms=args.interval_ms)
        if report["status"] != "completed":
            raise ClientError("record_map_incomplete", "旁观录制已提前结束，保留已有数据与停止原因。", report)
        return report
    raise ClientError("unknown_command", "未知命令。")


def concise(result: JsonObject) -> JsonObject:
    result = dict(result)
    stage = result.get("stage")
    if isinstance(stage, dict):
        result["stage"] = stage["stage"]
    dialog = result.get("dialog")
    if isinstance(dialog, dict) and "dialog_type" in dialog:
        result["dialog"] = {
            "open": dialog["dialog_open"],
            "npc_id": dialog["npc_id"],
            "type": dialog["dialog_type"],
            "lines": dialog["lines"],
            "choices": [{"id": x["link_id"], "text": x["text"]} for x in cast(list[JsonObject], dialog["choices"])],
            "buttons": [
                dialogs.BUTTONS.get(cast(int, x["control_id"]), str(x["control_id"]))
                for x in cast(list[JsonObject], dialog["buttons"])
            ],
        }
    state = result.get("state")
    if isinstance(state, dict) and "character" in state:
        result["state"] = {
            k: state[k] for k in ("map_id", "position", "character", "observed_at", "observed_at_ms") if k in state
        }
    target = result.get("target")
    if isinstance(target, dict) and "link_id" in target:
        result["target"] = {"id": target["link_id"], "text": target["text"]}
    if "refs" in result:
        del result["refs"]
    return result


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    json_output = "--json" in arguments
    try:
        args, unrecognized = parser().parse_known_args(arguments)
        args.strategy_metadata = None
        args.strategy_source = None
        args.strategy_options = {}
        args.script_package = None
        if args.command == "script":
            args.default_bot = args.action == "start" and args.file is None
            if args.default_bot:
                if args.package_root is not None:
                    raise ClientError("usage", "覆盖模块根目录时，请显式选择脚本路径。")
                args.file = IMAGE_BOT_ROOT
                if args.seconds is None:
                    args.continuous = True
            if args.seconds is None:
                args.seconds = 30
            if args.budget_ms is not None:
                try:
                    parse_script_execution("-- @tick.budget_ms " + args.budget_ms)
                except ClientError as error:
                    raise ClientError("invalid_bridge_options", "--budget-ms 须为正有限十进制毫秒数。") from error
            if args.action not in {"run", "start"} and (args.budget_ms is not None or args.package_root is not None):
                raise ClientError("usage", "--budget-ms 与 --package-root 仅用于script run/start。")
        if args.command == "script" and args.action in {"run", "start", "describe"} and args.file is not None:
            if args.default_bot or args.file.is_dir():
                args.script_package = args.file
                args.strategy_source, args.strategy_metadata = read_script_package(args.file)
            else:
                args.strategy_source, args.strategy_metadata = read_strategy_file(args.file)
            if args.action in {"run", "start"}:
                args.strategy_options = parse_options(args.strategy_metadata, unrecognized)
                unrecognized = []
        if args.command == "script" and args.action in {"run", "start", "describe"} and args.file is None:
            raise ClientError("usage", "script " + args.action + " 需要UTF-8 Lua文件或目录脚本包。")
        if unrecognized:
            raise ClientError("usage", "unrecognized arguments: " + " ".join(unrecognized))
        if args.command == "script" and args.action == "describe":
            if args.session is not None or args.continuous or args.seconds != 30:
                raise ClientError("usage", "script describe只接收Lua文件和通用选择选项。")
            entry = (
                cast(Path, args.script_package) / "main.lua"
                if args.script_package is not None
                else cast(Path, args.file)
            )
            data = describe_strategy(entry, args.strategy_metadata, package_root=args.script_package)
            print(
                json.dumps(
                    {
                        "ok": True,
                        "command": "script",
                        "backend": "beidou",
                        "instance": getattr(args, "instance", os.environ.get("MAPLE_INSTANCE", "default")),
                        "data": data,
                    },
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
            )
            return 0
        backend = Backend(
            getattr(args, "root", Path(os.environ.get("CLIENT_ROOT", "/work"))),
            os.environ.get("MAPLE_BACKEND", "beidou"),
            getattr(args, "instance", os.environ.get("MAPLE_INSTANCE", "default")),
        )
        readonly = (
            args.command
            in (
                "status",
                "login",
                "character",
                "capabilities",
                "world-map",
                "doctor",
                "snapshot",
                "watch",
                "events",
                "inspect",
                "screenshot",
                "record",
                "record-map",
                "hotkeys",
            )
            or (args.command == "bridge" and args.action == "status")
            or (args.command == "script" and args.action in {"status", "describe"})
            or (args.command == "notifications" and args.action == "read")
            or (args.command == "dialog" and args.action == "read")
            or (args.command == "taxi" and args.action == "status")
            or (args.command == "ship" and args.action in {"status", "await"})
            or (args.command == "ui" and args.action in {"read", "input-status"})
            or (args.command == "shop" and args.action == "read")
            or (args.command == "cashshop" and (args.action == "read" or args.dry_run))
        )
        if args.command == "close":
            result = dispatch(backend, args)
        elif (
            args.command in {"quick", "record-map"}
            or args.command == "script"
            and not readonly
            or args.command == "events"
            and args.action == "watch"
        ):
            # Let bounded watches and long-running workflows handle graceful termination.
            previous_handler = signal.signal(signal.SIGTERM, signal.default_int_handler)
            try:
                result = dispatch(backend, args)
            finally:
                signal.signal(signal.SIGTERM, previous_handler)
        elif readonly:
            result = dispatch(backend, args)
        else:
            with control(backend, args.command):
                result = dispatch(backend, args)
        if result is not None:
            if args.command == "snapshot" and not json_output:
                print(format_snapshot(result, interactive_only=args.interactive))
            else:
                data = result if getattr(args, "debug", False) or args.command in ("inspect", "ui") else concise(result)
                print(
                    json.dumps(
                        {
                            "ok": True,
                            "command": args.command,
                            "backend": backend.name,
                            "instance": backend.instance,
                            "data": data,
                        },
                        ensure_ascii=False,
                        separators=(",", ":"),
                    )
                )
        return 0
    except ClientError as error:
        print(
            json.dumps(
                {"ok": False, "error": {"code": error.code, "message": error.message, "details": error.details}},
                ensure_ascii=False,
            ),
            file=sys.stdout if json_output else sys.stderr,
        )
        return 2
    except json.JSONDecodeError as error:
        print(
            json.dumps({"ok": False, "error": {"code": "invalid_json", "message": error.msg}}, ensure_ascii=False),
            file=sys.stdout if json_output else sys.stderr,
        )
        return 2
    except KeyboardInterrupt:
        print(
            json.dumps(
                {"ok": False, "error": {"code": "interrupted", "message": "操作已中断，请 snapshot 确认当前场景。"}},
                ensure_ascii=False,
            ),
            file=sys.stdout if json_output else sys.stderr,
        )
        return 130
