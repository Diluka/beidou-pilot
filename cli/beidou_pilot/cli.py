"""单一客户端入口，原生桥承接已验证的游戏动作。"""

import argparse
from contextlib import AbstractContextManager, contextmanager
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import sys
import time
from typing import TYPE_CHECKING, Iterator, cast

from .backend import Backend, ClientError, JsonObject
from .bot_package import (
    AGENT_SESSIONS,
    BEHAVIOR_WORKERS,
    GROWTH_WORKERS,
    IMAGE_BOT_ROOT,
    LEGACY_MAIN_MARKERS,
    agent_executor_kind,
    behavior_worker,
    default_bot_entry,
    is_agent_executor,
    is_growth_script,
    is_survival_script,
    legacy_bot_entry,
)
from .catalog import Catalog
from .control_lease import maintenance_supported, require_control_lease_owner, require_maintenance
from . import dialogs
from .quick_rewards import TIERS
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


def positive_integer(text: str) -> int:
    if not text.isascii() or not text.isdecimal() or (value := int(text)) <= 0:
        raise argparse.ArgumentTypeError("须为正整数。")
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
    q = command("cashshop", "现金商城观察、原生进出与已校验的点击购买", allow_abbrev=False)
    q.add_argument("action", choices=["read", "open", "close", "expand", "buy"])
    q.add_argument("--type", choices=["equip", "use", "setup", "etc"])
    q.add_argument("--sn", type=int, help="商品 SN（可在当前页商城观察或服务端资料中查到）")
    q.add_argument("--item", type=int, help="商品 ItemId，按本客户端商品资料解析候选 SN")
    q.add_argument("--dry-run", action="store_true")
    q.add_argument("--keep-open", action="store_true", help="购买成功后不点击 EXIT 退出商城")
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
    q.add_argument("--legacy", action="store_true", help="默认 Bot 启动时使用旧 main.lua（过渡期手动入口）")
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
    for name in ("quests", "quest", "supply", "revive", "idle", "move", "targets", "combat", "hunt"):
        action = actions.add_parser(name, parents=[common], allow_abbrev=False)
        if name == "quest":
            action.add_argument("quest_id")
        if name == "move":
            action.add_argument("move_kind", choices=["map", "npc", "point", "platform", "player", "portal"])
            action.add_argument("target")
            action.add_argument(
                "--avoid-damage", action="store_true", help="尽量少受伤：仅在行进前方顺势攻击，无法出手时继续赶路"
            )
            action.add_argument("--skill-id", type=int, help="顺路清怪使用的单体技能 ID，默认自动选择")
            action.add_argument("--proximity-range", type=int, help="顺路清怪的代理射程（开发服无武器几何时使用）")
        if name in ("combat", "hunt"):
            action.add_argument("--mob-ids", help="主攻怪物模板 ID，最多 32 个，英文逗号分隔；省略则不限类型")
            action.add_argument("--target-map-id", type=int, help="核对选择主攻类型时的地图 ID，换图后不提交")
        if name == "hunt":
            action.add_argument("--skill-id", type=int, help="单体技能 ID；只指定这一项时仅用单体技能")
            action.add_argument(
                "--area-skill-id", type=int, help="群体技能 ID；只指定这一项时仅用群体技能，两项都省略则自动选择"
            )
            action.add_argument(
                "--hp-floor", type=float, default=0.3, help="停止狩猎的 HP 比例下限（0 至 1，默认 0.3）"
            )
            action.add_argument("--no-avoid-damage", action="store_true", help="关闭转场途中的沿途防御")
        if name == "combat":
            action.add_argument(
                "--mode", choices=["area_continuous", "area_single", "objects"], default="area_continuous"
            )
            action.add_argument("--half-width", type=int, default=200)
            action.add_argument("--half-height", type=int, default=120)
            action.add_argument("--object-ids", help="objects 模式的逗号分隔 object_id")
            action.add_argument("--skill-id", type=int, help="只用指定的已学单体技能，默认自动选择")
            action.add_argument("--proximity-range", type=int, help="代理射程（开发服无武器几何时使用）")
            action.add_argument("--hp-floor", type=float, help="HP 比例下限（0 至 1），达到或低于时停止战斗")
        if name in ("quest", "quests", "supply", "revive"):
            action.add_argument("--instance-id", required=True)
            action.add_argument("--character-id", type=int, required=True)
    party = actions.add_parser("party", parents=[common], allow_abbrev=False, help="查看队伍、邀请同图玩家、退出或解散")
    party.set_defaults(scene_generation=None, party_generation=None, target_id=0)
    operations = party.add_subparsers(dest="party_action", required=True, parser_class=Parser)
    for name in ("list", "invite", "leave", "disband"):
        operation = operations.add_parser(name, parents=[common], allow_abbrev=False)
        operation.add_argument("--instance-id", required=True)
        operation.add_argument("--character-id", type=positive_integer, required=True)
        if name != "list":
            operation.add_argument("--scene-generation", type=positive_integer, required=True)
            operation.add_argument("--party-generation", type=positive_integer, required=True)
        if name == "invite":
            operation.add_argument("--target-id", type=positive_integer, required=True)
    actions.add_parser("center", parents=[common], allow_abbrev=False)
    advance = actions.add_parser("advance", parents=[common], allow_abbrev=False, help="通过脚本中心快速转职一次")
    advance.add_argument("--job", required=True, type=int, help="当前转职页的目标职业 ID")
    advance.add_argument("--request-id", help="32 位小写十六进制请求 ID，同一请求不重复转职")
    claim = actions.add_parser("claim", parents=[common], allow_abbrev=False, help="领取新人福利、每日签到或在线奖励")
    claim.add_argument("reward", choices=["newbie", "daily", "online"])
    claim.add_argument("--tier", type=int, choices=TIERS, help="在线奖励档位（分钟），仅 online 必填")
    claim.add_argument("--request-id", help="32 位小写十六进制请求 ID，同一请求不重复领取")
    teleport = actions.add_parser("teleport", parents=[common], allow_abbrev=False, help="查询或执行超级传送")
    transfers = teleport.add_subparsers(dest="transfer", required=True, parser_class=Parser)
    plan = transfers.add_parser("plan", parents=[common], allow_abbrev=False, help="只读查询落点与余程")
    plan.add_argument("--to", type=map_number, required=True)
    apply = transfers.add_parser("apply", parents=[common], allow_abbrev=False, help="传送到指定菜单落点")
    apply.add_argument("--destination", type=map_number, required=True)
    apply.add_argument("--request-id", help="32 位小写十六进制请求 ID，同一请求不重复传送")
    choose_action = actions.add_parser("choose", parents=[common], allow_abbrev=False)
    choose_action.add_argument("selector", help="当前脚本中心页面的选项文字、编号或引用")
    click_action = actions.add_parser("click", parents=[common], allow_abbrev=False)
    click_action.add_argument("selector", help="当前脚本中心页面的选项文字、编号或引用")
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
        choices=["read", "select", "next", "confirm", "yes", "no", "back", "end", "advance", "dismiss-notice"],
    )
    q.add_argument("selector", nargs="?")
    q.add_argument("--npc-id", type=int, help="dismiss-notice 仅供主控交接时核实任务说明页")
    q.add_argument("--accept", action="store_true", help="advance遇Yes/No时明确接受")
    q.add_argument("--seconds", type=float)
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
    q = command("pet", "通过原版客户端核对、激活或照料宠物")
    q.add_argument(
        "action",
        choices=[
            "check",
            "summon",
            "login-check",
            "offers",
            "login-offers",
            "buy",
            "buy-set",
            "login-buy-set",
            "wear",
            "wear-set",
            "feed",
            "hp",
            "mp",
        ],
    )
    q.add_argument("item", type=int, nargs="?")
    q.add_argument("--manifest", help="主控选定的宠物整套清单，仅供受控交接")
    q.add_argument("--origin", type=int, nargs=3, metavar=("X", "Y", "HP"), help="穿戴交接时的角色落点和生命值")
    for name in ("slot", "sn", "price", "credit", "pet-id", "pet-instance", "fullness", "before", "previous"):
        q.add_argument("--" + name, type=int)
    command("hotkeys", "读取客户端当前键位及快捷栏映射")
    q = command("bind", "正常拖动技能或物品到指定快捷键，并核对映射")
    q.add_argument("kind", choices=["item", "skill"])
    q.add_argument("id", type=int)
    q.add_argument("key")
    q = command("shop", "读取当前普通商店，并执行原生开关与已指定的买卖")
    q.add_argument(
        "action", choices=["read", "open", "buy", "sell", "close", "recharge", "buy-group"], default="read", nargs="?"
    )
    q.add_argument("item", nargs="?", type=int)
    q.add_argument("--count", type=int, default=1)
    q.add_argument("--slot", type=int)
    q.add_argument("--max-proceeds", type=int, help="sell 成交总收入上限（正整数，最大 uint32）")
    q.add_argument("--npc-object-id", type=int)
    q.add_argument("--npc-template-id", type=int)
    q.add_argument("--expect-npc", type=int, help="核对商店 NPC 模板；sell 同时要求整槽出售和金额上限")
    q.add_argument("--expect-unit-price", type=int, help="buy 交接时核对已选单价")
    q.add_argument("--destination-slot", type=int, help="定向购装的身上负槽位")
    q.add_argument("--current-fingerprint", help="定向购装时该槽现穿装备的指纹")
    q.add_argument("--mesos-reserve", type=int, help="定向购装后至少保留的金币数（可为 0）")
    q.add_argument("--include-recharges", action="store_true", help="read 计算当前角色的整组充值费用")
    q.add_argument("--quantity-before", type=int, help="原槽剩余数量，允许空组")
    q.add_argument("--capacity", type=int, help="本组充满后的预期数量")
    q.add_argument("--cost", type=int, help="单组充值或新购的预期总价")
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
    entry = default_bot_entry(package) if package == IMAGE_BOT_ROOT else package / "main.lua"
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
    )
    return {**report, "script_file": str(entry), "policy_entry": "main(context)"}


