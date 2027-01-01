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

    def record_failure(self, name: str, attempts: int, error: ClientError) -> None:
        # 不覆盖更具体的子步骤，后续清理也不能覆盖首次阻断。不记录参数、坐标或异常正文。
        step = error.details.setdefault("workflow", {"step": name, "attempts": attempts, "reason": error.code})
        self.result.setdefault("workflow", step)

    @staticmethod
    def _observe(
        observe: Callable[[], T], reached: Callable[[T], bool], wait: float, interval: float
    ) -> tuple[T, bool]:
        deadline = time.monotonic() + wait
        state = observe()
        while not reached(state):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return state, False
            time.sleep(min(interval, remaining))
            state = observe()
        return state, True

    def once(self, name: str, perform: Callable[[], T]) -> T:
        """无独立后验的单个输入。仅表示已投递，效果必须由工作流的后续观察判断。"""
        attempts = 0
        try:
            self.before_input()
            attempts = 1
            return perform()
        except ClientError as error:
            self.record_failure(name, attempts, error)
            raise

    def wait_for(
        self,
        name: str,
        observe: Callable[[], T],
        reached: Callable[[T], bool],
        *,
        wait: float,
        failure: tuple[str, str],
        interval: float = 0.05,
    ) -> T:
        """等待可观察条件，不提交任何输入。"""
        try:
            state, done = self._observe(observe, reached, wait, interval)
            if not done:
                raise ClientError(*failure)
            return state
        except ClientError as error:
            self.record_failure(name, 0, error)
            raise

    def ensure(
        self,
        node: Operation[T],
        *,
        attempts: int = 1,
        wait: float = 0,
        initial: Outcome[T] | None = None,
        retry_if: Callable[[T], bool] | None = None,
        observe_on_error: tuple[str, ...] = ("win32_input_not_confirmed",),
    ) -> Outcome[T]:
        """每次输入前后都观察。等待只复查结果；是否允许再输入由本次流程指定。"""
        sent = 0
        try:
            state = node.observe() if initial is None else initial.state
            done = node.reached(state)
            while not done:
                if sent >= attempts or (sent and retry_if is not None and not retry_if(state)):
                    raise ClientError(*node.failure)
                self.before_input()
                sent += 1
                try:
                    node.perform(state)
                except ClientError as error:
                    if error.code not in observe_on_error:
                        raise
                    # 指定的输入回执丢失时由实际结果判定，不能把输入回执当作业务结果。
                state, done = self._observe(node.observe, node.reached, wait, 0.05)
            return Outcome(state, sent)
        except ClientError as error:
            self.record_failure(node.name, sent, error)
            raise
