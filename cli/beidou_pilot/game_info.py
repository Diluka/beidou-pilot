"""导演和 MCP 共用的原版 IMG 批量查询；不使用角色、服务端或现场状态。"""

from functools import cache
import json
import os
from pathlib import Path
import re
import sys

from .catalog import Catalog, _EQUIPMENT_REQUIREMENTS, _EQUIPMENT_STATS, item_table
from .errors import ClientError, JsonObject, JsonValue

_CATEGORIES = {"Eqp": "equipment", "Consume": "consume", "Ins": "install", "Etc": "etc", "Cash": "cash", "Pet": "pet"}
_MONSTER = {
    "level": "level",
    "maxHp": "maxHP",
    "maxMp": "maxMP",
    "exp": "exp",
    "weaponAttack": "PADamage",
    "weaponDefense": "PDDamage",
    "magicAttack": "MADamage",
    "magicDefense": "MDDamage",
}
_STATS = {re.sub(r"_(.)", lambda m: m[1].upper(), key): value for key, value in _EQUIPMENT_STATS.items()}
_REQUIREMENTS = {"jobMask" if key == "job" else key: value for key, value in _EQUIPMENT_REQUIREMENTS.items()}
_EFFECTS = {"hp": "hp", "mp": "mp", "hpPercent": "hpR", "mpPercent": "mpR"}
_READ_ERRORS = (ClientError, OSError, ValueError, KeyError, RecursionError)


def _integers(fields: JsonValue, mapping: dict[str, str]) -> JsonObject:
    if not isinstance(fields, dict):
        return {}
    return {key: fields[src] for key, src in mapping.items() if type(fields.get(src)) is int}


def _text(value: JsonValue) -> str:
    return " ".join(value.replace(r"\r", " ").replace(r"\n", " ").split()) if isinstance(value, str) else ""


def _description(result: JsonObject, value: JsonValue) -> bool:
    description = _text(value)
    if description:
        result["description"] = description[:256]
    return len(description) <= 256


def _project(kind: str, identifier: int, record: JsonObject, detail: JsonObject) -> tuple[JsonObject | None, bool]:
    """只投影原版明确提供的字段，不使用装备实例投影中的默认值。"""
    name = _text(record.get("mapName" if kind == "map" else "name"))
    result: JsonObject = {"id": identifier, "name": name[:128] or None}
    complete = bool(name) and len(name) <= 128 and not detail["unavailable"]
    info = detail["info"]
    if kind == "monster":
        result.update(_integers(info, _MONSTER))
        for key, flag in _integers(info, {"boss": "boss", "undead": "undead"}).items():
            if flag in (0, 1):
                result[key] = bool(flag)
    elif kind == "item":
        result["category"] = _CATEGORIES[item_table(identifier)]
        complete &= bool(info or detail["spec"])
        complete &= _description(result, record.get("desc") or record.get("Desc"))
        result.update(_integers(info, {"basePrice": "price", "slotMax": "slotMax"}))
        if result["category"] == "equipment":
            result.update(_integers(info, {"attackSpeed": "attackSpeed", "upgradeSlots": "tuc"}))
        for key, fields, mapping in (
            ("requirements", info, _REQUIREMENTS),
            ("stats", info, _STATS),
            ("effects", detail["spec"], _EFFECTS),
        ):
            if values := _integers(fields, mapping):
                result[key] = values
    else:
        complete &= _description(result, record.get("mapDesc"))
        if street := _text(record.get("streetName")):
            result["streetName"] = street[:128]
            complete &= len(street) <= 128
        if detail["geometry_source"]:
            for key in ("monsters", "npcs"):
                entities = {row["id"]: _text(row["name"]) for row in detail[key]}
                complete &= len(entities) <= 12 and all(0 < len(label) <= 128 for label in entities.values())
                result[key] = [{"id": i, "name": entities[i][:128] or None} for i in sorted(entities)[:12]]
    if not name and not info and not detail.get("spec") and not detail.get("geometry_source"):
        return None, False
    return result, complete


