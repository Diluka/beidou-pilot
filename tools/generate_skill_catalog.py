"""Generate the V17 attack-skill catalog (id -> name) from client resources.

分类规则：技能任一级别记录带正的 `damage` 字段才算攻击技能；名称取自
Data/String/Skill.img 的 `name` 字段。输出供 Bot/Web 的技能选择列表使用。
"""

import argparse
from pathlib import Path
import sys
from xml.etree.ElementTree import Element

from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory
from beidou_pilot.resources import load_resources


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
        attacks = attack_skill_ids(data_root / "Skill")
        names = skill_names(data_root / "String")
    except (ClientError, OSError) as error:
        print(str(error), file=sys.stderr)
        return 1
    rows = sorted((skill_id, names[skill_id]) for skill_id in attacks if skill_id in names)
    lines = [
        "-- 由 tools/generate_skill_catalog.py 从 V17 客户端资源生成，不要手改。",
        "-- 只包含攻击技能（任一级别 damage > 0），值为技能名。",
        "return {",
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
