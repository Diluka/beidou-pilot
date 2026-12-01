#!/usr/bin/env python3
"""Build and query a deterministic, versioned NPC shop index.

The builder consumes normalized JSON exports.  It does not inspect game assets or
infer shop contents, entry kinds, purchasing behavior, or NPC placements.
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile
from typing import Mapping


SCHEMA = "beidou-pilot.shop-index"
SCHEMA_VERSION = 1
ENTRY_KINDS = ("ordinary", "scripted", "dynamic", "unknown")
BUY_STATUSES = ("yes", "no", "unknown")
PLACEMENT_MATCHES = ("matched", "npc_id_null", "npc_not_placed")
INDEX_NAMES = ("by_item", "by_shop", "by_inventory_type", "by_map")


class ShopIndexError(ValueError):
    """The normalized source or generated index violates its schema."""


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _canonical_bytes(value: object) -> bytes:
    try:
        return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    except TypeError as error:
        raise ShopIndexError(f"JSON value is not serializable: {error}") from error


def _sha256(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def _validate_shop_source(source: object) -> dict:
    if not isinstance(source, Mapping):
        raise ShopIndexError("shop source must be a JSON object")
    version = source.get("version")
    shops = source.get("shops")
    if not isinstance(version, str):
        raise ShopIndexError("shop source version must be a string")
    if not isinstance(shops, list):
        raise ShopIndexError("shop source shops must be a list")
    for field in ("provenance", "coverage"):
        if field in source and not isinstance(source[field], dict):
            raise ShopIndexError(f"shop source {field} must be an object")

    for index, shop in enumerate(shops):
        prefix = f"shops[{index}]"
        if not isinstance(shop, dict):
            raise ShopIndexError(f"{prefix} must be an object")
        if not _is_int(shop.get("shop_id")):
            raise ShopIndexError(f"{prefix}.shop_id must be an integer")
        if shop.get("npc_id") is not None and not _is_int(shop.get("npc_id")):
            raise ShopIndexError(f"{prefix}.npc_id must be an integer or null")
        if shop.get("entry") not in ENTRY_KINDS:
            raise ShopIndexError(f"{prefix}.entry must be one of {ENTRY_KINDS}")
        item_ids = shop.get("item_ids")
        if item_ids is not None and (
            not isinstance(item_ids, list) or any(not _is_int(item_id) for item_id in item_ids)
        ):
            raise ShopIndexError(f"{prefix}.item_ids must be a list of integers or null")
        buys = shop.get("buys")
        if not isinstance(buys, dict):
            raise ShopIndexError(f"{prefix}.buys must be an object")
        if buys.get("status") not in BUY_STATUSES:
            raise ShopIndexError(f"{prefix}.buys.status must be one of {BUY_STATUSES}")
        inventory_types = buys.get("inventory_types")
        if inventory_types is not None and (
            not isinstance(inventory_types, list)
            or any(not _is_int(inventory_type) for inventory_type in inventory_types)
        ):
            raise ShopIndexError(f"{prefix}.buys.inventory_types must be a list of integers or null")
        limits = buys.get("limits")
        if not isinstance(limits, list) or any(not isinstance(limit, str) for limit in limits):
            raise ShopIndexError(f"{prefix}.buys.limits must be a list of strings")
    return dict(source)


def _validate_placements_source(source: object | None) -> dict | None:
    if source is None:
        return None
    if not isinstance(source, Mapping):
        raise ShopIndexError("placements source must be a JSON object")
    version = source.get("version")
    placements = source.get("placements")
    if not isinstance(version, str):
        raise ShopIndexError("placements source version must be a string")
    if not isinstance(placements, list):
        raise ShopIndexError("placements source placements must be a list")
    for field in ("provenance", "coverage"):
        if field in source and not isinstance(source[field], dict):
            raise ShopIndexError(f"placements source {field} must be an object")
    for index, placement in enumerate(placements):
        prefix = f"placements[{index}]"
        if not isinstance(placement, dict):
            raise ShopIndexError(f"{prefix} must be an object")
        for field in ("npc_id", "map_id", "x", "y"):
            if not _is_int(placement.get(field)):
                raise ShopIndexError(f"{prefix}.{field} must be an integer")
        if "kind" in placement and placement["kind"] is not None and not isinstance(placement["kind"], str):
            raise ShopIndexError(f"{prefix}.kind must be a string or null")
    return dict(source)


def build_index(
    shop_source: Mapping,
    placements_source: Mapping | None = None,
    *,
    shop_source_sha256: str | None = None,
    placements_source_sha256: str | None = None,
) -> dict:
    """Validate normalized sources and return a deterministic index object.

    When explicit digests are omitted, the digest covers the canonical JSON value.
    File-based callers should pass digests of the exact source bytes instead.
    """

    shop_source = _validate_shop_source(shop_source)
    placements_source = _validate_placements_source(placements_source)
    if shop_source_sha256 is None:
        shop_source_sha256 = _sha256(_canonical_bytes(shop_source))
    if placements_source is not None and placements_source_sha256 is None:
        placements_source_sha256 = _sha256(_canonical_bytes(placements_source))
    if placements_source is None and placements_source_sha256 is not None:
        raise ShopIndexError("placements_source_sha256 requires a placements source")
    for name, digest in (
        ("shop_source_sha256", shop_source_sha256),
        ("placements_source_sha256", placements_source_sha256),
    ):
        if digest is not None and (
            len(digest) != 64 or any(character not in "0123456789abcdef" for character in digest)
        ):
            raise ShopIndexError(f"{name} must be a lowercase SHA256 hex digest or null")

    placement_entries = deepcopy(placements_source["placements"]) if placements_source is not None else []
    placements_by_npc: dict[int, list[dict]] = defaultdict(list)
    for placement in placement_entries:
        placements_by_npc[placement["npc_id"]].append(
            {
                "map_id": placement["map_id"],
                "x": placement["x"],
                "y": placement["y"],
                "kind": placement.get("kind"),
            }
        )

    by_item: dict[int, list[int]] = defaultdict(list)
    by_shop: dict[int, list[int]] = defaultdict(list)
    by_inventory_type: dict[int, list[int]] = defaultdict(list)
    by_map: dict[int, list[int]] = defaultdict(list)
    entry_counts = Counter({kind: 0 for kind in ENTRY_KINDS})
    buys_status_counts = Counter({status: 0 for status in BUY_STATUSES})
    inventory_type_counts: Counter[int] = Counter()
    records = []
    unmatched_shop_entries = []

    for source_index, source_shop in enumerate(shop_source["shops"]):
        shop = deepcopy(source_shop)
        npc_id = shop["npc_id"]
        matched_placements = deepcopy(placements_by_npc.get(npc_id, [])) if npc_id is not None else []
        if npc_id is None:
            placement_match = "npc_id_null"
        elif matched_placements:
            placement_match = "matched"
        else:
            placement_match = "npc_not_placed"
        record = {
            "source_index": source_index,
            "shop": shop,
            "placements": matched_placements,
            "placement_match": placement_match,
        }
        records.append(record)

        by_shop[shop["shop_id"]].append(source_index)
        for item_id in dict.fromkeys(shop["item_ids"] or []):
            by_item[item_id].append(source_index)
        if shop["buys"]["status"] == "yes":
            for inventory_type in dict.fromkeys(shop["buys"]["inventory_types"] or []):
                by_inventory_type[inventory_type].append(source_index)
                inventory_type_counts[inventory_type] += 1
        for map_id in dict.fromkeys(placement["map_id"] for placement in matched_placements):
            by_map[map_id].append(source_index)

        entry_counts[shop["entry"]] += 1
        buys_status_counts[shop["buys"]["status"]] += 1
        if placement_match != "matched":
            unmatched_shop_entries.append(
                {
                    "source_index": source_index,
                    "shop_id": shop["shop_id"],
                    "npc_id": npc_id,
                    "reason": placement_match,
                }
            )

    shop_npc_ids = {shop["npc_id"] for shop in shop_source["shops"] if shop["npc_id"] is not None}
    unmatched_placements = [
        {"source_index": source_index, "placement": deepcopy(placement)}
        for source_index, placement in enumerate(placement_entries)
        if placement["npc_id"] not in shop_npc_ids
    ]
    multiple_shop_entries = [
        {
            "shop_id": shop_id,
            "source_indexes": source_indexes,
            "entries": [records[source_index]["shop"]["entry"] for source_index in source_indexes],
        }
        for shop_id, source_indexes in sorted(by_shop.items())
        if len(source_indexes) > 1
    ]

    def ordered(index: dict[int, list[int]]) -> dict[str, list[int]]:
        return {str(key): values for key, values in sorted(index.items())}

    return {
        "schema": SCHEMA,
        "schema_version": SCHEMA_VERSION,
        "source_versions": {
            "shops": shop_source["version"],
            "placements": placements_source["version"] if placements_source is not None else None,
        },
        "source_sha256": {"shops": shop_source_sha256, "placements": placements_source_sha256},
        "source_metadata": {
            "shops": {key: deepcopy(shop_source[key]) for key in ("provenance", "coverage") if key in shop_source},
            "placements": (
                {
                    key: deepcopy(placements_source[key])
                    for key in ("provenance", "coverage")
                    if key in placements_source
                }
                if placements_source is not None
                else None
            ),
        },
        "records": records,
        "placements": placement_entries,
        "indexes": {
            "by_item": ordered(by_item),
            "by_shop": ordered(by_shop),
            "by_inventory_type": ordered(by_inventory_type),
            "by_map": ordered(by_map),
        },
        "coverage": {
            "indexed_fields": ["item_id", "shop_id", "buy_inventory_type", "map_id"],
            "shop_entry_count": len(records),
            "placement_count": len(placement_entries),
            "matched_shop_entry_count": len(records) - len(unmatched_shop_entries),
            "entry_counts": dict(entry_counts),
            "buys_status_counts": dict(buys_status_counts),
            "inventory_type_counts": {str(key): value for key, value in sorted(inventory_type_counts.items())},
            "source_coverage": {
                "shops": deepcopy(shop_source.get("coverage")),
                "placements": (deepcopy(placements_source.get("coverage")) if placements_source is not None else None),
            },
            "multiple_shop_entries": multiple_shop_entries,
            "unmatched_shop_entries": unmatched_shop_entries,
            "unmatched_placements": unmatched_placements,
        },
    }


def _validate_index(index: object) -> dict:
    if not isinstance(index, dict):
        raise ShopIndexError("shop index must be a JSON object")
    if index.get("schema") != SCHEMA:
        raise ShopIndexError(f"unsupported shop index schema: {index.get('schema')!r}")
    if index.get("schema_version") != SCHEMA_VERSION:
        raise ShopIndexError(f"unsupported shop index schema_version: {index.get('schema_version')!r}")
    records = index.get("records")
    indexes = index.get("indexes")
    if not isinstance(records, list) or not isinstance(indexes, dict):
        raise ShopIndexError("shop index records/indexes are missing")
    if set(indexes) != set(INDEX_NAMES):
        raise ShopIndexError(f"shop index indexes must be exactly {INDEX_NAMES}")
    for source_index, record in enumerate(records):
        if not isinstance(record, dict) or record.get("source_index") != source_index:
            raise ShopIndexError(f"records[{source_index}] has an invalid source_index")
        _validate_shop_source({"version": "index", "shops": [record.get("shop")]})
        if record.get("placement_match") not in PLACEMENT_MATCHES:
            raise ShopIndexError(f"records[{source_index}] has an invalid placement_match")
        placements = record.get("placements")
        if not isinstance(placements, list):
            raise ShopIndexError(f"records[{source_index}].placements must be a list")
        for placement_index, placement in enumerate(placements):
            if not isinstance(placement, dict) or set(placement) != {"map_id", "x", "y", "kind"}:
                raise ShopIndexError(
                    f"records[{source_index}].placements[{placement_index}] must contain map_id, x, y, kind"
                )
            for field in ("map_id", "x", "y"):
                if not _is_int(placement[field]):
                    raise ShopIndexError(
                        f"records[{source_index}].placements[{placement_index}].{field} must be an integer"
                    )
            if placement["kind"] is not None and not isinstance(placement["kind"], str):
                raise ShopIndexError(
                    f"records[{source_index}].placements[{placement_index}].kind must be a string or null"
                )
    for name in INDEX_NAMES:
        table = indexes[name]
        if not isinstance(table, dict):
            raise ShopIndexError(f"indexes.{name} must be an object")
        for key, source_indexes in table.items():
            try:
                if str(int(key)) != key:
                    raise ValueError
            except (TypeError, ValueError) as error:
                raise ShopIndexError(f"indexes.{name} has a non-integer key: {key!r}") from error
            if not isinstance(source_indexes, list) or any(
                not _is_int(source_index) or source_index < 0 or source_index >= len(records)
                for source_index in source_indexes
            ):
                raise ShopIndexError(f"indexes.{name}[{key!r}] contains an invalid record reference")
    for field in ("source_versions", "source_sha256", "source_metadata", "placements", "coverage"):
        expected = dict if field != "placements" else list
        if not isinstance(index.get(field), expected):
            raise ShopIndexError(f"shop index {field} is missing or invalid")
    return index


def load_index(path: str | Path) -> dict:
    """Load a generated index without inspecting either normalized source."""

    return _validate_index(json.loads(Path(path).read_text(encoding="utf-8")))


def write_index(
    shop_path: str | Path,
    output_path: str | Path,
    placements_path: str | Path | None = None,
) -> dict:
    """Build an index from JSON files and write stable, newline-terminated JSON."""

    output = Path(output_path)
    sources = {Path(path).resolve() for path in (shop_path, placements_path) if path is not None}
    if output.resolve() in sources:
        raise ShopIndexError("index output cannot overwrite a source file")
    shop_bytes = Path(shop_path).read_bytes()
    shop_source = json.loads(shop_bytes.decode("utf-8"))
    placements_bytes = Path(placements_path).read_bytes() if placements_path is not None else None
    placements_source = json.loads(placements_bytes.decode("utf-8")) if placements_bytes is not None else None
    index = build_index(
        shop_source,
        placements_source,
        shop_source_sha256=_sha256(shop_bytes),
        placements_source_sha256=_sha256(placements_bytes) if placements_bytes is not None else None,
    )
    with NamedTemporaryFile(
        dir=output.parent, prefix=f".{output.name}.", mode="w", encoding="utf-8", delete=False
    ) as file:
        staged = Path(file.name)
        try:
            json.dump(index, file, ensure_ascii=False, indent=2, sort_keys=True)
            file.write("\n")
            file.close()
            staged.replace(output)
        finally:
            staged.unlink(missing_ok=True)
    return index


def query_index(
    index: Mapping,
    *,
    item_id: int | None = None,
    shop_id: int | None = None,
    inventory_type: int | None = None,
    map_id: int | None = None,
) -> list[dict]:
    """Return source records matching exactly one supported index key."""

    index = _validate_index(index)
    selections = {
        "by_item": item_id,
        "by_shop": shop_id,
        "by_inventory_type": inventory_type,
        "by_map": map_id,
    }
    selected = [(name, value) for name, value in selections.items() if value is not None]
    if len(selected) != 1:
        raise ShopIndexError("query requires exactly one of item_id, shop_id, inventory_type, or map_id")
    name, value = selected[0]
    if not _is_int(value):
        raise ShopIndexError("query value must be an integer")
    return [index["records"][source_index] for source_index in index["indexes"][name].get(str(value), [])]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    build_parser = subparsers.add_parser("build", help="build an index from normalized JSON exports")
    build_parser.add_argument("--shops", type=Path, required=True, help="versioned normalized shop JSON")
    build_parser.add_argument("--placements", type=Path, help="optional versioned NPC placement JSON")
    build_parser.add_argument("--output", type=Path, required=True, help="generated index JSON")

    query_parser = subparsers.add_parser("query", help="query an existing generated index")
    query_parser.add_argument("index", type=Path)
    query_group = query_parser.add_mutually_exclusive_group(required=True)
    query_group.add_argument("--item", type=int, dest="item_id")
    query_group.add_argument("--shop", type=int, dest="shop_id")
    query_group.add_argument("--inventory-type", type=int)
    query_group.add_argument("--map", type=int, dest="map_id")

    report_parser = subparsers.add_parser("report", help="print source identity and coverage")
    report_parser.add_argument("index", type=Path)

    args = parser.parse_args(argv)
    try:
        if args.command == "build":
            index = write_index(args.shops, args.output, args.placements)
            result = {
                "output": str(args.output),
                "source_sha256": index["source_sha256"],
                "coverage": index["coverage"],
            }
        elif args.command == "query":
            result = query_index(
                load_index(args.index),
                item_id=args.item_id,
                shop_id=args.shop_id,
                inventory_type=args.inventory_type,
                map_id=args.map_id,
            )
        else:
            index = load_index(args.index)
            result = {
                "schema": index["schema"],
                "schema_version": index["schema_version"],
                "source_versions": index["source_versions"],
                "source_sha256": index["source_sha256"],
                "coverage": index["coverage"],
            }
    except (OSError, UnicodeError, json.JSONDecodeError, ShopIndexError) as error:
        print(f"shop index error: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
