from __future__ import annotations

import tempfile
from pathlib import Path
import unittest

from tools.export_dev_shop_catalog import (
    BUYBACK_SOURCE_PATHS,
    RUNTIME_SOURCE_PATHS,
    ExportError,
    SourceAudit,
    _buyback_rule,
    _classify_shop_entries,
    _load_source_audit,
    _normalize_item,
)


class ExportDevShopCatalogTest(unittest.TestCase):
    def source_audit(self, root: Path) -> SourceAudit:
        (root / "gms-server/scripts/npc").mkdir(parents=True)
        (root / "gms-server/scripts-zh-CN/npc").mkdir(parents=True)
        return SourceAudit(root=root, ref="fixture", commit="a" * 40, language="zh-CN", license="AGPL-3.0")

    def test_complete_source_classifies_unique_new_npc_as_ordinary(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            audit = self.source_audit(Path(directory))
            shops = [
                {"shop_id": 1011000, "npc_id": 1011000},
                {"shop_id": 1051002, "npc_id": 1051002},
                {"shop_id": 7000001, "npc_id": 7000001},
            ]
            classified, coverage = _classify_shop_entries(shops, audit)
            self.assertEqual("ordinary", classified[1011000]["entry"])
            self.assertEqual("ordinary", classified[1051002]["entry"])
            self.assertEqual("ordinary", classified[7000001]["entry"])
            self.assertEqual({"ordinary": 3, "scripted": 0, "dynamic": 0, "unknown": 0}, coverage["counts"])

    def test_no_source_keeps_every_entry_unknown(self) -> None:
        classified, coverage = _classify_shop_entries([{"shop_id": 1, "npc_id": 1}], None)
        self.assertEqual("unknown", classified[1]["entry"])
        self.assertEqual([1], coverage["unknown_shop_ids"])

    def test_duplicate_npc_without_script_is_unknown(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            audit = self.source_audit(Path(directory))
            classified, _ = _classify_shop_entries(
                [{"shop_id": 10, "npc_id": 99}, {"shop_id": 11, "npc_id": 99}],
                audit,
            )
            self.assertEqual("unknown", classified[10]["entry"])
            self.assertEqual("unknown", classified[11]["entry"])

    def test_supported_literal_and_dynamic_script_calls_are_distinguished(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            audit = self.source_audit(root)
            localized = root / "gms-server/scripts-zh-CN/npc"
            (localized / "100.js").write_text("function start(){ cm.openShopNPC(10); }", encoding="utf-8")
            (localized / "101.js").write_text("function start(){ cm.openShopNPC(selectShop()); }", encoding="utf-8")
            (localized / "102.js").write_text(
                "function start(){ const ShopFactory=Java.type('x'); ShopFactory.getInstance().getShop(12).sendShop(cm.getClient()); }",
                encoding="utf-8",
            )
            (localized / "103.js").write_text(
                "// cm.openShopNPC(13);\nfunction start(){ cm.sendOk('cm.openShopNPC(13)'); }",
                encoding="utf-8",
            )
            classified, coverage = _classify_shop_entries(
                [
                    {"shop_id": 10, "npc_id": 100},
                    {"shop_id": 11, "npc_id": 101},
                    {"shop_id": 12, "npc_id": 102},
                    {"shop_id": 13, "npc_id": 103},
                ],
                audit,
            )
            self.assertEqual("scripted", classified[10]["entry"])
            self.assertEqual("dynamic", classified[11]["entry"])
            self.assertEqual("scripted", classified[12]["entry"])
            self.assertEqual("unknown", classified[13]["entry"])
            self.assertEqual([11], coverage["dynamic_shop_ids"])
            self.assertEqual([13], coverage["unknown_shop_ids"])

    def test_selected_language_script_takes_precedence_over_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            audit = self.source_audit(root)
            (root / "gms-server/scripts/npc/200.js").write_text("cm.openShopNPC(20);", encoding="utf-8")
            (root / "gms-server/scripts-zh-CN/npc/200.js").write_text("cm.openShopNPC(21);", encoding="utf-8")
            classified, _ = _classify_shop_entries(
                [{"shop_id": 20, "npc_id": 200}, {"shop_id": 21, "npc_id": 200}],
                audit,
            )
            self.assertEqual("unknown", classified[20]["entry"])
            self.assertEqual("scripted", classified[21]["entry"])

    def test_new_item_is_exported_without_tool_changes(self) -> None:
        item = _normalize_item(
            {
                "id": 99999,
                "shopId": 1051002,
                "itemId": 2999999,
                "price": 123,
                "pitch": 0,
                "position": 999,
                "itemName": "新增商品",
                "itemDesc": None,
            },
            1051002,
            0,
        )
        self.assertEqual(2999999, item["item_id"])
        self.assertEqual("新增商品", item["item_name"])

    def test_buyback_is_yes_only_when_source_fragments_are_audited(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            audit = self.source_audit(root)
            contents = {
                BUYBACK_SOURCE_PATHS[0]: "case 1: c.getPlayer().getShop().sell(c, ItemConstants.getInventoryType(itemId), slot, quantity);",
                BUYBACK_SOURCE_PATHS[1]: (
                    "public void sell(Client c, InventoryType type, short slot, short quantity) {"
                    "if (quantity == 0xFFFF || quantity == 0) {} else if (quantity < 0) {}"
                    "InventoryManipulator.removeFromSlot(c, type, (byte) slot, quantity, false);"
                    "ii.getPrice(item.getItemId(), quantity); }"
                ),
                BUYBACK_SOURCE_PATHS[2]: "if (type >= 1 && type <= 5) {}",
                BUYBACK_SOURCE_PATHS[3]: "EQUIP(1), USE(2), SETUP(3), ETC(4), CASH(5)",
            }
            for relative, content in contents.items():
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content, encoding="utf-8")
            self.assertEqual("yes", _buyback_rule(audit)["status"])
            (root / BUYBACK_SOURCE_PATHS[3]).write_text("EQUIP(1)", encoding="utf-8")
            self.assertEqual("unknown", _buyback_rule(audit)["status"])

    def test_source_loader_rejects_incomplete_directory(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(ExportError):
                _load_source_audit(
                    Path(directory),
                    source_ref="fixture",
                    source_commit="a" * 40,
                    language="zh-CN",
                )


if __name__ == "__main__":
    unittest.main()
