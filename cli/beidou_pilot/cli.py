"""单一客户端入口，原生桥承接已验证的游戏动作。"""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import signal
import sys
import time
from typing import cast

from .backend import Backend, ClientError, JsonObject
from . import bot_start
from .catalog import Catalog
from .client_views import inspect, script_status, status
from .control import control
from .control_lease import CHARACTER_ENV, TOKEN_ENV, require_maintenance
from . import dialogs
from .quick_rewards import TIERS
from .projection import concise
from .snapshot import collect, format_snapshot
from .strategies import (
    describe_strategy,
    parse_options,
    override_tick_budget,
    parse_script_execution,
    read_strategy_file,
)
from . import __version__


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
    return bot_start.WORKBENCH_SCRIPTS / text


def parser() -> Parser:
    p = Parser(prog="beidou-pilot", description="北斗客户端：登录、状态观察、tick Lua脚本与GUI操作。")
    common = argparse.ArgumentParser(add_help=False)
    # 容器选项仍可放在子命令后，但只在容器 CLI 顶层介绍；宿主工作台已经提供这些上下文。
    for target in (p, common):
        target.add_argument(
            "--json",
            action="store_true",
            default=argparse.SUPPRESS,
            help="单个JSON结果；watch与events watch使用JSONL" if target is p else argparse.SUPPRESS,
        )
        target.add_argument(
            "--root",
            type=Path,
            default=argparse.SUPPRESS,
            help="本容器运行目录，默认CLIENT_ROOT" if target is p else argparse.SUPPRESS,
        )
        target.add_argument(
            "--instance",
            default=argparse.SUPPRESS,
            help="核对本容器实例名，默认MAPLE_INSTANCE" if target is p else argparse.SUPPRESS,
        )
        target.add_argument(
            "--debug", action="store_true", default=argparse.SUPPRESS, help="保留引擎原始来源和布局细节"
        )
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
    result = actions.add_parser("result", parents=[common], allow_abbrev=False)
    result.add_argument("request_id", help="原建角请求号，按本次运行的建角记录核对结果")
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
        help="run/start/describe 必填 tick Lua 文件或目录包；相对路径从 /work/scripts 解析",
    )
    q.add_argument("--package-root", type=script_path, help="显式指定 require 模块搜索根目录")
    q.add_argument("--budget-ms", help="覆盖脚本的单次 tick 执行预算（正有限十进制毫秒数）")
    duration = q.add_mutually_exclusive_group()
    duration.add_argument("--seconds", type=float, help="客户端内脚本时限；默认30秒")
    duration.add_argument(
        "--continuous", action="store_true", help="明确持续执行；结束等待保留任务，取消须script cancel"
    )
    q = command("open", "完成本容器登录并确认已有角色入图")
    q.add_argument("--server", type=Path, help="本实例对应的服务器配置")
    q.add_argument("--account", type=Path, required=True, help="已有账号和角色的 0600 配置")
    q.add_argument("--timeout", type=float, default=90)
    command("close", "提示通过宿主工作台生命周期入口关闭本容器")
    command("stop", "显式释放当前客户端遗留控制")
    q = command("quick", "脚本中心与单次窗口操作", allow_abbrev=False)
    actions = q.add_subparsers(dest="quick_action", required=True, parser_class=Parser)
    actions.add_parser("center", parents=[common], allow_abbrev=False)
    advance = actions.add_parser("advance", parents=[common], allow_abbrev=False, help="通过脚本中心快速转职一次")
    advance.add_argument("--job", required=True, type=int, help="当前转职页的目标职业 ID")
    advance.add_argument("--request-id", help="32 位小写十六进制请求 ID，同一请求不重复转职")
    claim = actions.add_parser("claim", parents=[common], allow_abbrev=False, help="领取新人福利、每日签到或在线奖励")
    claim.add_argument("reward", choices=["newbie", "daily", "online"])
    claim.add_argument("--tier", type=int, choices=TIERS, help="在线奖励档位（分钟），仅 online 必填")
    claim.add_argument("--request-id", help="32 位小写十六进制请求 ID，同一请求不重复领取")
    redeem = actions.add_parser("redeem", parents=[common], allow_abbrev=False, help="按指定份数兑换北斗卫星指导书")
    redeem.add_argument("--count", type=int, choices=range(1, 101), metavar="1..100", required=True)
    redeem.add_argument("--request-id", help="32 位小写十六进制请求 ID，同一请求不重复兑换")
    # 仅让持有交接租约的监督器子进程解析这一笔，不增加独立的工作台抽奖命令。
    handoff = os.environ.get(TOKEN_ENV) and os.environ.get("BEIDOU_HANDOFF_FROM")
    if handoff:
        gacha = actions.add_parser("gacha", parents=[common], allow_abbrev=False)
        gacha.add_argument("--pool", type=int, choices=range(1, 11), required=True)
        gacha.add_argument("--request-id", required=True)
    expand = actions.add_parser("expand", parents=[common], allow_abbrev=False, help="核对当前消耗栏容量并购买 8 格")
    expand.add_argument("--capacity", type=positive_integer, required=True)
    expand.add_argument("--request-id", help="32 位小写十六进制请求 ID，同一请求不重复购买")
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
    q = command("skill-reset", "使用同一转的技能点重置卷，逐点转移至指定技能", allow_abbrev=False)
    q.add_argument("source", type=int)
    q.add_argument("target", type=int)
    q.add_argument("--character-id", type=int, required=True)
    q.add_argument("--leave", type=int, required=True, help="原技能要保留的等级")
    q.add_argument("--buy", action="store_true", help="缺卷时允许按需在商城购买单张对应转数的卷")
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
        choices=[
            "character",
            "scene",
            "inventory",
            "quests",
            "skills",
            "stage",
            "ui",
            "item",
            "npc",
            "monster",
            "map",
            "chat",
        ],
    )
    q.add_argument("id", nargs="?", type=int)
    q.add_argument(
        "--sections",
        nargs="+",
        choices=["stats", "skills", "appearance", "equipment", "inventory"],
        help="仅供 chat 按需读取",
    )
    q = command("talk", "按当前NPC名称、模板ID或引用打开对话")
    q.add_argument("target")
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
            "buy-set",
            "login-buy-set",
            *(["fill-set"] if handoff else []),
            "wear",
            "wear-set",
            "feed",
            "hp",
            "mp",
        ],
    )
    q.add_argument("item", type=int, nargs="?")
    q.add_argument("--manifest", help="主控选定的宠物整套清单，仅供受控交接")
    if handoff:
        q.add_argument("--buy", action="store_true", help="补齐原宠装备时允许购买保管箱中也没有的缺件")
    q.add_argument("--origin", type=int, nargs=3, metavar=("X", "Y", "HP"), help="穿戴交接时的角色落点和生命值")
    for name in ("slot", "pet-id", "pet-instance", "fullness", "before", "previous"):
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
    q.add_argument("--no-names", action="store_true", help="read 只取交易事实，不查询商品名称")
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
    if cmd == "quick" and args.quick_action == "teleport" and args.transfer == "plan":
        from .observations import NativeObserver
        from .teleport_catalog import destination_for, teleport_plan

        if destination_for(args.to) is not None:
            return teleport_plan(args.to)
        return teleport_plan(args.to, NativeObserver(backend.root, backend.name, backend.instance).route)
    if cmd == "quick" and args.quick_action == "gacha":
        from .quick_gacha import draw
        from .quick_mailbox import quick_observe

        require_maintenance()
        with control(backend, "quick gacha"):
            # 普通输入锁在没有租约时也能取得；用券必须属于当前会话的真实主控交接。
            try:
                lease = json.loads(backend.paths.control_lease.read_text(encoding="utf-8"))
            except (OSError, ValueError) as error:
                raise ClientError("agent_handoff_invalid", "无法核对抽奖操作租约。") from error
            state, character = quick_observe(backend)
            if (
                not isinstance(lease, dict)
                or lease.get("owner") != "supply"
                or lease.get("sender") != "agent-operation"
                or lease.get("session_id") != args.request_id
                or lease.get("request_id") != args.request_id
                or os.environ.get("BEIDOU_HANDOFF_FROM") != args.request_id
                or os.environ.get(CHARACTER_ENV) != str(character["id"])
                or lease.get("run_id") != state["run_id"]
                or lease.get("instance_id") != state["instance_id"]
            ):
                raise ClientError("agent_handoff_invalid", "抽奖交接与当前角色、运行或会话不符。")
            return draw(backend, args.pool, args.request_id)
    if cmd == "quick" and args.quick_action in {"redeem", "expand"}:
        from . import quick_manuals

        with control(backend, f"quick {args.quick_action}"):
            if args.quick_action == "redeem":
                return quick_manuals.redeem(backend, args.count, args.request_id)
            return quick_manuals.expand(backend, args.capacity, args.request_id)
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
        "skill-reset",
        "skill-up-reconcile",
        "click",
        "talk",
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
    ):
        from .bridge import BridgeClient

        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        if (bridge.directory / "state.json").exists():
            state = bridge.snapshot()
            script = next((item for item in state.get("scripts", []) if item["status"] == "running"), None)
            if script is not None:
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
            return script_status(backend, args.session)
        if args.file is None:
            return bot_start.resume_manager(backend, args.seconds)
        from .bridge import BridgeClient

        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        consumer_file = args.file
        source = cast(str, args.strategy_source)
        if args.budget_ms is not None:
            source = override_tick_budget(source, args.budget_ms)
        seconds = None if args.continuous else args.seconds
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
            package_root = bot_start.find_script_package_root(cast(Path, consumer_file))
        if package is not None and args.package_root is None:
            package_root = package.resolve()
        if package_root is None and re.search(r"\brequire\s*(?:\(\s*)?['\"]lib[./]", source):
            raise ClientError(
                "script_package_root_missing",
                "无法从脚本目录或父级识别包含 lib/ 的包根；请放入带 Lua 模块的 lib/，或显式传入 --package-root。",
                {"script_file": str(consumer_file)},
            )
        entry_file = bot_start.package_entry(package) if package is not None else consumer_file
        resolved_entry = entry_file.resolve()
        for reserved in (bot_start.WORKBENCH_SCRIPTS / "bot", bot_start.IMAGE_BOT_ROOT):
            if resolved_entry.is_relative_to(reserved) or (package_root and package_root.is_relative_to(reserved)):
                raise ClientError("script_package_root_invalid", "Bot 目录保留；script run/start 仅接受自备脚本。")
        return bot_start.launch_script(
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
        try:
            bot = bot_start.autostart_manager(backend)
        except ClientError as error:
            raise ClientError(
                "bot_autostart_failed",
                "角色已入图但机器人自动启动未确认：" + error.message,
                {"client_ready": True, "cause": error.code, "details": error.details},
            ) from error
        opened["bot"] = {
            **{key: bot[key] for key in ("status", "script_id", "instance_id", "run_id", "script_file")},
            "reused": bot.get("reused", False),
            **{key: bot[key] for key in ("agent_sessions", "handoff") if key in bot},
        }
        return opened
    if cmd == "close":
        raise ClientError("host_lifecycle_required", "请通过宿主工作台入口 close 关闭并确认所属容器退出。")
    if cmd == "stop":
        from .bridge import BridgeClient

        return BridgeClient(backend.root, backend.name, backend.instance).stop()
    if cmd == "skill-reset":
        from .skill_reset import transfer

        return transfer(backend, args.character_id, args.source, args.target, leave=args.leave, buy=args.buy)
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
                expected = preflight_skill_up(backend, args.skill_id, remaining)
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
        if kind == "chat":
            from .chat_facts import inspect_chat

            if args.id is not None or not args.sections:
                raise ClientError("usage", "inspect chat 只接受 --sections 加一个或多个领域。")
            return inspect_chat(backend, set(args.sections))
        if args.sections is not None:
            raise ClientError("usage", "--sections 仅用于 inspect chat。")
        if kind == "character" and args.id is not None:
            raise ClientError("usage", "角色观察不接受 ID。")
        if kind in ("item", "npc", "monster", "map"):
            identifier = args.id
            if identifier is None and kind == "map":
                identifier = backend.read("observe")["map_id"]
            if identifier is None:
                raise ClientError("usage", "资源检查需要ID。")
            return getattr(Catalog(backend.root), kind)(identifier)
        return inspect(backend, kind, args.id)
    if cmd == "talk":
        return dialogs.talk(backend, args.target)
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

        provided = {
            name
            for name in (
                "item",
                "slot",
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
            "buy-set": {"manifest"},
            "login-buy-set": {"manifest"},
            "fill-set": {"manifest", "pet_id", "pet_instance"},
            "wear": {"item", "slot", "pet_id", "pet_instance"},
            "wear-set": {"manifest", "pet_id", "pet_instance", "origin"},
            "feed": {"item", "slot", "pet_id", "pet_instance", "fullness", "before"},
            "hp": {"item", "slot", "pet_id", "pet_instance", "previous"},
            "mp": {"item", "slot", "pet_id", "pet_instance", "previous"},
        }
        if args.action == "summon" and args.pet_instance is not None:
            required["summon"] = {"item", "slot", "pet_instance"}
        if provided != required.get(args.action, {"item", "slot"}) or (
            getattr(args, "buy", False) and args.action != "fill-set"
        ):
            raise ClientError("usage", "宠物操作参数与指定动作不匹配。")
        if args.action == "fill-set":
            from .pet_purchase import fill_set

            # 普通输入锁也能在没有工作流租约时取得。补齐只接受当前主控交接的子命令。
            predecessor = os.environ.get("BEIDOU_HANDOFF_FROM")
            try:
                lease = json.loads(backend.paths.control_lease.read_text(encoding="utf-8"))
            except (OSError, ValueError) as error:
                raise ClientError("pet_purchase_rejected", "无法核对补齐装备的交接租约。") from error
            if (
                not isinstance(lease, dict)
                or lease.get("owner") != "supply"
                or lease.get("sender") != "agent-operation"
                or not predecessor
                or lease.get("request_id") != predecessor
                or lease.get("session_id") != predecessor
                or not os.environ.get(TOKEN_ENV)
                or lease.get("token") != os.environ[TOKEN_ENV]
                or lease.get("run_id") != backend.runtime.run_id
                or os.environ.get(CHARACTER_ENV) != str(backend.runtime.character_id)
            ):
                raise ClientError("pet_purchase_rejected", "补齐装备必须由原主控在同角色交接。")
            return fill_set(
                backend, manifest=args.manifest, pet_id=args.pet_id, instance=args.pet_instance, buy=args.buy
            )
        if args.action in ("buy-set", "login-buy-set"):
            if not os.environ.get(TOKEN_ENV):
                raise ClientError("pet_preflight_failed", "首次购买必须由原主控的整套预算交接。")
            from .pet_purchase import checkout_set

            if args.action == "login-buy-set":
                check_login_guide(backend)
            return checkout_set(backend, manifest=args.manifest)
        if args.action == "offers":
            from .pet_offers import scan

            return scan(backend)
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
            backend,
            args.item,
            args.slot,
            summon=args.action == "summon",
            login=args.action == "login-check",
            instance=args.pet_instance,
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
        if args.no_names and args.action != "read":
            raise ClientError("usage", "--no-names 仅用于 shop read。")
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
            return shop.read_shop(backend, include_recharges=args.include_recharges, names=not args.no_names)
        if args.action == "open":
            if (
                any(value is None for value in npc_target)
                or args.item is not None
                and args.item // 1000000 != 1
                or args.count != 1
                or args.slot is not None
            ):
                raise ClientError("usage", "shop open 必须指定 NPC 对象与模板；可选物品仅限装备询价。")
            if args.item is not None:
                require_maintenance()
            opened = shop.open_shop(backend, args.npc_object_id, args.npc_template_id)
            if args.item is not None:
                from .shop_recharge import reveal_equipment

                # 开店和翻页独立确认。翻页未成仍须交还已打开的原店，不能再开或代购。
                try:
                    reveal_equipment(backend, args.npc_template_id, args.item, opened)
                except ClientError as error:
                    opened["quote_error"] = error.code
            return opened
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
            if args.file is None and args.action in {"run", "start", "describe"}:
                if (
                    args.action != "start"
                    or not os.environ.get(TOKEN_ENV)
                    or not os.environ.get("BEIDOU_HANDOFF_FROM")
                    or args.package_root is not None
                    or args.budget_ms is not None
                    or args.continuous
                ):
                    raise ClientError("usage", "script " + args.action + " 需要UTF-8 Lua文件或目录脚本包。")
            elif args.seconds is None:
                args.seconds = 30
            if args.budget_ms is not None:
                try:
                    parse_script_execution("-- @tick.budget_ms " + args.budget_ms)
                except ClientError as error:
                    raise ClientError("invalid_bridge_options", "--budget-ms 须为正有限十进制毫秒数。") from error
            if args.action not in {"run", "start"} and (args.budget_ms is not None or args.package_root is not None):
                raise ClientError("usage", "--budget-ms 与 --package-root 仅用于script run/start。")
        if args.command == "script" and args.action in {"run", "start", "describe"} and args.file is not None:
            if args.file.is_dir():
                args.script_package = args.file
                args.strategy_source, args.strategy_metadata = bot_start.read_script_package(args.file)
            else:
                args.strategy_source, args.strategy_metadata = read_strategy_file(args.file)
            if args.action in {"run", "start"}:
                args.strategy_options = parse_options(args.strategy_metadata, unrecognized)
                unrecognized = []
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
            entry = bot_start.package_entry(args.script_package) if args.script_package is not None else args.file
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
