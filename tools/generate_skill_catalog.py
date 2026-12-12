"""Generate the V17 attack-skill catalog (id -> name) from client resources.

普查物理攻击名录，并为已有单体射程依据的物理和魔法技能提取每级 MP、攻击系数和弹药数。
资源中的攻击力不是有效射程；实际施放仍须由 hunt_range 按角色当前装备核验。
"""

import argparse
from pathlib import Path
import sys
from xml.etree.ElementTree import Element

from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory
from beidou_pilot.resources import load_resources

# 仅提取已有单体判定的技能；不把群攻、被动或召唤物的系数当作单体出手依据。
SINGLE_TARGET = (1001004, 2001004, 2001005, 3001004, 3001005, 4001344)


def single_target_rows(skill_root: Path) -> list[str]:
    directory = ImgDirectory(skill_root)
    rows = []
    for skill_id in SINGLE_TARGET:
        levels, _ = directory.read_tree((f"{skill_id // 10000}.img", "skill", str(skill_id), "level"))
        if levels is None:
            raise ValueError(f"missing skill {skill_id}")
        values = {int(level.get("name")): {f.get("name"): f.get("value") for f in level} for level in levels}
        rows.append(f"        [{skill_id}] = {{")
        for index in range(1, len(values) + 1):
            level = values[index]
            damage = int(level.get("damage") or level["mad"])
            bullets = int(level.get("bulletCount") or 1)
            power = damage * int(level.get("attackCount") or bullets)
            rows.append(f'            {{mp = {int(level["mpCon"])}, power = {power}, bullets = {bullets}}},')
        rows.append("        },")
    return rows


def attack_skill_ids(skill_root: Path) -> set[int]:
    directory = ImgDirectory(skill_root)
    result: set[int] = set()
    for path in sorted(skill_root.iterdir()):
        if path.suffix != ".img" or not path.stem.isdecimal():
            continue
        group, _ = directory.read_tree((path.name, "skill"))
        if group is None or group.tag != "imgdir":
            continue
        for item in group:
            skill_id = item.get("name", "")
            if not skill_id.isdecimal():
                continue
            level_dir = item.find("./imgdir[@name='level']")
            if level_dir is None:
                continue
            for level in level_dir:
                if not level.get("name", "").isdecimal():
                    continue
                for field in level:
                    if field.get("name") == "damage" and field.tag == "long":
                        value = int(field.get("value", "0"))
                        if value > 0:
                            result.add(int(skill_id))
                            break
                    if field.get("name") == "damage" and field.tag == "int":
                        if int(field.get("value", "0")) > 0:
                            result.add(int(skill_id))
                            break
    return result


def skill_names(string_root: Path) -> dict[int, str]:
    path = string_root / "Skill.img"
    if not path.is_file():
        return {}
    directory = ImgDirectory(string_root)
    group, _ = directory.read_tree(("Skill.img",))
    names: dict[int, str] = {}
    if group is None:
        return names
    for entry in group:
        key = entry.get("name", "")
        if not key.isdecimal():
            continue
        name = next((child.get("value") for child in entry if child.get("name") == "name"), None)
        if name:
            names[int(key)] = name
    return names


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client-root", required=True, type=Path)
    parser.add_argument("--output", type=Path, default=Path("bot/lib/v17_skill_catalog.lua"))
    options = parser.parse_args()
    try:
        data_root = load_resources(options.client_root).game_data
        attacks = attack_skill_ids(data_root / "Skill").union(SINGLE_TARGET)
        casts = single_target_rows(data_root / "Skill")
        names = skill_names(data_root / "String")
    except (ClientError, OSError, ValueError) as error:
        print(str(error), file=sys.stderr)
        return 1
    rows = sorted((skill_id, names[skill_id]) for skill_id in attacks if skill_id in names)
    lines = [
        "-- 由 tools/generate_skill_catalog.py 从 V17 客户端资源生成，不要手改。",
        "-- 数字键为候选攻击技能名；single 按技能 ID、等级索引已接入的单体技能消耗和相对攻击系数。",
        "return {",
        "    single = {",
        *casts,
        "    },",
    ]
    for skill_id, name in rows:
        escaped = name.replace("\\", "\\\\").replace('"', '\\"')
        lines.append(f'    [{skill_id}] = "{escaped}",')
    lines.append("}")
    lines.append("")
    options.output.write_text("\n".join(lines), encoding="utf-8")
    print(f"{options.output}: {len(rows)} attack skills")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
