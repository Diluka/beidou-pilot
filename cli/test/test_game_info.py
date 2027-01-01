"""无角色静态资料：使用现场格式的离线 IMG 夹具，覆盖进程边界和输出白名单。"""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.catalog import Catalog
from beidou_pilot.game_info import lookup_batch
from test.img_fixture import Uol, write_img


class GameInfoTest(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.data = self.root / "Data"
        self.config = self.root / "config/resources.json"
        self.config.parent.mkdir()
        self.config.write_text(json.dumps({"game_data": "../Data"}))
        with patch.dict(os.environ, MAPLE_RESOURCES_CONFIG=str(self.config)):
            self.catalog = Catalog(self.root)

    def run_batch(self, payload: str) -> list:
        run = subprocess.run(
            [sys.executable, "-B", "-m", "beidou_pilot.game_info"],
            cwd=Path(__file__).resolve().parents[1],
            env={**os.environ, "MAPLE_RESOURCES_CONFIG": str(self.config)},
            input=payload,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(run.stderr, "")
        return json.loads(run.stdout)

    def test_exact_ties_before_partial_numeric_order_and_batch_reuse(self) -> None:
        write_img(
            self.data / "String/Mob.img",
            {str(i): {"name": "蜗牛" if i in (2, 10) else f"蜗牛{i}"} for i in range(10, 0, -1)},
        )
        for i in range(1, 11):
            write_img(
                self.data / f"Mob/{i:07d}.img",
                {"info": {"level": i, "maxHP": 8, "exp": 0, "boss": 1, "undead": 0, "script": "secret"}},
            )
        requests = [{"kind": "monster", "query": q} for q in ("蜗牛", "蜗", "02", "蜗牛", "9", "99")]
        with (
            patch.object(self.catalog, "monster", wraps=self.catalog.monster) as detail,
            patch.object(self.catalog, "name_index", wraps=self.catalog.name_index) as names,
        ):
            exact, partial, by_id, repeated, numeric, missing = lookup_batch(self.catalog, requests)
        names.assert_called_once_with("Mob")
        self.assertEqual(sorted(call.args[0] for call in detail.call_args_list), [1, 2, 3, 4, 5, 9, 10, 99])
        self.assertEqual(exact, repeated)
        self.assertEqual(exact["match"], "exact")
        self.assertTrue(exact["complete"])
        self.assertEqual([i["id"] for i in exact["items"]], [2, 10])
        self.assertEqual(partial["match"], "partial")
        self.assertFalse(partial["complete"])
        self.assertEqual(partial["omitted"], 5)
        self.assertEqual([i["id"] for i in partial["items"]], [1, 2, 3, 4, 5])
        self.assertEqual(by_id["match"], "id")
        self.assertEqual(
            by_id["items"], [{"id": 2, "name": "蜗牛", "level": 2, "maxHp": 8, "exp": 0, "boss": True, "undead": False}]
        )
        self.assertEqual(numeric["items"][0]["id"], 9)
        self.assertEqual(missing, {**requests[-1], "match": "none", "complete": True, "omitted": 0, "items": []})

    def test_item_groups_do_not_invent_defaults_or_leak_raw_fields(self) -> None:
        write_img(
            self.data / "String/Eqp.img",
            {"Eqp": {"Weapon": {"1302000": {"name": "剑"}}, "Hair": {"10000": {"name": "剑"}}}},
        )
        write_img(self.data / "String/Etc.img", {"Etc": {"4000000": {"name": "外壳", "desc": "壳" * 300}}})
        write_img(self.data / "String/Ins.img", {"3010000": {"name": "椅子"}})
        write_img(self.data / "String/Cash.img", {"5010000": {"name": "效果"}})
        write_img(
            self.data / "String/Pet.img", {"5000000": {"name": "小猫", "desc": "文静"}, "5000001": {"name": "小狗"}}
        )
        write_img(self.data / "Item/Pet/5000000.img", {"info": {"cash": 1}, "chat": {"script": "secret"}})
        write_img(self.data / "String/Consume.img", {"2000000": {"name": "药", "desc": "恢复\\n HP\r\n和 MP"}})
        write_img(
            self.data / "Character/Weapon/01302000.img",
            {"info": {"reqLevel": 0, "reqJob": 3, "incPAD": 7, "tuc": 5, "attackSpeed": 4, "reqSecret": 1}},
        )
        write_img(self.data / "Item/Etc/0400.img", {"04000000": {"info": {"slotMax": 200}}})
        write_img(
            self.data / "Item/Consume/0200.img",
            {"02000000": {"info": {"price": 25, "unitPrice": 1}, "spec": {"hp": 50, "mpR": 10, "script": "secret"}}},
        )
        sword, shell, potion, pet, missing = self.run_batch(
            json.dumps([{"kind": "item", "query": q} for q in ("剑", "壳", "药", "小猫", "5000001")])
        )
        self.assertTrue(pet["complete"])
        self.assertEqual(pet["items"], [{"id": 5000000, "name": "小猫", "category": "pet", "description": "文静"}])
        self.assertFalse(missing["complete"])
        self.assertEqual(missing["items"], [{"id": 5000001, "name": "小狗", "category": "pet"}])
        self.assertTrue(sword["complete"])
        self.assertEqual(
            sword["items"],
            [
                {
                    "id": 1302000,
                    "name": "剑",
                    "category": "equipment",
                    "attackSpeed": 4,
                    "upgradeSlots": 5,
                    "requirements": {"level": 0, "jobMask": 3},
                    "stats": {"weaponAttack": 7},
                }
            ],
        )
        self.assertEqual(shell["items"][0]["slotMax"], 200)
        self.assertEqual(shell["items"][0]["description"], "壳" * 256)
        self.assertFalse(shell["complete"])
        self.assertEqual(
            potion["items"],
            [
                {
                    "id": 2000000,
                    "name": "药",
                    "category": "consume",
                    "description": "恢复 HP 和 MP",
                    "basePrice": 25,
                    "effects": {"hp": 50, "mpPercent": 10},
                }
            ],
        )

    def test_map_zero_nested_names_overlay_and_bounded_life_types(self) -> None:
        write_img(self.data / "String/Map.img", {"china": {"chinese": {"0": {"mapName": "入口", "streetName": "岛"}}}})
        write_img(self.data / "String/Mob.img", {"123": {"name": "怪物"}})
        write_img(self.data / "String/Npc.img", {str(i): {"name": f"NPC{i}"} for i in range(1, 14)})
        write_img(self.data / "Map/Map/Map0/000000000.img", {"life": {}})
        write_img(
            self.data / "Map002/Map/Map0/000000000.img",
            {
                "life": {
                    **{str(i): {"type": "n", "id": str(i)} for i in range(1, 14)},
                    "14": {"id": "123", "type": "m", "x": 1},
                    "15": {"id": "123", "type": "m", "x": 2},
                },
                "portal": {"0": {"script": "secret"}},
            },
        )
        # 另一张图损坏不应影响点查。
        (self.data / "Map/Map/Map0/000000001.img").write_bytes(b"broken")
        by_id, by_name = lookup_batch(self.catalog, [{"kind": "map", "query": q} for q in ("0", "入口")])
        self.assertEqual(by_name["items"], by_id["items"])
        self.assertFalse(by_id["complete"])
        self.assertEqual(by_id["omitted"], 0)
        self.assertEqual(
            by_id["items"],
            [
                {
                    "id": 0,
                    "name": "入口",
                    "streetName": "岛",
                    "monsters": [{"id": 123, "name": "怪物"}],
                    "npcs": [{"id": i, "name": f"NPC{i}"} for i in range(1, 13)],
                }
            ],
        )

    def test_map_aliases_match_before_deduplication_and_keep_local_description(self) -> None:
        write_img(
            self.data / "String/Map.img",
            {
                "etc": {"1": {"mapName": "轉蛋屋", "mapDesc": "一"}},
                "china": {"chinese": {"1": {"mapName": "转蛋屋", "mapDesc": "二"}}},
            },
        )
        write_img(self.data / "Map/Map/Map0/000000001.img", {"life": {}})
        traditional, simplified, partial = lookup_batch(
            self.catalog, [{"kind": "map", "query": q} for q in ("轉蛋屋", "转蛋屋", "蛋屋")]
        )
        for row, name, desc in ((traditional, "轉蛋屋", "一"), (simplified, "转蛋屋", "二")):
            self.assertEqual(row["match"], "exact")
            self.assertEqual(row["items"][0]["name"], name)
            self.assertEqual(row["items"][0]["description"], desc)
        self.assertEqual(partial["match"], "partial")
        self.assertEqual(partial["items"], traditional["items"])

    def test_monster_book_uses_index_order_not_id_order_and_limits_name_reads(self) -> None:
        write_img(self.data / "String/Mob.img", {"1": {"name": "蜗牛"}, "2": {"name": "蜗牛王"}})
        for i in (1, 2):
            write_img(self.data / f"Mob/{i:07d}.img", {"info": {"level": i}})
        write_img(self.data / "String/Map.img", {"0": {"mapName": "起点"}, "5": {"mapName": "山顶"}})
        write_img(self.data / "String/Etc.img", {"Etc": {str(4000000 + i): {"name": f"壳{i}"} for i in range(22)}})
        write_img(
            self.data / "String/MonsterBook.img",
            {
                "1": {
                    "episode": "故事\\n" + "长" * 300,
                    "map": {"1": 5, "2": 5, "10": 0},
                    "reward": {str(i): 4000021 - i for i in range(22)},
                    "script": "secret",
                }
            },
        )
        with patch.object(self.catalog, "item_name", wraps=self.catalog.item_name) as label:
            snail, king = lookup_batch(self.catalog, [{"kind": "monster", "query": q} for q in ("1", "2")])
        self.assertEqual(label.call_count, 20)
        self.assertFalse(snail["complete"])
        self.assertEqual(
            snail["items"][0]["book"],
            {
                "description": "故事 " + "长" * 253,
                "maps": [{"id": 5, "name": "山顶"}, {"id": 0, "name": "起点"}],
                "rewards": [{"id": 4000000 + i, "name": f"壳{i}"} for i in range(21, 1, -1)],
            },
        )
        self.assertTrue(king["complete"])
        self.assertEqual(king["items"], [{"id": 2, "name": "蜗牛王", "level": 2}])

    def test_broken_references_are_never_reported_as_complete_absence(self) -> None:
        broken = Uol("missing")
        write_img(self.data / "String/Mob.img", {"1": {"name": "蜗牛"}})
        write_img(self.data / "Mob/0000001.img", {"info": {"level": 1}})
        write_img(self.data / "String/MonsterBook.img", {"1": {"episode": "传说", "reward": broken}})
        write_img(self.data / "String/Map.img", {"0": {"mapName": "入口"}})
        write_img(self.data / "Map/Map/Map0/000000000.img", {"life": broken})
        write_img(self.data / "String/Consume.img", {"2000000": {"name": "药"}})
        write_img(self.data / "Item/Consume/0200.img", {"02000000": {"info": {"price": 5}, "spec": broken}})
        write_img(self.data / "String/Etc.img", {"4000000": {"name": broken}})
        monster, game_map, potion, unnamed = lookup_batch(
            self.catalog,
            [
                {"kind": kind, "query": q}
                for kind, q in (("monster", "1"), ("map", "0"), ("item", "2000000"), ("item", "4000000"))
            ],
        )
        for row in (monster, game_map, potion, unnamed):
            self.assertFalse(row["complete"])
        self.assertEqual(monster["items"][0]["book"], {"description": "传说"})
        self.assertEqual(potion["items"][0]["basePrice"], 5)
        self.assertNotIn("effects", potion["items"][0])

    def test_missing_and_corrupt_resources_are_distinct_from_no_match(self) -> None:
        write_img(self.data / "String/Consume.img", {"2000000": {"name": "药水"}})
        write_img(self.data / "Mob/0000001.img", {"info": {"level": 3}})
        (self.data / "Mob/0000002.img").write_bytes(b"broken")
        requests = [{"kind": "monster", "query": q} for q in ("蜗牛", "1", "2")]
        requests += [{"kind": "item", "query": q} for q in ("药水", "2000001")]
        missing, unnamed, broken, partial, none = self.run_batch(json.dumps(requests))
        self.assertIsNone(missing)
        self.assertIsNone(broken)
        with patch.object(self.catalog, "monster", wraps=self.catalog.monster) as detail:
            self.assertEqual(lookup_batch(self.catalog, [requests[2]] * 12), [None] * 12)
            detail.assert_called_once_with(2)
        self.assertEqual(unnamed["items"], [{"id": 1, "name": None, "level": 3}])
        self.assertFalse(unnamed["complete"])
        self.assertFalse(partial["complete"])
        self.assertEqual(partial["items"], [{"id": 2000000, "name": "药水", "category": "consume"}])
        self.assertEqual(none["match"], "none")
        self.config.write_text("not json")
        self.assertEqual(self.run_batch(json.dumps(requests)), [None] * len(requests))

    def test_process_rejects_invalid_batches_and_never_uses_user_paths(self) -> None:
        for payload in ("{", "{}", "[]", json.dumps([{}] * 13), " " * 16384 + "[{}]"):
            self.assertEqual(self.run_batch(payload), [])
        write_img(self.data / "String/Map.img", {"1": {"mapName": "地图"}})
        bad = [None, {"kind": "../../Mob", "query": "1"}, {"kind": "map", "query": "1", "path": "/tmp"}]
        bad.extend({"kind": "map", "query": q} for q in (0, [], "  ", "\n1", "a\x80b", "a" * 65))
        valid = [{"kind": "map", "query": q} for q in ("../../foo", "9" * 64, " 地图 ")]
        rows = self.run_batch(json.dumps(bad + valid))
        self.assertEqual(rows[:-3], [None] * len(bad))
        self.assertEqual([row["match"] for row in rows[-3:]], ["none", "none", "exact"])
        self.assertEqual(rows[-1]["items"], [{"id": 1, "name": "地图"}])
