"""宠物药栏：原场景单次提交，独立核验出战宠物和目标药栏。"""

import ctypes.util
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import cli, pet_potion
from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory
from test.img_fixture import write_img


class PetPotionTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="dev", BEIDOU_CONTROL_LEASE_CHARACTER_ID="9"))
        self.sleep = self.enterContext(patch.object(pet_potion.time, "sleep"))
        self.enterContext(patch.object(pet_potion.time, "monotonic", side_effect=range(5000)))
        os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
        root = Path(self.enterContext(TemporaryDirectory()))
        self.medicine = write_img(
            root / "Data/Item/Consume/0201.img",
            {"02010000": {"spec": {"hp": 30}}, "02010003": {"spec": {"mpR": 50}}},
        )
        self.state = dict(
            instance_id="i",
            run_id="r",
            pid=10,
            map_id=123,
            ready=True,
            character={"id": 9},
            scene_generation=50,
            scripts=[],
            held_keys=[],
            command={"status": "idle"},
        )
        self.bridge = self.enterContext(patch.object(pet_potion, "BridgeClient")).return_value
        self.bridge.snapshot.side_effect = self.state.copy
        self.bridge.run_script.side_effect = self.submit
        self.backend = Mock(root=root)
        self.backend.runtime.character_id = 9
        self.backend.runtime.run_id = "r"
        self.backend.read.side_effect = self.read
        self.backend.desktop.side_effect = AssertionError("配置药栏不能操作桌面")
        self.args = dict(item_id=2010000, slot=26, pet_id=5000020, instance=4, column="hp", previous=0)
        self.hp = dict(inventory_type=2, slot=26, item_id=2010000, quantity=15)
        self.second = dict(self.hp, slot=1, quantity=3)
        self.mp = dict(inventory_type=2, slot=2, item_id=2010003, quantity=20)
        self.cash = dict(inventory_type=5, slot=1, item_id=5000020, quantity=None)
        self.pet = dict(slot=1, item_id=5000020, instance="4", active=True)
        self.care = dict(
            inventory_complete=True,
            character_id=9,
            generation=51,
            active_count=1,
            pets=[self.pet],
            equipment={"24": 1812002, "25": 1812003},
            hp_item=0,
            mp_item=2000001,
            login_equipment={},
            login_hp_item=2010000,
            login_mp_item=None,
        )
        self.actor = dict(character_id=9, action_idle=True, pet_care=self.care)
        self.effect = lambda: self.care.update(hp_item=2010000)
        self.report = dict(
            status="completed", reason="script_returned", script_id="s", script={"return_reason": "dispatched"}
        )

    def read(self, domain, *args):
        data = dict(
            client={"run_id": "r"}, instance_id="i", scene_generation=50, unavailable=[], native_values_valid=True
        )
        if domain == "character":
            return dict(data, **self.actor)
        self.assertEqual(domain, "inventory")
        self.assertEqual(args, ("--type", "2", "--type", "5"))
        return dict(data, items=[self.hp, self.second, self.mp, self.cash])

    def submit(self, *, code, seconds, timeout):
        self.assertTrue(0 < seconds < timeout)
        self.effect()
        return self.report

    def failed(self, *, ran=False, rejected=False):
        self.bridge.run_script.reset_mock()
        with self.assertRaises(ClientError) as raised:
            pet_potion.bind(self.backend, **self.args)
        self.assertEqual(
            raised.exception.code, "pet_potion_rejected" if not ran or rejected else "pet_potion_unconfirmed"
        )
        self.assertEqual(self.bridge.run_script.call_count, int(ran))
        self.assertEqual(raised.exception.details.get("script_id"), "s" if ran else None)
        return raised.exception.details["cause"]

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_public_command_uses_current_values_and_preserves_receipt(self):
        self.enterContext(patch("beidou_pilot.bridge.BridgeClient", return_value=self.bridge))
        for unrelated in ("String/Npc.img", "String/Consume.img", "Item/Etc/0400.img", "Item/Consume/0233.img"):
            path = self.backend.root / "Data" / unrelated
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"invalid")
        args = cli.parser().parse_args(
            "pet hp 2010000 --slot 26 --pet-id 5000020 --pet-instance 4 --previous 0".split()
        )
        with patch("beidou_pilot.catalog.ImgDirectory", wraps=ImgDirectory) as opened:
            self.assertEqual(
                cli.dispatch(self.backend, args), dict(status="bound", character_id=9, script_id="s", **self.args)
            )
        opened.assert_called_once_with(self.medicine, single_file=True)
        self.bridge.run_script.assert_called_once()

    def test_wrong_or_unreadable_recovery_never_submits(self):
        for spec in ({"hp": 0, "mp": 30}, {"hp": "30"}, {}):
            with self.subTest(spec=spec):
                write_img(self.medicine, {"02010000": {"spec": spec}})
                self.assertEqual(self.failed(), "wrong_recovery")
        self.medicine.write_bytes(b"invalid")
        self.assertEqual(self.failed(), "metadata_unreadable")

    def test_current_target_is_bound_even_if_previous_is_stale_and_inventory_changed(self):
        self.care.update(mp_item=2010003, hp_item=None, inventory_complete=False, equipment={})
        self.actor["action_idle"] = False
        self.mp["slot"] = 3
        for previous in (2000001, 2010003):
            with self.subTest(previous=previous):
                self.args.update(item_id=2010003, slot=2, column="mp", previous=previous)
                self.assertEqual(
                    pet_potion.bind(self.backend, **self.args),
                    dict(status="bound", character_id=9, already_bound=True, **self.args),
                )

    def test_already_bound_still_requires_the_original_pet_and_current_target(self):
        self.care["hp_item"] = 2010000
        for data, change, cause in (
            (self.pet, dict(instance="9"), "pet_changed"),
            (self.care, dict(character_id=8), "pet_unavailable"),
            (self.care, dict(hp_item=2010003), "previous_changed"),
        ):
            with self.subTest(change=change), patch.dict(data, change):
                self.assertEqual(self.failed(), cause)

    def test_mp_delayed_readback_accepts_ratio_recovery(self):
        self.args.update(item_id=2010003, slot=2, column="mp", previous=2000001)
        self.effect = lambda: None
        self.sleep.side_effect = lambda _: self.care.update(mp_item=2010003)
        self.assertEqual(
            pet_potion.bind(self.backend, **self.args), dict(status="bound", character_id=9, script_id="s", **self.args)
        )
        self.bridge.run_script.assert_called_once()

    def test_invalid_inputs_or_ambiguous_facts_stop_before_script(self):
        for data, change in (
            (os.environ, dict(BEIDOU_WORKBENCH_ENV="unknown")),
            (os.environ, dict(BEIDOU_CONTROL_LEASE_CHARACTER_ID="8")),
            (self.args, dict(previous=2010000)),
            (self.args, dict(previous=2010003)),
            (self.args, dict(previous=-1)),
            (self.args, dict(column="other")),
            (self.args, dict(slot=0)),
            (self.args, dict(slot=25)),
            (self.args, dict(instance=5)),
            (self.args, dict(item_id=2120000)),
            (self.state, dict(scripts=[{"status": "running"}])),
            (self.state, dict(held_keys=[1])),
            (self.state, dict(run_id="other")),
            (self.state, dict(character={"id": 8})),
            (self.state, dict(scene_generation=52)),
            (self.actor, dict(action_idle=False)),
            (self.care, dict(equipment={}, login_equipment={"24": 1812002})),
            (self.care, dict(active_count=2)),
            (self.care, dict(hp_item=None, login_hp_item=0)),
            (self.care, dict(mp_item=None, login_mp_item=0)),
            (self.care, dict(inventory_complete=False)),
            (self.care, dict(pets=[self.pet, dict(self.pet, active=False, slot=2)])),
            (self.pet, dict(active=False)),
            (self.cash, dict(slot=3)),
            (self.hp, dict(quantity=None)),
            (self.second, dict(quantity=0)),
            (self.second, dict(slot=26)),
        ):
            with self.subTest(change=change), patch.dict(data, change):
                self.failed()

    def test_dispatch_and_login_snapshot_are_not_proof(self):
        self.effect = lambda: None
        self.assertEqual(self.failed(ran=True), "effect_unknown")

    def test_actual_target_after_submission_is_independent_of_other_column_and_inventory(self):
        def effect():
            self.care.update(hp_item=2010000, mp_item=2010003, generation=52, equipment={})
            self.hp["quantity"] = 14
            self.second["slot"] = 3

        self.effect = effect
        self.assertEqual(
            pet_potion.bind(self.backend, **self.args), dict(status="bound", character_id=9, script_id="s", **self.args)
        )

    def test_identity_or_target_changes_after_submission_are_unconfirmed(self):
        for data, change in (
            (self.care, dict(hp_item=2000000)),
            (self.pet, dict(instance="5")),
            (self.state, dict(scene_generation=51)),
            (self.state, dict(map_id=456)),
            (self.state, dict(character={"id": 10})),
            (self.state, dict(scripts=[dict(status="completed", control_released=False)])),
        ):
            with self.subTest(change=change), patch.dict(self.care), patch.dict(data):
                self.effect = lambda: (self.care.update(hp_item=2010000), data.update(change))
                self.failed(ran=True)

    def test_only_completed_explicit_rejection_is_safe(self):
        self.effect = lambda: None
        self.report.update(script={"return_reason": "rejected"})
        self.assertEqual(self.failed(ran=True, rejected=True), "potion_rejected")
        for change in (dict(status="cancelled"), dict(reason="timeout"), dict(script={"return_reason": "unknown"})):
            with self.subTest(change=change), patch.dict(self.report, change):
                self.failed(ran=True)
        self.bridge.run_script.side_effect = ClientError("bridge_timeout", "unknown", {"script_id": "s"})
        self.assertEqual(self.failed(ran=True), "bridge_timeout")

    def test_compiled_tick_revalidates_and_only_consumes_own_transaction_feedback(self):
        library = ctypes.util.find_library("lua5.4")
        if not library:
            self.skipTest("Lua 5.4 shared library unavailable")
        lua = ctypes.CDLL(library)
        lua.luaL_newstate.restype = ctypes.c_void_p
        lua.luaL_openlibs.argtypes = [ctypes.c_void_p]
        lua.luaL_loadstring.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        lua.lua_pcallk.argtypes = [
            ctypes.c_void_p,
            ctypes.c_int,
            ctypes.c_int,
            ctypes.c_int,
            ctypes.c_longlong,
            ctypes.c_void_p,
        ]
        lua.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
        lua.lua_tolstring.restype = ctypes.c_char_p
        lua.lua_close.argtypes = [ctypes.c_void_p]
        pet_potion.bind(self.backend, **self.args)
        code = self.bridge.run_script.call_args.kwargs["code"]
        source = (
            "local function load_bind()\n"
            + code
            + "\nend\n"
            + """
local function run(change, feedback)
    local entry = load_bind()
    local ctx = entry.context
    local pet = {instance="4", item_id=5000020, active=true, slot=1}
    local care = {character_id=9, generation=51, inventory_complete=true, active_count=1, pets={pet},
        equipment={["24"]=1812002}, hp_item=0, mp_item=2000001}
    local items = {{inventory_type=2, slot=26.0, item_id=2010000, quantity=15},
        {inventory_type=5, slot=1, item_id=5000020}, {inventory_type=2, slot=1, item_id=2010000, quantity=3}}
    local tx = {feedback_session_id="old", dispatched=true}
    local status = {slots={transaction=tx, item={}}, busy=false, held={}}
    local calls = 0
    ctx.tick = {script_id="self", scene_generation=50}
    ctx.game = {world={ready=true, instance_id="i", map_id=123}, character={id=9, pet_care=care},
        inventory={status="ok", checksums_valid=true, unavailable={}, items=items}, player={
            status=function() return status end,
            set_pet_potion=function(column, item, previous)
                calls = calls + 1
                assert(column == "hp" and item == 2010000 and previous == 0 and calls == 1)
                return feedback ~= "immediate_rejection"
            end,
        }}
    if change then
        change(ctx, care, items, status)
        local done, reason = entry.main(ctx)
        assert(done == "done" and reason == "rejected" and calls == 0)
        return
    end
    if feedback == "immediate_rejection" then
        local done, reason = entry.main(ctx)
        assert(done == "done" and reason == "rejected" and calls == 1)
        return
    end
    assert(entry.main(ctx) == nil and calls == 1)
    tx.session_id, tx.input_action = "self", "set_pet_potion"
    assert(entry.main(ctx) == nil and calls == 1)
    tx.session_id, tx.input_action = nil, nil
    if feedback ~= "unknown" then tx.feedback_session_id = "self" end
    if feedback == "rejected" then tx.dispatched, tx.effect = false, "rejected" end
    local done, reason = entry.main(ctx)
    assert(done == "done" and reason == feedback and calls == 1)
end
run(nil, "dispatched")
run(nil, "immediate_rejection")
run(nil, "rejected")
run(nil, "unknown")
run(function(ctx) ctx.game.player.set_pet_potion=nil end)
run(function(ctx) ctx.game.character.id=8 end)
run(function(ctx) ctx.tick.scene_generation=51; ctx.scene.scene_generation=51 end)
run(function(_, care) care.hp_item=2010000 end)
run(function(_, care) care.mp_item=nil end)
run(function(_, care) care.equipment={} end)
run(function(_, care) care.pets[1].instance="5" end)
run(function(_, _, items) items[1].slot=25 end)
run(function(_, _, items) items[2].slot=2 end)
run(function(_, _, items) items[3]=nil end)
run(function(_, _, items) items[3].quantity=2 end)
run(function(_, _, _, status) status.busy=true end)
run(function(_, _, _, status) status.slots.item.input_action="use_item" end)
run(function(_, _, _, status) status.slots.transaction.input_action="auto_ap" end)
"""
        )
        state = lua.luaL_newstate()
        self.assertTrue(state)
        try:
            lua.luaL_openlibs(state)
            rc = lua.luaL_loadstring(state, source.encode())
            if rc == 0:
                rc = lua.lua_pcallk(state, 0, 0, 0, 0, None)
            self.assertEqual(0, rc, lua.lua_tolstring(state, -1, None) if rc else None)
        finally:
            lua.lua_close(state)
