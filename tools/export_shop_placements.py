#!/usr/bin/env python3
"""Export static NPC placements from original client Map IMG resources.

The exporter only reads local original resources through the shared IMG parser.
It does not inspect shop inventories, connect to a live client or server, or
infer whether an NPC owns a shop.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
from typing import Iterable


_REPOSITORY_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(_REPOSITORY_ROOT / "cli"))

from beidou_pilot.errors import ClientError  # noqa: E402
from beidou_pilot.img_resources import ImgDirectory  # noqa: E402


class PlacementExportError(ValueError):
    """The requested source or normalized shops input is invalid."""


def _data_root(client_root: Path) -> Path:
    root = client_root.expanduser().resolve()
    data = root if root.name == "Data" else root / "Data"
    if not (data / "Map/Map").is_dir() and not (data / "Map002/Map").is_dir():
        raise PlacementExportError(f"原版地图目录不存在：{data}")
    return data


def _map_sources(data: Path) -> dict[int, Path]:
    sources: dict[int, Path] = {}
    for source_name in ("Map", "Map002"):
        map_root = data / source_name / "Map"
        if not map_root.is_dir():
            continue
        for path in map_root.glob("Map*/*.img"):
            if len(path.stem) == 9 and path.stem.isdecimal():
                sources[int(path.stem)] = path
    return sources


def _source_version(data: Path, sources: Iterable[Path]) -> str:
    manifest = hashlib.sha256()
    for path in sorted(sources, key=lambda candidate: candidate.relative_to(data).as_posix()):
        relative = path.relative_to(data).as_posix().encode()
        try:
            with path.open("rb") as stream:
                digest = hashlib.file_digest(stream, "sha256").digest()
        except OSError as error:
            raise PlacementExportError(f"原版地图文件无法计算指纹：{path}（{error}）") from error
        manifest.update(relative)
        manifest.update(b"\0")
        manifest.update(digest)
        manifest.update(b"\n")
    return manifest.hexdigest()


def _shop_npc_ids(path: Path) -> tuple[set[int], list[dict[str, object]]]:
    try:
        source = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise PlacementExportError(f"shops JSON 无法读取：{path}（{error}）") from error
    if not isinstance(source, dict) or not isinstance(source.get("shops"), list):
        raise PlacementExportError("shops JSON 必须是含 shops 数组的对象")

    npc_ids: set[int] = set()
    unreadable: list[dict[str, object]] = []
    for index, shop in enumerate(source["shops"]):
        if not isinstance(shop, dict):
            raise PlacementExportError(f"shops[{index}] 必须是对象")
        npc_id = shop.get("npc_id")
        if npc_id is None:
            unreadable.append(
                {
                    "shop_id": shop.get("shop_id"),
                    "npc_id": None,
                    "reason": "shop_npc_id_missing",
                }
            )
        elif not isinstance(npc_id, int) or isinstance(npc_id, bool):
            raise PlacementExportError(f"shops[{index}].npc_id 必须是整数或 null")
        else:
            npc_ids.add(npc_id)
    return npc_ids, unreadable


def export_placements(
    client_root: Path,
    *,
    shops: Path | None = None,
    library: Path | None = None,
) -> dict[str, object]:
    """Return deterministic static NPC placements and source-corpus version."""

    data = _data_root(client_root)
    sources = _map_sources(data)
    if not sources:
        raise PlacementExportError(f"原版地图目录没有可读取的 IMG：{data}")
    wanted, unreadable = _shop_npc_ids(shops) if shops is not None else (None, [])

    if library is not None:
        library = library.expanduser().resolve()
        if not library.is_file():
            raise PlacementExportError(f"IMG 解析库不存在：{library}")
        os.environ["BEIDOU_IMG_LIBRARY"] = str(library)

    parsers: dict[Path, ImgDirectory | None] = {}
    placements: list[dict[str, object]] = []
    maps_without_static_mobs: list[int] = []
    found: set[int] = set()
    for map_id, source in sorted(sources.items()):
        parser_root = source.parents[2]
        if parser_root not in parsers:
            try:
                parsers[parser_root] = ImgDirectory(parser_root)
            except ClientError as error:
                parsers[parser_root] = None
                unreadable.append(
                    {
                        "root": parser_root.relative_to(data).as_posix(),
                        "reason": "img_directory_unreadable",
                        "error": error.message,
                    }
                )
        parser = parsers[parser_root]
        if parser is None:
            continue
        parts = ("Map", source.parent.name, source.name, "life")
        try:
            life, _ = parser.read_tree(parts, canvases="none")
        except ClientError as error:
            unreadable.append(
                {
                    "map_id": map_id,
                    "source": source.relative_to(data).as_posix(),
                    "reason": "map_life_unreadable",
                    "error": error.message,
                }
            )
            continue
        if life is None:
            continue
        placement_count_before_map = len(placements)
        life_complete = True
        has_static_mobs = False
        for node in life:
            fields = {child.get("name"): child.get("value") for child in node}
            life_type = fields.get("type")
            if life_type == "m":
                has_static_mobs = True
                continue
            if life_type != "n":
                life_complete = False
                unreadable.append(
                    {
                        "map_id": map_id,
                        "source": source.relative_to(data).as_posix(),
                        "life_index": node.get("name"),
                        "reason": "life_type_unknown",
                    }
                )
                continue
            try:
                npc_id = int(fields["id"])
                x = int(fields["x"])
                y = int(fields["y"])
            except (KeyError, TypeError, ValueError):
                life_complete = False
                unreadable.append(
                    {
                        "map_id": map_id,
                        "source": source.relative_to(data).as_posix(),
                        "life_index": node.get("name"),
                        "reason": "npc_placement_invalid",
                    }
                )
                continue
            if wanted is not None and npc_id not in wanted:
                continue
            placements.append({"npc_id": npc_id, "map_id": map_id, "x": x, "y": y, "kind": "n"})
            found.add(npc_id)
        if len(placements) > placement_count_before_map and life_complete and not has_static_mobs:
            maps_without_static_mobs.append(map_id)

    unmatched = sorted(wanted - found) if wanted is not None else []
    placements.sort(key=lambda value: (value["npc_id"], value["map_id"], value["x"], value["y"]))
    unreadable.sort(key=lambda value: json.dumps(value, ensure_ascii=False, sort_keys=True))
    return {
        "version": _source_version(data, sources.values()),
        "provenance": {
            "root": "Data/{Map,Map002}/Map/Map*/*.img",
            "reader": "libbeidou-img",
        },
        "coverage": {
            "map_count": len(sources),
            "requested_npc_count": len(wanted) if wanted is not None else None,
            "matched_npc_count": len(found),
            "placement_count": len(placements),
            "maps_without_static_mobs": maps_without_static_mobs,
            "unmatched": unmatched,
            "unreadable": unreadable,
        },
        "placements": placements,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client-root", required=True, type=Path, help="原版客户端根目录或其 Data 目录")
    parser.add_argument("--output", required=True, type=Path, help="输出 JSON；必须位于原版客户端目录之外")
    parser.add_argument("--shops", type=Path, help="可选 normalized shops JSON，仅输出其中非空 npc_id")
    parser.add_argument("--library", type=Path, help="显式 libbeidou-img.so 路径")
    args = parser.parse_args(argv)

    try:
        data = _data_root(args.client_root)
        output = args.output.expanduser().resolve()
        if output == data or data in output.parents:
            raise PlacementExportError("输出不能写入原版客户端 Data 目录")
        result = export_placements(args.client_root, shops=args.shops, library=args.library)
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    except (PlacementExportError, ClientError, OSError) as error:
        print(f"NPC placement 导出失败：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
