"""Private handoff between one durable host lease and its resident controller."""

from collections.abc import Iterator, Mapping
from contextlib import contextmanager
from dataclasses import dataclass
import os
from pathlib import Path
import re
import time
from typing import Literal, Self, cast

from .control_lease import CHARACTER_ENV, TOKEN_ENV, atomic_write_text, durable_unlink
from .errors import ClientError, JsonObject


INTERACTION_ENV = "BEIDOU_WORKFLOW_INTERACTION_TOKEN"
_INTERACTION_INSTANCE = "BEIDOU_WORKFLOW_INTERACTION_INSTANCE"
_INTERACTION_RUN = "BEIDOU_WORKFLOW_INTERACTION_RUN"
_TOKEN = re.compile(r"[0-9a-f]{32}")
_INSTANCE = re.compile(r"[A-Za-z0-9_-]{1,96}")


def interaction_line(version: int, fields: str) -> str:
    """Only an explicitly authorized child command sends the scoped wire variant."""
    token = os.environ.get(INTERACTION_ENV)
    if token is None:
        return f"{version} {fields}\n"
    if token != os.environ.get(TOKEN_ENV) or not _TOKEN.fullmatch(token):
        raise ClientError("workflow_input_unavailable", "当前编排交接身份无效，未发布原生交互。")
    return f"{version + 1} {fields} {token}\n"


def _coordinator(status: Mapping[str, object]) -> JsonObject | None:
    observers = status.get("observers")
    if isinstance(observers, list):
        for observer in observers:
            if not isinstance(observer, dict) or observer.get("id") != "resident-primary-goal":
                continue
            value = observer.get("return_value")
            if observer.get("status") == "running" and isinstance(value, dict):
                return cast(JsonObject, value)
    return None


def require_interaction_window(status: Mapping[str, object], kind: Literal["quest", "supply"]) -> None:
    """Only the current leased operation may pass the CLI's resident-script guard."""
    token = os.environ.get(INTERACTION_ENV)
    goal = _coordinator(status)
    if (
        not token
        or not _TOKEN.fullmatch(token)
        or token != os.environ.get(TOKEN_ENV)
        or status.get("instance_id") != os.environ.get(_INTERACTION_INSTANCE)
        or status.get("run_id") != os.environ.get(_INTERACTION_RUN)
        or goal is None
        or goal.get("kind") != kind
        or goal.get("status") != "ready"
        or goal.get("request_id") != token
        or goal.get("workflow_token") != token
        or goal.get("controller_session_id") != goal.get("executor_session_id")
        or str(goal.get("character_id")) != os.environ.get(CHARACTER_ENV)
        or not isinstance(status.get("scene_generation"), int)
        or goal.get("scene_generation") != status.get("scene_generation")
        or status.get("held_keys") != []
    ):
        raise ClientError("workflow_input_unavailable", "当前交互没有可核对的交接，未发送输入。")


@dataclass(frozen=True, slots=True)
class WorkflowWindow:
    path: Path
    kind: Literal["quest", "supply"]
    token: str
    instance: str
    run: str
    controller: str
    character: int

    @classmethod
    def from_status(
        cls, bot_root: Path, kind: Literal["quest", "supply"], token: str, status: JsonObject
    ) -> Self | None:
        goal = _coordinator(status)
        if goal is None:
            return None
        instance, run = status.get("instance_id"), status.get("run_id")
        controller, character = goal.get("controller_session_id"), goal.get("character_id")
        if (
            not _TOKEN.fullmatch(token)
            or not isinstance(instance, str)
            or not _INSTANCE.fullmatch(instance)
            or not isinstance(run, str)
            or not run
            or not isinstance(controller, str)
            or not _TOKEN.fullmatch(controller)
            or type(character) is not int
            or not 0 < character <= 0xFFFFFFFF
        ):
            return None
        return cls(bot_root / "workflow-input.conf", kind, token, instance, run, controller, character)

    def _goal(self, status: JsonObject) -> JsonObject:
        goal = _coordinator(status)
        if (
            status.get("instance_id") != self.instance
            or status.get("run_id") != self.run
            or not goal
            or goal.get("character_id") != self.character
            or goal.get("controller_session_id") != self.controller
        ):
            raise ClientError("workflow_identity_changed", "任务或补给交接的客户端、角色或控制器已变化。")
        return goal

    def project(
        self, status: JsonObject, *, seconds: int = 0, expected_scene: object = None, equipment_ref: str | None = None
    ) -> None:
        """Replace only this lease's projection; a zero deadline retains the hold without input."""
        goal = self._goal(status)
        scene = goal.get("scene_generation")
        if type(scene) is not int or not 0 < scene < 10**15 or (expected_scene is not None and scene != expected_scene):
            raise ClientError("workflow_scene_unavailable", "当前场景代次未确认，未交接输入。")
        if self.path.exists() and not self._owns_marker():
            raise ClientError("workflow_input_retained", "另一个交接尚未确认结束，保留其暂停状态。")
        if equipment_ref is not None and (
            self.kind != "supply"
            or not 0 < seconds <= 35
            or not re.fullmatch(r"eq1\|[A-Za-z0-9_|.\-]{1,235}", equipment_ref)
        ):
            raise ClientError("workflow_equipment_invalid", "装备实例或授权期限未确认，未开放换装。")
        deadline = int(time.time()) + seconds if seconds > 0 else 0
        protocol = 2 if equipment_ref is not None else 1
        suffix = f" {equipment_ref}" if equipment_ref is not None else ""
        atomic_write_text(
            self.path,
            f"{protocol} {self.kind} {self.token} {self.instance} {self.controller} {self.character} {scene} {deadline}{suffix}\n",
        )

    def ready(self, status: JsonObject, *, interaction: bool = False) -> bool:
        goal = self._goal(status)
        if (
            goal.get("kind") != self.kind
            or goal.get("request_id") != self.token
            or goal.get("status") != "ready"
            or goal.get("executor_session_id") != self.controller
            or status.get("held_keys") != []
            or (interaction and goal.get("workflow_token") != self.token)
        ):
            return False
        members, scripts = goal.get("workflow_members"), status.get("scripts")
        if (
            not isinstance(members, dict)
            or members.get("controller") != self.controller
            or not isinstance(members.get("survival"), str)
            or not isinstance(scripts, list)
        ):
            return False
        declared = {value for value in members.values() if isinstance(value, str)}
        active: set[str] = set()
        for script in scripts:
            if not isinstance(script, dict) or script.get("control_released") is not True:
                return False
            if script.get("status") == "running":
                identity = script.get("id")
                if not isinstance(identity, str) or identity not in declared:
                    return False
                active.add(identity)
        survival = members["survival"]
        return isinstance(survival, str) and self.controller != survival and {self.controller, survival} <= active

    def release(self) -> None:
        if self._owns_marker():
            durable_unlink(self.path)

    def _owns_marker(self) -> bool:
        try:
            with self.path.open(encoding="ascii") as marker:
                header = marker.read(513).split()[:5]
                return header[:1] in (["1"], ["2"]) and header[1:] == [
                    self.kind,
                    self.token,
                    self.instance,
                    self.controller,
                ]
        except FileNotFoundError:
            return False

    @contextmanager
    def interaction(self) -> Iterator[None]:
        bindings = {
            INTERACTION_ENV: self.token,
            _INTERACTION_INSTANCE: self.instance,
            _INTERACTION_RUN: self.run,
            CHARACTER_ENV: str(self.character),
        }
        previous = {key: os.environ.get(key) for key in bindings}
        os.environ.update(bindings)
        try:
            yield
        finally:
            for key, value in previous.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value
