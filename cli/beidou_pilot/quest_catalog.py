"""Typed static quest catalogue backed by the local original Quest IMG files."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import re
from typing import Literal
import xml.etree.ElementTree as ET

from .img_resources import ImgDirectory
from .resources import load_resources


@dataclass(frozen=True)
class Prerequisite:
    quest_id: int
    state: int


@dataclass(frozen=True)
class ItemCondition:
    item_id: int
    count: int


@dataclass(frozen=True)
class Objective:
    kind: Literal["mob", "item"]
    target_id: int
    count: int


@dataclass(frozen=True)
class QuestRecord:
    quest_id: int
    name: str
    start_npc: int | None
    jobs: frozenset[int]
    min_level: int | None
    max_level: int | None
    prerequisites: tuple[Prerequisite, ...]
    accept_items: tuple[ItemCondition, ...]
    objectives: tuple[Objective, ...]
    accept_unsupported: tuple[str, ...]
    completion_unsupported: tuple[str, ...]
    accept_info_numbers: frozenset[int]
    completion_info_numbers: frozenset[int]


def _child(node: ET.Element | None, name: str) -> ET.Element | None:
    if node is None:
        return None
    return next((child for child in node if child.get("name") == name), None)


def _integer(node: ET.Element | None, name: str) -> int | None:
    value = _child(node, name)
    if value is None or value.tag not in {"int", "short", "long"}:
        return None
    raw = value.get("value")
    return int(raw) if raw is not None else None


def _string(node: ET.Element | None, name: str) -> str | None:
    value = _child(node, name)
    if value is None or value.tag != "string":
        return None
    return value.get("value")


def _indexed_integers(node: ET.Element | None) -> frozenset[int] | None:
    if node is None:
        return frozenset()
    if node.tag != "imgdir":
        return None
    values: set[int] = set()
    for child in node:
        raw = child.get("value")
        if child.tag not in {"int", "short", "long"} or raw is None:
            return None
        values.add(int(raw))
    return frozenset(values)


def _records(node: ET.Element | None, id_name: str) -> tuple[tuple[int, int], ...] | None:
    if node is None:
        return ()
    if node.tag != "imgdir":
        return None
    result: list[tuple[int, int]] = []
    for entry in node:
        target_id = _integer(entry, id_name)
        count_node = _child(entry, "count")
        count = 0 if count_node is None else _integer(entry, "count")
        if entry.tag != "imgdir" or target_id is None or count is None:
            return None
        result.append((target_id, count))
    return tuple(result)


def _prerequisites(node: ET.Element | None) -> tuple[Prerequisite, ...] | None:
    if node is None:
        return ()
    if node.tag != "imgdir":
        return None
    result: list[Prerequisite] = []
    for entry in node:
        quest_id = _integer(entry, "id")
        state_node = _child(entry, "state")
        state = 0 if state_node is None else _integer(entry, "state")
        if entry.tag != "imgdir" or quest_id is None or state is None:
            return None
        result.append(Prerequisite(quest_id, state))
    return tuple(result)


_CHOICE = re.compile(r"#L(-?\d+)#\s*(.*?)(?=#L-?\d+#|#(?:l|I)|$)", re.DOTALL)
_FORMATTING = re.compile(r"#[beknr]")


def _ambiguous_choice(node: ET.Element | None) -> bool:
    stage = _child(node, "0")
    if stage is None:
        return False
    reject_answers = frozenset(
        answer
        for stop in stage
        if stop.tag == "imgdir" and stop.get("name") == "stop"
        for branch in stop
        if branch.tag == "imgdir"
        for answer in [_integer(branch, "answer")]
        if answer is not None
    )
    choices = [
        (int(answer), _FORMATTING.sub("", text).strip())
        for message in stage
        if message.tag == "string" and message.get("value") is not None
        for answer, text in _CHOICE.findall(message.get("value", ""))
    ]
    accepted = [text for answer, text in choices if answer not in reject_answers]
    return bool(choices) and (len(accepted) != 1 or not accepted[0])


class QuestCatalog:
    """Load and validate Quest IMG records once, then expose typed lookups."""

    def __init__(self, client_root: Path) -> None:
        quest_directory = load_resources(client_root).game_data.resolve() / "Quest"

        def load(filename: str) -> ET.Element | None:
            path = quest_directory / filename
            if not path.is_file():
                return None
            tree, _ = ImgDirectory(path, single_file=True).read_tree(
                (), canvases="none", reference_root=quest_directory
            )
            return tree

        info_root = load("QuestInfo.img")
        check_root = load("Check.img")
        say_root = load("Say.img")

        checks = {
            int(node.attrib["name"]): node
            for node in (() if check_root is None else check_root)
            if node.get("name", "").isdecimal()
        }
        says = {
            int(node.attrib["name"]): node
            for node in (() if say_root is None else say_root)
            if node.get("name", "").isdecimal()
        }
        referenced_info_numbers = frozenset(
            value
            for check in checks.values()
            for node in check.iter()
            if node.get("name") == "infoNumber"
            for raw in [node.get("value")]
            if raw is not None
            for value in [int(raw)]
        )
        records: dict[int, QuestRecord] = {}
        if info_root is not None:
            for info in info_root:
                raw_id = info.get("name", "")
                name = _string(info, "name")
                if not raw_id.isdecimal() or not name:
                    continue
                quest_id = int(raw_id)
                records[quest_id] = self._parse_record(quest_id, name, checks.get(quest_id), says.get(quest_id))
        # 对话查询缺名称、前置或选项资料时，不能把空目录当作已查全。
        self.list_complete = bool(records and checks) and say_root is not None
        self._records = records
        self._internal_counters = referenced_info_numbers - records.keys()
        self._entries = tuple(records[key] for key in sorted(records))

    @staticmethod
    def _parse_record(
        quest_id: int,
        name: str,
        check: ET.Element | None,
        say: ET.Element | None,
    ) -> QuestRecord:
        accept = _child(check, "0")
        completion = _child(check, "1")
        unsupported_accept: list[str] = []
        unsupported_completion: list[str] = []

        jobs = _indexed_integers(_child(accept, "job"))
        if jobs is None:
            jobs = frozenset()
            unsupported_accept.append("job")
        prerequisites = _prerequisites(_child(accept, "quest"))
        if prerequisites is None:
            prerequisites = ()
            unsupported_accept.append("quest")
        accept_item_values = _records(_child(accept, "item"), "id")
        if accept_item_values is None:
            accept_item_values = ()
            unsupported_accept.append("item")
        mob_values = _records(_child(completion, "mob"), "id")
        if mob_values is None:
            mob_values = ()
            unsupported_completion.append("mob")
        completion_item_values = _records(_child(completion, "item"), "id")
        if completion_item_values is None:
            completion_item_values = ()
            unsupported_completion.append("item")

        accept_known = {
            "npc",
            "job",
            "lvmin",
            "lvmax",
            "quest",
            "item",
            "normalAutoStart",
            "infoNumber",
            "startscript",
        }
        completion_known = {"npc", "mob", "item", "infoNumber", "endscript"}
        if accept is not None:
            unsupported_accept.extend(
                child.get("name", "") for child in accept if child.get("name", "") not in accept_known
            )
        if completion is not None:
            unsupported_completion.extend(
                child.get("name", "") for child in completion if child.get("name", "") not in completion_known
            )

        if _ambiguous_choice(say):
            unsupported_accept.append("sayChoice")
        accept_info_number = _integer(accept, "infoNumber")
        completion_info_number = _integer(completion, "infoNumber")
        return QuestRecord(
            quest_id=quest_id,
            name=name,
            start_npc=_integer(accept, "npc"),
            jobs=jobs,
            min_level=_integer(accept, "lvmin"),
            max_level=_integer(accept, "lvmax"),
            prerequisites=prerequisites,
            accept_items=tuple(ItemCondition(item_id, count) for item_id, count in accept_item_values),
            objectives=tuple(
                [Objective("mob", mob_id, count) for mob_id, count in mob_values]
                + [Objective("item", item_id, count) for item_id, count in completion_item_values]
            ),
            accept_unsupported=tuple(dict.fromkeys(unsupported_accept)),
            completion_unsupported=tuple(dict.fromkeys(unsupported_completion)),
            accept_info_numbers=frozenset(() if accept_info_number is None else (accept_info_number,)),
            completion_info_numbers=frozenset(() if completion_info_number is None else (completion_info_number,)),
        )

    def entries(self) -> tuple[QuestRecord, ...]:
        return self._entries

    def get(self, quest_id: int) -> QuestRecord | None:
        return self._records.get(quest_id)

    def is_internal_counter(self, quest_id: int) -> bool:
        return quest_id in self._internal_counters
