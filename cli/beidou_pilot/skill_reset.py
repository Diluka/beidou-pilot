"""原版技能点重置卷。手动命令指定最终等级；每笔购买和每次用卷各自核销。"""

from dataclasses import dataclass
import json
import os
import subprocess
from typing import cast

from . import hotkeys, reset_purchase, ui, window_ui
from .backend import Backend, ClientError, JsonObject
from .bot_management import bot_root
from .bridge import BridgeClient, require_input_idle
from .control_lease import atomic_write_text, durable_unlink
from .engines.character import CharacterSnapshot
from .engines.ui import UIWindow
from .items import prepare_slot, read_inventory
from .rules import skill_jobs
from .ui_workflow import Operation, Workflow

_REMOVE = ("0xb3f9fc", "0xb3f9b0", "0xb3f9ac")
_ADD = ("0xb3fb0c", "0xb3fac0", "0xb3fabc")
_CONFIRM = ("0xb3fb94", "0xb3fb48", "0xb3fb44")


def _stage(job: int, source: int, target: int) -> int:
    group = source // 10000
    if source == target or not 100 <= group <= 522 or group != target // 10000 or group not in skill_jobs(job):
        raise ClientError("reset_skill_mismatch", "需要本职业同一转的两个不同技能。")
    return 1 if group % 100 == 0 else group % 10 + 2


@dataclass(frozen=True)
class _Label:
    icon: bytes
    text: bytes

    def matches(self, other: "_Label") -> bool:
        # 同名区域在选中行和确认页底色略有差异。另要求图标的黑色轮廓一致。
        changed = sum(a != b for a, b in zip(self.text, other.text))
        return self.icon == other.icon and any(self.icon) and any(self.text) and changed * 5 <= sum(self.text)


def _picture(window: UIWindow) -> bytes:
    rect = window["root_rect"]
    if not rect or min(rect["left"], rect["top"]) < 0 or window["width"] != 175:
        raise ClientError("reset_layout_changed", "技能窗口不在可核对的位置。")
    crop = f"175x{window['height']}+{rect['left']}+{rect['top']}"
    try:
        raw = subprocess.run(
            ["import", "-silent", "-window", "root", "-crop", crop, "-depth", "8", "rgb:-"],
            env=dict(os.environ, DISPLAY=":97"),
            capture_output=True,
            check=True,
            timeout=2,
        ).stdout
    except (OSError, subprocess.SubprocessError) as error:
        raise ClientError("reset_page_unreadable", "未读到技能窗口画面。") from error
    if len(raw) != 175 * window["height"] * 3:
        raise ClientError("reset_page_unreadable", "技能窗口画面不完整。")
    return raw


def _label(raw: bytes, y: int, offset: int) -> _Label:
    def mask(left: int, top: int, width: int, height: int, threshold: int) -> bytes:
        return bytes(
            raw[(row * 175 + x) * 3 + 1] < threshold
            for row in range(top, top + height)
            for x in range(left, left + width)
        )

    return _Label(mask(10, y, 28, 28, 40), mask(45, y + offset, 94, 15, 100))


def _references(
    flow: Workflow, backend: Backend, stage: int, ids: tuple[int, int], final: int
) -> tuple[_Label, _Label]:
    # 选点对话只有行号，不能假设两个职业的第 N 行是同一技能。用本次角色的原生技能簿对齐。
    opened = flow.ensure(window_ui.open_window(backend, "skills"), wait=2).state
    assert opened is not None
    focus = window_ui.activate_window(backend, "skills", opened["instance_ref"])
    flow.ensure(focus, wait=1)

    def page() -> hotkeys.SkillPage:
        current = focus.observe()
        if not current or not current["skills"]:
            raise ClientError("skills_ui_unavailable", "原技能簿不在前台。")
        return current, current["skills"]

    win, view = flow.ensure(hotkeys._skill_tab(backend, page, stage), wait=1).state
    order = view["ids"]
    if not all(order.count(key) == 1 for key in ids):
        raise ClientError("reset_skill_mismatch", "本转技能簿未列出指定的两项技能。")
    caps = view.get("resource_counts")
    if caps and (limit := caps[order.index(ids[1])]) is not None and final > limit:
        raise ClientError("reset_limit", "目标技能没有足够的可分配等级。")
    labels = []
    for key in ids:
        for _ in range(len(order)):
            row = hotkeys._skill_row(view, key)
            if 0 <= row < 4:
                break
            flow.once("reset_focus_list", lambda: ui.click_window(backend, win, 100, 130))
            win, view = flow.ensure(hotkeys._skill_scroll(backend, page, view["first_index"], row >= 4), wait=1).state
        else:
            raise ClientError("skill_not_visible", "未能定位技能簿上的目标技能。")
        rendered = _picture(win)
        if page()[1] != view or view["ids"] != order:
            raise ClientError("skills_ui_changed", "技能簿显示已发生变化。")
        labels.append(_label(rendered, 102 + 40 * row, -3))
    flow.ensure(
        Operation(
            "reset_close_book",
            lambda: window_ui.current_window(ui.read_ui(backend), "skills"),
            lambda w: w is None,
            lambda _: window_ui.press_window_key(backend, "skills"),
            ("reset_book_open", "未确认关闭技能簿。"),
        ),
        wait=1,
    )
    if labels[0].matches(labels[1]) or any(not label.matches(label) for label in labels):
        raise ClientError("reset_skill_mismatch", "无法区分技能簿上的两项技能。")
    return labels[0], labels[1]


