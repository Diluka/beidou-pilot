#!/usr/bin/env python3
"""Export the selected isolated dev server's NPC shop catalog via official CLI.

The exporter never connects to a database or accepts an arbitrary server address.
It invokes only ``workbenches/workbench server dev cli call/batch``.  Opening-path
and buyback claims are made only when a complete, versioned BeiDou-Server source
checkout is supplied; otherwise those fields remain explicitly unknown.
"""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import dataclass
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

RUNTIME_SOURCE_PATHS = (
    "gms-server/src/main/java/org/gms/net/server/channel/handlers/NPCTalkHandler.java",
    "gms-server/src/main/java/org/gms/server/life/NPC.java",
    "gms-server/src/main/java/org/gms/server/ShopFactory.java",
)
BUYBACK_SOURCE_PATHS = (
    "gms-server/src/main/java/org/gms/net/server/channel/handlers/NPCShopHandler.java",
    "gms-server/src/main/java/org/gms/server/Shop.java",
    "gms-server/src/main/java/org/gms/constants/inventory/ItemConstants.java",
    "gms-server/src/main/java/org/gms/client/inventory/InventoryType.java",
)
OPEN_SHOP_NPC_PATTERN = re.compile(r"\bcm\s*\.\s*openShopNPC\s*\(\s*([^)]*?)\s*\)")
DIRECT_SHOP_PATTERN = re.compile(
    r"\bShopFactory\s*\.\s*getInstance\s*\(\s*\)\s*\.\s*getShop\s*"
    r"\(\s*([^)]*?)\s*\)\s*\.\s*sendShop\s*\("
)


class ExportError(RuntimeError):
    """The source or CLI response cannot prove a complete, consistent export."""


@dataclass(frozen=True)
class SourceAudit:
    root: Path
    ref: str
    commit: str
    language: str
    license: str | None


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