def _matches(records: dict[int, list[JsonObject]], kind: str, query: str) -> tuple[str, dict[int, JsonObject]]:
    if query.isdecimal():
        identifier = int(query)
        valid = item_table(identifier) is not None if kind == "item" else identifier <= 999_999_999
        return "id", {identifier: records.get(identifier, [{}])[0]} if valid else {}
    exact, partial = {}, {}
    target = query.casefold()
    for identifier, aliases in records.items():
        for row in aliases:
            name = _text(row.get("mapName" if kind == "map" else "name")).casefold()
            if target in name:
                (exact if name == target else partial).setdefault(identifier, row)
    return ("exact", exact) if exact else ("partial", partial)


def lookup_batch(catalog: Catalog, requests: list[JsonValue]) -> list[JsonObject | None]:
    """缓存只在本批有效；同一编号经文本和数字命中时也只读一次模板。"""
    indexes = cache(catalog.name_index)
    readers = {"monster": cache(catalog.monster), "item": cache(catalog.item), "map": cache(catalog.map)}
    map_name, item_name = cache(catalog.map_name), cache(catalog.item_name)

    @cache
    def book(identifier: int) -> tuple[JsonObject, bool]:
        result: JsonObject = {}
        try:
            chapter, complete = catalog.monster_book(identifier)
            complete &= _description(result, chapter.get("episode"))
            for key, field, label in (("map", "maps", map_name), ("reward", "rewards", item_name)):
                if ids := chapter.get(key):
                    complete &= len(ids) <= 20
                    rows: list[JsonValue] = []
                    for i in ids[:20]:
                        name = _text(label(i))
                        complete &= 0 < len(name) <= 128
                        rows.append({"id": i, "name": name[:128] or None})
                    result[field] = rows
        except _READ_ERRORS:
            # 图鉴不可读不应丢掉已核实的怪物属性。
            return result, False
        return result, complete

    @cache
    def names(kind: str, table: str | None) -> tuple[dict[int, list[JsonObject]], bool]:
        if kind != "item":
            return indexes("Map" if kind == "map" else "Mob")
        # 按编号仅依赖所在栏；按名称需查全栏。Eqp 中的脸型、发型不是装备道具。
        tables = (table,) if table else _CATEGORIES
        records: dict[int, list[JsonObject]] = {}
        complete = True
        for table in tables:
            index, known = indexes(table)
            complete &= known
            records.update((i, rows) for i, rows in index.items() if item_table(i) == table)
        return records, complete

    def lookup(kind: str, query: str) -> JsonObject | None:
        table = item_table(int(query)) if kind == "item" and query.isdecimal() else None
        records, complete = names(kind, table)
        match, matches = _matches(records, kind, query)
        items: list[JsonValue] = []
        for identifier in sorted(matches)[:5]:
            item, known = _project(kind, identifier, matches[identifier], readers[kind](identifier))
            if item is not None:
                if kind == "monster":
                    chapter, intact = book(identifier)
                    if chapter:
                        item["book"] = chapter
                    complete &= intact
                items.append(item)
                complete &= known
        if not items and not records:
            return None
        return {
            "kind": kind,
            "query": query,
            "match": match if items else "none",
            "complete": complete and len(matches) <= 5,
            "omitted": max(0, len(matches) - 5),
            "items": items,
        }

    results: list[JsonObject | None] = []
    resolved: dict[tuple[str, str], JsonObject | None] = {}
    for entry in requests:
        if (
            not isinstance(entry, dict)
            or entry.keys() != {"kind", "query"}
            or not isinstance(kind := entry["kind"], str)
            or kind not in readers
            or not isinstance(query := entry["query"], str)
            or re.search(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]", query)
            or not 1 <= len(query.strip()) <= 64
        ):
            results.append(None)
            continue
        key = (kind, query.strip())
        if key not in resolved:
            try:
                resolved[key] = lookup(*key)
            except _READ_ERRORS:
                resolved[key] = None
        results.append(resolved[key])
    return results


def main() -> None:
    data = sys.stdin.buffer.read(16385)
    try:
        requests = json.loads(data.decode("utf-8")) if len(data) <= 16384 else None
    except (ValueError, RecursionError):
        requests = None
    if not isinstance(requests, list) or not 1 <= len(requests) <= 12:
        print("[]")
        return
    config = os.environ.get("MAPLE_RESOURCES_CONFIG")
    try:
        catalog = Catalog(Path(config).parent.parent) if config else None
    except _READ_ERRORS:
        catalog = None
    results = lookup_batch(catalog, requests) if catalog else [None] * len(requests)
    print(json.dumps(results, ensure_ascii=False))


if __name__ == "__main__":
    main()