def _panel(backend: Backend, kind: tuple[str, ...]) -> UIWindow | None:
    screen = ui.read_ui(backend)
    matches = [w for w in screen["windows"] if tuple(w["vtables"]) == kind]
    if not matches:
        return None
    win = matches[0]
    focus = screen["dialog"]["focused_window"]
    if (
        len(matches) != 1
        or not win.get("instance_ref")
        or not focus
        or focus["address"] != win["address"]
        or screen["windows"][-1] != win
        or (win["width"], win["height"]) != (175, 230 if kind == _CONFIRM else 289)
    ):
        raise ClientError("reset_layout_changed", "未确认唯一聚焦的重置窗口。")
    return win


def _choose(flow: Workflow, backend: Backend, kind: tuple[str, ...], label: _Label) -> None:
    def rows() -> tuple[UIWindow, list[_Label]]:
        win = _panel(backend, kind)
        if not win:
            raise ClientError("reset_layout_changed", "原选点窗口已关闭。")
        raw = _picture(win)
        return win, [_label(raw, 102 + 40 * i, -1) for i in range(4)]

    win, visible = rows()
    for _ in range(32):
        found = [i for i, other in enumerate(visible) if label.matches(other)]
        if found:
            button = 2010 + found[0]
            if (
                len(found) != 1
                or not any(b["control_id"] == button and b.get("enabled") for b in win["buttons"])
                or _panel(backend, kind) != win
            ):
                raise ClientError("reset_skill_disabled", "技能不可选或选点窗口已变化。")
            following = _ADD if kind == _REMOVE else _CONFIRM
            flow.ensure(
                Operation(
                    "reset_select",
                    lambda: _panel(backend, following),
                    lambda w: w is not None,
                    lambda _: ui.click_control(backend, win, button),
                    ("reset_selection_unconfirmed", "未确认选点后的下一页。"),
                ),
                wait=2,
            )
            return
        flow.once("reset_scroll", lambda: ui.click_window(backend, win, 160, 247))
        win, visible = flow.wait_for(
            "reset_rows",
            rows,
            lambda value: value[1] != visible,
            wait=1,
            failure=("reset_skill_missing", "重置卷未列出指定技能。"),
        )
    raise ClientError("reset_skill_missing", "未找到对应技能。")


@dataclass(frozen=True)
class _Facts:
    source: int
    target: int
    sp: int
    count: int
    slot: int


