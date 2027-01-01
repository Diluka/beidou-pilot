"""已授权 GUI 事务内的步骤执行器。流程是调用方的普通 Python 控制流，不解析外部指令。"""

from collections.abc import Callable
from dataclasses import dataclass
import time
from typing import Generic, TypeVar

from .errors import ClientError, JsonObject

T = TypeVar("T")


@dataclass(frozen=True)
class Operation(Generic[T]):
    """一个可独立观察的目标和一次输入。节点不循环、不决定后继。"""

    name: str
    observe: Callable[[], T]
    reached: Callable[[T], bool]
    perform: Callable[[T], None]
    failure: tuple[str, str]


@dataclass(frozen=True)
class Outcome(Generic[T]):
    state: T
    attempts: int  # 0 表示第一次观察就已满足。


class Workflow:
    def __init__(self, result: JsonObject, before_input: Callable[[], None]):
        self.result = result
        self.before_input = before_input

    def ensure(self, node: Operation[T], *, attempts: int = 1, wait: float = 0) -> Outcome[T]:
        """每次输入前后都观察。等待只复查结果；是否允许再输入由本次流程指定。"""
        sent = 0
        try:
            state = node.observe()
            while not node.reached(state):
                if sent >= attempts:
                    raise ClientError(*node.failure)
                self.before_input()
                sent += 1
                try:
                    node.perform(state)
                except ClientError as error:
                    if error.code != "win32_input_not_confirmed":
                        raise
                    # 消息回执丢失时由实际结果判定，不能把输入回执当作业务结果。
                deadline = time.monotonic() + wait
                state = node.observe()
                while not node.reached(state) and time.monotonic() < deadline:
                    time.sleep(0.05)
                    state = node.observe()
            return Outcome(state, sent)
        except ClientError as error:
            # 后续清理报错不能覆盖最早阻断的步骤。不记录参数、坐标或异常正文。
            self.result.setdefault("workflow", {"step": node.name, "attempts": sent, "reason": error.code})
            raise
