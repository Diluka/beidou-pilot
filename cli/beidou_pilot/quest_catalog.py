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
    descriptions: tuple[str, ...]
    start_npc: int | None
    end_npc: int | None
    jobs: frozenset[int]
    min_level: int | None
    max_level: int | None
    prerequisites: tuple[Prerequisite, ...]
    accept_items: tuple[ItemCondition, ...]
    objectives: tuple[Objective, ...]
    referenced_mobs: tuple[int, ...]
    referenced_maps: tuple[int, ...]
    accept_answer: int | None
    accept_choice: str | None
    reject_answers: frozenset[int]
    accept_unsupported: tuple[str, ...]
    completion_unsupported: tuple[str, ...]
    accept_info_numbers: frozenset[int]
    completion_info_numbers: frozenset[int]
    auto_start: bool
    auto_complete: bool
    consumable_item_id: int | None = None

    @property
    def info_numbers(self) -> frozenset[int]:
        return self.accept_info_numbers | self.completion_info_numbers


class AmbiguousQuestName(LookupError):
    def __init__(self, name: str, matches: tuple[QuestRecord, ...]) -> None:
        self.name = name
        self.matches = matches
        super().__init__(f"任务名称 {name!r} 对应多个任务 ID：{', '.join(str(match.quest_id) for match in matches)}")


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
_MOB_REFERENCE = re.compile(r"#o0*(\d+)#")
_MAP_REFERENCE = re.compile(r"#m0*(\d+)#")
_FORMATTING = re.compile(r"#[beknr]")


def _say_choice(node: ET.Element | None) -> tuple[int | None, str | None, frozenset[int], bool]:
    stage = _child(node, "0")
    if stage is None:
        return None, None, frozenset(), False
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
    if not choices:
        return None, None, reject_answers, False
    accepted = [(answer, text) for answer, text in choices if answer not in reject_answers]
    if len(accepted) != 1 or not accepted[0][1]:
        return None, None, reject_answers, True
    answer, text = accepted[0]
    return answer, text, reject_answers, False


