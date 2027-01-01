"""Web 抽奖批次只投递一次。每一张的消费与续启由主控和原版单券事务负责。"""

from collections import Counter
from collections.abc import Callable
import json
import re
import time
import uuid

from .backend import Backend, ClientError, JsonObject
from .catalog import Catalog
from .quick_mailbox import bot_mailbox, publish_quick_command, quick_observe, require_receiver


def submit_gacha(backend: Backend, count: int, pool: int, progress: Callable[[JsonObject], None]) -> JsonObject:
    if not 1 <= count <= 100 or not 1 <= pool <= 10:
        raise ClientError("usage", "请选择有效抽奖地点并填写 1～100 次。")
    state, character = quick_observe(backend)
    receiver = require_receiver(state, character["id"])
    if receiver["status"] != "running":
        raise ClientError("input_busy", "当前正在交接，请等待主控就绪。")
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    result = queue / "move-results" / request_id
    result.parent.mkdir(exist_ok=True)
    rejected = queue / "rejected" / request_id
    publish_quick_command(
        queue,
        "gacha",
        request_id,
        time.time_ns() // 1_000_000,
        receiver["id"],
        character["id"],
        ttl=30,
        extra={"count": count, "pool": pool},
    )
    # 心跳用于显示进度，不能替代请求号对应的终态，也不在观察中重放点击。
    deadline = time.monotonic() + 29 * 60
    reported = -1
    details: JsonObject = {"request_id": request_id}
    while time.monotonic() < deadline:
        if rejected.is_file() or result.is_file():
            content = (rejected if rejected.is_file() else result).read_text(encoding="utf-8").strip()
            if content.startswith("rejected="):
                reason = content.removeprefix("rejected=")
                if reason == "agent_handoff_failed":
                    raise ClientError("gacha_unconfirmed", "交接未确认，请核对背包，不要重复抽奖。", details)
                if reason == "gacha_not_dispatched":
                    raise ClientError(reason, "交接未完成，本张券尚未使用。请等待主控就绪后核对本批已抽次数。", details)
                if reason == "gacha_unconfirmed":
                    raise ClientError(reason, "上次用券结果尚未核实，请先核对券数与背包。", details)
                raise ClientError(reason, f"抽奖未受理（{reason}）。", details)
            try:
                data = json.loads(content)
            except json.JSONDecodeError as error:
                raise ClientError("gacha_unconfirmed", "抽奖回执损坏，请核对背包，不要重发。", details) from error
            if (
                not isinstance(data, dict)
                or data.get("request_id") != request_id
                or data.get("requested") != count
                or data.get("pool") != pool
            ):
                break
            drawn, remaining, status = data.get("drawn"), data.get("remaining"), data.get("status")
            if type(drawn) is not int or not 0 <= drawn <= count or not isinstance(status, str):
                break
            unidentified = data.get("unidentified", 0)
            if type(unidentified) is not int or not 0 <= unidentified <= drawn:
                break
            messages = {"completed": "抽奖完成", "insufficient_tickets": "百宝券不足", "inventory_full": "背包空间不足"}
            workflow = data.pop("workflow", None)
            if status not in messages:
                details["drawn"] = drawn
                if isinstance(workflow, dict):
                    details["workflow"] = {key: workflow.get(key) for key in ("step", "attempts", "reason")}
                if unidentified:
                    details["unidentified"] = unidentified
                if type(remaining) is int and remaining >= 0:
                    details["last_confirmed_tickets"] = remaining
                raise ClientError(status, f"已确认 {drawn}/{count} 次，抽奖已停止（{status}）。请核对背包。", details)
            if type(remaining) is not int or remaining < 0 or (status == "completed") != (drawn == count):
                break
            if status == "insufficient_tickets" and remaining != 0:
                break
            prizes = data.pop("prizes", "")
            if not isinstance(prizes, str) or not re.fullmatch(r"(?:[1-4][0-9]{6};){0,100}", prizes):
                break
            ids = Counter(int(item) for item in prizes.split(";") if item)
            if ids.total() + unidentified != drawn:
                break
            if ids:
                # 名称只是展示数据。即便静态表不可读，也保留已核验的到账编号和次数。
                try:
                    catalog = Catalog(backend.root)
                    names = {item: catalog.item_name(item) for item in ids}
                except (ClientError, OSError):
                    names = {}
                data["awards"] = "、".join(f"{names.get(item) or item} ×{n}" for item, n in ids.items())
            data["message"] = f"{messages[status]}，已抽 {drawn}/{count} 次，剩余 {remaining} 张券。"
            return data
        try:
            snapshot = json.loads((queue.parent / "state.json").read_text(encoding="utf-8"))
        except (FileNotFoundError, json.JSONDecodeError):
            snapshot = None  # 主控交接可短时缺心跳，终态独立于心跳。
        maintenance = snapshot.get("maintenance") if isinstance(snapshot, dict) else None
        current = maintenance.get("gacha") if isinstance(maintenance, dict) else None
        if isinstance(current, dict) and current.get("request_id") == request_id:
            done = current.get("drawn")
            if type(done) is int and reported < done < count:
                reported = done
                progress({"message": f"已抽 {done}/{count} 次，正在核对第 {done + 1} 张券。"})
        time.sleep(0.25)
    raise ClientError("gacha_unconfirmed", "未取得完整抽奖结果，请先核对券数和背包，不要重复提交。", details)
