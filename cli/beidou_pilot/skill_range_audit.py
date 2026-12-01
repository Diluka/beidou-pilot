"""Inventory spatial hints from the configured client assets without inferring hit rules."""

import argparse
import json
import sys
from pathlib import Path
from xml.etree.ElementTree import Element

from .errors import ClientError
from .img_resources import ImgDirectory
from .resources import load_resources


def range_hints(node: Element) -> dict:
    fields = {child.get("name"): child for child in node if child.get("name") in {"range", "lt", "rb"}}
    distance = fields.get("range")
    left_top, right_bottom = fields.get("lt"), fields.get("rb")
    has_distance = distance is not None and distance.tag in {"long", "double"} and "value" in distance.attrib
    has_box = all(
        corner is not None and corner.tag == "vector" and {"x", "y"} <= corner.attrib.keys()
        for corner in (left_top, right_bottom)
    )
    return {
        "has_distance_hint": has_distance,
        "has_box_hint": has_box,
        "fields": {
            name: {"type": field.tag, **{k: v for k, v in field.attrib.items() if k not in {"name", "sourceOrder"}}}
            for name, field in fields.items()
        },
    }


def inventory(skill_root: Path) -> dict:
    entries = sorted(path for path in skill_root.iterdir() if path.suffix == ".img" and path.is_file())
    directory = ImgDirectory(skill_root)
    skills, unparsed_groups, unparsed_entries, other_images = [], [], [], []
    for path in entries:
        if not path.stem.isdecimal():
            other_images.append(path.name)
            continue
        group, _ = directory.read_tree((path.name, "skill"))
        if group is None or group.tag != "imgdir":
            unparsed_groups.append(path.name)
            continue
        for item in group:
            skill_id = item.get("name", "")
            if not skill_id.isdecimal():
                unparsed_entries.append({"image": path.name, "name": skill_id})
                continue
            level_dir = item.find("./imgdir[@name='level']")
            levels = sorted(
                (row for row in level_dir if row.get("name", "").isdecimal()) if level_dir is not None else (),
                key=lambda row: int(row.get("name", "0")),
            )
            root_hints = range_hints(item)
            level_hints = [{"level": int(row.get("name", "0")), **range_hints(row)} for row in levels]
            hints = (root_hints, *level_hints)
            has_distance = any(row["has_distance_hint"] for row in hints)
            has_box = any(row["has_box_hint"] for row in hints)
            skills.append({
                "skill_id": int(skill_id),
                "image": path.name,
                "range_evidence": "resource_hint" if has_distance or has_box else "unknown",
                "has_distance_hint": has_distance,
                "has_box_hint": has_box,
                "root": root_hints,
                "levels": level_hints,
            })
    skills.sort(key=lambda row: (row["skill_id"], row["image"]))
    return {
        "schema": 1,
        "group_images": len(entries) - len(other_images),
        "non_group_images": other_images,
        "unparsed_groups": unparsed_groups,
        "unparsed_entries": unparsed_entries,
        "skills": skills,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client-root", required=True, type=Path)
    options = parser.parse_args()
    try:
        result = inventory(load_resources(options.client_root).game_data / "Skill")
    except (ClientError, OSError) as error:
        print(str(error), file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False, sort_keys=True, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