class QuestCatalog:
    """Load and validate Quest IMG records once, then expose typed lookups."""

    def __init__(self, client_root: Path) -> None:
        quest_directory = load_resources(client_root).game_data.resolve() / "Quest"

        def load(filename: str) -> ET.Element | None:
            path = quest_directory / filename
            if not path.is_file():
                return None
            tree, _ = ImgDirectory(path, single_file=True).read_tree((), canvases="none", reference_root=quest_directory)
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
                records[quest_id] = self._parse_record(quest_id, name, info, checks.get(quest_id), says.get(quest_id))
        self._records = records
        self._internal_counters = referenced_info_numbers - records.keys()
        by_name: dict[str, list[QuestRecord]] = {}
        for record in records.values():
            by_name.setdefault(record.name, []).append(record)
        self._by_name = {
            name: tuple(sorted(matches, key=lambda record: record.quest_id)) for name, matches in by_name.items()
        }
        self._entries = tuple(
            record for quest_id, record in sorted(records.items()) if quest_id not in self._internal_counters
        )

    @staticmethod
    def _parse_record(
        quest_id: int,
        name: str,
        info: ET.Element,
        check: ET.Element | None,
        say: ET.Element | None,
    ) -> QuestRecord:
        descriptions = tuple(
            child.get("value", "")
            for child in sorted(
                (child for child in info if child.tag == "string" and child.get("name", "").isdecimal()),
                key=lambda child: int(child.attrib["name"]),
            )
        )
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

        # Only infer a use action from the completion failure prompt, never from
        # a missing count alone. Keep unknown or ambiguous language unsupported.
        consumable_item_id = None
        item_node = _child(completion, "item")
        stop_item = _child(_child(_child(say, "1"), "stop"), "item")
        if item_node is not None and item_node.tag == "imgdir" and len(item_node) == 1:
            entry = item_node[0]
            item_id = _integer(entry, "id")
            if entry.tag == "imgdir" and _child(entry, "count") is None and item_id is not None and 2000000 <= item_id < 3000000 and stop_item is not None:
                texts = [child.get("value", "") for child in stop_item if child.tag == "string"]
                text = texts[0] if len(texts) == 1 and len(stop_item) == 1 else ""
                references = {int(value) for value in re.findall(r"#[ti]\s*(\d+)#", text)}
                plain = re.sub(r"#t\s*\d+#", "物品", text)
                plain = re.sub(r"#[beknr]", "", plain)
                forbidden = re.search(r"或者|或|不要|不能|不必|无需|别吃|别喝|别用|不可|禁止|扔|丢|交给|交付|带回|拿回|如果|假如|曾经|已经", plain)
                first = re.split(r"[。！？!?\n]", plain, maxsplit=1)[0].strip()
                referenced = references == {item_id} and re.fullmatch(
                    r"(?:把(?:我给你的)?物品(?:全部)?(?:吃掉|喝掉|喝下)|请(?:赶紧)?(?:服用|吃掉|喝掉|喝下|使用)物品)(?:吧)?", first
                )
                description = _string(info, "1") or ""
                description_refs = {int(value) for value in re.findall(r"#[ti]\s*(\d+)#", description)}
                description_conflict = re.search(
                    r"不要|不能|不必|无需|别吃|别喝|别用|不可|禁止|或者|或|地图|地点|指定|附近|面前|进度|次数|之后才能|对着|给予|交给|扔|丢|#m\d+#", description
                )
                referenced = referenced and (not description_refs or description_refs == {item_id})
                demonstrative = not references and (not description_refs or description_refs == {item_id}) and re.fullmatch(
                    r"(?:别舍不得喝，)?请(?:赶紧)?(?:服用|喝掉|喝下)这瓶药水(?:吧)?", first
                ) and re.search(
                    r"(?:药水.{0,15}(?:喝下|服用)|(?:喝下|服用).{0,15}药水|双击药水)", description
                )
                if not forbidden and not description_conflict and (referenced or demonstrative):
                    consumable_item_id = item_id

        accept_answer, accept_choice, reject_answers, ambiguous_choice = _say_choice(say)
        if ambiguous_choice:
            unsupported_accept.append("sayChoice")
        accept_info_number = _integer(accept, "infoNumber")
        completion_info_number = _integer(completion, "infoNumber")
        return QuestRecord(
            quest_id=quest_id,
            name=name,
            descriptions=descriptions,
            start_npc=_integer(accept, "npc"),
            end_npc=_integer(completion, "npc"),
            jobs=jobs,
            min_level=_integer(accept, "lvmin"),
            max_level=_integer(accept, "lvmax"),
            prerequisites=prerequisites,
            accept_items=tuple(ItemCondition(item_id, count) for item_id, count in accept_item_values),
            objectives=tuple(
                [Objective("mob", mob_id, count) for mob_id, count in mob_values]
                + [Objective("item", item_id, count) for item_id, count in completion_item_values]
            ),
            referenced_mobs=tuple(
                sorted({int(value) for text in descriptions for value in _MOB_REFERENCE.findall(text)})
            ),
            referenced_maps=tuple(
                sorted({int(value) for text in descriptions for value in _MAP_REFERENCE.findall(text)})
            ),
            accept_answer=accept_answer,
            accept_choice=accept_choice,
            reject_answers=reject_answers,
            accept_unsupported=tuple(dict.fromkeys(unsupported_accept)),
            completion_unsupported=tuple(dict.fromkeys(unsupported_completion)),
            accept_info_numbers=frozenset(() if accept_info_number is None else (accept_info_number,)),
            completion_info_numbers=frozenset(() if completion_info_number is None else (completion_info_number,)),
            auto_start=bool(_integer(info, "autoStart")),
            auto_complete=bool(_integer(info, "autoComplete")),
            consumable_item_id=consumable_item_id,
        )

    def entries(self) -> tuple[QuestRecord, ...]:
        return self._entries

    def get(self, quest_id: int) -> QuestRecord | None:
        return self._records.get(quest_id)

    def resolve_name(self, name: str) -> QuestRecord | None:
        matches = self._by_name.get(name, ())
        if len(matches) > 1:
            raise AmbiguousQuestName(name, matches)
        return matches[0] if matches else None

    def is_internal_counter(self, quest_id: int) -> bool:
        return quest_id in self._internal_counters