def _sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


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
    result = subprocess.run(
        [str(repo_root / "workbenches/workbench"), "server", "dev", "cli", "batch"],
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
        section = result.stdout[header.end():section_end].lstrip()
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
    return {
        "shop_id": _require_int(record.get("shopId"), f"shops[{index}].shopId", minimum=1),
        "npc_id": _require_int(record.get("npcId"), f"shops[{index}].npcId", minimum=1),
        "npc_name": _require_nullable_string(record.get("npcName"), f"shops[{index}].npcName"),
    }


def _normalize_item(record: dict, shop_id: int, index: int) -> dict:
    prefix = f"shop[{shop_id}].items[{index}]"
    returned_shop_id = _require_int(record.get("shopId"), f"{prefix}.shopId", minimum=1)
    if returned_shop_id != shop_id:
        raise ExportError(f"{prefix} belongs to shop {returned_shop_id}, expected {shop_id}")
    return {
        "source_id": _require_int(record.get("id"), f"{prefix}.id", minimum=1),
        "shop_id": shop_id,
        "item_id": _require_int(record.get("itemId"), f"{prefix}.itemId", minimum=1),
        "price": _require_int(record.get("price"), f"{prefix}.price"),
        "pitch": _require_int(record.get("pitch"), f"{prefix}.pitch"),
        "position": _require_int(record.get("position"), f"{prefix}.position"),
        "item_name": _require_nullable_string(record.get("itemName"), f"{prefix}.itemName"),
        "item_description": _require_nullable_string(record.get("itemDesc"), f"{prefix}.itemDesc"),
    }


def _load_source_audit(
    root: Path | None,
    *,
    source_ref: str | None,
    source_commit: str | None,
    language: str,
) -> SourceAudit | None:
    if root is None:
        if source_ref is not None or source_commit is not None:
            raise ExportError("--server-source-ref/commit require --server-source-root")
        return None
    resolved = root.resolve()
    required = [resolved / path for path in (*RUNTIME_SOURCE_PATHS, *BUYBACK_SOURCE_PATHS)]
    required.append(resolved / "gms-server/scripts/npc")
    missing = [str(path.relative_to(resolved)) for path in required if not path.exists()]
    if missing:
        raise ExportError(f"server source root is incomplete; missing {missing}")

    detected_commit = None
    if (resolved / ".git").exists():
        head = subprocess.run(
            ["git", "-C", str(resolved), "rev-parse", "HEAD"],
            text=True,
            capture_output=True,
            check=False,
        )
        if head.returncode == 0:
            detected_commit = head.stdout.strip()
        dirty = subprocess.run(
            ["git", "-C", str(resolved), "status", "--short", "--untracked-files=no"],
            text=True,
            capture_output=True,
            check=False,
        )
        if dirty.returncode != 0 or dirty.stdout.strip():
            raise ExportError("server source checkout must be a clean tracked tree")
    if source_commit is not None and detected_commit is not None and source_commit != detected_commit:
        raise ExportError(f"server source commit {source_commit} does not match checkout HEAD {detected_commit}")
    commit = source_commit or detected_commit
    if not commit:
        raise ExportError("server source commit is required for a non-Git source directory")

    license_text = (resolved / "LICENSE").read_text(encoding="utf-8") if (resolved / "LICENSE").is_file() else ""
    license_name = (
        "AGPL-3.0"
        if "GNU AFFERO GENERAL PUBLIC LICENSE" in license_text and "Version 3" in license_text
        else None
    )
    return SourceAudit(
        root=resolved,
        ref=source_ref or commit,
        commit=commit,
        language=language,
        license=license_name,
    )


def _strip_js_comments_and_strings(source: str) -> str:
    output = list(source)
    state = "code"
    quote = ""
    index = 0
    while index < len(source):
        char = source[index]
        next_char = source[index + 1] if index + 1 < len(source) else ""
        if state == "code":
            if char == "/" and next_char == "/":
                output[index] = output[index + 1] = " "
                state = "line_comment"
                index += 2
                continue
            if char == "/" and next_char == "*":
                output[index] = output[index + 1] = " "
                state = "block_comment"
                index += 2
                continue
            if char in ("'", '"', "`"):
                output[index] = " "
                quote = char
                state = "string"
        elif state == "line_comment":
            if char == "\n":
                state = "code"
            else:
                output[index] = " "
        elif state == "block_comment":
            output[index] = " "
            if char == "*" and next_char == "/":
                output[index + 1] = " "
                state = "code"
                index += 2
                continue
        else:
            output[index] = " "
            if char == "\\" and next_char:
                output[index + 1] = " "
                index += 2
                continue
            if char == quote:
                state = "code"
        index += 1
    return "".join(output)


def _analyze_script(path: Path) -> dict:
    source = _strip_js_comments_and_strings(path.read_text(encoding="utf-8"))
    arguments = [match.group(1).strip() for match in OPEN_SHOP_NPC_PATTERN.finditer(source)]
    arguments.extend(match.group(1).strip() for match in DIRECT_SHOP_PATTERN.finditer(source))
    literal_shop_ids = sorted({int(argument) for argument in arguments if re.fullmatch(r"[0-9]+", argument)})
    dynamic_expressions = sorted({argument for argument in arguments if not re.fullmatch(r"[0-9]+", argument)})
    return {
        "path": str(path),
        "sha256": _sha256_file(path),
        "literal_shop_ids": literal_shop_ids,
        "dynamic_expressions": dynamic_expressions,
    }


def _select_script(audit: SourceAudit, npc_id: int) -> tuple[Path | None, list[str]]:
    relative_candidates = [
        f"gms-server/scripts-{audit.language}/npc/{npc_id}.js",
        f"gms-server/scripts/npc/{npc_id}.js",
    ]
    for relative in relative_candidates:
        path = audit.root / relative
        if path.is_file():
            return path, relative_candidates
    return None, relative_candidates


def _classify_shop_entries(shops: list[dict], audit: SourceAudit | None) -> tuple[dict[int, dict], dict]:
    npc_counts = Counter(shop["npc_id"] for shop in shops)
    classifications: dict[int, dict] = {}
    counts = {"ordinary": 0, "scripted": 0, "dynamic": 0, "unknown": 0}
    unknown_shop_ids = []
    dynamic_shop_ids = []
    script_files: dict[str, dict] = {}
    for shop in shops:
        shop_id = shop["shop_id"]
        npc_id = shop["npc_id"]
        if audit is None:
            entry = "unknown"
            evidence = {"reason": "no complete versioned server source directory was supplied"}
        else:
            script_path, checked_paths = _select_script(audit, npc_id)
            common = {
                "repository": SOURCE_REPOSITORY,
                "ref": audit.ref,
                "commit": audit.commit,
                "language": audit.language,
                "runtime_paths": list(RUNTIME_SOURCE_PATHS),
            }
            if script_path is None and npc_counts[npc_id] == 1:
                entry = "ordinary"
                evidence = {
                    **common,
                    "checked_script_paths": checked_paths,
                    "reason": "no selected-language or fallback NPC script exists and this NPC has one source shop; NPCTalkHandler falls back to NPC.sendShop",
                }
            elif script_path is None:
                entry = "unknown"
                evidence = {
                    **common,
                    "checked_script_paths": checked_paths,
                    "reason": f"NPC {npc_id} has {npc_counts[npc_id]} source shops and no script proving which shop opens",
                }
            else:
                relative_script = str(script_path.relative_to(audit.root))
                analysis = script_files.setdefault(relative_script, _analyze_script(script_path))
                script_evidence = {
                    **common,
                    "script_path": relative_script,
                    "script_sha256": analysis["sha256"],
                    "literal_shop_ids": analysis["literal_shop_ids"],
                    "dynamic_expressions": analysis["dynamic_expressions"],
                }
                if analysis["dynamic_expressions"]:
                    entry = "dynamic"
                    evidence = {**script_evidence, "reason": "supported shop-opening syntax uses a dynamic expression"}
                elif shop_id in analysis["literal_shop_ids"]:
                    entry = "scripted"
                    evidence = {**script_evidence, "reason": "the selected NPC script opens this literal shop ID"}
                elif analysis["literal_shop_ids"]:
                    entry = "unknown"
                    evidence = {
                        **script_evidence,
                        "reason": "the selected NPC script opens different literal shop IDs",
                    }
                else:
                    entry = "unknown"
                    evidence = {
                        **script_evidence,
                        "reason": "the selected NPC script contains no supported auditable shop-opening call",
                    }
        counts[entry] += 1
        if entry == "unknown":
            unknown_shop_ids.append(shop_id)
        if entry == "dynamic":
            dynamic_shop_ids.append(shop_id)
        classifications[shop_id] = {"entry": entry, "entry_evidence": evidence}
    return classifications, {
        "counts": counts,
        "unknown_shop_ids": unknown_shop_ids,
        "dynamic_shop_ids": dynamic_shop_ids,
        "source": None
        if audit is None
        else {
            "ref": audit.ref,
            "commit": audit.commit,
            "language": audit.language,
            "script_files_scanned": sorted(script_files),
        },
    }


def _buyback_rule(audit: SourceAudit | None) -> dict:
    if audit is None:
        return {
            "status": "unknown",
            "inventory_types": None,
            "limits": [],
            "reason": "no complete versioned server source directory was supplied",
        }
    files = {path: (audit.root / path).read_text(encoding="utf-8") for path in BUYBACK_SOURCE_PATHS}
    required_fragments = {
        BUYBACK_SOURCE_PATHS[0]: (
            "case 1:",
            "getShop().sell(c, ItemConstants.getInventoryType(itemId), slot, quantity)",
        ),
        BUYBACK_SOURCE_PATHS[1]: (
            "public void sell(Client c, InventoryType type, short slot, short quantity)",
            "quantity == 0xFFFF || quantity == 0",
            "quantity < 0",
            "InventoryManipulator.removeFromSlot",
            "getPrice(item.getItemId(), quantity)",
        ),
        BUYBACK_SOURCE_PATHS[2]: ("type >= 1 && type <= 5",),
        BUYBACK_SOURCE_PATHS[3]: ("EQUIP(1", "USE(2", "SETUP(3", "ETC(4", "CASH(5"),
    }
    missing = [
        f"{path}: {fragment}"
        for path, fragments in required_fragments.items()
        for fragment in fragments
        if fragment not in files[path]
    ]
    evidence = {
        "repository": SOURCE_REPOSITORY,
        "ref": audit.ref,
        "commit": audit.commit,
        "files": {path: _sha256_file(audit.root / path) for path in BUYBACK_SOURCE_PATHS},
    }
    if missing:
        return {
            "status": "unknown",
            "inventory_types": None,
            "limits": [],
            "reason": f"source audit did not match required buyback semantics: {missing}",
            "evidence": evidence,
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
            "the audited Shop.sell path has no per-shop buyback allowlist",
        ],
        "evidence": evidence,
    }