HOSTED_SESSION_WAIT_SECONDS = 5.0
HOSTED_SESSION_POLL_SECONDS = 0.1
HOSTED_SESSION_KEYS = ("survival", *BEHAVIOR_WORKERS, *GROWTH_WORKERS)


def _growth_worker(script: JsonObject, package_root: Path) -> str | None:
    """区分三个成长会话：它们的模块集合相同，按 tick 返回值里的 worker 字段识别。"""
    if not is_growth_script(script, package_root):
        return None
    value = script.get("return_value")
    if isinstance(value, dict) and value.get("worker") in GROWTH_WORKERS:
        return cast(str, value["worker"])
    return None


def _hosted_session_ids(scripts: list[JsonObject], package_root: Path) -> dict[str, str]:
    """从 Runtime 会话状态发现插件主机启动的业务会话。

    会话 id 是原生取消协议要求的 32 位十六进制，不携带清单标识；CLI 只按镜像包
    模块标记识别 survival/behavior 与成长会话的 worker 字段，不读取插件清单
    （清单由主控插件主机解析并负责启动与监督）。
    """
    found: dict[str, str] = {}
    for script in scripts:
        session_id = script.get("id")
        if not isinstance(session_id, str) or script.get("status") != "running":
            continue
        if script.get("error") is not None:
            continue
        if is_survival_script(script, package_root):
            found.setdefault("survival", session_id)
            continue
        kind = behavior_worker(script, package_root)
        if kind is not None:
            found.setdefault(kind, session_id)
            continue
        worker = _growth_worker(script, package_root)
        if worker is not None:
            found.setdefault(worker, session_id)
    return found