def transfer(backend: Backend, character_id: int, source: int, target: int, *, leave: int, buy: bool) -> JsonObject:
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    start = bridge.snapshot()
    actor = start.get("character")
    if not actor or character_id != backend.runtime.character_id or actor["id"] != character_id or leave < 0:
        raise ClientError("reset_invalid", "请核实工作台、实际角色和原技能保留等级。")
    stage = _stage(actor["job"], source, target)
    item_id = 5050000 + stage
    pending = bot_root(backend.root) / "skill-reset.pending"
    if pending.exists():
        raise ClientError("reset_pending", "有未确认的重置操作，请先核对技能、现金栏和保管箱，不要重发。")

    def identity() -> int:
        require_input_idle(bridge, start["instance_id"], start["run_id"])
        state = bridge.snapshot()
        now = state.get("character")
        if (
            not state["ready"]
            or not now
            or now["id"] != character_id
            or now["job"] != actor["job"]
            or state["map_id"] != start["map_id"]
            or now["hp"] <= 0
        ):
            raise ClientError("reset_scene_changed", "洗点需要同一角色在原地图存活。")
        return now["skill_points"]

    def facts() -> _Facts:
        current = cast(CharacterSnapshot, backend.read("character"))
        bag = read_inventory(backend, 5)
        sp = identity()
        if (
            not current["skills_complete"]
            or current["character_id"] != character_id
            or not bag["checksums_valid"]
            or current["scene_generation"] != bag["scene_generation"]
        ):
            raise ClientError("reset_unavailable", "未取得同一角色的技能和现金栏。")
        levels = {int(key): entry["level"] for key, entry in current["skills"].items()}
        stock = [row for row in bag["items"] if row["item_id"] == item_id]
        if type(sp) is not int or any(not row["quantity"] or row["quantity"] < 0 for row in stock):
            raise ClientError("reset_unavailable", "未确认剩余技能点或卷轴数量。")
        return _Facts(
            levels.get(source, 0),
            levels.get(target, 0),
            sp,
            sum(row["quantity"] for row in stock),
            min((row["slot"] for row in stock), default=0),
        )

    def before_input() -> None:
        identity()

    flow = Workflow({}, before_input)
    before = facts()
    report: JsonObject = {
        "character_id": character_id,
        "from_skill": source,
        "to_skill": target,
        "item_id": item_id,
        "confirmed": 0,
        "purchased": 0,
        "spent": 0,
        "source_level": before.source,
        "target_level": before.target,
    }
    if before.source <= leave:
        return report
    if not buy and not before.count:
        raise ClientError("reset_scroll_missing", "缺少重置卷，未授权补购。")
    remove, add = _references(flow, backend, stage, (source, target), before.target + before.source - leave)
    while before.source > leave:
        try:
            if not before.count:
                if not buy:
                    raise ClientError("reset_scroll_missing", "重置卷已用完。")
                if facts() != before:
                    raise ClientError("reset_stock_changed", "补购前技能或库存发生变化。")
                atomic_write_text(pending, json.dumps({**report, "step": "buy"}))
                try:
                    receipt = reset_purchase.checkout(backend, item_id=item_id)
                except ClientError as error:
                    if error.code == "reset_purchase_rejected":
                        durable_unlink(pending)
                    raise
                if receipt["status"] == "delivered":
                    report["purchased"] += 1
                    report["spent"] += receipt["price"]
                after = facts()
                if (after.source, after.target, after.sp) != (
                    before.source,
                    before.target,
                    before.sp,
                ) or not after.count:
                    raise ClientError("reset_delivery_unconfirmed", "购买后未确认原角色的技能和到账卷。")
                before = after
                durable_unlink(pending)
            bag = prepare_slot(flow, backend, 5, before.slot)
            if facts() != before:
                raise ClientError("reset_stock_changed", "用卷前技能或库存发生变化。")
            flow.ensure(
                Operation(
                    "reset_open",
                    lambda: _panel(backend, _REMOVE),
                    lambda w: w is not None,
                    lambda _: bag.double_click(5, before.slot),
                    ("reset_dialog_missing", "重置窗口未打开。"),
                ),
                wait=2,
            )
            _choose(flow, backend, _REMOVE, remove)
            _choose(flow, backend, _ADD, add)
            win = _panel(backend, _CONFIRM)
            if not win or not any(b["control_id"] == 1 and b.get("enabled") for b in win["buttons"]):
                raise ClientError("reset_confirmation_missing", "未取得重置确认窗口。")
            page = _picture(win)
            if (
                not add.matches(_label(page, 97, -1))
                or not remove.matches(_label(page, 163, -1))
                or facts() != before
                or _panel(backend, _CONFIRM) != win
            ):
                raise ClientError("reset_mismatch", "未确认上方为加点技能、下方为减点技能，未提交。")
            atomic_write_text(
                pending, json.dumps({**report, "step": "transfer", "slot": before.slot, "count": before.count})
            )

            def confirmed(now: _Facts) -> bool:
                return (now.source, now.target, now.sp, now.count) == (
                    before.source - 1,
                    before.target + 1,
                    before.sp,
                    before.count - 1,
                )

            def submit(now: _Facts) -> None:
                if now != before or _panel(backend, _CONFIRM) != win:
                    raise ClientError("reset_mismatch", "确认页或技能已变化，未提交。")
                ui.click_control(backend, win, 1)

            step = Operation(
                "reset_confirm",
                facts,
                confirmed,
                submit,
                ("reset_unconfirmed", "未同时确认两项技能及扣卷，不重放。"),
            )
            before = flow.ensure(step, wait=4).state
            report["confirmed"] += 1
            report.update(source_level=before.source, target_level=before.target)
            durable_unlink(pending)
            flow.ensure(bag.close(), wait=1)
        except ClientError as error:
            error.details.update(report)
            raise
    return report