def export_catalog(
    repo_root: Path,
    page_size: int,
    exported_at: str,
    image_digest: str | None,
    source_audit: SourceAudit | None,
) -> dict:
    server_version = _call_cli(repo_root, "GET", SERVER_VERSION_PATH)
    if not isinstance(server_version, str) or not server_version:
        raise ExportError("server version response must be a non-empty string")
    if source_audit is not None and source_audit.ref != server_version:
        raise ExportError(
            f"server source ref {source_audit.ref!r} does not match isolated dev version {server_version!r}"
        )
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
    entry_classifications, entry_coverage = _classify_shop_entries(ordered_shops, source_audit)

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
    buyback = _buyback_rule(source_audit)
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
        if not items:
            empty_shop_ids.append(shop_id)
        total_item_pages += item_coverage["pages"]
        total_items += item_coverage["total"]
        normalized_shops.append(
            {
                **shop,
                **entry_classifications[shop_id],
                "item_ids": [item["item_id"] for item in items],
                "items": items,
                "buys": buyback,
                "source_item_coverage": item_coverage,
            }
        )

    unresolved = [
        "shop API does not report map placements or coordinates",
        "runtime or script-created shops absent from /shop/v1/getShopList are not synthesized by this export",
    ]
    if entry_coverage["unknown_shop_ids"]:
        unresolved.append(f"opening path remains unknown for shop IDs {entry_coverage['unknown_shop_ids']}")
    if entry_coverage["dynamic_shop_ids"]:
        unresolved.append(f"opening path is dynamic for shop IDs {entry_coverage['dynamic_shop_ids']}")
    if buyback["status"] == "unknown":
        unresolved.append("buyback semantics remain unknown")

    repository = {
        "url": SOURCE_REPOSITORY,
        "ref": None if source_audit is None else source_audit.ref,
        "commit": None if source_audit is None else source_audit.commit,
        "license": None if source_audit is None else source_audit.license,
        "license_scope": "server source code repository",
    }
    return {
        "version": f"beidou-server-{server_version}",
        "provenance": {
            "environment": "isolated-dev",
            "server": {"version": server_version, "image_digest": image_digest},
            "repository": repository,
            "dataset_license": {
                "status": "unknown",
                "reason": "no separate license was found for runtime shop rows or game item names/descriptions; the source repository license is not asserted as a license for those data",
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
            "entries": entry_coverage,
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
    parser.add_argument("--server-source-root", type=Path, help="complete official BeiDou-Server source checkout")
    parser.add_argument("--server-source-ref", help="versioned source ref recorded in provenance")
    parser.add_argument("--server-source-commit", help="expected exact source commit; checked against Git HEAD")
    parser.add_argument("--script-language", default="zh-CN", help="configured server script language (default: zh-CN)")
    parser.add_argument("--exported-at", help="UTC RFC3339 snapshot time; defaults to the current UTC time")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    if args.page_size < 1:
        raise ExportError("--page-size must be positive")
    repo_root = Path(__file__).resolve().parents[1]
    source_audit = _load_source_audit(
        args.server_source_root,
        source_ref=args.server_source_ref,
        source_commit=args.server_source_commit,
        language=args.script_language,
    )
    exported_at = args.exported_at or datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    output = args.output.resolve()
    digest_output = (args.sha256_output or Path(f"{output}.sha256")).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    digest_output.parent.mkdir(parents=True, exist_ok=True)
    catalog = export_catalog(repo_root, args.page_size, exported_at, args.image_digest, source_audit)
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