def _hosted_session_report(found: dict[str, str]) -> JsonObject:
    return {
        "survival_session_id": found.get("survival"),
        "behavior_sessions": {kind: found[kind] for kind in BEHAVIOR_WORKERS if kind in found},
        "growth_sessions": {kind: found[kind] for kind in GROWTH_WORKERS if kind in found},
    }


def _await_hosted_sessions(
    bridge: "BridgeClient",
    scripts: list[JsonObject],
    *,
    seconds: float = HOSTED_SESSION_WAIT_SECONDS,
    package_root: Path = IMAGE_BOT_ROOT,
) -> JsonObject:
    """等待插件主机拉起默认的 8 个业务会话；到点按已发现的模块标记回填，不报清单错误。"""
    expected = set(HOSTED_SESSION_KEYS)
    deadline = time.monotonic() + seconds
    found = _hosted_session_ids(scripts, package_root)
    while not expected.issubset(found) and time.monotonic() < deadline:
        time.sleep(HOSTED_SESSION_POLL_SECONDS)
        found = _hosted_session_ids(bridge.snapshot().get("scripts", []), package_root)
    return _hosted_session_report(found)


AGENT_SESSION_WAIT_SECONDS = 10.0
AGENT_SESSION_POLL_SECONDS = 0.1


def _agent_session_ids(scripts: list[JsonObject], package_root: Path) -> JsonObject:
    found: JsonObject = {}
    for script in scripts:
        if script.get("status") != "running" or script.get("error") is not None:
            continue
        kind = agent_executor_kind(script, package_root)
        if kind is not None:
            found.setdefault(kind, script.get("id"))
    return found


