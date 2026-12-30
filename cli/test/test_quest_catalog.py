"""Typed static quest catalogue contracts against original-format IMG fixtures."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

from beidou_pilot.img_resources import _library
from beidou_pilot.quest_catalog import (
    AmbiguousQuestName,
    ItemCondition,
    Objective,
    Prerequisite,
    QuestCatalog,
)
from test.img_fixture import write_img


class QuestCatalogContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.build = tempfile.TemporaryDirectory(prefix="quest-catalog-library-")
        cls.addClassCleanup(cls.build.cleanup)
        root = Path(__file__).resolve().parents[2]
        library = Path(cls.build.name) / "libbeidou-img.so"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-O2",
                "-fPIC",
                "-shared",
                str(root / "shared/img/ImgResources.cpp"),
                str(root / "shared/img/ImgKeys.cpp"),
                "-o",
                str(library),
            ],
            check=True,
            cwd=cls.build.name,
            timeout=90,
        )
        cls.previous_library = os.environ.get("BEIDOU_IMG_LIBRARY")
        os.environ["BEIDOU_IMG_LIBRARY"] = str(library)
        _library.cache_clear()
        cls.addClassCleanup(cls._restore_library)

    @classmethod
    def _restore_library(cls) -> None:
        if cls.previous_library is None:
            os.environ.pop("BEIDOU_IMG_LIBRARY", None)
        else:
            os.environ["BEIDOU_IMG_LIBRARY"] = cls.previous_library
        _library.cache_clear()

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.data = self.root / "Data"
        self._write_resources()
        (self.root / "config").mkdir()
        (self.root / "config/resources.json").write_text(json.dumps({"game_data": str(self.data)}))

    def _write_resources(self) -> None:
        write_img(
            self.data / "Quest/QuestInfo.img",
            {
                "2137": {
                    "name": "新手弓箭手的第二次修炼",
                    "0": "再去找 #p1012100# 寻求帮助。",
                    "1": "捕捉 #o0210100#，去过 #m100000000# 后报告。",
                    "2": "捕捉到 #o0210100# 40只。",
                    "autoStart": 1,
                    "autoComplete": 1,
                },
                "3000": {"name": "同名任务", "0": "第一项。"},
                "3001": {"name": "同名任务", "0": "第二项。"},
                "4000": {"name": "物品目标任务", "0": "收集物品。"},
                "2166": {"name": "闪亮之石", "0": "累计真实任务进度。"},
                "5000": {"name": "默认条件任务", "0": "验证省略字段。"},
            },
        )
        write_img(
            self.data / "Quest/Check.img",
            {
                "2137": {
                    "0": {
                        "npc": 1012100,
                        "lvmax": 40,
                        "normalAutoStart": 1,
                        "job": {
                            "0": 300,
                            "1": 310,
                            "2": 320,
                            "3": 311,
                            "4": 321,
                            "5": 312,
                            "6": 322,
                            "7": 1300,
                            "8": 1310,
                            "9": 1311,
                            "10": 1312,
                        },
                        "quest": {"0": {"id": 2136, "state": 2}},
                    },
                    "1": {"npc": 1012100, "mob": {"0": {"id": 210100, "count": 40}}},
                },
                "3000": {"0": {"npc": 1000}, "1": {"npc": 1000}},
                "3001": {"0": {"npc": 1001}, "1": {"npc": 1001}},
                "4000": {
                    "0": {
                        "npc": 2000,
                        "lvmin": 15,
                        "item": {"0": {"id": 1042003, "count": 1}},
                        "mystery": 7,
                    },
                    "1": {
                        "npc": 2001,
                        "mob": {"0": {"id": 9300018, "count": 2}},
                        "item": {"0": {"id": 4000142, "count": 3}},
                        "infoNumber": 27010,
                        "secret": "clear",
                    },
                },
                "2166": {"0": {"npc": 1092003}, "1": {"npc": 1092003, "infoNumber": 2166}},
                "5000": {
                    "0": {
                        "npc": 2000,
                        "quest": {"0": {"id": 4999}},
                        "item": {"0": {"id": 4000000}, "1": {"id": 4000001, "count": -1}},
                    },
                    "1": {"npc": 2000},
                },
            },
        )
        write_img(
            self.data / "Quest/Say.img",
            {
                "2137": {
                    "0": {
                        "0": "要继续修炼吗？",
                        "no": {"0": "下次再来。"},
                        "yes": {"0": "请捕捉怪物。"},
                    }
                },
                "4000": {
                    "0": {
                        "0": "#L0# #b接受挑战。  #L1#暂时不要。#l",
                        "stop": {"0": {"answer": 1, "1": "下次再说。"}},
                        "yes": {"0": "出发吧。"},
                    }
                },
            },
        )

    def test_consumable_inference_requires_unambiguous_completion_prompt(self) -> None:
        def parse(description, prompt, items, endscript=None):
            info = ET.Element("imgdir")
            ET.SubElement(info, "string", name="1", value=description)
            check = ET.Element("imgdir")
            completion = ET.SubElement(check, "imgdir", name="1")
            if endscript is not None:
                ET.SubElement(completion, "string", name="endscript", value=endscript)
            item = ET.SubElement(completion, "imgdir", name="item")
            for index, (item_id, count) in enumerate(items):
                entry = ET.SubElement(item, "imgdir", name=str(index))
                ET.SubElement(entry, "long", name="id", value=str(item_id))
                if count is not None:
                    ET.SubElement(entry, "long", name="count", value=str(count))
            say = ET.Element("imgdir")
            stage = ET.SubElement(say, "imgdir", name="1")
            stop = ET.SubElement(stage, "imgdir", name="stop")
            stop_item = ET.SubElement(stop, "imgdir", name="item")
            for index, text in enumerate(prompt if isinstance(prompt, list) else [prompt]):
                ET.SubElement(stop_item, "string", name=str(index), value=text)
            return QuestCatalog._parse_record(1, "任务", info, check, say).consumable_item_id

        apple = [(2010007, None)]
        apple_desc = "按快捷键I，使用消耗窗里的#b#t02010007##k，再与 #b#p2000##k对话。"
        self.assertEqual(2010007, parse(apple_desc, "把我给你的#r#t2010007##k全部吃掉。", apple, "q1021e"))
        self.assertEqual(2000022, parse("先把药水喝下去，双击药水", "请赶紧服用这瓶药水吧！", [(2000022, None)], "q21010e"))
        self.assertIsNone(parse("任务说明", "", [], "q1021e"))
        self.assertIsNone(parse(apple_desc, "", apple, "q1021e"))
        self.assertIsNone(parse(apple_desc, "请使用#t2010007#", [], "q1021e"))
        self.assertEqual(2023456, parse("准备好补给后使用它。", "请使用#t2023456#。", [(2023456, None)]))
        self.assertEqual(2034567, parse("试试#t2034567#。", "把#t2034567#吃掉。", [(2034567, None)]))
        for desc, prompt, items in [
            ("扔掉尾巴", "把#t4000007#扔掉", [(4000007, 10)]),
            ("扔进炼成阵", "把#t4031709#带回来", [(4031709, 1)]),
            ("鞋子", "请使用#t1072366#", [(1072366, None)]),
            ("使用", "请使用#t2010007#和#t2010008#", apple),
            ("使用", "请使用#t2010007#", apple + [(2010008, None)]),
            ("使用", "我曾经使用#t2010007#", apple),
            ("使用", "请不要使用#t2010007#", apple),
            ("使用", "请先不要使用#t2010007#", apple),
            ("使用", "请使用#t2010007#或扔掉另一物品", apple),
            ("使用", "请使用#t2010007#或者继续", apple),
            ("使用", "请使用#t2010007#。还有#i2010008#", apple),
            ("使用", "", apple),
            ("使用", "请使用它#t2010007#", apple),
            ("药水喝下", "请服用这个道具", [(2000022, None)]),
            ("不要把药水喝下", "请服用这瓶药水", [(2000022, None)]),
            ("前往指定地图喝下药水", "请服用这瓶药水", [(2000022, None)]),
            ("喝下药水#t2000023#", "请服用这瓶药水", [(2000022, None)]),
            ("喝下药水#i2000023#", "请服用这瓶药水", [(2000022, None)]),
            (apple_desc, ["请使用", "#t2010007#"], apple),
            (apple_desc + "不要使用。", "请使用#t2010007#", apple),
            (apple_desc + "在指定地点使用。", "请使用#t2010007#", apple),
            (apple_desc + "对着NPC使用。", "请使用#t2010007#", apple),
            (apple_desc + "需完成特殊进度。", "请使用#t2010007#", apple),
            ("在#m100000000#使用", "请使用#t2010007#", apple),
            ("请使用#t2010008#", "请使用#t2010007#", apple),
            ("没有相关指示", "请服用这瓶药水", [(2000022, None)]),
            ("使用", "请使用#t2010007#", [(2010007, 0)]),
        ]:
            with self.subTest(prompt=prompt, items=items):
                self.assertIsNone(parse(desc, prompt, items))

    def test_parses_real_2137_shape_and_description_references(self) -> None:
        (self.data / "Quest/Act.img").write_bytes(b"unrelated rewards")
        quest = QuestCatalog(self.root).get(2137)

        self.assertIsNotNone(quest)
        assert quest is not None
        self.assertEqual("新手弓箭手的第二次修炼", quest.name)
        self.assertEqual(1012100, quest.start_npc)
        self.assertEqual(1012100, quest.end_npc)
        self.assertEqual(
            frozenset({300, 310, 311, 312, 320, 321, 322, 1300, 1310, 1311, 1312}),
            quest.jobs,
        )
        self.assertIsNone(quest.min_level)
        self.assertEqual(40, quest.max_level)
        self.assertEqual((Prerequisite(2136, 2),), quest.prerequisites)
        self.assertEqual((Objective("mob", 210100, 40),), quest.objectives)
        self.assertEqual((210100,), quest.referenced_mobs)
        self.assertEqual((100000000,), quest.referenced_maps)
        self.assertTrue(quest.auto_start)
        self.assertTrue(quest.auto_complete)
        self.assertIsNone(quest.accept_choice)
        self.assertEqual((), quest.accept_unsupported)
        self.assertEqual((), quest.completion_unsupported)

    def test_parses_items_unknown_conditions_and_unique_accept_choice(self) -> None:
        quest = QuestCatalog(self.root).get(4000)

        self.assertIsNotNone(quest)
        assert quest is not None
        self.assertEqual((ItemCondition(1042003, 1),), quest.accept_items)
        self.assertEqual(
            (Objective("mob", 9300018, 2), Objective("item", 4000142, 3)),
            quest.objectives,
        )
        self.assertEqual(0, quest.accept_answer)
        self.assertEqual("接受挑战。", quest.accept_choice)
        self.assertEqual(frozenset({1}), quest.reject_answers)
        self.assertEqual(("mystery",), quest.accept_unsupported)
        self.assertEqual(("secret",), quest.completion_unsupported)
        self.assertEqual(frozenset(), quest.accept_info_numbers)
        self.assertEqual(frozenset({27010}), quest.completion_info_numbers)

    def test_omitted_defaults_and_self_info_number_remain_real_tasks(self) -> None:
        catalog = QuestCatalog(self.root)
        defaults = catalog.get(5000)
        self_info = catalog.get(2166)

        assert defaults is not None and self_info is not None
        self.assertEqual((Prerequisite(4999, 0),), defaults.prerequisites)
        self.assertEqual((ItemCondition(4000000, 0), ItemCondition(4000001, -1)), defaults.accept_items)
        self.assertFalse(catalog.is_internal_counter(2166))
        self.assertEqual(frozenset({2166}), self_info.completion_info_numbers)

    def test_exact_name_resolution_reports_ambiguity(self) -> None:
        catalog = QuestCatalog(self.root)

        self.assertIsNone(catalog.resolve_name("不存在"))
        self.assertEqual(2137, catalog.resolve_name("新手弓箭手的第二次修炼").quest_id)
        with self.assertRaises(AmbiguousQuestName) as raised:
            catalog.resolve_name("同名任务")
        self.assertEqual((3000, 3001), tuple(record.quest_id for record in raised.exception.matches))

    def test_entries_exclude_info_number_internal_counters(self) -> None:
        catalog = QuestCatalog(self.root)

        self.assertTrue(catalog.is_internal_counter(27010))
        self.assertFalse(catalog.is_internal_counter(2137))
        self.assertEqual((2137, 2166, 3000, 3001, 4000, 5000), tuple(record.quest_id for record in catalog.entries()))
        self.assertIsNone(catalog.get(27010))


if __name__ == "__main__":
    unittest.main()
