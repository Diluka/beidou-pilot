#!/usr/bin/env python3
"""通过原生观察API读取角色金币与技能记录。"""

import argparse
import json
from typing import NotRequired, TypedDict, cast

from ..observations import observe_domain


class SkillVector(TypedDict):
    x: int
    y: int


class SkillRangeHints(TypedDict, total=False):
    range: int
    lt: SkillVector
    rb: SkillVector


class SkillResource(SkillRangeHints, total=False):
    x: int
    mpCon: int
    hpCon: int
    damage: int
    mad: int
    attackCount: int
    mobCount: int
    bulletCount: int
    bulletConsume: int


class SummonAttackRange(TypedDict, total=False):
    r: int
    sp: SkillVector
    lt: SkillVector
    rb: SkillVector


class LearnedSkill(TypedDict):
    level: int
    master_level: int | None
    name: NotRequired[str]
    resource: NotRequired[SkillResource]
    range_hints: NotRequired[SkillRangeHints]
    summon_attacks: NotRequired[dict[str, SummonAttackRange]]


class CharacterSnapshot(TypedDict):
    observed_at: str
    source: str
    readonly: bool
    character_id: int
    mesos: int | None
    mesos_checksum_valid: bool | None
    native_values_valid: bool
    skills: dict[str, LearnedSkill]
    skills_complete: bool
    skill_level_deltas: NotRequired[dict[str, int] | None]
    skill_level_deltas_complete: NotRequired[bool]
    skill_point_books: NotRequired[dict[str, int] | None]
    skill_point_books_complete: NotRequired[bool]
    beginner_skill_ids: NotRequired[list[int] | None]
    beginner_skill_points: NotRequired[int | None]
    unavailable: list[str]
    not_covered: list[str]
    read_seconds: float


def read_character() -> CharacterSnapshot:
    return cast(CharacterSnapshot, observe_domain("character"))


def main() -> None:
    argparse.ArgumentParser(description=__doc__).parse_args()
    print(json.dumps(read_character(), ensure_ascii=False))


if __name__ == "__main__":
    main()