def _await_agent_sessions(
    bridge: "BridgeClient", scripts: list[JsonObject], *, controller_id: str, package_root: Path = IMAGE_BOT_ROOT
) -> JsonObject:
    expected = set(AGENT_SESSIONS)
    found = _agent_session_ids(scripts, package_root)
    deadline = time.monotonic() + AGENT_SESSION_WAIT_SECONDS
    while not expected.issubset(found) and time.monotonic() < deadline:
        controller = next((item for item in scripts if item.get("id") == controller_id), None)
        if controller:
            if controller.get("status") == "failed":
                raise _agent_start_error(controller)
            if controller.get("return_reason") == "agent_handoff" and controller.get("control_released") is True:
                return {"agent_sessions": found, "handoff": "agent"}
            if controller.get("return_reason") in ("advance_handoff", "reward_handoff"):
                return {"agent_sessions": found, "handoff": str(controller["return_reason"]).removesuffix("_handoff")}
            value = controller.get("return_value")
            if isinstance(value, dict) and "profession" in value:
                return {"agent_sessions": found, "profession": value["profession"]}
            if isinstance(value, dict) and isinstance(value.get("rewards"), dict):
                return {"agent_sessions": found, "rewards": value["rewards"]}
        time.sleep(AGENT_SESSION_POLL_SECONDS)
        # 已受理的主控可能立即复活换图。只重读状态，不能重发 start。
        try:
            scripts = bridge.snapshot().get("scripts", [])
        except ClientError as error:
            if error.code != "stale_bridge_state" or time.monotonic() >= deadline:
                raise
            continue
        found = _agent_session_ids(scripts, package_root)
    return {"agent_sessions": found}


def _agent_start_error(script: JsonObject) -> ClientError:
    reason = script.get("return_reason") or script.get("error")
    return ClientError(
        "bot_start_failed",
        f"新版 Bot 启动失败：{reason}。请核对 /work/bot/config.conf 的唯一冒险家四转目标 target_job 和当前职业。",
        {"reason": reason, "script_id": script.get("id")},
    )


def _bot_context(seconds: float | None, *, legacy: bool = False) -> JsonObject:
    # 显式路径与默认入口必须使用同一个原生插件包根，否则执行体以单文件启动，无法加载 lib.*。
    root = IMAGE_BOT_ROOT
    if legacy and (root / "legacy" / "plugins.conf").is_file():
        root = root / "legacy"
    extra: JsonObject = {"plugin_root": str(root), "plugin_package_root": "Z:" + str(IMAGE_BOT_ROOT).replace("/", "\\")}
    if seconds is not None:
        if not 0.001 <= seconds <= 0xFFFFFFFF / 1000:
            raise ClientError("invalid_bridge_options", "脚本时限须为正数且不超过4294967.295秒；持续执行使用None。")
        if not legacy:
            extra["bot_deadline_ms"] = int((time.time() + seconds) * 1000)
    return extra


