#!/usr/bin/env python3
"""Export the selected isolated dev server's NPC shop catalog via official CLI.

This tool never connects to a database or accepts an arbitrary server address.  It
only invokes ``workbenches/workbench server dev cli call`` and validates every
page before writing a normalized source accepted by ``tools/shop_index.py``.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from math import ceil
from pathlib import Path
import re
import subprocess
import sys
from typing import Callable


SUCCESS_CODE = 20000
SHOP_LIST_PATH = "/shop/v1/getShopList"
SHOP_ITEMS_PATH = "/shop/v1/getShopItemList"
SERVER_VERSION_PATH = "/server/v1/version"
SOURCE_REPOSITORY = "https://github.com/BeiDouMS/BeiDou-Server"
SOURCE_LICENSE = "AGPL-3.0"
V1_12_COMMIT = "75a86268738ca8845e06ea9d59ec36d15b22c91b"
V1_12_SCRIPTED_SHOPS = {
    11000: "gms-server/scripts-zh-CN/npc/11000.js",
    2082014: "gms-server/scripts-zh-CN/npc/2082014.js",
    2100002: "gms-server/scripts-zh-CN/npc/2100002.js",
    2100003: "gms-server/scripts-zh-CN/npc/2100003.js",
    9201099: "gms-server/scripts-zh-CN/npc/9201099.js",
    9201101: "gms-server/scripts-zh-CN/npc/9201101.js",
    9310030: "gms-server/scripts-zh-CN/npc/9310030.js",
    9310033: "gms-server/scripts-zh-CN/npc/9310033.js",
    9310038: "gms-server/scripts-zh-CN/npc/9310038.js",
    9900001: "gms-server/scripts-zh-CN/npc/9900001.js",
}
V1_12_UNKNOWN_ENTRY_REASONS = {
    57: "NPC 2002001 script opens shop 2090003 instead of source shop 57",
    1337: "NPC 11000 script opens shop 11000 instead of source shop 1337",
    9110002: "NPC 9110002 script handles dialogue without opening a shop",
    9310002: "NPC 9310002 script handles dialogue without opening a shop",
    **{
        shop_id: "NPC 9001002 maps to multiple source shops and the direct runtime selection is not proven"
        for shop_id in range(9999992, 10000000)
    },
}


class ExportError(RuntimeError):
    """The CLI response cannot prove a complete, consistent export."""


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _require_int(value: object, field: str, *, minimum: int | None = None) -> int:
    if not _is_int(value) or (minimum is not None and value < minimum):
        suffix = f" >= {minimum}" if minimum is not None else ""
        raise ExportError(f"{field} must be an integer{suffix}")
    return value


def _require_nullable_string(value: object, field: str) -> str | None:
    if value is not None and not isinstance(value, str):
        raise ExportError(f"{field} must be a string or null")
    return value


def _unwrap_envelope(envelope: object, method: str, path: str) -> object:
    if not isinstance(envelope, dict):
        raise ExportError(f"official dev CLI response for {method} {path} must be an object")
    if envelope.get("code") != SUCCESS_CODE:
        raise ExportError(
            f"official dev CLI response for {method} {path} has business code "
            f"{envelope.get('code')!r}: {envelope.get('message')!r}"
        )
    return envelope.get("data")


def _call_cli(repo_root: Path, method: str, path: str, body: dict | None = None) -> object:
    command = [str(repo_root / "workbenches/workbench"), "server", "dev", "cli", "call", method, path]
    if body is not None:
        command.append(json.dumps(body, ensure_ascii=False, separators=(",", ":")))
    result = subprocess.run(command, cwd=repo_root, text=True, capture_output=True, check=False)
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or "no CLI diagnostic"
        raise ExportError(f"official dev CLI failed for {method} {path}: {detail}")
    try:
        envelope = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ExportError(f"official dev CLI returned invalid JSON for {method} {path}: {error}") from error
    return _unwrap_envelope(envelope, method, path)


def _batch_cli(repo_root: Path, requests: list[tuple[str, str, dict | None]]) -> list[object]:
    if not requests:
        return []
    lines = []
    for method, path, body in requests:
        line = f"{method} {path}"
        if body is not None:
            line += " " + json.dumps(body, ensure_ascii=False, separators=(",", ":"))
        lines.append(line)
    command = [str(repo_root / "workbenches/workbench"), "server", "dev", "cli", "batch"]
    result = subprocess.run(
        command,
        cwd=repo_root,
        text=True,
        input="\n".join(lines) + "\n",
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or "no CLI diagnostic"
        raise ExportError(f"official dev CLI batch failed: {detail}")
    headers = list(re.finditer(r"^── \[(\d+)/(\d+)\] (\S+) (\S+)\s*$", result.stdout, re.MULTILINE))
    if len(headers) != len(requests):
        raise ExportError(f"official dev CLI batch returned {len(headers)} sections for {len(requests)} requests")
    responses = []
    decoder = json.JSONDecoder()
    for index, (header, request) in enumerate(zip(headers, requests, strict=True)):
        method, path, _ = request
        if (
            int(header.group(1)) != index + 1
            or int(header.group(2)) != len(requests)
            or header.group(3) != method
            or header.group(4) != path
        ):
            raise ExportError(f"official dev CLI batch header {index + 1} does not match the requested API")
        section_end = headers[index + 1].start() if index + 1 < len(headers) else len(result.stdout)
        section = result.stdout[header.end() : section_end].lstrip()
        try:
            envelope, consumed = decoder.raw_decode(section)
        except json.JSONDecodeError as error:
            raise ExportError(f"official dev CLI batch returned invalid JSON for {method} {path}: {error}") from error
        trailing = section[consumed:].strip()
        if trailing and not trailing.startswith("完成:"):
            raise ExportError(f"official dev CLI batch returned unexpected trailing output for {method} {path}")
        responses.append(_unwrap_envelope(envelope, method, path))
    return responses


def _fetch_pages(
    call: Callable[[int], object],
    *,
    page_size: int,
    label: str,
    first_page_data: object | None = None,
) -> tuple[list[dict], dict[str, int]]:
    records: list[dict] = []
    expected_total_row: int | None = None
    expected_total_page: int | None = None
    page_number = 1
    while True:
        data = first_page_data if page_number == 1 and first_page_data is not None else call(page_number)
        if not isinstance(data, dict):
            raise ExportError(f"{label} page {page_number} data must be an object")
        page_records = data.get("records")
        if not isinstance(page_records, list) or any(not isinstance(record, dict) for record in page_records):
            raise ExportError(f"{label} page {page_number} records must be a list of objects")
        actual_page = _require_int(data.get("pageNumber"), f"{label}.pageNumber", minimum=1)
        actual_page_size = _require_int(data.get("pageSize"), f"{label}.pageSize", minimum=1)
        total_page = _require_int(data.get("totalPage"), f"{label}.totalPage", minimum=0)
        total_row = _require_int(data.get("totalRow"), f"{label}.totalRow", minimum=0)
        if actual_page != page_number:
            raise ExportError(f"{label} requested page {page_number}, server returned page {actual_page}")
        if actual_page_size != page_size:
            raise ExportError(f"{label} requested page size {page_size}, server returned {actual_page_size}")
        calculated_pages = ceil(total_row / page_size) if total_row else 0
        if total_page != calculated_pages:
            raise ExportError(
                f"{label} reports totalPage={total_page}, expected {calculated_pages} from "
                f"totalRow={total_row} and pageSize={page_size}"
            )
        if expected_total_row is None:
            expected_total_row = total_row
            expected_total_page = total_page
        elif (total_row, total_page) != (expected_total_row, expected_total_page):
            raise ExportError(f"{label} totals changed during pagination")
        expected_count = min(page_size, max(0, total_row - (page_number - 1) * page_size))
        if len(page_records) != expected_count:
            raise ExportError(
                f"{label} page {page_number} returned {len(page_records)} records, expected {expected_count}"
            )
        records.extend(page_records)
        if page_number >= total_page:
            break
        page_number += 1
    assert expected_total_row is not None and expected_total_page is not None
    if len(records) != expected_total_row:
        raise ExportError(f"{label} collected {len(records)} records, expected {expected_total_row}")
    return records, {"page_size": page_size, "pages": expected_total_page, "total": expected_total_row}


def _normalize_shop(record: dict, index: int) -> dict:
    shop_id = _require_int(record.get("shopId"), f"shops[{index}].shopId", minimum=1)
    npc_id = _require_int(record.get("npcId"), f"shops[{index}].npcId", minimum=1)
    npc_name = _require_nullable_string(record.get("npcName"), f"shops[{index}].npcName")
    return {"shop_id": shop_id, "npc_id": npc_id, "npc_name": npc_name}


def _normalize_item(record: dict, shop_id: int, index: int) -> dict:
    prefix = f"shop[{shop_id}].items[{index}]"
    source_id = _require_int(record.get("id"), f"{prefix}.id", minimum=1)
    returned_shop_id = _require_int(record.get("shopId"), f"{prefix}.shopId", minimum=1)
    if returned_shop_id != shop_id:
        raise ExportError(f"{prefix} belongs to shop {returned_shop_id}, expected {shop_id}")
    return {
        "source_id": source_id,
        "shop_id": shop_id,
        "item_id": _require_int(record.get("itemId"), f"{prefix}.itemId", minimum=1),
        "price": _require_int(record.get("price"), f"{prefix}.price"),
        "pitch": _require_int(record.get("pitch"), f"{prefix}.pitch"),
        "position": _require_int(record.get("position"), f"{prefix}.position"),
        "item_name": _require_nullable_string(record.get("itemName"), f"{prefix}.itemName"),
        "item_description": _require_nullable_string(record.get("itemDesc"), f"{prefix}.itemDesc"),
    }


def _entry_rule(server_version: str, shop_id: int, npc_id: int) -> tuple[str, dict]:
    if server_version != "1.12":
        return "unknown", {"reason": "entry semantics have not been audited for this server version"}
    common = {
        "repository": SOURCE_REPOSITORY,
        "ref": "1.12",
        "commit": V1_12_COMMIT,
        "runtime_paths": [
            "gms-server/src/main/java/org/gms/net/server/channel/handlers/NPCTalkHandler.java",
            "gms-server/src/main/java/org/gms/server/life/NPC.java",
            "gms-server/src/main/java/org/gms/server/ShopFactory.java",
        ],
    }
    if shop_id in V1_12_SCRIPTED_SHOPS:
        return "scripted", {
            **common,
            "script_path": V1_12_SCRIPTED_SHOPS[shop_id],
            "reason": "the exact NPC script opens this shop ID",
        }
    if shop_id in V1_12_UNKNOWN_ENTRY_REASONS:
        return "unknown", {**common, "reason": V1_12_UNKNOWN_ENTRY_REASONS[shop_id]}
    return "ordinary", {
        **common,
        "npc_id": npc_id,
        "reason": "no exact NPC script exists in either v1.12 script tree and the NPC has one source shop; NPCTalkHandler falls back to NPC.sendShop",
    }


def _buyback_rule(server_version: str) -> dict:
    if server_version != "1.12":
        return {
            "status": "unknown",
            "inventory_types": None,
            "limits": [],
            "reason": "buyback semantics have not been audited for this server version",
        }
    return {
        "status": "yes",
        "inventory_types": [1, 2, 3, 4, 5],
        "limits": [
            "inventory type is derived from itemId / 1000000 (EQUIP=1, USE=2, SETUP=3, ETC=4, CASH=5)",
            "quantity 0 or 65535 is normalized to 1; negative quantity is rejected",
            "non-rechargeable quantity must not exceed the positive stack quantity",
            "rechargeable items sell their entire current quantity",
            "the item is removed when accepted; mesos are added only when the item price for that quantity is positive",
            "the v1.12 Shop.sell path has no per-shop buyback allowlist",
        ],
        "evidence": {
            "repository": SOURCE_REPOSITORY,
            "ref": "1.12",
            "commit": V1_12_COMMIT,
            "paths": [
                "gms-server/src/main/java/org/gms/net/server/channel/handlers/NPCShopHandler.java",
                "gms-server/src/main/java/org/gms/server/Shop.java",
                "gms-server/src/main/java/org/gms/constants/inventory/ItemConstants.java",
                "gms-server/src/main/java/org/gms/client/inventory/InventoryType.java",
            ],
        },
    }


def export_catalog(repo_root: Path, page_size: int, exported_at: str, image_digest: str | None) -> dict:
    server_version = _call_cli(repo_root, "GET", SERVER_VERSION_PATH)
    if not isinstance(server_version, str) or not server_version:
        raise ExportError("server version response must be a non-empty string")
    raw_shops, shop_coverage = _fetch_pages(
        lambda page: _call_cli(
            repo_root,
            "POST",
            SHOP_LIST_PATH,
            {"pageNo": page, "pageSize": page_size, "notPage": False, "onlyTotal": False},
        ),
        page_size=page_size,
        label="shop list",
    )
    shops = [_normalize_shop(record, index) for index, record in enumerate(raw_shops)]
    shop_ids = [shop["shop_id"] for shop in shops]
    if len(shop_ids) != len(set(shop_ids)):
        raise ExportError("shop list contains duplicate shopId values")

    ordered_shops = sorted(shops, key=lambda value: value["shop_id"])
    first_item_pages = _batch_cli(
        repo_root,
        [
            (
                "POST",
                SHOP_ITEMS_PATH,
                {
                    "pageNo": 1,
                    "pageSize": page_size,
                    "notPage": False,
                    "onlyTotal": False,
                    "shopId": shop["shop_id"],
                },
            )
            for shop in ordered_shops
        ],
    )
    total_item_pages = 0
    total_items = 0
    empty_shop_ids: list[int] = []
    global_source_ids: set[int] = set()
    normalized_shops = []
    entry_counts = {"ordinary": 0, "scripted": 0, "dynamic": 0, "unknown": 0}
    unknown_entry_shop_ids: list[int] = []
    buyback = _buyback_rule(server_version)
    for shop, first_item_page in zip(ordered_shops, first_item_pages, strict=True):
        shop_id = shop["shop_id"]
        raw_items, item_coverage = _fetch_pages(
            lambda page, current_shop_id=shop_id: _call_cli(
                repo_root,
                "POST",
                SHOP_ITEMS_PATH,
                {
                    "pageNo": page,
                    "pageSize": page_size,
                    "notPage": False,
                    "onlyTotal": False,
                    "shopId": current_shop_id,
                },
            ),
            page_size=page_size,
            label=f"shop {shop_id} item list",
            first_page_data=first_item_page,
        )
        items = [_normalize_item(record, shop_id, index) for index, record in enumerate(raw_items)]
        source_ids = [item["source_id"] for item in items]
        if len(source_ids) != len(set(source_ids)):
            raise ExportError(f"shop {shop_id} item list contains duplicate source row IDs")
        duplicate_global_ids = global_source_ids.intersection(source_ids)
        if duplicate_global_ids:
            raise ExportError(f"shop item source row IDs are reused: {sorted(duplicate_global_ids)}")
        global_source_ids.update(source_ids)
        items.sort(key=lambda item: (item["position"], item["source_id"], item["item_id"]))
        item_ids = [item["item_id"] for item in items]
        if not items:
            empty_shop_ids.append(shop_id)
        entry, entry_evidence = _entry_rule(server_version, shop_id, shop["npc_id"])
        entry_counts[entry] += 1
        if entry == "unknown":
            unknown_entry_shop_ids.append(shop_id)
        total_item_pages += item_coverage["pages"]
        total_items += item_coverage["total"]
        normalized_shops.append(
            {
                **shop,
                "entry": entry,
                "entry_evidence": entry_evidence,
                "item_ids": item_ids,
                "items": items,
                "buys": buyback,
                "source_item_coverage": item_coverage,
            }
        )

    unresolved = [
        "shop API does not report map placements or coordinates",
        "runtime or script-created shops absent from /shop/v1/getShopList cannot be discovered by this export",
    ]
    if unknown_entry_shop_ids:
        unresolved.append(f"opening path remains unknown for shop IDs {unknown_entry_shop_ids}")
    if buyback["status"] == "unknown":
        unresolved.append("buyback semantics are unaudited for this server version")
    repository_commit = V1_12_COMMIT if server_version == "1.12" else None
    return {
        "version": f"beidou-server-{server_version}",
        "provenance": {
            "environment": "isolated-dev",
            "server": {"version": server_version, "image_digest": image_digest},
            "repository": {
                "url": SOURCE_REPOSITORY,
                "ref": server_version,
                "commit": repository_commit,
                "license": SOURCE_LICENSE,
                "license_scope": "server source code repository",
            },
            "dataset_license": {
                "status": "unknown",
                "reason": "no separate license was found for runtime shop rows or game item names/descriptions; the repository AGPL-3.0 license is not asserted as a license for those data",
            },
            "api": {
                "transport": "official beidou-cli through workbenches/workbench server dev cli call/batch",
                "read_only_paths": [SERVER_VERSION_PATH, SHOP_LIST_PATH, SHOP_ITEMS_PATH],
            },
            "exported_at": exported_at,
        },
        "coverage": {
            "shops": shop_coverage,
            "shop_items": {
                "page_size": page_size,
                "requests": total_item_pages,
                "pages": total_item_pages,
                "total": total_items,
                "empty_shop_ids": empty_shop_ids,
            },
            "entries": {"counts": entry_counts, "unknown_shop_ids": unknown_entry_shop_ids},
            "failed": [],
            "unresolved": unresolved,
        },
        "shops": normalized_shops,
    }


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="normalized JSON output path")
    parser.add_argument("--sha256-output", type=Path, help="digest sidecar path (default: OUTPUT.sha256)")
    parser.add_argument("--page-size", type=int, default=100, help="strict API page size (default: 100)")
    parser.add_argument("--image-digest", help="optional already-observed immutable dev image digest")
    parser.add_argument(
        "--exported-at",
        help="UTC RFC3339 snapshot time; defaults to the current UTC time",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    if args.page_size < 1:
        raise ExportError("--page-size must be positive")
    repo_root = Path(__file__).resolve().parents[1]
    exported_at = args.exported_at or datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    output = args.output.resolve()
    digest_output = (args.sha256_output or Path(f"{output}.sha256")).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    digest_output.parent.mkdir(parents=True, exist_ok=True)
    catalog = export_catalog(repo_root, args.page_size, exported_at, args.image_digest)
    payload = (json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
    output.write_bytes(payload)
    digest = hashlib.sha256(payload).hexdigest()
    digest_output.write_text(f"{digest}  {output.name}\n", encoding="utf-8")
    print(
        json.dumps(
            {
                "output": str(output),
                "sha256_output": str(digest_output),
                "sha256": digest,
                "shops": catalog["coverage"]["shops"]["total"],
                "items": catalog["coverage"]["shop_items"]["total"],
            },
            ensure_ascii=False,
            sort_keys=True,
        )
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ExportError as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(2)