def start_default_bot(
    backend: Backend,
    bridge: "BridgeClient",
    source: str,
    options: JsonObject,
    *,
    seconds: float | None = None,
    automatic: bool = False,
    legacy: bool = False,
) -> JsonObject:
    """启动镜像公共机器人包：CLI 只启动主控会话。

    业务会话由主控插件主机按镜像清单启动与监督，CLI 只按模块标记从 Runtime 会话
    状态发现并回填返回字段，不解析清单、不校验期望集合。
    """
    package_root = IMAGE_BOT_ROOT
    # 旧镜像没有 agent_main.lua 时保持旧默认；新镜像有则默认新执行框架。
    use_legacy = legacy or not (package_root / "agent_main.lua").is_file()
    extra = _bot_context(seconds, legacy=use_legacy)
    try:
        state = bridge.snapshot()
    except ClientError as error:
        error.details["script_submitted"] = False
        raise
    entry = legacy_bot_entry(package_root) if use_legacy else default_bot_entry(package_root)
    scripts = state.get("scripts", [])
    markers = LEGACY_MAIN_MARKERS if use_legacy else ("lib.agent.manager",)
    bots = [
        (index, script)
        for index, script in enumerate(scripts)
        if script.get("status") == "running"
        and script.get("error") is None
        and script.get("module_root", "").replace("\\", "/").removeprefix("Z:") == package_root.as_posix()
        and any(module["name"] in markers for module in script.get("modules", []))
        and behavior_worker(script, package_root) is None
    ]
    if len(bots) > 1:
        raise ClientError("input_busy", "动态主控数量冲突；请先检查 script status。")
    if bots:
        hosted = (
            _await_hosted_sessions(bridge, scripts, package_root=package_root)
            if use_legacy
            else _await_agent_sessions(bridge, scripts, controller_id=bots[0][1]["id"], package_root=package_root)
        )
        return {
            "status": "running",
            "reused": True,
            "instance_id": state["instance_id"],
            "run_id": state["run_id"],
            "script_id": bots[0][1]["id"],
            "script_file": str(entry),
            "script": cast(JsonObject, bots[0][1]),
            **hosted,
        }
    orphans = [
        script
        for script in scripts
        if script.get("status") == "running"
        and script.get("module_root", "").replace("\\", "/").removeprefix("Z:") == package_root.as_posix()
        and (
            behavior_worker(script, package_root) is not None
            or is_growth_script(script, package_root)
            or is_survival_script(script, package_root)
            or is_agent_executor(script, package_root)
        )
    ]
    if orphans:
        raise ClientError(
            "bot_orphan_sessions",
            "发现主控之外仍在运行的机器人会话；请先停止机器人再启动。",
            {"sessions": [script.get("id") for script in orphans]},
        )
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
    if not use_legacy and maintenance_supported():
        from . import condition_catalog, supply_catalog
        from .control_lease import TOKEN_ENV, require_workflow_character

        # 只有无限期运行的主控才可交还控制权后续启，不能把有限脚本延长为常驻。
        extra["agent_maintenance"] = seconds is None
        extra["agent_login"] = automatic
        catalog_path = backend.runtime.run_dir / "agent-supply.tsv"
        try:
            catalog_error = supply_catalog.prepare(backend, catalog_path)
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
            condition_catalog.prepare(backend, condition_path, (state.get("character") or {}).get("job"))
        except ClientError as error:
            if error.code != "condition_catalog_unavailable":
                raise
            extra["condition_error"] = error.code
        else:
            extra["condition_catalog"] = str(condition_path)
        resume = os.environ.get("BEIDOU_AGENT_RESUME")
        if resume:
            payload = json.loads(resume)
            if not isinstance(payload, dict) or not os.environ.get(TOKEN_ENV) or seconds is not None:
                raise ClientError("agent_resume_invalid", "仅接受同一角色的补给交接。")
            require_workflow_character(payload.get("character_id"))
            if not state["character"] or state["character"]["id"] != payload.get("character_id"):
                raise ClientError("agent_resume_invalid", "续启角色与原主控不符。")
            extra["agent_resume"] = payload
    if not use_legacy:
        if resume := os.environ.get("BEIDOU_ADVANCE_RESUME"):
            extra["advance_resume"] = json.loads(resume)
        if resume := os.environ.get("BEIDOU_REWARD_RESUME"):
            extra["reward_resume"] = json.loads(resume)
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
        )
    except ClientError as error:
        script = error.details.get("script")
        if (
            not use_legacy
            and error.code == "bridge_script_error"
            and isinstance(script, dict)
            and script.get("return_reason")
        ):
            failure = _agent_start_error(script)
            failure.details["script_submitted"] = True
            raise failure from error
        raise
    if report.get("status") == "running":
        if use_legacy:
            report.update(
                _await_hosted_sessions(bridge, bridge.snapshot().get("scripts", []), package_root=package_root)
            )
            report["growth_status"] = "running"
        else:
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
            if completed.get("return_reason") in ("advance_handoff", "supply_handoff", "reward_handoff"):
                report["handoff"] = str(completed["return_reason"]).removesuffix("_handoff")
            elif completed.get("return_reason") == "agent_handoff" and extra.get("agent_maintenance"):
                report["handoff"] = "agent"
    if automatic and report["status"] != "running" and not report.get("handoff"):
        raise ClientError("bot_autostart_not_running", "机器人未进入运行状态。", report)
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
    if cmd == "quick" and args.quick_action == "party":
        from .quick_party import quick_party

        return quick_party(
            backend,
            args.instance_id,
            args.character_id,
            args.party_action,
            scene_generation=args.scene_generation,
            party_generation=args.party_generation,
            target_id=args.target_id,
        )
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

        return quick_idle(backend)
    if cmd == "quick" and args.quick_action == "move":
        from .quick_move import quick_move

        return quick_move(
            backend,
            args.move_kind,
            args.target,
            avoid_damage=args.avoid_damage,
            skill_id=args.skill_id,
            proximity_range=args.proximity_range,
        )
    if cmd == "quick" and args.quick_action == "hunt":
        from .quick_hunt import quick_hunt

        return quick_hunt(
            backend,
            mob_ids=args.mob_ids,
            target_map_id=args.target_map_id,
            skill_id=args.skill_id,
            area_skill_id=args.area_skill_id,
            hp_floor=args.hp_floor,
            avoid_damage=not args.no_avoid_damage,
        )
    if cmd == "quick" and args.quick_action == "combat":
        from .quick_combat import quick_combat

        return quick_combat(
            backend,
            mode=args.mode,
            half_width=args.half_width,
            half_height=args.half_height,
            object_ids=args.object_ids,
            mob_ids=args.mob_ids,
            target_map_id=args.target_map_id,
            skill_id=args.skill_id,
            proximity_range=args.proximity_range,
            hp_floor=args.hp_floor,
        )
    if cmd == "quick" and args.quick_action == "targets":
        from .quick_move import quick_targets

        return quick_targets(backend)
    if cmd == "quick" and args.quick_action == "teleport" and args.transfer == "plan":
        from .observations import NativeObserver
        from .teleport_catalog import destination_for, teleport_plan

        if destination_for(args.to) is not None:
            return teleport_plan(args.to)
        return teleport_plan(args.to, NativeObserver(backend.root, backend.name, backend.instance).route)
    if cmd == "quick" and args.quick_action in {"center", "choose", "click", "claim", "teleport", "advance"}:
        from . import script_center

        if args.quick_action == "claim" and (args.reward == "online") != (args.tier is not None):
            raise ClientError("usage", "仅 quick claim online 需要且必须指定 --tier 分钟。")
        # 一次服务可跨多页，单步菜单操作也必须使用同一输入锁。
        with control(backend, f"quick {args.quick_action}"):
            if args.quick_action == "center":
                return script_center.open_center(backend)
            if args.quick_action == "choose":
                return script_center.choose(backend, args.selector)
            if args.quick_action == "click":
                return script_center.click(backend, args.selector)
            from .quick_service import advance_job, claim_newbie, teleport_apply

            if args.quick_action == "advance":
                return advance_job(backend, job=args.job, request_id=args.request_id)
            if args.quick_action == "claim":
                from .quick_rewards import claim_daily, claim_online

                if args.reward == "daily":
                    return claim_daily(backend, request_id=args.request_id)
                if args.reward == "online":
                    return claim_online(backend, tier=args.tier, request_id=args.request_id)
                return claim_newbie(backend, request_id=args.request_id)
            return teleport_apply(backend, destination=args.destination, request_id=args.request_id)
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
        "pet",
        "bind",
        "shop",
        "cashshop",
        "notifications",
    } and not (
        cmd in {"dialog", "ui", "shop", "cashshop", "notifications"}
        and args.action == "read"
        or cmd == "cashshop"
        and args.action in {"expand", "buy"}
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
            if args.type is not None or args.sn is not None or args.item is not None or args.dry_run:
                raise ClientError("usage", "cashshop read 不接收购买或类型选项。")
            return cashshop.read_cashshop(backend)
        if args.action == "open":
            if args.type is not None or args.sn is not None or args.item is not None:
                raise ClientError("usage", "cashshop open 不接收购买选项。")
            return cashshop.open_shop(backend)
        if args.action == "close":
            if args.type is not None or args.sn is not None or args.item is not None:
                raise ClientError("usage", "cashshop close 不接收购买选项。")
            return cashshop.close_shop(backend)
        if args.sn is not None and args.item is not None:
            raise ClientError("usage", "--sn 与 --item 只能指定一项。")
        if args.dry_run and args.keep_open:
            raise ClientError("usage", "cashshop --dry-run 不接收 --keep-open。")
        if args.action == "expand":
            if args.type is None or args.sn is not None or args.item is not None:
                raise ClientError("usage", "cashshop expand 必须且只能指定 --type。")
            return cashshop.expand(backend, args.type, dry_run=args.dry_run, keep_open=args.keep_open)
        if args.type is not None:
            raise ClientError("usage", "cashshop buy 不接收 --type。")
        return cashshop.buy(backend, sn=args.sn, item=args.item, dry_run=args.dry_run, keep_open=args.keep_open)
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
                return start_default_bot(
                    backend, bridge, source, args.strategy_options, seconds=seconds, legacy=args.legacy
                )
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
            extra_context=_bot_context(seconds) if resolved_entry == IMAGE_BOT_ROOT / "agent_main.lua" else None,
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
                "survival_session_id": bot.get("survival_session_id"),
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
        if args.action == "dismiss-notice":
            if args.selector is not None or args.accept or args.seconds is not None:
                raise ClientError("agent_notice_rejected", "结束任务说明页只接受 --npc-id 9000066。")
            return dialogs.dismiss_notice(backend, args.npc_id)
        if args.npc_id is not None:
            raise ClientError("usage", "--npc-id 仅用于 dialog dismiss-notice。")
        if args.action == "read":
            return backend.read("dialog")
        if args.action == "advance":
            return dialogs.advance(backend, accept=args.accept, seconds=20 if args.seconds is None else args.seconds)
        if args.action == "select" and args.selector is None:
            raise ClientError("usage", "dialog select需要文字、索引或当前引用。")
        return dialogs.act(backend, args.action, args.selector)
    if cmd == "click":
        if args.y is not None:
            from . import win32_input

            if args.double:
                win32_input.click_root(backend, int(args.target), args.y)
                time.sleep(0.12)
            return win32_input.click_root(backend, int(args.target), args.y)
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
    if cmd == "pet":
        from .pet import inspect_pet, check_login_guide
        from .control_lease import TOKEN_ENV

        provided = {
            name: getattr(args, name)
            for name in (
                "item",
                "slot",
                "sn",
                "price",
                "credit",
                "pet_id",
                "pet_instance",
                "fullness",
                "before",
                "previous",
                "manifest",
                "origin",
            )
            if getattr(args, name) is not None
        }
        required = {
            "offers": set(),
            "login-offers": set(),
            "buy-set": {"manifest"},
            "login-buy-set": {"manifest"},
            "buy": {"item", "sn", "price", "credit", "pet_id"},
            "wear": {"item", "slot", "pet_id", "pet_instance"},
            "wear-set": {"manifest", "pet_id", "pet_instance", "origin"},
            "feed": {"item", "slot", "pet_id", "pet_instance", "fullness", "before"},
            "hp": {"item", "slot", "pet_id", "pet_instance", "previous"},
            "mp": {"item", "slot", "pet_id", "pet_instance", "previous"},
        }
        if set(provided) != required.get(args.action, {"item", "slot"}):
            raise ClientError("usage", "宠物操作参数与指定动作不匹配。")
        if args.action in ("buy", "buy-set", "login-buy-set", "login-offers") and not os.environ.get(TOKEN_ENV):
            raise ClientError("pet_preflight_failed", "首次购买必须由原主控的整套预算交接。")
        if args.action in ("buy-set", "login-buy-set"):
            from .pet_purchase import checkout_set

            if args.action == "login-buy-set":
                check_login_guide(backend)
            return checkout_set(backend, manifest=args.manifest)
        if args.action in ("offers", "login-offers"):
            from .pet_offers import scan

            if args.action == "login-offers":
                check_login_guide(backend)
            return scan(backend)
        if args.action == "buy":
            from .pet_purchase import checkout

            return checkout(
                backend, item_id=args.item, sn=args.sn, price=args.price, credit=args.credit, pet_id=args.pet_id
            )
        if args.action == "wear":
            from .pet_wear import wear

            return wear(backend, item_id=args.item, slot=args.slot, pet_id=args.pet_id, instance=args.pet_instance)
        if args.action == "wear-set":
            if not os.environ.get(TOKEN_ENV):
                raise ClientError("pet_preflight_failed", "整套穿戴必须由原主控核实套装并交接。")
            from .pet_wear import wear_set

            return wear_set(
                backend,
                manifest=args.manifest,
                pet_id=args.pet_id,
                instance=args.pet_instance,
                origin=tuple(args.origin),
            )
        if args.action in ("hp", "mp"):
            from .pet_potion import bind

            return bind(
                backend,
                item_id=args.item,
                slot=args.slot,
                pet_id=args.pet_id,
                instance=args.pet_instance,
                column=args.action,
                previous=args.previous,
            )
        if args.action == "feed":
            from .pet_feed import feed

            return feed(
                backend,
                item_id=args.item,
                slot=args.slot,
                pet_id=args.pet_id,
                instance=args.pet_instance,
                fullness=args.fullness,
                before=args.before,
            )

        return inspect_pet(
            backend, args.item, args.slot, summon=args.action == "summon", login=args.action == "login-check"
        )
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
        purchase_guard = (args.destination_slot, args.current_fingerprint, args.mesos_reserve)
        equipment = None
        if any(value is not None for value in purchase_guard):
            if args.action != "buy" or args.slot is not None or None in purchase_guard:
                raise ClientError("usage", "定向购装三项校验须同时用于 shop buy，不能指定背包槽位。")
            equipment = shop.EquipmentPurchase(*purchase_guard)
        if args.include_recharges and args.action != "read":
            raise ClientError("usage", "--include-recharges 仅用于 shop read。")
        if args.action in ("recharge", "buy-group") or args.include_recharges:
            require_maintenance()
        if args.action in ("recharge", "buy-group"):
            if (
                any(
                    value is not None for value in (*sale_guard, *npc_target, args.expect_unit_price, args.max_proceeds)
                )
                or args.count != 1
                or not all(v and v > 0 for v in (args.item, args.expect_npc, args.cost, args.capacity))
            ):
                raise ClientError("usage", "每笔只处理一组，必须指定物品、--expect-npc、--cost 和 --capacity。")
            if args.action == "buy-group":
                if args.slot is not None or args.quantity_before is not None:
                    raise ClientError("usage", "初购一组不指定已有槽位或数量。")
                return shop.buy_group(
                    backend, npc_id=args.expect_npc, item_id=args.item, capacity=args.capacity, cost=args.cost
                )
            if (
                not args.slot
                or args.slot < 0
                or args.quantity_before is None
                or not 0 <= args.quantity_before < args.capacity
            ):
                raise ClientError("usage", "充值需指定 --slot 和低于上限的 --quantity-before。")
            from .shop_recharge import recharge

            return recharge(
                backend,
                npc_id=args.expect_npc,
                item_id=args.item,
                slot=args.slot,
                quantity=args.quantity_before,
                capacity=args.capacity,
                cost=args.cost,
            )
        if any(value is not None for value in (args.quantity_before, args.capacity, args.cost)):
            raise ClientError("usage", "组容量和费用仅适用于 recharge、buy-group。")
        if args.action == "sell":
            if args.expect_unit_price is not None:
                raise ClientError("usage", "shop sell 不接受买入单价。")
        elif args.expect_npc is not None or args.expect_unit_price is not None:
            if (
                args.action != "buy"
                or not args.expect_npc
                or args.expect_npc < 0
                or not args.expect_unit_price
                or args.expect_unit_price < 0
            ):
                raise ClientError("usage", "shop buy 预期商店与单价须同时指定为正整数。")
        if args.action != "sell" and args.max_proceeds is not None:
            raise ClientError("usage", "成交金额上限只适用于 shop sell。")
        if args.action != "sell" and any(value is not None for value in sale_guard):
            raise ClientError("usage", "装备出售身份门禁只适用于 shop sell。")
        if args.action != "open" and any(value is not None for value in npc_target):
            raise ClientError("usage", "NPC 原生身份只适用于 shop open。")
        if args.action == "read":
            view = shop.read_shop(backend)
            if args.include_recharges and view.get("open") is True:
                from .recharge_quote import capacities, quotes

                view["recharges"] = quotes(backend)
                limits = capacities(backend)
                view["groups"] = [
                    {"item_id": item["item_id"], "capacity": limits[item["item_id"]], "cost": item["unit_price"]}
                    for item in cast(list[JsonObject], view["buy_items"])
                    if item["item_id"] in limits
                    and item.get("bundle_quantity") == 1
                    and item.get("raw_price") == item.get("unit_price")
                    and type(item["unit_price"]) is int
                    and item["unit_price"] > 0
                ]
            return view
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
            shop.buy(
                backend,
                args.item,
                args.count,
                expect_npc=args.expect_npc,
                expect_unit_price=args.expect_unit_price,
                equipment=equipment,
            )
            if args.action == "buy"
            else shop.sell(
                backend,
                args.item,
                args.count,
                slot=args.slot,
                max_proceeds=args.max_proceeds,
                expect_npc=args.expect_npc,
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
            if args.default_bot:
                args.script_package = args.file
                entry = legacy_bot_entry(IMAGE_BOT_ROOT) if args.legacy else default_bot_entry(IMAGE_BOT_ROOT)
                if not entry.is_file():
                    raise ClientError(
                        "image_bot_package_missing",
                        "客户端镜像缺少公共 Bot 入口，请重建镜像。",
                        {"path": str(entry)},
                    )
                args.strategy_source, args.strategy_metadata = read_strategy_entry(entry)
            elif args.file.is_dir():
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
        if (
            args.command == "quick"
            and args.quick_action == "teleport"
            and args.transfer == "plan"
            and not os.environ.get("RUN_ID")
        ):
            # 直达落点只依赖版本化目录。宿主没有运行实例时不能查询普通门户余程。
            from .teleport_catalog import teleport_plan

            print(
                json.dumps(
                    {"ok": True, "command": "quick", "backend": "beidou", "data": teleport_plan(args.to)},
                    ensure_ascii=False,
                )
            )
            return 0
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
